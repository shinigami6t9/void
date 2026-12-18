#!/usr/bin/env bash
set -Eeuo pipefail

# Void Linux installer - chroot configuration stage.
# Run as /config.sh inside xchroot /mnt.

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

log_section() {
    printf '\n==================== %s ====================\n' "$1"
}

LOG_DIR=
LOG_PIPE=
TEE_PID=
LOG_FILE='/log.txt'
LOGGING_ACTIVE=false

setup_logging() {
    LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/void-config-log.XXXXXX")"
    LOG_PIPE="$LOG_DIR/pipe"
    mkfifo -m 600 "$LOG_PIPE"
    tee -i -a "$LOG_FILE" < "$LOG_PIPE" &
    TEE_PID=$!

    exec 3>&1 4>&2
    exec > "$LOG_PIPE" 2>&1
    LOGGING_ACTIVE=true
}

cleanup_logging() {
    trap - ERR
    if [[ "$LOGGING_ACTIVE" == true ]]; then
        LOGGING_ACTIVE=false
        exec 1>&3 2>&4 3>&- 4>&- || true
        if [[ -n "$TEE_PID" ]]; then
            wait "$TEE_PID" 2>/dev/null || true
            TEE_PID=
        fi
    fi
    if [[ -n "$LOG_DIR" ]]; then
        rm -rf "$LOG_DIR" || true
        LOG_DIR=
        LOG_PIPE=
    fi
}

trap 'status=$?; printf "\nConfiguration stopped (exit %s).\n" "$status" >&2' ERR
trap cleanup_logging EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

[[ $EUID -eq 0 ]] || fail 'Run this script as root.'

CONFIG_FILE='/config'
[[ -f "$CONFIG_FILE" ]] || fail "Config file not found: $CONFIG_FILE"

setup_logging

# shellcheck disable=SC1091
source "$CONFIG_FILE"

for var in HOSTNAME FILESYSTEM CRYPT_NAME LUKS_UUID ROOT_DEVICE ROOTFS_FLAGS ENABLE_LVM; do
    [[ -n "${!var:-}" ]] || fail "Missing required setting in $CONFIG_FILE: $var"
done

log_section 'Root permissions, password, hostname & locale'

chown root:root /
chmod 755 /
passwd root
printf '%s\n' "$HOSTNAME" > /etc/hostname
printf 'LANG=en_US.UTF-8\n' > /etc/locale.conf
if ! grep -qxF 'en_US.UTF-8 UTF-8' /etc/default/libc-locales; then
    printf 'en_US.UTF-8 UTF-8\n' >> /etc/default/libc-locales
fi
xbps-reconfigure -f glibc-locales

log_section 'XBPS blacklist & package installation'

mkdir -p /etc/xbps.d
cat <<'EOF' > /etc/xbps.d/99-ignore.conf
ignorepkg=wpa_supplicant
ignorepkg=dracut
ignorepkg=linux-firmware-amd
ignorepkg=linux-firmware-broadcom
ignorepkg=linux-firmware-dvb
ignorepkg=linux-firmware-network
ignorepkg=linux-firmware-nvidia
ignorepkg=linux-firmware-qualcomm
EOF


cat <<'EOF' > /etc/xbps.d/brave-origin.conf
repository=https://shinigami6t9.github.io/brave-origin-void/repo
EOF



xbps-install -y -S NetworkManager booster dbus neovim ukify systemd-boot-efistub iwd

log_section 'Booster & UKI configuration'

xbps-alternatives -s booster

{
    printf 'universal: false\n'
    printf 'strip: true\n'
    printf 'password_echo: asterisks\n'
    if [[ "$ENABLE_LVM" == true ]]; then
        printf 'enable_lvm: true\n'
    fi
} > /etc/booster.yaml

mkdir -p /etc/systemd
{
    printf '[UKI]\n'
    printf 'Cmdline=rd.luks.name=%s=%s root=%s rootfstype=%s rootflags=%s quiet\n' \
        "$LUKS_UUID" "$CRYPT_NAME" "$ROOT_DEVICE" "$FILESYSTEM" "$ROOTFS_FLAGS"
} > /etc/systemd/ukify.conf

log_section 'Kernel UKI hook & kernel installation'

mkdir -p /etc/kernel.d/post-install /etc/kernel.d/post-remove
cat <<'EOF' > /etc/kernel.d/post-install/30-ukify
#!/bin/sh
set -eu

VERSION="$2"
KERNEL="/boot/vmlinuz-${VERSION}"
INITRD="/boot/initramfs-${VERSION}.img"

[ -f "$KERNEL" ] || exit 0
[ -f "$INITRD" ] || {
    printf '30-ukify: Booster initramfs not found for kernel %s: %s\n' "$VERSION" "$INITRD" >&2
    exit 1
}

UKI_DIR="/boot/efi/EFI/Linux"
EFI_BOOT_DIR="/boot/efi/EFI/BOOT"
UKI_OUT="${UKI_DIR}/void-${VERSION}.efi"

mkdir -p "$UKI_DIR" "$EFI_BOOT_DIR"
TMP_UKI=$(mktemp "${UKI_DIR}/.void-${VERSION}.XXXXXX")
TMP_BOOT=$(mktemp "${EFI_BOOT_DIR}/.BOOTx64.XXXXXX")
trap 'rm -f "$TMP_UKI" "$TMP_BOOT"' EXIT HUP INT TERM

ukify build \
    --config=/etc/systemd/ukify.conf \
    --linux="$KERNEL" \
    --initrd="$INITRD" \
    --output="$TMP_UKI"
mv -f "$TMP_UKI" "$UKI_OUT"

LATEST_UKI=
for candidate in "$UKI_DIR"/void-*.efi; do
    [ -f "$candidate" ] || continue
    if [ -z "$LATEST_UKI" ] || [ "$(printf '%s\n%s\n' "$LATEST_UKI" "$candidate" | sort -V | tail -n 1)" = "$candidate" ]; then
        LATEST_UKI="$candidate"
    fi
done

if [ -n "$LATEST_UKI" ]; then
    cp -f "$LATEST_UKI" "$TMP_BOOT"
    mv -f "$TMP_BOOT" "${EFI_BOOT_DIR}/BOOTx64.efi"
fi
EOF
chmod 755 /etc/kernel.d/post-install/30-ukify

cat <<'EOF' > /etc/kernel.d/post-remove/30-ukify
#!/bin/sh
set -eu

VERSION="$2"
UKI_DIR="/boot/efi/EFI/Linux"
EFI_BOOT_DIR="/boot/efi/EFI/BOOT"

rm -f "${UKI_DIR}/void-${VERSION}.efi"

LATEST_UKI=
for candidate in "$UKI_DIR"/void-*.efi; do
    [ -f "$candidate" ] || continue
    if [ -z "$LATEST_UKI" ] || [ "$(printf '%s\n%s\n' "$LATEST_UKI" "$candidate" | sort -V | tail -n 1)" = "$candidate" ]; then
        LATEST_UKI="$candidate"
    fi
done

BOOT_IMAGE="${EFI_BOOT_DIR}/BOOTx64.efi"
if [ -n "$LATEST_UKI" ]; then
    TMP_BOOT=$(mktemp "${EFI_BOOT_DIR}/.BOOTx64.XXXXXX")
    trap 'rm -f "$TMP_BOOT"' EXIT HUP INT TERM
    cp -f "$LATEST_UKI" "$TMP_BOOT"
    mv -f "$TMP_BOOT" "$BOOT_IMAGE"
else
    rm -f "$BOOT_IMAGE"
fi
EOF
chmod 755 /etc/kernel.d/post-remove/30-ukify

if xbps-query linux >/dev/null 2>&1; then
    while read -r kpkg; do
        [[ -n "$kpkg" ]] && xbps-reconfigure -f "$kpkg"
    done < <(xbps-query -l | awk '$2 ~ /^linux[0-9]+\.[0-9]+-/ {sub(/-[^-]*$/, "", $2); print $2}')
else
    xbps-install -y linux-mainline
fi

log_section 'Completion'

printf 'Chroot configuration completed.\n'
printf 'Log updated at %s\n' "$LOG_FILE"
