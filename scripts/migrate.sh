#!/usr/bin/env bash
# migrate.sh — move a running cluster onto generic Git (realm Phase 3 design,
# 3a-5), safe to re-run. Usage: scripts/migrate.sh <realm> <cluster>
# Follows kubectl's current context (switching it is a human act); refuses when
# the live identity (if any) names another cluster. Hydrates from the local
# checkouts like update-embedded-git.sh, so run it from the branches you mean to
# migrate to. Nothing is deleted: the Applications the new Git adopts as
# ApplicationSets (which ones depends on the cluster's identity, see step 3), and
# the ones it drops, are held with Prune=false and have only their resources
# finalizer dropped, so adoption or the later prune cannot cascade. Their old parents still
# self-heal from the old repos until step 6 and can put the finalizer back, so
# the finalizers are cleared again once the parents read the new Git.
# Prune=false afterwards: the EnvironmentConfig written by identity.sh keeps it
# deliberately (inert after take-over, a safety plus). Adopted Applications lose
# it on adoption, since the ApplicationSet replaces non-preserved annotations.
# Orphaned Applications (the new Git no longer declares them) carry it only from
# step 3 until the release after the second finalizer pass in step 6. Nothing
# else carries it after this script.
# MIGRATE_SKIP_HYDRATE=1 is a test seam, not a dry run: it skips only the hydrate.
# Every other step (identity, finalizers, orgs, Service, root Applications,
# refreshes) still changes the cluster.
# MIGRATE_ACCEPT_UNHEALTHY=1 goes past the pre-check that refuses while any
# Application is not Healthy (step 8 would time out on it after the switch).
set -uo pipefail
SCRIPT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
. "$SCRIPT_DIR/lib/gitea.sh"; . "$SCRIPT_DIR/lib/hydrate.sh"; . "$SCRIPT_DIR/lib/identity.sh"
. "$SCRIPT_DIR/lib/gitops.sh"; . "$SCRIPT_DIR/lib/kube-context.sh"; . "$SCRIPT_DIR/lib/argo.sh"
REALM="${1:-}"; CLUSTER="${2:-}"
[[ -n "$REALM" && -n "$CLUSTER" ]] || { echo "Usage: scripts/migrate.sh <realm> <cluster>"; exit 1; }
REALM_DIR="${REALM_DIR:-$(dirname "$(dirname "$SCRIPT_DIR")")/realms/$REALM}"
NIDAVELLIR_DIR="${NIDAVELLIR_DIR:-$(dirname "$SCRIPT_DIR")/nidavellir}"; MIMIR_DIR="${MIMIR_DIR:-$(dirname "$SCRIPT_DIR")/mimir}"; HEIMDALL_DIR="${HEIMDALL_DIR:-$(dirname "$SCRIPT_DIR")/heimdall}"
VENDOR_MIRRORS="${VENDOR_MIRRORS:-keycloak-k8s-resources}"; HYDRATE_AUTO_INIT=true; HYDRATE_COMMITTER="Nordri Migrate"
# A missing checkout would leave its Applications on an empty repo: fatal here.
HYDRATE_REQUIRE_SRC=1
TARGET_SERVER=seed
TEMP_DIRS=()
# Stop the port-forward seed_access_open may have started and drop every temp
# hydration dir (their git config holds the seed credential).
cleanup() {
    [[ -n "${PF_PID:-}" ]] && kill "$PF_PID" 2>/dev/null
    [[ ${#TEMP_DIRS[@]} -gt 0 ]] && rm -rf "${TEMP_DIRS[@]}"
    return 0
}
trap cleanup EXIT

LIVE_TAILNET="$(identity_live_value tailnetNode)" || exit 1
IDENTITY="$(IDENTITY_LIVE_TAILNET="$LIVE_TAILNET" identity_resolve "$REALM_DIR" "$CLUSTER")" || exit 1
TARGET="$(printf '%s\n' "$IDENTITY" | sed -n 's/^environment=//p')"
require_kube_context "$TARGET" || exit 1
LIVE_CLUSTER="$(identity_live_value cluster)" || exit 1
if [[ -n "$LIVE_CLUSTER" && "$LIVE_CLUSTER" != "$CLUSTER" ]]; then
    echo "❌ This cluster's identity says it is '$LIVE_CLUSTER' (ConfigMap nordri/cluster-identity), not '$CLUSTER'. Check kubectl's current context." >&2
    exit 1
fi
# An undeclared cluster resolves to the lab defaults. Right for a lab; wrong for
# a cluster whose live identity already says test or prod, where a realm checkout
# that lacks (or misspells) clusters/<cluster>.yaml would have step 2 write the
# lab identity over it.
if [[ ! -f "$REALM_DIR/clusters/$CLUSTER.yaml" ]]; then
    LIVE_ROLE="$(identity_live_value role)" || exit 1
    LIVE_ENV="$(identity_live_value environment)" || exit 1
    if [[ ( -n "$LIVE_ROLE" && "$LIVE_ROLE" != lab ) || ( -n "$LIVE_ENV" && "$LIVE_ENV" != homelab ) ]]; then
        echo "❌ $REALM_DIR/clusters/$CLUSTER.yaml is missing, so the identity resolves to the lab defaults, but this cluster's live identity is role '${LIVE_ROLE:-?}' on '${LIVE_ENV:-?}'. Check the realm checkout (branch, spelling) before migrating." >&2
        exit 1
    fi
fi
gitops_require_manifest_org "$REALM" || exit 1
GITOPS_ORG="$(gitops_canonical_org "$REALM")"; GITOPS_VENDOR_ORG="$(gitops_vendor_org "$REALM")"

# On gke the velero ApplicationSet puts `prefix: <cluster>` on the
# BackupStorageLocation the moment it syncs (step 6); from then on Velero lists
# only <cluster>/backups/ and <cluster>/restores/, and anything still at the
# bucket root is invisible to a restore. docs/velero-gke.md has the copy; this
# refuses to switch until every root object has its copy under the prefix, name
# for name (a partial copy would pass a mere "something is there" check).
gcs_objects() { # every object under the gs:// prefix $1, one per line; nothing when it matches none; status 1 on any other failure
    local out
    if out="$(gcloud storage ls "$1**" 2>&1)"; then printf '%s\n' "$out"; return 0; fi
    [[ "$out" == *"matched no objects"* ]] && return 0
    echo "❌ gcloud storage ls $1** failed: $out" >&2; return 1
}
if [[ "$TARGET" == "gke" ]]; then
    GCP_PROJECT_ID="$(printf '%s\n' "$IDENTITY" | sed -n 's/^gcpProject=//p')"
    VELERO_BUCKET="gs://${GCP_PROJECT_ID}-velero"
    command -v gcloud >/dev/null 2>&1 || { echo "❌ gcloud is needed on gke to check that Velero's root backups were copied under $VELERO_BUCKET/$CLUSTER/ (docs/velero-gke.md)." >&2; exit 1; }
    # The copy is checked once, here, and velero switches to the prefix at step
    # 6: a backup that completes at the root in between has no copy and no
    # restore can see it. The schedules must be paused and no backup running
    # until the switch is through (the pause and its release are the
    # operator's, docs/velero-gke.md); this only refuses to start otherwise.
    # A read that fails is refused, never taken as "nothing there" (the same
    # rule as gcs_objects): an empty list is only trusted from a successful get.
    # Always the full group: on GKE a bare "backup" resolves to CloudNativePG's
    # kind (the legacy ArgoCD's cnpg), which has nothing in velero and would
    # read as "no backup running" (found on the 2026-11-29 run).
    SCHEDULES="$(kubectl get schedules.velero.io -n velero -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.spec.paused}{"\n"}{end}' 2>&1)" \
        || { echo "❌ could not read the velero Schedules: ${SCHEDULES//$'\r'/}" >&2; exit 1; }
    UNPAUSED="$(printf '%s\n' "${SCHEDULES//$'\r'/}" | awk -F'\t' 'NF && $2 != "true" { print $1 }')"
    if [[ -n "$UNPAUSED" ]]; then
        echo "❌ velero schedules still run: ${UNPAUSED//$'\n'/ }. A backup completing at the bucket root between this check and step 6 would have no copy under $VELERO_BUCKET/$CLUSTER/." >&2
        echo "   Pause them first (docs/velero-gke.md, 'Before GKE migrates'), then re-run; unpause after the switch." >&2
        exit 1
    fi
    BACKUPS="$(kubectl get backups.velero.io -n velero -o 'jsonpath={range .items[*]}{.metadata.name}{"\t"}{.status.phase}{"\n"}{end}' 2>&1)" \
        || { echo "❌ could not read the velero Backups: ${BACKUPS//$'\r'/}" >&2; exit 1; }
    # Anything not at rest counts, including a Backup with no phase yet: only
    # the four terminal phases are ignored.
    RUNNING="$(printf '%s\n' "${BACKUPS//$'\r'/}" | awk -F'\t' 'NF && $2 != "Completed" && $2 != "PartiallyFailed" && $2 != "Failed" && $2 != "FailedValidation" { print $1 }')"
    if [[ -n "$RUNNING" ]]; then
        echo "❌ velero backups still in progress: ${RUNNING//$'\n'/ }. Wait for them to finish, then re-run." >&2
        exit 1
    fi
    echo "   velero: every schedule paused, no backup in progress"
    for top in backups restores; do
        ROOT_OBJECTS="$(gcs_objects "$VELERO_BUCKET/$top/")" || exit 1
        if [[ -z "$ROOT_OBJECTS" ]]; then echo "   velero: nothing at $VELERO_BUCKET/$top/ to copy"; continue; fi
        PREFIXED_OBJECTS="$(gcs_objects "$VELERO_BUCKET/$CLUSTER/$top/")" || exit 1
        MISSING="$(comm -23 <(printf '%s\n' "$ROOT_OBJECTS" | sed "s#^$VELERO_BUCKET/##" | LC_ALL=C sort -u) \
                           <(printf '%s\n' "$PREFIXED_OBJECTS" | sed "s#^$VELERO_BUCKET/$CLUSTER/##" | LC_ALL=C sort -u))"
        if [[ -n "$MISSING" ]]; then
            echo "❌ $VELERO_BUCKET/$top/ holds objects with no copy under $VELERO_BUCKET/$CLUSTER/$top/: once velero syncs with prefix $CLUSTER a restore cannot see them." >&2
            echo "   Missing under the prefix, first of them:" >&2
            printf '%s\n' "$MISSING" | head -n 5 | sed 's/^/     /' >&2
            echo "   Copy them first (docs/velero-gke.md, 'Before GKE migrates'), then re-run." >&2
            exit 1
        fi
        echo "   velero: every object under $VELERO_BUCKET/$top/ is present under $VELERO_BUCKET/$CLUSTER/$top/ too"
    done
fi

# Step 8 waits for every Application to be Synced and Healthy, with no exception.
# One that is unhealthy today for a reason the migration does not touch (a sealed
# OpenBao, an add-on the old Git still declares and the new one drops) stays so
# and times that wait out after the Git switch. Refused here, before anything
# changes, where fixing it costs a re-run and nothing else. MIGRATE_ACCEPT_UNHEALTHY=1
# goes on with a warning, for the case where the migration itself is the fix (an
# operator it re-creates under its identity name).
UNHEALTHY="$(argo_unhealthy_apps)" || exit 1
if [[ -n "$UNHEALTHY" ]]; then
    if [[ "${MIGRATE_ACCEPT_UNHEALTHY:-0}" == "1" ]]; then
        echo "⚠️  Applications not Healthy now: ${UNHEALTHY//$'\n'/ }. Going on as MIGRATE_ACCEPT_UNHEALTHY asks; step 8 waits for them."
    else
        echo "❌ Applications not Healthy now: ${UNHEALTHY//$'\n'/ }. Step 8 waits for every Application to be Synced and Healthy after the Git switch, and what is unhealthy for a reason the migration does not touch stays unhealthy." >&2
        echo "   Fix them first (a sealed OpenBao: lib/openbao.sh openbao_ensure_unsealed; an add-on the new Git drops: delete its Application), or MIGRATE_ACCEPT_UNHEALTHY=1 when the migration itself is the fix." >&2
        exit 1
    fi
else
    echo "   every Application is Healthy"
fi
# Sync status is read against the old Git, which step 6 replaces, so OutOfSync is
# a warning, not a refusal: a diff that does not converge for a reason of its own
# (a defaulting webhook, a field the manifest lacks) stays OutOfSync after the
# switch too, and step 8 waits on it.
OUTOFSYNC="$(argo_outofsync_apps)" || exit 1
[[ -z "$OUTOFSYNC" ]] || echo "⚠️  OutOfSync against the old Git now: ${OUTOFSYNC//$'\n'/ }. Step 6 replaces that Git; a diff that does not converge for another reason holds step 8."

echo "1/8 ApplicationSet policy override"
# The ApplicationSets' applicationsSync: create-update is honoured only with
# this flag on (design, Decision 4). The new argocd Application sets it, but a
# cluster the old code bootstrapped reads the old Git until step 6, and
# update-embedded-git.sh refuses a cluster with no identity, so nothing in the
# documented flow can deliver the flag beforehand. It is set here instead, and
# the applicationset controller restarted to read it (it is an env var at
# start-up). The argocd Application applies server-side, so a key another
# manager added should sit outside its diff and survive self-heal; whether it
# does is a Task 12 premise check on Nano76, and a revert fails the re-read.
# From step 6 the new Git declares the same value and co-owns the key.
# The ConfigMap saying true is not the controller running with it: a kubectl
# patch changes no pod annotation, so only the restart delivers it, and a run
# interrupted between the patch and the restart leaves the ConfigMap true over
# a controller still on the default. The running pod's env is what is checked.
read_override() { kubectl get configmap -n argo argocd-cmd-params-cm -o 'jsonpath={.data.applicationsetcontroller\.enable\.policy\.override}' 2>/dev/null | tr -d '\r'; }
running_override() { kubectl exec -n argo deployment/argocd-applicationset-controller -- printenv ARGOCD_APPLICATIONSET_CONTROLLER_ENABLE_POLICY_OVERRIDE 2>/dev/null | tr -d '\r'; }
if [[ "$(read_override)" == "true" ]]; then
    echo "   argocd-cmd-params-cm already allows it"
else
    echo "   argocd-cmd-params-cm does not allow it yet: setting the flag"
    kubectl patch configmap -n argo argocd-cmd-params-cm --type merge -p '{"data":{"applicationsetcontroller.enable.policy.override":"true"}}' >/dev/null \
        || { echo "❌ could not set applicationsetcontroller.enable.policy.override on argo/argocd-cmd-params-cm." >&2; exit 1; }
fi
if [[ "$(running_override)" == "true" ]]; then
    echo "   the applicationset controller runs with it"
else
    echo "   the running applicationset controller does not have it yet: restarting it to read the flag"
    kubectl rollout restart deployment -n argo argocd-applicationset-controller >/dev/null \
        || { echo "❌ could not restart deployment argo/argocd-applicationset-controller." >&2; exit 1; }
    kubectl rollout status deployment -n argo argocd-applicationset-controller --timeout=180s >/dev/null \
        || { echo "❌ deployment argo/argocd-applicationset-controller did not come back within 180s." >&2; exit 1; }
    [[ "$(read_override)" == "true" ]] || { echo "❌ ArgoCD still does not allow ApplicationSet policy overrides (argocd-cmd-params-cm) after setting it: the argocd Application has likely reverted the key. Record that; nothing else has run." >&2; exit 1; }
    [[ "$(running_override)" == "true" ]] || { echo "❌ the restarted applicationset controller still runs without ARGOCD_APPLICATIONSET_CONTROLLER_ENABLE_POLICY_OVERRIDE=true. Its Deployment may not read argocd-cmd-params-cm for that key; nothing else has run." >&2; exit 1; }
fi

echo "2/8 identity (ConfigMap, cluster Secret; a tracked EnvironmentConfig is marked Prune=false, values untouched)"
REALM_DIR="$REALM_DIR" bash "$SCRIPT_DIR/scripts/identity.sh" apply "$REALM" "$CLUSTER" || exit 1

echo "3/8 Applications that carry a finalizer: held and cleared where the new Git adopts or drops them"
# Which Applications the new Git adopts as ApplicationSets depends on identity:
# layer4-fundamentals and vegvisir always; tailscale-operator where there is a
# tailnet node; velero where the environment is gke (elsewhere velero stays a
# plain Application the overlay declares with its own finalizer, so it is left
# entirely alone). layer4-fundamentals joined the list after Idunn (2026-11-28):
# unheld, nordri-root pruned the old Application and its ApplicationSet created
# a new one, harmless only because it carried no finalizer; held, the
# ApplicationSet adopts it in place like the others.
TAILNET_NODE="$(printf '%s\n' "$IDENTITY" | sed -n 's/^tailnetNode=//p')"
ADOPTED_APPS="layer4-fundamentals vegvisir"
[[ -n "$TAILNET_NODE" ]] && ADOPTED_APPS="$ADOPTED_APPS tailscale-operator"
[[ "$TARGET" == "gke" ]] && ADOPTED_APPS="$ADOPTED_APPS velero"
# Orphaned: an old-Git Application the new Git no longer declares at all for this
# cluster. Today the ONLY one is tailscale-operator on a cluster without a
# tailnet node. Any future app the new Git stops declaring for a cluster class
# must be added here, or the parent's step-6 prune cascade-deletes it.
# Orphans are held like adopted apps (the old Git still declares them with the
# finalizer and self-heals it back); after the switch the hold is released, once
# the finalizer is verifiably gone, so the parent's prune removes only the
# Application object and leaves its resources in place.
ORPHANED_APPS=""
[[ -z "$TAILNET_NODE" ]] && ORPHANED_APPS="tailscale-operator"
echo "   adopted (held + finalizer cleared): $ADOPTED_APPS"
echo "   orphaned (held, cleared, released after the switch):  ${ORPHANED_APPS:-none}"
# Prune=false is what holds: the old parents (selfHeal, old repos) re-add the
# finalizer within seconds, and in step 6 they prune these Applications.
for app in $ADOPTED_APPS $ORPHANED_APPS; do
    argo_hold_prune "$app" || exit 1
    argo_remove_finalizer "$app" || exit 1
done

echo "4/8 seed orgs and the git Service"
# Seed credentials and port-forward exactly as update-embedded-git.sh (lib/seed-access.sh)
. "$SCRIPT_DIR/lib/seed-access.sh"; seed_access_open || exit 1
gitops_ensure_org "$GITOPS_ORG" || exit 1; gitops_ensure_org "$GITOPS_VENDOR_ORG" || exit 1
gitops_ensure_git_service || exit 1

echo "5/8 hydrate the change into the new orgs"
if [[ "${MIGRATE_SKIP_HYDRATE:-0}" == "1" ]]; then echo "   hydrate skipped (MIGRATE_SKIP_HYDRATE); every other step still runs"; else
hydrate_working_tree_repo "$SCRIPT_DIR" "$GITOPS_ORG" nordri "Migration of nordri" || exit 1
hydrate_working_tree_repo "$NIDAVELLIR_DIR" "$GITOPS_ORG" nidavellir "Migration of nidavellir" || exit 1
hydrate_working_tree_repo "$MIMIR_DIR" "$GITOPS_ORG" mimir "Migration of mimir" || exit 1
hydrate_working_tree_repo "$HEIMDALL_DIR" "$GITOPS_ORG" heimdall "Migration of heimdall" || exit 1
hydrate_vendor_mirrors "$GITOPS_VENDOR_ORG" "$VENDOR_MIRRORS" || exit 1
hydrate_working_tree_repo "$REALM_DIR" "$GITOPS_ORG" "$REALM" "Migration of $REALM" || exit 1
fi

echo "6/8 root Applications at the stable address; hard refresh; wait for operations"
gitops_apply_root_apps "$REALM" || exit 1
argo_hard_refresh_all || exit 1
argo_wait_refresh_consumed 300 || exit 1
argo_wait_operations_done 900 || exit 1
# The parents read the new Git now, so nothing puts a finalizer back: clear any
# the old parents' self-heal re-added, and fail if one remains.
echo "   finalizers again, now that the parents are on the new Git"
for app in $ADOPTED_APPS; do argo_remove_finalizer "$app" || exit 1; done
# An orphan is not declared by the new Git, so nothing re-adds its finalizer: with
# it verified gone, release the hold and the parent's next sync prunes only the
# finalizer-less Application object, leaving its resources in place.
for app in $ORPHANED_APPS; do
    argo_remove_finalizer "$app" || exit 1
    argo_release_prune "$app" || exit 1
done

echo "7/8 identity again: take over the EnvironmentConfig (once ArgoCD has let it go)"
# The adopted layer4-fundamentals Application is rewritten onto the new Git by
# its ApplicationSet and lists the EnvironmentConfig as requiresPruning only
# after its next reconcile; identity.sh refuses the take-over while any
# Application still lists the object as its own, so wait for the release here
# instead of failing a whole run on the first read.
argo_wait_envconfig_released "${IDENTITY_CONFIGMAP:-cluster-identity}" 300 || exit 1
IDENTITY_TAKEOVER_ENVCONFIG=1 REALM_DIR="$REALM_DIR" bash "$SCRIPT_DIR/scripts/identity.sh" apply "$REALM" "$CLUSTER" || exit 1

echo "8/8 wait for Synced and Healthy"
argo_hard_refresh_all || exit 1
argo_wait_refresh_consumed 300 || exit 1
argo_wait_synced_healthy 1200 || exit 1
echo "✅ $CLUSTER runs generic Git from its seed. Old nordri-admin repositories remain in the seed, unreferenced."
