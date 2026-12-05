#!/usr/bin/env bash
set -Eeuo pipefail

# Void Linux installer - live environment stage (steps 1-11).
# This script is destructive. Review every input before confirming.

fail() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

trap 'status=$?; printf "\nInstaller stopped (exit %s). The target may be partially configured.\n" "$status" >&2' ERR

[[ $EUID -eq 0 ]] || fail "Run this script as root."

printf '\n=== Void Linux installation settings ===\n'
lsblk -d -o NAME,SIZE,MODEL,TYPE 2>/dev/null || true

read -r -p 'Target disk (example: /dev/sda or /dev/nvme0n1): ' DISK
[[ -b "$DISK" ]] || fail "Not a block device: $DISK"
DISK="$(readlink -f -- "$DISK")"
[[ "$(lsblk -dn -o TYPE "$DISK")" == 'disk' ]] || fail "Select a whole disk, not a partition."

read -r -p 'EFI partition size in GiB [1]: ' EFI_SIZE_GIB
EFI_SIZE_GIB=${EFI_SIZE_GIB:-1}
[[ "$EFI_SIZE_GIB" =~ ^[1-9][0-9]*$ ]] || fail 'EFI size must be a positive whole number of GiB.'

read -r -p 'Linux/LUKS partition size in GiB [0 = all remaining space]: ' LINUX_SIZE_GIB
LINUX_SIZE_GIB=${LINUX_SIZE_GIB:-0}
[[ "$LINUX_SIZE_GIB" =~ ^(0|[1-9][0-9]*)$ ]] || fail 'Linux size must be 0 or a positive whole number of GiB.'

read -r -p 'LUKS label [void-crypt]: ' LUKS_LABEL
LUKS_LABEL=${LUKS_LABEL:-void-crypt}
[[ "$LUKS_LABEL" =~ ^[A-Za-z0-9._-]{1,48}$ ]] || fail 'Use 1-48 letters, numbers, dots, underscores, or hyphens for the LUKS label.'

read -r -p 'LUKS mapper name [cryptroot]: ' CRYPT_NAME
CRYPT_NAME=${CRYPT_NAME:-cryptroot}
[[ "$CRYPT_NAME" =~ ^[A-Za-z0-9+_.-]{1,64}$ ]] || fail 'Invalid mapper name.'

read -r -p 'Filesystem (ext4, xfs, btrfs): ' FILESYSTEM
FILESYSTEM=${FILESYSTEM,,}
case "$FILESYSTEM" in
    ext4|xfs|btrfs) ;;
    *) fail 'Filesystem must be ext4, xfs, or btrfs.' ;;
esac

if [[ "$FILESYSTEM" != btrfs ]]; then
    read -r -p 'Root logical volume size (example: 40G): ' ROOT_LV_SIZE
    read -r -p 'Home logical volume size (example: 100G): ' HOME_LV_SIZE
    [[ "$ROOT_LV_SIZE" =~ ^[1-9][0-9]*[GgMmTt]$ ]] || fail 'Root LV size must look like 40G, 500M, or 1T.'
    [[ "$HOME_LV_SIZE" =~ ^[1-9][0-9]*[GgMmTt]$ ]] || fail 'Home LV size must look like 100G, 500M, or 1T.'
    ENABLE_LVM=true
else
    ROOT_LV_SIZE=''
    HOME_LV_SIZE=''
    ENABLE_LVM=false
fi

read -r -p 'Hostname [void]: ' HOSTNAME
HOSTNAME=${HOSTNAME:-void}
[[ "$HOSTNAME" =~ ^[A-Za-z0-9][A-Za-z0-9.-]{0,62}$ ]] || fail 'Invalid hostname.'

read -r -s -p 'LUKS passphrase: ' LUKS_PASSPHRASE
printf '\n'
read -r -s -p 'Confirm LUKS passphrase: ' LUKS_PASSPHRASE_CONFIRM
printf '\n'
[[ -n "$LUKS_PASSPHRASE" && "$LUKS_PASSPHRASE" == "$LUKS_PASSPHRASE_CONFIRM" ]] || fail 'LUKS passphrases are empty or do not match.'
unset LUKS_PASSPHRASE_CONFIRM

read -r -s -p 'Root account password: ' ROOT_PASSWORD
printf '\n'
read -r -s -p 'Confirm root account password: ' ROOT_PASSWORD_CONFIRM
printf '\n'
[[ -n "$ROOT_PASSWORD" && "$ROOT_PASSWORD" == "$ROOT_PASSWORD_CONFIRM" ]] || fail 'Root passwords are empty or do not match.'
unset ROOT_PASSWORD_CONFIRM

command -v openssl >/dev/null 2>&1 || fail 'openssl is required to create the root password hash.'
ROOT_PASSWORD_HASH="$(printf '%s' "$ROOT_PASSWORD" | openssl passwd -6 -stdin)"
unset ROOT_PASSWORD
[[ -n "$ROOT_PASSWORD_HASH" ]] || fail 'Could not create the root password hash.'

printf '\n=== Review ===\n'
printf 'Disk:          %s\nEFI size:      %s GiB\nLinux size:    %s GiB (0 means remaining space)\nLUKS label:    %s\nMapper name:   %s\nFilesystem:    %s\nLVM:           %s\nHostname:      %s\n' \
    "$DISK" "$EFI_SIZE_GIB" "$LINUX_SIZE_GIB" "$LUKS_LABEL" "$CRYPT_NAME" "$FILESYSTEM" "$ENABLE_LVM" "$HOSTNAME"
lsblk "$DISK"
printf '\nWARNING: ALL DATA AND PARTITIONS ON %s WILL BE DESTROYED.\n' "$DISK"
read -r -p "Type ERASE to continue: " CONFIRM
[[ "$CONFIRM" == ERASE ]] || fail 'Confirmation not given; nothing was changed.'
unset CONFIRM

# Live-environment prerequisites.
REQUIRED_COMMANDS=(sgdisk udevadm cryptsetup mkfs.vfat xbps-install lsblk)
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

# LUKS2 + Argon2id. SHA-512 is used for the LUKS keyslot AF splitter.
# 4194304 KiB = 4 GiB; cryptsetup treats this as a maximum and may lower it
# if the live system lacks enough available physical memory.
printf '%s' "$LUKS_PASSPHRASE" | cryptsetup luksFormat \
    --batch-mode \
    --type luks2 \
    --pbkdf argon2id \
    --hash sha512 \
    --pbkdf-memory 4194304 \
    --pbkdf-parallel 4 \
    --label "$LUKS_LABEL" \
    --key-file - \
    "$LINUX_PART"
# Open with discard + synchronous read/write handling, and store these flags
# persistently in the LUKS2 metadata for future activations.
printf '%s' "$LUKS_PASSPHRASE" | cryptsetup open \
    --type luks \
    --allow-discards \
    --perf-no_read_workqueue \
    --perf-no_write_workqueue \
    --persistent \
    --key-file - \
    "$LINUX_PART" "$CRYPT_NAME"
unset LUKS_PASSPHRASE

CRYPT_DEV="/dev/mapper/$CRYPT_NAME"
LUKS_UUID="$(cryptsetup luksUUID "$LINUX_PART")"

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

    mkdir -p /mnt /mnt/home
    mount -t "$FILESYSTEM" -o noatime "$ROOT_DEVICE" /mnt
    mount -t "$FILESYSTEM" -o noatime "$HOME_DEVICE" /mnt/home
else
    # Btrfs uses one filesystem with separate root and home subvolumes.
    ROOT_DEVICE="$CRYPT_DEV"
    HOME_DEVICE="$CRYPT_DEV"
    ROOTFS_FLAGS='ro,noatime,subvol=@'

    mkfs.btrfs -f -L Root "$CRYPT_DEV"
    mkdir -p /mnt
    mount -t btrfs -o noatime,subvolid=5 "$CRYPT_DEV" /mnt
    btrfs subvolume create /mnt/@
    btrfs subvolume create /mnt/@home
    umount /mnt
    mount -t btrfs -o noatime,subvol=@ "$CRYPT_DEV" /mnt
    mkdir -p /mnt/home
    mount -t btrfs -o noatime,subvol=@home "$CRYPT_DEV" /mnt/home
fi

# EFI System Partition is mounted at /boot for the planned UKI setup.
mkfs.vfat -F 32 -n BOOT "$EFI_PART"
mkdir -p /mnt/boot
mount -t vfat -o umask=0077 "$EFI_PART" /mnt/boot

# Copy the live ISO's XBPS trusted keys into the new root.
mkdir -p /mnt/var/db/xbps/keys
cp -a /var/db/xbps/keys/. /mnt/var/db/xbps/keys/

PACKAGES=(
    'base-files>=0.77' ncurses coreutils findutils diffutils libgcc
    dash bash grep gzip file sed gawk less util-linux which tar man-pages
    'mdocml>=1.13.3' shadow e2fsprogs btrfs-progs xfsprogs f2fs-tools dosfstools
    procps-ng tzdata pciutils usbutils iana-etc openssh NetworkManager
    kbd iproute2 iputils iw iwd xbps nvi sudo wifi-firmware glibc-locales
    void-artwork traceroute ethtool kmod elogind eudev runit-void
    removed-packages neovim booster ukify cryptsetup
)
if [[ "$ENABLE_LVM" == true ]]; then
    PACKAGES+=(lvm2)
fi
xbps-install -y -S -R https://repo-default.voidlinux.org/current -r /mnt "${PACKAGES[@]}"

xgenfstab -U /mnt > /mnt/etc/fstab

# Save non-secret install settings plus a SHA-512-crypt root password hash.
# The LUKS passphrase is never written to disk.
mkdir -p /mnt/root
{
    printf 'HOSTNAME=%q\n' "$HOSTNAME"
    printf 'FILESYSTEM=%q\n' "$FILESYSTEM"
    printf 'CRYPT_NAME=%q\n' "$CRYPT_NAME"
    printf 'LUKS_UUID=%q\n' "$LUKS_UUID"
    printf 'ROOT_DEVICE=%q\n' "$ROOT_DEVICE"
    printf 'ROOTFS_FLAGS=%q\n' "$ROOTFS_FLAGS"
    printf 'ENABLE_LVM=%q\n' "$ENABLE_LVM"
    printf 'ROOT_PASSWORD_HASH=%q\n' "$ROOT_PASSWORD_HASH"
} > /mnt/root/void-install.conf
chmod 600 /mnt/root/void-install.conf
unset ROOT_PASSWORD_HASH

# Copy the separate commands-to-run-inside-chroot script into the new system.
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
[[ -f "$SCRIPT_DIR/chroot-setup.sh" ]] || fail "Missing $SCRIPT_DIR/chroot-setup.sh"
cp "$SCRIPT_DIR/chroot-setup.sh" /mnt/root/chroot-setup.sh
chmod 700 /mnt/root/chroot-setup.sh

printf '\nLive-environment stage completed.\n'
printf 'Root is mounted at /mnt; EFI is mounted at /mnt/boot; home is mounted at /mnt/home.\n'
printf 'Next: xchroot /mnt, then run /root/chroot-setup.sh\n'
