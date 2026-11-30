#!/usr/bin/env bash
# shellcheck disable=SC2015
# Unit test for lib/identity.sh: flat-file parsing, the three layers, the lab
# default for an undeclared cluster, the gke gcpProject requirement, and the
# tailnet default (realm Phase 3 design, Decision 3 and the 2026-11-13 review).
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
. "$root/lib/identity.sh"

fails=0
check() { if eval "$2"; then echo "ok - $1"; else echo "NOT OK - $1"; fails=$((fails+1)); fi; }

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir -p "$work/realm/clusters"
cat > "$work/realm/clusters/homelab-prod.yaml" <<'EOF'
# a declared prod cluster
role: prod
maturity: durable
sourceRef: main
environment: homelab
EOF
cat > "$work/realm/clusters/gke-prod.yaml" <<'EOF'
environment: gke
role: prod
maturity: bootstrap
sourceRef: live
tailnetNode: gke
gcpProject: example-project
EOF
cat > "$work/realm/clusters/gke-bad.yaml" <<'EOF'
environment: gke
role: test
maturity: bootstrap
EOF
cat > "$work/realm/clusters/homelab-test.yaml" <<'EOF'
environment: homelab
role: test
maturity: bootstrap
tailnetNode: stamped
EOF
cat > "$work/nested.yaml" <<'EOF'
role: prod
backups:
  enabled: true
EOF

# Parsing
out=$(identity_read_flat "$work/realm/clusters/homelab-prod.yaml")
check "comments and blanks skipped, four keys" "[[ \$(printf '%s\n' \"\$out\" | wc -l) -eq 4 ]]"
check "key=value form" "[[ \"\$out\" == *'maturity=durable'* ]]"
identity_read_flat "$work/nested.yaml" >/dev/null 2>&1; rc=$?
check "a nested file is refused" "[[ $rc -eq 1 ]]"
printf 'environment: homelab\nrole: prod\nmaturity: durable\nbackups:\n  enabled: true\n' > "$work/realm/clusters/homelab-nested.yaml"
identity_resolve "$work/realm" homelab-nested >/dev/null 2>&1; rc=$?
check "a nested realm file fails identity_resolve" "[[ $rc -eq 1 ]]"

# A typo'd key is refused, not silently ignored
printf 'environment: homelab\nrole: prod\nmaturity: durable\nstorageclass: fast\n' > "$work/realm/clusters/homelab-typo.yaml"
err=$(identity_resolve "$work/realm" homelab-typo 2>&1 >/dev/null); rc=$?
check "an unknown realm-file key is refused" "[[ $rc -eq 1 && \"\$err\" == *storageclass* ]]"
# The environment names a defaults file, so it is validated before it is used as a path
printf 'environment: ../identity/defaults-gke\nrole: prod\nmaturity: durable\n' > "$work/realm/clusters/homelab-path.yaml"
err=$(identity_resolve "$work/realm" homelab-path 2>&1 >/dev/null); rc=$?
check "an environment that is not [a-z0-9-]+ is refused" "[[ $rc -eq 1 && \"\$err\" == *\"environment '../identity/defaults-gke'\"* ]]"
check "the refusal is the validation, not the missing-file message" "[[ \"\$err\" != *'no '*defaults-* ]]"
printf 'environment: Homelab\nrole: prod\nmaturity: durable\n' > "$work/realm/clusters/homelab-upper.yaml"
identity_resolve "$work/realm" homelab-upper >/dev/null 2>&1; rc=$?
check "an upper-case environment is refused" "[[ $rc -eq 1 ]]"

# Layer 1 + 2: realm file over environment defaults
out=$(identity_resolve "$work/realm" homelab-prod)
check "cluster name recorded" "[[ \"\$out\" == *'cluster=homelab-prod'* ]]"
check "defaults supply storageClass" "[[ \"\$out\" == *'storageClass=local-path'* ]]"
check "realm file supplies maturity" "[[ \"\$out\" == *'maturity=durable'* ]]"
check "prod tailnet defaults to the cluster name" "[[ \"\$out\" == *'tailnetNode=homelab-prod'* ]]"

# Layer 3: env override wins
out=$(NORDRI_IDENTITY_DOMAIN=lab.example identity_resolve "$work/realm" homelab-prod)
check "env var overrides the merged value" "[[ \"\$out\" == *'domain=lab.example'* ]]"

# An undeclared cluster is a lab at bootstrap on homelab, with no tailnet node
out=$(identity_resolve "$work/realm" homelab-spare)
check "lab default role" "[[ \"\$out\" == *'role=lab'* ]]"
check "lab default maturity" "[[ \"\$out\" == *'maturity=bootstrap'* ]]"
check "lab default environment" "[[ \"\$out\" == *'environment=homelab'* ]]"
check "lab has no tailnet node" "[[ \"\$out\" == *'tailnetNode='$'\n'* || \"\$out\" == *'tailnetNode=' ]]"

# gke needs a project
out=$(identity_resolve "$work/realm" gke-prod)
check "gke project carried" "[[ \"\$out\" == *'gcpProject=example-project'* ]]"
identity_resolve "$work/realm" gke-bad >/dev/null 2>&1; rc=$?
check "gke without gcpProject is refused" "[[ $rc -eq 1 ]]"

# A stamped test cluster: fresh stamp when none is live, kept when one is
date() { echo "20261113-1430"; }
out=$(identity_resolve "$work/realm" homelab-test)
check "stamped tailnet node" "[[ \"\$out\" == *'tailnetNode=homelab-test-20261113-1430'* ]]"
unset -f date
out=$(IDENTITY_LIVE_TAILNET=homelab-test-20261101-0900 identity_resolve "$work/realm" homelab-test)
check "an existing stamp is kept across re-applies" "[[ \"\$out\" == *'tailnetNode=homelab-test-20261101-0900'* ]]"

# identity_live_value: an absent ConfigMap is nothing with exit 0; any other
# failure is exit 1, so a failed read never passes as "no identity yet".
# shellcheck disable=SC2329
kubectl() { echo 'Error from server (NotFound): configmaps "cluster-identity" not found' >&2; return 1; }
out=$(identity_live_value cluster); rc=$?
check "identity_live_value is empty and exit 0 when the ConfigMap is absent" "[[ $rc -eq 0 && -z \"\$out\" ]]"
# shellcheck disable=SC2329
kubectl() { echo 'Unable to connect to the server: dial tcp: i/o timeout' >&2; return 1; }
out=$(identity_live_value cluster 2>/dev/null); rc=$?
check "identity_live_value fails on any other kubectl error" "[[ $rc -eq 1 && -z \"\$out\" ]]"
# shellcheck disable=SC2329
kubectl() { printf 'homelab-prod\r'; }
out=$(identity_live_value cluster); rc=$?
check "identity_live_value prints the value without a CR" "[[ $rc -eq 0 && \"\$out\" == homelab-prod ]]"
# shellcheck disable=SC2329
kubectl() { echo 'Warning: kubeconfig deprecation' >&2; printf 'homelab-prod'; }
out=$(identity_live_value cluster 2>/dev/null); rc=$?
check "a kubectl warning on stderr does not reach the value" "[[ $rc -eq 0 && \"\$out\" == homelab-prod ]]"
unset -f kubectl

# NORDRI_IDENTITY_ENVIRONMENT selects that environment's defaults file, not only the printed value
out=$(NORDRI_IDENTITY_ENVIRONMENT=gke NORDRI_IDENTITY_GCPPROJECT=example-project identity_resolve "$work/realm" homelab-prod)
check "an environment override selects that environment's defaults" "[[ \"\$out\" == *'environment=gke'* && \"\$out\" == *'storageClass=standard-rwo'* ]]"
NORDRI_IDENTITY_ENVIRONMENT='../x' identity_resolve "$work/realm" homelab-prod >/dev/null 2>&1; rc=$?
check "an environment override is validated like a file value" "[[ $rc -eq 1 ]]"

# gcpRegion belongs to the environment (the seal key ring lives there): overrides that differ are refused
err=$(NORDRI_IDENTITY_GCPREGION=europe-west1 identity_resolve "$work/realm" gke-prod 2>&1 >/dev/null); rc=$?
check "a gcpRegion env override that differs from the defaults is refused" "[[ $rc -eq 1 && \"\$err\" == *gcpRegion* ]]"
printf 'environment: gke\nrole: prod\nmaturity: bootstrap\ngcpProject: example-project\ngcpRegion: us-west1\n' > "$work/realm/clusters/gke-region.yaml"
identity_resolve "$work/realm" gke-region >/dev/null 2>&1; rc=$?
check "a realm file naming another gcpRegion is refused" "[[ $rc -eq 1 ]]"
printf 'environment: gke\nrole: prod\nmaturity: bootstrap\ngcpProject: example-project\ngcpRegion: us-east1\n' > "$work/realm/clusters/gke-same.yaml"
out=$(identity_resolve "$work/realm" gke-same); rc=$?
check "a realm file repeating the defaults' gcpRegion is accepted" "[[ $rc -eq 0 && \"\$out\" == *'gcpRegion=us-east1'* ]]"

# identity_tailnet_default: prod is the cluster, anything else is nothing
check "tailnet default for prod is the cluster" "[[ \$(identity_tailnet_default homelab-prod prod) == homelab-prod ]]"
check "tailnet default for test is empty" "[[ -z \$(identity_tailnet_default homelab-test test) ]]"

# tlsDomains: the apex domains, comma-separated, whose wildcards the environment's
# certificate must cover (the vegvisir patch adds `*.<d>` per entry, so a `*.`
# entry here is refused, as is anything not a lowercase DNS name with a dot).
# Spaces around the commas are dropped; an empty entry is refused.
printf 'environment: gke\nrole: prod\nmaturity: bootstrap\ngcpProject: example-project\ntlsDomains: cmdbee.org, terasology.org\n' > "$work/realm/clusters/gke-tls.yaml"
out=$(identity_resolve "$work/realm" gke-tls); rc=$?
check "tlsDomains is carried, normalised to a comma-separated list" "[[ $rc -eq 0 && \"\$out\" == *'tlsDomains=cmdbee.org,terasology.org'* ]]"
out=$(identity_resolve "$work/realm" gke-prod)
check "tlsDomains is empty when unset" "[[ \"\$out\" == *'tlsDomains='$'\n'* || \"\$out\" == *'tlsDomains=' ]]"
printf 'environment: gke\nrole: prod\nmaturity: bootstrap\ngcpProject: example-project\ntlsDomains: *.cmdbee.org\n' > "$work/realm/clusters/gke-tls-wild.yaml"
err=$(identity_resolve "$work/realm" gke-tls-wild 2>&1 >/dev/null); rc=$?
check "a wildcard entry in tlsDomains is refused, naming the key" "[[ $rc -eq 1 && \"\$err\" == *tlsDomains* ]]"
printf 'environment: gke\nrole: prod\nmaturity: bootstrap\ngcpProject: example-project\ntlsDomains: Cmdbee.org\n' > "$work/realm/clusters/gke-tls-upper.yaml"
identity_resolve "$work/realm" gke-tls-upper >/dev/null 2>&1; rc=$?
check "an upper-case tlsDomains entry is refused" "[[ $rc -eq 1 ]]"
printf 'environment: gke\nrole: prod\nmaturity: bootstrap\ngcpProject: example-project\ntlsDomains: localhost\n' > "$work/realm/clusters/gke-tls-dotless.yaml"
identity_resolve "$work/realm" gke-tls-dotless >/dev/null 2>&1; rc=$?
check "a dotless tlsDomains entry is refused" "[[ $rc -eq 1 ]]"
printf 'environment: gke\nrole: prod\nmaturity: bootstrap\ngcpProject: example-project\ntlsDomains: cmdbee.org,,terasology.org\n' > "$work/realm/clusters/gke-tls-empty.yaml"
identity_resolve "$work/realm" gke-tls-empty >/dev/null 2>&1; rc=$?
check "an empty tlsDomains entry is refused" "[[ $rc -eq 1 ]]"
printf 'environment: gke\nrole: prod\nmaturity: bootstrap\ngcpProject: example-project\ntlsDomains: cmd bee.org\n' > "$work/realm/clusters/gke-tls-inner-space.yaml"
err=$(identity_resolve "$work/realm" gke-tls-inner-space 2>&1 >/dev/null); rc=$?
check "a space inside a tlsDomains entry is refused (only the edges are trimmed)" "[[ $rc -eq 1 && \"\$err\" == *'cmd bee.org'* ]]"
long_label="$(printf 'a%.0s' $(seq 1 64))"
printf 'environment: gke\nrole: prod\nmaturity: bootstrap\ngcpProject: example-project\ntlsDomains: %s.org\n' "$long_label" > "$work/realm/clusters/gke-tls-long-label.yaml"
err=$(identity_resolve "$work/realm" gke-tls-long-label 2>&1 >/dev/null); rc=$?
check "a tlsDomains label over 63 octets is refused" "[[ $rc -eq 1 && \"\$err\" == *'63'* ]]"
long_name="$(printf 'a%.0s' $(seq 1 63)).$(printf 'b%.0s' $(seq 1 63)).$(printf 'c%.0s' $(seq 1 63)).$(printf 'd%.0s' $(seq 1 60)).org"
printf 'environment: gke\nrole: prod\nmaturity: bootstrap\ngcpProject: example-project\ntlsDomains: %s\n' "$long_name" > "$work/realm/clusters/gke-tls-long-name.yaml"
err=$(identity_resolve "$work/realm" gke-tls-long-name 2>&1 >/dev/null); rc=$?
check "a tlsDomains entry whose wildcard would exceed 253 octets is refused" "[[ $rc -eq 1 && \"\$err\" == *'253'* ]]"
out=$(NORDRI_IDENTITY_TLSDOMAINS=example.org identity_resolve "$work/realm" gke-prod)
check "a tlsDomains env override is validated and carried" "[[ \"\$out\" == *'tlsDomains=example.org'* ]]"

echo "---"; [ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
