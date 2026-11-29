#!/usr/bin/env bash
# shellcheck disable=SC2015,SC2016
# Unit test for lib/openbao.sh kubectl_host_path: the path a scratch file is
# handed to kubectl under. With MSYS_NO_PATHCONV set and cygpath on PATH it is
# converted (Git Bash would otherwise leave /tmp/... for kubectl.exe to
# misread); without either, it is printed unchanged.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
fails=0
check() { if eval "$2"; then echo "ok - $1"; else echo "NOT OK - $1"; fails=$((fails+1)); fi; }

work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT
mkdir -p "$work/bin" "$work/nobin"
printf '#!/usr/bin/env bash\nprintf "C:/conv%%s\\n" "$2"\n' > "$work/bin/cygpath"
chmod +x "$work/bin/cygpath"

out=$(env -u MSYS_NO_PATHCONV PATH="$work/bin:$PATH" bash -c '. "$0/lib/openbao.sh"; kubectl_host_path /tmp/x/id' "$root")
check "without MSYS_NO_PATHCONV the path is unchanged" "[[ \"$out\" == /tmp/x/id ]]"
out=$(MSYS_NO_PATHCONV=1 PATH="$work/bin:$PATH" bash -c '. "$0/lib/openbao.sh"; kubectl_host_path /tmp/x/id' "$root")
check "with MSYS_NO_PATHCONV and cygpath the path is converted" "[[ \"$out\" == C:/conv/tmp/x/id ]]"
out=$(MSYS_NO_PATHCONV=1 PATH="$work/nobin" "$BASH" -c '. "$0/lib/openbao.sh"; kubectl_host_path /tmp/x/id' "$root")
check "with MSYS_NO_PATHCONV but no cygpath the path is unchanged" "[[ \"$out\" == /tmp/x/id ]]"

echo "---"; [ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
