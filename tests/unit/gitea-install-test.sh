#!/usr/bin/env bash
# shellcheck disable=SC2015
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/../../lib/gitea.sh"

fails=0
check() { if eval "$2"; then echo "ok - $1"; else echo "NOT OK - $1"; fails=$((fails+1)); fi; }

# Stub the cluster tools: record helm's install args, swallow everything else.
# The password must reach helm on stdin (`-f -`), never its argv (readable by
# every local user via ps or /proc) and never a file on disk (an interrupted
# run would leave it there), so the stub also records what it read on stdin.
HELM_LOG=$(mktemp); HELM_IN=$(mktemp); trap 'rm -f "$HELM_LOG" "$HELM_IN"' EXIT
# helm runs last in a pipeline, so the stub is in a subshell: it records to
# files, not variables.
helm() {
  if [[ "$1" == "upgrade" ]]; then
    printf '%s' "$*" > "$HELM_LOG"
    local a; for a in "$@"; do [[ "$a" == "-" ]] && cat > "$HELM_IN"; done
  fi
  return 0
}
# Stubs are called by the lib, which shellcheck does not follow.
# shellcheck disable=SC2329
kubectl() { return 0; }

GITEA_USER='nordri-admin'; GITEA_PASS='s3cr3t-pw'
unset GITEA_CHART_VERSION
gitea_install_seed
HELM_ARGS=$(cat "$HELM_LOG"); HELM_STDIN=$(cat "$HELM_IN")
check "installs the gitea release" "[[ \"\$HELM_ARGS\" == 'upgrade --install gitea gitea-charts/gitea --namespace gitea '* ]]"
check "no volume" "[[ \"\$HELM_ARGS\" == *'persistence.enabled=false'* ]]"
check "sqlite, not the postgres default" "[[ \"\$HELM_ARGS\" == *'DB_TYPE=sqlite3'* ]]"
check "postgres-ha subchart off" "[[ \"\$HELM_ARGS\" == *'postgresql-ha.enabled=false'* ]]"
check "valkey-cluster subchart off" "[[ \"\$HELM_ARGS\" == *'valkey-cluster.enabled=false'* ]]"
check "admin user passed" "[[ \"\$HELM_ARGS\" == *'gitea.admin.username=nordri-admin'* ]]"
check "unpinned by default" "[[ \"\$HELM_ARGS\" != *'--version'* ]]"
check "the admin password is not on helm's argv" "[[ \"\$HELM_ARGS\" != *'s3cr3t-pw'* ]]"
check "the password reaches helm as a values document on stdin" "[[ \"\$HELM_ARGS\" == *' -f - '* ]] && [[ \"\$(printf '%s' \"\$HELM_STDIN\" | jq -r .gitea.admin.password)\" == 's3cr3t-pw' ]]"
check "nothing else names the password key on argv" "[[ \"\$HELM_ARGS\" != *'gitea.admin.password'* ]]"
# A failing helm under the caller's errexit (bootstrap.sh runs set -e): helm's
# status is what comes back.
# shellcheck disable=SC2329
( set -e
  helm() { [[ "$1" == upgrade ]] || return 0; cat >/dev/null; return 3; }
  kubectl() { return 0; }
  gitea_install_seed ) >/dev/null 2>&1; rc=$?
check "a failing helm returns its status under errexit" "[[ $rc -eq 3 ]]"
# A failing jq under a caller without pipefail (bootstrap.sh): helm must not
# run on an empty values document and report success with no password set.
JQ_FAIL_HELM=$(mktemp); trap 'rm -f "$HELM_LOG" "$HELM_IN" "$JQ_FAIL_HELM"' EXIT
# shellcheck disable=SC2329
( set -e; set +o pipefail
  jq() { return 5; }
  helm() { [[ "$1" == upgrade ]] || return 0; echo ran > "$JQ_FAIL_HELM"; cat >/dev/null; return 0; }
  kubectl() { return 0; }
  gitea_install_seed ) >/dev/null 2>&1; rc=$?
check "a failing jq fails the install" "[[ $rc -ne 0 ]]"
check "a failing jq never reaches helm" "[[ ! -s \"\$JQ_FAIL_HELM\" ]]"

GITEA_CHART_VERSION=12.7.0
gitea_install_seed
HELM_ARGS=$(cat "$HELM_LOG")
check "GITEA_CHART_VERSION pins the chart" "[[ \"\$HELM_ARGS\" == *'--version 12.7.0'* ]]"

# gitea_wait_ready: a stubbed clock that ticks once per call, so neither path
# spends real seconds and the timeout fires on a known iteration. The tick lives
# in a file because every `$(date +%s)` runs in a subshell, where a variable
# increment would be lost and the clock would stand still forever.
CLOCK=$(mktemp); echo 0 > "$CLOCK"
date() { local n; n=$(( $(cat "$CLOCK") + 1 )); echo "$n" > "$CLOCK"; echo "$n"; }
sleep() { :; }

# shellcheck disable=SC2329
kubectl() { [[ "$1" == "get" ]] && echo "True"; return 0; }
out=$(gitea_wait_ready 10 2>/dev/null); rc=$?
check "wait_ready returns 0 once the pod is Ready" "[[ $rc -eq 0 ]]"
check "wait_ready reports Ready" "[[ \"\$out\" == *'Gitea pod is Ready'* ]]"

kubectl() { return 0; }
err=$(gitea_wait_ready 3 2>&1 >/dev/null); rc=$?
check "wait_ready returns 1 on timeout" "[[ $rc -eq 1 ]]"
check "wait_ready says it timed out" "[[ \"\$err\" == *'Timeout waiting for Gitea'* ]]"

echo "---"; [ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
