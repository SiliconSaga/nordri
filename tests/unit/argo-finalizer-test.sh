#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2030,SC2031
# Unit test for lib/argo.sh argo_remove_finalizer and argo_wait_refresh_consumed's
# predicate, against a recording kubectl stub that keeps the Application's
# finalizers in a state file. The helper must fail loud, keep every finalizer
# that is not ArgoCD's resources finalizer, and never succeed while one remains.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
fails=0
check() { if eval "$2"; then echo "ok - $1"; else echo "NOT OK - $1"; fails=$((fails+1)); fi; }

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin"
cat > "$work/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
echo "KUBECTL $*" >> "$STUB_LOG"
case "$1" in
  get)
    if [[ -n "${STUB_GET_ERR:-}" ]]; then echo "$STUB_GET_ERR" >&2; exit 1; fi
    if [[ -n "${STUB_GET_ERR_AFTER_PATCH:-}" && -e "$STUB_PATCH_BODY" ]]; then echo "Unable to connect to the server" >&2; exit 1; fi
    if [[ "$*" == *sync-options* ]]; then cat "$STUB_ANN" 2>/dev/null; exit 0; fi
    cat "$STUB_STATE"; exit 0 ;;
  annotate)
    if [[ -n "${STUB_ANNOTATE_FAIL:-}" ]]; then echo "annotate denied" >&2; exit 1; fi
    if [[ -n "${STUB_ANNOTATE_ERR:-}" ]]; then echo "$STUB_ANNOTATE_ERR" >&2; exit 1; fi
    for a in "$@"; do
      [[ "$a" == argocd.argoproj.io/sync-options=* ]] && printf '%s' "${a#*=}" > "$STUB_ANN"
      [[ "$a" == argocd.argoproj.io/sync-options- ]] && rm -f "$STUB_ANN"
    done
    exit 0 ;;
  patch)
    if [[ -n "${STUB_PATCH_FAIL:-}" ]]; then echo "patch denied" >&2; exit 1; fi
    body=""; while [[ $# -gt 0 ]]; do [[ "$1" == -p ]] && body="$2"; shift; done
    printf '%s' "$body" > "$STUB_PATCH_BODY"
    [[ -n "${STUB_PATCH_NOOP:-}" ]] || printf '%s' "$(printf '%s' "$body" | jq -c '.metadata.finalizers')" > "$STUB_STATE"
    exit 0 ;;
esac
exit 0
STUB
chmod +x "$work/bin/kubectl"
export PATH="$work/bin:$PATH"
export STUB_LOG="$work/log" STUB_STATE="$work/state" STUB_PATCH_BODY="$work/body"

# run <state> [ENV=val ...]: returns the helper's status; output in $work/out
run() {
    local state="$1"; shift
    printf '%s' "$state" > "$STUB_STATE"; : > "$STUB_LOG"; rm -f "$STUB_PATCH_BODY"
    ( for kv in "$@"; do export "${kv?}"; done; . "$root/lib/argo.sh"; argo_remove_finalizer demo ) > "$work/out" 2>&1
}
R='resources-finalizer.argocd.argoproj.io'

run '' STUB_GET_ERR='Error from server (NotFound): applications.argoproj.io "demo" not found'; rc=$?
check "NotFound means nothing to adopt: returns 0" "[[ $rc -eq 0 ]] && [[ ! -e \"\$STUB_PATCH_BODY\" ]]"

run '' STUB_GET_ERR='Unable to connect to the server: dial tcp: i/o timeout'; rc=$?
check "any other get failure returns 1" "[[ $rc -eq 1 ]]"
check "the get error is printed" "grep -q 'i/o timeout' \"\$work/out\""
check "no patch after a failed get" "! grep -q 'KUBECTL patch' \"\$STUB_LOG\""

run ''; rc=$?
check "no finalizers: returns 0 without patching" "[[ $rc -eq 0 ]] && ! grep -q 'KUBECTL patch' \"\$STUB_LOG\""

run '["other.example/keep"]'; rc=$?
check "only a foreign finalizer: returns 0 without patching" "[[ $rc -eq 0 ]] && ! grep -q 'KUBECTL patch' \"\$STUB_LOG\""

run "[\"$R\"]"; rc=$?
check "sole resources finalizer is removed" "[[ $rc -eq 0 ]] && [[ \"\$(jq -c .metadata.finalizers \"\$STUB_PATCH_BODY\")\" == '[]' ]]"

run "[\"$R\",\"other.example/keep\"]"; rc=$?
check "resources plus another finalizer: returns 0" "[[ $rc -eq 0 ]]"
check "the patch keeps other.example/keep" "[[ \"\$(jq -c .metadata.finalizers \"\$STUB_PATCH_BODY\")\" == '[\"other.example/keep\"]' ]]"
check "the patch drops the resources finalizer" "! grep -q 'resources-finalizer' \"\$STUB_PATCH_BODY\""
check "the patch is a merge patch" "grep -q 'patch.*--type[ =]merge' \"\$STUB_LOG\""

run "[\"other.example/first\",\"$R/background\",\"other.example/last\"]"; rc=$?
check "the /background variant goes, order of the rest is kept" "[[ $rc -eq 0 ]] && [[ \"\$(jq -c .metadata.finalizers \"\$STUB_PATCH_BODY\")\" == '[\"other.example/first\",\"other.example/last\"]' ]]"

run "[\"$R\"]" STUB_PATCH_FAIL=1; rc=$?
check "a failing patch returns 1" "[[ $rc -eq 1 ]]"

run "[\"$R\",\"other.example/keep\"]" STUB_PATCH_NOOP=1; rc=$?
check "a finalizer still present after the patch returns 1" "[[ $rc -eq 1 ]]"

# The post-patch re-read must fail loud on its own, not lean on the caller's
# pipefail: bootstrap and update-embedded-git run without it.
printf '%s' "[\"$R\"]" > "$STUB_STATE"; : > "$STUB_LOG"; rm -f "$STUB_PATCH_BODY"
( set +o pipefail; export STUB_GET_ERR_AFTER_PATCH=1; . "$root/lib/argo.sh"; argo_remove_finalizer demo ) > "$work/out" 2>&1; rc=$?
check "a failed re-read after the patch returns 1 even without pipefail" "[[ $rc -eq 1 ]]"
check "a failed re-read is not reported as removed" "! grep -q 'resources finalizer removed' \"\$work/out\""

# argo_hold_prune: Prune=false on the Application, other sync options kept
export STUB_ANN="$work/ann"
hold() {
    printf '%s' "$1" > "$STUB_ANN"; shift; : > "$STUB_LOG"
    ( for kv in "$@"; do export "${kv?}"; done; . "$root/lib/argo.sh"; argo_hold_prune demo ) > "$work/out" 2>&1
}
hold ''; rc=$?
check "hold: no sync options yet → Prune=false" "[[ $rc -eq 0 && \"\$(cat \"\$STUB_ANN\")\" == 'Prune=false' ]]"
check "hold: the annotation is overwritten in place, not appended as a second key" "grep -q 'KUBECTL annotate application -n argo demo argocd.argoproj.io/sync-options=Prune=false --overwrite' \"\$STUB_LOG\""
hold 'ServerSideApply=true'; rc=$?
check "hold: an existing sync option is kept" "[[ $rc -eq 0 && \"\$(cat \"\$STUB_ANN\")\" == 'ServerSideApply=true,Prune=false' ]]"
hold 'Prune=false'; rc=$?
check "hold: already Prune=false is a no-op" "[[ $rc -eq 0 ]] && ! grep -q 'KUBECTL annotate' \"\$STUB_LOG\""
hold '' STUB_GET_ERR='Error from server (NotFound): applications.argoproj.io "demo" not found'; rc=$?
check "hold: NotFound means nothing to hold: returns 0" "[[ $rc -eq 0 ]] && ! grep -q 'KUBECTL annotate' \"\$STUB_LOG\""
hold '' STUB_GET_ERR='Unable to connect to the server: dial tcp: i/o timeout'; rc=$?
check "hold: any other get failure returns 1" "[[ $rc -eq 1 ]] && ! grep -q 'KUBECTL annotate' \"\$STUB_LOG\""
hold '' STUB_ANNOTATE_FAIL=1; rc=$?
check "hold: a failing annotate returns 1" "[[ $rc -eq 1 ]]"

# argo_release_prune: the sync-options annotation comes off again
release() {
    printf '%s' 'Prune=false' > "$STUB_ANN"; : > "$STUB_LOG"
    ( for kv in "$@"; do export "${kv?}"; done; . "$root/lib/argo.sh"; argo_release_prune demo ) > "$work/out" 2>&1
}
release; rc=$?
check "release: removes the annotation, returns 0" "[[ $rc -eq 0 && ! -e \"\$STUB_ANN\" ]]"
check "release: uses the trailing-dash removal form" "grep -q 'KUBECTL annotate application -n argo demo argocd.argoproj.io/sync-options-\$' \"\$STUB_LOG\""
release STUB_ANNOTATE_ERR='Error from server (NotFound): applications.argoproj.io "demo" not found'; rc=$?
check "release: NotFound is tolerated: returns 0" "[[ $rc -eq 0 ]]"
release STUB_ANNOTATE_ERR='Unable to connect to the server: dial tcp: i/o timeout'; rc=$?
check "release: any other error returns 1" "[[ $rc -eq 1 ]]"
check "release: the error is printed" "grep -q 'i/o timeout' \"\$work/out\""

# the refresh-consumed predicate: names the Applications still carrying the annotation (column 5)
pred_n() { ( . "$root/lib/argo.sh"; _pred_refresh_pending <<< "$1" ); }
check "predicate names rows with the refresh annotation" "[[ \"\$(pred_n \$'a\tSynced\tHealthy\t\thard\nb\tSynced\tHealthy\t\t\n')\" == a ]]"
check "predicate prints nothing when none carries it" "[[ -z \"\$(pred_n \$'a\tSynced\tHealthy\t\t\n')\" ]]"

# the operations-done predicate: .operation set (column 6) counts even while
# operationState.phase still shows the previous operation's result
ops_n() { ( . "$root/lib/argo.sh"; _pred_ops_done <<< "$1" ); }
check "ops: Running is named" "[[ \"\$(ops_n \$'a\tSynced\tHealthy\tRunning\t\t\n')\" == a ]]"
check "ops: .operation set before the phase reads Running is named" "[[ \"\$(ops_n \$'a\tSynced\tHealthy\tSucceeded\t\t{\"sync\":{}}\n')\" == a ]]"
check "ops: done with no .operation prints nothing" "[[ -z \"\$(ops_n \$'a\tSynced\tHealthy\tSucceeded\t\t\n')\" ]]"
sh_n() { ( . "$root/lib/argo.sh"; _pred_synced_healthy <<< "$1" ); }
check "synced-healthy: the stragglers are named" "[[ \"\$(sh_n \$'a\tSynced\tHealthy\t\t\t\t{}\nb\tOutOfSync\tHealthy\t\t\t\t{\"prune\":true}\nc\tSynced\tDegraded\t\t\t\t{}\n')\" == \$'b\nc' ]]"
# column 7 is .spec.syncPolicy.automated: an Application that syncs by hand is
# settled once Healthy (OutOfSync there waits for a human, not for Git), while
# one with automated sync must reach Synced
check "synced-healthy: a manual-sync Application that is Healthy but OutOfSync is not a straggler" "[[ -z \"\$(sh_n \$'d\tOutOfSync\tHealthy\t\t\t\t\n')\" ]]"
check "synced-healthy: a manual-sync Application that is not Healthy is still named" "[[ \"\$(sh_n \$'e\tOutOfSync\tDegraded\t\t\t\t\n')\" == e ]]"
check "synced-healthy: an automated Application that is Healthy but OutOfSync is still named" "[[ \"\$(sh_n \$'f\tOutOfSync\tHealthy\t\t\t\t{}\n')\" == f ]]"
# column 8 is .spec.syncPolicy.automated.enabled (Argo CD 3.x): false pauses
# automated sync while keeping the block, so it counts as manual sync
check "synced-healthy: automated.enabled false is manual sync: Healthy but OutOfSync is not a straggler" "[[ -z \"\$(sh_n \$'g\tOutOfSync\tHealthy\t\t\t\t{\"enabled\":false}\tfalse\n')\" ]]"
check "synced-healthy: automated.enabled true still requires Synced" "[[ \"\$(sh_n \$'h\tOutOfSync\tHealthy\t\t\t\t{\"enabled\":true}\ttrue\n')\" == h ]]"
check "the rows query carries .spec.syncPolicy.automated.enabled" "grep -qF '{.spec.syncPolicy.automated.enabled}' \"\$root/lib/argo.sh\""
check "the rows query carries .spec.syncPolicy.automated as its last column" "grep -qF '{.spec.syncPolicy.automated}' \"\$root/lib/argo.sh\""
# a wait that times out names the stragglers on one line and details each from
# one list request (the stub answers every get with the same rows)
printf '%s' $'a\tSynced\tHealthy\t\t\t\t{}\nb\tOutOfSync\tHealthy\tRunning\t\t\t{}\nc\tSynced\tDegraded\tFailed\t\t\t{}\n' > "$STUB_STATE"
( . "$root/lib/argo.sh"; argo_wait 0 "Synced and Healthy" _pred_synced_healthy ) > "$work/unh" 2>&1; rc=$?
check "timeout: the stragglers are named on the timeout line" "[[ $rc -eq 1 ]] && grep -q 'Still not there: b c' \"\$work/unh\""
check "timeout: each straggler gets one detail line, from a single list request" "grep -q '^   b: OutOfSync' \"\$work/unh\" && grep -q '^   c: Synced' \"\$work/unh\" && ! grep -q '^   a:' \"\$work/unh\" && [[ \$(grep -c 'KUBECTL get application' \"\$STUB_LOG\") -eq 2 ]]"
# every read failing: the timeout line still prints (set -u callers), with no names
( set -u; export STUB_GET_ERR='Unable to connect to the server'; . "$root/lib/argo.sh"; argo_wait 0 "Synced and Healthy" _pred_synced_healthy ) > "$work/unh" 2>&1; rc=$?
check "timeout: when every read failed the wait still ends on its timeout line under set -u" "[[ $rc -eq 1 ]] && grep -q 'query failed' \"\$work/unh\" && grep -q 'Still not there: \$' \"\$work/unh\" && ! grep -q 'unbound variable' \"\$work/unh\""
check "the rows query carries .operation" "grep -qF '{.operation}' \"\$root/lib/argo.sh\""

# the health pre-check: names of the Applications not Healthy, and a list that
# cannot be read is a failure, never "all healthy"
unh_n() { ( . "$root/lib/argo.sh"; _pred_unhealthy_names <<< "$1" ); }
check "unhealthy: Degraded and Progressing are named, Healthy is not" "[[ \"\$(unh_n \$'a\tSynced\tHealthy\t\t\t\nb\tSynced\tDegraded\t\t\t\nc\tOutOfSync\tProgressing\t\t\t\n')\" == \$'b\nc' ]]"
check "unhealthy: a row with no health yet is named" "[[ \"\$(unh_n \$'a\tSynced\t\t\t\t\n')\" == a ]]"
oos_n() { ( . "$root/lib/argo.sh"; _pred_outofsync_names <<< "$1" ); }
check "outofsync: Healthy but OutOfSync is named; unhealthy rows are left to the health check" "[[ \"\$(oos_n \$'a\tSynced\tHealthy\t\t\t\nb\tOutOfSync\tHealthy\t\t\t\nc\tOutOfSync\tDegraded\t\t\t\n')\" == b ]]"
( export STUB_GET_ERR='Unable to connect to the server'; . "$root/lib/argo.sh"; argo_outofsync_apps ) > "$work/unh" 2>&1; rc=$?
check "argo_outofsync_apps fails loud when the list cannot be read" "[[ $rc -eq 1 ]] && grep -q 'could not list' \"\$work/unh\""
printf '%s' $'a\tSynced\tHealthy\t\t\t\nb\tSynced\tDegraded\t\t\t\n' > "$STUB_STATE"
( . "$root/lib/argo.sh"; argo_unhealthy_apps ) > "$work/unh" 2>&1; rc=$?
check "argo_unhealthy_apps lists the unhealthy names" "[[ $rc -eq 0 ]] && [[ \"\$(cat \"\$work/unh\")\" == b ]]"
( export STUB_GET_ERR='Unable to connect to the server'; . "$root/lib/argo.sh"; argo_unhealthy_apps ) > "$work/unh" 2>&1; rc=$?
check "argo_unhealthy_apps fails loud when the list cannot be read" "[[ $rc -eq 1 ]] && grep -q 'could not list' \"\$work/unh\" && grep -q 'Unable to connect' \"\$work/unh\""

# the EnvironmentConfig release: an Application listing the object without
# requiresPruning still holds it; requiresPruning, or no status, does not
printf '%s' '{"items":[{"metadata":{"name":"a"},"status":{"resources":[{"kind":"EnvironmentConfig","name":"cluster-identity"}]}},{"metadata":{"name":"b"},"status":{"resources":[{"kind":"EnvironmentConfig","name":"cluster-identity","requiresPruning":true}]}},{"metadata":{"name":"c"}}]}' > "$STUB_STATE"
( . "$root/lib/argo.sh"; _argo_envconfig_holders cluster-identity ) > "$work/unh" 2>&1; rc=$?
check "release: only the Application listing the object without requiresPruning holds it" "[[ $rc -eq 0 ]] && [[ \"\$(cat \"\$work/unh\")\" == a ]]"
( . "$root/lib/argo.sh"; argo_wait_envconfig_released cluster-identity 0 ) > "$work/unh" 2>&1; rc=$?
check "release: the wait times out naming the holder" "[[ $rc -eq 1 ]] && grep -q 'still some Application' \"\$work/unh\" && grep -q '(a)' \"\$work/unh\""
printf '%s' '{"items":[{"metadata":{"name":"b"},"status":{"resources":[{"kind":"EnvironmentConfig","name":"cluster-identity","requiresPruning":true}]}}]}' > "$STUB_STATE"
( . "$root/lib/argo.sh"; argo_wait_envconfig_released cluster-identity 0 ) > "$work/unh" 2>&1; rc=$?
check "release: requiresPruning everywhere means released" "[[ $rc -eq 0 ]] && grep -q 'no Application lists' \"\$work/unh\""
( export STUB_GET_ERR='Unable to connect to the server'; . "$root/lib/argo.sh"; argo_wait_envconfig_released cluster-identity 0 ) > "$work/unh" 2>&1; rc=$?
check "release: an unreadable list is never read as released" "[[ $rc -eq 1 ]] && grep -q 'query failed' \"\$work/unh\""

echo "---"; [ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
