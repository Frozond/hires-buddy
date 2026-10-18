#!/bin/bash
# Capture bluetoothd + HiResBuddy unified-log events for a bug report.
# Usage: scripts/hci-capture.sh [-d seconds] [-o dir]
set -euo pipefail
dur=0; out="."
while getopts "d:o:h" o; do
  case $o in
    d) dur=$OPTARG ;;
    o) out=$OPTARG ;;
    *) echo "usage: $0 [-d seconds] [-o dir]"; exit 2 ;;
  esac
done
case "$dur" in ''|*[!0-9]*) echo "-d needs whole seconds" >&2; exit 2 ;; esac
mkdir -p "$out"
ts=$(date +%Y%m%d-%H%M%S)
log="$out/bt-$ts.log"
if [ -d /Applications/PacketLogger.app ]; then
  echo "PacketLogger found. For an HCI trace: open /Applications/PacketLogger.app,"
  echo "  File > New PacketLogger Trace, start your stream, then File > Save As"
  echo "  $out/bt-$ts.pklg  (next to the log; the report reads both)."
else
  echo "PacketLogger not installed (Additional Tools for Xcode); capturing the unified log only."
fi
if [ "$dur" -gt 0 ]; then when="$dur s"; else when="until Ctrl-C"; fi
echo "Writing $log ($when)"
# log(1) block-buffers into a file, so the tail of the capture only appears once it is stopped
# gracefully: after a 1 s pause we send it SIGINT (SIGTERM after 3 s more if it is still alive).
# A background job of a non-interactive shell starts with SIGINT ignored, and bash cannot un-ignore a
# signal that was ignored on entry, so perl resets the dispositions before exec. It also starts `log` in its
# own session (setsid): a keyboard Ctrl-C then reaches only this script, whose trap does the graceful stop
# instead of killing `log` on the spot with its buffer unflushed.
pred='(subsystem == "com.apple.bluetooth") OR (subsystem == "HiResBuddy")'
/usr/bin/perl -e 'use POSIX (); POSIX::setsid(); $SIG{INT} = $SIG{TERM} = "DEFAULT"; exec @ARGV' \
  /usr/bin/log stream --style compact --info --predicate "$pred" > "$log" &
pid=$!
sleeper=""
finish() {
  trap - INT TERM
  [ -n "$sleeper" ] && kill "$sleeper" 2>/dev/null || true
  sleep 1
  kill -INT "$pid" 2>/dev/null || true
  for _ in 1 2 3 4 5 6; do kill -0 "$pid" 2>/dev/null || break; sleep 0.5; done
  kill -0 "$pid" 2>/dev/null && kill -TERM "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}
trap 'finish; exit 0' INT TERM
if [ "$dur" -gt 0 ]; then
  sleep "$dur" & sleeper=$!
  wait "$sleeper" || true
else
  wait "$pid" || true
fi
finish
echo "Done: $log"
echo "Report: python3 $(dirname "$0")/hci-report.py $log"
