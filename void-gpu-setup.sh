#!/bin/sh
# Void Linux GPU setup for Wayland compositors such as Niri and Hyprland.
# Target: x86_64 glibc when NVIDIA / 32-bit NVIDIA libraries are selected.

set -eu

# ------------------------------
# Configuration variables
# ------------------------------

modules=""
PRIMARY_GPU=""
HAS_NVIDIA="no"
HYBRID_LAPTOP="no"

# Most Intel systems use i915. Change to "xe" if your GPU uses the xe driver.
INTEL_MODULE="i915"

# ------------------------------
# Helpers
# ------------------------------

die() {
    printf 'ERROR: %s\n' "$*" >&2
    exit 1
}

info() {
    printf '\n==> %s\n' "$*"
}

ask_yes_no() {
    question=$1

    while :; do
        printf '%s [y/n]: ' "$question"
        IFS= read -r REPLY || die "Input interrupted."

        case "$REPLY" in
            y|Y|yes|YES|Yes) return 0 ;;
            n|N|no|NO|No)    return 1 ;;
            *) printf 'Please answer yes or no.\n' ;;
        esac
    done
}

add_modules() {
    [ -n "$1" ] || return 0

    if [ -n "$modules" ]; then
        modules="$modules,$1"
    else
        modules=$1
    fi
}

# ------------------------------
# Preflight checks (no changes)
# ------------------------------

[ "$(id -u)" -eq 0 ] || die "Run this script as root."
command -v xbps-install >/dev/null 2>&1 || die "xbps-install not found."
command -v xbps-uhelper >/dev/null 2>&1 || die "xbps-uhelper not found."
[ -r /etc/os-release ] || die "Cannot identify the operating system."

. /etc/os-release
[ "${ID:-}" = "void" ] || die "This script is intended for Void Linux."

# ------------------------------
# Collect all user input first
# ------------------------------

printf '\nGPU Hardware Configuration\n'
printf '%s\n' '--------------------------'
printf '%s\n' 'Select your primary / integrated GPU:'
printf '%s\n' '1) Intel'
printf '%s\n' '2) AMD'
printf '%s\n' '3) NVIDIA only'

while :; do
    printf 'Selection: '
    IFS= read -r choice || die "Input interrupted."

    case "$choice" in
        1|intel|Intel|INTEL)
            PRIMARY_GPU="intel"
            break
            ;;
        2|amd|AMD)
            PRIMARY_GPU="amd"
            break
            ;;
        3|nvidia|NVIDIA)
            PRIMARY_GPU="nvidia"
            HAS_NVIDIA="yes"
            break
            ;;
        *)
            printf 'Invalid selection.\n'
            ;;
    esac
done

if [ "$PRIMARY_GPU" != "nvidia" ]; then
    if ask_yes_no "Do you also have an NVIDIA GPU?"; then
        HAS_NVIDIA="yes"

        if ask_yes_no "Is this a hybrid-graphics laptop?"; then
            HYBRID_LAPTOP="yes"
        fi
    fi
fi

# ------------------------------
# Review configuration
# ------------------------------

printf '\nConfiguration summary\n'
printf '%s\n' '----------------------'
printf 'Primary GPU:    %s\n' "$PRIMARY_GPU"
printf 'NVIDIA present: %s\n' "$HAS_NVIDIA"
printf 'Hybrid laptop:  %s\n' "$HYBRID_LAPTOP"

if ! ask_yes_no "Proceed with GPU setup?"; then
    info "Cancelled; no changes were made."
    exit 0
fi

# NVIDIA proprietary driver and its 32-bit libraries are x86_64/glibc packages.
if [ "$HAS_NVIDIA" = "yes" ]; then
    xbps_arch=$(xbps-uhelper arch)
    [ "$xbps_arch" = "x86_64" ] ||
        die "NVIDIA setup here requires x86_64 glibc; detected architecture: $xbps_arch"
fi

# ------------------------------
# GPU installation functions
# ------------------------------

install_intel() {
    info "Installing Intel graphics stack"
    add_modules "$INTEL_MODULE"

    xbps-install -y \
        linux-firmware-intel \
        mesa-dri \
        vulkan-loader \
        mesa-vulkan-intel \
        intel-video-accel
}

install_amd() {
    info "Installing AMD graphics stack"
    add_modules "amdgpu"

    xbps-install -y \
        linux-firmware-amd \
        mesa-dri \
        vulkan-loader \
        mesa-vulkan-radeon \
        mesa-vaapi
}

install_nvidia() {
    info "Enabling NVIDIA and 32-bit repositories"

    # The regular multilib repo provides 32-bit dependencies;
    # multilib/nonfree provides nvidia-libs-32bit.
    xbps-install -y \
        void-repo-nonfree \
        void-repo-multilib \
        void-repo-multilib-nonfree

    xbps-install -S

    info "Installing NVIDIA driver and 32-bit libraries"

    # linux-headers is the meta-package for the standard Void linux kernel.
    # For linux-lts or linux-mainline, use the matching *-headers package.
    xbps-install -y \
        linux-headers \
        nvidia \
        nvidia-libs-32bit \
        vulkan-loader

    add_modules "nvidia,nvidia_modeset,nvidia_uvm,nvidia_drm"

    # Explicit DRM KMS setting for Wayland compositors.
    modprobe_conf="/etc/modprobe.d/nvidia-drm.conf"
    mkdir -p /etc/modprobe.d
    touch "$modprobe_conf"

    if ! grep -Eq '^[[:space:]]*options[[:space:]]+nvidia_drm[[:space:]].*modeset=1' "$modprobe_conf"; then
        printf '\n# Enable NVIDIA DRM kernel modesetting for Wayland\n' >> "$modprobe_conf"
        printf '%s\n' 'options nvidia_drm modeset=1' >> "$modprobe_conf"
    fi
}

install_hybrid() {
    info "Installing both integrated and NVIDIA graphics stacks"

    case "$PRIMARY_GPU" in
        intel) install_intel ;;
        amd)   install_amd ;;
        *)     die "Unsupported hybrid GPU combination." ;;
    esac

    install_nvidia
}

# ------------------------------
# Booster configuration
# ------------------------------

configure_booster() {
    config="/etc/booster.yaml"

    [ -n "$modules" ] || die "No GPU modules were selected."

    # Do not add a second YAML key. Merge an existing value manually first.
    if [ -f "$config" ] &&
       grep -Eq '^[[:space:]]*modules_force_load[[:space:]]*:' "$config"; then
        die "$config already contains modules_force_load. Merge these modules into that existing entry, then rerun the initramfs regeneration step."
    fi

    info "Installing Booster and selecting it as the initramfs generator"
    xbps-install -y booster
    xbps-alternatives -s booster

    [ -e "$config" ] || : > "$config"

    # Append; do not replace the existing Booster configuration.
    {
        printf '\n# GPU modules added by the GPU setup script\n'
        printf 'modules_force_load: %s\n' "$modules"
    } >> "$config"

    info "Added modules_force_load: $modules"

    # Void regenerates initramfs images through xbps-reconfigure.
    # For linux-lts or linux-mainline, use the matching kernel meta-package.
    xbps-reconfigure -f linux
}

# ------------------------------
# Installation dispatcher
# ------------------------------

case "$PRIMARY_GPU:$HAS_NVIDIA" in
    intel:no)
        install_intel
        ;;
    amd:no)
        install_amd
        ;;
    nvidia:yes)
        install_nvidia
        ;;
    intel:yes|amd:yes)
        install_hybrid
        ;;
    *)
        die "Unexpected GPU configuration: $PRIMARY_GPU:$HAS_NVIDIA"
        ;;
esac

# Configure Booster once, after all GPU functions have populated $modules.
configure_booster

# ------------------------------
# Completion
# ------------------------------

info "GPU setup completed."
printf 'Booster modules: %s\n' "$modules"
printf '\n%s\n' 'Reboot before starting Niri or Hyprland.'

if [ "$HAS_NVIDIA" = "yes" ]; then
    printf '\n%s\n' 'For NVIDIA offload, use prime-run before an application, e.g.:'
    printf '%s\n' '  prime-run glxinfo -B'
fi

if [ "$HYBRID_LAPTOP" = "yes" ]; then
    printf '\n%s\n' 'Hybrid laptop detected. Runtime power management is not configured by this script.'
fi
