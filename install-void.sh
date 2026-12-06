#!/usr/bin/env bash
set -Eeuo pipefail

# Void Linux installer - live environment stage (steps 1-11).
# This script is destructive. Review every input before confirming.
#
# Usage: install-void.sh
#        install-void.sh -c
# -c reads the config file next to this script and asks no questions.
# cryptsetup still prompts for the LUKS passphrase.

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
HOST_LOG_FILE=
LOGGING_ACTIVE=false
MNT_MOUNTED=false

setup_logging() {
    HOST_LOG_FILE="$SCRIPT_DIR/log.txt"
    if ! : > "$HOST_LOG_FILE" 2>/dev/null; then
        HOST_LOG_FILE="/tmp/log.txt"
        : > "$HOST_LOG_FILE"
    fi

    LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/void-install-log.XXXXXX")"
    LOG_PIPE="$LOG_DIR/pipe"
    mkfifo -m 600 "$LOG_PIPE"
    tee -i -a "$HOST_LOG_FILE" < "$LOG_PIPE" &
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
    if [[ "$MNT_MOUNTED" == true && -n "$HOST_LOG_FILE" && -f "$HOST_LOG_FILE" ]]; then
        cp -f "$HOST_LOG_FILE" /mnt/log.txt 2>/dev/null || true
        MNT_MOUNTED=false
    fi
}

load_config() {
    local file="$1" line key value
    [[ -f "$file" ]] || fail "Config file not found: $file"
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        line="${line%%#*}"
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"
        [[ -z "$line" ]] && continue
        [[ "$line" =~ ^([A-Za-z_][A-Za-z0-9_]*)[[:space:]]*=[[:space:]]*(.*)$ ]] || fail "Invalid config line: $line"
        key="${BASH_REMATCH[1]}"
        value="${BASH_REMATCH[2]}"
        if [[ "$value" =~ ^\"(.*)\"$ || "$value" =~ ^\'(.*)\'$ ]]; then
            value="${BASH_REMATCH[1]}"
        fi
        case "$key" in
            DISK|EFI_SIZE_GIB|LINUX_SIZE_GIB|LUKS_LABEL|CRYPT_NAME|PBKDF_MEMORY_MIB|FILESYSTEM|ROOT_LV_SIZE|HOME_LV_SIZE|HOSTNAME)
                printf -v "$key" '%s' "$value"
                ;;
            *) fail "Unknown config key: $key" ;;
        esac
    done < "$file"
}

apply_defaults() {
    EFI_SIZE_GIB=${EFI_SIZE_GIB:-1}
    LINUX_SIZE_GIB=${LINUX_SIZE_GIB:-0}
    LUKS_LABEL=${LUKS_LABEL:-void-crypt}
    CRYPT_NAME=${CRYPT_NAME:-cryptroot}
    PBKDF_MEMORY_MIB=${PBKDF_MEMORY_MIB:-4096}
    HOSTNAME=${HOSTNAME:-void}
    FILESYSTEM=${FILESYSTEM,,}
}

validate_settings() {
    [[ -n "$DISK" ]] || fail 'DISK is required.'
    [[ -b "$DISK" ]] || fail "Not a block device: $DISK"
    DISK="$(readlink -f -- "$DISK")"
    [[ "$(lsblk -dn -o TYPE "$DISK")" == 'disk' ]] || fail "Select a whole disk, not a partition."

    [[ "$EFI_SIZE_GIB" =~ ^[1-9][0-9]*$ ]] || fail 'EFI size must be a positive whole number of GiB.'
    [[ "$LINUX_SIZE_GIB" =~ ^(0|[1-9][0-9]*)$ ]] || fail 'Linux size must be 0 or a positive whole number of GiB.'
    [[ "$LUKS_LABEL" =~ ^[A-Za-z0-9._-]{1,48}$ ]] || fail 'Use 1-48 letters, numbers, dots, underscores, or hyphens for the LUKS label.'
    [[ "$CRYPT_NAME" =~ ^[A-Za-z0-9+_.-]{1,64}$ ]] || fail 'Invalid mapper name.'
    [[ "$PBKDF_MEMORY_MIB" =~ ^[1-9][0-9]*$ ]] || fail 'PBKDF memory must be a positive whole number of MiB.'
    (( PBKDF_MEMORY_MIB >= 32 )) || fail 'PBKDF memory must be at least 32 MiB.'
    # cryptsetup takes this value in KiB and treats it as a maximum.
    PBKDF_MEMORY_KIB=$((PBKDF_MEMORY_MIB * 1024))

    case "$FILESYSTEM" in
        ext4|xfs|btrfs) ;;
        *) fail 'Filesystem must be ext4, xfs, or btrfs.' ;;
    esac

    if [[ "$FILESYSTEM" != btrfs ]]; then
        [[ "$ROOT_LV_SIZE" =~ ^[1-9][0-9]*[GgMmTt]$ ]] || fail 'Root LV size must look like 40G, 500M, or 1T.'
        [[ "$HOME_LV_SIZE" =~ ^[1-9][0-9]*[GgMmTt]$ ]] || fail 'Home LV size must look like 100G, 500M, or 1T.'
        ENABLE_LVM=true
    else
        ENABLE_LVM=false
    fi

    [[ "$HOSTNAME" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$ ]] || fail 'Invalid hostname.'
}

trap 'status=$?; printf "\nInstaller stopped (exit %s). The target may be partially configured.\n" "$status" >&2' ERR
trap cleanup_logging EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

[[ $EUID -eq 0 ]] || fail "Run this script as root."

USE_CONFIG=false
while [[ $# -gt 0 ]]; do
    case "$1" in
        -c) USE_CONFIG=true ;;
        *) fail "Unknown argument: $1" ;;
    esac
    shift
done

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
CONFIG_FILE="$SCRIPT_DIR/config"
setup_logging
DISK=
EFI_SIZE_GIB=
LINUX_SIZE_GIB=
LUKS_LABEL=
CRYPT_NAME=
PBKDF_MEMORY_MIB=
FILESYSTEM=
ROOT_LV_SIZE=
HOME_LV_SIZE=
HOSTNAME=

if [[ "$USE_CONFIG" == true ]]; then
    load_config "$CONFIG_FILE"
fi

log_section 'Void Linux installation settings'
if [[ "$USE_CONFIG" == true ]]; then
    printf 'Using config: %s\n' "$CONFIG_FILE"
fi
lsblk -d -o NAME,SIZE,MODEL,TYPE 2>/dev/null || true

if [[ "$USE_CONFIG" == false ]]; then
    read -r -p 'Target disk (example: /dev/sda or /dev/nvme0n1): ' DISK
    read -r -p 'EFI partition size in GiB [1]: ' EFI_SIZE_GIB
    read -r -p 'Linux/LUKS partition size in GiB [0 = all remaining space]: ' LINUX_SIZE_GIB
    read -r -p 'LUKS label [void-crypt]: ' LUKS_LABEL
    read -r -p 'LUKS mapper name [cryptroot]: ' CRYPT_NAME
    read -r -p 'LUKS PBKDF memory in MiB [4096]: ' PBKDF_MEMORY_MIB
    read -r -p 'Filesystem (ext4, xfs, btrfs): ' FILESYSTEM
    FILESYSTEM=${FILESYSTEM,,}
    if [[ "$FILESYSTEM" != btrfs ]]; then
        read -r -p 'Root logical volume size (example: 40G): ' ROOT_LV_SIZE
        read -r -p 'Home logical volume size (example: 100G): ' HOME_LV_SIZE
    fi
    read -r -p 'Hostname [void]: ' HOSTNAME
fi

apply_defaults
validate_settings

log_section 'Review'
printf 'Disk:          %s\nEFI size:      %s GiB\nLinux size:    %s GiB (0 means remaining space)\nLUKS label:    %s\nMapper name:   %s\nPBKDF memory:  %s MiB\nFilesystem:    %s\nLVM:           %s\nHostname:      %s\n' \
    "$DISK" "$EFI_SIZE_GIB" "$LINUX_SIZE_GIB" "$LUKS_LABEL" "$CRYPT_NAME" "$PBKDF_MEMORY_MIB" "$FILESYSTEM" "$ENABLE_LVM" "$HOSTNAME"
lsblk "$DISK"
printf '\nWARNING: ALL DATA AND PARTITIONS ON %s WILL BE DESTROYED.\n' "$DISK"
if [[ "$USE_CONFIG" == true ]]; then
    printf 'Config mode continues without a confirmation prompt.\n'
else
    read -r -p "Type ERASE to continue: " CONFIRM
    [[ "$CONFIRM" == ERASE ]] || fail 'Confirmation not given; nothing was changed.'
    unset CONFIRM
fi

log_section 'Live environment tools & checks'

# Update the live package manager, then install partitioning and fstab tools.
# gptfdisk provides sgdisk. xtools provides xgenfstab.
if [[ "$USE_CONFIG" == true ]]; then
    xbps-install -Syu xbps
else
    xbps-install -Su xbps
fi
xbps-install -y gptfdisk xtools

# Live-environment prerequisites.
REQUIRED_COMMANDS=(sgdisk udevadm cryptsetup mkfs.vfat xbps-install lsblk xgenfstab xchroot)
case "$FILESYSTEM" in
    ext4) REQUIRED_COMMANDS+=(pvcreate vgcreate lvcreate mkfs.ext4) ;;
    xfs) REQUIRED_COMMANDS+=(pvcreate vgcreate lvcreate mkfs.xfs) ;;
    btrfs) REQUIRED_COMMANDS+=(mkfs.btrfs btrfs) ;;
esac
for cmd in "${REQUIRED_COMMANDS[@]}"; do
    command -v "$cmd" >/dev/null 2>&1 || fail "Required command not found: $cmd"
done

# Refuse disks with mounted filesystems. Check swap devices separately below.
if lsblk -nrpo MOUNTPOINT "$DISK" | grep -q '[^[:space:]]'; then
    fail 'The selected disk has mounted filesystems. Unmount them before continuing.'
fi
while read -r swapdev; do
    [[ -n "$swapdev" ]] || continue
    swapreal="$(readlink -f -- "$swapdev" 2>/dev/null || true)"
    if [[ "$swapreal" == "$DISK"* ]]; then
        fail "The selected disk has active swap: $swapdev"
    fi
done < <(swapon --noheadings --raw --show=NAME 2>/dev/null || true)

log_section 'Disk partitioning'

# Create a GPT with an EFI System Partition and a Linux LUKS partition.
if [[ "$LINUX_SIZE_GIB" == 0 ]]; then
    LINUX_END=0
else
    LINUX_END="+$LINUX_SIZE_GIB"G
fi
sgdisk --zap-all "$DISK"
sgdisk \
    --new=1:0:"+$EFI_SIZE_GIB"G --typecode=1:ef00 --change-name=1:EFI \
    --new=2:0:"$LINUX_END" --typecode=2:8309 --change-name=2:Linux \
    "$DISK"
udevadm settle

partition_path() {
    local number="$1"
    if [[ "$DISK" =~ [0-9]$ ]]; then
        printf '%sp%s\n' "$DISK" "$number"
    else
        printf '%s%s\n' "$DISK" "$number"
    fi
}

EFI_PART="$(partition_path 1)"
LINUX_PART="$(partition_path 2)"
[[ -b "$EFI_PART" && -b "$LINUX_PART" ]] || fail 'The expected partitions did not appear after partitioning.'

log_section 'LUKS encryption'

# LUKS2 + Argon2id. cryptsetup prompts for the passphrase on the terminal.
# SHA-512 is used for the LUKS keyslot AF splitter.
# PBKDF memory is a maximum in KiB. cryptsetup may lower it if the live
# system lacks enough available physical memory. The stored cost is what
# every later unlock must allocate.
cryptsetup luksFormat \
    --batch-mode \
    --type luks2 \
    --pbkdf argon2id \
    --hash sha512 \
    --pbkdf-memory "$PBKDF_MEMORY_KIB" \
    --pbkdf-parallel 4 \
    --label "$LUKS_LABEL" \
    "$LINUX_PART"
# Open with discard + synchronous read/write handling, and store these flags
# persistently in the LUKS2 metadata for future activations.
# cryptsetup prompts for the same passphrase again.
cryptsetup open \
    --type luks \
    --allow-discards \
    --perf-no_read_workqueue \
    --perf-no_write_workqueue \
    --persistent \
    "$LINUX_PART" "$CRYPT_NAME"

CRYPT_DEV="/dev/mapper/$CRYPT_NAME"
LUKS_UUID="$(cryptsetup luksUUID "$LINUX_PART")"

log_section 'Filesystems & mounts'

if [[ "$ENABLE_LVM" == true ]]; then
    pvcreate -ff -y "$CRYPT_DEV"
    vgcreate void "$CRYPT_DEV"
    lvcreate -y -L "$ROOT_LV_SIZE" -n root void
    lvcreate -y -L "$HOME_LV_SIZE" -n home void
    ROOT_DEVICE=/dev/mapper/void-root
    HOME_DEVICE=/dev/mapper/void-home
    ROOTFS_FLAGS='ro,noatime'

    case "$FILESYSTEM" in
        ext4)
            mkfs.ext4 -F -L Root "$ROOT_DEVICE"
            mkfs.ext4 -F -L Home "$HOME_DEVICE"
            ;;
        xfs)
            mkfs.xfs -f -L Root "$ROOT_DEVICE"
            mkfs.xfs -f -L Home "$HOME_DEVICE"
            ;;
    esac

    mount --mkdir -t "$FILESYSTEM" -o noatime "$ROOT_DEVICE" /mnt
    MNT_MOUNTED=true
    mount --mkdir -t "$FILESYSTEM" -o noatime "$HOME_DEVICE" /mnt/home
else
    # Btrfs uses one filesystem with separate root and home subvolumes.
    ROOT_DEVICE="$CRYPT_DEV"
    HOME_DEVICE="$CRYPT_DEV"
    BTRFS_OPTS='noatime,discard=async,compress=zstd:1'
    ROOTFS_FLAGS="ro,${BTRFS_OPTS},subvol=@"

    mkfs.btrfs -f -L Root "$CRYPT_DEV"
    mount --mkdir -t btrfs -o noatime,subvolid=5 "$CRYPT_DEV" /mnt
    btrfs subvolume create /mnt/@
    btrfs subvolume create /mnt/@home
    umount /mnt
    mount --mkdir -t btrfs -o "${BTRFS_OPTS},subvol=@" "$CRYPT_DEV" /mnt
    MNT_MOUNTED=true
    mount --mkdir -t btrfs -o "${BTRFS_OPTS},subvol=@home" "$CRYPT_DEV" /mnt/home
fi

# /boot stays on the encrypted root. The ESP is mounted at /boot/efi.
# mount --mkdir creates only the final directory, so /mnt/boot must exist first.
mkfs.vfat -F 32 -n BOOT "$EFI_PART"
mkdir -p /mnt/boot
mount --mkdir -t vfat -o umask=0077 "$EFI_PART" /mnt/boot/efi

log_section 'Base system installation'

# Copy the live ISO's XBPS trusted keys into the new root.
mkdir -p /mnt/var/db/xbps/keys
cp -a /var/db/xbps/keys/. /mnt/var/db/xbps/keys/

PACKAGES=(
    'base-files>=0.77' ncurses coreutils findutils diffutils libgcc
    dash bash grep gzip file sed gawk less util-linux which tar man-pages
    'mdocml>=1.13.3' shadow e2fsprogs btrfs-progs xfsprogs f2fs-tools dosfstools
    procps-ng tzdata pciutils usbutils iana-etc openssh
    kbd iproute2 iputils iw xbps nvi sudo wifi-firmware glibc-locales
    void-artwork traceroute ethtool kmod elogind eudev runit-void
    removed-packages cryptsetup
)
if [[ "$ENABLE_LVM" == true ]]; then
    PACKAGES+=(lvm2)
fi
xbps-install -y -S -R https://repo-default.voidlinux.org/current -r /mnt "${PACKAGES[@]}"

log_section 'Target configuration'

# fstab uses filesystem UUIDs and the options from the mounts above.
xgenfstab -U /mnt > /mnt/etc/fstab

# Copy the config file (if present) and append resolved runtime settings for
# chroot. The LUKS passphrase is never stored. Root password is left unset.
if [[ -f "$CONFIG_FILE" ]]; then
    cp "$CONFIG_FILE" /mnt/config
else
    : > /mnt/config
fi
{
    printf '\n# Resolved settings from install-void.sh\n'
    printf 'DISK=%q\n' "$DISK"
    printf 'EFI_PART=%q\n' "$EFI_PART"
    printf 'LINUX_PART=%q\n' "$LINUX_PART"
    printf 'LUKS_LABEL=%q\n' "$LUKS_LABEL"
    printf 'CRYPT_NAME=%q\n' "$CRYPT_NAME"
    printf 'LUKS_UUID=%q\n' "$LUKS_UUID"
    printf 'FILESYSTEM=%q\n' "$FILESYSTEM"
    printf 'ENABLE_LVM=%q\n' "$ENABLE_LVM"
    printf 'ROOT_DEVICE=%q\n' "$ROOT_DEVICE"
    printf 'HOME_DEVICE=%q\n' "$HOME_DEVICE"
    printf 'ROOTFS_FLAGS=%q\n' "$ROOTFS_FLAGS"
    printf 'HOSTNAME=%q\n' "$HOSTNAME"
} >> /mnt/config
chmod 600 /mnt/config

# Copy the chroot configuration script into the new system.
[[ -f "$SCRIPT_DIR/config.sh" ]] || fail "Missing $SCRIPT_DIR/config.sh"
cp "$SCRIPT_DIR/config.sh" /mnt/config.sh
chmod 700 /mnt/config.sh

log_section 'Completion'

printf 'Live-environment stage completed.\n'
printf 'Root is mounted at /mnt; EFI is mounted at /mnt/boot/efi; home is mounted at /mnt/home.\n'
printf 'Debug log saved to %s and /mnt/log.txt\n' "$HOST_LOG_FILE"
printf 'Entering chroot (/mnt). Run /config.sh inside the chroot.\n'

cleanup_logging
exec xchroot /mnt
