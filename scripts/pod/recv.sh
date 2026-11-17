#!/usr/bin/env bash
# Receiver: one TCP listener per stream, each stream fanned out to one tar per destination.
# Runs as root in pgcopy-dst. Writes recv.status 'ok <bytes> <seconds>' or 'fail <reason>'.
set -euo pipefail

DESTS=() PARALLEL="" BASE_PORT="" COMPRESS=none VERIFY=size OUT=/tmp/pgcopy
# Loopback is where kubectl port-forward dials, and it keeps other pods from injecting a stream.
BIND=127.0.0.1

usage() {
  die "usage: recv.sh --dest /dst/1,/dst/2,/dst/3 --parallel N --base-port P" \
    "[--compress none|zstd] [--verify size|sha256] [--bind IPV4] [--out DIR]"
}

# Status is written via rename so the operator never polls a half-written file.
write_status() {
  mkdir -p "$OUT"
  printf '%s\n' "$*" >"$OUT/recv.status.tmp"
  mv -f "$OUT/recv.status.tmp" "$OUT/recv.status"
}

die() {
  echo "recv: $*" >&2
  write_status "fail $*"
  exit 1
}

on_exit() {
  local rc=$?
  [[ -e $OUT/recv.status ]] || write_status "fail unexpected exit $rc"
}

parse_args() {
  while (($#)); do
    [[ $# -ge 2 ]] || usage
    case $1 in
      --dest) IFS=, read -ra DESTS <<<"$2" ;;
      --parallel) PARALLEL=$2 ;;
      --base-port) BASE_PORT=$2 ;;
      --compress) COMPRESS=$2 ;;
      --verify) VERIFY=$2 ;;
      --bind) BIND=$2 ;;
      --out) OUT=$2 ;;
      *) usage ;;
    esac
    shift 2
  done
  ((${#DESTS[@]})) || usage
  [[ $PARALLEL =~ ^[1-9][0-9]*$ ]] || die "--parallel must be a positive integer"
  [[ $BASE_PORT =~ ^[1-9][0-9]*$ ]] || die "--base-port must be a positive integer"
  ((BASE_PORT + PARALLEL <= 65535)) || die "--base-port + --parallel exceeds 65535"
  [[ $COMPRESS == none || $COMPRESS == zstd ]] || die "--compress must be none or zstd"
  [[ $VERIFY == size || $VERIFY == sha256 ]] || die "--verify must be size or sha256"
  # Strict, because the value is spliced into a socat address where a comma adds options.
  [[ $BIND =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "--bind must be an IPv4 address"
}

# Pruning is a separate explicit operator step; never extract over existing data.
check_dests() {
  local d entries
  for d in "${DESTS[@]}"; do
    [[ -d $d ]] || die "destination $d is not a directory"
    # An unreadable directory lists nothing, so a failed find must not pass as empty.
    entries=$(find "$d" -mindepth 1 -maxdepth 1 ! -name lost+found -print -quit) ||
      die "cannot list destination $d"
    [[ -z $entries ]] || die "destination $d is not empty, prune first"
  done
}

# tar exiting 0 only means the data reached the page cache; ok must mean it is on disk.
sync_dests() {
  local d
  # Probe on /dev/null so a real I/O error on a destination is never mistaken for a missing -f.
  if sync -f /dev/null 2>/dev/null; then
    for d in "${DESTS[@]}"; do sync -f "$d" || die "sync -f $d failed"; done
  else
    sync || die "sync failed"
  fi
}

# Runs in its own background subshell; errexit is off so every PIPESTATUS element is seen.
run_stream() {
  local i=$1 port=$((BASE_PORT + $1)) k
  local -a fifos=() st
  set +e
  for k in "${!DESTS[@]}"; do fifos+=("$OUT/fifo/s${i}_d$((k + 1))"); done
  if [[ $COMPRESS == zstd ]]; then
    socat -u "TCP-LISTEN:$port,bind=$BIND,reuseaddr" - | pv -f -N "r$i" -i 10 -b -t -r -a 2>>"$OUT/recv.log" |
      zstd -d -q -c | tee "${fifos[@]}" >/dev/null
  else
    socat -u "TCP-LISTEN:$port,bind=$BIND,reuseaddr" - | pv -f -N "r$i" -i 10 -b -t -r -a 2>>"$OUT/recv.log" |
      tee "${fifos[@]}" >/dev/null
  fi
  st=("${PIPESTATUS[@]}")
  echo "recv: stream $i pipeline exit codes: ${st[*]}" >&2
  for k in "${st[@]}"; do ((k == 0)) || exit 1; done
}

# Starts every extractor before its feeder, then waits on each pid and records every exit code.
# The FIFO MUST be stdin (-f -): only then does GNU tar reassemble short network reads into full records.
receive_all() {
  local i k fifo pid rc failed=0
  local -a pids=() labels=()
  rm -rf "$OUT/fifo"
  mkdir -p "$OUT/fifo"
  for ((i = 0; i <= PARALLEL; i++)); do
    for k in "${!DESTS[@]}"; do
      fifo="$OUT/fifo/s${i}_d$((k + 1))"
      mkfifo "$fifo"
      tar -x --numeric-owner --same-owner -p -C "${DESTS[k]}" -f - <"$fifo" &
      pids+=($!) labels+=("tar s$i -> ${DESTS[k]}")
    done
    run_stream "$i" &
    pids+=($!) labels+=("stream $i pipeline")
  done
  for k in "${!pids[@]}"; do
    pid=${pids[k]}
    if wait "$pid"; then rc=0; else rc=$?; fi
    echo "recv: ${labels[k]} exit $rc" >&2
    ((rc == 0)) || failed=$((failed + 1))
  done
  rm -rf "$OUT/fifo"
  ((failed == 0)) || die "$failed of ${#pids[@]} processes failed"
}

# Format MUST stay byte-identical to send.sh: the operator diffs the two files.
write_manifest() {
  local root=$1
  find "$root" -mindepth 1 \( -path "$root/lost+found" -prune \) \
    -o \( -type d -printf '%y %m %U:%G 0 %P\n' \) \
    -o \( -type l -printf '%y %m %U:%G %s %P -> %l\n' \) \
    -o -printf '%y %m %U:%G %s %P\n' | LC_ALL=C sort
}

write_sha256() {
  local root=$1
  (cd "$root" && find . -mindepth 1 \( -path ./lost+found -prune \) -o -type f -printf '%P\0' |
    xargs -0 -r -n 64 -P "$PARALLEL" sha256sum) | LC_ALL=C sort -k2
}

# Destinations are checked in parallel; each job's exit code is checked like the streams.
write_manifests() {
  local k n pid failed=0
  local -a pids=()
  for k in "${!DESTS[@]}"; do
    n=$((k + 1))
    write_manifest "${DESTS[k]}" >"$OUT/manifest_$n.txt" &
    pids+=($!)
    if [[ $VERIFY == sha256 ]]; then
      write_sha256 "${DESTS[k]}" >"$OUT/sha256_$n.txt" &
      pids+=($!)
    fi
  done
  for pid in "${pids[@]}"; do wait "$pid" || failed=$((failed + 1)); done
  ((failed == 0)) || die "$failed manifest jobs failed"
}

main() {
  parse_args "$@"
  mkdir -p "$OUT"
  rm -f "$OUT/recv.status" "$OUT/recv.log" "$OUT"/manifest_*.txt "$OUT"/sha256_*.txt
  trap on_exit EXIT
  check_dests
  SECONDS=0
  receive_all
  sync_dests
  local secs=$SECONDS bytes
  write_manifests
  # Payload bytes (sum of regular file sizes), independent of --compress.
  bytes=$(awk '$1 == "f" { s += $4 } END { printf "%d", s }' "$OUT/manifest_1.txt")
  write_status "ok $bytes $secs"
  echo "recv: ok $bytes bytes in ${secs}s" >&2
}

main "$@"
