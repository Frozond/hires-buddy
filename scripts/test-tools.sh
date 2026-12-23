#!/bin/bash
# Tests for the measurement tooling, check-doc-paths.py and driver/install.sh, and a syntax check of launch.command
# (no Swift involved).
set -euo pipefail
cd "$(dirname "$0")/.."
for script in launch.command scripts/hci-capture.sh scripts/fuzz.sh scripts/test-sanitized.sh; do bash -n "$script"; done
python3 -I -m unittest discover -s scripts/tests -p 'test_*.py' -v

# Smoke tests: a SIGINT to the script's pid, a keyboard-style SIGINT to its whole process group and a
# terminal hang-up (SIGHUP to the group) must stop the capture promptly, leave a non-empty file, remove the
# pid file and leave no `log stream` behind. A SIGKILLed capture leaves `log` running; the next run in the
# same directory must stop it.
log_stream_pids() { pgrep -f "log stream --style compact" | sort | tr '\n' ' ' || true; }

check_no_new_log_streams() {  # $1 = mode, $2 = pids before; prints and kills orphans started since
  local after p new=""
  after=$(log_stream_pids)
  for p in $after; do case " $2 " in *" $p "*) ;; *) new="$new $p" ;; esac; done
  [ -z "$new" ] && return 0
  echo "FAIL ($1): log stream processes before $(echo $2 | wc -w | tr -d ' '), after $(echo $after | wc -w | tr -d ' '); new:"
  for p in $new; do
    ps -o pid=,ppid=,pgid=,etime=,command= -p "$p" 2>/dev/null || true
    # an orphan (parent 1) is a leak whoever started it; kill it so the machine is left clean
    if [ "$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ')" = 1 ]; then kill -KILL "$p" 2>/dev/null || true; fi
  done
  return 1
}

wait_pidfile() {  # $1 = out dir; prints the pid once the launcher has written it (5 s max)
  local n=0 v
  while [ "$n" -lt 50 ]; do
    v=$(sed -n 1p "$1/.capture.pid" 2>/dev/null || true)
    case "$v" in ''|*[!0-9]*) ;; *) echo "$v"; return 0 ;; esac
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

start_capture() {  # $1 = out dir, $2 = seconds; sets cpid
  # A shell's background job starts with SIGINT ignored; reset it (and give the script its own process
  # group, as a terminal's foreground job has) the way a terminal would.
  /usr/bin/perl -e '$SIG{INT} = $SIG{TERM} = $SIG{HUP} = "DEFAULT"; setpgrp(0, 0); exec @ARGV' \
    scripts/hci-capture.sh -d "$2" -o "$1" >/dev/null 2>&1 &
  cpid=$!
}

kill_leftovers() {  # $1 = out dir: the capture script and its `log` (read from the pid file)
  local lpid
  kill -KILL "$cpid" 2>/dev/null || true
  lpid=$(cat "$1/.capture.pid" 2>/dev/null || true)
  if [ -n "$lpid" ]; then kill -KILL "$lpid" 2>/dev/null || true; fi
  rm -f "$1/.capture.pid"
}

wait_exit() {  # $1 = pid, $2 = seconds; fails if still alive
  local start=$SECONDS
  while kill -0 "$1" 2>/dev/null; do
    [ $((SECONDS - start)) -gt "$2" ] && return 1
    sleep 0.2
  done
  return 0
}

smoke_capture() {  # $1 = pid | group | hup | early (group SIGINT as soon as the pid file exists) | double
  local mode=$1 tmp f before lpid
  before=$(log_stream_pids)
  tmp=$(mktemp -d)
  start_capture "$tmp" 30
  if ! lpid=$(wait_pidfile "$tmp"); then
    echo "FAIL ($mode): no pid file within 5 s"; kill_leftovers "$tmp"; rm -rf "$tmp"; return 1
  fi
  [ "$mode" = early ] || sleep 3   # let `log` write something; `early` signals right at startup
  case $mode in
    group|early) kill -INT -- "-$cpid" ;;
    double) kill -INT -- "-$cpid"; sleep 0.3; kill -INT -- "-$cpid" 2>/dev/null || true ;;  # Ctrl-C twice
    hup)   kill -HUP -- "-$cpid" ;;
    *)     kill -INT "$cpid" ;;
  esac
  if ! wait_exit "$cpid" 5; then
    echo "FAIL ($mode): hci-capture.sh did not exit within 5 s of the signal"
    kill_leftovers "$tmp"; rm -rf "$tmp"; return 1
  fi
  f=$(find "$tmp" -name 'bt-*.log' -size +0c | sed -n 1p)
  if [ -z "$f" ] && [ "$mode" != early ]; then
    echo "FAIL ($mode): capture file empty or missing"; kill_leftovers "$tmp"; rm -rf "$tmp"; return 1
  fi
  if [ -z "$lpid" ] || [ -e "$tmp/.capture.pid" ] || kill -0 "$lpid" 2>/dev/null; then
    echo "FAIL ($mode): pid file missing during capture, left behind, or log ($lpid) still running"
    kill_leftovers "$tmp"; if [ -n "$lpid" ]; then kill -KILL "$lpid" 2>/dev/null || true; fi; rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
  check_no_new_log_streams "$mode" "$before" || return 1
  echo "capture smoke test ($mode): ok"
}

smoke_stale() {  # SIGKILL the script, then a new run in the same dir stops the orphaned `log`
  local tmp before lpid
  before=$(log_stream_pids)
  tmp=$(mktemp -d)
  start_capture "$tmp" 30
  if ! lpid=$(wait_pidfile "$tmp"); then
    echo "FAIL (stale): no pid file within 5 s"; kill_leftovers "$tmp"; rm -rf "$tmp"; return 1
  fi
  sleep 1
  kill -KILL "$cpid" 2>/dev/null || true
  wait "$cpid" 2>/dev/null || true
  if [ -z "$lpid" ] || ! kill -0 "$lpid" 2>/dev/null; then
    echo "FAIL (stale): expected an orphaned log ($lpid) after SIGKILL"; kill_leftovers "$tmp"; rm -rf "$tmp"; return 1
  fi
  start_capture "$tmp" 1
  if ! wait_exit "$cpid" 12; then
    echo "FAIL (stale): second run did not finish"; kill_leftovers "$tmp"; kill -KILL "$lpid" 2>/dev/null || true; rm -rf "$tmp"; return 1
  fi
  if kill -0 "$lpid" 2>/dev/null || [ -e "$tmp/.capture.pid" ]; then
    echo "FAIL (stale): orphaned log $lpid still running or pid file left"
    kill -KILL "$lpid" 2>/dev/null || true; kill_leftovers "$tmp"; rm -rf "$tmp"; return 1
  fi
  rm -rf "$tmp"
  check_no_new_log_streams stale "$before" || return 1
  echo "capture smoke test (stale pid file): ok"
}

if [ -x /usr/bin/log ]; then
  smoke_capture pid
  smoke_capture group
  smoke_capture hup
  smoke_capture early
  smoke_capture double
  smoke_stale
fi
