#!/usr/bin/env bash
# shellcheck disable=SC2015
# The stubs below are shell source in single quotes, expanded when sourced or run:
# shellcheck disable=SC2016
# Unit test for scripts/graduate.sh: the preconditions, the content check, the
# repoint, rollback (with Forgejo down too), retirement and the test-role
# populate step. graduate.sh runs from a scratch copy of the component whose
# libs are stubs; kubectl, git, curl, helm and sleep are recording stubs on PATH.
# Everything records into one file ($LOG), so line numbers give the order.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
fails=0
check() { if eval "$2"; then echo "ok - $1"; else echo "NOT OK - $1"; fails=$((fails+1)); fi; }

for f in scripts/graduate.sh tests/unit/graduate-test.sh; do
  check "$f is executable in the index (100755)" '[[ "$(git -C "$root" ls-files -s "$f" | cut -c1-6)" == 100755 ]]'
done

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir -p "$work/nordri/scripts" "$work/nordri/lib" "$work/bin" "$work/realm"
cp "$root/scripts/graduate.sh" "$work/nordri/scripts/graduate.sh" 2>/dev/null
export LOG="$work/log" OUT="$work/out" FJ_MARK="$work/fj-pushed" ASKOUT="$work/askpass.out"

stub() { printf '%s\n' "$2" > "$work/nordri/$1"; }
stub lib/gitea.sh 'gitea_curl_auth_file() { local d; d=$(mktemp -d); printf "user = \"x\"\n" > "$d/auth.curl"; echo "CALL gitea_curl_auth_file $GITEA_USER" >> "$LOG"; printf "%s" "$d/auth.curl"; }'
stub lib/hydrate.sh 'hydrate_claim_repos() { echo "CALL hydrate_claim_repos $1" >> "$LOG"; [[ -z "${STUB_CLAIM_FAIL:-}" ]] || { echo "claim unreadable" >&2; return 1; }; printf "nordri a/nordri\nmimir a/mimir\nheimdall a/heimdall\n"; }'
stub lib/identity.sh 'identity_live_value() { case "$1" in cluster) printf "%s" "${STUB_LIVE_CLUSTER-c1}" ;; role) printf "%s" "${STUB_ROLE-lab}" ;; maturity) printf "%s" "${STUB_MATURITY-durable}" ;; environment) printf "%s" "${STUB_ENV-homelab}" ;; esac; }'
stub lib/kube-context.sh 'require_kube_context() { echo "CALL require_kube_context $*" >> "$LOG"; }'
stub lib/gitops.sh 'GITOPS_NAMESPACE=gitops; GIT_SEED_SERVICE="gitea-http.gitea.svc.cluster.local"; GIT_FORGEJO_SERVICE="forgejo-http.forgejo.svc.cluster.local"
gitops_canonical_org() { printf "%s" "${1#realm-}"; }
gitops_vendor_org() { printf "%s-vendor" "${1#realm-}"; }
gitops_git_service_target() { printf "%s" "${STUB_TARGET-forgejo-http.forgejo.svc.cluster.local}"; }
gitops_ensure_git_service() { echo "CALL gitops_ensure_git_service $1" >> "$LOG"; }
gitops_require_manifest_org() { echo "CALL gitops_require_manifest_org $1" >> "$LOG"; [[ "${1#realm-}" == siliconsaga ]] || { echo "❌ realm $1 hydrates into org ${1#realm-}, not siliconsaga" >&2; return 1; }; }'
stub lib/argo.sh 'argo_hard_refresh_all() { echo "CALL argo_hard_refresh_all" >> "$LOG"; [[ -z "${STUB_REFRESH_FAIL:-}" ]]; }
argo_wait_refresh_consumed() { echo "CALL argo_wait_refresh_consumed" >> "$LOG"; }
argo_wait_operations_done() { echo "CALL argo_wait_operations_done $1" >> "$LOG"; }
argo_wait_synced_healthy() { echo "CALL argo_wait_synced_healthy $1" >> "$LOG"; }'
stub lib/seed-access.sh 'seed_access_server_family() { local v; v=$(curl -fsS --max-time 5 "$GITEA_PROBE_URL" | jq -r ".version // empty"); [[ -n "$v" ]] || return 1; if [[ "$v" == *+gitea-* ]]; then echo forgejo; else echo gitea; fi; }
seed_access_open() { echo "CALL seed_access_open" >> "$LOG"; echo "SEED_ACCESS TARGET_SERVER=${TARGET_SERVER:-} GITEA_HOST=${GITEA_HOST:-} GITEA_SCHEME=${GITEA_SCHEME:-}" >> "$LOG"; GITEA_USER=seeduser; GITEA_PASS=seedpw9; GITEA_HOST=localhost:3000; GITEA_SCHEME=http
  GITEA_API_URL=http://localhost:3000; GITEA_GIT_BASE=http://seeduser:seedpw9@localhost:3000
  if [[ -n "${STUB_SEED_REUSED:-}" ]]; then echo "   Reusing existing gitea endpoint at localhost:3000."; return 0; fi
  kubectl port-forward svc/gitea-http -n gitea 3000:3000 >/dev/null 2>&1 & PF_PID=$!
  until [[ -e "$LOG.pf3000" || -e "$LOG.pf3000-dead" ]]; do :; done; [[ ! -e "$LOG.pf3000-dead" ]] || wait "$PF_PID"; return 0; }'

# kubectl: every call is logged; the cluster's answers come from STUB_* variables.
cat > "$work/bin/kubectl" <<'EOF'
#!/usr/bin/env bash
echo "kubectl $*" >> "$LOG"
case "$*" in
  *port-forward*3001:3000*) [[ -z "${STUB_PF_DIES:-}" ]] || exit 1; exec tail -f /dev/null ;;
  *port-forward*3000:3000*) [[ -z "${STUB_SEED_PF_DIES:-}" ]] || { : > "$LOG.pf3000-dead"; exit 1; }
    # bash stays the child graduate.sh kills and waits for: an exec'd tail can miss a SIGTERM sent during the exec
    trap 'kill $t 2>/dev/null; exit 0' TERM; tail -f /dev/null & t=$!; : > "$LOG.pf3000"; wait $t ;;
  *"create configmap graduate-lock"*) [[ -z "${STUB_LOCK_HELD:-}" ]] || { echo 'Error from server (AlreadyExists): configmaps "graduate-lock" already exists' >&2; exit 1; }; exit 0 ;;
  *jsonpath={.data.username}*) printf '%s' "${STUB_FJ_USER-admin}" | base64; exit 0 ;;
  *jsonpath={.data.password}*) printf s3cr3tpw | base64; exit 0 ;;
  *forgejo-puller-state*)
    case "${STUB_STATE_MODE:-absent}" in
      absent) echo 'Error from server (NotFound): configmaps "forgejo-puller-state" not found' >&2; exit 1 ;;
      error) echo 'Unable to connect to the server: connection refused' >&2; exit 1 ;;
      *) cat "$STUB_STATE_FILE"; exit 0 ;;
    esac ;;
  "get jobs"*) [[ -z "${STUB_JOBS_FAIL:-}" ]] || { echo 'jobs: connection refused' >&2; exit 1; }
    if [[ -n "${STUB_JOBS_FILE:-}" ]]; then cat "$STUB_JOBS_FILE"; else echo '{"items":[]}'; fi; exit 0 ;;
  "get applications"*) cat <<'JSON'
{"items":[{"spec":{"source":{"repoURL":"http://git.gitops.svc/siliconsaga-vendor/keycloak-k8s-resources.git","targetRevision":"26.0.0"}}},
{"spec":{"source":{"repoURL":"http://git.gitops.svc/siliconsaga/nordri.git","targetRevision":"HEAD"}}}]}
JSON
    exit 0 ;;
  *repointed-at*) printf '%s' "${STUB_REPOINTED_AT:-}"; exit 0 ;;
esac
exit 0
EOF
cat > "$work/bin/git" <<'EOF'
#!/usr/bin/env bash
echo "git $*" >> "$LOG"
echo "gitenv ${GIT_CONFIG_KEY_0:-}=${GIT_CONFIG_VALUE_0:-}" >> "$LOG"
if [[ -n "${STUB_ASKPASS_PROBE:-}" && -n "${GIT_ASKPASS:-}" ]]; then
  { "$GIT_ASKPASS" "Password for 'http://u@localhost:3000': "; echo; "$GIT_ASKPASS" "Password for 'http://u@localhost:3001': "; echo; } > "$ASKOUT"
fi
dir=""; if [[ "$1" == -C ]]; then dir=$2; shift 2; fi
cmd=$1; shift
case "$cmd" in
  init) mkdir -p "${@: -1}" ;;
  clone) mkdir -p "${@: -1}" ;;
  fetch) url=${*: -2:1}; if [[ "$url" == *3001* && -n "${STUB_FJ_TREE_FAIL:-}" ]]; then exit 1; fi
    if [[ "$url" == *3000* && -n "${STUB_SEED_FETCH_FAIL:-}" ]]; then exit 1; fi; echo "$url" > "$dir/url"; echo "${*: -1}" > "$dir/ref" ;;
  rev-parse) url=$(cat "$dir/url"); repo=$(basename "$url" .git); ref=$(cat "$dir/ref" 2>/dev/null)
    if [[ -n "${STUB_FJ_HEAD_DIFFERS:-}" ]]; then { [[ "$url" == *3001* && "$ref" == HEAD ]] && echo "treeH-$repo-0000000000" || echo "tree-$repo-0000000000"; }
    elif [[ -n "${STUB_SAME_TREES:-}" ]]; then echo "tree-$repo-0000000000"; elif [[ "$url" == *3001* ]]; then echo "treeF-$repo-0000000000"; else echo "treeS-$repo-0000000000"; fi ;;
  ls-remote) url=${*: -2:1}
    if [[ "$url" == *3001* && -n "${STUB_TAG_MISSING_FORGEJO:-}" ]]; then exit 2; fi
    if [[ "$url" != *3001* && -n "${STUB_TAG_MISSING_SEED:-}" ]]; then exit 2; fi ;;
  log) echo "Source-Commit: ${STUB_TRAILER:-aaa}" ;;
  push) if [[ "$*" == *3001* ]]; then : > "$FJ_MARK"; fi ;;
esac
exit 0
EOF
cat > "$work/bin/curl" <<'EOF'
#!/usr/bin/env bash
echo "curl $*" >> "$LOG"
out=""; w=""; url=""
while [[ $# -gt 0 ]]; do
  case "$1" in -o) out=$2; shift ;; -w) w=$2; shift ;; -K|-X|--max-time) shift ;; -*) ;; *) url=$1 ;; esac; shift
done
code=200
case "$url" in
  */api/healthz) [[ -z "${STUB_FJ_DOWN:-}" ]] || exit 22; exit 0 ;;
  */api/v1/version) if [[ -n "${STUB_FJ_FAMILY:-}" ]]; then echo '{"version":"1.22.0"}'; else echo '{"version":"11.0.0+gitea-1.22.0"}'; fi; exit 0 ;;
  */mirror-sync) [[ -z "${STUB_MIRROR_FAIL:-}" ]] || code=500 ;;
  */branches/main) if [[ -n "${STUB_FJ_EMPTY:-}" && ! -e "$FJ_MARK" ]]; then code=404; fi
    [[ -z "${STUB_MISSING_REPO:-}" || "$url" != */$STUB_MISSING_REPO/branches/main ]] || code=404 ;;
  */repos/*-vendor/*) [[ -z "${STUB_MISSING_VENDOR:-}" ]] || code=404 ;;
esac
[[ -z "$out" ]] || : > "$out"
[[ -z "$w" ]] || printf '%s' "$code"
exit 0
EOF
printf '#!/usr/bin/env bash\necho "helm $*" >> "$LOG"\nexit 0\n' > "$work/bin/helm"
printf '#!/usr/bin/env bash\nexit 0\n' > "$work/bin/sleep"
chmod +x "$work/bin/"*
export PATH="$work/bin:$PATH" REALM_DIR="$work/realm"

printf '%s' '{"repos":{"nordri":{"lastResult":"ok","commit":"aaa"},"mimir":{"lastResult":"ok","commit":"aaa"},"heimdall":{"lastResult":"ok","commit":"aaa"}}}' > "$work/state-ok.json"
printf '%s' '{"repos":{"nordri":{"lastResult":"ok","commit":"aaa"},"mimir":{"lastResult":"error","commit":"aaa"}}}' > "$work/state-bad.json"
jobs() { # $1 older succeeded, $2 newer succeeded (any value; "none" drops the newer one)
  # Jobs are ordered by creationTimestamp (no startTime: a Job not yet started must still count);
  # the newer matching Job is listed first so an unsorted or startTime-sorted read fails; two newer
  # decoys must be ignored: another CronJob's Job, and a non-CronJob owner of the same name.
  local newer='{"metadata":{"creationTimestamp":"2026-11-30T10:00:00Z","ownerReferences":[{"kind":"CronJob","name":"forgejo-puller"}]},"status":{"succeeded":'"$2"'}},'
  [[ "$2" == none ]] && newer=''
  printf '{"items":[%s{"metadata":{"creationTimestamp":"2026-11-29T10:00:00Z","ownerReferences":[{"kind":"CronJob","name":"forgejo-puller"}]},"status":{"succeeded":%s}},{"metadata":{"creationTimestamp":"2026-12-01T10:00:00Z","ownerReferences":[{"kind":"CronJob","name":"other"}]},"status":{"succeeded":0}},{"metadata":{"creationTimestamp":"2026-12-02T10:00:00Z","ownerReferences":[{"kind":"Workflow","name":"forgejo-puller"}]},"status":{"succeeded":0}}]}' "$newer" "$1"
}
jobs 1 1 > "$work/jobs-ok.json"; jobs 1 0 > "$work/jobs-newest-failed.json"; jobs 0 none > "$work/jobs-none-ok.json"
printf '{"items":[{"metadata":{"ownerReferences":[{"name":"other"}]},"status":{"startTime":"2026-12-01T10:00:00Z","succeeded":1}}]}' > "$work/jobs-nopuller.json"

run() { : > "$LOG"; rm -f "$FJ_MARK" "$LOG.pf3000" "$LOG.pf3000-dead"; bash "$work/nordri/scripts/graduate.sh" "$@" > "$OUT" 2>&1; rc=$?; }
line() { grep -n -m1 -- "$1" "$LOG" | cut -d: -f1; }
logged() { grep -q -- "$1" "$LOG"; }
said() { grep -q -- "$1" "$OUT"; }
G="realm-siliconsaga c1"
FJ=forgejo-http.forgejo.svc.cluster.local

run; check "no arguments: usage, exit 1" '[[ $rc -eq 1 ]] && said "graduate.sh"'
run $G --bogus; check "unknown argument: exit 1" '[[ $rc -eq 1 ]] && said "unknown argument"'
run $G --force; check "--force outside --retire-seed: exit 1" '[[ $rc -eq 1 ]]'
run $G --refresh-seed; check "--refresh-seed outside --rollback: exit 1" '[[ $rc -eq 1 ]]'

STUB_CLAIM_FAIL=1 run $G
check "unreadable claim: exit 1 before any kubectl call" '[[ $rc -eq 1 ]] && ! logged "^kubectl" && ! logged "CALL seed_access_open"'
STUB_SAME_TREES=1 run $G
check "repository list comes from the realm claim, not a hardcoded list" 'logged "CALL hydrate_claim_repos $work/realm" && logged "mimir.git" && ! logged "nidavellir"'

STUB_LIVE_CLUSTER=other run $G; check "live identity names another cluster: exit 1" '[[ $rc -eq 1 ]] && said "not .c1."'
STUB_ROLE=bogus run $G
check "an unknown live role is refused naming lab, test or prod; nothing opened, no lock" '[[ $rc -eq 1 ]] && said "lab, test or prod" && ! logged "port-forward" && ! logged "create configmap"'
run realm-other c1
check "a realm whose org nordri's manifests do not read is refused before anything opens" '[[ $rc -eq 1 ]] && logged "CALL gitops_require_manifest_org realm-other" && ! logged "port-forward" && ! logged "create configmap"'
TARGET_SERVER=forgejo GITEA_HOST=gitea.example.org GITEA_SCHEME=https STUB_SAME_TREES=1 run $G
check "the seed is opened as the seed on localhost:3000 over http, whatever TARGET_SERVER/GITEA_HOST/GITEA_SCHEME the environment carries" '[[ $rc -eq 0 ]] && logged "SEED_ACCESS TARGET_SERVER=seed GITEA_HOST=localhost:3000 GITEA_SCHEME=http"'
check "no GNU-only base64 -d (macOS runs this too; the other scripts use --decode)" '! grep -q "base64 -d" "$root/scripts/graduate.sh"'
STUB_MATURITY=bootstrap run $G; check "maturity not durable: exit 1, names maturity" '[[ $rc -eq 1 ]] && said "maturity" && said "durable or full" && ! logged "gitops_ensure_git_service"'
STUB_FJ_DOWN=1 run $G; check "Forgejo unhealthy: exit 1, one accurate message" '[[ $rc -eq 1 ]] && said "healthz" && ! said "does not answer as Forgejo" && ! logged "gitops_ensure_git_service"'
STUB_FJ_FAMILY=gitea run $G
check "port 3001 answering as Gitea: one message naming the family, no healthz line" '[[ $rc -eq 1 ]] && said "does not answer as Forgejo" && ! said "healthz" && ! logged "gitops_ensure_git_service"'
STUB_FJ_USER='' run $G
check "empty forgejo-admin username: one message naming it, no healthz line" '[[ $rc -eq 1 ]] && said "forgejo-admin" && ! said "healthz" && ! logged "gitops_ensure_git_service"'
STUB_MISSING_REPO=heimdall run $G; check "repository missing on Forgejo: exit 1 naming it" '[[ $rc -eq 1 ]] && said "heimdall"'
STUB_MISSING_VENDOR=1 run $G; check "vendor mirror missing on Forgejo: exit 1" '[[ $rc -eq 1 ]] && said "vendor mirror"'
STUB_TAG_MISSING_FORGEJO=1 STUB_SAME_TREES=1 run $G
check "pinned vendor tag missing on Forgejo: exit 1 naming repo@tag and host only" '[[ $rc -eq 1 ]] && said "keycloak-k8s-resources@26.0.0 missing on localhost:3001" && ! logged "gitops_ensure_git_service"'

run $G; check "differing trees without --accept-diff: exit 2, no repoint" '[[ $rc -eq 2 ]] && said "accept-diff" && ! logged "gitops_ensure_git_service"'
run $G --accept-diff
check "differing trees with --accept-diff: repoints" '[[ $rc -eq 0 ]] && logged "CALL gitops_ensure_git_service $FJ"'
a=$(line "gitops_ensure_git_service"); b=$(line "argo_hard_refresh_all"); c=$(line "argo_wait_operations_done"); d=$(line "argo_wait_synced_healthy")
check "repoint, then refresh, then both waits, in that order" '[[ -n "$a" && -n "$b" && -n "$c" && -n "$d" && $a -lt $b && $b -lt $c && $c -lt $d ]]'
b2=$(line "argo_wait_refresh_consumed")
check "the hard refresh is waited out (argo_wait_refresh_consumed) between the refresh and the status waits" '[[ -n "$b2" && $b -lt $b2 && $b2 -lt $c ]]'
check "the Forgejo curl config comes from gitea_curl_auth_file with the admin user" 'logged "CALL gitea_curl_auth_file admin"'
check "every git call resets credential helpers (GIT_CONFIG_*)" '[[ $(grep -c "^gitenv " "$LOG") -gt 0 && $(grep "^gitenv " "$LOG" | grep -vc "^gitenv credential.helper=$") -eq 0 ]]'
STUB_REFRESH_FAIL=1 STUB_SAME_TREES=1 run $G
check "a failed hard refresh stops the run before any wait (exit 1, no success line)" '[[ $rc -eq 1 ]] && ! logged "argo_wait_refresh_consumed" && ! logged "argo_wait_operations_done" && ! said "reads Forgejo"'
STUB_PF_DIES=1 STUB_SAME_TREES=1 run $G
check "the Forgejo port-forward exits (3001 held elsewhere): exit 1 naming the port-forward; no credential read, no repoint" '[[ $rc -eq 1 ]] && said "port-forward" && said "3001" && ! logged "jsonpath={.data.password}" && ! logged "gitops_ensure_git_service"'
STUB_SEED_REUSED=1 STUB_SAME_TREES=1 run $G
check "a listener already on 3000 is not reused (another cluster's seed?): exit 1 naming the port; nothing read from it, no repoint" '[[ $rc -eq 1 ]] && said "3000" && ! logged "fetch .*3000" && ! logged "gitops_ensure_git_service"'
STUB_SEED_PF_DIES=1 STUB_SAME_TREES=1 run $G
check "the seed port-forward exits (3000 taken in the gap): exit 1 naming the port, no repoint" '[[ $rc -eq 1 ]] && said "3000" && ! logged "gitops_ensure_git_service"'
STUB_LOCK_HELD=1 STUB_SAME_TREES=1 run $G
check "another run holds the lock: exit 1 naming the ConfigMap; no port-forward, no repoint" '[[ $rc -eq 1 ]] && said "graduate-lock" && ! logged "port-forward" && ! logged "gitops_ensure_git_service"'
STUB_SAME_TREES=1 run $G
l=$(line "create configmap graduate-lock -n gitops"); e=$(line "gitops_ensure_git_service"); u=$(line "delete configmap graduate-lock -n gitops")
check "the lock (ConfigMap gitops/graduate-lock) is taken before the repoint and released after it" '[[ $rc -eq 0 && -n "$l" && -n "$e" && -n "$u" && $l -lt $e && $e -lt $u ]]'
STUB_MATURITY=bootstrap run $G
check "a refused run releases the lock too" '[[ $rc -eq 1 ]] && logged "create configmap graduate-lock" && logged "delete configmap graduate-lock"'
STUB_ASKPASS_PROBE=1 run $G --accept-diff
check "the askpass helper answers the seed password for :3000 and the Forgejo password for :3001" '[[ "$(cat "$ASKOUT")" == "$(printf "seedpw9\ns3cr3tpw\n")" ]]'
STUB_FJ_TREE_FAIL=1 run $G --accept-diff
check "a tree that cannot be read refuses even with --accept-diff" '[[ $rc -eq 1 ]] && said "unreadable" && ! logged "gitops_ensure_git_service"'
STUB_SAME_TREES=1 run $G
check "identical trees: repoints without a flag" '[[ $rc -eq 0 ]] && logged "gitops_ensure_git_service $FJ"'
check "no credential in argv, the log or the output (graduate)" '! grep -q "s3cr3tpw\|seedpw9" "$LOG" "$OUT"'

# prod: the puller must have succeeded; the ConfigMap is the record, its absence falls back to the CronJob's Jobs
STUB_ROLE=prod STUB_SAME_TREES=1 STUB_STATE_MODE=file STUB_STATE_FILE="$work/state-ok.json" run $G
check "prod, puller state all ok: repoints" '[[ $rc -eq 0 ]] && logged "gitops_ensure_git_service"'
STUB_ROLE=prod STUB_SAME_TREES=1 STUB_STATE_MODE=file STUB_STATE_FILE="$work/state-bad.json" run $G
check "prod, puller state with a failed repo: exit 1" '[[ $rc -eq 1 ]] && said "puller" && ! logged "gitops_ensure_git_service"'
STUB_ROLE=prod STUB_SAME_TREES=1 STUB_STATE_MODE=error run $G
check "prod, ConfigMap read fails (not NotFound): exit 1" '[[ $rc -eq 1 ]] && ! logged "get jobs" && ! logged "gitops_ensure_git_service"'
STUB_ROLE=prod STUB_SAME_TREES=1 STUB_JOBS_FILE="$work/jobs-ok.json" run $G
check "prod, ConfigMap absent, newest puller Job succeeded: repoints" '[[ $rc -eq 0 ]] && logged "get jobs" && logged "gitops_ensure_git_service"'
STUB_ROLE=prod STUB_SAME_TREES=1 STUB_JOBS_FILE="$work/jobs-newest-failed.json" run $G
check "prod, ConfigMap absent, newest puller Job failed (older one passed): exit 1" '[[ $rc -eq 1 ]] && said "forgejo-puller" && ! logged "gitops_ensure_git_service"'
STUB_ROLE=prod STUB_SAME_TREES=1 run $G
check "prod, ConfigMap absent, no Job at all: exit 1 naming the CronJob" '[[ $rc -eq 1 ]] && said "CronJob forgejo-puller"'
STUB_ROLE=prod STUB_SAME_TREES=1 STUB_JOBS_FILE="$work/jobs-nopuller.json" run $G
check "prod, ConfigMap absent, only another CronJob's Jobs: exit 1" '[[ $rc -eq 1 ]] && said "CronJob forgejo-puller"'
STUB_ROLE=prod STUB_SAME_TREES=1 STUB_JOBS_FAIL=1 run $G
check "prod, ConfigMap absent, Jobs unreadable: exit 1" '[[ $rc -eq 1 ]] && ! logged "gitops_ensure_git_service"'

# test role: Forgejo is filled from the seed first
STUB_ROLE=test STUB_SAME_TREES=1 run $G
p=$(line "push .*3001"); e=$(line "gitops_ensure_git_service")
check "test role pushes the seed's trees to Forgejo before the repoint" '[[ $rc -eq 0 && -n "$p" && -n "$e" && $p -lt $e ]]'
check "the test-role push covers every claim repository" '[[ $(grep -c "push .*3001" "$LOG") -eq 3 ]]'
STUB_FJ_EMPTY=1 STUB_ROLE=test STUB_SAME_TREES=1 run $G
check "test role, Forgejo starts empty: filled, then the repository check passes and it repoints" '[[ $rc -eq 0 && -e "$FJ_MARK" ]] && logged "gitops_ensure_git_service $FJ"'
STUB_FJ_EMPTY=1 STUB_ROLE=lab STUB_SAME_TREES=1 run $G
check "lab role, Forgejo empty: refused naming the missing main, no push" '[[ $rc -eq 1 ]] && said "has no main" && ! logged "push"'
STUB_ROLE=lab STUB_SAME_TREES=1 run $G
check "lab role does not push" '! logged "push"'
STUB_ROLE=test STUB_MATURITY=bootstrap run $G
check "test role: maturity is checked before anything is pushed" '[[ $rc -eq 1 ]] && ! logged "push"'

# rollback
STUB_SAME_TREES=1 run $G --rollback
check "rollback, same content: repoints at the seed with no flag" '[[ $rc -eq 0 ]] && logged "gitops_ensure_git_service gitea-http.gitea.svc.cluster.local"'
a=$(line "gitops_ensure_git_service"); b=$(line "argo_hard_refresh_all"); c=$(line "argo_wait_synced_healthy")
check "rollback refreshes and waits after the repoint" '[[ $a -lt $b && $b -lt $c ]]'
STUB_FJ_HEAD_DIFFERS=1 run $G --rollback
check "rollback compares Forgejo main with the seed HEAD, not Forgejo HEAD: same content repoints with no flag" '[[ $rc -eq 0 ]] && logged "gitops_ensure_git_service gitea-http"'
check "the rollback comparison fetches main from Forgejo and HEAD from the seed" 'grep -q "fetch .*3001.* main$" "$LOG" && grep -q "fetch .*3000.* HEAD$" "$LOG" && ! grep -q "fetch .*3001.* HEAD$" "$LOG"'
STUB_FJ_HEAD_DIFFERS=1 run $G
check "graduation compares the seed HEAD with Forgejo main" '[[ $rc -eq 0 ]] && grep -q "fetch .*3000.* HEAD$" "$LOG" && grep -q "fetch .*3001.* main$" "$LOG"'
run $G --rollback
check "rollback, differing content: exit 2 without --accept-diff" '[[ $rc -eq 2 ]] && ! logged "gitops_ensure_git_service"'
run $G --rollback --accept-diff
check "rollback, differing content, --accept-diff: repoints" '[[ $rc -eq 0 ]] && logged "gitops_ensure_git_service gitea-http"'
STUB_TAG_MISSING_SEED=1 STUB_SAME_TREES=1 run $G --rollback
check "rollback refuses when a pinned tag is missing on the seed" '[[ $rc -eq 1 ]] && said "seed" && ! logged "gitops_ensure_git_service"'
STUB_SAME_TREES=1 run $G --rollback --refresh-seed
check "--refresh-seed pushes Forgejo main to the seed (no credential in argv)" '[[ $rc -eq 0 ]] && logged "clone .*3001" && logged "push .*localhost:3000" && logged "mirror-sync"'
check "mirror-sync authenticates through curl -K" 'grep "mirror-sync" "$LOG" | grep -q -- "-K" && logged "CALL gitea_curl_auth_file seeduser"'
check "a healthy mirror-sync prints no warning" '! said "mirror-sync of"'
STUB_MIRROR_FAIL=1 STUB_SAME_TREES=1 run $G --rollback --refresh-seed
check "a failed mirror-sync warns naming the mirror, and the run goes on" '[[ $rc -eq 0 ]] && said "mirror-sync of siliconsaga-vendor/keycloak-k8s-resources failed" && logged "gitops_ensure_git_service gitea-http"'
STUB_TAG_MISSING_SEED=1 STUB_SAME_TREES=1 run $G --rollback --refresh-seed
a=$(line "push .*localhost:3000"); b=$(line "ls-remote")
check "--refresh-seed runs before the seed tag check (so it can fix a missing tag)" '[[ -n "$a" && -n "$b" && $a -lt $b ]] && logged "mirror-sync"'
STUB_SAME_TREES=1 run $G --rollback --refresh-seed
check "no credential in argv, the log or the output (rollback)" '! grep -q "s3cr3tpw\|seedpw9" "$LOG" "$OUT"'
STUB_SEED_REUSED=1 STUB_SAME_TREES=1 run $G --rollback --refresh-seed
check "--refresh-seed never writes to a listener this run did not open on 3000" '[[ $rc -eq 1 ]] && said "3000" && ! logged "push" && ! logged "gitops_ensure_git_service"'

STUB_FJ_DOWN=1 run $G --rollback
check "rollback with Forgejo down needs --accept-unverified (exit 2)" '[[ $rc -eq 2 ]] && said "UNVERIFIED" && said "accept-unverified" && ! logged "gitops_ensure_git_service"'
STUB_FJ_DOWN=1 STUB_STATE_MODE=file STUB_STATE_FILE="$work/state-ok.json" run $G --rollback
check "unverified report compares trailer with the recorded commit" '[[ $rc -eq 2 ]] && said "seed snapshot from aaa, cluster recorded aaa same"'
STUB_FJ_DOWN=1 STUB_TRAILER=zzz STUB_STATE_MODE=file STUB_STATE_FILE="$work/state-ok.json" run $G --rollback
check "unverified report flags a different commit" 'said "DIFFERENT"'
STUB_SEED_FETCH_FAIL=1 STUB_FJ_DOWN=1 STUB_STATE_MODE=file STUB_STATE_FILE="$work/state-ok.json" run $G --rollback
check "unverified report: an unreadable seed snapshot says unreadable, not DIFFERENT, and refuses (exit 1)" '[[ $rc -eq 1 ]] && said "unreadable" && ! said "DIFFERENT"'
STUB_SEED_FETCH_FAIL=1 STUB_FJ_DOWN=1 run $G --rollback --accept-unverified
check "an unreadable seed snapshot refuses rollback even with --accept-unverified (the seed is the destination)" '[[ $rc -eq 1 ]] && said "unreadable" && ! logged "gitops_ensure_git_service"'
STUB_FJ_DOWN=1 run $G --rollback --accept-unverified
check "rollback, Forgejo down, --accept-unverified: repoints; absent state prints ?" '[[ $rc -eq 0 ]] && logged "gitops_ensure_git_service gitea-http" && said "cluster recorded ?"'
STUB_FJ_DOWN=1 run $G --rollback --refresh-seed --accept-unverified
check "--refresh-seed with Forgejo down is refused (exit 1)" '[[ $rc -eq 1 ]] && said "refresh-seed" && ! logged "gitops_ensure_git_service"'

# retire
iso_ago() { # $1 seconds → that long ago as YYYY-MM-DDTHH:MM:SSZ; GNU date first, then BSD/macOS date (which has no -d)
  local t=$(( $(date -u +%s) - $1 )); date -u -d "@$t" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$t" +%Y-%m-%dT%H:%M:%SZ; }
old=$(iso_ago 345600); new=$(iso_ago 3600)
STUB_TARGET=gitea-http.gitea.svc.cluster.local STUB_REPOINTED_AT=$old STUB_SAME_TREES=1 run $G --retire-seed
check "retire while the Service reads the seed: exit 1" '[[ $rc -eq 1 ]] && ! logged "^helm"'
STUB_REPOINTED_AT=$new STUB_SAME_TREES=1 run $G --retire-seed
check "retire before three days: exit 1, names 72h" '[[ $rc -eq 1 ]] && said "72h" && ! logged "^helm"'
STUB_REPOINTED_AT=$new STUB_SAME_TREES=1 run $G --retire-seed --force
check "--force passes the duration: helm uninstall and namespace delete" '[[ $rc -eq 0 ]] && logged "^helm uninstall gitea -n gitea" && logged "delete namespace gitea"'
STUB_REPOINTED_AT=$old STUB_SAME_TREES=1 run $G --retire-seed
check "retire after three days: retires" '[[ $rc -eq 0 ]] && logged "^helm uninstall"'
h=$(line "^helm uninstall"); u=$(line "delete configmap graduate-lock")
check "retire holds the lock through the uninstall" '[[ -n "$h" && -n "$u" && $h -lt $u ]]'
STUB_LOCK_HELD=1 STUB_REPOINTED_AT=$old STUB_SAME_TREES=1 run $G --retire-seed
check "retire while another run holds the lock (a rollback, say): exit 1, no uninstall" '[[ $rc -eq 1 ]] && said "graduate-lock" && ! logged "^helm"'
STUB_ROLE=prod STUB_REPOINTED_AT=$old STUB_SAME_TREES=1 run $G --retire-seed --force
check "prod: retirement refused even with --force" '[[ $rc -eq 1 ]] && said "prod" && ! logged "^helm"'
STUB_REPOINTED_AT=$old STUB_MISSING_REPO=mimir run $G --retire-seed
check "retire re-checks Forgejo's preconditions first" '[[ $rc -eq 1 ]] && ! logged "^helm"'
STUB_REPOINTED_AT="" run $G --retire-seed
check "retire with no repoint time recorded refuses without --force" '[[ $rc -eq 1 ]] && ! logged "^helm"'

if [[ $fails -eq 0 ]]; then echo "ALL PASS"; else echo "$fails FAILED"; exit 1; fi
