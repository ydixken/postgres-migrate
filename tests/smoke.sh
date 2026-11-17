#!/usr/bin/env bash
# Local end-to-end test of send.sh, recv.sh and tunnel.sh with podman, no cluster.
# Rejection: send.sh must refuse a symlinked pg_wal or an outside tablespace before listening.
# Positive: copy a fake volume into 3 destinations, compared independently of the tools' manifests.
# Negative: kill one bridge socat mid-stream and require recv.status to report fail.
# Env: PARALLEL (default 3 here), COMPRESS, SMOKE_TIMEOUT (seconds, default 600),
# SRC_LOCAL_BASE and DST_LOCAL_BASE (config.env defaults) move the published host ports.
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# 3 file streams keep the port count small while still bin-packing several files.
export PARALLEL="${PARALLEL:-3}"
IMAGE=localhost/pgcopy-debug:smoke
# Preset to the locally built image; the smoke test never pulls from ghcr.
export DEBUG_IMAGE="${DEBUG_IMAGE:-$IMAGE}"
# shellcheck source-path=SCRIPTDIR/.. source=scripts/config.env
source "$REPO/scripts/config.env"
export STATE_DIR="${STATE_DIR}/smoke"
TIMEOUT="${SMOKE_TIMEOUT:-600}"
SRC_C=pgcopy-smoke-src
DST_C=pgcopy-smoke-dst
SRC_VOL=pgcopy-smoke-src
HUGE=pgdata/base/16384/16999
# Mirrors the exclusion contract of send.sh; matches find lines ("<path> -> ") and sha256sum lines.
EXCL_RE=' \./pgdata/((postmaster\.pid|postmaster\.opts|standby\.signal|recovery\.signal|recovery\.conf)( -> |$)|(pg_replslot|pg_stat_tmp|pg_dynshmem|pg_notify|pg_serial|pg_snapshots|pg_subtrans|log)/)'
PLANTED_EXCLUDED=(pgdata/postmaster.pid pgdata/postmaster.opts pgdata/standby.signal
  pgdata/pg_replslot/slot1 pgdata/pg_stat_tmp/global.stat pgdata/log/postgres.csv lost+found)
KEPT_EMPTY_DIRS=(pgdata/pg_replslot pgdata/pg_stat_tmp pgdata/log)
# shellcheck disable=SC2016 # expanded inside the container
SNAP='set -euo pipefail; cd "$1"
find . -mindepth 1 -path ./lost+found -prune -o -printf "%y %m %U:%G %p -> %l\n" | LC_ALL=C sort
find . -mindepth 1 -path ./lost+found -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0r sha256sum'

log() { printf '[smoke] %s\n' "$*" >&2; }
die() {
  log "FAIL: $*"
  exit 1
}

dump_log() {
  local out
  out=$(podman exec "$1" tail -n 60 "/tmp/$2.log" 2>/dev/null) || return 0
  log "last lines of $2.log in $1:"
  printf '%s\n' "$out" >&2
}

# Both sides on any failure: the side that reports first is often reacting to the other one.
on_exit() {
  local rc=$?
  if ((rc != 0)); then
    dump_log "$SRC_C" send
    dump_log "$DST_C" recv
  fi
  cleanup
  rm -rf "$WORK"
}

cleanup() {
  TUNNEL_SKIP_PORTFORWARD=1 bash "$REPO/scripts/tunnel.sh" down >/dev/null 2>&1 || true
  podman rm -f -t 0 "$SRC_C" "$DST_C" >/dev/null 2>&1 || true
  local v
  for v in $(podman volume ls -q --filter name=pgcopy-smoke-); do
    podman volume rm -f "$v" >/dev/null 2>&1 || true
  done
}

build_image() {
  log "building $IMAGE from $PG_IMAGE"
  podman build -q --build-arg PG_IMAGE="$PG_IMAGE" -t "$IMAGE" "$REPO/image" >/dev/null
}

# Data is generated inside the podman VM on a named volume so owners and modes are real.
make_source() {
  log "generating fake source volume"
  podman volume create "$SRC_VOL" >/dev/null
  podman run --rm -i -v "$SRC_VOL:/src" "$IMAGE" bash -s <<'EOF'
set -euo pipefail
cd /src
mkdir -p pgdata/base/1 pgdata/base/16384 pgdata/global pgdata/pg_wal/archive_status \
  pgdata/pg_tblspc pgdata/pg_replslot/slot1 pgdata/pg_stat_tmp pgdata/pg_notify \
  pgdata/pg_subtrans pgdata/log "other dir/nested/deeper" lost+found tblspc/ts1
echo 16 > pgdata/PG_VERSION
head -c 200M /dev/urandom > pgdata/base/16384/16400
head -c 120M /dev/urandom > pgdata/base/16384/16401
head -c 80M /dev/urandom > pgdata/base/16384/16402
head -c 50M /dev/urandom > pgdata/pg_wal/000000010000000000000001
head -c 8192 /dev/urandom > pgdata/global/pg_control
head -c 1M /dev/urandom > "other dir/nested/deeper/blob with space"
head -c 1M /dev/urandom > tblspc/ts1/16501
: > pgdata/base/1/empty
echo state > pgdata/pg_replslot/slot1/state
echo stat > pgdata/pg_stat_tmp/global.stat
echo line > pgdata/log/postgres.csv
echo 4242 > pgdata/postmaster.pid
echo opts > pgdata/postmaster.opts
: > pgdata/standby.signal
echo junk > lost+found/junk
ln -s ../pg_wal pgdata/base/wal-link
# Relative, so it resolves inside the volume and check_volumes must accept it.
ln -s ../../tblspc/ts1 pgdata/pg_tblspc/16500
chown -R 26:26 pgdata tblspc
chown 1234:5678 "other dir/nested/deeper/blob with space"
chmod 0700 pgdata pgdata/base/16384
chmod 0750 pgdata/global
chmod 0711 "other dir/nested"
chmod 0600 pgdata/base/16384/* pgdata/global/pg_control
chmod 0644 pgdata/PG_VERSION
EOF
}

# send.sh must die in check_volumes before it listens; timeout turns a regression into a failure, not a hang.
assert_rejected() {
  local link=$1 target=$2 res
  # shellcheck disable=SC2016 # expanded inside the container
  res=$(podman run --rm -e PGCOPY_SKIP_CONTROLDATA=1 -v "$REPO/scripts/pod:/opt/pgcopy:ro" "$IMAGE" bash -c '
    mkdir -p /r/pgdata/pg_tblspc && echo 16 >/r/pgdata/PG_VERSION && ln -s "$2" "/r/pgdata/$1" || exit
    timeout 30 bash /opt/pgcopy/send.sh --root /r --parallel 1 --base-port "$3" --out /o 2>/dev/null
    rc=$?
    echo "$rc $(cat /o/send.status)"' _ "$link" "$target" "$BASE_PORT") ||
    die "could not set up the rejection case for pgdata/$link"
  [[ $res == "1 fail "*"volumes are not supported"* ]] || die "send.sh did not reject pgdata/$link -> $target: $res"
  log "send.sh rejects pgdata/$link -> $target"
}

ports() { echo "$1-$(($1 + PARALLEL))"; }

# A publish that fails on one port leaves podman holding the ports before it until the
# podman machine restarts, so refuse to publish into a range with any taken port.
# tunnel.sh status validates first, so its port rules (integers, no overlap) apply here too.
assert_ports_free() {
  local name base p
  bash "$REPO/scripts/tunnel.sh" status >/dev/null || die "port settings rejected, see the tunnel: line above"
  for name in SRC_LOCAL_BASE DST_LOCAL_BASE; do
    base=${!name}
    ((base >= 1 && base + PARALLEL <= 65535)) || die "$name=$base: ports $base..$((base + PARALLEL)) out of range"
    for ((p = base; p <= base + PARALLEL; p++)); do
      ! (exec 3<>"/dev/tcp/127.0.0.1/$p") 2>/dev/null ||
        die "host port 127.0.0.1:$p ($name range) is in use: find the holder with" \
          "'lsof -nP -iTCP:$p -sTCP:LISTEN', stop it or set $name to a free range"
    done
  done
}

start_containers() {
  local tag=$1 k dst_vols=()
  podman rm -f -t 0 "$SRC_C" "$DST_C" >/dev/null 2>&1 || true
  assert_ports_free
  for k in 1 2 3; do
    podman volume create "pgcopy-smoke-$tag-d$k" >/dev/null
    dst_vols+=(-v "pgcopy-smoke-$tag-d$k:/dst/$k")
  done
  podman run -d --name "$DST_C" "${dst_vols[@]}" \
    -v "$REPO/scripts/pod:/opt/pgcopy:ro" \
    -p "127.0.0.1:$(ports "$DST_LOCAL_BASE"):$(ports "$BASE_PORT")" \
    "$IMAGE" sleep infinity >/dev/null
  podman run -d --name "$SRC_C" -e PGCOPY_SKIP_CONTROLDATA=1 \
    -v "$SRC_VOL:/src:ro" -v "$REPO/scripts/pod:/opt/pgcopy:ro" \
    -p "127.0.0.1:$(ports "$SRC_LOCAL_BASE"):$(ports "$BASE_PORT")" \
    "$IMAGE" sleep infinity >/dev/null
}

# Runs /opt/pgcopy/<role>.sh detached; /tmp/<role>.rc appears when it exits, whatever the outcome.
run_detached() {
  local c=$1 role=$2
  shift 2
  podman exec -d "$c" bash -c \
    'bash "/opt/pgcopy/$0.sh" "$@" >"/tmp/$0.log" 2>&1; echo $? >"/tmp/$0.rc"' "$role" "$@"
}

# Polls the container's own socket table, so no probe connection consumes a single-shot listener.
wait_listening() {
  local c=$1 role=$2 deadline=$((SECONDS + 60)) i pat tcp missing
  while :; do
    ! podman exec "$c" test -e "/tmp/$role.rc" || die "$role.sh exited before listening"
    tcp=$(podman exec "$c" sh -c 'cat /proc/net/tcp /proc/net/tcp6 2>/dev/null' || true)
    missing=0
    for ((i = 0; i <= PARALLEL; i++)); do
      printf -v pat ':%04X [0-9A-F]+:0000 0A' $((BASE_PORT + i))
      grep -Eq "$pat" <<<"$tcp" || missing=1
    done
    ((missing == 0)) && return 0
    ((SECONDS < deadline)) || die "$role.sh not listening on all ports after 60s"
    sleep 1
  done
}

start_copy() {
  run_detached "$DST_C" recv --dest /dst/1,/dst/2,/dst/3 --parallel "$PARALLEL" \
    --base-port "$BASE_PORT" --compress "$COMPRESS" --verify sha256 --bind 0.0.0.0 --out /tmp/pgcopy
  wait_listening "$DST_C" recv
  run_detached "$SRC_C" send --root /src --parallel "$PARALLEL" --base-port "$BASE_PORT" \
    --compress "$COMPRESS" --zstd-level "$ZSTD_LEVEL" --verify sha256 --bind 0.0.0.0 --out /tmp/pgcopy
  wait_listening "$SRC_C" send
  TUNNEL_SKIP_PORTFORWARD=1 bash "$REPO/scripts/tunnel.sh" up
}

wait_done() {
  local c=$1 role=$2 deadline=$((SECONDS + TIMEOUT))
  until podman exec "$c" test -e "/tmp/$role.rc"; do
    ((SECONDS < deadline)) || die "$role.sh did not finish within ${TIMEOUT}s"
    sleep 2
  done
}

# Prints the status line; an absent status file is a failure, never a pass.
status_of() {
  podman exec "$1" cat "/tmp/pgcopy/$2.status" 2>/dev/null || echo "missing $2.status"
}

rc_of() { podman exec "$1" cat "/tmp/$2.rc"; }

snapshot() { podman exec "$1" bash -c "$SNAP" _ "$2"; }

assert_dest() {
  local k=$1 expected=$2 actual p
  actual=$(snapshot "$DST_C" "/dst/$k")
  if [[ $expected != "$actual" ]]; then
    diff <(echo "$expected") <(echo "$actual") | head -n 40 >&2 || true
    die "dest $k differs from source minus exclusions"
  fi
  for p in "${PLANTED_EXCLUDED[@]}"; do
    podman exec "$DST_C" test ! -e "/dst/$k/$p" -a ! -L "/dst/$k/$p" || die "dest $k has excluded $p"
  done
  for p in "${KEPT_EMPTY_DIRS[@]}"; do
    podman exec "$DST_C" bash -c '[[ -d $1 && -z $(ls -A "$1") ]]' _ "/dst/$k/$p" ||
      die "dest $k: $p is not an empty directory"
  done
  podman exec "$DST_C" cat "/tmp/pgcopy/manifest_$k.txt" >"$WORK/manifest_$k.txt" ||
    die "dest $k: manifest_$k.txt missing"
  cmp -s "$WORK/manifest.txt" "$WORK/manifest_$k.txt" || die "dest $k: tool manifest differs from sender"
  log "dest $k matches source"
}

positive() {
  log "positive run: PARALLEL=$PARALLEL COMPRESS=$COMPRESS"
  start_containers pos
  start_copy
  local s r full expected p k
  wait_done "$DST_C" recv
  r=$(status_of "$DST_C" recv)
  log "recv.status: $r"
  # A sender whose listener never got a peer blocks until the timeout, so stop here.
  [[ $r == ok\ * ]] || die "recv.status is not ok"
  wait_done "$SRC_C" send
  TUNNEL_SKIP_PORTFORWARD=1 bash "$REPO/scripts/tunnel.sh" down
  s=$(status_of "$SRC_C" send)
  log "send.status: $s"
  [[ $s == ok\ * ]] || die "send.status is not ok"
  [[ $(rc_of "$SRC_C" send) == 0 && $(rc_of "$DST_C" recv) == 0 ]] || die "status ok but exit code non-zero"

  full=$(snapshot "$SRC_C" /src)
  for p in "${PLANTED_EXCLUDED[@]}"; do
    [[ $p == lost+found ]] && continue
    grep -qF " ./$p -> " <<<"$full" || die "source lacks planted $p, exclusion check would be vacuous"
  done
  expected=$(grep -Ev "$EXCL_RE" <<<"$full")
  grep -qF ' ./pgdata/PG_VERSION -> ' <<<"$expected" || die "expected snapshot lacks PG_VERSION"
  (($(grep -c '^f ' <<<"$expected") >= 8)) || die "expected snapshot has too few files"

  podman exec "$SRC_C" cat /tmp/pgcopy/manifest.txt >"$WORK/manifest.txt" || die "sender manifest missing"
  [[ -s "$WORK/manifest.txt" ]] || die "sender manifest is empty"
  for k in 1 2 3; do assert_dest "$k" "$expected"; done
}

# The bridge for stream 1 carries the largest file (greedy largest-first), so it is killed
# while that file is partially written; a finished file means the kill came too late.
negative() {
  log "negative run: adding 1GiB file, killing the stream 1 bridge mid-stream"
  podman run --rm -v "$SRC_VOL:/src" "$IMAGE" bash -c \
    "head -c 1G /dev/urandom > /src/$HUGE && chown 26:26 /src/$HUGE && chmod 0600 /src/$HUGE"
  start_containers neg
  start_copy
  local deadline=$((SECONDS + 120)) size=0 pids r
  until ((size > 0)); do
    ((SECONDS < deadline)) || die "huge file never started arriving"
    size=$(podman exec "$DST_C" stat -c %s "/dst/1/$HUGE" 2>/dev/null || echo 0)
  done
  pids=$(pgrep -f "socat -u TCP:127.0.0.1:$((SRC_LOCAL_BASE + 1)) " || true)
  [[ -n $pids && $pids != *$'\n'* ]] || die "expected exactly one bridge socat for stream 1, got: ${pids:-none}"
  kill "$pids"
  log "killed bridge pid $pids at $size bytes"
  wait_done "$DST_C" recv
  TUNNEL_SKIP_PORTFORWARD=1 bash "$REPO/scripts/tunnel.sh" down || die "tunnel.sh down failed with a dead bridge"
  size=$(podman exec "$DST_C" stat -c %s "/dst/1/$HUGE" 2>/dev/null || echo 0)
  ((size < 1073741824)) || die "negative run inconclusive: huge file completed before the kill"
  r=$(status_of "$DST_C" recv)
  log "recv.status: $r"
  log "send.status: $(status_of "$SRC_C" send)"
  [[ $r == fail* ]] || die "recv.status must be fail after a killed bridge"
  [[ $(rc_of "$DST_C" recv) != 0 ]] || die "recv.sh exited 0 after a killed bridge"
}

main() {
  command -v podman >/dev/null || die "podman not found"
  command -v socat >/dev/null || die "socat not found"
  WORK=$(mktemp -d "${TMPDIR:-/tmp}/pgcopy-smoke.XXXXXX")
  trap on_exit EXIT
  cleanup
  mkdir -p "$STATE_DIR"
  assert_ports_free
  build_image
  assert_rejected pg_tblspc/16500 /var/lib/postgresql/tablespaces/ts1
  assert_rejected pg_wal /var/lib/postgresql/wal/pg_wal
  make_source
  positive
  negative
  log "PASS"
}

main "$@"
