#!/usr/bin/env bash
# Void Linux core setup: D-Bus + elogind + Turnstile.
# Also stages (but does NOT install or activate) Niri desktop user services.
# Run as your regular user: bash void-niri-turnstile-setup.sh
set -Eeuo pipefail
umask 077

info() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

[[ ${EUID:-$(id -u)} -ne 0 ]] || die 'Run this script as your regular user, not with sudo. It invokes sudo only for system changes.'
command -v sudo >/dev/null 2>&1 || die 'sudo is required.'
command -v xbps-install >/dev/null 2>&1 || die 'xbps-install was not found; this script is for Void Linux.'
command -v xbps-query >/dev/null 2>&1 || die 'xbps-query was not found.'

HOME_DIR=${HOME:?HOME is not set}
UPDATE_DIR="$HOME_DIR/.config/update"
CORE_DIR="$UPDATE_DIR/core"
SETUP_DIR="$UPDATE_DIR/setup"
USER_SERVICE_DIR="$HOME_DIR/.config/service"
TURNSTILED_CONF=/etc/turnstile/turnstiled.conf

info 'This script installs ONLY: dbus, elogind, and turnstile.'
info 'It enables the system dbus and turnstiled runit services.'
info 'elogind is installed for system-D-Bus activation; its runit service is deliberately not enabled.'
info "Active core user-service config: $USER_SERVICE_DIR"
info "Inactive desktop service templates: $SETUP_DIR"
sudo -v

# ---------------------------------------------------------------------------
# 1. Install only the core packages. No desktop/application packages are
#    installed, searched for, or checked by this script.
# ---------------------------------------------------------------------------
info 'Installing core packages: dbus, elogind, turnstile.'
sudo xbps-install -S dbus elogind turnstile

# ---------------------------------------------------------------------------
# 2. Configure Turnstile/elogind coexistence.
#    elogind owns XDG_RUNTIME_DIR, so Turnstile must not manage it.
# ---------------------------------------------------------------------------
info 'Setting manage_rundir = no in /etc/turnstile/turnstiled.conf.'
mkdir -p "$CORE_DIR"
cat > "$CORE_DIR/turnstiled.conf.fragment" <<'TURNSTILED_FRAGMENT'
# Apply/retain this setting when using elogind with Turnstile.
manage_rundir = no
TURNSTILED_FRAGMENT
if sudo test -e "$TURNSTILED_CONF"; then
    backup="$TURNSTILED_CONF.bak.$(date +%Y%m%d-%H%M%S)"
    sudo cp -a "$TURNSTILED_CONF" "$backup"
    info "Backed up existing Turnstile configuration to $backup"
else
    sudo install -D -m 0644 /dev/null "$TURNSTILED_CONF"
fi
sudo sh -c '
    file=$1
    if grep -Eq "^[[:space:]]*#?[[:space:]]*manage_rundir[[:space:]]*=" "$file"; then
        sed -i -E "s/^[[:space:]]*#?[[:space:]]*manage_rundir[[:space:]]*=.*/manage_rundir = no/" "$file"
    else
        printf "\nmanage_rundir = no\n" >> "$file"
    fi
' sh "$TURNSTILED_CONF"

# ---------------------------------------------------------------------------
# 3. Enable the system services.
# ---------------------------------------------------------------------------
enable_runit_service() {
    local name=$1 target="/etc/sv/$1" link="/var/service/$1"
    [[ -d "$target" ]] || die "Expected core runit service directory is missing: $target"

    if [[ -L "$link" ]]; then
        info "$name is already enabled."
    elif [[ -e "$link" ]]; then
        die "$link exists but is not a symlink; inspect it manually before continuing."
    else
        sudo ln -s "$target" "$link"
        info "Enabled $name."
    fi
}

enable_runit_service dbus
enable_runit_service turnstiled

# Important: on this setup elogind is activated by the system D-Bus. Enabling
# /var/service/elogind as well caused a second instance to be started.
ELOGIND_LINK=/var/service/elogind
if [[ -L "$ELOGIND_LINK" ]]; then
    elogind_target=$(readlink -f "$ELOGIND_LINK" 2>/dev/null || true)
    if [[ "$elogind_target" == /etc/sv/elogind ]]; then
        warn 'Disabling the elogind runit link so elogind is started by system-D-Bus activation only.'
        sudo sv down "$ELOGIND_LINK" >/dev/null 2>&1 || true
        sudo rm "$ELOGIND_LINK"
    else
        warn "$ELOGIND_LINK points to $elogind_target, not /etc/sv/elogind; leaving it untouched."
    fi
elif [[ -e "$ELOGIND_LINK" ]]; then
    warn "$ELOGIND_LINK exists but is not a symlink; leaving it untouched. Inspect it manually."
else
    info 'elogind runit service is not enabled; system-D-Bus activation will be used.'
fi

# Ask runit to bring up the two enabled system services now (or leave them
# running if already up). elogind is intentionally not started here.
sudo sv up dbus turnstiled >/dev/null 2>&1 || true

# ---------------------------------------------------------------------------
# 4. Create the CORE config bundle and activate its user D-Bus service.
# ---------------------------------------------------------------------------
info 'Creating the core config bundle under ~/.config/update/core.'
mkdir -p "$CORE_DIR/service/dbus" "$CORE_DIR/service/turnstile-ready" "$USER_SERVICE_DIR/dbus" "$USER_SERVICE_DIR/turnstile-ready"

for file in run check; do
    source_file="/usr/share/examples/turnstile/dbus.$file"
    [[ -e "$source_file" ]] || die "Turnstile D-Bus example is missing after installation: $source_file"
    ln -sfn "$source_file" "$CORE_DIR/service/dbus/$file"
    # Active Turnstile service points to the separately staged core config.
    active_file="$USER_SERVICE_DIR/dbus/$file"
    if [[ -e "$active_file" || -L "$active_file" ]]; then
        current_target=$(readlink "$active_file" 2>/dev/null || true)
        if [[ "$current_target" != "$CORE_DIR/service/dbus/$file" ]]; then
            backup="$active_file.bak.$(date +%Y%m%d-%H%M%S)"
            mv "$active_file" "$backup"
            warn "Existing $active_file backed up to $backup"
        fi
    fi
    ln -sfn "$CORE_DIR/service/dbus/$file" "$active_file"
done

cat > "$CORE_DIR/service/turnstile-ready/conf" <<'CONF'
# Keep the login from completing until the user D-Bus session bus is ready.
core_services="dbus"
CONF

active_ready_conf="$USER_SERVICE_DIR/turnstile-ready/conf"
if [[ -e "$active_ready_conf" || -L "$active_ready_conf" ]]; then
    current_target=$(readlink "$active_ready_conf" 2>/dev/null || true)
    if [[ "$current_target" != "$CORE_DIR/service/turnstile-ready/conf" ]]; then
        backup="$active_ready_conf.bak.$(date +%Y%m%d-%H%M%S)"
        mv "$active_ready_conf" "$backup"
        warn "Existing $active_ready_conf backed up to $backup"
    fi
fi
ln -sfn "$CORE_DIR/service/turnstile-ready/conf" "$active_ready_conf"

cat > "$CORE_DIR/README.txt" <<'CORE_README'
CORE CONFIG: elogind + D-Bus + Turnstile
========================================

Installed packages
------------------
- dbus
- elogind
- turnstile

Enabled system runit services
-----------------------------
- /var/service/dbus
- /var/service/turnstiled

elogind handling
----------------
elogind is installed but its runit service is deliberately NOT enabled.
This machine previously printed "elogind is already running" when its runit
service tried to start a second instance. The intended setup is system-D-Bus
activation of elogind.

Turnstile configuration
-----------------------
/etc/turnstile/turnstiled.conf has:
    manage_rundir = no

The same setting is recorded in turnstiled.conf.fragment in this bundle.

elogind owns XDG_RUNTIME_DIR; Turnstile must not manage it at the same time.

Active per-user D-Bus configuration
-----------------------------------
~/.config/service/dbus/run   -> this bundle's service/dbus/run
~/.config/service/dbus/check -> this bundle's service/dbus/check
~/.config/service/turnstile-ready/conf -> this bundle's service/turnstile-ready/conf

The dbus run/check files link to the examples shipped by the installed
Turnstile package. The turnstile-ready configuration waits for the user D-Bus
bus before login completes.

After running the script
------------------------
Log out of all sessions and log back in so Turnstile's PAM session integration
starts the per-user service supervisor. Check:
    echo "$XDG_RUNTIME_DIR"
    echo "$DBUS_SESSION_BUS_ADDRESS"
    test -S "$XDG_RUNTIME_DIR/bus" && echo "user D-Bus socket exists"
    sv status ~/.config/service/dbus

No Wayland application packages are installed by this script.
CORE_README

# ---------------------------------------------------------------------------
# 5. Stage OPTIONAL desktop service configs separately. Nothing in this
#    section installs packages or places these services in ~/.config/service.
# ---------------------------------------------------------------------------
info 'Staging optional desktop service templates under ~/.config/update/setup (inactive).'
mkdir -p \
    "$SETUP_DIR/service" \
    "$SETUP_DIR/bin" \
    "$SETUP_DIR/pipewire/pipewire.conf.d"

# Helper used by graphical service templates. It waits until Niri's Wayland
# socket is present in Turnstile's shared environment, then starts the command
# with that envdir applied.
cat > "$SETUP_DIR/bin/wait-for-wayland" <<'WAIT_HELPER'
#!/bin/sh
set -eu

: "${TURNSTILE_ENV_DIR:?This helper must run as a Turnstile-managed service}"
[ "$#" -gt 0 ] || { echo "usage: wait-for-wayland COMMAND [ARGS...]" >&2; exit 64; }

while :; do
    runtime_dir=$(cat "$TURNSTILE_ENV_DIR/XDG_RUNTIME_DIR" 2>/dev/null || true)
    wayland_display=$(cat "$TURNSTILE_ENV_DIR/WAYLAND_DISPLAY" 2>/dev/null || true)

    if [ -z "$runtime_dir" ]; then
        runtime_dir=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
    fi

    if [ -n "$wayland_display" ]; then
        case "$wayland_display" in
            /*) socket_path=$wayland_display ;;
            *)  socket_path=$runtime_dir/$wayland_display ;;
        esac
        if [ -S "$socket_path" ]; then
            exec chpst -e "$TURNSTILE_ENV_DIR" "$@"
        fi
    fi

    sleep 1
done
WAIT_HELPER
chmod 0755 "$SETUP_DIR/bin/wait-for-wayland"

write_wayland_service() {
    local service=$1
    shift
    local dir="$SETUP_DIR/service/$service"
    mkdir -p "$dir"
    {
        printf '%s\n' '#!/bin/sh' 'set -eu'
        printf 'exec "$HOME/.config/update/setup/bin/wait-for-wayland"'
        printf ' %q' "$@"
        printf '\n'
    } > "$dir/run"
    chmod 0755 "$dir/run"
}

# PipeWire is the one supervised audio service. The Void config fragments
# below tell PipeWire to spawn WirePlumber and pipewire-pulse in the documented
# order; do not create separate runit services for those child processes.
mkdir -p "$SETUP_DIR/service/pipewire"
cat > "$SETUP_DIR/service/pipewire/run" <<'PIPEWIRE_RUN'
#!/bin/sh
set -eu
: "${TURNSTILE_ENV_DIR:?This service must run under Turnstile}"

# elogind creates /run/user/UID. Use that path as a fallback if the variable
# has not yet been written into Turnstile's envdir by the graphical session.
runtime_dir=${XDG_RUNTIME_DIR:-/run/user/$(id -u)}
while [ ! -d "$runtime_dir" ]; do
    sleep 1
done
export XDG_RUNTIME_DIR="$runtime_dir"

# Wait for the Turnstile-managed user D-Bus socket before starting audio
# session policy components through PipeWire's configuration fragments.
while [ ! -S "$runtime_dir/bus" ]; do
    sleep 1
done

exec chpst -e "$TURNSTILE_ENV_DIR" pipewire
PIPEWIRE_RUN
chmod 0755 "$SETUP_DIR/service/pipewire/run"

write_wayland_service waybar waybar
write_wayland_service cliphist wl-paste --watch cliphist store
write_wayland_service wl-clip-persist wl-clip-persist --clipboard regular
write_wayland_service blueman-applet blueman-applet
write_wayland_service swaync swaync
write_wayland_service swayidle swayidle -w

mkdir -p "$SETUP_DIR/service/swaybg"
cat > "$SETUP_DIR/service/swaybg/run" <<'SWAYBG_RUN'
#!/bin/sh
set -eu
wallpaper="$HOME/.local/share/wallpapers/21.jpg"
while [ ! -r "$wallpaper" ]; do
    sleep 5
done
exec "$HOME/.config/update/setup/bin/wait-for-wayland" swaybg -m fill -i "$wallpaper"
SWAYBG_RUN
chmod 0755 "$SETUP_DIR/service/swaybg/run"

# These are intentionally staged symlinks. Their targets will appear when the
# user later installs PipeWire/WirePlumber; this script does not install them.
ln -sfn /usr/share/examples/wireplumber/10-wireplumber.conf \
    "$SETUP_DIR/pipewire/pipewire.conf.d/10-wireplumber.conf"
ln -sfn /usr/share/examples/pipewire/20-pipewire-pulse.conf \
    "$SETUP_DIR/pipewire/pipewire.conf.d/20-pipewire-pulse.conf"

cat > "$SETUP_DIR/niri-turnstile-startup.kdl" <<'NIRI_HOOK'
// Add this inside ~/.config/niri/config.kdl when you activate the staged
// services. Remove the matching old spawn-at-startup entries first.
// This updates Turnstile's shared service environment after Niri has created
// its Wayland socket, then restarts the staged graphical services.
spawn-sh-at-startup "turnstile-update-runit-env XDG_RUNTIME_DIR=\"$XDG_RUNTIME_DIR\" WAYLAND_DISPLAY=\"$WAYLAND_DISPLAY\" DISPLAY=\"${DISPLAY:-}\" XDG_CURRENT_DESKTOP=niri XDG_SESSION_TYPE=wayland NIRI_SOCKET=\"$NIRI_SOCKET\"; for svc in pipewire waybar cliphist wl-clip-persist blueman-applet swaync swaybg swayidle; do sv restart \"$HOME/.config/service/$svc\" >/dev/null 2>&1 || true; done"
NIRI_HOOK

cat > "$SETUP_DIR/README.txt" <<'SETUP_README'
OPTIONAL NIRI DESKTOP SERVICE TEMPLATES (INACTIVE)
==================================================

This directory contains templates only. The setup script does NOT:
- install PipeWire, WirePlumber, Waybar, cliphist, wl-clip-persist, Blueman,
  SwayNC, swaybg, swayidle, or any other desktop/application package;
- check whether any of those packages are installed or available;
- copy these service directories into ~/.config/service;
- add the Niri startup hook to your live Niri configuration.

Staged services
---------------
service/pipewire       PipeWire server
service/waybar         Waybar (waits for Niri's Wayland socket)
service/cliphist       wl-paste --watch cliphist store
service/wl-clip-persist wl-clip-persist --clipboard regular
service/blueman-applet Blueman applet
service/swaync         Sway Notification Center
service/swaybg         Wallpaper at ~/.local/share/wallpapers/21.jpg
service/swayidle       swayidle -w

WirePlumber and PulseAudio compatibility
-----------------------------------------
There are intentionally no separate runit services for WirePlumber or
pipewire-pulse. Void's recommended PipeWire config fragments make PipeWire
launch them in the correct order:

pipewire/pipewire.conf.d/10-wireplumber.conf
  -> /usr/share/examples/wireplumber/10-wireplumber.conf

pipewire/pipewire.conf.d/20-pipewire-pulse.conf
  -> /usr/share/examples/pipewire/20-pipewire-pulse.conf

These symlinks are intentionally dangling until the relevant packages are
installed. This script does not install those packages.

Later activation (after installing the packages yourself)
---------------------------------------------------------
1. Review these templates.
2. Copy only the service directories you want:

   mkdir -p ~/.config/service
   cp -an ~/.config/update/setup/service/. ~/.config/service/

3. Activate the PipeWire configuration fragments:

   mkdir -p ~/.config/pipewire/pipewire.conf.d
   cp -an ~/.config/update/setup/pipewire/pipewire.conf.d/. \
       ~/.config/pipewire/pipewire.conf.d/

4. Add niri-turnstile-startup.kdl to ~/.config/niri/config.kdl.
5. Remove the corresponding old Niri spawn-at-startup entries to avoid
   starting duplicate processes.
6. Log out and back in, or start/restart the user services manually.

The Niri startup hook publishes the runtime/Wayland environment into
Turnstile's envdir and restarts the graphical services. The wait-for-wayland
helper waits for the Niri socket before launching Wayland clients.
SETUP_README

info 'Core setup is complete.'
info "Core configuration: $CORE_DIR"
info "Optional inactive service templates: $SETUP_DIR"
info 'No optional desktop/application packages were installed or checked.'
info 'Log out of all sessions and log back in for Turnstile/PAM session startup.'
