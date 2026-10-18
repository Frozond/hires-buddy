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
# gracefully: after a 1 s pause we send it SIGINT (SIGTERM after 3 s more, SIGKILL as a last resort).
# A background job of a non-interactive shell starts with SIGINT ignored, and bash cannot un-ignore a
# signal that was ignored on entry, so perl resets the dispositions before exec. It also starts `log` in its
# own session (setsid): a keyboard Ctrl-C then reaches only this script, whose trap does the graceful stop
# instead of killing `log` on the spot with its buffer unflushed. The flip side: nothing else stops `log`
# (closing the terminal sends SIGHUP to this script only), so every exit path goes through the EXIT trap,
# and the pid is kept in <dir>/.capture.pid so that a run after a SIGKILL can stop the orphan.
pidfile="$out/.capture.pid"
pid=""; sleeper=""; finished=""; launched=""

is_capture() {  # $1 = pid: alive and still our `log stream`, not a reused pid
  ps -p "$1" -o command= 2>/dev/null | grep -q 'log stream --style compact'
}
alive() { kill -0 "$1" 2>/dev/null; }
stop_log() {  # $1 = pid; graceful INT, then TERM, then KILL
  local p=$1 n
  kill -INT "$p" 2>/dev/null || true
  for n in 1 2 3 4 5 6; do alive "$p" || return 0; sleep 0.5; done
  kill -TERM "$p" 2>/dev/null || true
  for n in 1 2; do alive "$p" || return 0; sleep 0.5; done
  kill -KILL "$p" 2>/dev/null || true
}

if [ -f "$pidfile" ]; then
  old=$(sed -n 1p "$pidfile" 2>/dev/null || true)
  case "$old" in
    ''|*[!0-9]*) ;;
    *) if is_capture "$old"; then echo "Stopping a stale capture (pid $old) left by an earlier run"; stop_log "$old"; fi ;;
  esac
  rm -f "$pidfile" "$pidfile.tmp"
fi

read_pidfile() {  # prints the pid recorded by the launcher, waiting up to $1 s for the file
  local n=0 v
  while [ "$n" -lt $(( $1 * 10 )) ]; do
    v=$(sed -n 1p "$pidfile" 2>/dev/null || true)
    case "$v" in ''|*[!0-9]*) ;; *) echo "$v"; return 0 ;; esac
    sleep 0.1; n=$((n + 1))
  done
  return 1
}

finish() {
  [ -n "$finished" ] && return 0
  finished=1
  # Ignore (do not reset) the signals while stopping: a second Ctrl-C, a group signal or a hang-up must
  # not kill the script half-way through and orphan `log`.
  trap '' INT TERM HUP
  if [ -n "$sleeper" ]; then kill "$sleeper" 2>/dev/null || true; fi
  # Interrupted between the launch and `pid=$!`: the launcher has written (or is about to write) the file.
  if [ -z "$pid" ] && [ -n "$launched" ]; then pid=$(read_pidfile 3 || true); fi
  if [ -n "$pid" ]; then
    if alive "$pid"; then sleep 1; stop_log "$pid"; fi
    wait "$pid" 2>/dev/null || true
  fi
  rm -f "$pidfile" "$pidfile.tmp"
}
# Both traps are in place before `log` exists, so every exit path after the launch stops it.
trap 'finish' EXIT
trap 'exit 0' INT TERM HUP

pred='(subsystem == "com.apple.bluetooth") OR (subsystem == "HiResBuddy")'
# The launcher records its own pid (= the pid of `log` after exec) right after setsid, before exec, via a
# temporary file and a rename, so the pid file is never partial.
launched=1
HB_PIDFILE="$pidfile" /usr/bin/perl -e '
  use POSIX ();
  POSIX::setsid();
  my $f = $ENV{HB_PIDFILE}; delete $ENV{HB_PIDFILE};
  open(my $h, ">", "$f.tmp") or die "pid file: $!"; print $h "$$\n"; close($h);
  rename("$f.tmp", $f) or die "pid file: $!";
  $SIG{INT} = $SIG{TERM} = $SIG{HUP} = "DEFAULT";
  exec @ARGV or die "exec: $!"' \
  /usr/bin/log stream --style compact --info --predicate "$pred" > "$log" &
pid=$!
if ! read_pidfile 5 >/dev/null; then echo "log stream did not start" >&2; exit 1; fi
if [ "$dur" -gt 0 ]; then
  sleep "$dur" & sleeper=$!
  wait "$sleeper" || true
else
  wait "$pid" || true
fi
finish
echo "Done: $log"
echo "Report: python3 $(dirname "$0")/hci-report.py $log"
