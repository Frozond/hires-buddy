#!/bin/bash
# Tests for the measurement tooling (no Swift involved).
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n scripts/hci-capture.sh
python3 -I -m unittest discover -s scripts/tests -p 'test_*.py' -v

# Smoke test: Ctrl-C (SIGINT) must stop the capture promptly and leave a non-empty file.
if [ -x /usr/bin/log ]; then
  tmp=$(mktemp -d)
  # a shell's background job starts with SIGINT ignored; reset it as a terminal's foreground job would have
  /usr/bin/perl -e '$SIG{INT} = $SIG{TERM} = "DEFAULT"; exec @ARGV' scripts/hci-capture.sh -d 30 -o "$tmp" >/dev/null 2>&1 &
  cpid=$!
  sleep 3
  kill -INT "$cpid"
  start=$SECONDS
  while kill -0 "$cpid" 2>/dev/null; do
    if [ $((SECONDS - start)) -gt 5 ]; then
      echo "FAIL: hci-capture.sh did not exit within 5 s of SIGINT"; kill -KILL "$cpid"; pkill -f "log stream --style compact" || true; exit 1
    fi
    sleep 0.2
  done
  f=$(ls "$tmp"/bt-*.log 2>/dev/null | head -1)
  [ -n "$f" ] && [ -s "$f" ] || { echo "FAIL: capture file empty or missing"; exit 1; }
  rm -rf "$tmp"
  echo "capture SIGINT smoke test: ok"
fi
