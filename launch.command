#!/bin/sh
# Double-click in Finder to build the app from this checkout and start it. A copy that is already running is
# quit first, once the build has succeeded.
set -eu
cd "$(dirname "$0")"
trap '[ $? -eq 0 ] || echo "Not launched: see the messages above." >&2' EXIT

# The app can only install a driver it was bundled with, so build one when this Mac has none.
if [ ! -d /Library/Audio/Plug-Ins/HAL/HiResBuddy.driver ] && [ ! -d driver/build/HiResBuddy.driver ]; then
    driver/build.sh
fi

swift build -c release   # before quitting: a build that fails leaves the running copy alone

# A plain kill is the same as «Выход»: the app gives the headphones and the output back, then exits.
# That can take it about 90 s when the headphones are slow to return.
if pkill -x HiResBuddy; then
    echo "quitting the running copy"
    waited=0
    while pgrep -x HiResBuddy >/dev/null; do
        [ "$waited" -lt 100 ] || { echo "the running copy did not quit within 100 s" >&2; exit 1; }
        sleep 1
        waited=$((waited + 1))
    done
fi

scripts/bundle.sh
open build/HiResBuddy.app
echo "HiRes Buddy is in the menu bar (headphones icon). You can close this window."
