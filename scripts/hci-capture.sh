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
echo "Writing $log ${dur:+(}$([ "$dur" -gt 0 ] && echo "$dur s)" || echo "until Ctrl-C")"
pred='(subsystem == "com.apple.bluetooth") OR (subsystem == "HiResBuddy")'
if [ "$dur" -gt 0 ]; then
  log stream --style compact --info --predicate "$pred" > "$log" &
  pid=$!
  trap 'kill $pid 2>/dev/null || true' EXIT
  sleep "$dur"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  trap - EXIT
else
  trap 'echo; echo "stopped"' INT
  log stream --style compact --info --predicate "$pred" > "$log" || true
fi
echo "Done: $log"
echo "Report: python3 $(dirname "$0")/hci-report.py $log"
