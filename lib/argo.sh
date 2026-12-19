#!/usr/bin/env bash
# lib/argo.sh — helpers over ArgoCD Applications in namespace argo: the waits
# (read-only), plus the two writes migrate.sh needs, Prune=false and the
# resources-finalizer removal.
ARGO_NS="${ARGO_NS:-argo}"
ARGO_REQUEST_TIMEOUT=30

# One line per Application, name first, so one with no sync status yet still
# shows up: name<TAB>sync<TAB>health<TAB>opphase<TAB>refresh-annotation<TAB>operation<TAB>automated<TAB>automated-enabled
# The last column is the requested .operation itself (compact JSON, empty when
# none is pending): it is set before operationState.phase turns Running, and
# the phase still shows the previous operation's result in that window.
_argo_rows() {
    kubectl get applications -n "$ARGO_NS" --request-timeout="${1:-30}s" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.sync.status}{"\t"}{.status.health.status}{"\t"}{.status.operationState.phase}{"\t"}{.metadata.annotations.argocd\.argoproj\.io/refresh}{"\t"}{.operation}{"\t"}{.spec.syncPolicy.automated}{"\t"}{.spec.syncPolicy.automated.enabled}{"\n"}{end}' | tr -d '\r'
}

# argo_wait <timeout> <label> <predicate-fn>: the predicate reads the rows on
# stdin and prints the name of every Application not yet there, one per line;
# the wait returns 0 once it prints none. On timeout the stragglers are named
# with their sync, health and last operation (Idunn, 2026-11-28: the 900s wait
# ran out on three Applications and said only "3 not yet done syncing").
# kubectl has no request timeout of its own, so every request is bounded: by
# what is left of the deadline, and by ARGO_REQUEST_TIMEOUT at most. A failed
# query is reported as a failure, never as "nothing unsettled".
argo_wait() {
    # names starts empty: when every read fails it is still expanded on the
    # timeout line, and the callers run under set -u.
    local timeout="$1" label="$2" pred="$3" start elapsed remaining bounded rows names="" n detail
    start=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start )); remaining=$(( timeout - elapsed ))
        bounded=$(( remaining > 0 && remaining < ARGO_REQUEST_TIMEOUT ? remaining : ARGO_REQUEST_TIMEOUT ))
        if rows=$(_argo_rows "$bounded" 2>/dev/null); then
            names=$("$pred" <<< "$rows")
            n=$(printf '%s\n' "$names" | awk 'NF {c++} END {print c+0}')
            echo "   ${elapsed}s: $n not yet $label"
            [[ -n "$rows" && "$n" -eq 0 ]] && return 0
        else
            echo "   ${elapsed}s: query failed" >&2
        fi
        if [[ "$elapsed" -ge "$timeout" ]]; then
            # The names stand on their own; the detail (sync health phase: message)
            # is one bounded request for every Application, never one per name.
            echo "❌ Timeout after ${timeout}s waiting for Applications to be $label. Still not there: ${names//$'\n'/ }" >&2
            if detail=$(kubectl get applications -n "$ARGO_NS" --request-timeout="${ARGO_REQUEST_TIMEOUT}s" -o jsonpath='{range .items[*]}{.metadata.name}{"\t"}{.status.sync.status} {.status.health.status} {.status.operationState.phase}: {.status.operationState.message}{"\n"}{end}' 2>/dev/null); then
                awk -F'\t' -v want=" ${names//$'\n'/ } " 'index(want, " " $1 " ") { print "   " $1 ": " substr($0, length($1) + 2) }' <<< "${detail//$'\r'/}" >&2
            fi
            return 1
        fi
        sleep 20
    done
}
_pred_settled() { awk -F'\t' '$1!="" && ($2=="" || $2=="Unknown") {print $1}'; }
# Column 7 is .spec.syncPolicy.automated (empty when the Application syncs by
# hand) and column 8 its `enabled` (Argo CD 3.x: false pauses automated sync
# while keeping the block, so it counts as manual too). A manual-sync
# Application is settled once Healthy: OutOfSync there waits for a human, not
# for Git (xenforo held graduate's wait on GKE, 2026-12-16, by design). One
# with automated sync active must reach Synced.
_pred_synced_healthy() { awk -F'\t' '$1!="" && ($3!="Healthy" || ($7!="" && $8!="false" && $2!="Synced")) {print $1}'; }
_pred_ops_done() { awk -F'\t' '$1!="" && ($4=="Running" || $4=="Terminating" || $6!="") {print $1}'; }
argo_wait_settled() { argo_wait "${1:-900}" "settled (not Unknown)" _pred_settled; }
argo_wait_synced_healthy() { argo_wait "${1:-900}" "Synced and Healthy" _pred_synced_healthy; }
argo_wait_operations_done() { argo_wait "${1:-900}" "done syncing" _pred_ops_done; }

# migrate.sh's pre-checks, before it changes anything: the names of the
# Applications not Healthy right now, and of those Healthy but not Synced, one
# per line (nothing when none). Health is the refusal: it survives the Git
# switch. Sync status describes the old Git, which step 6 replaces, so it is a
# warning; only a diff that does not converge for another reason (a webhook
# adding fields the manifest lacks) outlives the switch, and that is what the
# warning is for. A failed query is a failure (status 1, the error on stderr),
# never an empty list.
_pred_unhealthy_names() { awk -F'\t' '$1!="" && $3!="Healthy" {print $1}'; }
_pred_outofsync_names() { awk -F'\t' '$1!="" && $3=="Healthy" && $2!="Synced" {print $1}'; }
_argo_names_where() {
    local pred="$1" rows errf
    errf=$(mktemp) || return 1
    if ! rows=$(_argo_rows "$ARGO_REQUEST_TIMEOUT" 2>"$errf"); then
        echo "❌ could not list the Applications in $ARGO_NS:" >&2; cat "$errf" >&2; rm -f "$errf"; return 1
    fi
    rm -f "$errf"
    "$pred" <<< "$rows"
}
argo_unhealthy_apps() { _argo_names_where _pred_unhealthy_names; }
argo_outofsync_apps() { _argo_names_where _pred_outofsync_names; }

# The Applications that still list EnvironmentConfig <name> as their own (in
# .status.resources without requiresPruning), space-separated; nothing when
# none. identity.sh refuses the take-over while there is one, so migrate.sh
# waits here first: the adopted layer4-fundamentals Application is rewritten by
# its ApplicationSet after step 6 and needs a reconcile before the object shows
# as requiresPruning. A failed query is a failure, never "released".
_argo_envconfig_holders() {
    kubectl get applications -n "$ARGO_NS" --request-timeout="${ARGO_REQUEST_TIMEOUT}s" -o json \
      | jq -r --arg n "$1" '[.items[] | select(any(.status.resources // [] | .[]; .kind == "EnvironmentConfig" and .name == $n and ((.requiresPruning // false) | not))) | .metadata.name] | join(" ")' | tr -d '\r'
}
argo_wait_envconfig_released() { # <name> <timeout-seconds>
    local name="$1" timeout="${2:-300}" start elapsed holders
    start=$(date +%s)
    while true; do
        elapsed=$(( $(date +%s) - start ))
        if holders=$(_argo_envconfig_holders "$name" 2>/dev/null); then
            if [[ -z "$holders" ]]; then echo "   ${elapsed}s: no Application lists EnvironmentConfig $name as its own"; return 0; fi
            echo "   ${elapsed}s: EnvironmentConfig $name still listed as their own by: $holders"
        else
            holders=""; echo "   ${elapsed}s: query failed" >&2
        fi
        if [[ "$elapsed" -ge "$timeout" ]]; then
            echo "❌ Timeout after ${timeout}s: EnvironmentConfig $name is still some Application's own${holders:+ ($holders)}. Its Git should no longer carry the object: refresh that Application and check its source, then re-run." >&2
            return 1
        fi
        sleep 10
    done
}
argo_hard_refresh_all() { kubectl annotate applications.argoproj.io -n "$ARGO_NS" --all argocd.argoproj.io/refresh=hard --overwrite >/dev/null; }

# Block until no Application still carries the refresh annotation: ArgoCD removes
# it once the controller has processed the refresh, so this is the proof that the
# waits after argo_hard_refresh_all read post-reconcile status, not stale status.
_pred_refresh_pending() { awk -F'\t' '$1!="" && $5!="" {print $1}'; }
argo_wait_refresh_consumed() { argo_wait "${1:-300}" "past the refresh request" _pred_refresh_pending; }

# Annotate an Application argocd.argoproj.io/sync-options: Prune=false, so the
# parent that syncs it skips it when Git stops carrying it, instead of pruning
# it (and, if a finalizer came back, cascading). Git does not own this
# annotation, so the parent's self-heal leaves it in place. Any other sync
# option already there is kept. Returns 0 when the annotation is on (or the
# Application does not exist), 1 otherwise.
argo_hold_prune() {
    local app="$1" errf cur new
    errf=$(mktemp) || return 1
    if ! cur=$(kubectl get application -n "$ARGO_NS" "$app" -o 'jsonpath={.metadata.annotations.argocd\.argoproj\.io/sync-options}' 2>"$errf"); then
        if grep -q 'NotFound' "$errf"; then
            rm -f "$errf"; echo "   $app: not found, nothing to hold"; return 0
        fi
        echo "❌ $app: could not read its sync options:" >&2; cat "$errf" >&2; rm -f "$errf"; return 1
    fi
    rm -f "$errf"
    cur="${cur//$'\r'/}"
    case ",${cur// /}," in *,Prune=false,*) echo "   $app: already Prune=false"; return 0 ;; esac
    new="Prune=false"; [[ -n "$cur" ]] && new="$cur,Prune=false"
    kubectl annotate application -n "$ARGO_NS" "$app" "argocd.argoproj.io/sync-options=$new" --overwrite >/dev/null \
        || { echo "❌ $app: annotating Prune=false failed" >&2; return 1; }
    echo "   $app: marked Prune=false"
}

# Remove the argocd.argoproj.io/sync-options annotation again (the counterpart
# of argo_hold_prune), so the parent's next sync may prune the Application. Only
# call it once no resources finalizer can come back. Returns 0 when the
# annotation is gone (or the Application does not exist), 1 otherwise.
argo_release_prune() {
    local app="$1" errf
    errf=$(mktemp) || return 1
    if ! kubectl annotate application -n "$ARGO_NS" "$app" argocd.argoproj.io/sync-options- >/dev/null 2>"$errf"; then
        if grep -q 'NotFound' "$errf"; then
            rm -f "$errf"; echo "   $app: not found, nothing to release"; return 0
        fi
        echo "❌ $app: removing the sync-options annotation failed:" >&2; cat "$errf" >&2; rm -f "$errf"; return 1
    fi
    rm -f "$errf"
    echo "   $app: Prune=false released"
}

# Drop ArgoCD's resources finalizer(s) so a later prune orphans the resources
# instead of deleting them (design, Decision 4 step 1). Every other finalizer is
# kept. Returns 0 only when no resources finalizer remains (or the Application
# does not exist, so there is nothing to adopt); any other outcome returns 1.
argo_remove_finalizer() {
    local app="$1" prefix="resources-finalizer.argocd.argoproj.io" errf fins n keep body
    errf=$(mktemp) || return 1
    if ! fins=$(kubectl get application -n "$ARGO_NS" "$app" -o jsonpath='{.metadata.finalizers}' 2>"$errf"); then
        if grep -q 'NotFound' "$errf"; then
            rm -f "$errf"; echo "   $app: not found, nothing to adopt"; return 0
        fi
        echo "❌ $app: could not read its finalizers:" >&2; cat "$errf" >&2; rm -f "$errf"; return 1
    fi
    rm -f "$errf"
    fins=$(printf '%s' "$fins" | tr -d '\r')
    [[ -n "$fins" ]] || fins='[]'
    n=$(printf '%s' "$fins" | jq --arg p "$prefix" '[.[] | select(startswith($p))] | length') \
        || { echo "❌ $app: unreadable finalizer list: $fins" >&2; return 1; }
    [[ "$n" -gt 0 ]] || { echo "   $app: no resources finalizer"; return 0; }
    keep=$(printf '%s' "$fins" | jq -c --arg p "$prefix" '[.[] | select(startswith($p) | not)]') || return 1
    body=$(jq -cn --argjson f "$keep" '{metadata:{finalizers:$f}}') || return 1
    kubectl patch application -n "$ARGO_NS" "$app" --type merge -p "$body" >/dev/null \
        || { echo "❌ $app: patching the finalizers failed" >&2; return 1; }
    # Two checked steps, not a pipe: without the caller's pipefail a failed get
    # would read as an empty list, a false "removed".
    if ! fins=$(kubectl get application -n "$ARGO_NS" "$app" -o jsonpath='{.metadata.finalizers}' 2>/dev/null); then
        echo "❌ $app: could not re-read its finalizers after the patch" >&2; return 1
    fi
    fins=$(printf '%s' "$fins" | tr -d '\r')
    [[ -n "$fins" ]] || fins='[]'
    n=$(printf '%s' "$fins" | jq --arg p "$prefix" '[.[] | select(startswith($p))] | length') || return 1
    [[ "$n" -eq 0 ]] || { echo "❌ $app: a resources finalizer is still present after the patch: $fins" >&2; return 1; }
    echo "   $app: resources finalizer removed"
}
