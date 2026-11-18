#!/usr/bin/env bash
# Operator CLI: offline copy of a CNPG source primary PVC into all data PVCs
# of a hibernated target CNPG cluster. Run without arguments for usage.
# shellcheck disable=SC2016 # single-quoted scripts run inside pods via bash -c
set -euo pipefail

SCRIPT_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$SCRIPT_DIR/.." && pwd)
CONFIG="$SCRIPT_DIR/config.env"
# shellcheck source-path=SCRIPTDIR source=config.env
source "$CONFIG"

MANIFESTS="$ROOT/manifests"
OUT=/tmp/pgcopy
DST_DIRS=(/dst/1 /dst/2 /dst/3)
WAIT_TIMEOUT=${WAIT_TIMEOUT:-1800}
DATAGEN_TIMEOUT=${DATAGEN_TIMEOUT:-21600}
COPY_TIMEOUT=${COPY_TIMEOUT:-21600}
# kc_read bounds: seconds per try, tries, first backoff in seconds (doubles per retry).
EXEC_TIMEOUT=60 EXEC_ATTEMPTS=5 EXEC_BACKOFF=5

log() { printf '[pgcopy] %s\n' "$*" >&2; }
die() { printf '[pgcopy] ERROR: %s\n' "$*" >&2; exit 1; }

usage() {
  cat >&2 <<'EOF'
usage: pgcopy.sh <subcommand>
  preflight | create | datagen | snapshot-facts <src|dst>
  hibernate <src|dst|both> | resume <src|dst|both> | pull-secret
  debug-up | check-shutdown | prune --yes | copy | debug-down | verify
EOF
  exit 2
}

validate_config() {
  [[ $PARALLEL =~ ^[1-9][0-9]*$ ]] || die "PARALLEL must be a positive integer"
  [[ $COMPRESS == none || $COMPRESS == zstd ]] || die "COMPRESS must be none or zstd"
  [[ $VERIFY == size || $VERIFY == sha256 ]] || die "VERIFY must be size or sha256"
  [[ $PGBENCH_INIT_STEPS =~ ^[dtgGvpf]+$ ]] || die "PGBENCH_INIT_STEPS must be pgbench -I steps from dtgGvpf"
  if [[ $SRC_CONTEXT == "$DST_CONTEXT" && $SRC_NS == "$DST_NS" && $SRC_CLUSTER == "$DST_CLUSTER" ]]; then
    die "source and target are the same cluster"
  fi
}

# kc <src|dst> kubectl-args...: every call carries an explicit context and namespace.
kc() {
  local side=$1; shift
  case $side in
    src) kubectl --context "$SRC_CONTEXT" -n "$SRC_NS" "$@" ;;
    dst) kubectl --context "$DST_CONTEXT" -n "$DST_NS" "$@" ;;
    *) die "side must be src or dst, got '$side'" ;;
  esac
}

# with_timeout <seconds> <program> [args...]: SIGTERM past the deadline; stock macOS has no timeout(1).
# Pass a program, not a function: a function runs in a subshell, and killing that orphans its kubectl.
with_timeout() {
  local secs=$1 pid watcher rc=0
  shift
  "$@" &
  pid=$!
  (
    t=''
    trap 'kill "$t" 2>/dev/null; exit 0' TERM
    sleep "$secs" 2>/dev/null &
    t=$!
    wait "$t" && log "$1: timed out after ${secs}s" && kill -TERM "$pid"
  ) >/dev/null &
  watcher=$!
  wait "$pid" || rc=$?
  kill "$watcher" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  return "$rc"
}

# kc_read <src|dst> kubectl-args...: kc for an idempotent read. A stalled API stream can hang
# kubectl exec for 15 min, and one failed try is no answer, so each try is cut at EXEC_TIMEOUT and
# retried with backoff. Prints only a successful try's stdout; fails once the tries run out.
kc_read() {
  local side=$1 ctx=$SRC_CONTEXT ns=$SRC_NS try=1 delay=$EXEC_BACKOFF out rc
  shift
  case $side in src) ;; dst) ctx=$DST_CONTEXT ns=$DST_NS ;; *) die "side must be src or dst, got '$side'" ;; esac
  while :; do
    rc=0
    # The dot keeps the trailing newlines that $(...) strips.
    out=$(with_timeout "$EXEC_TIMEOUT" kubectl --context "$ctx" -n "$ns" "$@" && echo .) || rc=$?
    if ((rc == 0)); then
      printf '%s' "${out%.}"
      return 0
    fi
    ((try < EXEC_ATTEMPTS)) || return "$rc"
    log "$side: kubectl $1 failed (exit $rc), retry $try of $((EXEC_ATTEMPTS - 1)) in ${delay}s"
    sleep "$delay"
    try=$((try + 1)) delay=$((delay * 2))
  done
}

cluster_of() { if [[ $1 == src ]]; then echo "$SRC_CLUSTER"; else echo "$DST_CLUSTER"; fi; }
pod_of() { echo "pgcopy-$1"; }

sides_of() {
  case ${1:-} in
    src | dst) echo "$1" ;;
    both) echo "src dst" ;;
    *) usage ;;
  esac
}

# render <manifest> [NAME=value...]: envsubst is restricted to config.env names plus the
# given runtime names, so any other `$` in a manifest survives. An empty PULL_SECRET drops
# every line that uses it, so a public image renders without imagePullSecrets.
render() {
  local file=$1 kv names
  shift
  names=$(sed -n 's/^export \([A-Z_][A-Z0-9_]*\)=.*/${\1}/p' "$CONFIG")
  for kv in "$@"; do names+=" \${${kv%%=*}}"; done
  if [[ -n $PULL_SECRET ]]; then cat "$MANIFESTS/$file"; else grep -vF '${PULL_SECRET}' "$MANIFESTS/$file"; fi |
    env "$@" envsubst "$names"
}

# render_checked <manifest> NAME=value...: an empty runtime value or a ${...} left over
# fails before anything reaches the API server.
render_checked() {
  local kv out
  for kv in "${@:2}"; do
    [[ $kv =~ ^[A-Z_][A-Z0-9_]*=[^[:space:]]+$ ]] || die "$1: bad runtime value '$kv'"
  done
  out=$(render "$@") || die "$1: rendering failed"
  [[ $out != *'${'* ]] || die "$1: unrendered placeholders: $(grep -o '\${[^}]*}' <<<"$out" | sort -u | tr '\n' ' ')"
  printf '%s\n' "$out"
}

# wait_until <timeout-s> <interval-s> <description> <command...>
wait_until() {
  local timeout=$1 interval=$2 desc=$3
  shift 3
  local deadline=$((SECONDS + timeout))
  log "waiting for $desc (timeout ${timeout}s)"
  until "$@"; do
    ((SECONDS < deadline)) || die "timeout after ${timeout}s waiting for $desc"
    sleep "$interval"
  done
}

to_bytes() {
  [[ $1 =~ ^([0-9]+)(Ki|Mi|Gi|Ti)?$ ]] || die "unsupported size '$1'"
  local p=0
  case ${BASH_REMATCH[2]} in Ki) p=1 ;; Mi) p=2 ;; Gi) p=3 ;; Ti) p=4 ;; esac
  echo $((BASH_REMATCH[1] * 1024 ** p))
}

cluster_json() { kc "$1" get cluster "$(cluster_of "$1")" -o json; }

# Predicates run inside `until`, where errexit is off: every failure returns explicitly.
is_healthy() {
  local j
  j=$(cluster_json "$1") || return 1
  jq -e '.status.phase == "Cluster in healthy state"
    and .status.readyInstances == .spec.instances' <<<"$j" >/dev/null
}

instance_pods() {
  kc "$1" get pods -l "cnpg.io/cluster=$(cluster_of "$1"),cnpg.io/podRole=instance" -o name
}

is_hibernated() {
  local j pods
  j=$(cluster_json "$1") || return 1
  jq -e 'any(.status.conditions[]?; .type == "cnpg.io/hibernation"
    and .status == "True" and .reason == "Hibernated")' <<<"$j" >/dev/null || return 1
  pods=$(instance_pods "$1") || return 1
  [[ -z $pods ]]
}

primary_of() {
  local p
  p=$(kc "$1" get cluster "$(cluster_of "$1")" -o jsonpath='{.status.currentPrimary}')
  [[ -n $p ]] || die "$(cluster_of "$1") has no .status.currentPrimary"
  echo "$p"
}

data_pvcs() {
  kc "$1" get pvc -l "cnpg.io/cluster=$(cluster_of "$1"),cnpg.io/pvcRole=PG_DATA" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}' | LC_ALL=C sort
}

# debug_pvcs <side>: the claims debug-up mounts, in volume order. Source: the primary's
# data PVC. Target: all data PVCs, C-sorted so DST_PVC_1..3 are the same on every run.
debug_pvcs() {
  local primary
  if [[ $1 == dst ]]; then
    data_pvcs dst
    return
  fi
  primary=$(primary_of src) || return 1
  kc src get pvc -l "cnpg.io/cluster=$SRC_CLUSTER,cnpg.io/pvcRole=PG_DATA,cnpg.io/instanceName=$primary" \
    -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}'
}

# psql_in <side> <pod> <db>, SQL on stdin, one value per output line.
psql_in() {
  kc "$1" exec -i "$2" -c postgres -- psql -U postgres -XAtq -v ON_ERROR_STOP=1 -d "$3" -f -
}

check_local_tools() {
  local t missing=()
  for t in kubectl socat jq envsubst; do
    command -v "$t" >/dev/null || missing+=("$t")
  done
  ((${#missing[@]} == 0)) || die "missing local tools: ${missing[*]}"
  log "local tools ok"
}

check_side() {
  local ctx=$1
  kc "$2" get --raw=/readyz >/dev/null || die "context $ctx unreachable"
  kc "$2" get crd clusters.postgresql.cnpg.io >/dev/null || die "CNPG CRD missing in $ctx"
  kc "$2" get storageclass "$STORAGE_CLASS" >/dev/null || die "storage class $STORAGE_CLASS missing in $ctx"
  log "context $ctx: reachable, CNPG CRD and storage class present"
}

# check_longhorn_space <context>: PVC_SIZE replica slots per eligible disk under both limits of
# Longhorn's IsSchedulableToDisk (v1.12), the usage limit taken at full PVC_SIZE because the copy
# fills every volume. 6 volumes = 3 source + 3 target.
check_longhorn_space() {
  local ctx=$1 volumes=6 size sc prov nodes settings report replicas total local_slots
  size=$(to_bytes "$PVC_SIZE")
  sc=$(kubectl --context "$ctx" get storageclass "$STORAGE_CLASS" -o json) ||
    die "cannot read storage class $STORAGE_CLASS in $ctx"
  prov=$(jq -er '.provisioner' <<<"$sc") || die "storage class $STORAGE_CLASS in $ctx has no provisioner"
  if [[ $prov != driver.longhorn.io ]]; then
    log "context $ctx: storage class $STORAGE_CLASS is provisioned by $prov, not Longhorn: space check skipped"
    return 0
  fi
  nodes=$(kubectl --context "$ctx" -n longhorn-system get nodes.longhorn.io -o json) ||
    die "cannot list Longhorn nodes in $ctx"
  settings=$(kubectl --context "$ctx" -n longhorn-system get settings.longhorn.io -o json) ||
    die "cannot list Longhorn settings in $ctx"
  # Through stdin, not --argjson: node JSON can exceed the 128 KiB Linux limit for one argument.
  report=$(printf '%s\n' "$sc" "$nodes" "$settings" | jq -rs --argjson size "$size" '
    .[0] as $sc | .[1].items as $nodes | .[2].items as $settings
    | def setting($n): first($settings[] | select(.metadata.name == $n) | .value) // null;
      def pct($n): setting($n) | if type == "string" and test("^[0-9]+$") then tonumber
        else error("Longhorn setting \($n) is missing or not an integer") end;
      def ok($t): any(.conditions[]?; .type == $t and .status == "True");
      def tags_ok($tags; $sel; $allow_empty):
        if $sel == [] then $allow_empty or $tags == [] else $sel - $tags == [] end;
      ($sc.parameters // {}) as $p
    | ($p.dataEngine // "v1") as $engine
    | ({v1: "filesystem", v2: "block"}[$engine] // error("unknown Longhorn dataEngine \($engine)")) as $disk_type
    | (($p.numberOfReplicas
        // (setting("default-replica-count") | fromjson? // . | if type == "object" then .[$engine] else . end))
       | tostring | if test("^[1-9][0-9]*$") then tonumber else error("no replica count for \($engine) volumes") end
      ) as $replicas
    | pct("storage-over-provisioning-percentage") as $over
    | pct("storage-minimal-available-percentage") as $min_avail
    | ($p.nodeSelector // "" | split(",") | map(select(. != ""))) as $node_sel
    | ($p.diskSelector // "" | split(",") | map(select(. != ""))) as $disk_sel
    | (setting("allow-empty-node-selector-volume") != "false") as $empty_node_ok
    | (setting("allow-empty-disk-selector-volume") != "false") as $empty_disk_ok
    | if $nodes == [] then error("no Longhorn nodes") else . end
    | [$nodes[]
       | (.metadata.deletionTimestamp == null and .spec.allowScheduling == true and (.spec.evictionRequested | not)
          and (.status | ok("Ready") and ok("Schedulable")) and tags_ok(.spec.tags // []; $node_sel; $empty_node_ok)) as $up
       | .spec.disks as $spec
       | {name: .metadata.name, up: $up, slots: ([.status.diskStatus // {} | to_entries[]
           | ($spec[.key] // {}) as $d | .value
           | select($up and $d.allowScheduling == true and ($d.evictionRequested | not)
               and ($d.diskType // "filesystem") == $disk_type and ok("Schedulable")
               and tags_ok($d.tags // []; $disk_sel; $empty_disk_ok))
           | [((((.storageMaximum // 0) - ($d.storageReserved // 0)) * $over / 100 | floor) - (.storageScheduled // 0)),
              ((.storageAvailable // 0) - ((.storageMaximum // 0) * $min_avail / 100 | floor))]
           | map(. / $size | floor) | min | if . < 0 then 0 else . end] | add // 0)}] as $per_node
    | "\($replicas) \($per_node | map(.slots) | add) \($per_node | map([.slots, 2] | min) | add)",
      ($per_node[] | "\(.name)\t\(.slots)\t\(if .up then "" else "not schedulable" end)")') ||
    die "cannot evaluate Longhorn capacity in $ctx"
  read -r replicas total local_slots <<<"$report"
  [[ $replicas =~ ^[1-9][0-9]*$ && $total =~ ^[0-9]+$ && $local_slots =~ ^[0-9]+$ ]] ||
    die "unexpected Longhorn capacity report for $ctx: $report"
  sed 1d <<<"$report" | while IFS=$'\t' read -r node slots note; do
    log "context $ctx node $node: room for $slots $PVC_SIZE replica(s)${note:+ ($note)}"
  done
  log "context $ctx: room for $total replicas, $volumes volumes x $replicas replica(s) need $((volumes * replicas))"
  ((total >= volumes * replicas)) ||
    die "insufficient Longhorn space in $ctx: room for $((total / replicas)) of $volumes $PVC_SIZE volumes"
  # CNPG spreads a cluster's 3 instances over distinct nodes, so one node serves at most 2 of the
  # 6 volumes (one per cluster) locally: local_slots sums min(slots, 2) over the nodes.
  ((local_slots >= volumes)) ||
    log "WARNING: context $ctx: the room sits on too few nodes for every volume to keep a replica on its instance's node; volumes will concentrate and run remote"
}

# check_node_memory <context> <clusters>: PG_MEM_REQUEST instance slots per schedulable, untainted
# node, as the scheduler counts requests: max(app containers + sidecars, largest init) + overhead.
# Capping each node at <clusters> slots makes the sum the number of instances on distinct nodes.
check_node_memory() {
  local ctx=$1 clusters=$2 instances=3 nodes pods report slots
  nodes=$(kubectl --context "$ctx" get nodes -o json) || die "cannot list nodes in $ctx"
  pods=$(kubectl --context "$ctx" get pods -A --field-selector=status.phase!=Succeeded,status.phase!=Failed -o json) ||
    die "cannot list pods in $ctx"
  report=$(printf '%s\n' "$nodes" "$pods" | jq -rs --arg req "$PG_MEM_REQUEST" --argjson cap "$clusters" '
    def bytes: tostring | if test("^[0-9]+(\\.[0-9]+)?([eE][0-9]+)?$") then tonumber
      else (capture("^(?<n>[0-9]+(\\.[0-9]+)?)(?<u>m|k|M|G|T|P|E|Ki|Mi|Gi|Ti|Pi|Ei)$")
        // error("bad memory quantity \(.)"))
        | (.n | tonumber) * ({m: 0.001, k: 1e3, M: 1e6, G: 1e9, T: 1e12, P: 1e15, E: 1e18}[.u]
          // pow(1024; {Ki: 1, Mi: 2, Gi: 3, Ti: 4, Pi: 5, Ei: 6}[.u])) end;
    def req: .resources.requests.memory // 0 | bytes;
    def pod_req: ([.spec.containers[]?, (.spec.initContainers[]? | select(.restartPolicy == "Always")) | req] | add // 0) as $run
      | ([.spec.initContainers[]? | select(.restartPolicy != "Always") | req] | max // 0) as $init
      | (.spec.overhead.memory // 0 | bytes) + ([$run, $init] | max);
    .[0].items as $nodes | ($req | bytes) as $need
    | if $need <= 0 then error("PG_MEM_REQUEST must be positive") else . end
    | (reduce (.[1].items[] | select(.spec.nodeName != null)) as $p ({}; .[$p.spec.nodeName] += ($p | pod_req))) as $used
    | [$nodes[] | (.spec.unschedulable != true and any(.status.conditions[]?; .type == "Ready" and .status == "True")
         and all(.spec.taints[]?; .effect == "PreferNoSchedule")) as $up
       | ((.status.allocatable.memory | bytes) - ($used[.metadata.name] // 0)) as $free
       | {name: .metadata.name, up: $up, free: $free,
          slots: (if $up then [[($free / $need | floor), $cap] | min, 0] | max else 0 end)}] as $per_node
    | "\($per_node | map(.slots) | add // 0)",
      ($per_node[] | "\(.name)\t\(.free / 1048576 | floor)\t\(if .up then "" else "not schedulable or tainted" end)")') ||
    die "cannot evaluate requestable memory in $ctx"
  slots=$(head -n 1 <<<"$report")
  [[ $slots =~ ^[0-9]+$ ]] || die "unexpected memory report for $ctx: $report"
  sed 1d <<<"$report" | while IFS=$'\t' read -r node mib note; do
    log "context $ctx node $node: ${mib} MiB requestable memory${note:+ ($note)}"
  done
  ((slots >= instances * clusters)) ||
    die "insufficient requestable memory in $ctx: $slots of $((instances * clusters)) instances fit on distinct nodes with PG_MEM_REQUEST=$PG_MEM_REQUEST"
  log "context $ctx: $((instances * clusters)) instances of $PG_MEM_REQUEST fit on distinct nodes"
}

# cmd_preflight: the capacity checks count room for clusters create has yet to add, so they are
# skipped once either cluster exists. --ignore-not-found lets only NotFound read as absent.
cmd_preflight() {
  local side ctx ns found
  local existing=no
  check_local_tools
  check_side "$SRC_CONTEXT" src
  [[ $DST_CONTEXT == "$SRC_CONTEXT" ]] || check_side "$DST_CONTEXT" dst
  for side in src dst; do
    ctx=$SRC_CONTEXT ns=$SRC_NS
    [[ $side == src ]] || ctx=$DST_CONTEXT ns=$DST_NS
    found=$(kc "$side" get cluster "$(cluster_of "$side")" --ignore-not-found -o name) ||
      die "cannot look up cluster $(cluster_of "$side") in $ctx/$ns"
    [[ -n $found ]] || continue
    log "SKIP capacity checks: cluster $(cluster_of "$side") already exists in $ctx/$ns; they apply before create"
    existing=yes
  done
  if [[ $existing == no ]]; then
    check_longhorn_space "$SRC_CONTEXT"
    [[ $DST_CONTEXT == "$SRC_CONTEXT" ]] || check_longhorn_space "$DST_CONTEXT"
    if [[ $DST_CONTEXT == "$SRC_CONTEXT" ]]; then
      check_node_memory "$SRC_CONTEXT" 2
    else
      check_node_memory "$SRC_CONTEXT" 1
      check_node_memory "$DST_CONTEXT" 1
    fi
  fi
  log "preflight ok"
}

cmd_create() {
  render namespaces.yaml | kc src apply -f -
  [[ $DST_CONTEXT == "$SRC_CONTEXT" ]] || render namespaces.yaml | kc dst apply -f -
  render cluster-src.yaml | kc src apply -f -
  render cluster-dst.yaml | kc dst apply -f -
  local side
  for side in src dst; do
    wait_until "$WAIT_TIMEOUT" 10 "$(cluster_of "$side") healthy" is_healthy "$side"
  done
}

job_finished() {
  local j
  j=$(kc src get job "$1" -o json) || return 1
  jq -e 'any(.status.conditions[]?; .status == "True" and (.type == "Complete" or .type == "Failed"))' \
    <<<"$j" >/dev/null
}

cmd_datagen() {
  local job
  job=$(render datagen-job.yaml | kc src create --dry-run=client -f - -o jsonpath='{.metadata.name}')
  kc src delete job "$job" --ignore-not-found --wait=true
  render datagen-job.yaml | kc src apply -f -
  wait_until "$DATAGEN_TIMEOUT" 30 "job $job" job_finished "$job"
  if ! kc src get job "$job" -o json | jq -e 'any(.status.conditions[]?; .type == "Complete" and .status == "True")' >/dev/null; then
    kc src logs "job/$job" --tail=50 >&2 || true
    die "job $job failed"
  fi
  local primary
  primary=$(primary_of src)
  printf "select pg_size_pretty(pg_database_size('app')) || ' (' || pg_database_size('app') || ' bytes)';\n" |
    psql_in src "$primary" app
}

# One statement per line, each yielding exactly one `key=integer` row.
FACTS_SQL="select 'system_identifier=' || system_identifier from pg_control_system();
select 'pgbench_accounts=' || count(*) from pgbench_accounts;
select 'pgbench_branches=' || count(*) from pgbench_branches;
select 'pgbench_tellers=' || count(*) from pgbench_tellers;
select 'pgbench_history=' || count(*) from pgbench_history;
select 'sum_abalance=' || coalesce(sum(abalance), 0) from pgbench_accounts;
select 'db_size_bytes=' || pg_database_size('app');"

# facts <side>: a failed query, a NULL (empty line) or a missing row is an error, so two
# failing sides can never compare equal.
facts() {
  local primary out line n=0 want
  want=$(($(wc -l <<<"$FACTS_SQL")))
  primary=$(primary_of "$1") || return 1
  out=$(psql_in "$1" "$primary" app <<<"$FACTS_SQL") || {
    log "snapshot facts query failed on $(cluster_of "$1") ($primary)"
    return 1
  }
  while IFS= read -r line; do
    [[ $line =~ ^[a-z_]+=-?[0-9]+$ ]] || { log "malformed snapshot fact from $(cluster_of "$1"): '$line'"; return 1; }
    n=$((n + 1))
  done <<<"$out"
  ((n == want)) || { log "expected $want snapshot facts from $(cluster_of "$1"), got $n"; return 1; }
  printf '%s\n' "$out"
}

cmd_snapshot_facts() {
  local side
  side=$(sides_of "${1:-}")
  [[ $side != *" "* ]] || usage
  facts "$side" || die "cannot read snapshot facts from $(cluster_of "$side")"
}

cmd_hibernate() {
  local side sides
  sides=$(sides_of "${1:-}")
  for side in $sides; do
    kc "$side" annotate cluster "$(cluster_of "$side")" cnpg.io/hibernation=on --overwrite
    wait_until "$WAIT_TIMEOUT" 5 "$(cluster_of "$side") hibernated" is_hibernated "$side"
  done
}

cmd_resume() {
  local side sides
  sides=$(sides_of "${1:-}")
  for side in $sides; do
    kc "$side" annotate cluster "$(cluster_of "$side")" cnpg.io/hibernation=off --overwrite
    wait_until "$WAIT_TIMEOUT" 10 "$(cluster_of "$side") healthy" is_healthy "$side"
  done
}

# Built in jq from the environment so the token never lands on a command line.
cmd_pull_secret() {
  if [[ -z $PULL_SECRET ]]; then
    log "skipped: PULL_SECRET is empty, so the debug pods pull $DEBUG_IMAGE without credentials"
    return 0
  fi
  : "${GHCR_USER:?set GHCR_USER}" "${GHCR_TOKEN:?set GHCR_TOKEN}"
  export GHCR_USER GHCR_TOKEN
  local side ns
  for side in src dst; do
    ns=$SRC_NS
    [[ $side == src ]] || ns=$DST_NS
    jq -n --arg name "$PULL_SECRET" --arg ns "$ns" '{
      apiVersion: "v1", kind: "Secret", type: "kubernetes.io/dockerconfigjson",
      metadata: {name: $name, namespace: $ns},
      data: {".dockerconfigjson": ({auths: {"ghcr.io": {
        username: env.GHCR_USER, password: env.GHCR_TOKEN,
        auth: ("\(env.GHCR_USER):\(env.GHCR_TOKEN)" | @base64)}}} | tojson | @base64)}
    }' | kc "$side" apply -f -
  done
}

configmap_scripts() {
  kc "$1" create configmap pgcopy-scripts \
    --from-file="$SCRIPT_DIR/pod/send.sh" --from-file="$SCRIPT_DIR/pod/recv.sh" \
    --dry-run=client -o yaml | kc "$1" apply -f -
}

cmd_debug_up() {
  local side src_pvc dst_pvcs src_doc dst_doc
  for side in src dst; do
    is_hibernated "$side" || die "$(cluster_of "$side") is not hibernated"
  done
  src_pvc=$(debug_pvcs src) || die "cannot look up the source primary data PVC"
  [[ -n $src_pvc && $src_pvc != *$'\n'* ]] || die "expected exactly one source primary data PVC, got '$src_pvc'"
  dst_pvcs=$(debug_pvcs dst) || die "cannot list the target data PVCs"
  # shellcheck disable=SC2086 # one PVC name per word
  set -- $dst_pvcs
  (($# == 3)) || die "expected 3 target data PVCs, got $#: $*"
  src_doc=$(render_checked debug-src.yaml "SRC_PRIMARY_PVC=$src_pvc")
  dst_doc=$(render_checked debug-dst.yaml "DST_PVC_1=$1" "DST_PVC_2=$2" "DST_PVC_3=$3")
  log "source PVC $src_pvc; target PVCs $*"
  configmap_scripts src
  configmap_scripts dst
  kc src apply -f - <<<"$src_doc"
  kc dst apply -f - <<<"$dst_doc"
  kc src wait --for=condition=Ready pod/pgcopy-src --timeout="${WAIT_TIMEOUT}s"
  kc dst wait --for=condition=Ready pod/pgcopy-dst --timeout="${WAIT_TIMEOUT}s"
}

cmd_check_shutdown() {
  local state
  state=$(kc src exec pgcopy-src -- pg_controldata /src/pgdata | sed -n 's/^Database cluster state: *//p')
  log "source cluster state: ${state:-<none>}"
  [[ $state == "shut down" ]] || die "source is not cleanly shut down"
}

pod_claims() {
  kc "$1" get pod "$(pod_of "$1")" --ignore-not-found \
    -o jsonpath='{range .spec.volumes[*]}{.persistentVolumeClaim.claimName}{"\n"}{end}' | sed '/^$/d' | LC_ALL=C sort
}

cmd_prune() {
  [[ ${1:-} == --yes ]] || die "prune deletes all target data; rerun with --yes"
  is_hibernated dst || die "$DST_CLUSTER is not hibernated"
  local want have
  want=$(data_pvcs dst)
  have=$(pod_claims dst)
  [[ -n $want && $(wc -l <<<"$want") -eq 3 ]] || die "expected 3 target data PVCs"
  [[ $have == "$want" ]] || die "pgcopy-dst mounts '$have', expected target PVCs '$want'"
  log "pruning ${DST_DIRS[*]} in pgcopy-dst ($DST_CONTEXT/$DST_NS)"
  kc dst exec pgcopy-dst -- bash -c '
    set -euo pipefail
    for d in "$@"; do
      grep -qs " $d " /proc/mounts || { echo "$d is not a mount point" >&2; exit 1; }
      find "$d" -mindepth 1 -maxdepth 1 ! -name lost+found -exec rm -rf -- {} +
      left=$(find "$d" -mindepth 1 -maxdepth 1 ! -name lost+found -print -quit) ||
        { echo "cannot list $d after prune" >&2; exit 1; }
      [[ -z $left ]] || { echo "$d is not empty after prune" >&2; exit 1; }
    done' _ "${DST_DIRS[@]}"
  log "prune done"
}

# start_detached <side> <send|recv> <args...>: survives the end of the exec session.
start_detached() {
  local side=$1 name=$2
  shift 2
  kc "$side" exec "$(pod_of "$side")" -- bash -c '
    out=$1 name=$2; shift 2
    rm -rf "$out" && mkdir -p "$out"
    nohup bash "/opt/pgcopy/$name.sh" "$@" </dev/null >"$out/$name.out" 2>&1 &' \
    _ "$OUT" "$name" "$@"
}

# read_status <side> <send|recv>: the status file, empty while the script runs (as `bash <script>`
# or, until nohup execs bash, `nohup bash <script>`), or a synthetic fail when it is gone without one.
# The file is read again after the process check, so a status written in between is not a crash.
read_status() {
  kc_read "$1" exec "$(pod_of "$1")" -- bash -c '
    f=$1/$2.status
    if [[ -e $f ]]; then cat "$f"; exit; fi
    procs=$(ps -eo stat=,args=) || { echo "cannot list processes" >&2; exit 1; }
    awk -v s="/opt/pgcopy/$2.sh" '\''$1 !~ /^Z/ && (($2 ~ /(^|\/)bash$/ && $3 == s) ||
      ($2 ~ /(^|\/)nohup$/ && $3 ~ /(^|\/)bash$/ && $4 == s)) { n++ } END { exit !n }'\'' <<<"$procs" && exit
    cat "$f" 2>/dev/null || echo "fail $2.sh is not running and wrote no status"' _ "$OUT" "$2"
}

# listening_ports <side>: stream ports with a LISTEN socket in the debug pod, one per line.
# An unreadable or unexpected socket table is an error, never an empty answer.
listening_ports() {
  kc_read "$1" exec "$(pod_of "$1")" -- bash -c '
    set -euo pipefail
    for f in /proc/net/tcp /proc/net/tcp6; do
      [[ $f == /proc/net/tcp || -e $f ]] || continue
      { IFS= read -r hdr && [[ $hdr == *local_address*st* ]]; } <"$f" || { echo "cannot parse $f" >&2; exit 1; }
      tail -n +2 "$f" | while read -r _ l _ st _; do
        p=$((16#${l##*:}))
        if [[ $st == 0A ]] && ((p >= $1 && p <= $1 + $2)); then echo "$p"; fi
      done
    done | sort -nu' _ "$BASE_PORT" "$PARALLEL"
}

ports_listening() {
  local open
  open=$(listening_ports "$1") || return 1
  (($(grep -c . <<<"$open") == PARALLEL + 1))
}

# Only a LISTEN socket blocks the reuseaddr bind of send.sh and recv.sh; TIME_WAIT does not.
assert_ports_free() {
  local side busy
  for side in src dst; do
    busy=$(listening_ports "$side") || die "cannot read the socket table in $(pod_of "$side")"
    [[ -z $busy ]] || die "$(pod_of "$side") still listens on port(s) ${busy//$'\n'/ }"
  done
  log "ports $BASE_PORT..$((BASE_PORT + PARALLEL)) free in both pods"
}

# pod_cleanup <side>: stops send.sh/recv.sh and their socat/tar/pv in the debug pod, SIGKILL
# after 15s, then drops status files so no stale ok/fail is read. Fails if any process survives.
# Zombies are skipped: PID 1 is `sleep`, which never reaps, and a zombie holds no socket.
pod_cleanup() {
  kc "$1" exec "$(pod_of "$1")" -- bash -c '
    set -euo pipefail
    leftovers() {
      ps -eo pid=,stat=,comm=,args= | awk '\''$2 !~ /^Z/ &&
        ($3 ~ /^(socat|tar|pv)$/ || ($4 ~ /(^|\/)bash$/ && $5 ~ /^\/opt\/pgcopy\//))'\''
    }
    sig=TERM sent="" deadline=$((SECONDS + 15))
    while :; do
      procs=$(leftovers) || { echo "cannot list processes" >&2; exit 1; }
      [[ -n $procs ]] || break
      if ((SECONDS >= deadline)); then
        [[ $sig == TERM ]] || { printf "still running after SIGKILL:\n%s\n" "$procs" >&2; exit 1; }
        sig=KILL deadline=$((SECONDS + 10))
      fi
      [[ $sent == "$sig" ]] || printf "SIG%s to leftover processes:\n%s\n" "$sig" "$procs" >&2
      sent=$sig
      kill -s "$sig" $(awk "{ print \$1 }" <<<"$procs") 2>/dev/null || true
      sleep 1
    done
    rm -f -- "$1"/send.status* "$1"/recv.status*' _ "$OUT"
}

# EXIT trap of cmd_copy: a failed or interrupted copy leaves nothing streaming anywhere.
copy_abort() {
  local side
  log "copy did not finish: stopping the tunnel and the in-pod processes"
  "$SCRIPT_DIR/tunnel.sh" down || log "WARNING: tunnel.sh down failed"
  for side in src dst; do
    pod_cleanup "$side" || log "WARNING: cleanup in $(pod_of "$side") failed"
  done
}

fail_copy() {
  log "send.status='$SEND_STATUS' recv.status='$RECV_STATUS'"
  kc src exec pgcopy-src -- tail -n 20 "$OUT/send.out" >&2 || true
  kc dst exec pgcopy-dst -- tail -n 20 "$OUT/recv.out" >&2 || true
  die "copy failed; prune and rerun after fixing the cause"
}

refresh_status() {
  SEND_STATUS=$(read_status src send) || die "cannot read send.status"
  RECV_STATUS=$(read_status dst recv) || die "cannot read recv.status"
  [[ $SEND_STATUS != fail* && $RECV_STATUS != fail* ]] || fail_copy
}

listeners_ready() {
  refresh_status
  ports_listening src && ports_listening dst
}

# Best effort, so one bounded try: a retry would only delay the next status read.
print_progress() {
  EXEC_ATTEMPTS=1 kc_read src exec pgcopy-src -- bash -c '
    for f in "$1"/*.log; do [[ -f $f ]] && tr "\r" "\n" <"$f" | sed "/^$/d" | tail -n 1; done' _ "$OUT" >&2 || true
}

# Bridges exit as soon as their stream ends, so only the two port-forwards must outlive the copy.
assert_tunnel_alive() {
  local st want=2
  [[ ${TUNNEL_SKIP_PORTFORWARD:-0} != 1 ]] || want=0
  st=$("$SCRIPT_DIR/tunnel.sh" status) || die "cannot read the tunnel status"
  (($(grep -cE '^pf-(src|dst) +[0-9]+ +running$' <<<"$st") == want)) && return
  printf '%s\n' "$st" >&2
  tail -n 5 "$STATE_DIR"/pf-*.log >&2 || true
  log "a kubectl port-forward of the tunnel exited during the copy"
  fail_copy
}

copy_finished() {
  refresh_status
  print_progress
  [[ $SEND_STATUS == ok* && $RECV_STATUS == ok* ]] && return
  assert_tunnel_alive
  return 1
}

# assert_offline <when>: neither cluster runs a pod, so no PVC can change under the copy.
# Any phase other than Succeeded/Failed counts, which also catches CNPG join and initdb jobs.
assert_offline() {
  local side pods
  for side in src dst; do
    is_hibernated "$side" || die "$1: $(cluster_of "$side") is not hibernated or still has instance pods"
    pods=$(kc "$side" get pods -l "cnpg.io/cluster=$(cluster_of "$side")" \
      --field-selector=status.phase!=Succeeded,status.phase!=Failed -o name) ||
      die "$1: cannot list the pods of $(cluster_of "$side")"
    [[ -z $pods ]] || die "$1: $(cluster_of "$side") has active pods: ${pods//$'\n'/ }"
  done
  log "$1: $SRC_CLUSTER and $DST_CLUSTER hibernated, no CNPG pods active"
}

compare_manifests() {
  local dir=$1 k n=${#DST_DIRS[@]} files=(manifest)
  [[ $VERIFY == sha256 ]] && files+=(sha256)
  local f
  for f in "${files[@]}"; do
    kc_read src exec pgcopy-src -- cat "$OUT/$f.txt" >"$dir/$f.src.txt"
    [[ -s $dir/$f.src.txt ]] || die "sender $f.txt is empty"
    for ((k = 1; k <= n; k++)); do
      kc_read dst exec pgcopy-dst -- cat "$OUT/${f}_$k.txt" >"$dir/${f}_$k.txt"
      if ! cmp -s "$dir/$f.src.txt" "$dir/${f}_$k.txt"; then
        diff -u "$dir/$f.src.txt" "$dir/${f}_$k.txt" | head -n 40 >&2 || true
        die "$f mismatch for destination $k ($dir)"
      fi
    done
  done
  grep -q 'pgdata/PG_VERSION' "$dir/manifest.src.txt" || die "sender manifest has no pgdata/PG_VERSION"
  log "manifests equal for all $n destinations ($dir)"
}

cmd_copy() {
  local dir common=(--parallel "$PARALLEL" --base-port "$BASE_PORT" --compress "$COMPRESS" --out "$OUT")
  [[ $VERIFY == sha256 ]] && common+=(--verify sha256)
  dir="$STATE_DIR/copy"
  mkdir -p "$dir"
  SEND_STATUS='' RECV_STATUS=''
  assert_offline "before copy"
  local side
  for side in src dst; do
    pod_cleanup "$side" || die "cannot stop leftover processes in $(pod_of "$side")"
  done
  assert_ports_free
  # bash runs the EXIT trap on INT, TERM and HUP too, so this covers interrupts.
  trap copy_abort EXIT
  start_detached dst recv --dest "$(IFS=,; echo "${DST_DIRS[*]}")" "${common[@]}"
  start_detached src send --root /src --zstd-level "$ZSTD_LEVEL" "${common[@]}"
  wait_until "$WAIT_TIMEOUT" 5 "pod listeners on ports $BASE_PORT..$((BASE_PORT + PARALLEL))" listeners_ready
  "$SCRIPT_DIR/tunnel.sh" up
  wait_until "$COPY_TIMEOUT" 10 "copy to finish" copy_finished
  "$SCRIPT_DIR/tunnel.sh" down
  trap - EXIT
  compare_manifests "$dir"
  (assert_offline "after copy") || die "a cluster was not offline after the copy; target data is untrusted, prune and rerun"
  local bytes secs
  read -r _ bytes secs <<<"$SEND_STATUS"
  awk -v b="$bytes" -v s="$secs" 'BEGIN { printf "copied %.0f bytes in %.0f s: %.1f MB/s\n", b, s, (s > 0 ? b / s / 1e6 : 0) }'
}

pv_names_of_claims() {
  local side=$1 c pv
  shift
  for c in "$@"; do
    pv=$(kc "$side" get pvc "$c" -o jsonpath='{.spec.volumeName}') || return 1
    [[ -n $pv ]] || { log "PVC $c is not bound to a volume"; return 1; }
    echo "$pv"
  done
}

# detached <side> <pv...>: no VolumeAttachment references any of the PVs.
detached() {
  local va
  va=$(kc "$1" get volumeattachments -o json) || return 1
  jq -e --args '[.items[] | select(.spec.source.persistentVolumeName as $p | $ARGS.positional | index($p))]
    | length == 0' "${@:2}" <<<"$va" >/dev/null
}

# debug_volumes <side>: PVs the debug pod mounts or debug-up would mount, so a rerun after
# the pod is gone still waits for them to detach.
debug_volumes() {
  local mounted want claims
  mounted=$(pod_claims "$1") || die "cannot read the claims of $(pod_of "$1")"
  want=$(debug_pvcs "$1") || die "cannot look up the debug PVCs of $(cluster_of "$1")"
  [[ -n $want ]] || die "no data PVCs found for $(cluster_of "$1")"
  claims=$(printf '%s\n' "$mounted" "$want" | sed '/^$/d' | LC_ALL=C sort -u | paste -sd ' ' -)
  # shellcheck disable=SC2086 # one PVC name per word
  pv_names_of_claims "$1" $claims | paste -sd ' ' - || die "cannot resolve the volumes of $claims"
}

cmd_debug_down() {
  local side src_pvs dst_pvs
  src_pvs=$(debug_volumes src) || exit 1
  dst_pvs=$(debug_volumes dst) || exit 1
  for side in src dst; do
    kc "$side" delete pod "$(pod_of "$side")" --ignore-not-found --wait=true --timeout="${WAIT_TIMEOUT}s"
    kc "$side" delete configmap pgcopy-scripts --ignore-not-found
  done
  # Running instances keep their volumes attached, so the wait below could never succeed.
  for side in src dst; do
    is_hibernated "$side" || die "$(cluster_of "$side") is not hibernated, cannot confirm its volumes detached"
  done
  # shellcheck disable=SC2086 # one PV name per word
  wait_until "$WAIT_TIMEOUT" 5 "VolumeAttachments gone for $src_pvs" detached src $src_pvs
  # shellcheck disable=SC2086
  wait_until "$WAIT_TIMEOUT" 5 "VolumeAttachments gone for $dst_pvs" detached dst $dst_pvs
  log "debug pods removed, volumes detached"
}

replica_sees() {
  local out
  out=$(printf "select count(*) from pgcopy_verify where token = '%s';\n" "$2" | psql_in dst "$1" postgres 2>/dev/null) || return 1
  [[ $out == 1 ]]
}

cmd_verify() {
  local j primary n token pod pods src_facts dst_facts
  is_healthy dst || die "$DST_CLUSTER is not healthy"
  j=$(cluster_json dst) || die "cannot read cluster $DST_CLUSTER"
  jq -e '.status.readyInstances == 3' <<<"$j" >/dev/null || die "$DST_CLUSTER is not 3/3 ready"
  is_healthy src || die "$SRC_CLUSTER must be running to compare facts (resume src)"
  primary=$(primary_of dst) || exit 1
  n=$(echo "select count(*) from pg_stat_replication where state = 'streaming';" | psql_in dst "$primary" postgres) ||
    die "replication query failed on $primary"
  [[ $n == 2 ]] || die "expected 2 streaming replicas on $primary, got '$n'"
  log "replication: 2 streaming"
  src_facts=$(facts src) || die "cannot read snapshot facts from $SRC_CLUSTER"
  dst_facts=$(facts dst) || die "cannot read snapshot facts from $DST_CLUSTER"
  if [[ $src_facts != "$dst_facts" ]]; then
    diff <(echo "$src_facts") <(echo "$dst_facts") >&2 || true
    die "snapshot facts differ between source and target"
  fi
  log "snapshot facts equal: $(tr '\n' ' ' <<<"$dst_facts")"
  token="verify-$$-$RANDOM"
  printf "create table if not exists pgcopy_verify (token text); insert into pgcopy_verify values ('%s');\n" "$token" |
    psql_in dst "$primary" postgres || die "verify write failed on $primary"
  pods=$(instance_pods dst) || die "cannot list $DST_CLUSTER instance pods"
  pods=$(grep -vx "$primary" <<<"${pods//pod\//}" || true)
  [[ $(wc -l <<<"$pods") -eq 2 && -n $pods ]] || die "expected 2 replica pods, got '$pods'"
  for pod in $pods; do
    wait_until 120 2 "write visible on $pod" replica_sees "$pod" "$token"
  done
  echo "drop table pgcopy_verify;" | psql_in dst "$primary" postgres || die "cannot drop pgcopy_verify on $primary"
  log "verify ok"
}

main() {
  local cmd=${1:-}
  [[ -n $cmd ]] || usage
  shift
  case $cmd in
    preflight | snapshot-facts | check-shutdown)
      # Read-only, so the current context is an acceptable fallback here and only here.
      SRC_CONTEXT=${SRC_CONTEXT:-$(kubectl config current-context 2>/dev/null || true)}
      DST_CONTEXT=${DST_CONTEXT:-$(kubectl config current-context 2>/dev/null || true)}
      ;;
  esac
  log "src=${SRC_CONTEXT:-<unset>}/$SRC_NS dst=${DST_CONTEXT:-<unset>}/$DST_NS"
  case $cmd in
    create | datagen | hibernate | resume | pull-secret | debug-up | prune | copy | debug-down | verify)
      [[ -n $SRC_CONTEXT && -n $DST_CONTEXT ]] ||
        die "$cmd changes cluster state: set both SRC_CONTEXT and DST_CONTEXT, there is no current-context fallback"
      ;;
  esac
  validate_config
  mkdir -p "$STATE_DIR"
  case $cmd in
    preflight) cmd_preflight ;;
    create) cmd_create ;;
    datagen) cmd_datagen ;;
    snapshot-facts) cmd_snapshot_facts "$@" ;;
    hibernate) cmd_hibernate "$@" ;;
    resume) cmd_resume "$@" ;;
    pull-secret) cmd_pull_secret ;;
    debug-up) cmd_debug_up ;;
    check-shutdown) cmd_check_shutdown ;;
    prune) cmd_prune "$@" ;;
    copy) cmd_copy ;;
    debug-down) cmd_debug_down ;;
    verify) cmd_verify ;;
    *) usage ;;
  esac
}

# Sourcing (tests/render.sh) loads the functions without running a subcommand.
[[ ${BASH_SOURCE[0]} != "$0" ]] || main "$@"
