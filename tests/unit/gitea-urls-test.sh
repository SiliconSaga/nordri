#!/usr/bin/env bash
# shellcheck disable=SC2015
set -uo pipefail
. "$(cd "$(dirname "$0")" && pwd)/../../lib/gitea.sh"

fails=0
check() { if eval "$2"; then echo "ok - $1"; else echo "NOT OK - $1"; fails=$((fails+1)); fi; }

GITEA_SCHEME=http; GITEA_HOST=localhost:3000; GITEA_USER='nordri-admin'; GITEA_PASS='p@ss:/w#rd'
gitea_build_urls
check "api url built" "[ \"\$GITEA_API_URL\" = 'http://localhost:3000' ]"
check "probe url built" "[ \"\$GITEA_PROBE_URL\" = 'http://localhost:3000/api/v1/version' ]"
check "git base percent-encodes creds" "printf '%s' \"\$GITEA_GIT_BASE\" | grep -q 'nordri-admin:p%40ss%3A%2Fw%23rd@localhost:3000'"
check "push base plus org, as hydrate_push_tree composes it" "[ \"\$GITEA_GIT_BASE/siliconsaga/nordri.git\" = 'http://nordri-admin:p%40ss%3A%2Fw%23rd@localhost:3000/siliconsaga/nordri.git' ]"

# A process's argv is readable by every local user (ps, /proc): the secret must reach jq by stdin.
stubdir=$(mktemp -d); trap 'rm -rf "$stubdir"' EXIT
cat > "$stubdir/jq" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" > "$ARGLOG"
cat > "$INLOG"
printf 'stubbed'
EOF
chmod +x "$stubdir/jq"
ARGLOG="$stubdir/argv" INLOG="$stubdir/stdin" PATH="$stubdir:$PATH" urlencode 's3cr3t-p@ss' >/dev/null
check "urlencode keeps the value out of jq's argv" "! grep -q 's3cr3t-p@ss' \"\$stubdir/argv\""
check "urlencode hands the value to jq on stdin" "grep -q 's3cr3t-p@ss' \"\$stubdir/stdin\""
check "urlencode still encodes @ : / #" "[ \"\$(urlencode 'p@ss:/w#rd')\" = 'p%40ss%3A%2Fw%23rd' ]"

echo "---"; [ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
