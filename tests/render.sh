#!/usr/bin/env bash
# Self-check of manifest rendering in scripts/pgcopy.sh, no cluster needed: runtime PVC names
# land in the debug pods in volume order, and a missing or empty one fails before kubectl.
set -euo pipefail

REPO=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
# Preset so config.env neither asks kubectl for a context nor depends on the ghcr default.
export SRC_CONTEXT=render-src DST_CONTEXT=render-dst DEBUG_IMAGE=localhost/pgcopy-debug:render
# shellcheck source-path=SCRIPTDIR/.. source=scripts/pgcopy.sh
source "$REPO/scripts/pgcopy.sh"

fail() {
  printf '[render] FAIL: %s\n' "$*" >&2
  exit 1
}

claims() { sed -n 's/^ *claimName: //p' <<<"$1" | tr '\n' ' '; }

# expect_fail <error substring> <render_checked args...>; die exits only the subshell.
expect_fail() {
  local want=$1 err
  shift
  if err=$(render_checked "$@" 2>&1 >/dev/null); then fail "rendered despite: $*"; fi
  [[ $err == *"$want"* ]] || fail "wrong error for '$*': $err"
}

command -v envsubst >/dev/null || fail "envsubst not found"

out=$(render_checked debug-src.yaml SRC_PRIMARY_PVC=pg-src-2)
[[ $(claims "$out") == "pg-src-2 " ]] || fail "debug-src.yaml claims: '$(claims "$out")'"
[[ $out == *"namespace: $SRC_NS"* ]] || fail "debug-src.yaml lacks namespace $SRC_NS"

out=$(render_checked debug-dst.yaml DST_PVC_1=pg-dst-1 DST_PVC_2=pg-dst-2 DST_PVC_3=pg-dst-3)
[[ $(claims "$out") == "pg-dst-1 pg-dst-2 pg-dst-3 " ]] || fail "debug-dst.yaml claims: '$(claims "$out")'"
[[ $(render_checked debug-dst.yaml DST_PVC_1=pg-dst-1 DST_PVC_2=pg-dst-2 DST_PVC_3=pg-dst-3) == "$out" ]] ||
  fail "debug-dst.yaml renders differently on a second run"

expect_fail "unrendered placeholders: \${SRC_PRIMARY_PVC}" debug-src.yaml
expect_fail "unrendered placeholders: \${DST_PVC_3}" debug-dst.yaml DST_PVC_1=a DST_PVC_2=b
expect_fail "bad runtime value 'SRC_PRIMARY_PVC='" debug-src.yaml SRC_PRIMARY_PVC=

for f in namespaces.yaml cluster-src.yaml cluster-dst.yaml datagen-job.yaml; do
  (render_checked "$f" >/dev/null) || fail "$f did not render cleanly"
done

echo "[render] PASS"
