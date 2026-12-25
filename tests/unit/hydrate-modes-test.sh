#!/usr/bin/env bash
# shellcheck disable=SC2015
# Unit test for hydrate_push_tree in lib/hydrate.sh: the snapshot keeps the
# executable bits of the source's INDEX. A checkout on Windows (core.fileMode
# false) shows no mode on disk, so `git add .` in the fresh snapshot records
# 100644 for every file, and the seed's trees never match a puller-filled
# Forgejo whose blobs are identical (graduate.sh refused GKE on 2026-12-16 with
# "trees differ" on five of six repositories for that reason alone). The push
# target is a local bare repository standing in for the seed.
set -uo pipefail
root="$(cd "$(dirname "$0")/../.." && pwd)"
. "$root/lib/hydrate.sh"
fails=0
check() { if eval "$2"; then echo "ok - $1"; else echo "NOT OK - $1"; fails=$((fails+1)); fi; }
work="$(mktemp -d)"; trap 'rm -rf "$work"' EXIT

# Source: the index says 100755 for run.sh while the disk says 644, as a Windows
# checkout does. plain.txt stays 100644.
src="$work/src"; mkdir -p "$src/sub dir"
git -C "$src" init -q
git -C "$src" config core.fileMode false
printf '#!/bin/sh\necho hi\n' > "$src/run.sh"
printf '#!/bin/sh\n' > "$src/sub dir/nested tool.sh"
echo plain > "$src/plain.txt"
chmod 644 "$src/run.sh" "$src/sub dir/nested tool.sh"
git -C "$src" add .
git -C "$src" update-index --chmod=+x run.sh "sub dir/nested tool.sh"
git -C "$src" -c user.email=t@t -c user.name=t commit -q -m init
src_sha=$(git -C "$src" rev-parse HEAD)

# Destination: a bare repository at the path hydrate_push_tree composes.
mkdir -p "$work/seed/org"; git init -q --bare "$work/seed/org/repo.git"
GITEA_GIT_BASE="$work/seed"

dst="$work/dst"; mkdir -p "$dst"
hydrate_prepare_tree "$src" "$dst" || { echo "prepare failed"; exit 1; }
chmod 644 "$dst/run.sh" "$dst/sub dir/nested tool.sh"   # no mode on disk, whatever the host
hydrate_push_tree "$dst" org repo "snapshot" "$src_sha" "$src" >/dev/null 2>&1; rc=$?
check "the push succeeds" "[[ $rc -eq 0 ]]"
mode() { git -C "$work/seed/org/repo.git" ls-tree main "$1" | cut -c1-6; }
check "run.sh is 100755 in the pushed tree, as in the source index" "[[ \"\$(mode run.sh)\" == 100755 ]]"
check "a path with spaces keeps its bit too" "[[ \"\$(mode 'sub dir/nested tool.sh')\" == 100755 ]]"
check "plain.txt stays 100644" "[[ \"\$(mode plain.txt)\" == 100644 ]]"
check "the Source-Commit trailer is still written" "git -C \"\$work/seed/org/repo.git\" log -1 --format=%B main | grep -q \"Source-Commit: \$src_sha\""

# A source that is not a checkout has no index to read: the push still works.
plain="$work/plain"; pdst="$work/pdst"; mkdir -p "$plain" "$pdst"
echo a > "$plain/a.txt"
mkdir -p "$work/seed/org"; git init -q --bare "$work/seed/org/plainrepo.git"
hydrate_prepare_tree "$plain" "$pdst" || { echo "prepare failed"; exit 1; }
hydrate_push_tree "$pdst" org plainrepo "snapshot" unknown "$plain" >/dev/null 2>&1; rc=$?
check "a non-git source pushes without a mode pass" "[[ $rc -eq 0 ]] && [[ \"\$(git -C \"\$work/seed/org/plainrepo.git\" ls-tree main a.txt | cut -c1-6)\" == 100644 ]]"

# The source argument is optional: the two older callers' shape still pushes.
odst="$work/odst"; mkdir -p "$odst"; echo o > "$odst/o.txt"
git init -q --bare "$work/seed/org/oldrepo.git"
hydrate_push_tree "$odst" org oldrepo "snapshot" unknown >/dev/null 2>&1; rc=$?
check "without a source argument the push still succeeds" "[[ $rc -eq 0 ]]"

# The other direction: a file the index holds as 100644 but the disk marks
# executable (a stray chmod on a Linux checkout) must come out 100644 too.
# Modes come from the index, both ways.
git init -q --bare "$work/seed/org/minusrepo.git"
mdst="$work/mdst"; mkdir -p "$mdst"
hydrate_prepare_tree "$src" "$mdst" || { echo "prepare failed"; exit 1; }
chmod 755 "$mdst/plain.txt"
hydrate_push_tree "$mdst" org minusrepo "snapshot" "$src_sha" "$src" >/dev/null 2>&1; rc=$?
check "a 100644 index entry marked executable on disk is pushed as 100644" "[[ $rc -eq 0 ]] && [[ \"\$(git -C \"\$work/seed/org/minusrepo.git\" ls-tree main plain.txt | cut -c1-6)\" == 100644 ]]"

# A relative source path (a *_DIR override) must still be found from inside
# the subshell, which has changed into the snapshot directory.
git init -q --bare "$work/seed/org/relrepo.git"
rdst="$work/rdst"; mkdir -p "$rdst"
hydrate_prepare_tree "$src" "$rdst" || { echo "prepare failed"; exit 1; }
chmod 644 "$rdst/run.sh"
( cd "$work" && hydrate_push_tree "$rdst" org relrepo "snapshot" "$src_sha" "src" ) >/dev/null 2>&1; rc=$?
check "a relative source path still restores the executable bit" "[[ $rc -eq 0 ]] && [[ \"\$(git -C \"\$work/seed/org/relrepo.git\" ls-tree main run.sh | cut -c1-6)\" == 100755 ]]"

# A tracked file that matches the source's .gitignore (committed before the
# rule, or forced in) is in the snapshot, but `git add .` in the fresh repo
# skips it, so the mode pass used to fail on a path missing from the index and
# the whole hydration stopped. Tracked files reach the seed whatever .gitignore
# says; untracked ignored files still do not.
isrc="$work/isrc"; mkdir -p "$isrc/tools"
git -C "$isrc" init -q
printf 'tools/\n*.log\n' > "$isrc/.gitignore"
printf '#!/bin/sh\n' > "$isrc/tools/keep.sh"
echo noise > "$isrc/scratch.log"
git -C "$isrc" add .
git -C "$isrc" add -f tools/keep.sh
git -C "$isrc" update-index --chmod=+x tools/keep.sh
git -C "$isrc" -c user.email=t@t -c user.name=t commit -q -m init
git init -q --bare "$work/seed/org/ignrepo.git"
idst="$work/idst"; mkdir -p "$idst"
hydrate_prepare_tree "$isrc" "$idst" || { echo "prepare failed"; exit 1; }
chmod 644 "$idst/tools/keep.sh"
hydrate_push_tree "$idst" org ignrepo "snapshot" "$(git -C "$isrc" rev-parse HEAD)" "$isrc" >/dev/null 2>&1; rc=$?
check "a tracked file matching .gitignore does not stop the hydration" "[[ $rc -eq 0 ]]"
check "the tracked ignored file reaches the seed with its index mode" "[[ \"\$(git -C \"\$work/seed/org/ignrepo.git\" ls-tree main tools/keep.sh | cut -c1-6)\" == 100755 ]]"
check "an untracked ignored file still stays behind" "! git -C \"\$work/seed/org/ignrepo.git\" ls-tree main scratch.log | grep -q scratch.log"

# A tracked file replaced on disk by a directory of the same name (deleted but
# not staged) is still a 100644 index entry, and the snapshot holds the
# directory. The mode pass must skip it, not stop on "is a directory".
dsrc="$work/dsrc"; mkdir -p "$dsrc"
git -C "$dsrc" init -q
echo one > "$dsrc/cfg"; echo keep > "$dsrc/keep.txt"
git -C "$dsrc" add .
git -C "$dsrc" -c user.email=t@t -c user.name=t commit -q -m init
rm "$dsrc/cfg"; mkdir "$dsrc/cfg"; echo inner > "$dsrc/cfg/inner.txt"
git init -q --bare "$work/seed/org/dirrepo.git"
ddst="$work/ddst"; mkdir -p "$ddst"
hydrate_prepare_tree "$dsrc" "$ddst" || { echo "prepare failed"; exit 1; }
hydrate_push_tree "$ddst" org dirrepo "snapshot" "$(git -C "$dsrc" rev-parse HEAD)" "$dsrc" >/dev/null 2>&1; rc=$?
check "a tracked file replaced by a directory does not stop the hydration" "[[ $rc -eq 0 ]]"
check "the directory's contents reach the seed" "[[ \"\$(git -C \"\$work/seed/org/dirrepo.git\" ls-tree main cfg/inner.txt | cut -c1-6)\" == 100644 ]]"

echo "---"; [ "$fails" -eq 0 ] && echo "ALL PASS" || { echo "$fails FAILED"; exit 1; }
