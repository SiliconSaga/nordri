# shellcheck shell=bash
# components/nordri/lib/hydrate.sh
# Shared seed-Gitea hydration helpers for bootstrap.sh and update-embedded-git.sh.
# Depends on lib/gitea.sh (gitea_ensure_repo, $GITEA_GIT_BASE, $GITEA_USER) and,
# for the working-tree helper, the caller's TEMP_DIRS array. Trees are pushed as
# they are: no manifest is rewritten on the way in.
#
# Per-script knobs (read here, set by the caller before use):
#   HYDRATE_AUTO_INIT  "true" for fresh-cluster bootstrap (repos need an initial
#                      commit + resolvable HEAD); unset/false for day-2 updates.
#   HYDRATE_COMMITTER  git author name for the ephemeral hydration commit
#                      (default "Nordri Bootstrap").
#
# Every hydration commit records the source checkout's HEAD in a
# `Source-Commit: <sha>` trailer (graduate.sh reads it).

# Copy a source tree into a fresh dir as a clean orphan snapshot (no .git, no
# source history). When the source is a git checkout only tracked and
# untracked-but-not-ignored files are copied, so whatever its .gitignore
# excludes (.env*, kubeconfig, *.key, secrets/ ...) never reaches the seed: no
# credential leaves the operator's machine except inside the pod. A source that
# is not a git checkout is copied whole.
hydrate_prepare_tree() {
    local src="$1" dst="$2" list archive
    if git -C "$src" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
        list="$(mktemp)" || return 1
        archive="$(mktemp)" || { rm -f "$list"; return 1; }
        if ! git -C "$src" ls-files -co --exclude-standard -z > "$list"; then
            rm -f "$list" "$archive"; return 1
        fi
        # --no-recursion: a nested checkout (or a submodule's gitlink) is listed as
        # one directory entry, so only that empty directory is archived and the
        # nested repository's contents stay behind entirely. Deliberate: it is not
        # part of this repository's tree, and carrying it would carry its .git and
        # ignored files too. No hydrated source has a submodule; the realm and the
        # components are plain checkouts.
        # Two checked steps, not a pipe: callers run set -e without pipefail, so a
        # failing creator would otherwise hide behind the extractor's status.
        if ! tar --null --no-recursion -C "$src" -cf "$archive" -T "$list"; then
            rm -f "$list" "$archive"; return 1
        fi
        if ! tar -C "$dst" -xf "$archive"; then
            rm -f "$list" "$archive"; return 1
        fi
        rm -f "$list" "$archive"
    else
        cp -r "$src/." "$dst/" || return 1
    fi
    rm -rf "$dst/.git"
    # Belt and braces: no stray .git under a copied directory may reach `git add .`.
    find "$dst" -name .git -prune -exec rm -rf '{}' +
}

# Push a prepared tree to the seed Gitea as a forced fresh main. Runs in a
# subshell so the caller's cwd is untouched even on failure.
hydrate_push_tree() {
    local dir="$1" owner="$2" gitea_repo="$3" commit_msg="$4" src_sha="${5:-unknown}" src_dir="${6:-}" modes tracked execs plains entry path
    # The subshell changes into the snapshot, so a relative source (a *_DIR
    # override) is made absolute first; one that does not exist is dropped.
    if [[ -n "$src_dir" ]]; then src_dir=$(cd "$src_dir" 2>/dev/null && pwd) || src_dir=""; fi
    # Every step checked: without set -e a failed add or commit would still push.
    (
        cd "$dir" || exit 1
        git init || exit 1
        git config user.email "bootstrap@nordri.local" || exit 1
        git config user.name "${HYDRATE_COMMITTER:-Nordri Bootstrap}" || exit 1
        git checkout -b main || exit 1
        git add . || exit 1
        # Executable bits come from the source's INDEX, not the disk. A Windows
        # checkout (core.fileMode false) shows 644 for every file, so the add
        # above records 100644 for scripts GitHub holds as 100755, and the seed's
        # trees then never match a puller-filled Forgejo whose blobs are identical
        # (graduate.sh refused GKE on 2026-12-16 for that alone). Only tracked
        # files have an index mode; a source that is not a checkout has none.
        if [[ -n "$src_dir" ]] && git -C "$src_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            modes=$(mktemp) || exit 1; tracked=$(mktemp) || exit 1; execs=$(mktemp) || exit 1; plains=$(mktemp) || exit 1
            git -C "$src_dir" ls-files -s -z > "$modes" || exit 1
            # Both directions: a 644 entry marked executable on disk (a stray
            # chmod on a Linux checkout) goes back to 100644 the same way. Only
            # paths the snapshot has: the index can name a file the checkout no
            # longer holds. Only regular files get a mode: a tracked file the
            # checkout replaced with a directory (or a symlink) of the same name
            # is still a 100644 entry, and --chmod on it stops with "is a
            # directory".
            while IFS= read -r -d '' entry; do
                path="${entry#*$'\t'}"
                [[ -e "$path" || -L "$path" ]] || continue
                printf '%s\0' "$path" >> "$tracked"
                [[ -f "$path" && ! -L "$path" ]] || continue
                case "$entry" in
                    100755*) printf '%s\0' "$path" >> "$execs" ;;
                    100644*) printf '%s\0' "$path" >> "$plains" ;;
                esac
            done < "$modes"
            # A tracked file that matches .gitignore (committed before the rule,
            # or forced in) is in the snapshot, but the add above skipped it, and
            # the mode pass would stop on a path missing from the index. Force
            # every tracked path in: the seed carries what the source tracks.
            if [[ -s "$tracked" ]]; then
                git --literal-pathspecs add -f --pathspec-from-file="$tracked" --pathspec-file-nul || exit 1
            fi
            git update-index --chmod=+x -z --stdin < "$execs" || exit 1
            git update-index --chmod=-x -z --stdin < "$plains" || exit 1
            rm -f "$modes" "$tracked" "$execs" "$plains"
        fi
        git commit -q -m "$commit_msg" -m "Source-Commit: $src_sha" || exit 1
        git remote add origin "$GITEA_GIT_BASE/$owner/$gitea_repo.git" || exit 1
        git push -u origin main --force
    )
}

# Hydrate one working-tree component into the seed. Warn-and-skip if the source
# dir is absent, unless HYDRATE_REQUIRE_SRC=1 (migrate.sh), where an absent
# source is fatal. The repo is created under <owner>. Every step's status is
# checked and returned: migrate.sh runs without set -e, and a caller's `|| exit`
# turns set -e off inside the call anyway, so nothing else would stop a failed
# push (or a partial tree) from being reported as hydrated.
hydrate_working_tree_repo() {
    local src_dir="$1" owner="$2" gitea_repo="$3" commit_msg="$4"
    if [[ ! -d "$src_dir" ]]; then
        if [[ "${HYDRATE_REQUIRE_SRC:-0}" == "1" ]]; then
            echo "❌ $gitea_repo source not found at: $src_dir. Set the matching *_DIR env var or clone $gitea_repo as a sibling of nordri." >&2
            return 1
        fi
        echo "⚠️  $gitea_repo source not found at: $src_dir — skipping."
        echo "   Set the matching *_DIR env var or clone $gitea_repo as a sibling of nordri."
        return 0
    fi
    echo "💧 Hydrating '$gitea_repo' to ${HYDRATE_TARGET_LABEL:-Seed Gitea}..."
    gitea_ensure_repo "$owner" "$gitea_repo" "${HYDRATE_AUTO_INIT:-false}" \
        || { echo "❌ could not ensure repository $owner/$gitea_repo on ${HYDRATE_TARGET_LABEL:-Seed Gitea}" >&2; return 1; }
    local tmp src_sha
    src_sha="$(git -C "$src_dir" rev-parse HEAD 2>/dev/null || echo unknown)"
    tmp="$(mktemp -d)" || return 1
    TEMP_DIRS+=("$tmp")
    hydrate_prepare_tree "$src_dir" "$tmp" \
        || { echo "❌ could not prepare the $gitea_repo tree from $src_dir" >&2; rm -rf "$tmp"; return 1; }
    hydrate_push_tree "$tmp" "$owner" "$gitea_repo" "$commit_msg" "$src_sha" "$src_dir" \
        || { echo "❌ pushing $gitea_repo to $owner/$gitea_repo failed" >&2; rm -rf "$tmp"; return 1; }
    rm -rf "$tmp"
    echo "✅ '$gitea_repo' hydrated to ${HYDRATE_TARGET_LABEL:-Seed Gitea}."
}

# Vendor mirrors: mirror each local clone's REAL history + tags into the seed so
# in-cluster apps can pin an exact upstream ref (a tag, as keycloak-operator
# pins 26.6.3, or a branch). Space-separated list of component dir names under
# the workspace components/.
#
# Heads are pushed WITHOUT --prune (pruning would try to delete the seed's
# default branch and Gitea rejects that, failing the hydration). Tags DO get
# --prune — a retracted tag should disappear and tag pruning can't hit that
# trap. Reads as-fetched remote-tracking refs (no network) — refresh a mirror
# with `ws pull <vendor>`.
hydrate_vendor_mirrors() {
    local owner="$1" mirrors="$2"
    local vendor vendor_dir vendor_branch vendor_remote vendor_seed vref vbranch vr_count
    for vendor in $mirrors; do
        vendor_dir="$(dirname "$SCRIPT_DIR")/$vendor"
        # Plumbing check, not `-d .git`: a worktree/submodule has `.git` as a FILE.
        if git -C "$vendor_dir" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
            echo "💧 Updating vendor mirror '$vendor' in Seed Gitea..."
            gitea_ensure_repo "$owner" "$vendor" \
                || { echo "❌ could not ensure repository $owner/$vendor in the seed" >&2; return 1; }
            # Resolve the source remote robustly (ws clone names it after the org,
            # not "origin"): prefer the tracking remote, fall back to a sole remote,
            # warn-and-skip if ambiguous rather than guess.
            vendor_branch="$(git -C "$vendor_dir" symbolic-ref --quiet --short HEAD 2>/dev/null || true)"
            vendor_remote=""
            [[ -n "$vendor_branch" ]] && vendor_remote="$(git -C "$vendor_dir" config "branch.$vendor_branch.remote" 2>/dev/null || true)"
            if [[ -z "$vendor_remote" ]]; then
                vr_count="$(git -C "$vendor_dir" remote | grep -c . || true)"
                if [[ "$vr_count" != "1" ]]; then
                    echo "⚠️  Vendor mirror '$vendor' has $vr_count remotes and no tracked upstream — skipping (set a single remote or a tracking branch)." >&2
                    continue
                fi
                vendor_remote="$(git -C "$vendor_dir" remote)"
            fi
            vendor_seed="$GITEA_GIT_BASE/$owner/$vendor.git"
            # Default branch (reliably a local head) + every non-default upstream
            # branch (remote-tracking, minus the HEAD symref), each mapped to a seed head.
            local -a refspecs=("+refs/heads/*:refs/heads/*")
            while IFS= read -r vref; do
                vbranch="${vref#refs/remotes/"$vendor_remote"/}"
                [[ "$vbranch" == "HEAD" ]] && continue
                refspecs+=("+$vref:refs/heads/$vbranch")
            done < <(git -C "$vendor_dir" for-each-ref --format='%(refname)' "refs/remotes/$vendor_remote")
            git -C "$vendor_dir" push --force "$vendor_seed" "${refspecs[@]}" \
                || { echo "❌ pushing vendor mirror $vendor's branches failed" >&2; return 1; }
            git -C "$vendor_dir" push --force --prune "$vendor_seed" 'refs/tags/*:refs/tags/*' \
                || { echo "❌ pushing vendor mirror $vendor's tags failed" >&2; return 1; }
            echo "✅ Vendor mirror '$vendor' updated."
        else
            echo "⚠️  Vendor mirror '$vendor' not cloned at: $vendor_dir"
            echo "   Run 'ws clone $vendor' if apps on this cluster pin it."
        fi
    done
}

# The repositories the realm declares for its Forgejo: the `repos:` list of
# cluster/forgejo/claim.yaml, `- {name: <repo>, github: <owner>/<repo>}` per
# line. Prints "<name> <github>" per line, in claim order. The seed carries the
# same list the puller fills, so a repository is added in one place (the realm)
# and no script names one. Read with bash alone (the readers have no yq): the
# entries are flow mappings, and a list line of any other shape is refused
# rather than guessed at.
hydrate_claim_repos() { # $1 realm_dir
    local claim="$1/cluster/forgejo/claim.yaml" line in=0 n=0 indent base=0 re
    re='^[[:space:]]*-[[:space:]]*\{[[:space:]]*name:[[:space:]]*([A-Za-z0-9._-]+)[[:space:]]*,[[:space:]]*github:[[:space:]]*([A-Za-z0-9._-]+/[A-Za-z0-9._-]+)[[:space:]]*\}[[:space:]]*(#.*)?$'
    [[ -f "$claim" ]] || { echo "❌ no Forgejo claim at $claim: that is the realm's repository list" >&2; return 1; }
    while IFS= read -r line || [[ -n "$line" ]]; do
        line="${line%$'\r'}"
        [[ -z "${line// }" || "${line#"${line%%[![:space:]]*}"}" == \#* ]] && continue
        indent="${line%%[![:space:]]*}"; indent=${#indent}
        if [[ $in -eq 0 ]]; then
            if [[ "$line" =~ ^[[:space:]]*repos:[[:space:]]*(#.*)?$ ]]; then in=1; base=$indent; fi
            continue
        fi
        [[ $indent -gt $base ]] || break
        if [[ "$line" =~ $re ]]; then
            printf '%s %s\n' "${BASH_REMATCH[1]}" "${BASH_REMATCH[2]}"; n=$((n+1))
        else
            echo "❌ $claim: unreadable repos entry: ${line#"${line%%[![:space:]]*}"} (expected '- {name: <repo>, github: <owner>/<repo>}')" >&2; return 1
        fi
    done < "$claim"
    [[ $n -gt 0 ]] || { echo "❌ $claim declares no repos" >&2; return 1; }
}

# Where a claim repository's checkout is: the realm's own repository is the
# realm checkout, nordri is this checkout, any other is <NAME>_DIR (the name
# upper-cased, '-' as '_': NIDAVELLIR_DIR, XENFORO_K8S_DIR) or else the sibling
# directory next to nordri (the workspace's components/<name>); a name that makes
# no valid variable name (a dot, say) only has the sibling.
hydrate_source_dir() { # $1 name $2 realm $3 realm_dir
    local name="$1" var
    if [[ "$name" == "$2" ]]; then printf '%s' "$3"; return 0; fi
    if [[ "$name" == nordri ]]; then printf '%s' "$SCRIPT_DIR"; return 0; fi
    var="$(printf '%s' "$name" | tr 'a-z-' 'A-Z_')_DIR"
    if [[ "$var" =~ ^[A-Z_][A-Z0-9_]*$ && -n "${!var:-}" ]]; then printf '%s' "${!var}"; return 0; fi
    printf '%s' "$(dirname "$SCRIPT_DIR")/$name"
}

# Hydrate every repository the realm's claim declares into <owner>, in claim
# order, each from its checkout (hydrate_source_dir). A repository with no
# checkout here is snapshotted from its GitHub upstream's default branch by a
# shallow clone — what the puller would carry — announced as such;
# HYDRATE_CLONE_MISSING=0 turns the stand-in off, and HYDRATE_REQUIRE_SRC=1
# (migrate.sh) never takes one (a migration pushes what this machine runs,
# nothing fetched in its place): both go back to
# hydrate_working_tree_repo's absent-source rule (warn-and-skip, or fatal under
# HYDRATE_REQUIRE_SRC=1). Stops at the first failure. The loop reads the list
# on fd 9 so a hydrate's git never eats the next entry.
hydrate_realm_repos() { # $1 realm_dir $2 realm $3 owner $4 verb ("Hydration", "Update", "Migration")
    local realm_dir="$1" realm="$2" owner="$3" verb="$4" list name github src tmp
    list="$(hydrate_claim_repos "$realm_dir")" || return 1
    while read -r -u 9 name github; do
        [[ -n "$name" ]] || continue
        src="$(hydrate_source_dir "$name" "$realm" "$realm_dir")"
        if [[ ! -d "$src" && "${HYDRATE_CLONE_MISSING:-1}" != "0" && "${HYDRATE_REQUIRE_SRC:-0}" != "1" ]]; then
            echo "⚠️  no checkout of $name at $src: snapshotting GitHub $github (its default branch) instead"
            tmp="$(mktemp -d)" || return 1
            TEMP_DIRS+=("$tmp")
            GIT_TERMINAL_PROMPT=0 git clone -q --depth 1 "https://github.com/$github.git" "$tmp" \
                || { echo "❌ could not clone $github to stand in for $name (no checkout at $src either)" >&2; return 1; }
            src="$tmp"
        fi
        hydrate_working_tree_repo "$src" "$owner" "$name" "$verb of $name" || return 1
    done 9<<< "$list"
}
