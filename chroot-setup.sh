#!/usr/bin/env bash
set -Eeuo pipefail

# Run this script from inside the target Void Linux chroot.
CONFIG=/root/void-install.conf
[[ -f "$CONFIG" ]] || { echo "Missing $CONFIG" >&2; exit 1; }
# shellcheck disable=SC1090
source "$CONFIG"

[[ $EUID -eq 0 ]] || { echo 'Run this script as root inside the chroot.' >&2; exit 1; }

# Step 12: basic root account and hostname setup.
chown root:root /
chmod 755 /
printf '%s\n' "$HOSTNAME" > /etc/hostname

# Set the root password entered at the beginning of the installer.
# This uses its SHA-512-crypt hash; the plaintext password was never stored.
printf 'root:%s\n' "$ROOT_PASSWORD_HASH" | chpasswd -e
unset ROOT_PASSWORD_HASH
sed -i '/^ROOT_PASSWORD_HASH=/d' "$CONFIG"

# Step 13: locale configuration.
printf 'LANG=en_US.UTF-8\n' > /etc/locale.conf
if ! grep -qxF 'en_US.UTF-8 UTF-8' /etc/default/libc-locales; then
    printf 'en_US.UTF-8 UTF-8\n' >> /etc/default/libc-locales
fi
xbps-reconfigure -f glibc-locales

# Step 14: command line embedded into the UKI by ukify.
mkdir -p /etc/systemd
cat > /etc/systemd/ukify.conf <<EOF_UKIFY
[UKI]
Cmdline=rd.luks.name=${LUKS_UUID}=${CRYPT_NAME} root=${ROOT_DEVICE} rootfstype=${FILESYSTEM} rootflags=${ROOTFS_FLAGS} quiet
EOF_UKIFY

# Step 15: Booster configuration.
cat > /etc/booster.yaml <<EOF_BOOSTER
universal: false
strip: true
enable_lvm: ${ENABLE_LVM}
password_echo: asterisks
EOF_BOOSTER

printf '\nChroot configuration stage completed.\n'
printf 'Hostname: %s\nFilesystem: %s\nLVM enabled: %s\n' "$HOSTNAME" "$FILESYSTEM" "$ENABLE_LVM"
printf 'Review /etc/systemd/ukify.conf and /etc/booster.yaml before continuing with bootloader/UKI setup.\n'
