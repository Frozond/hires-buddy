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
# gracefully: we send it SIGINT after a 1 s pause instead of killing it hard.
pred='(subsystem == "com.apple.bluetooth") OR (subsystem == "HiResBuddy")'
log stream --style compact --info --predicate "$pred" > "$log" &
pid=$!
stop() { sleep 1; kill -INT "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true; exit 0; }
trap stop INT TERM
if [ "$dur" -gt 0 ]; then
  sleep "$dur" & wait $!
  trap - INT TERM
  sleep 1; kill -INT "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null || true
else
  wait "$pid" || true
fi
echo "Done: $log"
echo "Report: python3 $(dirname "$0")/hci-report.py $log"
