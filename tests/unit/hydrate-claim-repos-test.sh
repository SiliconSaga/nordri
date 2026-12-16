#!/usr/bin/env bash
# shellcheck disable=SC2015
# Unit test for the claim-driven repository list in lib/hydrate.sh: the realm's
# cluster/forgejo/claim.yaml names every repository the seed carries (the same
# list Forgejo's puller fills), so nothing is hard-coded in the scripts.
#   hydrate_claim_repos <realm_dir>            "<name> <github>" per line
#   hydrate_source_dir <name> <realm> <realm_dir>  where that repo's checkout is
#   hydrate_realm_repos <realm_dir> <realm> <owner> <verb>  hydrate them all
# A repository with no local checkout is snapshotted from its GitHub upstream
# (HYDRATE_CLONE_MISSING=0 turns that off, back to the absent-source handling of
# hydrate_working_tree_repo).
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
fails=0
check() { if eval "$2"; then echo "ok - $1"; else echo "NOT OK - $1"; fails=$((fails+1)); fi; }
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT

# A workspace: nordri (SCRIPT_DIR), two sibling checkouts, one realm.
mkdir -p "$work/components/nordri" "$work/components/nidavellir" "$work/components/mimir" "$work/realms/realm-x/cluster/forgejo" "$work/bin"
SCRIPT_DIR="$work/components/nordri"
. "$root/lib/hydrate.sh"
TEMP_DIRS=()
cat > "$work/realms/realm-x/cluster/forgejo/claim.yaml" <<'EOF'
# The realm's Forgejo instance.
apiVersion: nidavellir.siliconsaga.org/v1alpha1
kind: ForgejoInstance
metadata:
  name: forgejo
spec:
  parameters:
    orgs:
      - {name: x, class: canonical}
      - {name: x-vendor, class: vendor}
    # main is written only by the puller, from these GitHub upstreams.
    repos:
      - {name: nordri, github: SiliconSaga/nordri}
      - {name: nidavellir, github: SiliconSaga/nidavellir}

      - {name: mimir, github: SiliconSaga/mimir}   # trailing comment
      - {name: realm-x, github: SiliconSaga/realm-x}
      # Terasology realm material; moves with it on the split.
      - {name: xenforo-k8s, github: SiliconSaga/xenforo-k8s}
    vendorMirrors:
      - {name: keycloak-k8s-resources, upstream: https://github.com/keycloak/keycloak-k8s-resources.git}
    storageSize: "10Gi"
EOF

# The parser
out=$(hydrate_claim_repos "$work/realms/realm-x"); rc=$?
check "the repos list is read" "[[ $rc -eq 0 ]]"
check "five entries, in claim order" "[[ \"\$out\" == \$'nordri SiliconSaga/nordri\nnidavellir SiliconSaga/nidavellir\nmimir SiliconSaga/mimir\nrealm-x SiliconSaga/realm-x\nxenforo-k8s SiliconSaga/xenforo-k8s' ]]"
check "the orgs and vendorMirrors lists are not read as repos" "[[ \"\$out\" != *canonical* && \"\$out\" != *keycloak* ]]"
err=$(hydrate_claim_repos "$work/realms/no-such-realm" 2>&1 >/dev/null); rc=$?
check "a realm without the claim is refused, naming the file" "[[ $rc -eq 1 && \"\$err\" == *cluster/forgejo/claim.yaml* ]]"
mkdir -p "$work/realms/realm-bad/cluster/forgejo"
printf 'spec:\n  parameters:\n    repos:\n      - {name: nordri}\n' > "$work/realms/realm-bad/cluster/forgejo/claim.yaml"
err=$(hydrate_claim_repos "$work/realms/realm-bad" 2>&1 >/dev/null); rc=$?
check "an entry without github is refused, quoting the line" "[[ $rc -eq 1 && \"\$err\" == *'{name: nordri}'* ]]"
printf 'spec:\n  parameters:\n    repos:\n    vendorMirrors:\n      - {name: k, upstream: u}\n' > "$work/realms/realm-bad/cluster/forgejo/claim.yaml"
err=$(hydrate_claim_repos "$work/realms/realm-bad" 2>&1 >/dev/null); rc=$?
check "an empty repos list is refused" "[[ $rc -eq 1 && \"\$err\" == *'no repos'* ]]"

# Where a repository's checkout is
check "the realm's own repo is the realm checkout" "[[ \$(hydrate_source_dir realm-x realm-x \"\$work/realms/realm-x\") == \"\$work/realms/realm-x\" ]]"
check "nordri is this checkout" "[[ \$(hydrate_source_dir nordri realm-x \"\$work/realms/realm-x\") == \"\$SCRIPT_DIR\" ]]"
check "a component is the sibling directory" "[[ \$(hydrate_source_dir mimir realm-x \"\$work/realms/realm-x\") == \"\$work/components/mimir\" ]]"
check "<NAME>_DIR overrides the sibling" "[[ \$(NIDAVELLIR_DIR=/elsewhere/nida hydrate_source_dir nidavellir realm-x \"\$work/realms/realm-x\") == /elsewhere/nida ]]"
check "a hyphenated name maps to an underscored variable" "[[ \$(XENFORO_K8S_DIR=/elsewhere/forum hydrate_source_dir xenforo-k8s realm-x \"\$work/realms/realm-x\") == /elsewhere/forum ]]"
check "a name that makes no valid variable name falls back to the sibling" "[[ \$(hydrate_source_dir foo.bar realm-x \"\$work/realms/realm-x\" 2>/dev/null) == \"\$work/components/foo.bar\" ]]"

# Hydrating them all: the push itself is stubbed, git is a recording stub whose
# clone creates the directory it was asked for.
hydrate_working_tree_repo() { echo "CALL hydrate_working_tree_repo $1 $2 $3 $4"; [[ "${STUB_FAIL_HYDRATE:-}" != "$3" ]]; }
cat > "$work/bin/git" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$STUB_GIT_LOG"
if [[ "$1" == clone ]]; then
  [[ -n "${STUB_CLONE_FAIL:-}" ]] && { echo 'fatal: repository not found' >&2; exit 128; }
  mkdir -p "${@: -1}"
fi
exit 0
STUB
chmod +x "$work/bin/git"
export PATH="$work/bin:$PATH" STUB_GIT_LOG="$work/git.log"

run() { : > "$STUB_GIT_LOG"; TEMP_DIRS=(); hydrate_realm_repos "$work/realms/realm-x" realm-x x Update > "$work/out" 2>&1; }
run; rc=$?
check "every claim repo is hydrated, exit 0" "[[ $rc -eq 0 && \$(grep -c 'CALL hydrate_working_tree_repo' \"\$work/out\") -eq 5 ]]"
check "nordri comes from this checkout, into the given org, with the verb" "grep -q \"CALL hydrate_working_tree_repo \$SCRIPT_DIR x nordri Update of nordri\" \"\$work/out\""
check "a sibling checkout is used as is" "grep -q \"CALL hydrate_working_tree_repo \$work/components/mimir x mimir Update of mimir\" \"\$work/out\""
check "the realm checkout is used for the realm repo" "grep -q \"CALL hydrate_working_tree_repo \$work/realms/realm-x x realm-x Update of realm-x\" \"\$work/out\""
check "the claim order is kept" "[[ \$(grep -n 'CALL hydrate_working_tree_repo' \"\$work/out\" | sed -n 's/^\\([0-9]*\\):.* x \\([a-z0-9-]*\\) .*/\\2/p' | tr '\\n' ' ') == 'nordri nidavellir mimir realm-x xenforo-k8s ' ]]"
# xenforo-k8s has no checkout here: a shallow clone of its GitHub upstream stands in.
check "a missing checkout is cloned from GitHub, shallow, over https" "grep -q 'clone .*--depth 1 .*https://github.com/SiliconSaga/xenforo-k8s.git' \"\$STUB_GIT_LOG\""
check "the clone is hydrated under the claim's name" "grep -q 'CALL hydrate_working_tree_repo .* x xenforo-k8s Update of xenforo-k8s' \"\$work/out\" && ! grep -q \"CALL hydrate_working_tree_repo \$work/components/xenforo-k8s \" \"\$work/out\""
check "the stand-in is announced with the upstream" "grep -q 'xenforo-k8s' \"\$work/out\" && grep -q 'SiliconSaga/xenforo-k8s' \"\$work/out\""
check "the clone directory is registered for cleanup" "[[ \${#TEMP_DIRS[@]} -eq 1 ]]"
check "nothing else is cloned" "[[ \$(grep -c '^clone' \"\$STUB_GIT_LOG\") -eq 1 ]]"
# A failing clone is a failure, never a silent skip.
STUB_CLONE_FAIL=1 run; rc=$?
check "a failing clone stops the hydrate" "[[ $rc -eq 1 ]]"
check "the failure names the repository and its upstream" "grep -q 'xenforo-k8s' \"\$work/out\" && grep -q 'SiliconSaga/xenforo-k8s' \"\$work/out\""
check "the four present checkouts were hydrated before the failure" "[[ \$(grep -c 'CALL hydrate_working_tree_repo' \"\$work/out\") -eq 4 ]]"
unset STUB_CLONE_FAIL
# HYDRATE_CLONE_MISSING=0: no clone; the absent sibling path goes to
# hydrate_working_tree_repo, whose own absent-source rule applies.
HYDRATE_CLONE_MISSING=0 run; rc=$?
check "with cloning off, nothing is cloned" "! grep -q '^clone' \"\$STUB_GIT_LOG\""
check "with cloning off, the absent sibling path is passed through" "grep -q \"CALL hydrate_working_tree_repo \$work/components/xenforo-k8s x xenforo-k8s Update of xenforo-k8s\" \"\$work/out\""
# HYDRATE_REQUIRE_SRC=1 (migrate.sh): no stand-in either; the absent path reaches
# hydrate_working_tree_repo, where that setting makes it fatal.
HYDRATE_REQUIRE_SRC=1 run; rc=$?
check "under HYDRATE_REQUIRE_SRC=1 nothing is cloned" "! grep -q '^clone' \"\$STUB_GIT_LOG\""
check "under HYDRATE_REQUIRE_SRC=1 the absent sibling path is passed through" "grep -q \"CALL hydrate_working_tree_repo \$work/components/xenforo-k8s x xenforo-k8s Update of xenforo-k8s\" \"\$work/out\""
# A failing hydrate stops the loop.
STUB_FAIL_HYDRATE=nidavellir run; rc=$?
check "a failing hydrate stops the loop" "[[ $rc -eq 1 && \$(grep -c 'CALL hydrate_working_tree_repo' \"\$work/out\") -eq 2 ]]"
unset STUB_FAIL_HYDRATE
# A missing claim fails before anything is pushed.
TEMP_DIRS=(); hydrate_realm_repos "$work/realms/no-such-realm" realm-x x Update > "$work/out" 2>&1; rc=$?
check "a missing claim fails before any hydrate" "[[ $rc -eq 1 ]] && ! grep -q 'CALL hydrate_working_tree_repo' \"\$work/out\""

echo "---"; [ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
