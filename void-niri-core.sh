#!/usr/bin/env bash
# Minimal Void Linux core for elogind + Turnstile + user D-Bus.
# Run as the normal desktop user: bash void-niri-core.sh
set -euo pipefail

info() { printf '\033[1;34m[INFO]\033[0m %s\n' "$*"; }
warn() { printf '\033[1;33m[WARN]\033[0m %s\n' "$*" >&2; }
die()  { printf '\033[1;31m[ERROR]\033[0m %s\n' "$*" >&2; exit 1; }

[[ ${EUID:-$(id -u)} -ne 0 ]] || die 'Run this as your normal user, not with sudo.'
command -v sudo >/dev/null 2>&1 || die 'sudo is required.'
command -v xbps-install >/dev/null 2>&1 || die 'This script is for Void Linux (xbps-install not found).'

: "${HOME:?HOME is not set}"
USER_SERVICES="$HOME/.config/service"
TURNSTILED_CONF="/etc/turnstile/turnstiled.conf"
DBUS_EXAMPLES="/usr/share/examples/turnstile"

info 'Installing only dbus, elogind, and turnstile.'
sudo xbps-install -S dbus elogind turnstile

info 'Configuring Turnstile to leave XDG_RUNTIME_DIR to elogind.'
sudo test -f "$TURNSTILED_CONF" || die "Missing $TURNSTILED_CONF after installing turnstile."
sudo cp -a "$TURNSTILED_CONF" "$TURNSTILED_CONF.bak.$(date +%Y%m%d-%H%M%S)"
if sudo grep -Eq '^[[:space:]]*#?[[:space:]]*manage_rundir[[:space:]]*=' "$TURNSTILED_CONF"; then
    sudo sed -i -E 's/^[[:space:]]*#?[[:space:]]*manage_rundir[[:space:]]*=.*/manage_rundir = no/' "$TURNSTILED_CONF"
else
    printf '\nmanage_rundir = no\n' | sudo tee -a "$TURNSTILED_CONF" >/dev/null
fi

info 'Enabling the system D-Bus and Turnstile runit services.'
for service in dbus turnstiled; do
    target="/etc/sv/$service"
    link="/var/service/$service"
    [[ -d "$target" ]] || die "Expected runit service directory not found: $target"
    if [[ -L "$link" ]]; then
        : # already enabled
    elif [[ -e "$link" ]]; then
        die "$link already exists and is not a symlink; inspect it manually."
    else
        sudo ln -s "$target" "$link"
    fi
done

# On this machine, enabling elogind's runit service caused a second instance
# to be started. Keep elogind installed and available through system D-Bus
# activation, but remove its standard runit link if it is present.
ELOGIND_LINK=/var/service/elogind
if [[ -L "$ELOGIND_LINK" ]] && [[ "$(readlink -f "$ELOGIND_LINK" 2>/dev/null || true)" == "/etc/sv/elogind" ]]; then
    warn 'Removing the elogind runit link; this setup uses system-D-Bus activation for elogind.'
    sudo sv down elogind >/dev/null 2>&1 || true
    sudo rm "$ELOGIND_LINK"
fi

info 'Linking Void-provided Turnstile D-Bus service files into your user services.'
[[ -f "$DBUS_EXAMPLES/dbus.run" ]] || die "Missing $DBUS_EXAMPLES/dbus.run"
[[ -f "$DBUS_EXAMPLES/dbus.check" ]] || die "Missing $DBUS_EXAMPLES/dbus.check"
mkdir -p "$USER_SERVICES/dbus"
ln -sfn "$DBUS_EXAMPLES/dbus.run" "$USER_SERVICES/dbus/run"
ln -sfn "$DBUS_EXAMPLES/dbus.check" "$USER_SERVICES/dbus/check"

info 'Starting the enabled system services now.'
sudo sv up dbus turnstiled >/dev/null 2>&1 || true

cat <<'DONE'

Core setup complete.

Installed: dbus, elogind, turnstile
Enabled system runit services: dbus, turnstiled
elogind: installed, not separately enabled under runit (system D-Bus activation)
Turnstile: manage_rundir = no
User D-Bus service:
  ~/.config/service/dbus/run   -> /usr/share/examples/turnstile/dbus.run
  ~/.config/service/dbus/check -> /usr/share/examples/turnstile/dbus.check

Log out of all sessions and log back in so PAM/Turnstile starts the user
service supervisor. Then start Niri from the TTY with:

  niri --session

Check the session from a Niri terminal with:

  echo "$XDG_RUNTIME_DIR"
  echo "$DBUS_SESSION_BUS_ADDRESS"
  test -S "$XDG_RUNTIME_DIR/bus" && echo 'user D-Bus socket is ready'

No optional desktop applications or user services were installed/configured.
DONE
