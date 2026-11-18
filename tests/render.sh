#!/usr/bin/env bash
# Self-checks of scripts/pgcopy.sh against stubs, no cluster needed: runtime PVC names land in
# the debug pods in volume order, stateful subcommands refuse to guess a kubectl context,
# assert_offline sees any active CNPG pod, read_status reports a vanished script as fail and
# retries a failing or hung kubectl boundedly, assert_tunnel_alive needs both port-forwards, an
# empty PULL_SECRET renders no imagePullSecrets, check_longhorn_space and check_node_memory count
# slots by Longhorn's and the scheduler's rules, preflight skips both once a cluster exists, and
# the datagen Job runs pgbench -I with PGBENCH_INIT_STEPS, refused unless made of dtgGvpf.
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
TMP=$(mktemp -d "${TMPDIR:-/tmp}/pgcopy-render.XXXXXX")
trap 'rm -rf "$TMP"' EXIT
# Both contexts start set and the gate checks clear them; DEBUG_IMAGE keeps renders off the ghcr default.
export SRC_CONTEXT=render-src DST_CONTEXT=render-dst DEBUG_IMAGE=localhost/pgcopy-debug:render
export STATE_DIR="$TMP/state" KUBECTL_LOG="$TMP/kubectl.calls" TUNNEL_SKIP_PORTFORWARD=0
# Stubs first on PATH, so no check can reach a real cluster and pod scripts run here see a fake ps.
export PATH="$TMP/bin:$PATH"
mkdir "$TMP/bin"
cat >"$TMP/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$KUBECTL_LOG"
[[ $* == "config current-context" ]] || exit 1
echo stub-ctx
EOF
cat >"$TMP/bin/ps" <<'EOF'
#!/usr/bin/env bash
eval "$PS_STUB"
EOF
chmod +x "$TMP/bin/kubectl" "$TMP/bin/ps"
# shellcheck source-path=SCRIPTDIR/.. source=scripts/pgcopy.sh
source "$REPO/scripts/pgcopy.sh"
# Short enough that failing stubs retry fast, long enough for a local stub call.
EXEC_TIMEOUT=2 EXEC_ATTEMPTS=3 EXEC_BACKOFF=0
OUT="$TMP/out"
mkdir "$OUT"

fail() {
  printf '[render] FAIL: %s\n' "$*" >&2
  exit 1
}

claims() { sed -n 's/^ *claimName: //p' <<<"$1" | tr '\n' ' '; }

# expect_die <error substring> <command...>; die exits only the subshell.
expect_die() {
  local want=$1 err
  shift
  if err=$("$@" 2>&1 >/dev/null); then fail "no error from: $*"; fi
  [[ $err == *"$want"* ]] || fail "wrong error for '$*': $err"
}

# expect_cli <exit code> <output substring> <kubectl calls, one per line> <subcommand...>
expect_cli() {
  local rc=$1 want=$2 calls=$3 out got=0
  shift 3
  : >"$KUBECTL_LOG"
  out=$("$REPO/scripts/pgcopy.sh" "$@" 2>&1) || got=$?
  [[ $got == "$rc" && $out == *"$want"* ]] || fail "pgcopy.sh $*: exit $got, expected $rc and '$want' in: $out"
  [[ $(<"$KUBECTL_LOG") == "$calls" ]] || fail "pgcopy.sh $*: kubectl calls: $(<"$KUBECTL_LOG")"
}

# Plain per-cluster variables, not an associative array: the operator host runs bash 3.2.
ACTIVE_SRC='' ACTIVE_DST='' HIBERNATED=True LIST_RC=0
# Shadows the PATH stub for sourced functions; kc always passes --context <ctx> -n <ns> first.
kubectl() {
  shift 4
  case "$*" in
    "get cluster "*" -o json")
      jq -n --arg s "$HIBERNATED" '{status: {conditions: [{type: "cnpg.io/hibernation", status: $s, reason: "Hibernated"}]}}' ;;
    "get pods -l cnpg.io/cluster="*",cnpg.io/podRole=instance -o name") ;;
    "get pods -l cnpg.io/cluster="*" --field-selector=status.phase!=Succeeded,status.phase!=Failed -o name")
      if [[ $4 == "cnpg.io/cluster=$SRC_CLUSTER" ]]; then printf '%s' "$ACTIVE_SRC"; else printf '%s' "$ACTIVE_DST"; fi
      return "$LIST_RC" ;;
    "exec pgcopy-"*" -- "*) shift 3; "$@" ;;
    *) echo "unexpected kubectl call: $*" >&2; return 1 ;;
  esac
}

# status_is <expected> <ps stub>: read_status of recv.sh while the pod's ps runs the stub.
status_is() {
  local out
  out=$(PS_STUB=$2 read_status dst recv) || fail "read_status failed with ps stub: $2"
  [[ $out == "$1" ]] || fail "read_status with ps stub '$2' printed '$out', expected '$1'"
}

for t in envsubst jq; do command -v "$t" >/dev/null || fail "$t not found"; done

out=$(render_checked debug-src.yaml SRC_PRIMARY_PVC=pg-src-2)
[[ $(claims "$out") == "pg-src-2 " ]] || fail "debug-src.yaml claims: '$(claims "$out")'"
[[ $out == *"namespace: $SRC_NS"* ]] || fail "debug-src.yaml lacks namespace $SRC_NS"

out=$(render_checked debug-dst.yaml DST_PVC_1=pg-dst-1 DST_PVC_2=pg-dst-2 DST_PVC_3=pg-dst-3)
[[ $(claims "$out") == "pg-dst-1 pg-dst-2 pg-dst-3 " ]] || fail "debug-dst.yaml claims: '$(claims "$out")'"
[[ $(render_checked debug-dst.yaml DST_PVC_1=pg-dst-1 DST_PVC_2=pg-dst-2 DST_PVC_3=pg-dst-3) == "$out" ]] ||
  fail "debug-dst.yaml renders differently on a second run"

expect_die "unrendered placeholders: \${SRC_PRIMARY_PVC}" render_checked debug-src.yaml
expect_die "unrendered placeholders: \${DST_PVC_3}" render_checked debug-dst.yaml DST_PVC_1=a DST_PVC_2=b
expect_die "bad runtime value 'SRC_PRIMARY_PVC='" render_checked debug-src.yaml SRC_PRIMARY_PVC=

for steps in "$PGBENCH_INIT_STEPS" dtGvp; do
  out=$(PGBENCH_INIT_STEPS=$steps render_checked datagen-job.yaml)
  [[ $(grep -A1 -- '- -I$' <<<"$out") == *"\"$steps\""* ]] || fail "datagen-job.yaml lacks -I $steps: $out"
done
PGBENCH_INIT_STEPS='dtg;vp' expect_die "PGBENCH_INIT_STEPS must be pgbench -I steps" validate_config
PGBENCH_INIT_STEPS='' expect_die "PGBENCH_INIT_STEPS must be pgbench -I steps" validate_config

for f in namespaces.yaml cluster-src.yaml cluster-dst.yaml datagen-job.yaml; do
  (render_checked "$f" >/dev/null) || fail "$f did not render cleanly"
done

gate="changes cluster state: set both SRC_CONTEXT and DST_CONTEXT"
# shellcheck disable=SC2086 # each entry is a subcommand and its arguments
for cmd in create datagen 'hibernate both' 'resume src' pull-secret debug-up 'prune --yes' copy debug-down verify; do
  SRC_CONTEXT='' DST_CONTEXT='' expect_cli 1 "$gate" "" $cmd
done
SRC_CONTEXT='' expect_cli 1 "$gate" "" prune --yes
DST_CONTEXT='' expect_cli 1 "$gate" "" prune --yes
# With both contexts set the gate passes, and prune's own --yes guard answers before kubectl.
expect_cli 1 "prune deletes all target data; rerun with --yes" "" prune
# Read-only subcommands still fall back to the current context.
SRC_CONTEXT='' DST_CONTEXT='' expect_cli 2 "src=stub-ctx/$SRC_NS dst=stub-ctx/$DST_NS" \
  $'config current-context\nconfig current-context' snapshot-facts

out=$(assert_offline "before copy" 2>&1) || fail "assert_offline refused two offline clusters: $out"
ACTIVE_DST=$'pod/pg-dst-1-join-x7k2p\npod/pg-dst-2'
expect_die "before copy: $DST_CLUSTER has active pods: pod/pg-dst-1-join-x7k2p pod/pg-dst-2" assert_offline "before copy"
ACTIVE_DST=''
ACTIVE_SRC=pod/pg-src-1
expect_die "before copy: $SRC_CLUSTER has active pods: pod/pg-src-1" assert_offline "before copy"
ACTIVE_SRC=''
LIST_RC=1
expect_die "after copy: cannot list the pods of $SRC_CLUSTER" assert_offline "after copy"
LIST_RC=0 HIBERNATED=False
expect_die "before copy: $SRC_CLUSTER is not hibernated" assert_offline "before copy"

# A present status file wins without asking ps.
echo 'ok 5 2' >"$OUT/recv.status"
status_is 'ok 5 2' 'exit 1'
rm "$OUT/recv.status"
status_is '' 'echo "S bash /opt/pgcopy/recv.sh --dest /dst/1"'
status_is 'fail recv.sh is not running and wrote no status' \
  'printf "Z bash /opt/pgcopy/recv.sh\nS bash /opt/pgcopy/send.sh\n"'
# A status written between the file check and ps is not mistaken for a crash.
status_is 'ok 7 1' "echo 'ok 7 1' >'$OUT/recv.status'"
rm "$OUT/recv.status"
if PS_STUB='exit 1' read_status dst recv >/dev/null 2>&1; then fail "read_status passed although ps failed"; fi

# A flaky API server: the first FLAKY_BAD calls fail, or hang with FLAKY_HANG=1, later ones run the
# pod script. A program, not a function, so a timeout signal reaches it as it reaches kubectl.
mkdir "$TMP/flaky"
cat >"$TMP/flaky/kubectl" <<'EOF'
#!/usr/bin/env bash
n=$(($(<"$FLAKY_COUNT") + 1))
echo "$n" >"$FLAKY_COUNT"
if ((n <= FLAKY_BAD)); then
  [[ $FLAKY_HANG != 1 ]] || exec sleep 20
  echo "stub: net/http: TLS handshake timeout" >&2
  exit 1
fi
shift 7 # --context <ctx> -n <ns> exec <pod> --
exec "$@"
EOF
chmod +x "$TMP/flaky/kubectl"
export FLAKY_COUNT="$TMP/flaky.count"

# flaky_refresh <failing calls> <hang 0|1>: refresh_status against the flaky stub, prints both statuses.
flaky_refresh() {
  echo 0 >"$FLAKY_COUNT"
  (
    unset -f kubectl
    export PATH="$TMP/flaky:$PATH" FLAKY_BAD=$1 FLAKY_HANG=$2
    refresh_status
    echo "$SEND_STATUS|$RECV_STATUS"
  )
}

echo 'ok 9 3' >"$OUT/send.status"
echo 'ok 9 3' >"$OUT/recv.status"
out=$(flaky_refresh 2 0 2>/dev/null) || fail "refresh_status gave up on 2 transient kubectl failures"
[[ $out == 'ok 9 3|ok 9 3' && $(<"$FLAKY_COUNT") == 4 ]] ||
  fail "after 2 transient failures: statuses '$out', $(<"$FLAKY_COUNT") kubectl calls, expected 4"
started=$SECONDS
out=$(flaky_refresh 1 1 2>/dev/null) || fail "refresh_status gave up after one hung kubectl exec"
[[ $out == 'ok 9 3|ok 9 3' && $((SECONDS - started)) -lt 15 ]] ||
  fail "after one hung exec: statuses '$out' after $((SECONDS - started))s, expected ok within 15s"
# Retries are bounded: a read that never succeeds still ends the copy, after EXEC_ATTEMPTS calls.
if err=$(EXEC_BACKOFF=1 flaky_refresh 99 0 2>&1 >/dev/null); then fail "refresh_status passed although kubectl always failed"; fi
[[ $err == *"cannot read send.status"* && $(<"$FLAKY_COUNT") == "$EXEC_ATTEMPTS" ]] ||
  fail "kubectl always failing: $(<"$FLAKY_COUNT") calls, expected $EXEC_ATTEMPTS: $err"
[[ $err == *"in 1s"* && $err == *"in 2s"* ]] || fail "backoff did not double from EXEC_BACKOFF=1: $err"
rm "$OUT/send.status" "$OUT/recv.status"

# assert_tunnel_alive parses the real `tunnel.sh status`, whose ps -p <pid> runs the stub with the pid in $2.
SEND_STATUS='' RECV_STATUS='' # fail_copy prints both
mkdir -p "$STATE_DIR"
echo 101 >"$STATE_DIR/pf-src.pid"
echo 102 >"$STATE_DIR/pf-dst.pid"
echo 103 >"$STATE_DIR/bridge-0.pid"
echo 104 >"$STATE_DIR/bridge-1.pid"
# shellcheck disable=SC2016 # the ps stub expands $2
pf_up='[[ $2 == 10[124] ]] && echo "kubectl port-forward pod/pgcopy"'
pf_dead="a kubectl port-forward of the tunnel exited during the copy"
# Bridges must not count either way: exited bridge-0 finished its stream, running bridge-1 has not.
out=$(PS_STUB=$pf_up assert_tunnel_alive 2>&1) || fail "assert_tunnel_alive refused two running port-forwards: $out"
# shellcheck disable=SC2016 # the ps stub expands $2
PS_STUB='[[ $2 == 101 ]] && echo "kubectl port-forward pod/pgcopy-src"' expect_die "$pf_dead" assert_tunnel_alive
# Nothing recorded, e.g. another STATE_DIR than tunnel.sh up used, is no proof of a live tunnel.
rm "$STATE_DIR"/*.pid
PS_STUB=$pf_up expect_die "$pf_dead" assert_tunnel_alive

# render_debug <PULL_SECRET> <manifest> <runtime values...>: a debug pod as debug-up renders it.
render_debug() {
  local doc
  doc=$(PULL_SECRET=$1 render_checked "${@:2}") || fail "$2 did not render with PULL_SECRET='$1'"
  [[ $doc == *"image: $DEBUG_IMAGE"* ]] || fail "$2 rendered without the debug container"
  printf '%s\n' "$doc"
}

# The debug image is public: no pull secret by default, and a configured one still lands in both pods.
# shellcheck disable=SC2086 # each entry is a manifest and its runtime values
for m in "debug-src.yaml SRC_PRIMARY_PVC=pg-src-2" "debug-dst.yaml DST_PVC_1=a DST_PVC_2=b DST_PVC_3=c"; do
  doc=$(render_debug '' $m)
  [[ $doc != *imagePullSecrets* ]] || fail "${m%% *} renders imagePullSecrets although PULL_SECRET is empty"
  doc=$(render_debug ghcr-pull $m)
  [[ $(grep -A1 'imagePullSecrets:' <<<"$doc") == *ghcr-pull* ]] || fail "${m%% *} lacks imagePullSecrets ghcr-pull"
done
PULL_SECRET='' expect_cli 0 skipped "" pull-secret
PULL_SECRET=ghcr-pull GHCR_USER='' expect_cli 1 "set GHCR_USER" "" pull-secret

# From here on kubectl serves only the Longhorn reads of check_longhorn_space lh-ctx.
kubectl() {
  case "$*" in
    "--context lh-ctx get storageclass $STORAGE_CLASS -o json")
      jq -n --arg p "$LH_PROVISIONER" --arg r "$LH_REPLICAS" '{provisioner: $p, parameters: {numberOfReplicas: $r}}' ;;
    "--context lh-ctx -n longhorn-system get settings.longhorn.io -o json") printf '%s\n' "$LH_SETTINGS" ;;
    "--context lh-ctx -n longhorn-system get nodes.longhorn.io -o json") printf '%s\n' "$LH_NODES" ;;
    *) echo "kubectl stub: unexpected call: $*" >&2; return 1 ;;
  esac
}

# lh_nodes <rows>: nodes.longhorn.io with one disk per [name, node schedulable, disk schedulable,
# storageMaximum, storageReserved, storageScheduled, storageAvailable] row, sizes in GiB.
lh_nodes() {
  jq -c 'def gib: . * 1073741824;
    def cond($ok): [{type: "Ready", status: "True"},
      {type: "Schedulable", status: (if $ok then "True" else "False" end)}];
    {items: map(. as [$name, $node, $disk, $max, $res, $sch, $av] | {
      metadata: {name: $name},
      spec: {allowScheduling: $node, disks: {disk0: {allowScheduling: $disk, storageReserved: ($res | gib)}}},
      status: {conditions: cond($node), diskStatus: {disk0: {conditions: cond($disk),
        storageMaximum: ($max | gib), storageScheduled: ($sch | gib), storageAvailable: ($av | gib)}}}})}' <<<"$1"
}

# longhorn_is <exit code> <yes|no|any: WARN> <nodes>: check_longhorn_space output lands in LH_OUT.
# A stub miss also exits 1, so it must never pass for the expected failure.
longhorn_is() {
  local rc=0 warned=no
  LH_OUT=$(LH_NODES=$3 check_longhorn_space lh-ctx 2>&1) || rc=$?
  [[ $LH_OUT != *WARN* ]] || warned=yes
  [[ $LH_OUT != *"kubectl stub:"* && $rc == "$1" && ($2 == any || $warned == "$2") ]] ||
    fail "check_longhorn_space: exit $rc, WARN $warned, expected exit $1, WARN $2: $LH_OUT"
}

# Fixtures are sized for 80Gi replicas, 150% over-provisioning and a 25% minimal-available floor;
# each disk takes min((max - reserved) * 1.5 - scheduled, available - max / 4) / 80 replicas.
PVC_SIZE=80Gi LH_PROVISIONER=driver.longhorn.io LH_REPLICAS=1
# An unrelated setting comes first, so a lookup that ignores the setting name fails.
LH_SETTINGS=$(jq -c -n '{items: [{metadata: {name: "replica-soft-anti-affinity"}, value: "false"},
  {metadata: {name: "storage-over-provisioning-percentage"}, value: "150"},
  {metadata: {name: "storage-minimal-available-percentage"}, value: "25"}]}')
# All 6 volumes fit only by concentrating on lh-1, and only through over-provisioning (480 GiB), so
# instances elsewhere run remote: WARN. lh-2 is under the floor, lh-3 and lh-4 refuse scheduling.
longhorn_is 0 yes "$(lh_nodes '[["lh-1", true, true, 1000, 0, 1020, 1000], ["lh-2", true, true, 1000, 0, 0, 300],
  ["lh-3", false, true, 1000, 0, 0, 1000], ["lh-4", true, false, 1000, 0, 0, 1000]]')"
slots6='(^|[^0-9])6([^0-9]|$)'
[[ $(grep lh-1 <<<"$LH_OUT") =~ $slots6 ]] || fail "no slot count 6 printed for lh-1: $LH_OUT"
# 2 + 2 + 2: every node keeps one source and one target instance's replica, all node-local.
longhorn_is 0 no "$(lh_nodes '[["lh-1", true, true, 1000, 0, 1340, 1000], ["lh-2", true, true, 1000, 0, 1340, 1000],
  ["lh-3", true, true, 1000, 0, 1340, 1000]]')"
# Per disk 4 + 4 + 2 = 10 replicas, 5 volumes of 2. Each shortcut tips it to 6 volumes: pooling the
# headroom (12.7), ignoring storageReserved (lh-3), the floor (lh-4) or scheduling (lh-5, lh-6).
LH_REPLICAS=2
short=$(lh_nodes '[["lh-1", true, true, 1000, 0, 1108, 1000], ["lh-2", true, true, 1000, 0, 1108, 1000],
  ["lh-3", true, true, 1000, 100, 1118, 1000], ["lh-4", true, true, 1000, 0, 0, 300],
  ["lh-5", false, true, 1000, 0, 0, 1000], ["lh-6", true, false, 1000, 0, 0, 1000]]')
longhorn_is 1 any "$short"
LH_PROVISIONER=rancher.io/local-path
longhorn_is 0 any "$short"
[[ $LH_OUT == *skipped* ]] || fail "check_longhorn_space did not say it skips a non-Longhorn StorageClass: $LH_OUT"

# From here on kubectl serves only the reads of check_node_memory mem-ctx.
kubectl() {
  case "$*" in
    "--context mem-ctx get nodes -o json") printf '%s\n' "$MEM_NODES" ;;
    "--context mem-ctx get pods -A --field-selector=status.phase!=Succeeded,status.phase!=Failed -o json")
      printf '%s\n' "$STUB_PODS" ;;
    *) echo "kubectl stub: unexpected call: $*" >&2; return 1 ;;
  esac
}

# mem_pods <rows>: pods from [node or null, [container requests], [init container requests]] rows.
mem_pods() {
  jq -c 'def ctrs: map({resources: {requests: {memory: .}}});
    {items: map(. as [$node, $app, $init] | {spec: {nodeName: $node, containers: ($app | ctrs), initContainers: ($init | ctrs)}})}' <<<"$1"
}

# mem_is <exit code> <clusters> <pods>: check_node_memory output lands in MEM_OUT.
mem_is() {
  local rc=0
  MEM_OUT=$(STUB_PODS=$3 check_node_memory mem-ctx "$2" 2>&1) || rc=$?
  [[ $MEM_OUT != *"kubectl stub:"* && $rc == "$1" ]] ||
    fail "check_node_memory $2: exit $rc, expected $1: $MEM_OUT"
}

# Three 2Gi nodes; n4 is huge but NoSchedule-tainted and n5 cordoned, so neither may count.
MEM_NODES=$(jq -c -n 'def node($n; $mem): {metadata: {name: $n}, spec: {},
    status: {allocatable: {memory: $mem}, conditions: [{type: "Ready", status: "True"}]}};
  {items: [node("n1"; "2Gi"), node("n2"; "2097152Ki"), node("n3"; "2Gi"),
    (node("n4"; "64Gi") | .spec.taints = [{key: "node-role.kubernetes.io/control-plane", effect: "NoSchedule"}]),
    (node("n5"; "64Gi") | .spec.unschedulable = true)]}')
PG_MEM_REQUEST=512Mi
# n1 sums its containers to 1.5Gi; n2 takes its largest init, not inits summed or added to the app; the
# pending pod has no node.
fits='[["n1", ["1073741824", "512Mi"], []], ["n2", ["256Mi"], ["1536Mi", "1536Mi"]], ["n3", ["100M"], []],
  [null, ["10Gi"], []]]'
mem_is 0 1 "$(mem_pods "$fits")"
[[ $(grep 'node n1:' <<<"$MEM_OUT") == *" 512 MiB"* ]] || fail "n1 not reported with 512 MiB free: $MEM_OUT"
[[ $(grep 'node n4:' <<<"$MEM_OUT") == *"not schedulable or tainted"* ]] || fail "n4 not reported as tainted: $MEM_OUT"
# Both clusters in one context need two slots on each of three nodes.
mem_is 1 2 "$(mem_pods "$fits")"
# The init container leaves n3 448Mi, so only two nodes fit and the tainted n4 must not fill in.
mem_is 1 1 "$(mem_pods '[["n1", ["1536Mi"], []], ["n2", ["256Mi"], ["1536Mi"]], ["n3", ["100Mi"], ["1600Mi"]]]')"
[[ $MEM_OUT == *"insufficient requestable memory in mem-ctx: 2 of 3"* ]] || fail "unexpected shortage message: $MEM_OUT"
# n3 alone has room for three instances, but they must land on distinct nodes.
mem_is 1 1 "$(mem_pods '[["n1", ["2Gi"], []], ["n2", ["2Gi"], []]]')"
PG_MEM_REQUEST=lots
mem_is 1 1 "$(mem_pods "$fits")"
[[ $MEM_OUT == *"bad memory quantity lots"* ]] || fail "bad PG_MEM_REQUEST not reported: $MEM_OUT"
PG_MEM_REQUEST=512Mi

# From here on the checks of cmd_preflight only report that they ran, and kubectl serves only the
# two cluster lookups, each answered by the PF_SRC or PF_DST stub body.
check_local_tools() { log "ran tools"; }
check_side() { log "ran side $1"; }
check_longhorn_space() { log "ran longhorn $1"; }
check_node_memory() { log "ran memory $1 $2"; }
kubectl() {
  case "$*" in
    "--context $SRC_CONTEXT -n $SRC_NS get cluster $SRC_CLUSTER --ignore-not-found -o name") eval "$PF_SRC" ;;
    "--context $DST_CONTEXT -n $DST_NS get cluster $DST_CLUSTER --ignore-not-found -o name") eval "$PF_DST" ;;
    *) echo "kubectl stub: unexpected call: $*" >&2; return 1 ;;
  esac
}

# preflight_is <exit code> <src lookup> <dst lookup> <ran lines>: cmd_preflight output lands in PF_OUT.
preflight_is() {
  local rc=0 ran
  PF_OUT=$(PF_SRC=$2 PF_DST=$3 cmd_preflight 2>&1) || rc=$?
  ran=$(sed -n 's/^\[pgcopy\] ran //p' <<<"$PF_OUT")
  [[ $PF_OUT != *"kubectl stub:"* && $rc == "$1" && $ran == "$4" ]] ||
    fail "cmd_preflight: exit $rc, expected $1 after running '$4': $PF_OUT"
}

absent=':' exists='echo cluster.postgresql.cnpg.io/x'
basic=$'tools\nside render-src\nside render-dst'
skip_msg() { echo "[pgcopy] SKIP capacity checks: cluster $1 already exists in $2; they apply before create"; }
preflight_is 0 "$absent" "$absent" "$basic"$'\nlonghorn render-src\nlonghorn render-dst\nmemory render-src 1\nmemory render-dst 1'
[[ $PF_OUT != *SKIP* && $PF_OUT == *"preflight ok"* ]] || fail "preflight with no clusters: $PF_OUT"
preflight_is 0 "$exists" "$absent" "$basic"
[[ $PF_OUT == *"$(skip_msg "$SRC_CLUSTER" "render-src/$SRC_NS")"* && $PF_OUT == *"preflight ok"* ]] ||
  fail "no SKIP line for an existing source cluster: $PF_OUT"
preflight_is 0 "$absent" "$exists" "$basic"
[[ $PF_OUT == *"$(skip_msg "$DST_CLUSTER" "render-dst/$DST_NS")"* ]] || fail "no SKIP line for an existing target cluster: $PF_OUT"
# A failed lookup is never "absent", so it cannot reach the capacity checks either.
preflight_is 1 'echo "error: Unauthorized" >&2; return 1' "$absent" "$basic"
[[ $PF_OUT == *"cannot look up cluster $SRC_CLUSTER in render-src/$SRC_NS"* ]] || fail "source lookup error not reported: $PF_OUT"
preflight_is 1 "$absent" 'return 1' "$basic"
[[ $PF_OUT == *"cannot look up cluster $DST_CLUSTER in render-dst/$DST_NS"* ]] || fail "target lookup error not reported: $PF_OUT"

echo "[render] PASS"
