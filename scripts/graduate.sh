#!/usr/bin/env bash
# graduate.sh — repoint a cluster's stable git Service from the seed to its
# Forgejo, roll it back, or retire the seed (realm Phase 3 design, 3b-3).
#   scripts/graduate.sh <realm> <cluster> [--accept-diff] [--accept-unverified]
#   scripts/graduate.sh <realm> <cluster> --rollback [--refresh-seed] [--accept-diff|--accept-unverified]
#   scripts/graduate.sh <realm> <cluster> --retire-seed [--force]
# Follows kubectl's current context; refuses when the live identity names
# another cluster. Reads both servers by port-forward; writes only the Service,
# the hard refresh, and (test role, or --refresh-seed) a verbatim push.
# The repositories compared and pushed are the realm's Forgejo claim
# (cluster/forgejo/claim.yaml), the same list the puller fills.
# Both port-forwards are this run's own (a listener already on 3000 or 3001 is
# refused: it could be another cluster's server), and one run holds the cluster
# at a time (ConfigMap gitops/graduate-lock; a dead run's is deleted by hand).
# Credentials never reach argv or output: curl reads a 0600 config (-K) and git
# asks a GIT_ASKPASS helper that answers per server, so every URL carries the
# user name only.
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
. "$SCRIPT_DIR/lib/gitea.sh"; . "$SCRIPT_DIR/lib/hydrate.sh"; . "$SCRIPT_DIR/lib/identity.sh"; . "$SCRIPT_DIR/lib/gitops.sh"
. "$SCRIPT_DIR/lib/kube-context.sh"; . "$SCRIPT_DIR/lib/argo.sh"; . "$SCRIPT_DIR/lib/seed-access.sh"
usage() { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//'; exit 1; }
[[ $# -ge 2 && "${1:-}" != -* ]] || usage
REALM="$1"; CLUSTER="$2"; shift 2
MODE=graduate; ACCEPT_DIFF=0; ACCEPT_UNVERIFIED=0; REFRESH_SEED=0; FORCE=0
while [[ $# -gt 0 ]]; do case "$1" in
  --rollback) MODE=rollback ;; --retire-seed) MODE=retire ;; --accept-diff) ACCEPT_DIFF=1 ;;
  --accept-unverified) ACCEPT_UNVERIFIED=1 ;; --refresh-seed) REFRESH_SEED=1 ;; --force) FORCE=1 ;;
  *) echo "❌ unknown argument $1" >&2; exit 1 ;; esac; shift; done
[[ $REFRESH_SEED -eq 0 || "$MODE" == rollback ]] || { echo "❌ --refresh-seed belongs to --rollback" >&2; exit 1; }
[[ $FORCE -eq 0 || "$MODE" == retire ]] || { echo "❌ --force belongs to --retire-seed" >&2; exit 1; }

# The repository list is the realm's claim; an unreadable one is fatal before anything else.
REALM_DIR="${REALM_DIR:-$(dirname "$(dirname "$SCRIPT_DIR")")/realms/$REALM}"
claim="$(hydrate_claim_repos "$REALM_DIR")" || exit 1
REPOS=(); while read -r name _; do [[ -n "$name" ]] && REPOS+=("$name"); done <<<"$claim"
[[ ${#REPOS[@]} -gt 0 ]] || { echo "❌ no repositories in the claim under $REALM_DIR" >&2; exit 1; }

live="$(identity_live_value cluster)" || exit 1
[[ "$live" == "$CLUSTER" ]] || { echo "❌ the current context is cluster '${live:-?}', not '$CLUSTER'" >&2; exit 1; }
ROLE="$(identity_live_value role)" || exit 1
MATURITY="$(identity_live_value maturity)" || exit 1
TARGET="$(identity_live_value environment)" || exit 1
# The role gates the prod puller check and the test-role populate: an unknown one must not read as lab.
case "$ROLE" in lab|test|prod) ;; *) echo "❌ the live identity's role is '${ROLE:-unset}', not lab, test or prod" >&2; exit 1 ;; esac
require_kube_context "$TARGET" || exit 1
gitops_require_manifest_org "$REALM" || exit 1
ORG="$(gitops_canonical_org "$REALM")"; VORG="$(gitops_vendor_org "$REALM")"

# Both port-forwards (the seed's PF_PID, Forgejo's PF_FJ) end with the command,
# so 3000 and 3001 are free for the next one and never reach a stale cluster.
# umask first: every file under $work (passwords, curl config, askpass) is private from creation.
umask 077; work=$(mktemp -d) || exit 1
# shellcheck disable=SC2329  # invoked by the EXIT trap below
cleanup() { [[ -z "${LOCKED:-}" ]] || kubectl delete configmap "$LOCK" -n "$GITOPS_NAMESPACE" --ignore-not-found >/dev/null 2>&1; rm -rf "$work"; [[ -z "${FJ_AUTH:-}" ]] || rm -rf "$(dirname "$FJ_AUTH")"; [[ -z "${SEED_AUTH:-}" ]] || rm -rf "$(dirname "$SEED_AUTH")"; local p; for p in "${PF_PID:-}" "${PF_FJ:-}"; do [[ -n "$p" ]] || continue; kill "$p" 2>/dev/null; wait "$p" 2>/dev/null; done; }
trap cleanup EXIT

# One run at a time per cluster: graduate, rollback and retire all move or remove what the git Service
# points at, so a rollback landing between retire's target check and its uninstall would leave the
# Service on a seed that no longer exists. kubectl create is atomic: AlreadyExists means another run holds it.
LOCK=graduate-lock
lock_take() {
  local err
  err=$(kubectl create configmap "$LOCK" -n "$GITOPS_NAMESPACE" --from-literal=mode="$MODE" --from-literal=since="$(date -u +%Y-%m-%dT%H:%M:%SZ)" 2>&1 >/dev/null) && { LOCKED=1; return 0; }
  if [[ "$err" == *AlreadyExists* ]]; then
    echo "❌ another graduate.sh run holds $GITOPS_NAMESPACE/$LOCK (kubectl get configmap $LOCK -n $GITOPS_NAMESPACE -o yaml says its mode and start); wait for it, or delete that ConfigMap if the run is dead" >&2
  else echo "❌ could not take the lock $GITOPS_NAMESPACE/$LOCK: ${err//$'\r'/}" >&2; fi
  return 1
}

# git asks this helper for passwords; the prompt names the server, so each gets its own.
git_auth_setup() {
  [[ -z "${GITEA_PASS:-}" ]] || printf '%s' "$GITEA_PASS" > "$work/seedpw"
  # shellcheck disable=SC2016  # $1 is the helper's own, expanded when git runs it
  printf '#!/bin/sh\ncase "$1" in\n  *:3001*) cat "%s/fjpw" ;;\n  *) cat "%s/seedpw" ;;\nesac\n' "$work" "$work" > "$work/askpass"
  chmod 700 "$work/askpass"; export GIT_ASKPASS="$work/askpass" GIT_TERMINAL_PROMPT=0
  # git asks configured credential helpers before GIT_ASKPASS (and would store the answer): an empty value resets the list.
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=credential.helper GIT_CONFIG_VALUE_0=
}
seed_open() { # port-forward the seed on 3000 ourselves; sets SEED_BASE; idempotent
  [[ -z "${SEED_BASE:-}" ]] || return 0
  # The shared helper honors TARGET_SERVER, GITEA_HOST and GITEA_SCHEME from the environment; inherited
  # values would send the seed side to Forgejo or a route. This run reads the seed by its own port-forward only.
  TARGET_SERVER=seed GITEA_HOST=localhost:3000 GITEA_SCHEME=http
  seed_access_open || return 1
  # seed_access_open reuses a listener already on 3000 after checking only its server family, and the
  # forward it starts can lose the port in the gap before it binds: either way localhost:3000 could be
  # another cluster's seed, and the comparisons (and --refresh-seed's push) would run against that one.
  kill -0 "${PF_PID:-}" 2>/dev/null \
    || { echo "❌ localhost:3000 was not opened by this run's port-forward (a listener was already there, or ours exited), so it may not be this cluster's seed; stop whatever holds the port and re-run" >&2; return 1; }
  SEED_BASE="$GITEA_SCHEME://$GITEA_USER@$GITEA_HOST"; git_auth_setup
}
forgejo_open() { # port-forward forgejo-http on 3001; sets FJ_URL FJ_BASE FJ_AUTH; idempotent; every failure prints its own message
  [[ -z "${FJ_BASE:-}" ]] || return 0
  local user fam
  kubectl port-forward svc/forgejo-http -n forgejo 3001:3000 >/dev/null 2>&1 & PF_FJ=$!
  for _ in $(seq 1 30); do kill -0 "$PF_FJ" 2>/dev/null || break; curl -fsS --max-time 2 http://localhost:3001/api/healthz >/dev/null 2>&1 && break; sleep 1; done
  # kubectl exits when 3001 is taken (another cluster's Forgejo, say); whatever holds the port would pass every check below.
  kill -0 "$PF_FJ" 2>/dev/null || { echo "❌ the port-forward to forgejo-http exited, so localhost:3001 is not this cluster's Forgejo; stop whatever holds the port (another port-forward?) and re-run" >&2; return 1; }
  curl -fsS --max-time 2 http://localhost:3001/api/healthz >/dev/null 2>&1 || { echo "❌ Forgejo is not answering /api/healthz" >&2; return 1; }
  fam=$(GITEA_PROBE_URL=http://localhost:3001/api/v1/version seed_access_server_family)
  [[ "$fam" == forgejo ]] || { echo "❌ localhost:3001 does not answer as Forgejo (${fam:-version unreadable}); stop whatever holds the port" >&2; return 1; }
  user=$(kubectl get secret -n forgejo forgejo-admin -o jsonpath='{.data.username}' | base64 --decode) || { echo "❌ could not read the forgejo/forgejo-admin username" >&2; return 1; }
  [[ -n "$user" ]] || { echo "❌ forgejo/forgejo-admin has an empty username" >&2; return 1; }
  kubectl get secret -n forgejo forgejo-admin -o jsonpath='{.data.password}' | base64 --decode > "$work/fjpw" || { echo "❌ could not read the forgejo/forgejo-admin password" >&2; return 1; }
  FJ_AUTH=$(GITEA_USER="$user" GITEA_PASS="$(cat "$work/fjpw")" gitea_curl_auth_file) || { echo "❌ could not write the Forgejo curl config" >&2; return 1; }
  FJ_URL=http://localhost:3001; FJ_BASE="http://$user@localhost:3001"; git_auth_setup
}
fj_api() { curl -sS -o "$work/resp" -w '%{http_code}' -K "$FJ_AUTH" "$FJ_URL/api/v1$1"; }
# Tags every Application pins on a vendor repository: PINS holds "repo<TAB>tag" lines.
load_pins() {
  [[ -z "${PINS_LOADED:-}" ]] || return 0
  PINS=$(kubectl get applications -n argo -o json | jq -r --arg v "$VORG" '.items[] | (.spec.source.repoURL // "") as $u | select($u | test("/" + $v + "/")) | [($u | capture("/(?<r>[^/]+)\\.git$").r), .spec.source.targetRevision] | @tsv') \
    || { echo "❌ could not read the Applications' pinned vendor tags" >&2; return 1; }
  PINS_LOADED=1
}
tags_resolve_on() { # $1 base url (user only, no password) → 0 when every pinned tag exists there
  local ok=0 r t host; host="${1#*://}"; host="${host#*@}"
  while IFS=$'\t' read -r r t; do [[ -z "$r" ]] && continue
    git ls-remote --exit-code --tags "$1/$VORG/$r.git" "refs/tags/$t" >/dev/null 2>&1 || { echo "   vendor tag $r@$t missing on $host" >&2; ok=1; }
  done <<<"$PINS"; return $ok
}
tree_sha() { # $1 url $2 ref → the tree sha of that commit, via a shallow fetch (nothing when unreadable)
  local d="$work/t-$RANDOM" out=""; git init -q "$d" && git -C "$d" fetch -q --depth 1 "$1" "$2" 2>/dev/null && out=$(git -C "$d" rev-parse "FETCH_HEAD^{tree}"); rm -rf "$d"; printf '%s' "$out"
}
content_diff() { # $1 from-base $2 from-ref $3 to-base $4 to-ref → 0 same, 1 some differ, 2 some unreadable (listed either way)
  local diff=0 unreadable=0 r a b
  for r in "${REPOS[@]}"; do a=$(tree_sha "$1/$ORG/$r.git" "$2"); b=$(tree_sha "$3/$ORG/$r.git" "$4")
    if [[ -z "$a" || -z "$b" ]]; then echo "   $r: a tree is unreadable"; unreadable=1
    elif [[ "$a" != "$b" ]]; then echo "   $r: trees differ (${a:0:12} vs ${b:0:12})"; diff=1; fi
  done
  [[ $unreadable -eq 0 ]] || return 2; return $diff
}
check_content() { # $1 from-base $2 from-ref $3 to-base $4 to-ref $5 what-would-change → 0 go on; 1 unreadable; 2 differs and not accepted
  content_diff "$1" "$2" "$3" "$4"
  case $? in
    0) return 0 ;;
    2) echo "❌ a repository could not be compared; nothing is guessed (--accept-diff does not cover this)" >&2; return 1 ;;
    *) [[ $ACCEPT_DIFF -eq 1 ]] || { echo "❌ $5; re-run with --accept-diff" >&2; return 2; } ;;
  esac
}
populate_test_forgejo() { # role test: push the seed's trees verbatim into Forgejo (same push update-embedded-git.sh --target forgejo makes)
  echo "📤 role test: filling Forgejo from the seed"; local r d
  for r in "${REPOS[@]}"; do d="$work/p-$r"; git clone -q "$SEED_BASE/$ORG/$r.git" "$d" || return 1
    git -C "$d" push -q --force "$FJ_BASE/$ORG/$r.git" HEAD:refs/heads/main || return 1; done
}
# The puller's last run succeeded. Its state ConfigMap is the record; before that
# exists the newest Job of CronJob forgejo-puller stands in. Only NotFound counts
# as absent: any other failure is a refusal.
puller_ok() {
  local out rc jobs n
  out=$(kubectl get configmap -n forgejo forgejo-puller-state -o jsonpath='{.data.state\.json}' 2>"$work/err"); rc=$?
  if [[ $rc -eq 0 ]]; then
    jq -e '(.repos | length > 0) and ([.repos[].lastResult] | all(. == "ok"))' <<<"$out" >/dev/null 2>&1 && return 0
    echo "❌ the puller's last run did not succeed for every repository (forgejo/forgejo-puller-state)" >&2; return 1
  fi
  grep -q NotFound "$work/err" || { echo "❌ could not read forgejo/forgejo-puller-state: $(tr -d '\r' < "$work/err")" >&2; return 1; }
  jobs=$(kubectl get jobs -n forgejo -o json 2>"$work/err") || { echo "❌ could not read the forgejo Jobs: $(tr -d '\r' < "$work/err")" >&2; return 1; }
  n=$(jq -r '[.items[] | select(any(.metadata.ownerReferences[]?; .kind == "CronJob" and .name == "forgejo-puller"))] | sort_by(.metadata.creationTimestamp) | if length == 0 then "none" else (last.status.succeeded // 0) end' <<<"$jobs" 2>/dev/null)
  [[ "$n" =~ ^[0-9]+$ && "$n" -ge 1 ]] && return 0
  if [[ "$n" == none ]]; then echo "❌ no Job of CronJob forgejo-puller exists, so the puller has not been seen to succeed" >&2
  else echo "❌ the newest Job of CronJob forgejo-puller did not succeed" >&2; fi
  return 1
}
maturity_ok() { [[ "$MATURITY" == durable || "$MATURITY" == full ]] || { echo "❌ maturity is '$MATURITY'; graduation needs durable or full" >&2; return 1; }; }
preconditions() {
  forgejo_open || return 1
  load_pins || return 1
  local r code
  for r in "${REPOS[@]}"; do code=$(fj_api "/repos/$ORG/$r/branches/main"); [[ "$code" == 200 ]] || { echo "❌ Forgejo $ORG/$r has no main (HTTP $code)" >&2; return 1; }; done
  while IFS=$'\t' read -r r _; do [[ -z "$r" ]] && continue; code=$(fj_api "/repos/$VORG/$r"); [[ "$code" == 200 ]] || { echo "❌ vendor mirror $VORG/$r missing on Forgejo" >&2; return 1; }; done <<<"$PINS"
  if [[ "$ROLE" == prod ]]; then puller_ok || return 1; fi
  tags_resolve_on "$FJ_BASE" || { echo "❌ a pinned vendor tag does not resolve on Forgejo" >&2; return 1; }
}
repoint_and_wait() { gitops_ensure_git_service "$1" || return 1; argo_hard_refresh_all || return 1; argo_wait_refresh_consumed && argo_wait_operations_done 900 && argo_wait_synced_healthy 1200; }
refresh_seed() { # push Forgejo main verbatim into the seed, then ask its vendor mirrors to sync
  echo "📤 refreshing the seed from Forgejo main"; local r d code
  for r in "${REPOS[@]}"; do d="$work/r-$r"; git clone -q --branch main "$FJ_BASE/$ORG/$r.git" "$d" || return 1
    git -C "$d" push -q --force "$SEED_BASE/$ORG/$r.git" HEAD:refs/heads/main || return 1; done
  SEED_AUTH=$(gitea_curl_auth_file) || return 1
  while IFS=$'\t' read -r r _; do [[ -z "$r" ]] && continue
    code=$(curl -sS -o /dev/null -w '%{http_code}' -K "$SEED_AUTH" -X POST "$GITEA_API_URL/api/v1/repos/$VORG/$r/mirror-sync" 2>/dev/null) || true
    [[ "$code" == 2* ]] || echo "⚠ mirror-sync of $VORG/$r failed (HTTP ${code:-none}); the run goes on" >&2; done <<<"$PINS"
  rm -rf "$(dirname "$SEED_AUTH")"; SEED_AUTH=""
}
report_unverified() { # Forgejo unreadable: seed snapshot's Source-Commit trailer vs the commit the puller recorded
  echo "⚠ Forgejo cannot be read: comparing the seed snapshots' Source-Commit trailers with the revisions the cluster recorded (UNVERIFIED)"
  local r d trailer rec bad=0
  for r in "${REPOS[@]}"; do d="$work/s-$r"; git init -q "$d"
    if ! git -C "$d" fetch -q --depth 1 "$SEED_BASE/$ORG/$r.git" HEAD 2>/dev/null; then
      printf '   %-18s seed snapshot unreadable\n' "$r"; bad=1; continue; fi
    trailer=$(git -C "$d" log -1 --format=%B FETCH_HEAD | sed -n 's/^Source-Commit: //p')
    rec=$(kubectl get configmap -n forgejo forgejo-puller-state -o jsonpath='{.data.state\.json}' 2>/dev/null | jq -r --arg n "$r" '.repos[$n].commit // ""' 2>/dev/null)
    printf '   %-18s seed snapshot from %s, cluster recorded %s %s\n' "$r" "${trailer:-?}" "${rec:-?}" "$([[ "$trailer" == "$rec" && -n "$rec" ]] && echo same || echo DIFFERENT)"
  done
  [[ $bad -eq 0 ]] || { echo "❌ a seed snapshot is unreadable: rollback would point the cluster at a repository it cannot read (--accept-unverified does not cover this)" >&2; return 1; }
}

do_graduate() {
  seed_open || return 1
  maturity_ok || return 1
  forgejo_open || return 1
  if [[ "$ROLE" == test ]]; then populate_test_forgejo || return 1; fi
  preconditions || return 1
  echo "🔍 content: seed HEAD vs Forgejo main"
  check_content "$SEED_BASE" HEAD "$FJ_BASE" main "the repoint would change what the cluster runs" || return $?
  repoint_and_wait "$GIT_FORGEJO_SERVICE" || return 1
  echo "✅ $CLUSTER reads Forgejo. The seed stays as the rollback target (≥3 days; prod: until Phase 4's drills)."
}
do_rollback() {
  seed_open || return 1
  load_pins || return 1
  local fj=0; forgejo_open && fj=1
  # The refresh comes first: it is what puts a missing seed tag back (the mirror sync).
  if [[ $REFRESH_SEED -eq 1 ]]; then
    [[ $fj -eq 1 ]] || { echo "❌ --refresh-seed needs Forgejo readable" >&2; return 1; }
    refresh_seed || return 1
  fi
  tags_resolve_on "$SEED_BASE" || { echo "❌ a pinned vendor tag does not resolve on the seed; rollback would leave that Application unable to sync" >&2; return 1; }
  if [[ $fj -eq 1 ]]; then
    echo "🔍 content: Forgejo main vs seed HEAD"
    check_content "$FJ_BASE" main "$SEED_BASE" HEAD "rollback would change what the cluster runs (or use --refresh-seed)" || return $?
  else
    report_unverified || return 1
    [[ $ACCEPT_UNVERIFIED -eq 1 ]] || { echo "❌ unverified; re-run with --accept-unverified to repoint anyway" >&2; return 2; }
  fi
  repoint_and_wait "$GIT_SEED_SERVICE" || return 1
  echo "✅ $CLUSTER reads the seed again."
}
iso_epoch() { # $1 YYYY-MM-DDTHH:MM:SSZ → epoch seconds; GNU date first, then BSD/macOS date (which has no -d)
  [[ -n "$1" ]] || return 1; date -u -d "$1" +%s 2>/dev/null || date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null; }
do_retire() {
  local at age ts target
  target=$(gitops_git_service_target) || return 1
  [[ "$target" == "$GIT_FORGEJO_SERVICE" ]] || { echo "❌ the git Service does not point at Forgejo; nothing to retire from" >&2; return 1; }
  [[ "$ROLE" != prod ]] || { echo "❌ a prod cluster keeps its seed until the Phase 4 restore drills pass (the record's retirement gates); not implemented here by design" >&2; return 1; }
  at=$(kubectl get service git -n gitops -o jsonpath='{.metadata.annotations.nordri\.siliconsaga\.org/repointed-at}' 2>"$work/err") \
    || { echo "❌ could not read the git Service: $(tr -d '\r' < "$work/err")" >&2; return 1; }
  ts=$(iso_epoch "$at")
  if [[ -n "$at" && "$ts" =~ ^[0-9]+$ ]]; then
    age=$(( $(date -u +%s) - ts ))
    [[ $age -ge 259200 || $FORCE -eq 1 ]] || { echo "❌ repointed $((age/3600))h ago; the seed stays at least 72h (--force overrides only this)" >&2; return 1; }
  else
    [[ $FORCE -eq 1 ]] || { echo "❌ the git Service records no readable repoint time, so 72h cannot be shown (--force overrides only this)" >&2; return 1; }
  fi
  preconditions || return 1
  helm uninstall gitea -n gitea && kubectl delete namespace gitea --wait=false || return 1
  echo "✅ seed retired on $CLUSTER"
}

lock_take || exit 1
case "$MODE" in
  graduate) do_graduate ;;
  rollback) do_rollback ;;
  retire) do_retire ;;
esac
exit $?
