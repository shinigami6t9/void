#!/usr/bin/env bash
# Interactive optional user-service installer for Void + Niri + Turnstile.
# Run as the normal desktop user: bash void-niri-user-services.sh
set -euo pipefail

info() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

[[ ${EUID:-$(id -u)} -ne 0 ]] || die 'Run this as your normal user, not with sudo.'
command -v sudo >/dev/null 2>&1 || die 'sudo is required.'
command -v xbps-install >/dev/null 2>&1 || die 'This script is for Void Linux (xbps-install not found).'

: "${HOME:?HOME is not set}"
SERVICE_DIR="$HOME/.config/service"
BIN_DIR="$HOME/.local/bin"
PIPEWIRE_CONF_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/pipewire/pipewire.conf.d"

cat <<'MENU'
Optional Niri / Turnstile services
---------------------------------
Choose one or more numbers separated by spaces. Press Enter for none.

  1) PipeWire audio + WirePlumber + PulseAudio compatibility
  2) Waybar
  3) Clipboard history (wl-clipboard + cliphist)
  4) wl-clip-persist service ONLY (does not install it; for your locally built binary)
  5) Blueman applet
  6) SwayNC notification daemon
  7) swaybg wallpaper service
  8) swayidle

These are installed/configured directly in ~/.config/service and ~/.config.
No staging/update directory is created.
MENU

read -r -p 'Select services (for example: 1 2 3 5): ' choices
[[ -n "${choices//[[:space:]]/}" ]] || { info 'Nothing selected; exiting.'; exit 0; }

selected=()
add_selected() {
    local value=$1 item
    for item in "${selected[@]:-}"; do
        [[ "$item" == "$value" ]] && return 0
    done
    selected+=("$value")
}

for choice in $choices; do
    case "$choice" in
        1|2|3|4|5|6|7|8) add_selected "$choice" ;;
        *) die "Invalid menu choice: $choice" ;;
    esac
done

packages=()
add_package() {
    local package=$1 existing
    for existing in "${packages[@]:-}"; do
        [[ "$existing" == "$package" ]] && return 0
    done
    packages+=("$package")
}

for choice in "${selected[@]}"; do
    case "$choice" in
        1) add_package pipewire; add_package wireplumber; add_package wireplumber-elogind ;;
        2) add_package Waybar ;;
        3) add_package wl-clipboard; add_package cliphist ;;
        5) add_package blueman ;;
        6) add_package SwayNotificationCenter ;;
        7) add_package swaybg ;;
        8) add_package swayidle ;;
        4) : ;; # wl-clip-persist is intentionally built/installed by the user.
    esac
done

if ((${#packages[@]})); then
    info "Installing selected packages: ${packages[*]}"
    sudo xbps-install -S "${packages[@]}"
fi

mkdir -p "$SERVICE_DIR"

# Save an existing run file before replacing it, rather than silently
# destroying a hand-written service configuration.
write_service() {
    local name=$1 run_file="$SERVICE_DIR/$1/run"
    mkdir -p "$SERVICE_DIR/$name"
    if [[ -e "$run_file" || -L "$run_file" ]]; then
        cp -a "$run_file" "$run_file.bak.$(date +%Y%m%d-%H%M%S)"
        warn "Backed up existing $run_file"
        rm -f "$run_file"
    fi
    cat > "$run_file"
    chmod 0755 "$run_file"
    info "Wrote $run_file"
}

link_config() {
    local source=$1 destination=$2
    [[ -e "$source" ]] || die "Expected configuration example missing: $source"
    mkdir -p "$(dirname "$destination")"
    if [[ -e "$destination" || -L "$destination" ]]; then
        local current
        current=$(readlink "$destination" 2>/dev/null || true)
        if [[ "$current" == "$source" ]]; then
            return 0
        fi
        mv "$destination" "$destination.bak.$(date +%Y%m%d-%H%M%S)"
        warn "Backed up existing $destination"
    fi
    ln -s "$source" "$destination"
}

# One small helper is shared by all services that need Niri's Wayland socket.
# It waits for the Niri environment to be written to Turnstile's envdir, then
# starts the application with that environment. The Niri startup hook is
# printed at the end of this script.
needs_wayland=0
for choice in "${selected[@]}"; do
    case "$choice" in
        2|3|4|5|6|7|8) needs_wayland=1 ;;
    esac
done

if ((needs_wayland)); then
    mkdir -p "$BIN_DIR"
    cat > "$BIN_DIR/turnstile-wait-wayland" <<'WAIT_WAYLAND'
#!/bin/sh
set -eu

: "${TURNSTILE_ENV_DIR:?This command must run as a Turnstile user service}"
[ "$#" -gt 0 ] || { echo "usage: turnstile-wait-wayland COMMAND [ARGS...]" >&2; exit 64; }

while :; do
    runtime_dir=$(cat "$TURNSTILE_ENV_DIR/XDG_RUNTIME_DIR" 2>/dev/null || true)
    display=$(cat "$TURNSTILE_ENV_DIR/WAYLAND_DISPLAY" 2>/dev/null || true)

    if [ -n "$display" ]; then
        case "$display" in
            /*) socket="$display" ;;
            *)
                [ -n "$runtime_dir" ] || runtime_dir="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
                socket="$runtime_dir/$display"
                ;;
        esac
        if [ -S "$socket" ]; then
            exec chpst -e "$TURNSTILE_ENV_DIR" "$@"
        fi
    fi
    sleep 1
done
WAIT_WAYLAND
    chmod 0755 "$BIN_DIR/turnstile-wait-wayland"
fi

for choice in "${selected[@]}"; do
    case "$choice" in
        1)
            link_config /usr/share/examples/wireplumber/10-wireplumber.conf \
                "$PIPEWIRE_CONF_DIR/10-wireplumber.conf"
            link_config /usr/share/examples/pipewire/20-pipewire-pulse.conf \
                "$PIPEWIRE_CONF_DIR/20-pipewire-pulse.conf"
            write_service pipewire <<'RUN'
#!/bin/sh
exec chpst -e "$TURNSTILE_ENV_DIR" pipewire
RUN
            ;;
        2)
            write_service waybar <<'RUN'
#!/bin/sh
exec "$HOME/.local/bin/turnstile-wait-wayland" waybar
RUN
            ;;
        3)
            write_service cliphist <<'RUN'
#!/bin/sh
exec "$HOME/.local/bin/turnstile-wait-wayland" wl-paste --watch cliphist store
RUN
            ;;
        4)
            write_service wl-clip-persist <<'RUN'
#!/bin/sh
exec "$HOME/.local/bin/turnstile-wait-wayland" wl-clip-persist --clipboard regular
RUN
            warn 'No package was installed for wl-clip-persist. Compile/install your own binary and make sure it is in PATH.'
            ;;
        5)
            write_service blueman-applet <<'RUN'
#!/bin/sh
exec "$HOME/.local/bin/turnstile-wait-wayland" blueman-applet
RUN
            warn 'The Blueman applet also needs the system Bluetooth daemon (bluetoothd) running.'
            ;;
        6)
            write_service swaync <<'RUN'
#!/bin/sh
exec "$HOME/.local/bin/turnstile-wait-wayland" swaync
RUN
            ;;
        7)
            write_service swaybg <<'RUN'
#!/bin/sh
exec "$HOME/.local/bin/turnstile-wait-wayland" swaybg -m fill -i "$HOME/.local/share/wallpapers/21.jpg"
RUN
            ;;
        8)
            write_service swayidle <<'RUN'
#!/bin/sh
exec "$HOME/.local/bin/turnstile-wait-wayland" swayidle -w
RUN
            ;;
    esac
done

cat <<'DONE'

Selected user services have been written directly to ~/.config/service/.
Selected PipeWire fragments have been linked into ~/.config/pipewire/pipewire.conf.d/.

If you selected any Wayland-dependent services, add this line to your Niri
config (inside the top-level config, not inside a binds block):

spawn-sh-at-startup "turnstile-update-runit-env XDG_RUNTIME_DIR=\"$XDG_RUNTIME_DIR\" WAYLAND_DISPLAY=\"$WAYLAND_DISPLAY\" DISPLAY=\"${DISPLAY:-}\""

The Wayland-dependent services wait for the Wayland socket, so they do not
need an sv restart in this startup hook. Remove the corresponding old
spawn-at-startup lines from Niri to avoid duplicate processes.

After selecting PipeWire, log out and back in (or start the pipewire service
from your current user-service supervisor). Check audio with:

  wpctl status
  pactl info    # requires pulseaudio-utils for the pactl client

Manage services with, for example:

  sv status ~/.config/service/waybar
  sv restart ~/.config/service/waybar
  sv down ~/.config/service/waybar
  sv up ~/.config/service/waybar

Note: the PipeWire option installs pipewire, wireplumber, and the elogind
WirePlumber integration. WirePlumber and pipewire-pulse are launched by
PipeWire through the Void-provided configuration fragments; they are not
separate runit services. The PulseAudio client utilities are pulled in by
Void's pipewire package.
DONE
