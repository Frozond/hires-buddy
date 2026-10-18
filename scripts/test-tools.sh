#!/bin/bash
# Tests for the measurement tooling (no Swift involved).
set -euo pipefail
cd "$(dirname "$0")/.."
bash -n scripts/hci-capture.sh
python3 -I -m unittest discover -s scripts/tests -p 'test_*.py' -v

# Smoke tests: both a plain SIGINT to the script's pid and a keyboard-style SIGINT to its whole process
# group must stop the capture promptly and leave a non-empty file.
smoke_capture() {  # $1 = pid | group
  local mode=$1 tmp cpid start f
  tmp=$(mktemp -d)
  # A shell's background job starts with SIGINT ignored; reset it (and give the script its own process
  # group, as a terminal's foreground job has) the way a terminal would.
  /usr/bin/perl -e '$SIG{INT} = $SIG{TERM} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' \
    scripts/hci-capture.sh -d 30 -o "$tmp" >/dev/null 2>&1 &
  cpid=$!
  sleep 3
  if [ "$mode" = group ]; then kill -INT -- "-$cpid"; else kill -INT "$cpid"; fi
  start=$SECONDS
  while kill -0 "$cpid" 2>/dev/null; do
    if [ $((SECONDS - start)) -gt 5 ]; then
      echo "FAIL ($mode): hci-capture.sh did not exit within 5 s of SIGINT"
      kill -KILL "$cpid" 2>/dev/null || true
      rm -rf "$tmp"; return 1
    fi
    sleep 0.2
  done
  f=$(find "$tmp" -name 'bt-*.log' -size +0c | sed -n 1p)
  if [ -z "$f" ]; then
    echo "FAIL ($mode): capture file empty or missing"; rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
  echo "capture SIGINT smoke test ($mode): ok"
}
if [ -x /usr/bin/log ]; then
  smoke_capture pid
  smoke_capture group
fi
