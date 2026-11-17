#!/usr/bin/env bash
# Sender: one tar stream per TCP listener, directories in stream 0, regular files bin-packed over 1..N.
# Runs as root in pgcopy-src against the read-only source PVC.
# Writes send.status 'ok <bytes> <seconds>' or 'fail <reason>'.
set -euo pipefail

ROOT="" PARALLEL="" BASE_PORT="" COMPRESS=none ZSTD_LEVEL=1 VERIFY=size OUT=/tmp/pgcopy
# kubectl port-forward dials localhost inside the pod, so loopback keeps other pods from reading PGDATA.
# Podman publishes to the container IP instead, so the local smoke test passes --bind 0.0.0.0.
BIND=127.0.0.1
# Runtime state, relative to pgdata: never copied. The dirs keep existing but arrive empty.
SKIP_FILES=(postmaster.pid postmaster.opts standby.signal recovery.signal recovery.conf)
EMPTY_DIRS=(pg_replslot pg_stat_tmp pg_dynshmem pg_notify pg_serial pg_snapshots pg_subtrans log)

usage() {
  echo "usage: send.sh --root /src --parallel N --base-port P" \
    "[--compress none|zstd] [--zstd-level L] [--verify size|sha256] [--bind IPV4] [--out DIR]" >&2
  exit 2
}

# Status is written via rename so the operator never polls a half-written file.
write_status() {
  mkdir -p "$OUT"
  printf '%s\n' "$*" >"$OUT/send.status.tmp"
  mv -f "$OUT/send.status.tmp" "$OUT/send.status"
}

die() {
  echo "send: $*" >&2
  write_status "fail $*"
  exit 1
}

on_exit() {
  local rc=$?
  [[ -e $OUT/send.status ]] || write_status "fail unexpected exit $rc"
}

parse_args() {
  while (($#)); do
    [[ $# -ge 2 ]] || usage
    case $1 in
      --root) ROOT=${2%/} ;;
      --parallel) PARALLEL=$2 ;;
      --base-port) BASE_PORT=$2 ;;
      --compress) COMPRESS=$2 ;;
      --zstd-level) ZSTD_LEVEL=$2 ;;
      --verify) VERIFY=$2 ;;
      --bind) BIND=$2 ;;
      --out) OUT=$2 ;;
      *) usage ;;
    esac
    shift 2
  done
  [[ -n $ROOT ]] || usage
  [[ $PARALLEL =~ ^[1-9][0-9]*$ ]] || die "--parallel must be a positive integer"
  if ! [[ $BASE_PORT =~ ^[1-9][0-9]*$ ]] || ((BASE_PORT + PARALLEL > 65535)); then die "bad --base-port"; fi
  [[ $COMPRESS == none || $COMPRESS == zstd ]] || die "--compress must be none or zstd"
  [[ $ZSTD_LEVEL =~ ^[1-9]$|^1[0-9]$ ]] || die "--zstd-level must be 1..19"
  [[ $VERIFY == size || $VERIFY == sha256 ]] || die "--verify must be size or sha256"
  # Strict, because the value is spliced into a socat address where a comma adds options.
  [[ $BIND =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || die "--bind must be an IPv4 address"
  [[ -d $ROOT ]] || die "--root $ROOT is not a directory"
  ROOT=$(cd "$ROOT" && pwd)
}

check_tools() {
  local t
  for t in tar socat pv find sort xargs sha256sum awk realpath readlink; do
    command -v "$t" >/dev/null || die "missing tool: $t"
  done
  [[ $COMPRESS == none ]] || command -v zstd >/dev/null || die "missing tool: zstd"
}

# A running or crashed cluster would give a torn copy; only a clean shutdown is safe.
# PGCOPY_SKIP_CONTROLDATA=1 exists solely for the local smoke test, which has no pg_control.
check_shutdown() {
  local bin state
  local -a found
  [[ -f $ROOT/pgdata/PG_VERSION ]] || die "$ROOT/pgdata/PG_VERSION not found, wrong --root?"
  if [[ ${PGCOPY_SKIP_CONTROLDATA:-} == 1 ]]; then
    echo "send: WARNING PGCOPY_SKIP_CONTROLDATA=1, cluster state not checked" >&2
    return
  fi
  bin=$(command -v pg_controldata || true)
  if [[ -z $bin ]]; then
    shopt -s nullglob
    found=(/usr/lib/postgresql/*/bin/pg_controldata)
    shopt -u nullglob
    ((${#found[@]})) || die "pg_controldata not found"
    bin=${found[0]}
  fi
  state=$(LC_ALL=C "$bin" "$ROOT/pgdata" | sed -n 's/^Database cluster state: *//p') ||
    die "pg_controldata failed on $ROOT/pgdata"
  [[ $state == "shut down" ]] || die "cluster state is '$state', expected 'shut down'"
}

# tar stores symlinks as links, so data on another volume would be dropped without an error.
# -m resolves dangling targets too: the WAL or tablespace PVC is not mounted in this pod.
check_volumes() {
  local root link
  local unsupported="separate WAL or tablespace volumes are not supported by this tool"
  [[ ! -L $ROOT/pgdata/pg_wal ]] || die "$ROOT/pgdata/pg_wal is a symlink: $unsupported"
  root=$(realpath -e -- "$ROOT") || die "cannot resolve $ROOT"
  shopt -s nullglob
  for link in "$ROOT"/pgdata/pg_tblspc/*; do
    [[ -L $link ]] || continue
    [[ $(realpath -m -- "$link") == "$root"/* ]] ||
      die "$link points outside $ROOT ($(readlink -- "$link")): $unsupported"
  done
  shopt -u nullglob
}

# find over ROOT with every exclusion pruned; extra args are the action for kept entries.
walk() {
  local f d
  local -a ex=(-path "$ROOT/lost+found")
  for f in "${SKIP_FILES[@]}"; do ex+=(-o -path "$ROOT/pgdata/$f"); done
  for d in "${EMPTY_DIRS[@]}"; do ex+=(-o -path "$ROOT/pgdata/$d/*"); done
  find "$ROOT" -mindepth 1 \( "${ex[@]}" \) -prune -o "$@"
}

# Format MUST stay byte-identical to recv.sh: the operator diffs the two files.
write_manifest() {
  walk \( -type d -printf '%y %m %U:%G 0 %P\n' \) \
    -o \( -type l -printf '%y %m %U:%G %s %P -> %l\n' \) \
    -o -printf '%y %m %U:%G %s %P\n' | LC_ALL=C sort
}

# One file per sha256sum call: each output line is then a single atomic pipe write under -P.
write_sha256() {
  (cd "$ROOT" && walk -type f -printf '%P\0' | xargs -0 -r -n 1 -P "$PARALLEL" sha256sum) |
    LC_ALL=C sort -k2
}

# Stream 0 gets every non-regular entry; regular files go largest first to the lightest bin.
build_lists() {
  local i min rec size path
  local -a load=()
  walk ! -type f -printf '%P\0' >"$OUT/list_0"
  for ((i = 1; i <= PARALLEL; i++)); do
    : >"$OUT/list_$i"
    load[i]=0
  done
  while IFS= read -r -d '' rec; do
    size=${rec%%$'\t'*} path=${rec#*$'\t'} min=1
    for ((i = 2; i <= PARALLEL; i++)); do if ((load[i] < load[min])); then min=$i; fi; done
    load[min]=$((load[min] + size))
    printf '%s\0' "$path" >>"$OUT/list_$min"
  done < <(walk -type f -printf '%s\t%P\0' | LC_ALL=C sort -z -t $'\t' -k1,1nr)
  for ((i = 1; i <= PARALLEL; i++)); do echo "send: stream $i payload ${load[i]} bytes" >&2; done
}

# Runs in its own background subshell; errexit is off so every PIPESTATUS element is seen.
send_stream() {
  local i=$1 c
  local -a st
  local -a tar_cmd=(tar --numeric-owner --no-recursion --null --verbatim-files-from
    -C "$ROOT" -T "$OUT/list_$i" -cf -)
  local -a pv_cmd=(pv -f -N "s$i" -i 10 -b -t -r -a)
  local -a sock_cmd=(socat -u - "TCP-LISTEN:$((BASE_PORT + i)),reuseaddr,bind=$BIND")
  set +e
  if [[ $COMPRESS == zstd ]]; then
    "${tar_cmd[@]}" | zstd -q -c -T1 "-$ZSTD_LEVEL" | "${pv_cmd[@]}" 2>>"$OUT/send.log" |
      "${sock_cmd[@]}"
  else
    "${tar_cmd[@]}" | "${pv_cmd[@]}" 2>>"$OUT/send.log" | "${sock_cmd[@]}"
  fi
  st=("${PIPESTATUS[@]}")
  echo "send: stream $i pipeline exit codes: ${st[*]}" >&2
  for c in "${st[@]}"; do ((c == 0)) || exit 1; done
}

# All streams run at once; tar -x creates missing parents and stream 0 fixes dir owner/mode.
send_all() {
  local i pid rc failed=0
  local -a pids=()
  for ((i = 0; i <= PARALLEL; i++)); do
    send_stream "$i" &
    pids+=($!)
  done
  for i in "${!pids[@]}"; do
    pid=${pids[i]}
    if wait "$pid"; then rc=0; else rc=$?; fi
    echo "send: stream $i exit $rc" >&2
    ((rc == 0)) || failed=$((failed + 1))
  done
  ((failed == 0)) || die "$failed of ${#pids[@]} streams failed"
}

main() {
  parse_args "$@"
  mkdir -p "$OUT"
  rm -f "$OUT/send.status" "$OUT/send.log" "$OUT/manifest.txt" "$OUT/sha256.txt" "$OUT"/list_*
  trap on_exit EXIT
  check_tools
  check_shutdown
  check_volumes
  write_manifest >"$OUT/manifest.txt"
  build_lists
  SECONDS=0
  send_all
  local secs=$SECONDS bytes
  if [[ $VERIFY == sha256 ]]; then write_sha256 >"$OUT/sha256.txt"; fi
  # Payload bytes (sum of regular file sizes), independent of --compress; matches recv.sh.
  bytes=$(awk '$1 == "f" { s += $4 } END { printf "%d", s }' "$OUT/manifest.txt")
  write_status "ok $bytes $secs"
  echo "send: ok $bytes bytes in ${secs}s" >&2
}

main "$@"
