#!/bin/sh
# Installs the built driver into the HAL plug-ins folder and restarts coreaudiod. Run as root.
# Usage: install.sh [driver [requirement]]. Without arguments it installs build/HiResBuddy.driver, next to this
# script. The app names a copy that the user's other programs can change, so it adds the code requirement (codesign -R)
# that copy has to meet.
# Root cannot read ~/Downloads, ~/Desktop or ~/Documents (TCC): if the checkout lives there, copy this script and
# build/ elsewhere (e.g. /tmp) and run that copy.
set -eu
[ "$(id -u)" -eq 0 ] || { echo "run as root" >&2; exit 1; }
driver=${1:-$(dirname "$0")/build/HiResBuddy.driver}
requirement=${2:-}
hal=/Library/Audio/Plug-Ins/HAL
installed=$hal/HiResBuddy.driver
[ -d "$driver" ] || { echo "no driver at $driver: run driver/build.sh first" >&2; exit 1; }

# The new driver is copied and checked in a folder only root can open. Until it has passed, the old one stays.
work=$(mktemp -d "$hal/.HiResBuddy.XXXXXX")
finish() {
    if [ -e "$work/old" ] && [ ! -e "$installed" ]; then   # stopped between the two moves
        mv "$work/old" "$installed" || { echo "the old driver is still in $work/old" >&2; return; }
    fi
    rm -rf "$work"
}
trap finish EXIT
trap 'exit 1' HUP INT TERM
new=$work/HiResBuddy.driver
cp -R "$driver" "$new"
# codesign follows links, and what they lead to can change after the check.
[ -z "$(find "$new" -type l)" ] || { echo "the driver contains links: not installed" >&2; exit 1; }
codesign --verify --strict ${requirement:+-R="$requirement"} "$new"
chown -R root:wheel "$new"

if [ -e "$installed" ]; then mv "$installed" "$work/old"; fi
mv "$new" "$installed"
killall -9 coreaudiod || true   # launchd restarts it; absent is fine
echo "installed $installed"
