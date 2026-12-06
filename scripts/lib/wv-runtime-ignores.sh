#!/bin/bash
# wv-runtime-ignores.sh — the one list of machine-local runtime files Weave
# writes under .weave/ (wv-9a54da). None of them is graph state: committing one
# churns on every load or sync and conflicts between agents, and a dirty .weave/
# makes wv compact --pre-cutover refuse.
#
# wv-init-repo writes these into a consumer's .gitignore and names any that are
# already tracked; this repository's .gitignore carries every entry
# (tests/test-repository-hygiene.sh); test fixtures that stand in for a Weave
# checkout read the same list. Add a file here when wv starts writing one.
#
# Defines data and functions only: no exports, no other sources.

WV_RUNTIME_IGNORES=(
    ".weave/*.db"
    ".weave/*.db-wal"
    ".weave/*.db-shm"
    "**/.weave/ast_cache.db"
    "**/.weave/ast_cache.db-wal"
    "**/.weave/ast_cache.db-shm"
    ".weave/.context_policy"
    ".weave/.prune_epoch"
    ".weave/gate-provision.proposed.json"
    ".weave/quality.local.conf"
    ".weave/.applied_deltas"
    ".weave/sync-digest-cache.json"
    ".weave/repair-checkpoint.json"
    ".weave/health.log"
    ".weave/test-times.json"
    ".weave/.export-snapshot.db.*"
    ".weave/deltas/*/.staging-*"
    ".weave/.state.sql.*"
    ".weave/.nodes.jsonl.*"
    ".weave/.edges.jsonl.*"
    ".weave/trails.md.lock"
    ".weave/trails.md.lock.d/"
    ".weave/trails.md.tmp.*"
)

# wv_runtime_ignores — print the list, one .gitignore line per entry.
# Entries once on the list above that are graph state now. wv-init-repo
# removes the exact line from a consumer's .gitignore, so an upgraded repository
# starts committing the file (wv-9aba8b: the prune archive is the cold tier and
# travels with the graph; ignored, a pruned node was recoverable only on the
# clone that pruned it). Only the exact entry Weave wrote is removed.
WV_RETIRED_RUNTIME_IGNORES=(
    ".weave/archive/"
)

wv_runtime_ignores() {
    printf '%s\n' "${WV_RUNTIME_IGNORES[@]}"
}

# wv_runtime_tracked <repo root> — print the tracked files the list matches,
# one per line: runtime state that was committed before it was ignored.
wv_runtime_tracked() {
    local root="$1" pat rc=0
    pat=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || return 1
    wv_runtime_ignores > "$pat"
    git -C "$root" ls-files -ci --exclude-from="$pat" -- .weave 2>/dev/null || rc=$?
    rm -f "$pat"
    return "$rc"
}

# Per-user harness files that init-repo ignores (wv-1ad2ca): one person's
# permission grants, home paths and anything pasted into an allowed command.
# Ignoring one does not untrack a copy committed earlier, so it keeps being
# pushed. Weave reports a tracked one; the operator untracks it (wv-2f9abe).
WV_LOCAL_HARNESS_FILES=(
    ".claude/settings.local.json"
)

# wv_local_harness_tracked <repo root> — print each per-user harness file that
# is tracked, one per line. Prints nothing outside git or when none is tracked.
wv_local_harness_tracked() {
    git -C "$1" ls-files -- "${WV_LOCAL_HARNESS_FILES[@]}" 2>/dev/null || true
}

# The other side (wv-f2a6a3): surfaces Weave writes for the whole team, which
# git must carry. A consumer rule such as *.json can hide one, and it silently
# becomes per-person. A directory stands for every file under it. Machine-local
# files (settings.local.json, the runtime list above) are not on it.
WV_SHARED_SURFACES=(
    ".weave/archive"
    "CLAUDE.md"
    "AGENTS.md"
    ".claude/settings.json"
    ".claude/skills"
    ".claude/hooks"
    ".claude/agents"
    ".agents/skills"
    ".codex/weave.json"
    ".codex/hooks.json"
    ".github/copilot-instructions.md"
    ".github/hooks"
    ".weave/state.sql"
    ".weave/nodes.jsonl"
    ".weave/edges.jsonl"
    ".weave/gate-provision.json"
    ".weave/patterns"
)

# Per-clone projections under a shared directory, optional to share
# (owner ruling on wv-df8134): init-repo rebuilds .weave/patterns/managed/ from
# the installed rules on every run, so a clone that keeps it local loses
# nothing. The project-owned .weave/patterns/*.yaml beside it stay shared.
WV_LOCAL_PROJECTIONS=(
    ".weave/patterns/managed"
)

# wv_ignored_shared_surfaces <repo root> — print each present, untracked shared
# file that the repository's ignore rules hide, as "<path><TAB><source>:<line>:<rule>".
# A tracked file is carried whatever the rules say, so it is not reported; a
# rule that re-includes (!pattern) is not a hide. Prints nothing outside git.
wv_ignored_shared_surfaces() {
    local root="$1" s line p prune=()
    git -C "$root" rev-parse --git-dir >/dev/null 2>&1 || return 0
    for p in "${WV_LOCAL_PROJECTIONS[@]}"; do prune+=(-path "$p" -prune -o); done
    for s in "${WV_SHARED_SURFACES[@]}"; do
        if [ -d "$root/$s" ]; then
            (cd "$root" && find "$s" ${prune[@]+"${prune[@]}"} -type f -print)
        elif [ -f "$root/$s" ]; then
            printf '%s\n' "$s"
        fi
    done | { git -C "$root" check-ignore -v --stdin 2>/dev/null || true; } \
         | while IFS= read -r line; do
            case "${line%%$'\t'*}" in *:*:!*) continue ;; esac
            printf '%s\t%s\n' "${line#*$'\t'}" "${line%%$'\t'*}"
        done
    return 0
}
