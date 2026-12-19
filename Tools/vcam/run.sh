#!/bin/bash
# Start / stop a vcam-emulated Fujifilm camera for integration tests.
#
#   Tools/vcam/run.sh start [model] [vcam flags…]   # default model: fuji_x_t5; prints the camera IP
#   Tools/vcam/run.sh stop
#   Tools/vcam/run.sh log
#
# vcam binds to the IP of the interface that routes to 1.1.1.1 (with a VPN/TUN
# such as Surge enhanced mode that is the TUN address, e.g. 198.18.0.1). Both the
# host and the iOS Simulator can reach it.
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
BUILD="$HERE/.build"
VCAM="$BUILD/vcam"
LOG="$BUILD/vcam.log"
PIDFILE="$BUILD/vcam.pid"

listening_ip() {
  lsof -nP -iTCP:55740 -sTCP:LISTEN 2>/dev/null | awk 'NR==2 { n = split($9, a, ":"); print a[1] }'
}

stop() {
  if [ -f "$PIDFILE" ]; then
    kill "$(cat "$PIDFILE")" 2>/dev/null || true
    rm -f "$PIDFILE"
  fi
  pkill -f "$VCAM " 2>/dev/null || true
}

case "${1:-}" in
  start)
    [ -x "$VCAM" ] || "$HERE/build.sh" >&2
    stop
    model="${2:-fuji_x_t5}"
    shift; shift || true
    cd "$BUILD/src"
    # vcam logs to a tty; `script` gives it one so the log isn't block-buffered.
    nohup script -q "$LOG" "$VCAM" "$model" tcp --local-ip ${@+"$@"} </dev/null >/dev/null 2>&1 &
    echo $! > "$PIDFILE"
    for _ in $(seq 1 40); do
      ip="$(listening_ip)"
      if [ -n "$ip" ]; then echo "$ip"; exit 0; fi
      sleep 0.25
    done
    echo "vcam did not start listening; see $LOG" >&2
    exit 1
    ;;
  stop) stop ;;
  log) tr -d '\r' < "$LOG" ;;
  *) echo "usage: $0 start [model] [flags…] | stop | log" >&2; exit 2 ;;
esac
