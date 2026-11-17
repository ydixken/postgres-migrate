#!/usr/bin/env bash
# Bridges the sender pod's stream ports to the receiver pod's through this host:
# one kubectl port-forward per side, one socat per stream.
# Usage: tunnel.sh up|down|status. Written for bash 3.2 (macOS /bin/bash), no re-exec.
# Env: TUNNEL_SKIP_PORTFORWARD=1 uses already-published local ports, TUNNEL_TIMEOUT (s).
set -euo pipefail
shopt -s nullglob

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=scripts/config.env
. "$SCRIPT_DIR/config.env"

TUNNEL_SKIP_PORTFORWARD=${TUNNEL_SKIP_PORTFORWARD:-0}
TUNNEL_TIMEOUT=${TUNNEL_TIMEOUT:-60}

die() { echo "tunnel: $*" >&2; exit 1; }
warn() { echo "tunnel: $*" >&2; }

validate() {
  local v
  for v in PARALLEL BASE_PORT SRC_LOCAL_BASE DST_LOCAL_BASE TUNNEL_TIMEOUT; do
    case ${!v} in '' | *[!0-9]*) die "$v must be a non-negative integer, got '${!v}'" ;; esac
  done
  [ "$PARALLEL" -ge 1 ] || die "PARALLEL must be >= 1"
  if [ "$SRC_LOCAL_BASE" -le $((DST_LOCAL_BASE + PARALLEL)) ] && [ "$DST_LOCAL_BASE" -le $((SRC_LOCAL_BASE + PARALLEL)) ]; then
    die "local port ranges ${SRC_LOCAL_BASE}+${PARALLEL} and ${DST_LOCAL_BASE}+${PARALLEL} overlap"
  fi
}

need() {
  local t
  for t in "$@"; do command -v "$t" >/dev/null 2>&1 || die "required tool not found: $t"; done
}

listening() { lsof -nP -iTCP:"$1" -sTCP:LISTEN -t >/dev/null 2>&1; }

# Readiness is checked with lsof, never by connecting: each pod socat accepts exactly
# one connection, so a connect probe would consume and break that stream.
wait_listen() {
  local port=$1 pid=${2:-} deadline=$((SECONDS + TUNNEL_TIMEOUT))
  until listening "$port"; do
    if [ -n "$pid" ] && ! kill -0 "$pid" 2>/dev/null; then
      warn "process $pid exited before local port $port was listening"; return 1
    fi
    [ "$SECONDS" -lt "$deadline" ] || { warn "local port $port not listening after ${TUNNEL_TIMEOUT}s"; return 1; }
    sleep 0.2
  done
}

# Guards against PID reuse: only signal processes that are still ours.
owned() {
  local cmd
  cmd=$(ps -p "$1" -o command= 2>/dev/null) || return 1
  case $cmd in *socat*TCP:127.0.0.1* | *kubectl*port-forward*) return 0 ;; *) return 1 ;; esac
}

# $1 context, $2 namespace, $3 pod, $4 local base, $5 name
start_portforward() {
  local maps="" i pid
  for ((i = 0; i <= PARALLEL; i++)); do maps="$maps $(($4 + i)):$((BASE_PORT + i))"; done
  # shellcheck disable=SC2086 # maps is a list of plain port pairs
  nohup kubectl --context "$1" -n "$2" port-forward --address 127.0.0.1 "pod/$3" $maps \
    </dev/null >"$STATE_DIR/$5.log" 2>&1 &
  pid=$!
  echo "$pid" >"$STATE_DIR/$5.pid"
  for ((i = 0; i <= PARALLEL; i++)); do wait_listen $(($4 + i)) "$pid" || return 1; done
}

up() {
  need socat lsof
  local f i
  for f in "$STATE_DIR"/pf-*.pid "$STATE_DIR"/bridge-*.pid; do
    owned "$(cat "$f")" && die "tunnel already up ($f); run '$0 down' first"
    rm -f "$f"
  done
  if [ "$TUNNEL_SKIP_PORTFORWARD" = 1 ]; then
    for ((i = 0; i <= PARALLEL; i++)); do
      if ! wait_listen $((SRC_LOCAL_BASE + i)) || ! wait_listen $((DST_LOCAL_BASE + i)); then
        down; die "published ports not ready"
      fi
    done
  else
    need kubectl
    for ((i = 0; i <= PARALLEL; i++)); do
      ! listening $((SRC_LOCAL_BASE + i)) || die "local port $((SRC_LOCAL_BASE + i)) already in use"
      ! listening $((DST_LOCAL_BASE + i)) || die "local port $((DST_LOCAL_BASE + i)) already in use"
    done
    if ! start_portforward "$SRC_CONTEXT" "$SRC_NS" pgcopy-src "$SRC_LOCAL_BASE" pf-src ||
      ! start_portforward "$DST_CONTEXT" "$DST_NS" pgcopy-dst "$DST_LOCAL_BASE" pf-dst; then
      down; die "port-forward failed, see $STATE_DIR/pf-*.log"
    fi
  fi
  for ((i = 0; i <= PARALLEL; i++)); do
    nohup socat -u "TCP:127.0.0.1:$((SRC_LOCAL_BASE + i))" "TCP:127.0.0.1:$((DST_LOCAL_BASE + i))" \
      </dev/null >"$STATE_DIR/bridge-$i.log" 2>&1 &
    echo $! >"$STATE_DIR/bridge-$i.pid"
  done
  echo "tunnel up: $((PARALLEL + 1)) streams, state in $STATE_DIR"
}

# Returns non-zero if any recorded process survives SIGTERM and SIGKILL.
stop_pid() {
  local pid=$1 deadline=$((SECONDS + 10))
  owned "$pid" || return 0
  kill "$pid" 2>/dev/null || true
  while owned "$pid" && [ "$SECONDS" -lt "$deadline" ]; do sleep 0.2; done
  owned "$pid" && kill -9 "$pid" 2>/dev/null && sleep 0.5
  ! owned "$pid"
}

down() {
  local f rc=0
  for f in "$STATE_DIR"/pf-*.pid "$STATE_DIR"/bridge-*.pid; do
    if stop_pid "$(cat "$f")"; then rm -f "$f"; else warn "pid $(cat "$f") from $f still running"; rc=1; fi
  done
  return "$rc"
}

status() {
  local f pid state any=0
  for f in "$STATE_DIR"/pf-*.pid "$STATE_DIR"/bridge-*.pid; do
    any=1
    pid=$(cat "$f")
    if owned "$pid"; then state=running; else state=exited; fi
    printf '%-10s %-7s %s\n' "$(basename "$f" .pid)" "$pid" "$state"
  done
  [ "$any" = 1 ] || echo "no tunnel processes recorded in $STATE_DIR"
}

main() {
  validate
  mkdir -p "$STATE_DIR"
  case ${1:-} in
    up) up ;;
    down) down && echo "tunnel down" ;;
    status) status ;;
    *) die "usage: $0 up|down|status" ;;
  esac
}

main "$@"
