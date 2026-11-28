#!/usr/bin/env bash
# lib/gitops.sh — the pieces of a cluster's GitOps wiring that Git never carries:
# the seed's orgs, the stable in-cluster Git address, and the two bootstrap-owned
# root Applications. Idempotent, so bootstrap.sh, migrate.sh and graduate.sh all
# call it. Realm Phase 3 design, Decisions 2 and 5.
#
# Requires lib/gitea.sh sourced first (GITEA_API_URL, GITEA_USER, GITEA_PASS).

GIT_STABLE_HOST="git.gitops.svc.cluster.local:3000"
GIT_STABLE_BASE="http://$GIT_STABLE_HOST"
GIT_SEED_SERVICE="gitea-http.gitea.svc.cluster.local"
GIT_FORGEJO_SERVICE="forgejo-http.forgejo.svc.cluster.local"
GITOPS_NAMESPACE="gitops"

# Decision 2, rule 5: the canonical org keeps the realm's bare name; every other
# class is <realm>-<class>. "realm-siliconsaga" → "siliconsaga".
gitops_canonical_org() { printf '%s' "${1#realm-}"; }

# The org nordri's own manifests commit in their stable-address repoURLs
# (platform/argocd/app-of-apps.yaml, nidavellir-apps.yaml, fundamentals/apps/
# garage.yaml). The scripts derive the org from the realm, so a realm deriving
# any other org would hydrate into one those Applications never read: refuse
# it before anything is written, rather than leave a cluster syncing nothing.
GITOPS_MANIFEST_ORG="siliconsaga"
gitops_require_manifest_org() {
    local org; org="$(gitops_canonical_org "$1")"
    [[ "$org" == "$GITOPS_MANIFEST_ORG" ]] && return 0
    echo "❌ realm '$1' hydrates into org '$org', but nordri's manifests read '$GITOPS_MANIFEST_ORG/' (platform/argocd/app-of-apps.yaml, nidavellir-apps.yaml, fundamentals/apps/garage.yaml)." >&2
    echo "   nordri is siliconsaga-specific until those repoURLs are derived too; this realm would leave the cluster reading repositories nothing pushes to." >&2
    return 1
}
gitops_vendor_org() { printf '%s-vendor' "$(gitops_canonical_org "$1")"; }
gitops_repo_url() { printf '%s/%s/%s.git' "$GIT_STABLE_BASE" "$1" "$2"; }

# Same API on Gitea and Forgejo. Credentials go through a 0600 `-K` config file
# (gitea_curl_auth_file), never argv or the URL.
gitops_ensure_org() {
    local org="$1" status body auth_file auth_dir
    auth_file=$(gitea_curl_auth_file) || return 1
    auth_dir=$(dirname "$auth_file")
    status=$(curl -sS -o /dev/null -w '%{http_code}' -K "$auth_file" -X GET "$GITEA_API_URL/api/v1/orgs/$org") || status=000
    case "$status" in
        200) rm -rf "$auth_dir"; echo "   org $org: present"; return 0 ;;
        404) ;;
        *) rm -rf "$auth_dir"; echo "❌ GET /orgs/$org returned HTTP $status" >&2; return 1 ;;
    esac
    body=$(jq -n --arg u "$org" '{username: $u, visibility: "public", repo_admin_change_team_access: false}')
    status=$(curl -sS -o /dev/null -w '%{http_code}' -K "$auth_file" -X POST "$GITEA_API_URL/api/v1/orgs" \
        -H 'Content-Type: application/json' -d "$body") || status=000
    rm -rf "$auth_dir"
    [[ "$status" == 201 ]] && { echo "   org $org: created"; return 0; }
    echo "❌ creating org $org returned HTTP $status" >&2; return 1
}

# The git Service's target, or nothing when there is no Service (status 0 for
# both, also under the callers' pipefail). Any other failure to read it is
# status 1: a read that failed must not pass as "no Service", or
# gitops_ensure_git_service would point an existing address back at the seed.
gitops_git_service_target() {
    local out err errf
    # stderr apart from stdout: a kubectl warning on a successful read must not
    # become part of the target.
    errf="$(mktemp)" || return 1
    if out="$(kubectl get service git -n "$GITOPS_NAMESPACE" -o 'jsonpath={.spec.externalName}' 2>"$errf")"; then
        rm -f "$errf"; printf '%s' "${out//$'\r'/}"; return 0
    fi
    err="$(<"$errf")"; rm -f "$errf"
    [[ "$err" == *NotFound* ]] && return 0
    echo "❌ could not read Service $GITOPS_NAMESPACE/git: ${err//$'\r'/}" >&2
    return 1
}

# A cluster bootstrapped by the pre-Phase-3 code reads the old nordri-admin
# repositories. bootstrap.sh re-run there would migrate it without the
# finalizer step (the parents' prune cascades into what they deployed), and a
# reseed would wipe the repositories its Applications still read. Both refuse
# and point at scripts/migrate.sh. A fresh cluster (no ArgoCD) or one already
# at the stable address passes; anything this cannot read is refused rather
# than guessed. The root is checked first and by name; then every Application,
# since a migration stopped after step 6 has the root at the stable address
# while its children still read the seed directly (the old code's address,
# GIT_SEED_SERVICE, which nothing the new Git declares ever names).
refuse_old_code_cluster() { # $1 realm $2 cluster
    local realm="$1" cluster="$2" err row name repo rows old
    if ! err="$(kubectl get crd applications.argoproj.io 2>&1 >/dev/null)"; then
        [[ "$err" == *NotFound* ]] && return 0
        echo "❌ Could not check whether ArgoCD is already installed: $err" >&2; return 1
    fi
    if ! row="$(kubectl get application -n argo nordri-root --ignore-not-found -o 'jsonpath={.metadata.name}{"|"}{.spec.source.repoURL}')"; then
        echo "❌ Could not read argo/nordri-root to check which Git it reads." >&2; return 1
    fi
    row="${row//$'\r'/}"; name="${row%%|*}"; repo="${row#*|}"
    if [[ -n "$name" && "$repo" != "$GIT_STABLE_BASE/"* ]]; then
        echo "❌ This cluster's root Application argo/nordri-root reads '${repo:-<no single source>}', not the stable address $GIT_STABLE_BASE/." >&2
        echo "   It was bootstrapped by the old code. Re-running bootstrap.sh here would switch it to the new Git with no finalizer step" >&2
        echo "   (the prune would delete what the old Applications deployed), and a reseed would wipe the repositories they still read. Migrate it instead:" >&2
        echo "     scripts/migrate.sh $realm $cluster" >&2
        return 1
    fi
    # With or without a root (a migration can have lost it too), every other
    # Application is checked for the seed's own address.
    if ! rows="$(kubectl get application -n argo -o 'jsonpath={range .items[*]}{.metadata.name}{"|"}{.spec.source.repoURL}{" "}{.spec.sources[*].repoURL}{"\n"}{end}')"; then
        echo "❌ Could not list the Applications in argo to check which Git they read." >&2; return 1
    fi
    old="$(printf '%s\n' "${rows//$'\r'/}" | awk -F'|' -v seed="//$GIT_SEED_SERVICE" 'index($2, seed) { print $1 }')"
    [[ -z "$old" ]] && return 0
    echo "❌ Applications in argo still read the seed at its own address ($GIT_SEED_SERVICE), the old code's: ${old//$'\n'/ }" >&2
    if [[ -n "$name" ]]; then
        echo "   The root is already at the stable address, so a migration was interrupted before its children followed; a reseed would wipe what they read. Finish it:" >&2
    else
        echo "   There is no argo/nordri-root to tell which Git this cluster follows, but these still read the old code's address; a reseed would wipe what they read. Migrate it:" >&2
    fi
    echo "     scripts/migrate.sh $realm $cluster" >&2
    return 1
}

# Create the Service pointing at the seed when it does not exist. With an
# argument, (re)point it there — graduate.sh's repoint and rollback. Never
# synced by ArgoCD, so nothing self-heals it back.
gitops_ensure_git_service() {
    local target="${1:-}" current
    current="$(gitops_git_service_target)" || return 1
    if [[ -z "$target" ]]; then
        if [[ -n "$current" ]]; then echo "   Service $GITOPS_NAMESPACE/git → $current (unchanged)"; return 0; fi
        target="$GIT_SEED_SERVICE"
    elif [[ "$current" == "$target" ]]; then
        echo "   Service $GITOPS_NAMESPACE/git already → $target"; return 0
    fi
    kubectl create namespace "$GITOPS_NAMESPACE" --dry-run=client -o yaml | kubectl apply -f - >/dev/null
    cat <<EOF | kubectl apply -f - >/dev/null || return 1
apiVersion: v1
kind: Service
metadata:
  name: git
  namespace: $GITOPS_NAMESPACE
  labels:
    app.kubernetes.io/part-of: nordri
  annotations:
    nordri.siliconsaga.org/repointed-at: "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
spec:
  type: ExternalName
  externalName: $target
  ports:
    - name: http
      port: 3000
      targetPort: 3000
EOF
    echo "   Service $GITOPS_NAMESPACE/git → $target"
}

# The two Applications bootstrap owns. Git never updates them, so every script
# that changes what they should say re-applies them through here.
gitops_apply_root_apps() {
    local realm="$1" org dir
    org="$(gitops_canonical_org "$realm")"
    dir="$(mktemp -d)"
    sed "s|__NORDRI_REPO_URL__|$(gitops_repo_url "$org" nordri)|g" "$SCRIPT_DIR/platform/root-app.yaml" > "$dir/root-app.yaml"
    sed -e "s|__REALM_REPO__|$realm|g" -e "s|__REALM_REPO_URL__|$(gitops_repo_url "$org" "$realm")|g" \
        "$SCRIPT_DIR/platform/argocd/realm-root-app.template.yaml" > "$dir/realm-root-app.yaml"
    if grep -q '__[A-Z_]*__' "$dir/root-app.yaml" "$dir/realm-root-app.yaml"; then
        echo "❌ a placeholder survived in the root Applications" >&2; rm -rf "$dir"; return 1
    fi
    kubectl apply -n argo -f "$dir/root-app.yaml" >/dev/null || { rm -rf "$dir"; return 1; }
    kubectl apply -n argo -f "$dir/realm-root-app.yaml" >/dev/null || { rm -rf "$dir"; return 1; }
    rm -rf "$dir"
    echo "   root Applications nordri-root and $realm applied (stable address, realm path cluster)"
}
