#!/usr/bin/env bash
# lib/identity.sh — resolve a cluster's identity from three layers and read the
# live one. Sourced by scripts/identity.sh, bootstrap.sh, migrate.sh,
# graduate.sh and update-embedded-git.sh. Realm Phase 3 design, Decision 3.
#
# Layers, later winning: identity/defaults-<environment>.yaml, the realm's
# clusters/<cluster>.yaml, then NORDRI_IDENTITY_<KEY> environment variables
# (the layer for values that must never be committed; none exist today).
# A cluster with no realm file is a homelab lab at bootstrap maturity.

IDENTITY_NAMESPACE="nordri"
IDENTITY_CONFIGMAP="cluster-identity"
IDENTITY_REQUIRED="cluster environment role maturity"
IDENTITY_KEYS="cluster environment role maturity sourceRef tailnetNode storageClass domain harborRole harborCentral gcpProject gcpRegion pullerSchedule tlsDomains"
NORDRI_LIB_DIR="${NORDRI_LIB_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"

# Is <key> one of IDENTITY_KEYS? A typo'd key would otherwise be dropped silently.
identity_known_key() {
    case " $IDENTITY_KEYS " in *" $1 "*) return 0 ;; esac
    return 1
}

# Print key=value per line. Flat scalars only: a line that ends in ':' or
# starts with '-' is nesting, and nesting is refused because the readers of
# these files have jq, not yq, and a silently dropped subtree is worse than a
# refusal.
identity_read_flat() {
    local file="$1" line key value n=0
    [[ -f "$file" ]] || { echo "identity: no such file: $file" >&2; return 1; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        n=$((n+1))
        line="${line%$'\r'}"
        [[ -z "${line// }" || "${line#"${line%%[![:space:]]*}"}" == \#* ]] && continue
        if [[ "$line" =~ ^[[:space:]]*-|:[[:space:]]*(#.*)?$ ]]; then
            echo "identity: $file:$n is nested, and identity files are flat key: value only" >&2; return 1
        fi
        if [[ ! "$line" =~ ^([A-Za-z][A-Za-z0-9_]*):[[:space:]]*(.*)$ ]]; then
            echo "identity: $file:$n is not 'key: value': $line" >&2; return 1
        fi
        key="${BASH_REMATCH[1]}"; value="${BASH_REMATCH[2]}"
        value="${value%%[[:space:]]#*}"              # trailing comment
        value="${value%"${value##*[![:space:]]}"}"    # trailing space
        value="${value#\"}"; value="${value%\"}"      # optional quotes
        value="${value#\'}"; value="${value%\'}"
        printf '%s=%s\n' "$key" "$value"
    done < "$file"
}

# The default tailnet node for a cluster with no tailnetNode set: prod prints the
# cluster name (unique in the realm); any other role prints nothing (no operator).
# The "stamped" rule is separate: identity_tailnet_stamp <cluster> <live_tailnet>
# (identity_resolve passes IDENTITY_LIVE_TAILNET), which is
# <cluster>-<yyyymmdd-HHMM> and keeps a live stamp so a re-apply never renames a
# live device (2026-11-13 review).
identity_tailnet_default() {
    local cluster="$1" role="$2"
    case "$role" in
        prod) printf '%s' "$cluster" ;;
        *) printf '' ;;
    esac
}
identity_tailnet_stamp() {
    local cluster="$1" live="${2:-}"
    if [[ -n "$live" && "$live" == "$cluster"-* ]]; then printf '%s' "$live"; return 0; fi
    printf '%s-%s' "$cluster" "$(date -u +%Y%m%d-%H%M)"
}

# tlsDomains: the apex domains, comma-separated, whose wildcards the environment's
# certificate must cover beyond `domain` (nidavellir's vegvisir patch adds
# `*.<d>` for each, from the cluster Secret's tls-domains annotation). So the
# list is wildcard-only: an entry is a lowercase DNS name with a dot and no
# `*.`, every label at most 63 octets and `*.<entry>` within 253; spaces around
# an entry are trimmed (one inside it is refused); an empty entry (a stray comma)
# is refused rather than skipped. Prints the normalised list.
identity_normalize_tls_domains() {
    local rest="$1" item label out=""
    local -a labels
    [[ -n "${rest// /}" ]] || { echo "identity: tlsDomains is set but empty" >&2; return 1; }
    while :; do
        item="${rest%%,*}"
        item="${item#"${item%%[! ]*}"}"; item="${item%"${item##*[! ]}"}"
        [[ "$item" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
            || { echo "identity: tlsDomains entry '$item' is not a lowercase apex domain (no wildcard: the certificate patch adds *.<domain> itself)" >&2; return 1; }
        [[ ${#item} -le 251 ]] || { echo "identity: tlsDomains entry '$item' is too long for *.<domain> (253 octets)" >&2; return 1; }
        IFS=. read -r -a labels <<< "$item"
        for label in "${labels[@]}"; do
            [[ ${#label} -le 63 ]] || { echo "identity: tlsDomains entry '$item' has a label over 63 octets" >&2; return 1; }
        done
        out="${out:+$out,}$item"
        [[ "$rest" == *,* ]] || break
        rest="${rest#*,}"
    done
    printf '%s' "$out"
}

# Merge the layers for <cluster> and print sorted key=value lines. Every key in
# IDENTITY_KEYS is printed (empty when unset) so readers can rely on the shape.
# IDENTITY_LIVE_TAILNET carries the live tailnetNode for the stamp rule; the
# CLI sets it from the cluster before calling this.
identity_resolve() {
    local realm_dir="$1" cluster="$2" realm_file env_file line key value
    declare -A id=()
    [[ "$cluster" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?$ && ${#cluster} -le 63 ]] \
        || { echo "identity: cluster '$cluster' must be a DNS-1123 label" >&2; return 1; }
    realm_file="$realm_dir/clusters/$cluster.yaml"
    if [[ -f "$realm_file" ]]; then
        local parsed
        parsed="$(identity_read_flat "$realm_file")" || return 1
        while IFS='=' read -r key value; do
            [[ -n "$key" ]] || continue
            identity_known_key "$key" || { echo "identity: $realm_file sets '$key', which is not an identity key ($IDENTITY_KEYS)" >&2; return 1; }
            id["$key"]="$value"
        done <<< "$parsed"
        # cluster is required of the result, not of the file: it is the file's name.
        for key in $IDENTITY_REQUIRED; do
            [[ "$key" == cluster ]] && continue
            [[ -n "${id[$key]:-}" ]] || { echo "identity: $realm_file must set $key" >&2; return 1; }
        done
    else
        echo "identity: no clusters/$cluster.yaml in $realm_dir — lab defaults (homelab, lab, bootstrap)" >&2
        id[environment]=homelab; id[role]=lab; id[maturity]=bootstrap
    fi
    # The environment picks the defaults file, so its override is applied before
    # that file is chosen (and passes the same check as a file-supplied value).
    [[ -n "${NORDRI_IDENTITY_ENVIRONMENT:-}" ]] && id[environment]="$NORDRI_IDENTITY_ENVIRONMENT"
    # The environment names a file below, so it is checked before it becomes a path.
    [[ "${id[environment]}" =~ ^[a-z0-9-]+$ ]] \
        || { echo "identity: environment '${id[environment]}' must be lowercase alphanumeric and '-'" >&2; return 1; }
    env_file="$NORDRI_LIB_DIR/../identity/defaults-${id[environment]}.yaml"
    [[ -f "$env_file" ]] || { echo "identity: unknown environment '${id[environment]}' (no $env_file)" >&2; return 1; }
    declare -A merged=()
    local parsed
    parsed="$(identity_read_flat "$env_file")" || return 1
    while IFS='=' read -r key value; do
        [[ -n "$key" ]] || continue
        identity_known_key "$key" || { echo "identity: $env_file sets '$key', which is not an identity key" >&2; return 1; }
        merged["$key"]="$value"
    done <<< "$parsed"
    # gcpRegion is the environment's, not the cluster's: gke-provision.sh creates
    # the OpenBao seal key ring in the region the defaults file names, so a
    # cluster naming another region would seal against a key that never existed.
    local env_region="${merged[gcpRegion]:-}"
    for key in "${!id[@]}"; do merged["$key"]="${id[$key]}"; done
    for key in $IDENTITY_KEYS; do
        value="$(printenv "NORDRI_IDENTITY_$(printf '%s' "$key" | tr '[:lower:]' '[:upper:]')" 2>/dev/null || true)"
        [[ -n "$value" ]] && merged["$key"]="$value"
    done
    [[ "${merged[gcpRegion]:-}" == "$env_region" ]] \
        || { echo "identity: gcpRegion is fixed by $env_file ('${env_region:-unset}'); gke-provision.sh creates the seal key ring there, so '${merged[gcpRegion]}' is refused" >&2; return 1; }
    merged[cluster]="$cluster"
    case "${merged[role]}" in lab|test|prod) ;; *) echo "identity: role '${merged[role]}' is not lab, test or prod" >&2; return 1 ;; esac
    case "${merged[maturity]}" in bootstrap|durable|full) ;; *) echo "identity: maturity '${merged[maturity]}' is not bootstrap, durable or full" >&2; return 1 ;; esac
    if [[ "${merged[role]}" == "prod" ]]; then
        merged[sourceRef]="${merged[sourceRef]:-main}"
        case "${merged[sourceRef]}" in main|live) ;; *) echo "identity: sourceRef '${merged[sourceRef]}' is not main or live" >&2; return 1 ;; esac
    else
        merged[sourceRef]=""
    fi
    if [[ "${merged[environment]}" == "gke" ]]; then
        [[ "${merged[gcpProject]:-}" =~ ^[a-z][a-z0-9-]{4,28}[a-z0-9]$ ]] \
            || { echo "identity: a gke cluster must declare gcpProject in clusters/$cluster.yaml (got '${merged[gcpProject]:-}')" >&2; return 1; }
    fi
    case "${merged[tailnetNode]:-}" in
        "") merged[tailnetNode]="$(identity_tailnet_default "$cluster" "${merged[role]}")" ;;
        stamped) merged[tailnetNode]="$(identity_tailnet_stamp "$cluster" "${IDENTITY_LIVE_TAILNET:-}")" ;;
    esac
    if [[ -n "${merged[tlsDomains]:-}" ]]; then
        merged[tlsDomains]="$(identity_normalize_tls_domains "${merged[tlsDomains]}")" || return 1
    fi
    for key in $IDENTITY_KEYS; do printf '%s=%s\n' "$key" "${merged[$key]:-}"; done | LC_ALL=C sort
}

# The live ConfigMap's value for <key>: nothing when there is no ConfigMap or no
# such key (status 0), status 1 on any other failure to read it. Callers guard
# writes on this value (the cluster-name check, the tailnet stamp), so a read
# that failed must not pass as "absent".
identity_live_value() {
    local out err errf
    # stderr apart from stdout: a kubectl warning on a successful read must not
    # become part of the value.
    errf="$(mktemp)" || return 1
    if out="$(kubectl get configmap -n "$IDENTITY_NAMESPACE" "$IDENTITY_CONFIGMAP" -o "jsonpath={.data.$1}" 2>"$errf")"; then
        rm -f "$errf"; printf '%s' "${out//$'\r'/}"; return 0
    fi
    err="$(<"$errf")"; rm -f "$errf"
    [[ "$err" == *NotFound* ]] && return 0
    echo "identity: could not read ConfigMap $IDENTITY_NAMESPACE/$IDENTITY_CONFIGMAP: ${err//$'\r'/}" >&2
    return 1
}
