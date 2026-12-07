#!/bin/bash
# wv-cmd-data.sh — Data management commands
#
# Commands: batch, plan, enrich-topology, sync, load, prune, clean-ghosts, commit-refs, learnings, refs, import, search, reindex, trails (alias: breadcrumbs)
# Sourced by: wv entry point (after lib modules)
# Dependencies: wv-config.sh, wv-db.sh, wv-validate.sh, wv-cache.sh

# _wv_exit_trap [cleanup] — install this module's EXIT cleanup without
# displacing the call's own completion. scripts/wv records call_completed from
# its EXIT trap (_wv_finalize); a bare `trap '<cleanup>' EXIT` replaced it and a
# bare `trap - EXIT` removed it, so every sync -- and every call that syncs,
# such as quick and ship -- ended without a completion record and read as a
# killed attempt (wv-15422b). With a cleanup, run it, then complete the call
# with the original exit status; with none, restore the completion trap alone.
# Sourced without scripts/wv (a test harness), or running in a subshell, it
# falls back to a plain trap.
# The cleanup text is expanded into the trap string now on purpose: it names
# the variables the trap reads when it fires.
# shellcheck disable=SC2064,SC2154
_wv_exit_trap() {
    # A subshell (a command substitution such as ship-agent's $(_ship_run ...))
    # must not complete the call: its EXIT is not the call's, and finalizing
    # there records the call twice and resets the verdict marker under it.
    if ! declare -F _wv_finalize >/dev/null || [ "$BASHPID" != "$$" ]; then
        if [ -n "${1:-}" ]; then trap "$1" EXIT; else trap - EXIT; fi
        return 0
    fi
    if [ -n "${1:-}" ]; then
        trap "_wv_trap_rc=\$?; $1; ( exit \$_wv_trap_rc ); _wv_finalize" EXIT
    else
        trap '_wv_finalize' EXIT
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# strip_unistr — Post-process SQLite .dump output for cross-version compat
# ═══════════════════════════════════════════════════════════════════════════

# SQLite >= 3.44 emits unistr('\uXXXX') in .dump for non-ASCII chars.
# Older versions (e.g. Debian 12 apt: 3.40.1) cannot load dumps containing
# unistr(). This filter converts unistr() calls to literal UTF-8 so the
# dump is loadable by any sqlite3 version >= 3.35.
strip_unistr() {
    if command -v python3 >/dev/null 2>&1; then
        python3 -c 'import sys, re
Q = chr(39)
def fix(m):
    inner = m.group(1)
    result = re.sub(r"\\u([0-9a-fA-F]{4})", lambda u: chr(int(u.group(1), 16)), inner)
    result = re.sub(r"\\U([0-9a-fA-F]{8})", lambda u: chr(int(u.group(1), 16)), result)
    # Content already has SQL-safe '"'"''"'"' escaping from sqlite3 .dump; do not re-escape
    return Q + result + Q
# Match unistr('"'"'...'"'"') including SQL-escaped '"'"''"'"' pairs inside the string
pat = re.compile(r"unistr\(" + Q + r"([^" + Q + r"]*(?:" + Q + Q + r"[^" + Q + r"]*)*)" + Q + r"\)")
sys.stdout.write(pat.sub(fix, sys.stdin.read()))
'
    else
        cat
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# dump_state_sql — Selective dump excluding FTS index (nodes + edges + file attribution)
# ═══════════════════════════════════════════════════════════════════════════

# FTS5 index is derived data rebuilt from node content in ~18ms.  The full
# .dump includes FTS internal tables (nodes_fts_data, _idx, _docsize, _config)
# which are binary BLOBs that serialize differently on every dump, defeating
# git delta compression.  At 270 nodes the FTS tables are 52MB vs 300KB for
# the actual data — a 99.5% overhead committed on every sync.
#
# _warp_changes is also excluded: it is a transient tracker table populated by
# triggers and cleared after every successful sync. Including it in state.sql
# caused stale tracker rows to be reimported on wv load, which made
# wv_delta_has_changes return true immediately after a fresh load even though
# no local changes had been made. The table is recreated empty by wv_delta_init
# on every load; triggers are reinstalled at the same time.
#
# This function dumps only the semantic data tables and the schema preamble needed
# to reconstruct the database. FTS is rebuilt on load via db_rebuild_fts.
# Delta tracking is reinstalled on load via wv_delta_init.
#
# All four tables are dumped inside ONE explicit transaction on ONE sqlite3
# connection (round 3 finding 4). Four separate `sqlite3 db ".dump X"`
# invocations are four separate connections, each its own implicit
# transaction -- a writer that commits between them (an edge insert landing
# after nodes is dumped but before edges is) can leave the combined output
# referencing a node the nodes dump never captured, or vice versa: a
# self-inconsistent snapshot that fails `PRAGMA foreign_key_check` on
# reload. An explicit BEGIN before the first read pins every subsequent
# `.dump` in the same session to that read's snapshot (verified: a
# concurrent writer's commit between two `.dump` calls inside one held
# transaction is invisible to the later one); COMMIT (a no-op on a read-only
# transaction) just releases it. `.dump` on a table that does not exist
# (a DB predating tombstones) emits an empty PRAGMA/BEGIN/COMMIT block and
# does not abort the session, matching the prior per-call behavior.
# The tables are WV_DURABLE_TABLES (lib/wv-graph-diff.sh), the one list wv
# hotzone diff also compares, so the removal procedure's comparison covers
# exactly what a sync keeps (wv-4898f7). Loaded beside this file when the
# caller sourced this module alone.
dump_state_sql() {
    local db="$1" outfile="$2" table
    if ! declare -p WV_DURABLE_TABLES >/dev/null 2>&1; then
        # shellcheck source=/dev/null
        source "$(dirname "${BASH_SOURCE[0]}")/../lib/wv-graph-diff.sh" || return 1
    fi
    {
        echo "BEGIN;"
        for table in "${WV_DURABLE_TABLES[@]}"; do
            echo ".dump $table"
        done
        echo "COMMIT;"
    } | sqlite3 -cmd ".timeout 5000" "$db" 2>/dev/null | strip_unistr > "$outfile"
}

# ═══════════════════════════════════════════════════════════════════════════
# _wv_snapshot_db — point-in-time backup copy for a multi-artifact export
# ═══════════════════════════════════════════════════════════════════════════

# dump_state_sql's fix above gives state.sql itself one consistent view
# (round 3 finding 4), but nodes.jsonl and edges.jsonl were still queried
# through SEPARATE connections AFTER it -- either could observe a LATER
# state than what state.sql captured, or than each other, tearing the
# overall exported bundle (round 4 finding 5). SQLite's `.backup` performs
# an online, transactionally-consistent copy of the whole database even
# against a live writer; state.sql and both JSONL projections can then all
# be derived from this ONE static file, decoupled from anything that
# happens on the live DB afterward. Prints the backup's path to stdout on
# success; the caller MUST db_remove_file it when done.
_wv_snapshot_db() {
    local live_db="$1" weave_dir="$2"
    local snap
    snap=$(mktemp "$weave_dir/.export-snapshot.db.XXXXXX") || return 1
    if ! sqlite3 -cmd ".timeout 5000" "$live_db" ".backup '$snap'" 2>/dev/null; then
        db_remove_file "$snap"
        return 1
    fi
    printf '%s\n' "$snap"
}

# _wv_query_json_snapshot SNAPSHOT_DB SQL — like db_query_json, but against an
# arbitrary DB file (a snapshot from _wv_snapshot_db) rather than the global
# $WV_DB. db_query_json itself stays coupled to $WV_DB (used throughout the
# rest of the codebase for live queries); this is only for the export bundle.
#
# Streams rather than holding the result in a shell variable: the nodes
# export is ~5 MB, and the capture cost ~200 ms a projection (wv-5c1223).
# Every caller pipes into `jq -c '.[]'` under pipefail, so sqlite3's status
# still decides, and an empty table -- no output, where the capture printed
# "[]" -- yields the same empty projection.
_wv_query_json_snapshot() {
    sqlite3 -json -cmd ".timeout 5000" "$1" "$2"
}

# Human pattern-finding dispositions are the only non-rebuildable quality.db
# content. Keep them in a union-mergeable JSONL projection; scan findings and
# recurrence counters remain hot-zone-only and are rediscovered from source.
_quality_adjudications_export() {
    local quality_db="$WV_HOT_ZONE/quality.db"
    [ -f "$quality_db" ] || return 0
    _wv_quality_python --hot-zone "$WV_HOT_ZONE" \
        adjudications-export "$WEAVE_DIR/quality-adjudications.jsonl"
}

_quality_adjudications_import() {
    local projection="$WEAVE_DIR/quality-adjudications.jsonl"
    [ -f "$projection" ] || return 0
    _wv_quality_python --hot-zone "$WV_HOT_ZONE" adjudications-import "$projection"
}

# ═══════════════════════════════════════════════════════════════════════════
# _wv_emit_deltas — compact the pending batch and emit the v1 SQL changeset +
# v2 CAS sidecars, advancing lineage for everything this cycle claims.
# ═══════════════════════════════════════════════════════════════════════════

# Shared by auto_sync and cmd_sync (round 4 finding 1): cmd_sync used to skip
# this path entirely -- it persisted state.sql/nodes.jsonl/edges.jsonl (all
# merge=ours) and drained _warp_changes with no delta emitted at all. Proven
# sequence: a mutation pending because auto_sync was throttled gets included
# in `wv sync`'s state.sql, no delta is emitted, and the tracker is drained;
# an established peer's `git pull` keeps ITS OWN (older) state.sql under
# merge=ours and has no mergeable artifact from which to ever learn the
# mutation -- permanently hidden from every existing clone. Running the
# identical emission path here, before cmd_sync's own drain, closes that gap
# for both callers without duplicating the generation logic.
#
# _wv_emit_deltas DB WEAVE_DIR AGENT_ID
#   Line 1 of stdout is the cycle's LOCKED-IN watermark (from
#   wv_delta_compact_batch, round 4 finding 2 -- self-captured under that
#   function's own write lock, not a separately-raced SELECT). Every remaining
#   step of the caller's sync cycle (the dump, the final wv_delta_reset) MUST
#   use this exact value, not one it captures itself.
#
#   Line 2 is the staging directory holding the emission. It is STAGED, not
#   published: nothing under it is git-visible, and the caller decides its
#   fate with _wv_publish_staged_deltas (after the state.sql rename that
#   acknowledges durability) or _wv_discard_staged_deltas (on any path that
#   does not reach that rename). This function used to publish it itself,
#   which meant .weave/deltas/ could carry a mutation state.sql had refused;
#   cmd_load replays deltas, so the refusal was undone on the next load and a
#   ship whose post-close publish failed came back closed. The function is
#   called in a command substitution, so a return value cannot travel back in
#   a global -- hence the second line rather than an out-parameter.
#
#   Returns 0 on a normal emission (including a legitimate no-op cycle) or a
#   non-strict v2 sidecar failure (SQL delta stays authoritative, matching
#   prior behavior); 1 only when the v1 changeset itself could not be
#   generated, or a v2 failure under WV_DELTA_V2_STRICT -- the caller must
#   not proceed to dump/publish this cycle, though the watermark is still
#   printed so it can still be used for whatever cleanup it needs. Every
#   non-zero return has already discarded its own staging directory, so line
#   2 is absent and the caller has nothing to clean up.
_wv_emit_deltas() {
    local db="$1" weave_dir="$2" agent_id="$3"
    local watermark compact_rc=0
    watermark=$(wv_delta_compact_batch "$db") || compact_rc=$?
    case "$watermark" in ''|*[!0-9]*) watermark=0 ;; esac
    # A compaction failure must abort here, not fall through to changeset
    # generation on the uncompacted rows it left behind (round 4 finding 1):
    # every caller invokes this function as `if ! x=$(_wv_emit_deltas ...);`,
    # which -- because the function's own exit status is being tested --
    # suspends `set -e` for EVERY command inside it, this one included, per
    # bash's errexit-inside-a-tested-command semantics. Without this explicit
    # check, a compact_batch timeout/SQL error rolls compaction back (proven
    # in isolation) but this function silently continues on the fallback
    # watermark, generating a changeset straight from the still-uncompacted
    # same-entity multi-op rows compaction exists to collapse -- reopening
    # the exact silent-lost-write defect wv_delta_compact_batch was written
    # to close (round 3 finding 2 / round 2 finding 2).
    if [ "$compact_rc" -ne 0 ]; then
        echo "wv: batch compaction failed; not emitting a delta this cycle (will retry next sync)" >&2
        printf '%s\n' "$watermark"
        return 1
    fi

    # Emit delta changeset before the full dump. The changeset captures exactly
    # what changed since the last wv_delta_reset, in causal order (by _warp_changes.id).
    # Stored as .weave/deltas/<YYYY-MM-DD>/<epoch>-<subsec>-<seq>-<agent_id>-<pid>.sql.
    local delta_dir="$weave_dir/deltas/$(date +%Y-%m-%d)"
    mkdir -p "$delta_dir"
    local delta_prefix
    resolve_delta_filename_prefix delta_prefix
    local delta_filename="${delta_prefix}-${agent_id}-$$.sql"

    # Stage the whole emission (v1 delta + v2 sidecars) in a private,
    # PID-scoped directory on the same filesystem as $delta_dir, and only
    # publish it into the real, git-visible .weave/deltas/ tree once
    # everything through the lineage stamp below has succeeded (round 5
    # review finding: this function used to write the v1 delta straight to
    # its final path the moment wv_delta_changeset returned -- fully
    # git-visible immediately, with cleanup only on a LATER failure. A
    # concurrent `git add .weave/` in that window could commit it before the
    # cleanup ran, and a retry then re-emitted the same batch again under a
    # fresh lineage with no way to undo the first commit). Nothing under
    # $staging_dir is ever git-visible, so a failure at any point before
    # publish is just `rm -rf $staging_dir` -- no cross-actor cleanup
    # scoping needed, since this directory is never shared with anyone.
    local staging_dir="$delta_dir/.staging-$$"
    rm -rf "$staging_dir"
    mkdir -p "$staging_dir/v2"
    local staged_delta="$staging_dir/$delta_filename"

    # Lineage stamp for everything emitted this cycle (wv-cdb45a): one Lamport
    # tick past the durable high-water.
    local lineage_seq lineage_base
    if ! lineage_base=$(wv_lineage_seq_base "$db" "$weave_dir/deltas"); then
        rm -rf "$staging_dir"
        echo "wv: failed to read the lineage high-water" >&2
        printf '%s\n' "$watermark"
        return 1
    fi
    lineage_seq=$(( lineage_base + 1 ))
    if ! wv_delta_changeset "$db" "$agent_id" "$lineage_seq" "$watermark" > "$staged_delta"; then
        rm -rf "$staging_dir"
        echo "wv: failed to generate portable delta" >&2
        printf '%s\n' "$watermark"
        return 1
    fi
    # Drop a changeset that carries no replayable statement (wv-253abd): an
    # empty file, or one whose only content is the lineage header plus
    # `-- no-op` comments, cannot patch a clone forward and would otherwise
    # flag as a corrupt delta on every load in every clone. A
    # `-- WARNING: unparseable edge row_id` line is the one non-replayable
    # comment kept -- the sole on-disk trace of a corrupt _warp_changes row.
    local keep_delta=true
    if [ ! -s "$staged_delta" ]; then
        rm -f "$staged_delta"
        keep_delta=false
    elif ! grep -qiE '^(INSERT|UPDATE|REPLACE|DELETE|BEGIN|PRAGMA)' "$staged_delta" 2>/dev/null \
        && ! grep -q '^-- WARNING:' "$staged_delta" 2>/dev/null; then
        rm -f "$staged_delta"
        keep_delta=false
    fi
    # Delta v2 CAS sidecars default ON as of the delta-causality cutover.
    # deltas_root (4th arg) stays the REAL .weave/deltas so the lineage
    # sequence is computed from committed history; out_dir (2nd arg) is the
    # staging v2/ dir, so nothing lands in the real tree until publish below.
    # The 7th arg hands over this cycle's lineage_seq so v2 carries the v1 number.
    if [ "${WV_DELTA_V2_WRITE:-1}" = "1" ]; then
        # The warning names the writer's error: a bare "failed" sent wv-38825f
        # hunting for a traceback that a piped tail had already cut.
        if ! wv_delta_v2_write_operations "$db" "$staging_dir/v2" "$agent_id" "$weave_dir/deltas" "$watermark" "" "$lineage_seq" >/dev/null 2>"$staging_dir/v2.err"; then
            local v2_cause
            v2_cause=$(grep -v '^[[:space:]]*$' "$staging_dir/v2.err" 2>/dev/null | tail -1)
            echo "wv: warning: Delta v2 sidecar write failed (${v2_cause:-no error output}); SQL delta remains authoritative" >&2
            if [ "${WV_DELTA_V2_STRICT:-0}" = "1" ]; then
                rm -rf "$staging_dir"
                printf '%s\n' "$watermark"
                return 1
            fi
        fi
    fi
    # Advance the local lineage high-water to match what the delta just claimed,
    # so the next cycle's wv_lineage_seq_base does not hand out the same number
    # again. Fires _warp_changes triggers; those rows (id > watermark) are left
    # for the NEXT cycle's compaction to clean up, matching the existing
    # deferred-cleanup pattern -- draining them here would need a second,
    # later watermark this function has no way to hand back atomically.
    #
    # A stamp failure must abort here, before the caller ever publishes or
    # drains (round 4 finding 4): wv_lineage_stamp no longer swallows its own
    # errors, but a caller that ignored ITS return would still publish
    # state.sql / drain _warp_changes with rows that never received the
    # lineage this cycle's delta claims for them. Nothing has been published
    # yet, so a failure here is just discarding the staging directory -- no
    # second, different delta can ever land at this same seq, because this
    # one never claimed it anywhere durable.
    # Three-valued on purpose (wv-c395a3): "will retry next sync" is true for a
    # transient fault and a falsehood for a schema one, where every later cycle
    # fails here identically. wv_lineage_stamp has already explained the cause
    # and named the recovery; this line only decides whether to promise a retry.
    local _stamp_rc=0
    wv_lineage_stamp "$db" "$agent_id" "$lineage_seq" "$watermark" || _stamp_rc=$?
    if [ "$_stamp_rc" -ne 0 ]; then
        rm -rf "$staging_dir"
        if [ "$_stamp_rc" -eq 2 ]; then
            echo "wv: this cycle's delta was discarded and the next sync cannot succeed until the schema above is repaired" >&2
        else
            echo "wv: lineage stamp failed; this cycle's delta was not kept (will retry next sync)" >&2
        fi
        printf '%s\n' "$watermark"
        return 1
    fi

    # Everything through the lineage stamp succeeded, but publishing is NOT
    # this function's call to make. state.sql's rename is the durability
    # acknowledgement ship and recovery read; publishing the changeset here
    # put a durable record of the mutation into .weave/deltas/ BEFORE that
    # acknowledgement, and cmd_load replays it. A ship whose post-close
    # publish failed therefore came back from the next load fully closed with
    # its ship_pending marker cleared -- the state tests/test-durability.sh
    # forbids -- because the acknowledgement had refused a mutation the
    # operation log had already accepted. Nothing under $staging_dir is
    # git-visible, so the caller can still discard the whole emission; it
    # publishes only once the acknowledgement it gates on has landed.
    #
    # Stdout contract: line 1 is the watermark (as before), line 2 is the
    # staging directory to publish or discard. A caller that ignores line 2
    # emits nothing, which is the safe direction to fail.
    _wv_delta_keep_or_drop_staged "$keep_delta" "$staged_delta"
    printf '%s\n' "$watermark"
    printf '%s\n' "$staging_dir"
}

# _wv_delta_keep_or_drop_staged KEEP STAGED_DELTA -- the staged v1 changeset is
# published only when it carries a replayable statement; dropping the file here
# is what tells the publisher below there is nothing to move.
_wv_delta_keep_or_drop_staged() {
    [ "$1" = true ] || rm -f "$2"
}

# _wv_publish_staged_deltas STAGING_DIR -- move a staged emission into the real,
# git-visible .weave/deltas/ tree. Each rename is same-filesystem and lands a
# file that was already complete before the move (never partially written), so
# the window where a concurrent reader could observe a partial publish is as
# small as bash lets a loop of renames be, not the emission's generation time.
#
# Call this only after the state.sql rename has succeeded. Publishing before it
# is what let a refused acknowledgement be undone by delta replay.
#
# CONTRACT:
#   - returns NON-ZERO if any move failed;
#   - discards the residual staging directory rather than retaining it;
#   - the caller MUST NOT drain _warp_changes on a non-zero return;
#   - the next sync regenerates the whole emission from those rows.
#
# Every failure used to be swallowed with `2>/dev/null || true`, the staging
# directory was deleted regardless, and the function returned success -- after
# which both callers drained _warp_changes on that false success. state.sql
# renames, the delta move fails, the tracker drains, and a merge-ours peer never
# learns the mutation from any artifact: the silent permanent data loss the delta
# emission exists to prevent, reintroduced one layer below where it was fixed.
#
# The first correction retained the unpublishable file and this header described
# that. Retention was not retry state: staging is PID-scoped (.staging-$$) and
# each emission clears only its own, so no later sync would ever look at the
# retained file again. The retry state is _warp_changes, which is why the caller
# keeping it pending -- not the staged bytes surviving -- is what makes a failed
# publication recoverable. See the body for why the discard is also required.
_wv_publish_staged_deltas() {
    local staging_dir="$1"
    [ -n "$staging_dir" ] && [ -d "$staging_dir" ] || return 0
    local delta_dir failed=0
    delta_dir="$(dirname "$staging_dir")"
    if ! mkdir -p "$delta_dir" 2>/dev/null; then
        echo "wv: cannot create $delta_dir to publish this cycle's delta" >&2
        return 1
    fi
    # The load receipt (wv-4dc121) survives a publish only when nothing but this
    # publish moved the catalog: the listing before it and the paths it moves.
    local _rcpt_before="" _rcpt_moved="" _rcpt_rel _rcpt_f
    if _wv_receipt_read "$WEAVE_DIR" "$WV_DB" >/dev/null 2>&1; then
        _rcpt_rel="${delta_dir#"$WEAVE_DIR/deltas/"}"
        if [ "$_rcpt_rel" != "$delta_dir" ] \
            && _rcpt_before=$(mktemp "$WV_HOT_ZONE/.receipt-before.XXXXXX" 2>/dev/null) \
            && _rcpt_moved=$(mktemp "$WV_HOT_ZONE/.receipt-moved.XXXXXX" 2>/dev/null) \
            && (set -o pipefail; wv_receipt_catalog_listing "$WEAVE_DIR" > "$_rcpt_before"); then
            for _rcpt_f in "$staging_dir"/*.sql; do
                [ -e "$_rcpt_f" ] && printf '%s/%s\n' "$_rcpt_rel" "${_rcpt_f##*/}"
            done > "$_rcpt_moved"
            for _rcpt_f in "$staging_dir"/v2/*.json; do
                [ -e "$_rcpt_f" ] && printf '%s/v2/%s\n' "$_rcpt_rel" "${_rcpt_f##*/}"
            done >> "$_rcpt_moved"
        else
            rm -f "$_rcpt_before" "$_rcpt_moved" 2>/dev/null
            _rcpt_before=""
            wv_receipt_clear
        fi
    fi
    # Each file this publish moves in is recorded as this database's own, so
    # the unloaded-delta fence (wv-287e89) counts only files from elsewhere.
    local staged _emit_rel="${delta_dir#"$WEAVE_DIR/"}"
    local -a _emitted=()
    for staged in "$staging_dir"/*.sql; do
        [ -e "$staged" ] || continue
        if mv "$staged" "$delta_dir/"; then
            _emitted+=("$_emit_rel/${staged##*/}")
        else
            echo "wv: failed to publish delta changeset $(basename "$staged")" >&2
            failed=1
        fi
    done
    if [ -d "$staging_dir/v2" ]; then
        local delta_v2_dir="$delta_dir/v2"
        if mkdir -p "$delta_v2_dir" 2>/dev/null; then
            local staged_op
            for staged_op in "$staging_dir/v2"/*.json; do
                [ -e "$staged_op" ] || continue
                if mv "$staged_op" "$delta_v2_dir/"; then
                    _emitted+=("$_emit_rel/v2/${staged_op##*/}")
                else
                    echo "wv: failed to publish Delta v2 sidecar $(basename "$staged_op")" >&2
                    failed=1
                fi
            done
        else
            echo "wv: cannot create $delta_v2_dir to publish this cycle's v2 sidecars" >&2
            failed=1
        fi
        find "$delta_v2_dir" -type d -empty -delete 2>/dev/null || true
    fi
    [ "${#_emitted[@]}" -eq 0 ] || wv_deltas_emitted "$WV_DB" "${_emitted[@]}"
    if [ "$failed" -ne 0 ]; then
        # DISCARD what could not be published. Retaining it looked like
        # preserving retry state and was not: staging is PID-scoped
        # (.staging-$$) and every emission clears only its own, so the next
        # sync -- a different process -- would never look at these files again.
        # They would sit under the deltas root forever, orphaned, and until the
        # frontier learned to skip them they also moved this machine's causal
        # identity digest with no graph change behind it.
        #
        # The retry state that matters is _warp_changes, which the caller keeps
        # pending precisely because this returned non-zero. The next sync
        # regenerates the whole changeset from those rows. A partially published
        # cycle therefore leaves a v1 changeset the next one re-emits under a
        # fresh filename; both replay, and the v2 CAS sidecars carry
        # deterministic operation ids, so the re-emission is a no-op where it
        # overlaps rather than a conflict.
        rm -rf "$staging_dir"
        [ -z "$_rcpt_before" ] || { wv_receipt_clear; rm -f "$_rcpt_before" "$_rcpt_moved"; }
        echo "wv: delta publication incomplete; this cycle's emission was discarded and will be regenerated by the next sync" >&2
        return 1
    fi
    rm -rf "$staging_dir"
    if [ -n "$_rcpt_before" ]; then
        wv_receipt_renew_after_publish "$WEAVE_DIR" "$WV_DB" "$_rcpt_before" "$_rcpt_moved"
        rm -f "$_rcpt_before" "$_rcpt_moved"
    fi
}

# _wv_discard_staged_deltas STAGING_DIR -- drop an emission whose acknowledgement
# never landed. _warp_changes is deliberately NOT drained on these paths, so the
# next sync regenerates the same changeset rather than losing it.
_wv_discard_staged_deltas() {
    local staging_dir="$1"
    [ -n "$staging_dir" ] && [ -d "$staging_dir" ] || return 0
    rm -rf "$staging_dir"
}

# ═══════════════════════════════════════════════════════════════════════════
# auto_sync — publish after every mutating command
# ═══════════════════════════════════════════════════════════════════════════

# Set WV_AUTO_SYNC=0 to disable (test isolation, scratch loads). There is no
# interval: WV_SYNC_INTERVAL used to skip a sync within 60 s of the last one,
# and the skipped change stayed unpublished with stale lineage until whatever
# published next, possibly a hook's reload inside an E5 window, moved the
# causal identity (wv-851fb4; owner ruling 2026-11-05: publish everywhere).
WV_AUTO_SYNC="${WV_AUTO_SYNC:-1}"
# Auto-checkpoint: WIP git commit after sync. Set WV_AUTO_CHECKPOINT=0 to disable.
WV_AUTO_CHECKPOINT="${WV_AUTO_CHECKPOINT:-1}"
# Checkpoint interval in seconds (default 600 = 10 min).
# Rate-limits git commits across auto_sync, explicit sync, and hook paths.
# Set to 0 for aggressive commits (original behavior).
WV_CHECKPOINT_INTERVAL="${WV_CHECKPOINT_INTERVAL:-600}"

# ═══════════════════════════════════════════════════════════════════════════
# Repository maintenance lock and its pending fence (wv-28ef47, docs/PROPOSAL-delta-retention.md Stage A).
#
# One lock file per working tree, in its git directory, so it is never
# tracked: <git-dir>/weave-maintenance/lock. Catalog maintenance
# (wv compact --pre-cutover) holds it exclusive from its first precondition
# check until its commit lands, and through --resume and --abort. Writers that
# publish into .weave/ hold it shared: the delta publish step of auto_sync,
# wv sync, and, in this repository, E5 capture-start (which takes the same
# lock with fcntl, sharing flock(2) semantics on Linux).
#
# The lock alone is not enough. A maintenance process that dies releases its
# lock but leaves a half-removed catalog. So maintenance writes a pending
# record (<git-dir>/weave-maintenance/pending.json) before its first removal
# and deletes it only once the commit or abort is complete; every shared
# taker refuses while that record exists. A writer therefore never publishes
# onto a partial catalog, whether maintenance is running or has crashed.
#
# The lock coordinates participating wv processes only. Raw git commands,
# older wv binaries and other worktrees do not take it; maintenance
# revalidates its pinned state before publishing instead, and external
# mutation during maintenance is unsupported.
#
# A process holds its shared lock until it exits: wv runs one command per
# process, and an explicit release would need a release on every return path.

# wv_maint_dir -- print <git-dir>/weave-maintenance for the project's working
# tree, or nothing when the project is not a git checkout (nothing to fence).
# WV_MAINT_DIR overrides it, so a suite that runs capture-start against this
# checkout registers its windows in scratch, not in the real git directory.
wv_maint_dir() {
    if [ -n "${WV_MAINT_DIR:-}" ]; then printf '%s\n' "$WV_MAINT_DIR"; return 0; fi
    local project="${WV_PROJECT_DIR:-}" gitdir
    [ -n "$project" ] || project="$(dirname "${WEAVE_DIR:-.weave}")"
    gitdir=$(git -C "$project" rev-parse --absolute-git-dir 2>/dev/null) || return 0
    [ -n "$gitdir" ] && printf '%s/weave-maintenance\n' "$gitdir"
}

# wv_maint_pending_refusal DIR WHO -- print the refusal for a pending
# maintenance transaction and return 1, or return 0 when none is pending.
wv_maint_pending_refusal() {
    local dir="$1" who="$2"
    [ -f "$dir/pending.json" ] || return 0
    echo "wv: $who refused: a catalog maintenance transaction is pending ($dir/pending.json)." >&2
    echo "  The delta catalog may be partly removed. Finish or undo it first:" >&2
    echo "    wv compact --pre-cutover --resume    or    wv compact --pre-cutover --abort" >&2
    return 1
}

# _wv_maint_lock_refusal WHO RC WAIT LOCK -- say why wv_lock_fd (RC) did not
# give WHO the maintenance lock: no mechanism (2) or a holder past WAIT.
_wv_maint_lock_refusal() {
    if [ "$2" -eq 2 ]; then
        echo "wv: $1 refused: the maintenance lock cannot be taken" >&2
    else
        echo "wv: $1 refused: catalog maintenance held the lock for over ${3}s ($4)" >&2
    fi
}

# wv_maint_shared_enter WHO -- take the maintenance lock shared for the rest of
# this process, then refuse when a maintenance transaction is pending. Waits
# up to WV_MAINT_LOCK_WAIT seconds (default 600) for a running maintenance to
# finish, then fails: a writer that cannot be ordered after maintenance must
# not publish.
wv_maint_shared_enter() {
    local who="${1:-writer}" dir lock wait="${WV_MAINT_LOCK_WAIT:-600}"
    dir=$(wv_maint_dir)
    [ -n "$dir" ] || return 0
    lock="$dir/lock"
    # Descendants of the maintenance process (its scratch loads) run under the
    # exclusive hold it already took; re-taking it would deadlock on itself.
    [ "${WV_MAINT_HOLDER:-}" = "$lock" ] && return 0
    if [ -z "${_WV_MAINT_SHARED_FD:-}" ] || [ "${_WV_MAINT_SHARED_LOCK:-}" != "$lock" ]; then
        (umask 077 && mkdir -p "$dir") || return 1
        local fd lrc=0
        exec {fd}>>"$lock" || return 1
        # wv_lock_fd: flock(1), else python3 fcntl (wv-7faa60); rc 2 has said why.
        wv_lock_fd "$fd" -s "$wait" || lrc=$?
        if [ "$lrc" -ne 0 ]; then
            exec {fd}>&-
            _wv_maint_lock_refusal "$who" "$lrc" "$wait" "$lock"
            return 1
        fi
        _WV_MAINT_SHARED_FD=$fd
        _WV_MAINT_SHARED_LOCK=$lock
    fi
    wv_maint_pending_refusal "$dir" "$who"
}

# Floor-guard: block a sync that would shrink state.sql drastically. This is the
# data-loss prevention beyond the empty (0-node) check. The 2026-06-06 sandbox
# incident dumped a partial 69-node DB over a committed 306-node state.sql: tmpfs
# /dev/shm was wiped on session restart, the reload was incomplete, and the
# auto-checkpoint then persisted the partial over the committed truth. The empty
# guard passed (69 != 0), so ~237 nodes were lost. Refuse when the new dump has
# fewer than WV_SYNC_FLOOR_RATIO (default 0.70) of the committed node count.
# Bypass with --force, WV_FORCE_SYNC=1, or WV_SYNC_FLOOR_RATIO=0.
_sync_floor_guard_ok() {
    local new_sql="$1" force="${2:-false}"
    # Every bypass still judges the shrink, so an override that let a large
    # shrink through is recorded rather than indistinguishable from no shrink.
    local bypass=""
    [ "$force" = true ] && bypass="--force"
    [ -z "$bypass" ] && [ "${WV_FORCE_SYNC:-0}" = "1" ] && bypass="WV_FORCE_SYNC=1"
    local ratio="${WV_SYNC_FLOOR_RATIO:-0.70}"
    case "$ratio" in 0|0.0|0.00)
        [ -z "$bypass" ] && bypass="WV_SYNC_FLOOR_RATIO=0"
        ratio=0.70 ;;  # judged against the floor the knob switched off
    esac
    local existing="$WEAVE_DIR/state.sql"
    if [ ! -f "$existing" ]; then
        [ "${_WV_ATTEMPT_OPERATION:-sync}" != "sync" ] || wv_policy_verdict sync_shrink_floor allow no "" "no committed state to shrink"
        return 0
    fi
    local old_n new_n floor
    old_n=$(grep -c '^INSERT INTO nodes' "$existing" 2>/dev/null || true)
    new_n=$(grep -c '^INSERT INTO nodes' "$new_sql" 2>/dev/null || true)
    old_n=${old_n:-0}
    new_n=${new_n:-0}
    if [ "$old_n" -le 0 ]; then
        [ "${_WV_ATTEMPT_OPERATION:-sync}" != "sync" ] || wv_policy_verdict sync_shrink_floor allow no "" "the committed state holds no nodes"
        return 0
    fi
    floor=$(awk -v o="$old_n" -v r="$ratio" 'BEGIN{printf "%d", o*r}')
    if [ "$new_n" -lt "$floor" ] && [ -n "$bypass" ]; then
        [ "${_WV_ATTEMPT_OPERATION:-sync}" != "sync" ] || wv_policy_verdict sync_shrink_floor allow yes "$bypass" \
            "synced a dump of $new_n nodes over $old_n committed"
        return 0
    fi
    if [ "$new_n" -lt "$floor" ]; then
        [ "${_WV_ATTEMPT_OPERATION:-sync}" != "sync" ] || wv_policy_verdict sync_shrink_floor deny yes "" \
            "a dump of $new_n nodes would overwrite $old_n committed"
        echo -e "${RED}✗ Sync BLOCKED (floor-guard): dump has ${new_n} nodes vs ${old_n} committed in state.sql (< ${ratio}x).${NC}" >&2
        echo -e "${YELLOW}  Refusing to overwrite .weave/state.sql — likely a wiped/partial tmpfs DB (sandbox restart).${NC}" >&2
        echo -e "${YELLOW}  Recover: run 'wv load' to rehydrate from state.sql, or restore .weave from git.${NC}" >&2
        echo -e "${YELLOW}  Intentional shrink (e.g. prune)? Override: WV_FORCE_SYNC=1 wv sync  (or 'wv sync --force').${NC}" >&2
        return 1
    fi
    # At any size (wv-e4f7dc): a committed node dropped without a tombstone,
    # or a committed close reverted by an older row, is a database behind the
    # committed graph. The ratio above sees neither; a stale zone exported 3
    # nodes over 3 with one swapped out and one close undone.
    local regress rrc=0 reason detail
    regress=$(wv_export_regressions "$existing" "$new_sql") || rrc=$?
    if [ "$rrc" -ne 0 ]; then
        if [ "$rrc" -eq 1 ]; then
            reason=$(printf '%s\n' "$regress" | cut -f1 | LC_ALL=C sort -u | paste -sd, -)
            detail="the dump loses $(printf '%s\n' "$regress" | grep -c .) committed row(s): $reason"
        else
            reason=check_failed
            detail="the dump could not be compared with the committed state"
        fi
        if [ -n "$bypass" ]; then
            [ "${_WV_ATTEMPT_OPERATION:-sync}" != "sync" ] || wv_policy_verdict sync_shrink_floor allow yes "$bypass" \
                "$detail" "{\"reason\":\"${reason//,/+}\"}"
            return 0
        fi
        [ "${_WV_ATTEMPT_OPERATION:-sync}" != "sync" ] || wv_policy_verdict sync_shrink_floor deny yes "" \
            "$detail" "{\"reason\":\"${reason//,/+}\"}"
        {
            echo -e "${RED}✗ Sync BLOCKED (content guard): $detail (wv-e4f7dc).${NC}"
            sed -n '1,5s/^/    /p' <<< "$regress"
            echo -e "${YELLOW}  The database is behind the committed graph. Recover: run 'wv load', then sync.${NC}"
            echo -e "${YELLOW}  Intentional? Override: WV_FORCE_SYNC=1 wv sync  (or 'wv sync --force').${NC}"
        } >&2
        return 1
    fi
    [ "${_WV_ATTEMPT_OPERATION:-sync}" != "sync" ] || wv_policy_verdict sync_shrink_floor allow no "" "the dump keeps at least the floor of the committed nodes"
    return 0
}

# _wv_db_foreign_to_weave_dir — true when WV_DB is overridden but WEAVE_DIR was
# not chosen with it, so WEAVE_DIR is the working directory's repository and the
# DB is some other graph. An override paired with an explicit WEAVE_DIR (a test
# graph and its own .weave/) is consistent (wv-7ab3cd).
_wv_db_foreign_to_weave_dir() { # predicate
    [ -n "${WV_DB_CUSTOM:-}" ] && [ -z "${WEAVE_DIR_CUSTOM:-}" ]
}

# _wv_fence_explain WHAT MISSING — the writer fence's message (wv-aac412):
# what happened, the compaction records this database was not loaded under,
# and the recovery, which wv load performs (auto_sync's fenced path publishes
# unsynced changes as deltas before the reload replays them).
_wv_fence_explain() {
    {
        echo -e "${YELLOW}⚠${NC}  wv: $1: this database was loaded before a compaction in ${WEAVE_DIR:-.weave}/compaction/:"
        printf '%s\n' "$2" | sed 's/^/      /'
        echo "    Writing state.sql from it would drop changes whose deleted delta files it never read."
        echo "    Recover with 'wv load': it publishes this database's unsynced changes as deltas,"
        echo "    then reloads the current state.sql and replays them."
    } >&2
}

# _redump_state_after_removal <removed-node-count> — re-dump state.sql after
# wv delete / wv prune removed nodes from the live DB, so wv load cannot
# resurrect them (wv-0d5e07). Two cases must not reach the file (wv-5d5ef2):
# a DB foreign to WEAVE_DIR (the MCP test teardown deleted from a 5-node
# throwaway DB and replaced a 1698-node state.sql), and a dump missing more
# nodes than the removal took, which is a stale or partial DB, not the result
# of the removal. The allowed shrink is the removal itself, so no ratio
# applies. Returns 0 when state.sql was rewritten or deliberately left.
_redump_state_after_removal() {
    local removed="${1:-0}"
    _wv_db_foreign_to_weave_dir && return 0
    [ -d "$WEAVE_DIR" ] || return 0
    wv_state_writer_fence "state.sql kept" || return 1
    local tmp_sql
    tmp_sql=$(mktemp "$WEAVE_DIR/.state.sql.XXXXXX") || return 1
    if ! dump_state_sql "$WV_DB" "$tmp_sql" || [ ! -s "$tmp_sql" ]; then
        rm -f "$tmp_sql"
        return 1
    fi
    if [ -f "$WEAVE_DIR/state.sql" ]; then
        local old_n new_n
        old_n=$(grep -c '^INSERT INTO nodes' "$WEAVE_DIR/state.sql" 2>/dev/null || true)
        new_n=$(grep -c '^INSERT INTO nodes' "$tmp_sql" 2>/dev/null || true)
        if [ "${new_n:-0}" -lt $(( ${old_n:-0} - removed )) ]; then
            rm -f "$tmp_sql"
            echo -e "${YELLOW}⚠ state.sql kept: the DB dump has ${new_n:-0} nodes, but ${old_n:-0} committed minus ${removed} removed is $(( ${old_n:-0} - removed )).${NC}" >&2
            echo -e "${YELLOW}  The DB is missing nodes this removal did not take; run 'wv load' or restore .weave/ from git.${NC}" >&2
            return 1
        fi
    fi
    mv "$tmp_sql" "$WEAVE_DIR/state.sql"
}

_should_persist_weave_state() {
    # Keep existing initialized repos durable, but do not materialize .weave/
    # for empty hot-zone-only sessions in non-initialized directories.
    if [ -d "$WEAVE_DIR" ]; then
        return 0
    fi

    local node_count edge_count
    node_count=$(sqlite3 -cmd ".timeout 5000" "$WV_DB" "SELECT COUNT(*) FROM nodes WHERE $(wv_kind_sql) IS NOT 'session_history';" 2>/dev/null || echo "0")
    edge_count=$(sqlite3 -cmd ".timeout 5000" "$WV_DB" "SELECT COUNT(*) FROM edges;" 2>/dev/null || echo "0")

    [ "$node_count" -gt 0 ] || [ "$edge_count" -gt 0 ]
}

# _publish_weave_bundle WEAVE_DIR TMP_NODES TMP_EDGES TMP_SQL
#
# Publishes the three portable graph artifacts (nodes.jsonl, edges.jsonl,
# state.sql) as a group instead of three independent renames. Both callers
# (auto_sync and _sync_gh's re-dump) previously did `mv nodes && mv edges &&
# mv sql`, each individually checked -- but a failure partway through still
# left whichever renames had ALREADY succeeded in place: nodes.jsonl or
# edges.jsonl reflecting the new snapshot while state.sql (or each other)
# still held the old one. The caller correctly treats that as a failure and
# retries, but the torn bundle sits on disk in the meantime, where a
# concurrent `git add .weave/` (a different agent's checkpoint, a stray
# script) can commit it exactly as torn.
#
# Backs up whatever currently exists at each target first (or records that it
# didn't exist), attempts all three renames, and on any failure restores
# every target to its pre-call state -- removing a target this call newly
# created, or restoring the backup for one it overwrote. A backup that cannot
# even be taken refuses the whole publish up front rather than risk a torn
# result. Every input tmp path is consumed (renamed away) or removed by this
# function; callers must not rm them themselves afterward, on success OR
# failure.
_publish_weave_bundle() {
    local weave_dir="$1" tmp_nodes="$2" tmp_edges="$3" tmp_sql="$4"
    local -a target_names=("nodes.jsonl" "edges.jsonl" "state.sql")
    local -a tmps=("$tmp_nodes" "$tmp_edges" "$tmp_sql")
    local -a backups=("" "" "")
    local i target backup

    for i in 0 1 2; do
        target="$weave_dir/${target_names[$i]}"
        if [ -f "$target" ]; then
            backup="${target}.bak.$$"
            if ! cp -p "$target" "$backup" 2>/dev/null; then
                local j
                for j in 0 1 2; do
                    [ -n "${backups[$j]}" ] && rm -f "${backups[$j]}"
                done
                rm -f "$tmp_nodes" "$tmp_edges" "$tmp_sql"
                return 1
            fi
            backups[$i]="$backup"
        fi
    done

    local failed=false
    for i in 0 1 2; do
        target="$weave_dir/${target_names[$i]}"
        if ! mv "${tmps[$i]}" "$target"; then
            failed=true
            break
        fi
    done

    if [ "$failed" = true ]; then
        for i in 0 1 2; do
            target="$weave_dir/${target_names[$i]}"
            if [ -n "${backups[$i]}" ]; then
                mv -f "${backups[$i]}" "$target" 2>/dev/null || true
            else
                rm -f "$target" 2>/dev/null || true
            fi
        done
        rm -f "$tmp_nodes" "$tmp_edges" "$tmp_sql" 2>/dev/null || true
        return 1
    fi

    for i in 0 1 2; do
        [ -n "${backups[$i]}" ] && rm -f "${backups[$i]}"
    done
    return 0
}

# _wv_dump_bundle — rewrite the tracked bundle (state.sql, nodes.jsonl,
# edges.jsonl) from one point-in-time snapshot of the live database.
#
# Since wv-8595fb a graph write publishes only its delta; this runs for
# wv sync, a checkpoint and a load (auto_sync --bundle), so a write leaves no
# tracked file dirty and a branch switch is not refused over graph state.
# Returns 0 when the bundle was rewritten, 2 when state.sql was already
# byte-identical (nothing written), 1 on any failure, the floor guard
# included, with every target left as it was.
#
# $WV_HOT_ZONE/.bundle_behind marks a hot zone whose deltas-only writes the
# bundle does not hold yet; every full dump clears it. With nothing pending,
# --bundle dumps only while it is set: otherwise state.sql already matches
# this hot zone's writes, and a dump would overwrite a snapshot that came
# from elsewhere (a pull, a checkout) with no change of ours to add.
_wv_dump_bundle() {
    mkdir -p "$WEAVE_DIR"
    local tmp_sql tmp_nodes tmp_edges
    tmp_sql=$(mktemp "$WEAVE_DIR/.state.sql.XXXXXX") || return 1
    tmp_nodes=$(mktemp "$WEAVE_DIR/.nodes.jsonl.XXXXXX") || { rm -f "$tmp_sql"; return 1; }
    tmp_edges=$(mktemp "$WEAVE_DIR/.edges.jsonl.XXXXXX") || { rm -f "$tmp_sql" "$tmp_nodes"; return 1; }

    # Point-in-time snapshot (round 4 finding 5): state.sql and both JSONL
    # projections are all derived from this ONE static backup copy, not
    # three separate live connections that could each observe a different
    # moment. See _wv_snapshot_db's header for the full mechanism.
    local _snap_db
    if ! _snap_db=$(_wv_snapshot_db "$WV_DB" "$WEAVE_DIR"); then
        rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges"
        echo "wv: failed to snapshot database for export" >&2
        return 1
    fi

    if ! dump_state_sql "$_snap_db" "$tmp_sql" || [ ! -s "$tmp_sql" ]; then
        rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges"; db_remove_file "$_snap_db"
        echo "wv: failed to generate portable state snapshot" >&2
        return 1
    fi

    # Floor-guard: never let an auto-checkpoint persist a drastically smaller graph
    # over committed truth (the 2026-06-06 sandbox data-loss path). Skip the dump,
    # keep deltas + _warp_changes pending, leave state.sql intact. Loud on stderr.
    if ! _sync_floor_guard_ok "$tmp_sql"; then
        rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges"; db_remove_file "$_snap_db"
        return 1
    fi

    # Second-level no-op guard: triggers can fire on no-net-change operations
    # (e.g. UPDATE that writes the same value). cmp catches these by comparing
    # the dump output directly — if state.sql is byte-identical, skip the jsonl
    # regeneration and checkpoint entirely.
    if [ -f "$WEAVE_DIR/state.sql" ] && cmp -s "$tmp_sql" "$WEAVE_DIR/state.sql"; then
        rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges"; db_remove_file "$_snap_db"
        rm -f "$WV_HOT_ZONE/.bundle_behind"
        return 2
    fi

    if ! _wv_query_json_snapshot "$_snap_db" "SELECT * FROM nodes;" | jq -c '.[]' > "$tmp_nodes" \
        || ! _wv_query_json_snapshot "$_snap_db" "SELECT * FROM edges;" | jq -c '.[]' > "$tmp_edges"; then
        rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges"; db_remove_file "$_snap_db"
        echo "wv: failed to generate portable JSONL projections" >&2
        return 1
    fi
    db_remove_file "$_snap_db"

    # Publish all three artifacts as a group (_publish_weave_bundle): a
    # partial failure previously left whichever renames had already
    # succeeded in place -- a torn bundle a concurrent `git add .weave/`
    # could commit -- even though _warp_changes correctly stayed pending for
    # a later sync to regenerate everything.
    if ! _publish_weave_bundle "$WEAVE_DIR" "$tmp_nodes" "$tmp_edges" "$tmp_sql"; then
        echo "wv: failed to publish portable graph artifacts" >&2
        return 1
    fi
    rm -f "$WV_HOT_ZONE/.bundle_behind"
    return 0
}

auto_sync() {
    # --force is still accepted from older callers; with no throttle it changes
    # nothing (wv-851fb4).
    #
    # A write publishes only its delta (wv-8595fb, owner ruling 2026-11-13):
    # the tracked bundle (state.sql, nodes.jsonl, edges.jsonl) is left alone,
    # so a write dirties no tracked file and a branch switch is not refused.
    # The delta is the durable record: a load replays it over state.sql, the
    # same recovery the writer fence below relies on. --bundle also rewrites
    # the bundle from the live database, and runs even with nothing pending;
    # wv load's pre-flight and the checkpoint pass it (wv sync dumps itself).
    local _bundle=false _arg
    for _arg in "$@"; do
        [ "$_arg" = "--bundle" ] && _bundle=true
    done
    # A graph with no state.sql yet gets its first bundle from its first write,
    # so a new repository's first commit carries the base its deltas patch.
    [ -f "$WEAVE_DIR/state.sql" ] || _bundle=true

    # Disabled by env var
    [ "$WV_AUTO_SYNC" = "0" ] && return 0

    # Skip during journal-protected operations (ship/sync/delete manage their own sync)
    [ -n "${_WV_IN_JOURNAL:-}" ] && return 0

    # Skip for custom DB paths (test isolation)
    [ -n "$WV_DB_CUSTOM" ] && return 0

    # The stamp records when this hot zone last published; nothing gates on it.
    local stamp_file="$WV_HOT_ZONE/.last_sync"
    local now agent_id
    now=$(date +%s)
    agent_id="$(resolve_agent_id)"

    # O(1) change detection: if _warp_changes is empty, nothing happened since
    # the last sync — skip the dump entirely. No I/O, no git noise. --bundle
    # still refreshes the bundle: earlier writes reached only deltas.
    if ! wv_delta_has_changes "$WV_DB"; then
        [ "$_bundle" = true ] || return 0
        [ -f "$WV_HOT_ZONE/.bundle_behind" ] || return 0
        _should_persist_weave_state || return 0
        wv_maint_shared_enter "the bundle refresh" || return 1
        wv_state_writer_fence "state.sql not written" || return 0
        local _only_rc=0
        _wv_dump_bundle || _only_rc=$?
        [ "$_only_rc" -ne 1 ] || return 1
        return 0
    fi

    # A pre-check watermark for the two branches below that never touch the
    # live nodes/edges tables (the persist-skip path just drains a tracker
    # table) -- safe to capture with a plain, unlocked SELECT since nothing
    # downstream of it derives values from live tables. The MAIN path below
    # gets its authoritative watermark from wv_delta_compact_batch itself
    # (round 4 finding 2), not this one.
    local _precheck_watermark
    _precheck_watermark=$(sqlite3 -cmd ".timeout 5000" "$WV_DB" "SELECT COALESCE(MAX(id),0) FROM _warp_changes;" 2>/dev/null || echo 0)
    case "$_precheck_watermark" in *[!0-9]*) _precheck_watermark=0 ;; esac

    if ! _should_persist_weave_state; then
        # A drain failure means _warp_changes still holds these rows -- stamping
        # success anyway would suppress the retry that clears them (deep-review
        # finding: reset failures were not checked before success reporting).
        wv_delta_reset "$WV_DB" "$_precheck_watermark" || return 1
        echo "$now" > "$stamp_file"
        return 0
    fi

    # Compact the pending batch and emit the v1 changeset + v2 sidecars.
    # _wv_emit_deltas self-captures the cycle's watermark under
    # wv_delta_compact_batch's own write lock (round 4 finding 2) and prints
    # it; every step downstream (the dump, the final reset) uses THIS value,
    # not the pre-check one above.
    local _sync_emitted _sync_watermark _sync_staging
    # Publishing into .weave/ waits for catalog maintenance and refuses while
    # one is pending (wv-28ef47); the tracker keeps the rows for the next sync.
    wv_maint_shared_enter "the auto-sync publish" || return 1
    if ! _sync_emitted=$(_wv_emit_deltas "$WV_DB" "$WEAVE_DIR" "$agent_id"); then
        return 1
    fi
    _sync_watermark=$(printf '%s\n' "$_sync_emitted" | sed -n '1p')
    _sync_staging=$(printf '%s\n' "$_sync_emitted" | sed -n '2p')

    # Writer fence (wv-aac412, wv-287e89): a database loaded before a
    # compaction in the tree, or one missing deltas that came from elsewhere,
    # must not write state.sql. Its own changes are still real, so they publish
    # as deltas only, which any load (cmd_load's pre-flight calls this very
    # function) replays over the newer state.sql: the documented recovery.
    if ! wv_state_writer_fence "state.sql not written; this change is published as a delta only"; then
        if ! _wv_publish_staged_deltas "$_sync_staging"; then
            echo "wv: delta publication failed; change tracker left pending for the next sync" >&2
            return 1
        fi
        wv_delta_reset "$WV_DB" "$_sync_watermark" || return 1
        echo "$now" > "$stamp_file"
        [ -n "${_WV_IN_CHECKPOINT:-}" ] || auto_checkpoint "$now"
        return 0
    fi

    # A plain write stops here: its delta is published and the bundle waits
    # for wv sync, a checkpoint or a load (wv-8595fb).
    if [ "$_bundle" != true ]; then
        if ! _wv_publish_staged_deltas "$_sync_staging"; then
            echo "wv: delta publication failed; change tracker left pending for the next sync" >&2
            return 1
        fi
        wv_delta_reset "$WV_DB" "$_sync_watermark" || return 1
        : > "$WV_HOT_ZONE/.bundle_behind"
        echo "$now" > "$stamp_file"
        [ -n "${_WV_IN_CHECKPOINT:-}" ] || auto_checkpoint "$now"
        return 0
    fi

    # Full dump to state.sql — kept as the authoritative snapshot and audit trail.
    # Deltas complement the dump; they are not a replacement. state.sql is what
    # cmd_load uses to reconstruct the DB from scratch; deltas patch it forward.
    local _dump_rc=0
    _wv_dump_bundle || _dump_rc=$?
    if [ "$_dump_rc" -eq 1 ]; then
        _wv_discard_staged_deltas "$_sync_staging"
        return 1
    fi
    if [ "$_dump_rc" -eq 2 ]; then
        # The state.sql already on disk is byte-identical to the one this cycle
        # would have published, so the acknowledgement this emission gates on is
        # already satisfied and the staged changeset publishes normally. A
        # failed publication must not drain the tracker: the rows it describes
        # are the only remaining record of the mutation for a merge-ours peer.
        if ! _wv_publish_staged_deltas "$_sync_staging"; then
            echo "wv: delta publication failed; change tracker left pending for the next sync" >&2
            return 1
        fi
        wv_delta_reset "$WV_DB" "$_sync_watermark" || return 1
        echo "$now" > "$stamp_file"
        return 0
    fi

    # The acknowledgement landed; only now does the emission become durable and
    # git-visible. _warp_changes is still pending, so a crash inside this rename
    # loop costs a redundant re-emission next cycle, never the mutation -- but
    # only because the drain below is skipped when publication fails. Draining
    # on a swallowed failure is how the mutation would be lost for every
    # merge-ours peer.
    if ! _wv_publish_staged_deltas "$_sync_staging"; then
        [ -n "${_WV_IN_CHECKPOINT:-}" ] || auto_checkpoint "$now"
        echo "wv: delta publication failed; change tracker left pending for the next sync" >&2
        return 1
    fi

    # Reset change tracking after successful persist. Bounded to this cycle's
    # watermark: a row a concurrent writer added after dump_state_sql's
    # snapshot was taken stays pending for the next cycle instead of being
    # erased with nothing to show it ever existed.
    #
    # A reset failure (deep-review finding) leaves these already-published
    # rows sitting in _warp_changes: harmless in itself (the next cycle just
    # re-emits a redundant, CAS-guarded delta for them), but stamping success
    # here would suppress the retry that clears them, since the throttle
    # reads this stamp to decide whether a later cycle even attempts one. The
    # artifacts just published are correct regardless, so still checkpoint
    # them -- only the stamp and this cycle's own success are withheld.
    if ! wv_delta_reset "$WV_DB" "$_sync_watermark"; then
        [ -n "${_WV_IN_CHECKPOINT:-}" ] || auto_checkpoint "$now"
        return 1
    fi

    # No compaction here: deltas are removed only by wv compact --pre-cutover,
    # which proves each one durable in the committed state first (wv-00a3ba).

    echo "$now" > "$stamp_file"

    # Auto-checkpoint: WIP git commit (throttled separately)
    [ -n "${_WV_IN_CHECKPOINT:-}" ] || auto_checkpoint "$now"
}

# auto_sync_or_warn — opportunistic persist that never hides its own failure.
#
# The call sites that trail a mutating command used to spell this
# `auto_sync 2>/dev/null || true`, which discarded BOTH auto_sync's stderr
# diagnostics and its exit status. A write that never reached state.sql then
# looked exactly like one that did, which is how the consumer loss report
# (wv-87ac0f) stayed invisible until the graph was reloaded elsewhere.
#
# These sites stay non-fatal on purpose: the mutation itself already succeeded
# in the hot-zone DB, so aborting here would report failure for work that was
# in fact done. The contract is warn, do not abort. Durability-critical sites
# spell `if ! auto_sync --force` directly and return non-zero instead.
#
# tests/test-autosync-visibility.sh pins both forms as the only permitted ones.
auto_sync_or_warn() {
    auto_sync "$@" && return 0
    echo -e "${YELLOW}⚠${NC}  wv: the change is in the hot-zone database but was NOT published to ${WEAVE_DIR:-.weave}/ — run 'wv sync' before relying on it" >&2
    return 0
}

# persist_or_refuse — durability gate a command runs BEFORE reporting success.
#
# auto_sync_or_warn keeps a failure visible, but a warning printed under a
# "✓ Closed" line still reads as success, and the line is what an agent parses.
# A command whose persistence failed must not announce the mutation at all: the
# node reads done here and unchanged in every other clone, which is precisely
# the divergence the consumer loss report (wv-87ac0f) described.
#
# Callers place this after their last mutation and before their first success
# line, and return its status. Returning non-zero deliberately skips whatever
# the caller does next — for wv done that includes closing the GitHub issue,
# which must not happen for a closure that is about to vanish.
#
# A skipped sync is not a failure: auto_sync returns 0 from five deliberate skip
# paths (disabled, journal-protected, custom DB, throttled, no changes). This
# gate reports what auto_sync reports and claims nothing further; proving that
# bytes reached state.sql is a stronger check and belongs to the caller that
# needs it (see cmd_commit_refs, which compares the snapshot digest).
persist_or_refuse() {
    local what="$1"; shift
    auto_sync "$@" && return 0
    {
        echo ""
        echo -e "${RED}✗ NOT PERSISTED${NC} — $what changed in the hot-zone database only."
        echo "  Nothing reached ${WEAVE_DIR:-.weave}/, so this reads as unchanged in"
        echo "  every other clone and after the next 'wv load'. Resolve the error above and"
        echo "  run 'wv sync'; the change is not lost until the hot zone is reset."
    } >&2
    # The change is real but not durable: the catalog's durability_pending.
    wv_call_reason durability_pending
    return 1
}

# ═══════════════════════════════════════════════════════════════════════════
# auto_checkpoint — WIP git commit to prevent session data loss
# ═══════════════════════════════════════════════════════════════════════════
# Commits ONLY .weave/ state files to preserve graph state without
# swallowing code changes that belong in intentional feature commits.
# Set WV_CHECKPOINT_ALL=1 to restore old behavior (stage everything).
# Throttled independently from sync (default 5 min).

auto_checkpoint() {
    wv_auto_commit_enabled "$(git rev-parse --show-toplevel 2>/dev/null || echo .)" || return 0

    local now="${1:-$(date +%s)}"
    local cp_stamp="$WV_HOT_ZONE/.last_checkpoint"

    # Throttle: checkpoint at most once per WV_CHECKPOINT_INTERVAL.
    # Primary: stamp file (fast, O(1)). Fallback: git log (survives reboot/new session).
    if [ -f "$cp_stamp" ]; then
        local last_cp
        last_cp=$(cat "$cp_stamp" 2>/dev/null || echo "0")
        if [ $(( now - last_cp )) -lt "$WV_CHECKPOINT_INTERVAL" ]; then
            return 0
        fi
    else
        # No stamp file (first call in session / after reboot) — check git history
        local last_git_cp
        last_git_cp=$(git log -1 --format=%ct --grep='auto-checkpoint\|pre-compact checkpoint\|sync state' 2>/dev/null || echo 0)
        if [ $(( now - last_git_cp )) -lt "$WV_CHECKPOINT_INTERVAL" ]; then
            # Recent checkpoint in git — seed stamp and skip
            echo "$last_git_cp" > "$cp_stamp"
            return 0
        fi
    fi

    # Must be in a git repo
    local git_root
    git_root=$(git rev-parse --show-toplevel 2>/dev/null || echo "")
    [ -z "$git_root" ] && return 0

    # Write stamp BEFORE commit to prevent re-entry
    echo "$now" > "$cp_stamp"

    # Hijack guard — must run BEFORE the pull below. `git pull --autostash`
    # stashes the caller's staged files and pops them back UNSTAGED, which would
    # defeat a post-pull guard and let the checkpoint churn an in-progress manual
    # commit. So bail out here, before any index-touching op, when the caller has
    # pre-staged anything outside graph state -- .weave/ configuration included
    # (wv-2e6341). Escape hatch: WV_CHECKPOINT_ALL=1.
    if [ "${WV_CHECKPOINT_ALL:-0}" != "1" ]; then
        local _git_root_guard prestaged
        _git_root_guard=$(git rev-parse --show-toplevel 2>/dev/null || echo "")
        if [ -n "$_git_root_guard" ]; then
            prestaged=$(wv_staged_non_graph_state "$_git_root_guard") \
                || prestaged="(the staged files could not be listed)"
            if [ -n "$prestaged" ]; then
                {
                    echo "wv: auto-checkpoint skipped — files outside graph state already staged by caller:"
                    echo "$prestaged" | sed 's/^/  /'
                    echo "wv: finish your commit first, or set WV_CHECKPOINT_ALL=1 to override."
                } >&2
                return 0
            fi
        fi
    fi

    # Bring in remote changes first, fast-forward only (wv-2f32a7). A checkpoint
    # never rewrites history: it used to 'pull --rebase', which on 2026-11-09
    # silently rebased 8 unpushed commits and flattened a deliberate merge, and
    # under a rebase the .weave/ merge drivers swap sides ('ours' is upstream).
    # A branch behind its upstream is fast-forwarded (--autostash carries our
    # dirty .weave/ files); one that has diverged is left alone with a warning,
    # for its owner to reconcile. The retries cover a fetch that fails on the
    # network, not a divergence, which retrying cannot change.
    # Set WV_CHECKPOINT_PULL=0 to disable pull entirely (for team repos).
    # Unstaged edits outside graph state skip the pull: --autostash would
    # stash and re-apply someone else's in-progress files (wv-fbbdff).
    local _cp_unstaged=""
    if [ "${WV_CHECKPOINT_PULL:-1}" = "1" ]; then
        _cp_unstaged=$(wv_unstaged_non_graph_state "$git_root") \
            || _cp_unstaged="(the working tree could not be listed)"
        [ -n "$_cp_unstaged" ] && \
            echo "wv: auto-checkpoint pull skipped -- unstaged edits outside graph state would be autostashed" >&2
    fi
    # A gate running in another worktree of this repository (wv-8abb6a): the
    # fetch rewrites the shared refs/remotes/* its push may be judged against,
    # so this checkpoint commits locally and leaves the fetch and fast-forward
    # for the next one. Its own worktree's gate already stopped the whole
    # checkpoint in wv_auto_commit_enabled.
    if [ "${WV_CHECKPOINT_PULL:-1}" = "1" ] && [ -z "$_cp_unstaged" ] \
        && declare -F wv_gate_hold_foreign_status >/dev/null \
        && [ -n "$(wv_gate_hold_foreign_status "$git_root")" ]; then
        _cp_unstaged="(a gate holds another worktree)"
        echo "wv: auto-checkpoint pull skipped -- a commit or push gate is running in another worktree" >&2
    fi
    if [ "${WV_CHECKPOINT_PULL:-1}" = "1" ] && [ -z "$_cp_unstaged" ]; then
        # Only attempt pull if a remote is configured (avoids backoff in test envs)
        if git -C "$git_root" rev-parse --verify '@{u}' >/dev/null 2>&1; then
            local attempt _cp_ahead _cp_behind
            for attempt in 1 2 3 4 5; do
                git -C "$git_root" fetch --quiet >/dev/null 2>&1 && break
                # Exponential backoff with jitter for contention
                [ "$attempt" -lt 5 ] && sleep $(( (2 ** attempt) + RANDOM % 3 ))
            done
            _cp_ahead=$(git -C "$git_root" rev-list --count '@{u}..HEAD' 2>/dev/null) || _cp_ahead=""
            _cp_behind=$(git -C "$git_root" rev-list --count 'HEAD..@{u}' 2>/dev/null) || _cp_behind=""
            if [ -z "$_cp_ahead" ] || [ -z "$_cp_behind" ]; then
                echo "wv: auto-checkpoint could not compare this branch with its upstream; no pull" >&2
            elif [ "$_cp_behind" -gt 0 ] && [ "$_cp_ahead" -gt 0 ]; then
                echo "wv: auto-checkpoint left history alone: this branch and its upstream have diverged ($_cp_ahead local, $_cp_behind remote commit(s)); reconcile them yourself" >&2
            elif [ "$_cp_behind" -gt 0 ]; then
                git -C "$git_root" merge --ff-only --autostash --quiet '@{u}' >/dev/null 2>&1 \
                    || echo "wv: auto-checkpoint could not fast-forward to its upstream; no pull" >&2
            fi
        fi
    fi

    # A write published only its delta (wv-8595fb); the commit this checkpoint
    # makes carries a fresh bundle. At origin the guard below makes no commit,
    # so the bundle is left as it is and no tracked file turns dirty. A failed
    # refresh still commits the deltas, which a load replays.
    local _cpb_branch _cpb_local _cpb_remote
    _cpb_branch=$(git -C "$git_root" branch --show-current 2>/dev/null || echo "main")
    _cpb_local=$(git -C "$git_root" rev-parse HEAD 2>/dev/null || echo "")
    _cpb_remote=$(git -C "$git_root" rev-parse "origin/$_cpb_branch" 2>/dev/null || echo "none")
    if [ "$_cpb_local" != "$_cpb_remote" ] || [ "$_cpb_remote" = "none" ]; then
        # Dynamic scope: auto_sync sees it and does not checkpoint again.
        local _WV_IN_CHECKPOINT=1
        if ! auto_sync --bundle; then
            echo "wv: auto-checkpoint could not refresh the graph bundle; committing the deltas alone" >&2
        fi
        unset _WV_IN_CHECKPOINT
    fi

    if [ "${WV_CHECKPOINT_ALL:-0}" = "1" ]; then
        # Legacy mode: stage everything (breaks intentional commits)
        git -C "$git_root" add -A >/dev/null 2>&1 || return 0
    else
        # Safe mode: only stage graph state, never .weave/ configuration such as
        # test-map.conf (wv-2e6341). The hijack guard ran earlier (before the
        # pull) so by here no caller files are staged outside graph state.
        wv_stage_graph_state "$git_root" >/dev/null 2>&1 || return 0
    fi

    # Only commit if there are staged changes
    if ! git -C "$git_root" diff --cached --quiet 2>/dev/null; then
        # Include primary Weave ID as trailer for commit-to-node tracing
        # This owner's primary, else its newest claim: never another session's
        # active node (wv-43d6be, wv-1caf6c).
        local primary trailers=""
        primary=$(resolve_active_primary "$WV_DB" "$WV_HOT_ZONE" 2>/dev/null || echo "")
        if [ -n "$primary" ]; then
            trailers="
Weave-ID: $primary"
        fi

        local ts
        ts=$(wv_date_fmt "$now" '+%H:%M' || date '+%H:%M')

        # Collapse consecutive weave-auto commits: amend the previous commit when
        # it's (a) an unpushed, (b) .weave/-only checkpoint. This keeps each
        # push boundary to exactly one weave commit instead of N per session.
        local _cp_branch _cp_local _cp_remote
        _cp_branch=$(git -C "$git_root" branch --show-current 2>/dev/null || echo "main")
        _cp_local=$(git -C "$git_root" rev-parse HEAD 2>/dev/null || echo "")
        _cp_remote=$(git -C "$git_root" rev-parse "origin/$_cp_branch" 2>/dev/null || echo "none")

        # Skip-when-at-origin guard: if HEAD == remote (nothing unpushed), creating a new
        # checkpoint commit here would interleave noise before the NEXT real commit.
        # The .weave/ files are already written to disk by auto_sync; the next real commit
        # or `wv sync --gh` will include them. This prevents the pattern:
        #   origin → [noise checkpoint] → [real feature commit]
        # Unstage .weave/ so it doesn't pollute the caller's index.
        # Exception: no remote ("none") — always checkpoint in that case.
        if [ "$_cp_local" = "$_cp_remote" ] && [ "$_cp_remote" != "none" ]; then
            # The memory projections staged beside the graph go back too; their
            # rendered content stays in the tree for the commit that takes them.
            # One reset per path: a pathspec git does not know fails the whole call.
            local _cp_path
            for _cp_path in .weave/ "${WV_MEMORY_PROJECTION_PATHS[@]}"; do
                git -C "$git_root" reset -q HEAD -- "$_cp_path" >/dev/null 2>&1 || true
            done
            return 0
        fi

        # wv-e937f8: [skip ci] applies to the whole PUSH at its tip, not just
        # this commit's own (always .weave-only) diff -- omit it when the
        # unpushed range ahead of upstream already carries non-.weave/ work,
        # so this checkpoint landing on top doesn't silently skip CI for it.
        local _cp_skip_ci
        _cp_skip_ci=$(wv_checkpoint_ci_marker "$git_root")

        # wv_checkpoint_amendable: an unpushed .weave/-only checkpoint that no
        # in-flight push is publishing (wv-13db30).
        if wv_checkpoint_amendable "$git_root"; then
            # Amend with fresh timestamp + trailers so Weave-ID stays current
            git -C "$git_root" commit --amend \
                -m "chore(weave): auto-checkpoint $ts${_cp_skip_ci}${trailers}" \
                --no-verify --quiet 2>/dev/null || \
            git -C "$git_root" commit \
                -m "chore(weave): auto-checkpoint $ts${_cp_skip_ci}${trailers}" \
                --no-verify --quiet 2>/dev/null || true
        else
            git -C "$git_root" commit \
                -m "chore(weave): auto-checkpoint $ts${_cp_skip_ci}${trailers}" \
                --no-verify --quiet 2>/dev/null || true
        fi
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_sync helpers
# ═══════════════════════════════════════════════════════════════════════════

# _sync_gh — Run bidirectional GitHub sync and re-dump state
_sync_gh() {
    local dry_run="$1"
    local mode="${2:-}"
    local focus_node="${3:-}"
    local assume_yes="${4:-false}"
    if ! command -v python3 >/dev/null 2>&1; then
        echo -e "${YELLOW}Warning: python3 not found — cannot run GH sync${NC}" >&2
        return 0
    fi
    echo ""
    local gh_args=()
    [ "$dry_run" = true ] && gh_args+=("--dry-run")
    [ "$assume_yes" = true ] && gh_args+=("--yes")
    [ -n "$mode" ] && gh_args+=("--mode=$mode")
    [ -n "$focus_node" ] && gh_args+=("--node=$focus_node")
    # Resolve weave_gh location: follow symlinks to find source dir
    local _wv_pypath="${WV_LIB_DIR:-$SCRIPT_DIR}"
    if [ ! -d "$_wv_pypath/weave_gh" ]; then
        local _wv_real
        _wv_real=$(readlink -f "$_wv_pypath/lib/wv-config.sh" 2>/dev/null || echo "")
        if [ -n "$_wv_real" ]; then
            _wv_pypath=$(dirname "$(dirname "$_wv_real")")
        fi
    fi
    # Use system python to avoid Poetry/venv conflicts with PYTHONPATH, only
    # when it meets the floor: macOS's /usr/bin/python3 is 3.9 (wv-892318).
    local _wv_python3
    if [ -n "${VIRTUAL_ENV:-}" ] && [ -x /usr/bin/python3 ] \
        && /usr/bin/python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null; then
        _wv_python3=/usr/bin/python3
    else
        _wv_python3=python3
    fi
    local _gh_log _gh_rc _retry_cmd
    _gh_log=$(mktemp "${TMPDIR:-/tmp}/weave-gh-sync.XXXXXX")
    # Suite-only hook: stand in for a SUCCEEDING GitHub step so the projection
    # and stamping path below can be exercised at all. Offline the real call
    # fails and this function returns early, which left the code that certifies
    # a sync with no reachable test -- exactly where a failed projection was
    # being certified as a completed sync.
    #
    # TWO gates, both required. Gating the bypass on the variable merely being
    # NONEMPTY meant WV_TEST_SYNC_STUB=typo skipped GitHub entirely: the case
    # set _gh_rc=1, and the GitHub-failure branch below returns 0, so the
    # command reported local success having never contacted GitHub. Without
    # WV_TEST_MODE=1 the hook is ignored and the real sync runs; with it, an
    # unrecognised value is an error, never a bypass.
    local _sync_stub=""
    if [ -n "${WV_TEST_SYNC_STUB:-}" ]; then
        if [ "${WV_TEST_MODE:-}" != "1" ]; then
            echo -e "${YELLOW}⚠ WV_TEST_SYNC_STUB is set but WV_TEST_MODE=1 is not — ignoring it and syncing for real.${NC}" >&2
        else
            case "${WV_TEST_SYNC_STUB}" in
                ok|fail:state|fail:nodes|fail:edges)
                    _sync_stub="${WV_TEST_SYNC_STUB}"
                    ;;
                *)
                    echo -e "${RED}Error: WV_TEST_SYNC_STUB='${WV_TEST_SYNC_STUB}' is not a recognised value (ok, fail:state, fail:nodes, fail:edges)${NC}" >&2
                    rm -f "$_gh_log"
                    return 1
                    ;;
            esac
        fi
    fi
    if [ -n "$_sync_stub" ]; then
        _gh_rc=0
    else
        PYTHONSAFEPATH=1 PYTHONPATH="$_wv_pypath" "$_wv_python3" -m weave_gh "${gh_args[@]}" 2>&1 | tee "$_gh_log"
        _gh_rc=${PIPESTATUS[0]}
    fi
    # An integrity refusal is not a pending network step: GitHub answered, and
    # the issue or node list it would have acted on failed a completeness
    # check. Retrying cannot help and a 0 would read as "synced", so it fails
    # the command (wv-820b76). Every other failure stays non-fatal (wv-5a949b).
    # Keep in step with EXIT_INTEGRITY in scripts/weave_gh/__main__.py.
    local _WV_GH_EXIT_INTEGRITY=3
    if [ "$_gh_rc" -eq "$_WV_GH_EXIT_INTEGRITY" ]; then
        echo -e "${RED}✗ GitHub sync refused: an integrity check failed (see the error above).${NC}" >&2
        echo -e "${RED}  GitHub was not updated from it; local .weave sync is complete.${NC}" >&2
        rm -f "$_gh_log"
        return "$_WV_GH_EXIT_INTEGRITY"
    fi
    # An unexpected exception (not a failed gh/wv command) is a bug or
    # unanticipated data, and may follow GitHub writes (wv-e869e3).
    # Keep in step with EXIT_INTERNAL in scripts/weave_gh/__main__.py.
    local _WV_GH_EXIT_INTERNAL=4
    if [ "$_gh_rc" -eq "$_WV_GH_EXIT_INTERNAL" ]; then
        echo -e "${RED}✗ GitHub sync failed: weave_gh stopped on an unexpected exception (see the traceback above).${NC}" >&2
        echo -e "${RED}  GitHub may be partly updated; local .weave sync is complete.${NC}" >&2
        rm -f "$_gh_log"
        return "$_WV_GH_EXIT_INTERNAL"
    fi
    if [ "$_gh_rc" -ne 0 ]; then
        _retry_cmd="wv sync --gh"
        [ -n "$mode" ] && _retry_cmd="$_retry_cmd --mode=$mode"
        [ -n "$focus_node" ] && _retry_cmd="$_retry_cmd --node=$focus_node"
        echo -e "${YELLOW}⚠${NC} GitHub sync did not complete; local .weave sync is complete." >&2
        echo -e "${YELLOW}  External network/API step remains pending.${NC}" >&2
        if grep -qiE 'api\.github\.com|could not detect GitHub repo|could not resolve host|connection|network|permission|ssh_config|repository' "$_gh_log" 2>/dev/null; then
            echo -e "${YELLOW}  In sandboxed agents, rerun with network/SSH approval: $_retry_cmd${NC}" >&2
        else
            echo -e "${YELLOW}  Retry after resolving the GitHub error: $_retry_cmd${NC}" >&2
        fi
        rm -f "$_gh_log"
        return 0
    fi
    rm -f "$_gh_log"

    # Read the mutation counter BEFORE the dumps, not after. Recorded
    # afterwards, a mutation landing between the dump and the record was
    # certified as synced while sitting in no dump at all -- the graph then
    # looked synced forever, since needs_sync compares against that number.
    # Read first, the recorded value can only UNDERSTATE what the snapshot
    # holds, and understating means "sync again", which is the safe direction.
    local _sync_seq_before
    _sync_seq_before=$(wv_mutation_seq "$WV_DB" 2>/dev/null || echo "")

    # GH sync modifies the in-memory DB — re-dump so git layer captures changes
    local tmp_sql2 tmp_nodes2 tmp_edges2
    tmp_sql2=$(mktemp "$WEAVE_DIR/.state.sql.XXXXXX")
    tmp_nodes2=$(mktemp "$WEAVE_DIR/.nodes.jsonl.XXXXXX")
    tmp_edges2=$(mktemp "$WEAVE_DIR/.edges.jsonl.XXXXXX")
    # Every projection must land before either stamp is written.
    #
    # These were `cmd && [ -s ] && mv || rm -f`, and the trailing `rm` SUCCEEDS
    # -- so a failed projection made the whole line exit 0 and the stamps went
    # down anyway, certifying GitHub mutations that reached no file on disk.
    # The nodes/edges forms are pipelines as well, whose status is jq's, so a
    # failed db_query_json feeding a successful jq also reported success; they
    # run under `pipefail` in a subshell now.
    #
    # `[ -s ]` guards state.sql only. An empty nodes.jsonl or edges.jsonl is a
    # legitimate projection of a graph with no rows of that kind, so requiring
    # bytes there would fail a correct sync.
    #
    # All three come from ONE point-in-time snapshot (round 4 finding 5),
    # same as auto_sync/cmd_sync -- three separate live connections here
    # could each observe a different moment, tearing the re-dumped bundle
    # exactly like the original state.sql/JSONL split did.
    # Generate all three projections BEFORE publishing any of them
    # (_publish_weave_bundle then moves all three as a group) -- previously
    # each block generated-and-moved its own file independently, so a
    # generation failure on the SECOND or THIRD file still left the FIRST
    # one's successful move in place: a torn bundle (new state.sql, stale
    # nodes.jsonl, say) a concurrent `git add .weave/` could commit, even
    # though the sync stamps correctly clear below to force a retry.
    local _dump_ok=true
    local _snap_db2
    if ! _snap_db2=$(_wv_snapshot_db "$WV_DB" "$WEAVE_DIR"); then
        _snap_db2=""
        _dump_ok=false
    fi
    if [ -n "$_snap_db2" ] && dump_state_sql "$_snap_db2" "$tmp_sql2" \
        && [ "$_sync_stub" != "fail:state" ] \
        && [ -s "$tmp_sql2" ]; then
        :
    else
        _dump_ok=false
    fi
    if [ -n "$_snap_db2" ] && ( set -o pipefail; _wv_query_json_snapshot "$_snap_db2" "SELECT * FROM nodes;" 2>/dev/null | jq -c '.[]' > "$tmp_nodes2" 2>/dev/null ) \
        && [ "$_sync_stub" != "fail:nodes" ]; then
        :
    else
        _dump_ok=false
    fi
    if [ -n "$_snap_db2" ] && ( set -o pipefail; _wv_query_json_snapshot "$_snap_db2" "SELECT * FROM edges;" 2>/dev/null | jq -c '.[]' > "$tmp_edges2" 2>/dev/null ) \
        && [ "$_sync_stub" != "fail:edges" ]; then
        :
    else
        _dump_ok=false
    fi
    db_remove_file "$_snap_db2"

    if [ "$_dump_ok" = true ]; then
        if _publish_weave_bundle "$WEAVE_DIR" "$tmp_nodes2" "$tmp_edges2" "$tmp_sql2"; then
            rm -f "$WV_HOT_ZONE/.bundle_behind"
        else
            _dump_ok=false
        fi
    else
        rm -f "$tmp_sql2" "$tmp_nodes2" "$tmp_edges2" 2>/dev/null || true
    fi

    if [ "$_dump_ok" != true ]; then
        # A stamp outliving a failed projection is worse than no stamp: it
        # asserts "everything through counter N is on disk" about bytes that
        # were never written, and needs_sync then reads clean forever. Clear
        # both and fail, so the caller syncs again.
        rm -f "$WV_HOT_ZONE/.last_gh_sync" "$WV_HOT_ZONE/.last_gh_sync_seq" 2>/dev/null || true
        echo -e "${RED}Error: could not project the graph to $WEAVE_DIR after GitHub sync — sync stamps cleared, run 'wv sync --gh' again${NC}" >&2
        return 1
    fi

    # Record GH sync timestamp for visibility in `wv status --json`
    date +%s > "$WV_HOT_ZONE/.last_gh_sync" 2>/dev/null || true
    # Record the mutation counter too. A timestamp cannot answer "has the graph
    # changed since this sync": it cannot see a DELETE, and MAX(updated_at) can
    # even move backwards when the deleted row was the newest.
    #
    # Which counter gets recorded is bound to the snapshot that was actually
    # persisted. Unchanged across the dumps means the snapshot IS that graph,
    # so record the exact value; changed means the dumps raced a writer, so
    # record the pre-dump value and let the next sync settle it. Neither branch
    # can record a counter ahead of the bytes on disk.
    local _sync_seq_after _sync_seq_record
    _sync_seq_after=$(wv_mutation_seq "$WV_DB" 2>/dev/null || echo "")
    _sync_seq_record=$(wv_mutation_seq_for_snapshot "$_sync_seq_before" "$_sync_seq_after")
    if [ -n "$_sync_seq_record" ]; then
        printf '%s\n' "$_sync_seq_record" > "$WV_HOT_ZONE/.last_gh_sync_seq" 2>/dev/null || true
    else
        # No readable counter: leave no stamp rather than a wrong one. An
        # absent file already means "needs sync" downstream.
        rm -f "$WV_HOT_ZONE/.last_gh_sync_seq" 2>/dev/null || true
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_sync — Persist database to git layer
# ═══════════════════════════════════════════════════════════════════════════

_sync_empty_graph() {
    # No disk layer is created for an empty, uninitialized graph. cmd_sync
    # owns format and journal state; a failed tracker drain still fails sync.
    local _reset_ok=true
    wv_delta_reset "$WV_DB" || _reset_ok=false
    if [ "$format" = "json" ]; then
        if [ "$_reset_ok" = true ]; then
            jq -n '{"ok": true, "skipped": true, "reason": "empty_uninitialized"}'
        else
            jq -n '{"ok": false, "skipped": true, "reason": "empty_uninitialized", "warning": "change tracker drain failed, retained for next sync"}'
        fi
    else
        echo -e "${YELLOW}Nothing to sync: graph is empty and .weave is not initialized${NC}" >&2
    fi
    if [ "$_sync_journaled" = true ]; then
        journal_end
        journal_clean
    fi
    [ "$_reset_ok" = true ] || return 1
    return 0
}

cmd_sync() {
    local gh_sync=false
    local dry_run=false
    local format="text"
    local gh_mode=""
    local gh_node=""
    local force=false
    local gh_yes=false
    while [ $# -gt 0 ]; do
        case "$1" in
            --gh) gh_sync=true ;;
            --yes|-y) gh_yes=true ;;
            --dry-run) dry_run=true ;;
            --force) force=true ;;
            --json) format="json" ;;
            --json-v2) format="json-v2" ;;
            --mode=*) gh_mode="${1#*=}" ;;
            --mode) shift; gh_mode="${1:-}" ;;
            --node=*) gh_node="${1#*=}" ;;
            --node) shift; gh_node="${1:-}" ;;
        esac
        shift
    done

    # Catalog maintenance fence (wv-28ef47): wait for a running compaction,
    # refuse while one is pending. A dry run publishes nothing.
    if [ "$dry_run" != true ]; then
        wv_maint_shared_enter "wv sync" || return 1
    fi

    # Journal wrapping (only when not called from within another journal op)
    local _sync_journaled=false
    if [ -z "${_WV_IN_JOURNAL:-}" ]; then
        _sync_journaled=true
        journal_begin "sync" "{\"gh\":$gh_sync}"
    fi

    wv_require_graph || return 1
    if ! _should_persist_weave_state; then
        _sync_empty_graph
        return $?
    fi
    mkdir -p "$WEAVE_DIR"

    # Writer fence (wv-aac412, wv-287e89): refuse before emitting anything. wv
    # load is the recovery: its pre-flight publishes this database's unsynced
    # changes as deltas (auto_sync's fenced path), then reloads and replays them.
    if [ "$dry_run" != true ] && ! wv_state_writer_fence "Sync refused"; then
        [ "$_sync_journaled" = true ] && journal_end
        return 1
    fi

    # Step 1: Dump to disk
    [ "$_sync_journaled" = true ] && journal_step 1 "dump"

    # Compact the pending batch and emit the v1 changeset + v2 sidecars
    # BEFORE anything below reads or drains _warp_changes (round 4 finding
    # 1): cmd_sync used to skip this path entirely -- it persisted
    # state.sql/nodes.jsonl/edges.jsonl (all merge=ours) straight from the
    # live DB and drained the tracker with no delta emitted at all, so an
    # established peer's `git pull` kept its own older state.sql and had no
    # mergeable artifact from which to ever learn the mutation. See
    # _wv_emit_deltas's header for the full mechanism (shared with
    # auto_sync) and wv_delta_compact_batch's header for why the watermark
    # this hands back is self-captured under its own write lock rather than
    # a separately-raced SELECT (round 4 finding 2).
    local agent_id
    agent_id="$(resolve_agent_id)"
    local _sync_emitted _sync_watermark _sync_staging
    if ! _sync_emitted=$(_wv_emit_deltas "$WV_DB" "$WEAVE_DIR" "$agent_id"); then
        echo -e "${RED}✗${NC} Sync aborted: failed to generate delta changeset" >&2
        [ "$_sync_journaled" = true ] && journal_end
        return 1
    fi
    _sync_watermark=$(printf '%s\n' "$_sync_emitted" | sed -n '1p')
    _sync_staging=$(printf '%s\n' "$_sync_emitted" | sed -n '2p')

    # Atomic sync: write to temp files, then move atomically
    local tmp_sql=$(mktemp "$WEAVE_DIR/.state.sql.XXXXXX")
    local tmp_nodes=$(mktemp "$WEAVE_DIR/.nodes.jsonl.XXXXXX")
    local tmp_edges=$(mktemp "$WEAVE_DIR/.edges.jsonl.XXXXXX")
    local _snap_db=""
    # shellcheck disable=SC2016  # the trap body expands when the trap runs, not here
    _wv_exit_trap 'rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges" 2>/dev/null; db_remove_file "$_snap_db"; _wv_discard_staged_deltas "$_sync_staging"'

    # Point-in-time snapshot (round 4 finding 5): state.sql and both JSONL
    # projections are all derived from this ONE static backup copy, not
    # three separate live connections that could each observe a different
    # moment. See _wv_snapshot_db's header for the full mechanism.
    # The writer fence passed above, before this cycle staged its delta: record
    # the held set again now that the staged files exist (wv-d41bea).
    wv_held_sync "$WV_DB" "$WEAVE_DIR" \
        || echo "wv: warning: could not record the held delta set; the next load replays deltas this graph holds" >&2
    if ! _snap_db=$(_wv_snapshot_db "$WV_DB" "$WEAVE_DIR"); then
        echo -e "${RED}✗${NC} Sync aborted: failed to snapshot database for export" >&2
        rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges"
        _wv_discard_staged_deltas "$_sync_staging"
        _wv_exit_trap
        [ "$_sync_journaled" = true ] && journal_end
        return 1
    fi

    # Selective dump: data tables only, excluding FTS index (rebuilt on load)
    dump_state_sql "$_snap_db" "$tmp_sql"

    # Guard: refuse to overwrite state.sql with an empty dump (data loss prevention)
    if [ ! -s "$tmp_sql" ]; then
        echo -e "${RED}✗${NC} Sync aborted: database dump was empty (possible lock contention)" >&2
        rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges"; db_remove_file "$_snap_db"
        _wv_discard_staged_deltas "$_sync_staging"
        _wv_exit_trap
        [ "$_sync_journaled" = true ] && journal_end
        return 1
    fi

    # Floor-guard: refuse a drastic shrink (partial/wiped tmpfs over committed truth)
    if ! _sync_floor_guard_ok "$tmp_sql" "$force"; then
        rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges"; db_remove_file "$_snap_db"
        _wv_discard_staged_deltas "$_sync_staging"
        _wv_exit_trap
        [ "$_sync_journaled" = true ] && journal_end
        return 1
    fi

    # Also export to JSONL for human readability. A failed query/jq pipeline
    # must not silently publish an EMPTY projection over a real one (round 4
    # finding 5) -- `|| true` here used to let that through undetected, ahead
    # of the tracker drain below, so the failure was invisible until someone
    # noticed nodes.jsonl/edges.jsonl had gone empty. `set -o pipefail` in a
    # subshell reports the query's exit status, not jq's.
    if ! ( set -o pipefail; _wv_query_json_snapshot "$_snap_db" "SELECT * FROM nodes;" | jq -c '.[]' > "$tmp_nodes" ) \
        || ! ( set -o pipefail; _wv_query_json_snapshot "$_snap_db" "SELECT * FROM edges;" | jq -c '.[]' > "$tmp_edges" ); then
        echo -e "${RED}✗${NC} Sync aborted: failed to generate portable JSONL projections" >&2
        rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges"; db_remove_file "$_snap_db"
        _wv_discard_staged_deltas "$_sync_staging"
        _wv_exit_trap
        [ "$_sync_journaled" = true ] && journal_end
        return 1
    fi
    db_remove_file "$_snap_db"
    _snap_db=""

    # Publish human-readable projections first and state.sql last. A successful
    # state.sql rename is the durability acknowledgement used by ship/recovery,
    # and nothing else durable may record this cycle's mutation until it lands
    # -- the staged changeset is published immediately below, never before.
    if mv "$tmp_nodes" "$WEAVE_DIR/nodes.jsonl" &&
       mv "$tmp_edges" "$WEAVE_DIR/edges.jsonl" &&
       mv "$tmp_sql" "$WEAVE_DIR/state.sql"; then
        rm -f "$WV_HOT_ZONE/.bundle_behind"
    else
        echo -e "${RED}✗${NC} Sync aborted: failed to publish durable graph state" >&2
        rm -f "$tmp_sql" "$tmp_nodes" "$tmp_edges"
        _wv_discard_staged_deltas "$_sync_staging"
        _wv_exit_trap
        return 1
    fi

    # The acknowledgement landed. _warp_changes is still pending until the drain
    # below, so a crash inside this rename loop costs a redundant re-emission on
    # the next sync, never the mutation itself -- provided the drain does not run
    # when publication failed. state.sql is merge=ours, so for an established
    # peer the delta is the ONLY artifact that can carry this mutation across.
    if ! _wv_publish_staged_deltas "$_sync_staging"; then
        echo -e "${RED}✗${NC} Sync aborted: failed to publish the delta changeset; change tracker left pending for the next sync" >&2
        _wv_exit_trap
        [ "$_sync_journaled" = true ] && journal_end
        return 1
    fi
    _sync_staging=""
    # Drain change tracking now that state.sql durably carries every pending
    # change (found chasing test-commit-refs.sh, not a flake). cmd_sync now
    # emits the same delta/v1 changeset + v2 sidecars auto_sync does, via
    # _wv_emit_deltas above (round 4 finding 1) -- it did not before, and
    # that gap alone was silent, permanent data loss for any already-cloned
    # peer (state.sql/nodes.jsonl/edges.jsonl are merge=ours, so a peer's
    # `git pull` keeps its own older state.sql and has nothing else to learn
    # the mutation from). Draining here, as soon as the dump state.sql now
    # reflects is durable, additionally stops a change already captured in
    # this cycle's delta from also entering some LATER, unrelated auto_sync
    # batch under a second, different lineage seq. Bounded to this cycle's
    # watermark (from _wv_emit_deltas, self-captured under
    # wv_delta_compact_batch's write lock -- round 4 finding 2) so a
    # genuinely concurrent write landing after that lock was acquired is not
    # erased alongside it.
    if ! wv_delta_reset "$WV_DB" "$_sync_watermark"; then
        echo -e "${RED}✗${NC} Sync: change tracker drain failed (see warning above); retained for next sync" >&2
        return 1
    fi
    if ! _quality_adjudications_export; then
        echo -e "${RED}✗${NC} Sync aborted: failed to publish quality adjudications" >&2
        return 1
    fi
    _wv_exit_trap

    # Guard: if anything after this point (auto_checkpoint, git, gh_sync) is
    # interrupted/killed, ensure journal_end still fires so the op isn't left
    # stuck. Cleared on normal exit before explicit journal_end call below.
    [ "$_sync_journaled" = true ] && \
        _wv_exit_trap 'journal_end 2>/dev/null; journal_clean 2>/dev/null'

    if [ "$format" = "json" ]; then
        echo -e "${GREEN}✓${NC} Synced to $WEAVE_DIR" >&2
    else
        echo -e "${GREEN}✓${NC} Synced to $WEAVE_DIR"
    fi

    [ "$_sync_journaled" = true ] && journal_complete 1

    # Auto-checkpoint: WIP git commit after explicit sync
    # Skip when sync is called within a parent journal op (e.g. cmd_ship)
    # to prevent interleaving checkpoint commits during ship
    [ "$_sync_journaled" = true ] && auto_checkpoint "$(date +%s)"

    # Step 2: Bidirectional GitHub sync if --gh flag or WV_GH_SYNC=1
    if [ "$gh_sync" = true ] || [ "${WV_GH_SYNC:-0}" = "1" ]; then
        [ "$_sync_journaled" = true ] && journal_step 2 "gh_sync"
        # A projection failure inside _sync_gh must reach the caller's exit
        # status. Discarding it left `wv sync --gh` reporting success while it
        # had just cleared its own stamps and told the user to run again --
        # and every scripted caller read that 0 as "synced".
        if ! _sync_gh "$dry_run" "$gh_mode" "$gh_node" "$gh_yes"; then
            [ "$_sync_journaled" = true ] && journal_complete 2
            return 1
        fi
        [ "$_sync_journaled" = true ] && journal_complete 2
    fi

    # Step 3 (or 2 if no GH): Final commit — stage and commit .weave/ if dirty.
    local _sync_commit_step=3
    [ "$gh_sync" != true ] && [ "${WV_GH_SYNC:-0}" != "1" ] && _sync_commit_step=2
    [ "$_sync_journaled" = true ] && journal_step "$_sync_commit_step" "git_commit"

    # Some higher-level operations (notably D3/H3 ship) only want sync to
    # disk, not an additional local .weave commit. Keep standalone wv sync
    # behavior unchanged unless the caller opts out explicitly.
    if [ "${_WV_SKIP_SYNC_COMMIT:-0}" = "1" ]; then
        [ "$_sync_journaled" = true ] && journal_complete "$_sync_commit_step"
        if [ "$_sync_journaled" = true ]; then
            _wv_exit_trap
            journal_end
            journal_clean
        fi
        if [ "$format" = "json" ]; then
            jq -n --arg path "$WEAVE_DIR" --argjson gh "$gh_sync" \
                '{"ok": true, "synced_to": $path, "gh_synced": $gh}'
        fi
        return 0
    fi

    # Uses --no-verify to bypass pre-commit hook (no active node needed for .weave/-only commits).
    # Only commits if .weave/ is still dirty after auto_checkpoint (e.g., GH sync changed state).
    # Throttled: skip if auto_checkpoint already committed recently (prevents double-commit).
    # WV_AUTO_CHECKPOINT=0 and the hold file cover this commit too (wv-fbbdff):
    # the caller commits .weave/ itself, as the documented workflow does.
    local git_root=""
    git_root=$(git rev-parse --show-toplevel 2>/dev/null || echo "")
    [ -n "$git_root" ] && ! wv_auto_commit_enabled "$git_root" && git_root=""
    if [ -n "$git_root" ] && [ -d "$git_root/.weave" ]; then
        # Hijack guard: same rule as auto_checkpoint — if the caller pre-staged
        # anything outside .weave/, absorbing it into a generic "sync state"
        # commit would silently rewrite their intentional commit. Skip the
        # final commit and warn; .weave/ will be committed on the next sync
        # after the caller finishes their commit. Override: WV_CHECKPOINT_ALL=1.
        if [ "${WV_CHECKPOINT_ALL:-0}" != "1" ]; then
            local _sync_prestaged
            _sync_prestaged=$(wv_staged_non_graph_state "$git_root") \
                || _sync_prestaged="(the staged files could not be listed)"
            if [ -n "$_sync_prestaged" ]; then
                {
                    echo "wv: sync-state commit skipped — files outside graph state already staged by caller:"
                    echo "$_sync_prestaged" | sed 's/^/  /'
                    echo "wv: finish your commit first, or set WV_CHECKPOINT_ALL=1 to override."
                } >&2
                # Close the journal the way the normal path does, safety trap
                # first: left armed, it ended the journal a second time at exit
                # and turned this successful sync into exit 1 (wv-b8abe2).
                if [ "$_sync_journaled" = true ]; then
                    _wv_exit_trap
                    journal_complete "$_sync_commit_step"
                    journal_end
                    journal_clean
                fi
                return 0
            fi
        fi
        # Graph state only: this commit skips the pre-commit gate, so .weave/
        # configuration must reach a commit that runs it (wv-2e6341).
        wv_stage_graph_state "$git_root" >/dev/null 2>&1 || true
        if ! git -C "$git_root" diff --cached --quiet 2>/dev/null; then
            local _sync_now
            _sync_now=$(date +%s)

            # wv-e937f8: see auto_checkpoint's identical comment above.
            local _sync_skip_ci
            _sync_skip_ci=$(wv_checkpoint_ci_marker "$git_root")

            # Amend if last commit is an unpushed weave-only checkpoint no
            # in-flight push is publishing (the rule auto_checkpoint applies).
            if wv_checkpoint_amendable "$git_root"; then
                git -C "$git_root" commit --amend --no-edit \
                    --no-verify --quiet 2>/dev/null || \
                git -C "$git_root" commit \
                    -m "chore(weave): sync state${_sync_skip_ci}" \
                    --no-verify --quiet 2>/dev/null || true
            else
                git -C "$git_root" commit \
                    -m "chore(weave): sync state${_sync_skip_ci}" \
                    --no-verify --quiet 2>/dev/null || true
            fi
            # Update checkpoint stamp so auto_checkpoint respects this commit
            echo "$_sync_now" > "$WV_HOT_ZONE/.last_checkpoint" 2>/dev/null || true
        fi
    fi

    if [ "$_sync_journaled" = true ]; then
        _wv_exit_trap  # normal path — clear the safety trap before explicit call
        journal_complete "$_sync_commit_step"
        journal_end
        journal_clean
    fi

    if [ "$format" = "json" ]; then
        jq -n --arg path "$WEAVE_DIR" --argjson gh "$gh_sync" \
            '{"ok": true, "synced_to": $path, "gh_synced": $gh}'
    fi
}

# _load_quality_config — Populate quality_exempt + policy_thresholds from .weave/quality.conf,
# then overlay .weave/quality.local.conf (gitignored personal overrides applied second).
#
# [exempt]      each non-comment, non-blank line is a path pattern. Trailing '/' patterns match
#               directory prefixes (handled in _is_quality_exempt via LIKE). Stale file_metrics
#               rows matching a pattern are also deleted.
# [thresholds]  key = value lines override policy_thresholds defaults (INSERT OR REPLACE). This is
#               the DURABLE config seam: the brain.db is tmpfs and policy_thresholds is NOT in
#               state.sql, so without this a raw-SQL threshold change resets to defaults on the next
#               cold-start/wv load. Committing [thresholds] makes a repo's gate policy (e.g.
#               test_gate = 1) persist. Runs after migrations seed defaults, so config wins.
#               quality.local.conf is applied after quality.conf so local user preferences win.
#
# Safe to call on empty/missing config — clears quality_exempt and returns 0 (thresholds keep their
# seeded defaults when both files are absent).
# _quality_config_signature — content digest of both quality config layers.
# Content, not mtime: a git checkout can restore an older config with a fresh
# mtime, and a same-size edit can leave mtime unchanged within a filesystem's
# timestamp granularity. Missing files hash as '-' so creating or deleting one
# is itself a change.
_quality_config_signature() {
    local sig="" f
    for f in "$WEAVE_DIR/quality.conf" "$WEAVE_DIR/quality.local.conf"; do
        if [ -f "$f" ]; then
            sig="${sig}$(sha256sum "$f" 2>/dev/null | cut -d' ' -f1):"
        else
            sig="${sig}-:"
        fi
    done
    printf '%s' "$sig"
}

# _ensure_quality_config_fresh — reload quality config when the files changed.
#
# wv-6657dd: the quality gate is a SQL trigger reading the quality_exempt TABLE,
# but only _load_quality_config writes that table, and it ran solely from
# cmd_load and _config_enable_test_gate. An exemption committed to quality.conf
# after the last wv load was therefore unenforced, and wv done hard-blocked on a
# path the project had already exempted — a false GraphPolicyViolation that
# looks exactly like real debt.
#
# wv-785ba1: the signature is read from quality_config_sig INSIDE brain.db, not
# from a file beside it. The file outlived the database it described, so a hot
# zone whose brain.db had been rebuilt kept a stamp asserting that an empty
# quality_exempt was current, and the same false block returned by a different
# route. An absent row now reads as "no claim" and forces the reload.
#
# TWO GATE INPUTS, ONE RULE. The wv done trigger reads two projections, and the
# durable source is authoritative for both:
#
#   quality_exempt / policy_thresholds  <- .weave/quality.conf   (this guard)
#   file_metrics.mccabe_max             <- the working tree      (wv-7fbfe1)
#
# wv-7fbfe1 was the same shape: the incremental scan keyed change detection on
# the HEAD blob SHA, so an uncommitted edit left the projection describing
# committed code and the gate judged a function the author had already fixed.
# In both cases the projection is a cache, and a cache must not outlive its own
# claim to be current. Whenever a gate input is derived, check what invalidates
# the derivation and make that the same event that invalidates the claim.
_ensure_quality_config_fresh() {
    [ -n "${WV_HOT_ZONE:-}" ] || return 0
    [ -n "${WV_DB:-}" ] && [ -f "$WV_DB" ] || return 0
    local current previous=""
    current=$(_quality_config_signature)
    previous=$(sqlite3 "$WV_DB" \
        "SELECT signature FROM quality_config_sig WHERE id = 1;" 2>/dev/null || printf '')
    [ -n "$previous" ] && [ "$current" = "$previous" ] && return 0
    _load_quality_config || return 0
}

_load_quality_config() {
    local config_file="$WEAVE_DIR/quality.conf"
    local local_config_file="$WEAVE_DIR/quality.local.conf"

    # Always clear and repopulate so removed exemptions take effect on next load.
    sqlite3 "$WV_DB" "DELETE FROM quality_exempt;" 2>/dev/null || true

    # Layer 1: repo-committed quality.conf
    _parse_quality_conf_file "$config_file"

    # Capture committed test_gate before the local layer can override it.
    # test_gate=2 (block) is a team-wide hard gate; no individual can downgrade it via
    # their local file — mirrors --skip-verification (suppresses warn, never block).
    local committed_test_gate
    committed_test_gate=$(sqlite3 "$WV_DB" \
        "SELECT CAST(value AS INTEGER) FROM policy_thresholds WHERE key='test_gate';" 2>/dev/null || echo "")

    # Layer 2: gitignored user-per-repo override (quality.local.conf applied after so it wins)
    _parse_quality_conf_file "$local_config_file"

    # Guard: committed test_gate=2 (block) cannot be downgraded by the local layer.
    if [ "$committed_test_gate" = "2" ]; then
        sqlite3 "$WV_DB" \
            "INSERT OR REPLACE INTO policy_thresholds(key, value) VALUES('test_gate', 2);" \
            2>/dev/null || true
    fi

    # wv-6657dd: stamp what was just loaded so _ensure_quality_config_fresh can
    # tell a current table from a stale one. Written here rather than in the
    # freshness check so every load path — cmd_load, the test-gate config
    # command — leaves the stamp consistent with the table.
    #
    # wv-785ba1: written INTO the database, in the same transaction-visible
    # place as the tables it describes. It was a file beside the DB, which
    # outlives the DB: a rebuilt brain.db kept a stamp claiming an empty
    # quality_exempt was current.
    sqlite3 "$WV_DB" \
        "INSERT OR REPLACE INTO quality_config_sig(id, signature) VALUES(1, '$(
            _quality_config_signature | sed "s/'/''/g"
        )');" 2>/dev/null || true
    # Remove the superseded sibling stamp so a downgrade cannot read it as fresh.
    [ -n "${WV_HOT_ZONE:-}" ] && rm -f "$WV_HOT_ZONE/.quality_conf_sig" 2>/dev/null
    return 0
}

# _quality_conf_declares_exempt — does the CONFIG (not the table) exempt this path?
#
# wv-6657dd: the safety net behind _ensure_quality_config_fresh. If a gate block
# ever survives the reload, the reporter uses this to say so plainly rather than
# presenting stale policy as real debt — the failure mode that previously cost a
# refactor of an already-exempt file. Mirrors the table's matching rule: a
# trailing '/' is a directory prefix, everything else is an exact path.
_quality_conf_declares_exempt() {
    local path="$1" file line pattern section
    [ -n "$path" ] || return 1
    for file in "$WEAVE_DIR/quality.conf" "$WEAVE_DIR/quality.local.conf"; do
        [ -f "$file" ] || continue
        section=""
        while IFS= read -r line; do
            if [[ "$line" =~ ^\[([a-z_]+)\] ]]; then
                section="${BASH_REMATCH[1]}"
                continue
            fi
            [ "$section" = "exempt" ] || continue
            pattern="${line%%#*}"
            pattern="${pattern// /}"
            [ -z "$pattern" ] && continue
            case "$pattern" in
                */) [[ "$path" == "$pattern"* ]] && return 0 ;;
                *) [ "$path" = "$pattern" ] && return 0 ;;
            esac
        done < "$file"
    done
    return 1
}

# _parse_quality_conf_file — Internal helper: parse one quality conf file into DB.
# Shared by _load_quality_config (called for quality.conf then quality.local.conf).
# Does NOT clear quality_exempt — caller is responsible for the initial clear.
_parse_quality_conf_file() {
    local file="$1"
    [ ! -f "$file" ] && return 0
    local section="" pattern
    while IFS= read -r line; do
        if [[ "$line" =~ ^\[([a-z_]+)\] ]]; then
            section="${BASH_REMATCH[1]}"
            continue
        fi
        if [ "$section" = "exempt" ]; then
            pattern="${line%%#*}"
            pattern="${pattern// /}"
            [ -z "$pattern" ] && continue
            local pat_esc
            pat_esc=$(echo "$pattern" | sed "s/'/''/g")
            sqlite3 "$WV_DB" "INSERT OR IGNORE INTO quality_exempt(path_pattern) VALUES('$pat_esc');" 2>/dev/null || true
            if [[ "$pattern" == */ ]]; then
                sqlite3 "$WV_DB" "DELETE FROM file_metrics WHERE path LIKE '${pat_esc}%';" 2>/dev/null || true
            else
                sqlite3 "$WV_DB" "DELETE FROM file_metrics WHERE path = '$pat_esc';" 2>/dev/null || true
            fi
        elif [ "$section" = "thresholds" ]; then
            local kv key val
            kv="${line%%#*}"
            key="${kv%%=*}"; key="${key// /}"
            val="${kv#*=}"; val="${val// /}"
            [ -z "$key" ] && continue
            [ "$key" = "$kv" ] && continue
            [[ "$key" =~ ^[a-z_]+$ ]] || continue
            [[ "$val" =~ ^-?[0-9]+(\.[0-9]+)?$ ]] || continue
            sqlite3 "$WV_DB" "INSERT OR REPLACE INTO policy_thresholds(key, value) VALUES('$key', $val);" 2>/dev/null || true
        fi
    done < "$file"
}

# _causal_cutover_seq — parse the lineage_seq from .weave/causal-cutover, or echo
# nothing. Shared by the Delta v2 dispatch and the v1 SQL back-catalog guard
# (wv-2448dd). Fails OPEN: a marker that does not parse to a non-negative integer
# is ignored with a warning, because silently skipping a whole back-catalog on a
# garbled marker would drop an agent's un-replayed work.
_causal_cutover_seq() {
    [ -f "$WEAVE_DIR/causal-cutover" ] || return 0
    local seq
    seq=$(sed -n 's/.*"lineage_seq"[[:space:]]*:[[:space:]]*\([0-9]\{1,\}\).*/\1/p' \
        "$WEAVE_DIR/causal-cutover" 2>/dev/null | sed -n 1p)
    case "$seq" in
        ''|*[!0-9]*)
            echo -e "${YELLOW}⚠ Ignoring .weave/causal-cutover — no numeric lineage_seq${NC}" >&2
            return 0 ;;
    esac
    printf '%s\n' "$seq"
}

# _delta_classify — read delta paths on stdin, one per line, and print for each
#   <path> US <legacy> US <statement> US <garbage> US <first line>
# in input order (US = 0x1f), reading every file once (wv-12dce0). The flags
# are the three greps cmd_load ran per file, and the first line is its head -n1:
#   legacy     a line matching ^INSERT OR REPLACE INTO nodes, any case
#   statement  a line matching ^(INSERT|UPDATE|REPLACE|DELETE|BEGIN|PRAGMA), any case
#   garbage    a line that is not blank, a -- comment or a one-line /* */ comment
# Forking them cost ~14,400 grep and ~6,400 head processes on a 17k-file
# catalog, most of a cold load. Paths come in on stdin and are opened with
# getline, never named as operands: an operand containing "=" is an awk
# variable assignment. A file that cannot be read reports no flags, as the
# greps did. Exits nonzero when it printed nothing for some path.
_delta_classify() {
    awk 'BEGIN { US = sprintf("%c", 31) }
    {
        f = $0; n = 0; legacy = 0; stmt = 0; garbage = 0; first = ""
        while ((getline line < f) > 0) {
            n++
            if (n == 1) first = line
            lc = tolower(line)
            if (lc ~ /^insert or replace into nodes/) legacy = 1
            if (lc ~ /^(insert|update|replace|delete|begin|pragma)/) stmt = 1
            if (line !~ /^[[:space:]]*(--.*|\/\*.*\*\/)?$/) garbage = 1
        }
        close(f)
        print f US legacy US stmt US garbage US first
        printed++
    }
    END { if (printed != NR) exit 1 }'
}

# _delta_v2_replay WEAVE_DIR DB — dispatch the Delta v2 CAS replay (wv-ba9dc8).
#
# The actual causality fix. wv-delta-v2-replay.py applies every committed
# `.weave/deltas/<date>/v2/*.json` operation under per-field compare-and-set,
# ordered by the Lamport lineage each op carries, in a single transaction. An op
# whose `expected` preimage does not match the graph is REPORTED
# (precondition_conflict) and not applied; a malformed, hash-mismatched or
# unknown-version op is a HARD failure that rolls the whole batch back and exits
# non-zero — the loader does not commit a partially-applied v2 batch, and does
# not silently fall through to the v1 SQL path on corruption.
#
# Fail-closed policy: on a hard failure, WV_DELTA_V2_STRICT=1 aborts the load;
# otherwise the batch is already rolled back and the v1 SQL deltas (themselves
# lineage-guarded) remain the compatibility authority, with a loud warning.
#
# The writer (WV_DELTA_V2_WRITE) defaults ON as of the delta-causality cutover
# (S4 wv-806a6b, alongside the E6/E7 recapture). A catalog that predates the
# flip carries no v2/*.json ops, so this stays a no-op on the historical
# back-catalog and only engages once post-cutover syncs have emitted sidecars.
# The v1 fence (wv-20c98c). The v2 replay refuses a write that lost a fork and
# keeps the row as the merge left it ("reported, never changed", _lost_writes).
# The v1 SQL replay runs after it and breaks a same-lineage tie by actor name,
# so it could apply the very write v2 refused: two clones that claimed one node
# at one lineage both ended with the alphabetically later actor's claim, while
# the warning said the other value was kept. The rows a refused write names are
# read before the v1 replay and put back after it, only where the v1 replay
# stamped that write's own (seq, actor), so v1 never applies what v2 refused and
# leaves later writes to the same row alone.

# _v2_fence_snapshot DB — read the rows _V2_LOST_FENCE names into _V2_FENCE_ROWS.
_v2_fence_snapshot() {
    local db="$1" entity seq actor e_q row
    _V2_FENCE_ROWS=""
    [ -n "${_V2_LOST_FENCE:-}" ] || return 0
    while IFS=$'\t' read -r entity seq actor; do
        [ -n "$entity" ] || continue
        case "$seq" in '' | *[!0-9]*) continue ;; esac
        e_q=${entity//\'/\'\'}
        case "$entity" in
            *:*:*) row=$(sqlite3 "$db" "SELECT json_object('weight', weight, 'context', context,
                        'lineage_seq', lineage_seq, 'lineage_actor', lineage_actor)
                        FROM edges WHERE source || ':' || target || ':' || type = '$e_q';" 2>/dev/null) ;;
            *) row=$(sqlite3 "$db" "SELECT json_object('text', text, 'status', status, 'metadata', metadata,
                        'alias', alias, 'updated_at', updated_at,
                        'lineage_seq', lineage_seq, 'lineage_actor', lineage_actor)
                        FROM nodes WHERE id = '$e_q';" 2>/dev/null) ;;
        esac
        [ -n "$row" ] && _V2_FENCE_ROWS+="$entity"$'\t'"$seq"$'\t'"$actor"$'\t'"$row"$'\n'
    done <<< "$_V2_LOST_FENCE"
    return 0
}

# _v2_fence_restore DB — after the v1 replay, put back each fenced row the v1
# replay overwrote with the refused write's own lineage. Prints nothing when
# none was; a failed restore is a load gap, never silent.
_v2_fence_restore() {
    local db="$1" entity seq actor row e_q a_q j sql n=0 got
    [ -n "${_V2_FENCE_ROWS:-}" ] || return 0
    while IFS=$'\t' read -r entity seq actor row; do
        [ -n "$entity" ] || continue
        e_q=${entity//\'/\'\'} a_q=${actor//\'/\'\'} j=${row//\'/\'\'}
        case "$entity" in
            *:*:*) sql="UPDATE edges SET weight = json_extract('$j', '\$.weight'),
                        context = json_extract('$j', '\$.context'),
                        lineage_seq = json_extract('$j', '\$.lineage_seq'),
                        lineage_actor = json_extract('$j', '\$.lineage_actor')
                    WHERE source || ':' || target || ':' || type = '$e_q'
                      AND lineage_seq = $seq AND lineage_actor = '$a_q';" ;;
            *) sql="UPDATE nodes SET text = json_extract('$j', '\$.text'),
                        status = json_extract('$j', '\$.status'),
                        metadata = json_extract('$j', '\$.metadata'),
                        alias = json_extract('$j', '\$.alias'),
                        updated_at = json_extract('$j', '\$.updated_at'),
                        lineage_seq = json_extract('$j', '\$.lineage_seq'),
                        lineage_actor = json_extract('$j', '\$.lineage_actor')
                    WHERE id = '$e_q' AND lineage_seq = $seq AND lineage_actor = '$a_q';" ;;
        esac
        # On stdin, not argv: a built statement never travels as one argument
        # (wv-268810, test-sqlite-argv-bulk).
        if ! got=$(printf '%s\nSELECT changes();\n' "$sql" | sqlite3 "$db" 2>&1); then
            wv_load_gap "v1 fence could not restore $entity (wv-20c98c): $got"
            continue
        fi
        [ "$got" = "0" ] || n=$((n + 1))
    done <<< "$_V2_FENCE_ROWS"
    if [ "$n" -gt 0 ]; then
        echo -e "${YELLOW}⚠ The v1 replay re-applied $n write(s) the v2 replay refused; the kept value was put back (wv-20c98c).${NC}" >&2
        wv_delta_reset "$db" || echo -e "${YELLOW}⚠ v1 fence: change tracker drain failed — next sync may re-emit these rows${NC}" >&2
    fi
    return 0
}

_delta_v2_replay() {
    local weave_dir="$1" db="$2"
    local v2_root="$weave_dir/deltas"
    # The writes this replay refused as lost forks, one "<entity>\t<seq>\t<actor>"
    # per line, for the v1 fence below (wv-20c98c).
    _V2_LOST_FENCE=""
    _V2_HELD_CREATES=""
    [ -d "$v2_root" ] || return 0

    # mapfile, not a read loop (wv-12dce0): read takes a pipe one byte at a
    # time, ~3 s over 9k sidecar paths. find prints no empty path, so the
    # list is the same. A listing that cannot run is a hard v2 failure, never
    # an empty catalog: read as empty, it skipped every operation and the load
    # was acknowledged (wv-8ea297, BSD find has no -printf). Like every hard v2
    # failure it is a load gap, and v1 applies unless strict (wv-e030f8).
    local -a v2_ops=()
    local v2_list
    if ! v2_list=$(wv_delta_paths_by_name "$v2_root" -path '*/v2/*.json' -type f); then
        echo -e "${YELLOW}⚠ could not list the v2 delta operations under $v2_root; none were replayed${NC}" >&2
        wv_load_gap "v2 operation listing failed (wv-8ea297)"
        [ "${WV_DELTA_V2_STRICT:-0}" = "1" ] && return 1
        return 0
    fi
    [ -n "$v2_list" ] || return 0
    mapfile -t v2_ops <<< "$v2_list"

    local replay_py="${WV_LIB_DIR:-$SCRIPT_DIR}/lib/wv-delta-v2-replay.py"
    [ -f "$replay_py" ] || replay_py="$SCRIPT_DIR/lib/wv-delta-v2-replay.py"
    if [ ! -f "$replay_py" ]; then
        echo -e "${YELLOW}⚠ Delta v2 replay evaluator not found — skipping v2 dispatch${NC}" >&2
        wv_load_gap "v2 evaluator not found"
        return 0
    fi

    local -a args=("$db")
    local cutover_seq
    cutover_seq=$(_causal_cutover_seq)
    [ -n "$cutover_seq" ] && args+=(--cutover-seq "$cutover_seq")
    [ "${WV_DELTA_V2_STRICT:-0}" = "1" ] && args+=(--strict)
    # Scoped strict (wv-1446ed): a lineage seq, or "snapshot" for the operations
    # newer than what the loaded snapshot already holds. Unset keeps strict whole,
    # which aborts on any historical conflict in a real catalog.
    if [ "${WV_DELTA_V2_STRICT:-0}" = "1" ] && [ -n "${WV_DELTA_V2_STRICT_SINCE:-}" ]; then
        args+=(--strict-since "$WV_DELTA_V2_STRICT_SINCE")
    fi
    # The operation list goes on stdin: it grows with the catalog, and as
    # arguments it exceeded the kernel's limit from long checkout paths, so the
    # replayer never started (rc=126, wv-a05dcd).
    args+=(--ops-from=-)

    local out rc=0
    out=$(printf '%s\n' "${v2_ops[@]}" | python3 "$replay_py" "${args[@]}" 2>&1) || rc=$?
    local summary
    summary=$(printf '%s\n' "$out" | tail -1 | python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
counts = d.get("summary", {})
print(" ".join(f"{k}={v}" for k, v in sorted(counts.items())))
' 2>/dev/null || true)

    if [ "$rc" -ne 0 ]; then
        echo -e "${YELLOW}⚠ Delta v2 replay aborted (rc=$rc) — v2 batch rolled back${NC}" >&2
        [ -n "$summary" ] && echo -e "${YELLOW}  dispositions: $summary${NC}" >&2
        # The operation that aborted the batch, and why (wv-5e5f18): the counts
        # alone named nothing, so a hard failure could not be traced.
        # The first one is carried into the recorded reason, so bootstrap and
        # doctor can name it too (wv-2f55dd).
        local hard first_hard=""
        hard=$(printf '%s\n' "$out" | tail -1 | python3 -c '
import json, os, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
for r in d.get("results", []):
    if r.get("disposition") in ("integrity_failed", "identity_hash_mismatch", "unsupported_version"):
        p = r.get("path", "?")
        print("{}\t{}\t{}\t{}".format(r.get("disposition"), p, os.path.basename(os.path.dirname(os.path.dirname(p))) + "/" + os.path.basename(p), r.get("reason", "no reason")))
' 2>/dev/null) || hard=""
        if [ -n "$hard" ]; then
            while IFS=$'\t' read -r h_disp h_path h_short h_reason; do
                echo "  $h_disp: $h_path ($h_reason)" >&2
                [ -n "$first_hard" ] || first_hard="$h_short ($h_reason)"
            done <<< "$hard"
        fi
        # A strict abort names the conflicts that caused it (wv-1446ed), so a
        # scoped run shows exactly the new convergence conflict.
        local refused
        refused=$(printf '%s\n' "$out" | tail -1 | python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
for r in d.get("results", []):
    if r.get("strict_refused"):
        print("%s %s" % (r.get("disposition"), r.get("path", "?")))
' 2>/dev/null) || refused=""
        if [ -n "$refused" ]; then
            echo "  strict refused $(( $(printf '%s\n' "$refused" | wc -l) )) operation(s)${WV_DELTA_V2_STRICT_SINCE:+ at or after lineage ${WV_DELTA_V2_STRICT_SINCE}}:" >&2
            sed -n '1,20s/^/    /p' <<< "$refused" >&2
        fi
        wv_load_gap "v2 replay aborted (rc=$rc)${first_hard:+: $first_hard}"
        if [ "${WV_DELTA_V2_STRICT:-0}" = "1" ]; then
            return 1
        fi
        return 0
    fi
    if [ -n "$summary" ] && [ "$summary" != "" ]; then
        # Only announce when something other than pure no-ops happened.
        case "$summary" in
            *applied=*|*precondition_conflict=*|*skipped_superseded=*|*skipped_pre_cutover=*|*skipped_held=*|*ambiguous_same_lineage=*)
                echo -e "${GREEN}✓${NC} Delta v2 replay: $summary" >&2 ;;
        esac
    fi
    # Writes that lost a fork between two graphs (wv-898c73): named one per
    # line, since a count among thousands of benign conflicts named nothing.
    local lost
    lost=$(printf '%s\n' "$out" | tail -1 | python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
for w in d.get("lost_writes", []):
    # Only authored keys are a loss; derived ones (commit refs) git rebuilds (wv-d4a6a6).
    diff = w.get("authored", w.get("differs"))
    if isinstance(diff, list) and not diff and w.get("derived"):
        continue
    shown = ",".join(diff) if isinstance(diff, list) else json.dumps(diff, sort_keys=True)
    seq = (w.get("lineage") or [None])[0]
    print("%s %s: %s (lineage %s)" % (w.get("entity"), w.get("field"), shown, seq))
' 2>/dev/null || true)
    local derived_lost
    derived_lost=$(printf '%s\n' "$out" | tail -1 | python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
ids = sorted({str(w.get("entity")) for w in d.get("lost_writes", []) if w.get("derived")})
print(",".join(ids))
' 2>/dev/null || true)
    if [ -n "$derived_lost" ]; then
        echo -e "ℹ Delta v2 replay: commit refs from two graphs conflicted on ${derived_lost}; they are derived from git Weave-ID trailers and rebuilt at the node's next close or its parent's aggregation, so nothing is lost (wv-d4a6a6)." >&2
    fi
    # Nodes whose held creation the replay skipped, one per line (wv-ed2b49).
    _V2_HELD_CREATES=$(printf '%s\n' "$out" | tail -1 | python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
for i in d.get("held_creates") or []:
    print(i)
' 2>/dev/null || true)
    _V2_LOST_FENCE=$(printf '%s\n' "$out" | tail -1 | python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
seen = set()
for w in d.get("lost_writes", []):
    lin = w.get("lineage") or []
    if len(lin) != 2 or not w.get("entity"):
        continue
    key = (str(w["entity"]), str(lin[0]), str(lin[1]))
    if key not in seen:
        seen.add(key)
        print("\t".join(key))
' 2>/dev/null || true)
    if [ -n "$lost" ]; then
        echo -e "${YELLOW}⚠ Delta v2 replay: $(( $(printf '%s\n' "$lost" | wc -l) )) write(s) lost a conflict on the same field and were not applied:${NC}" >&2
        printf '%s\n' "$lost" | sed 's/^/    /' >&2
        echo -e "${YELLOW}  The graph keeps each field's current value; the v1 replay does not apply a lost write either (wv-20c98c). Re-apply a lost value with wv update if it should win; once the field is edited again this stops (wv-898c73).${NC}" >&2
        # The losing side is told it lost (wv-20c98c): before, its own claim was
        # gone while the warning read as though its value had been kept.
        local _v2_me _v2_mine
        _v2_me=$(resolve_agent_id 2>/dev/null) || _v2_me=""
        if [ -n "$_v2_me" ]; then
            # Only entities that lost an authored value (the lines above); the
            # fence also holds derived-only losses, which lose nothing (wv-d4a6a6).
            _v2_mine=$(awk -F'\t' -v me="$_v2_me" 'NR == FNR { split($0, w, " "); named[w[1]] = 1; next }
                    $3 == me && ($1 in named) { print $1 }' <(printf '%s\n' "$lost") - <<< "$_V2_LOST_FENCE" \
                | sort -u | paste -sd, -)
            if [ -n "$_v2_mine" ]; then
                echo -e "${YELLOW}⚠ This checkout's own write lost on: ${_v2_mine} (actor ${_v2_me}). Another graph's value is kept; what this checkout wrote there (a claim, a text or metadata edit) is no longer in the graph.${NC}" >&2
            fi
        fi
    fi
    # Writes to a node this graph does not hold (wv-d53356): another graph
    # deleted it (a tombstone), or this graph never had it (no tombstone). The
    # replay refuses or skips them, no row is left to compare, and the
    # lost-write report above never sees them. Named on the load after the merge
    # (the replay scopes them to its snapshot lineage); the clone that made the
    # edit is told it is gone, as for any other lost write, and where the edit
    # still is: its delta operation, by id. No advice (owner ruling, wv-30c9e3
    # point D): re-adding the node would make a new id without its links.
    local dropped
    dropped=$(printf '%s\n' "$out" | tail -1 | python3 -c '
import json, sys
try:
    d = json.loads(sys.stdin.read())
except Exception:
    sys.exit(0)
for w in d.get("dropped_writes", []):
    lin = w.get("lineage") or [None, None]
    why = "deleted by %s" % w["deleted_by"] if w.get("deleted_by") else "not in this graph, no tombstone"
    print("%s\t%s\t%s\t%s\t%s" % (w.get("entity"), lin[0], lin[1], why, w.get("operation_id") or "?"))
' 2>/dev/null || true)
    if [ -n "$dropped" ]; then
        echo -e "${YELLOW}⚠ Delta v2 replay: $(( $(printf '%s\n' "$dropped" | wc -l) )) write(s) to node(s) this graph does not hold were dropped:${NC}" >&2
        awk -F'\t' '{ printf "    %s (lineage %s %s; %s; operation %s)\n", $1, $2, $3, $4, $5 }' <<< "$dropped" >&2
        local _v2_me_d _v2_dropped_mine
        _v2_me_d=$(resolve_agent_id 2>/dev/null) || _v2_me_d=""
        if [ -n "$_v2_me_d" ]; then
            _v2_dropped_mine=$(awk -F'\t' -v me="$_v2_me_d" '$3 == me { printf "%s (operation %s)\n", $1, $5 }' <<< "$dropped" | sort -u | paste -sd, -)
            if [ -n "$_v2_dropped_mine" ]; then
                echo -e "${YELLOW}⚠ This checkout's own write lost on: ${_v2_dropped_mine} (actor ${_v2_me_d}). The node is not in this graph (deleted by another graph, or never here); the edit is not in the graph and remains only in that delta operation.${NC}" >&2
            fi
        fi
    fi
    # Replay fired the change-tracking triggers and touched node text/metadata;
    # clear the tracker and re-derive FTS exactly as the v1 replay path does.
    # A drain failure doesn't undo a correct replay -- the graph itself is
    # right -- but the next auto_sync would otherwise re-emit these rows as
    # a redundant delta, so it's worth a loud warning rather than silence.
    wv_delta_reset "$db" || echo -e "${YELLOW}⚠ Delta v2 replay: change tracker drain failed — next sync may re-emit these changes${NC}" >&2
    db_rebuild_fts || return 1
    return 0
}

# _reconcile_tombstones DB — enforce cross-machine deletion tombstones (wv-0d5e07).
#
# state.sql now ships a `tombstones` table (kind,id,lineage_seq,lineage_actor)
# written by wv delete / wv prune / Delta v2 *_delete in place of the gitignored,
# machine-local .weave/.prune_epoch. A tombstone travels to every clone; this pass
# runs AFTER both delta-replay blocks and removes any node or edge the delta
# back-catalog resurrected at or before its recorded tombstone (seq, actor) —
# compared as a SQLite row-value tuple (the same idiom db_write_tombstone's own
# ON CONFLICT already uses), matching every other lineage guard's (seq, actor)
# order instead of comparing lineage_seq alone. A recreate whose (seq, actor) is
# strictly greater than the tombstone survives, mirroring
# wv-delta-v2-replay.py::_apply_delete (a pre-cutover row sits at lineage_seq 0
# and is always superseded). A bare `lineage_seq <= t.lineage_seq` let a
# tombstone at (seq, actor-A) delete a row a causally later (seq, actor-Z)
# recreate had just landed at the same seq.
#
# Scoped strictly to tombstoned ids by the JOIN — unlike the old .prune_epoch
# epoch cutoff it never touches another agent's unrelated, not-yet-replayed work.
#
# The reconcile DELETEs fire the change triggers; wv_delta_reset clears the
# tracker afterwards (as the v1/v2 replay paths do) so the local reconcile is not
# re-emitted as a propagating delta — every clone reconciles independently from
# the tombstone rows it received in state.sql.
_reconcile_tombstones() {
    local db="$1"
    local changed
    # The leading SELECT is the only statement that writes stdout — it counts the
    # rows the two DELETEs are about to remove (FTS-trigger inserts would inflate
    # total_changes(), so count first rather than after).
    changed=$(sqlite3 -batch "$db" <<'SQL' 2>/dev/null || echo 0
SELECT
    (SELECT COUNT(*) FROM nodes n JOIN tombstones t
       ON t.kind = 'node' AND t.id = n.id
     WHERE n.lineage_seq = 0 OR (n.lineage_seq, n.lineage_actor) <= (t.lineage_seq, t.lineage_actor))
  + (SELECT COUNT(*) FROM edges e JOIN tombstones t
       ON t.kind = 'edge' AND t.id = e.source || ':' || e.target || ':' || e.type
     WHERE e.lineage_seq = 0 OR (e.lineage_seq, e.lineage_actor) <= (t.lineage_seq, t.lineage_actor));
DELETE FROM nodes WHERE rowid IN (
    SELECT n.rowid FROM nodes n
    JOIN tombstones t ON t.kind = 'node' AND t.id = n.id
    WHERE n.lineage_seq = 0 OR (n.lineage_seq, n.lineage_actor) <= (t.lineage_seq, t.lineage_actor)
);
DELETE FROM edges WHERE rowid IN (
    SELECT e.rowid FROM edges e
    JOIN tombstones t ON t.kind = 'edge'
     AND t.id = e.source || ':' || e.target || ':' || e.type
    WHERE e.lineage_seq = 0 OR (e.lineage_seq, e.lineage_actor) <= (t.lineage_seq, t.lineage_actor)
);
SQL
    )
    if [ "${changed:-0}" -gt 0 ] 2>/dev/null; then
        wv_delta_reset "$db" 2>/dev/null || true
        db_rebuild_fts || return 1
        echo -e "${YELLOW}ℹ${NC} Reconciled $changed resurrected row(s) against deletion tombstones" >&2
    fi
}

# _load_report_dropped_nodes DB PRE_DB — name nodes the load silently dropped.
#
# A load replaces the live database with state.sql and then replays deltas. A
# node that was live beforehand and appears in neither is gone, and until now
# nothing said so: the guards around the replace are all AGGREGATE counts -- a
# >50% node-count drop, or fewer 'done' rows than before -- so losing a handful
# of nodes passes every one of them and reports routine progress (wv-061f1f).
# That is the shape of the cross-harness clobber in wv-b767ff, where a stale hot
# zone re-dumped a smaller graph over a larger committed one.
#
# Nodes carrying a deletion tombstone are excluded: those were deleted on
# purpose, and naming them would bury the real signal in routine noise.
_load_report_dropped_nodes() {
    local db="$1" pre_db="$2"
    [ -f "$pre_db" ] || return 0
    local dropped
    dropped=$(sqlite3 "$db" "
ATTACH DATABASE '$pre_db' AS pre;
SELECT p.id FROM pre.nodes p
 WHERE NOT EXISTS (SELECT 1 FROM main.nodes n WHERE n.id = p.id)
   AND NOT EXISTS (SELECT 1 FROM main.tombstones t WHERE t.kind = 'node' AND t.id = p.id)
 ORDER BY p.id;
DETACH DATABASE pre;" 2>/dev/null) || return 0
    [ -n "$dropped" ] || return 0

    local count
    count=$(printf '%s\n' "$dropped" | grep -c .)
    # Deliberately RED and itemised, not another yellow count line. The skipped
    # pre-prune / pre-cutover / legacy lines above are routine and expected; this
    # one is unrecoverable-by-retry data loss, and an id is what makes it
    # recoverable at all (git log -S the id over .weave/nodes.jsonl).
    echo -e "${RED}✗ ${count} node(s) were live before this load and are in neither state.sql nor any delta:${NC}" >&2
    printf '%s\n' "$dropped" | sed 's/^/    /' >&2
    echo -e "${YELLOW}  They were not deleted — nothing recorded their removal. Recover an id from git:${NC}" >&2
    echo -e "${YELLOW}    git log -S'<id>' --oneline -- .weave/nodes.jsonl${NC}" >&2
}

# _load_unaccounted_nodes DB SNAPSHOT_IDS — the node ids this load's replay
# changed without an account, one "id<TAB>reason" per line (wv-097e17).
# SNAPSHOT_IDS lists the ids state.sql imported, read before any replay.
# A node the replay added at lineage 0 came from a pre-lineage delta: every
# write since the lineage cutover carries a lineage, and the pre-lineage era
# dumped state.sql on every sync, so such a node is one the committed snapshot
# had removed (a prune before tombstones existed). A node added at a real
# lineage is accepted: under merge=ours the other side's new work arrives only
# through its deltas, and nothing in the snapshot tells it from an old
# creation, except while MIGRATING (a snapshot written before the held delta
# set, wv-d41bea, over a non-empty catalog): then no delta is known to be
# absorbed, so every node the replay adds is named for the owner to check
# (owner ruling R-q3); wv load --accept-unheld accepts them once checked.
# A snapshot node the replay removed must have a tombstone or a
# delete in the catalog (a delete whose v2 sidecar failed travels as a v1
# DELETE alone, with no tombstone). Status 2 when the database or the catalog
# cannot be read: an unread graph is not an accounted one.
_load_unaccounted_nodes() {
    local db="$1" snap="$2" deltas="${3:-}" migrating="${4:-0}" final tombs out id why
    final=$(sqlite3 -batch -separator $'\t' "$db" "SELECT id, lineage_seq FROM nodes ORDER BY id;") || return 2
    tombs=$(sqlite3 -batch "$db" "SELECT id FROM tombstones WHERE kind = 'node';") || return 2
    out=$(awk -F'\t' -v tombs="$tombs" -v migrating="$migrating" '
        BEGIN { n = split(tombs, tl, "\n"); for (i = 1; i <= n; i++) if (tl[i] != "") tomb[tl[i]] = 1 }
        FILENAME == ARGV[1] { if ($1 != "") snap[$1] = 1; next }
        $1 == "" { next }
        {
            live[$1] = 1
            if (!($1 in snap) && $2 + 0 == 0) print $1 "\tadded by a delta with no lineage (pre-lineage catalog)"
            else if (!($1 in snap) && migrating == 1) print $1 "\tadded by a delta this snapshot does not record holding (first load since the held delta set)"
        }
        END { for (id in snap) if (!(id in live) && !(id in tomb)) print id "\tcommitted but not loaded, with no tombstone" }
    ' "$snap" - <<< "$final" | LC_ALL=C sort) || return 2
    local rc
    while IFS=$'\t' read -r id why; do
        [ -n "$id" ] || continue
        if [ "$why" = "committed but not loaded, with no tombstone" ]; then
            rc=0; _load_catalog_deletes "$id" "$deltas" || rc=$?
            [ "$rc" -eq 0 ] && continue
            [ "$rc" -eq 1 ] || return 2
        fi
        printf '%s\t%s\n' "$id" "$why"
    done <<< "$out"
}

# _load_catalog_deletes ID DELTAS_DIR — status 0 when a delta in the catalog
# deletes node ID (a v1 DELETE or a v2 node_delete), 1 when none does, 2 when
# the catalog cannot be read. A delete whose v2 sidecar failed travels as a
# v1 DELETE alone, with no tombstone, and still accounts for the removal.
_load_catalog_deletes() {
    local id="$1" deltas="$2" rc f
    local -a found
    [ -n "$deltas" ] && [ -d "$deltas" ] || return 1
    mapfile -t found < <(grep -rlF -e "DELETE FROM nodes WHERE id='$id'" -e "\"id\":\"$id\"" -- "$deltas" 2>/dev/null; echo "rc=$?")
    rc=${found[-1]#rc=}; unset 'found[-1]'
    [ "$rc" -le 1 ] || return 2
    for f in "${found[@]}"; do
        if grep -qF -- "DELETE FROM nodes WHERE id='$id'" "$f" 2>/dev/null \
            || { grep -qF -- '"node_delete"' "$f" 2>/dev/null && grep -qF -- "\"id\":\"$id\"" "$f" 2>/dev/null; }; then
            return 0
        fi
    done
    return 1
}

# _load_held_absent DB — the nodes whose held creation this load skipped
# (_V2_HELD_CREATES) that are absent with no tombstone, no compaction record
# and no accepted record, one "id<TAB>reason" per line (wv-ed2b49, owner
# option a). Delete and prune always leave a tombstone or a catalog delete,
# and tombstone
# compaction records what it removes, so what is left is a snapshot that
# claims a node it does not hold (I3): a hand edit or corruption.
_load_held_absent() {
    local db="$1" ids sql out id why rc
    ids=$(printf '%s\n' "${_V2_HELD_CREATES:-}" | grep -E '^wv-[a-z0-9]+$') || return 0
    sql="CREATE TEMP TABLE _wv_hc(id TEXT PRIMARY KEY);"$'\n'
    sql+=$(printf '%s\n' "$ids" | sed "s/.*/INSERT OR IGNORE INTO _wv_hc(id) VALUES('&');/")
    sql+=$'\n'"SELECT h.id || char(9) || 'held creation, but the node is absent with no tombstone or compaction record (a hand edit or corruption)'
  FROM _wv_hc h
 WHERE NOT EXISTS (SELECT 1 FROM nodes n WHERE n.id = h.id)
   AND NOT EXISTS (SELECT 1 FROM tombstones t WHERE t.kind = 'node' AND t.id = h.id)
   AND NOT EXISTS (SELECT 1 FROM replay_held r WHERE r.id IN ('compacted:node:' || h.id, 'accepted:node:' || h.id))
 ORDER BY h.id;"
    out=$(sqlite3 -batch "$db" <<< "$sql") || return 2
    while IFS=$'\t' read -r id why; do
        [ -n "$id" ] || continue
        rc=0; _load_catalog_deletes "$id" "$WEAVE_DIR/deltas" || rc=$?
        [ "$rc" -eq 0 ] && continue
        [ "$rc" -eq 1 ] || return 2
        printf '%s\t%s\n' "$id" "$why"
    done <<< "$out"
}

# _load_accept_held_absent DB IDS — wv load --accept-unheld, after the owner
# checked the ids _load_held_absent named: record each as accepted:node:<id>,
# so the next dump carries the acceptance and a later load stays quiet.
_load_accept_held_absent() {
    local db="$1" id _why sql=""
    while IFS=$'\t' read -r id _why; do
        [[ "$id" =~ ^wv-[a-z0-9]+$ ]] || continue
        sql+="INSERT OR IGNORE INTO replay_held(id) VALUES('accepted:node:$id');"
        echo -e "${YELLOW}ℹ${NC} accepted as removed: $id (held creation, node absent)" >&2
    done <<< "$2"
    [ -n "$sql" ] || return 0
    sqlite3 -cmd ".timeout 5000" "$db" "BEGIN IMMEDIATE; $sql COMMIT;"
}

# _load_void_held ERRORS — a snapshot that did not import cleanly cannot vouch
# for the deltas it records holding (wv-d41bea): drop them, keeping the marker
# so the load is not taken for a migration, and every delta replays.
_load_void_held() {
    [ "${1:-0}" -gt 0 ] || return 0
    sqlite3 -cmd ".timeout 5000" "$WV_DB" "DELETE FROM replay_held WHERE id LIKE 'v1:%' OR id LIKE 'v2:%';" 2>/dev/null || true
    echo -e "${YELLOW}⚠${NC} state.sql did not import cleanly ($1 error line(s)): its held delta set is not trusted; every delta replays" >&2
}

# _load_migrating DB WEAVE_DIR ACCEPT — print 1 when this load migrates a
# snapshot written before the held delta set (no held-set:v1 marker over a
# non-empty catalog) and the owner has not accepted it, else 0 (wv-d41bea).
# Status 1 when the catalog cannot be listed.
_load_migrating() {
    local n ids
    n=$(sqlite3 -batch "$1" "SELECT count(*) FROM replay_held WHERE id = 'held-set:v1';" 2>/dev/null) || n=0
    if [ "${n:-0}" != 0 ] || [ "$3" = true ]; then echo 0; return 0; fi
    ids=$(wv_held_ids "$2") || { echo -e "${RED}Error: could not list the delta catalog; load not completed${NC}" >&2; return 1; }
    if [ -n "$ids" ]; then echo 1; else echo 0; fi
}

# _load_refuse_unaccounted RC IDS MIGRATING PRE_LOAD_DB — cmd_load's refusal
# when its replay left nodes the snapshot cannot account for (wv-097e17): say
# why, name the ids, record the gap, and put back the previous graph when there
# was one. The caller returns 1.
_load_refuse_unaccounted() {
    local rc="$1" ids="$2" migrating="$3" pre="$4"
    if [ "$rc" -ne 0 ]; then
        echo -e "${RED}✗ Load refused: the loaded graph could not be checked against its snapshot${NC}" >&2
    else
        echo -e "${RED}✗ Load refused: $(printf '%s\n' "$ids" | grep -c .) node(s) the snapshot and its deltas do not account for:${NC}" >&2
        printf '%s\n' "$ids" | sed 's/^/    /; s/\t/: /' >&2
        echo -e "${YELLOW}  Each is a node the committed graph does not hold, coming back from an old delta: usually one${NC}" >&2
        echo -e "${YELLOW}  pruned before tombstones existed. Check each id first (the .weave/archive, git log -S'<id>').${NC}" >&2
        echo -e "${YELLOW}  If none is live work and every writer clone has synced, stamp wv cutover, commit it, load again.${NC}" >&2
        if [ "$migrating" = 1 ]; then
            echo -e "${YELLOW}  This snapshot predates the held delta set (wv-d41bea), so no delta is known to be in it. Once every writer${NC}" >&2
            echo -e "${YELLOW}  replica has synced and each id above is checked, run: wv load --accept-unheld${NC}" >&2
        fi
        if grep -qF 'held creation, but the node is absent' <<< "$ids"; then
            echo -e "${YELLOW}  A 'held creation' id is a node the snapshot says it holds but does not (wv-ed2b49): it is not restored.${NC}" >&2
            echo -e "${YELLOW}  Check it (the .weave/archive, git log -S'<id>'). If its removal is intended: wv load --accept-unheld${NC}" >&2
        fi
    fi
    wv_load_gap "replay left nodes the snapshot does not account for"
    # A fresh zone's "previous graph" is the empty file an earlier
    # count query created: put back only a database that held a graph.
    if [ -n "$pre" ] && [ -s "$pre" ] \
        && sqlite3 -batch "$pre" "SELECT 1 FROM nodes LIMIT 1;" >/dev/null 2>&1 \
        && _load_install_db "$pre"; then
        _WV_DB_READY=""
        echo -e "${YELLOW}  The hot zone holds the graph it held before this load.${NC}" >&2
    else
        echo -e "${YELLOW}  No earlier graph to put back: the hot zone holds this unaccounted load, unacknowledged, so the writer fence refuses its dumps until a load completes.${NC}" >&2
    fi
}

# The live database is shared: a parallel SessionStart hook, the status line,
# any other wv may hold it open while a load runs. Its bytes therefore change
# only through SQLite, never by file operations (wv-f241fa). rm+mv under an open
# connection is SQLite's documented corruption path: a connection opened on the
# old inode opens "-wal" by PATH at its first read, so its next commit lands in
# the new file's WAL and is replayed over the fresh import. On 2026-09-26 the
# live graph went "malformed" that way -- its WAL's page 1 carried schema cookie
# 22 against a file at 4. Likewise cp of a WAL-mode file copies neither the
# commits still in the WAL nor a consistent image.

# _load_snapshot_db <dest> -- consistent copy of the live DB via the backup API.
_load_snapshot_db() {
    sqlite3 -cmd ".timeout 5000" "$WV_DB" ".backup '$1'" 2>/dev/null
}

# _load_install_db <tmp_db> -- make an imported database the live one.
_load_install_db() {
    local tmp_db="$1" restore_err="" out="" rc=0
    _WV_LOAD_INSTALL_WHY=""
    if [ ! -e "$WV_DB" ]; then
        mv "$tmp_db" "$WV_DB"
        return
    fi
    # The backup API writes every page under SQLite's own locks, so open
    # connections see the old database or the new one, never a mix.
    # The restore keeps the inode, so the schema stamp is cleared here rather
    # than left for db_ensure to notice.
    if restore_err=$(sqlite3 -cmd ".timeout 5000" "$WV_DB" ".restore '$tmp_db'" 2>&1 >/dev/null); then
        db_remove_file "$tmp_db"; rm -f "$WV_DB.ensured"
        return 0
    fi
    # The live file is replaced outright only when SQLite says it is corrupt: a
    # quick_check that ran and found damage, or a malformed / not-a-database
    # error. That is how a load heals a corrupt hot zone. A check that could not
    # run (locked, busy, unable to open) is unknown, not corrupt (wv-4d45e6):
    # the file is left to its holder and the load refuses (wv-908f9e, wv-800cc9;
    # without WAL a held lock blocks the check too, as on the macOS runner).
    out=$(sqlite3 -cmd ".timeout 5000" "$WV_DB" "PRAGMA quick_check;" 2>&1) || rc=$?
    case "$out" in
        *malformed*|*"not a database"*|*corrupt*) rc=0; out="damaged" ;;
    esac
    if [ "$rc" -eq 0 ] && [ "${out%%$'\n'*}" != "ok" ]; then
        rm -f "$WV_DB" "$WV_DB-wal" "$WV_DB-shm"
        mv "$tmp_db" "$WV_DB"
        return 0
    fi
    case "$restore_err$out" in
        *locked*|*busy*|*BUSY*) _WV_LOAD_INSTALL_WHY="locked" ;;
        "") _WV_LOAD_INSTALL_WHY="the restore was refused with no reason given" ;;
        *) _WV_LOAD_INSTALL_WHY="${restore_err:-$out}"; _WV_LOAD_INSTALL_WHY="${_WV_LOAD_INSTALL_WHY%%$'\n'*}" ;;
    esac
    return 1
}

# _load_v1_replay — cmd_load's v1 phase (wv-c92ac9): replay the committed v1
# SQL deltas over the imported snapshot, with tombstones held during the batch.
# Moved out of cmd_load unchanged (it shares no locals with the phases around
# it; its only output is wv_load_gap), so cmd_load reads as its phase order:
# import, migrate, v2 dispatch, v1 replay, reconcile, acknowledge.
_load_v1_replay() {
        # Delta replay — multi-agent merge
        #
        # After loading state.sql (the last full snapshot from any agent), apply
        # all delta files from .weave/deltas/ in chronological order. Each delta
        # file contains INSERT OR REPLACE / DELETE statements emitted by
        # wv_delta_changeset on a previous sync cycle (by this or another agent).
        # Replaying them brings the DB forward to the union of all agents' changes.
        #
        # Ordering: files are sorted by filename. The prefix format is
        # <epoch>-<subsec>-<seq>-..., so lexical sort preserves epoch-seconds,
        # then subsecond order, then per-process same-timestamp emission order.
        # This gives deterministic same-second replay while keeping the first
        # field compatible with the prune-epoch filter below.
        #
        # FK OFF during replay: a delta from agent B may INSERT an edge that
        # references a node only present in a later-sorted delta from agent A.
        # Disabling FK constraints for the replay batch avoids false rejections.
        # PRAGMA foreign_keys is a no-op inside a transaction, so it must be
        # applied outside any transaction wrapper.
        #
        # Prune epoch filter — LEGACY (wv-0d5e07). wv delete / wv prune no longer
        # write .weave/.prune_epoch; deletion intent now travels as `tombstones`
        # rows in state.sql, enforced by _reconcile_tombstones after replay. A
        # .prune_epoch left on disk by an older release is still honoured for the
        # per-file skip below for one release. When a causal-cutover marker exists
        # it already skips every pre-cutover no-lineage delta (a strict superset of
        # what the epoch cutoff covered), so the legacy file is migrated away;
        # otherwise it is kept and the operator is told to stamp `wv cutover`.
        # This runs regardless of whether any deltas exist so a straggler file is
        # always cleaned up once a cutover marker is in place.
        local prune_epoch=0
        if [ -f "$WEAVE_DIR/.prune_epoch" ]; then
            prune_epoch=$(cat "$WEAVE_DIR/.prune_epoch" 2>/dev/null || echo "0")
            if [ -f "$WEAVE_DIR/causal-cutover" ]; then
                rm -f "$WEAVE_DIR/.prune_epoch"
                echo -e "${YELLOW}ℹ${NC} Migrated legacy .weave/.prune_epoch → superseded by causal-cutover + tombstones" >&2
            else
                echo -e "${YELLOW}⚠${NC} .weave/.prune_epoch is legacy (wv-0d5e07) — honoured this load; stamp 'wv cutover' to retire it" >&2
            fi
        fi
        if [ -d "$WEAVE_DIR/deltas" ]; then
            local delta_files delta_count=0
            # Causal cutover marker (wv-2448dd), parsed by the shared helper.
            # `.weave/causal-cutover` is a committed operator declaration — written
            # once by `wv cutover` when every agent has synced — naming the
            # lineage_seq at which this graph became causal. Once it exists, a v1
            # SQL delta that carries no lineage statement predates the cutover and
            # must not alter any row, regardless of its filename epoch or embedded
            # updated_at (post-cutover deltas carry lineage_seq guards and still
            # replay). A delta file is SQL executed against the DB and cannot write
            # this sibling file, so the marker cannot be forged from the catalog.
            local cutover_seq=""
            cutover_seq=$(_causal_cutover_seq)
            # Applied-deltas manifest (.weave/.applied_deltas): one basename per line.
            # Keep writing it for observability, but do NOT trust it to skip replay.
            #
            # We have observed real graph regressions where state.sql and the live DB
            # fell behind deltas that the manifest effectively treated as already
            # incorporated. Full replay is idempotent by design, so correctness wins:
            # always replay every non-pruned delta on load until a stronger trust model
            # exists than mtime comparisons plus a local manifest.
            #
            # Authoritative-drop rejected (wv-c7b34e, D-4 rec-4): "drop live rows
            # absent from state.sql ∪ replayed deltas" is either a no-op or data loss.
            # The pre-flight auto_sync --force puts every live row into state.sql
            # before the rebuild, so when the flush succeeds the absent set is empty;
            # when the flush fails or is floor-guarded, the absent rows are exactly
            # the unsynced work most needing preservation. Absence is not a deletion
            # signal — deletion intent travels via the tombstones table (written by
            # cmd_delete/cmd_prune + immediate state.sql dump, enforced after replay
            # by _reconcile_tombstones) and DELETE statements in deltas.
            local manifest="$WEAVE_DIR/.applied_deltas"
            # Truncate manifest before replay. If replay fails, the manifest stays
            # empty — guaranteeing all deltas are retried on the next wv load.
            # On success, the manifest is written post-replay with the exact delta
            # basenames replayed during this load. Truncate-before is correct: the window
            # where the manifest is empty (between truncation and successful write)
            # only matters if the process is killed mid-replay, in which case we
            # want a retry anyway.
            : > "$manifest"
            # Initial iteration order is by filename; the REPLAY order is set
            # below by parsed lineage (wv-5a2627), not this lexical epoch sort.
            # A listing that cannot run is not an empty catalog (wv-8ea297):
            # cmd_load fails the load on _WV_LOAD_LISTING_FAILED.
            if ! delta_files=$(wv_delta_paths_by_name "$WEAVE_DIR/deltas" -name '*.sql'); then
                echo -e "${RED}Error: could not list the v1 deltas under $WEAVE_DIR/deltas; none were replayed${NC}" >&2
                wv_load_gap "v1 delta listing failed (wv-8ea297)"
                _WV_LOAD_LISTING_FAILED=1
                return 0
            fi
            if [ -n "$delta_files" ]; then
                local skipped=0 skipped_legacy=0 skipped_cutover=0 skipped_held=0 snapshot_max_epoch=0
                # The delta identities the loaded snapshot holds (wv-d41bea):
                # a held v1 file is skipped entirely. Read before any replay.
                local -A _v1_held=()
                local _h
                while IFS= read -r _h; do
                    [ -n "$_h" ] && _v1_held[$_h]=1
                done < <(sqlite3 -batch "$WV_DB" "SELECT substr(id, 4) FROM replay_held WHERE id LIKE 'v1:%';" 2>/dev/null)
                # The replay clock: one definition, shared with wv hotzone
                # diff, which reports it when two copies disagree (wv-8d4f7d).
                if ! declare -F wv_replay_clock_sql >/dev/null 2>&1; then
                    # shellcheck source=/dev/null
                    source "$(dirname "${BASH_SOURCE[0]}")/../lib/wv-graph-diff.sh"
                fi
                snapshot_max_epoch=$(sqlite3 "$WV_DB" "$(wv_replay_clock_sql main)" 2>/dev/null || echo "0")
                # Collect replayable delta paths into an array, then replay in a
                # single batched sqlite3 call instead of N subprocesses.
                local -a new_deltas=()
                local -a new_names=()
                # wv-5a2627: sort survivors by the lineage each delta carries.
                # Key fields are joined by US (0x1f) — NOT a tab: `read`/`sort`
                # with an IFS-whitespace delimiter collapse an empty actor field
                # and shift the path out of position. The header read runs once
                # per SURVIVING delta (after the skips), not once per file.
                local -a _replay_keys=()
                local _US=$'\x1f'
                # Every file read once, by one process (wv-12dce0): the flags
                # below were three greps and a head per file. The classifier
                # must answer for every path; if it cannot, nothing replays and
                # the load says so, as a failed replay does (the manifest stays
                # empty, so the next load retries every delta).
                local _classified _c_legacy _c_stmt _c_garbage _c_head _replay_key
                if ! _classified=$(printf '%s\n' "$delta_files" | _delta_classify) \
                    || [ "$(printf '%s\n' "$_classified" | wc -l)" -ne "$(printf '%s\n' "$delta_files" | wc -l)" ]; then
                    echo -e "${YELLOW}⚠ Delta classification failed — no delta replayed; will retry on next load${NC}" >&2
                    wv_load_gap "v1 delta classification failed"
                    _classified=""
                fi
                while IFS=$'\x1f' read -r delta _c_legacy _c_stmt _c_garbage _c_head; do
                    [ -n "$delta" ] || continue
                    if [ -s "$delta" ]; then
                        # bash builtins replace basename + grep -oP subprocesses
                        local delta_name delta_ts
                        delta_name="${delta##*/}"
                        delta_ts="${delta_name%%-*}"
                        # Prune epoch filter
                        if [ "$delta_ts" -le "$prune_epoch" ] 2>/dev/null; then
                            skipped=$((skipped + 1))
                            continue
                        fi
                        # Legacy back-catalog delta guard: pre-wv-875c72 node
                        # deltas used unconditional INSERT OR REPLACE. If such a
                        # delta predates the loaded checkpoint, replaying it can
                        # revert newer state.sql. Current generated deltas use
                        # ON CONFLICT with a freshness WHERE and stay replayable.
                        if [ "$_c_legacy" = 1 ] \
                            && [ "${delta_ts:-0}" -le "${snapshot_max_epoch:-0}" ] 2>/dev/null; then
                            skipped_legacy=$((skipped_legacy + 1))
                            continue
                        fi
                        # Pre-validate: a valid delta has at least one replayable
                        # SQL statement. A file whose only content is comment lines
                        # is an intentional no-op — the changeset generator emits
                        # "-- no-op UPDATE on node/edge ..." (wv-delta.sh) when an
                        # UPDATE would change nothing — so it is benign and skipped
                        # silently. The benign set also covers the wv-5a2627
                        # `/* weave-lineage seq=N actor=A */` block-comment header:
                        # auto_sync now drops a header-only no-op before commit
                        # (wv-253abd), but consumer catalogs may already hold one,
                        # and it must skip silently rather than warn on every load.
                        # Only non-comment, non-blank garbage (e.g. a file truncated
                        # mid-fsync) is genuinely corrupt.
                        if [ "$_c_stmt" != 1 ]; then
                            if [ "$_c_garbage" = 1 ]; then
                                echo -e "${YELLOW}⚠ Skipped corrupt delta: ${delta_name}${NC}" >&2
                                wv_load_gap "v1 corrupt delta skipped: ${delta_name}"
                            fi
                            continue
                        fi
                        # Parse the lineage header (wv-5a2627) up front:
                        # `/* weave-lineage seq=<n> actor=<a> */` on line 1, emitted
                        # by wv_delta_changeset iff seq>0 -- i.e. for every genuine
                        # post-cutover emission. No header (legacy / pre-lineage /
                        # hand-written) sorts first at seq 0; path is the final
                        # tie-break so the old back-catalog keeps its filename-epoch
                        # order and same-lineage emissions stay deterministic.
                        local _hl _lseq _lactor _has_lineage_header=0
                        _hl="$_c_head"
                        if [ "${_hl#/\* weave-lineage seq=}" != "$_hl" ]; then
                            _has_lineage_header=1
                            _lseq=${_hl#/\* weave-lineage seq=}
                            _lactor=${_lseq#* actor=}
                            _lactor=${_lactor% \*/}
                            _lseq=${_lseq%% actor=*}
                        else
                            _lseq=0; _lactor=
                        fi
                        case "$_lseq" in ''|*[!0-9]*) _lseq=0 ;; esac
                        # Pre-cutover back-catalog guard (wv-2448dd): with the
                        # causal cutover marker in place, a delta with no lineage
                        # header was emitted before the graph became causal, and is
                        # skipped regardless of filename epoch or embedded timestamp.
                        # The classifier is the SAME structural signal the ordering
                        # above already trusts -- not a whole-file grep for the
                        # substring "lineage_seq=". A body-wide grep also matches
                        # that substring appearing inside a quoted node text or
                        # metadata VALUE (this epic's own nodes describe the feature
                        # in prose), which would misclassify a genuinely pre-cutover,
                        # unguarded delta as post-cutover and let it replay.
                        if [ -n "$cutover_seq" ] && [ "$_has_lineage_header" -eq 0 ]; then
                            skipped_cutover=$((skipped_cutover + 1))
                            continue
                        fi
                        # Held by the snapshot (wv-d41bea): after the cutover
                        # guard, so a pre-cutover file keeps its own reason.
                        if [ -n "${_v1_held[$delta_name]:-}" ]; then
                            skipped_held=$((skipped_held + 1))
                            continue
                        fi
                        printf -v _replay_key '%018d%s%s%s%s%s%s' "$_lseq" "$_US" "$_lactor" "$_US" "$delta" "$_US" "$delta_name"
                        _replay_keys+=("$_replay_key")
                        delta_count=$((delta_count + 1))
                    fi
                done <<< "$_classified"
                if [ "$delta_count" -gt 0 ]; then
                    # Materialise the lineage-ordered replay list (wv-5a2627):
                    # numeric on seq, then actor, then path.
                    local _k_seq _k_actor _k_path _k_name
                    while IFS=$'\x1f' read -r _k_seq _k_actor _k_path _k_name; do
                        [ -n "$_k_path" ] || continue
                        new_deltas+=("$_k_path")
                        new_names+=("$_k_name")
                    done < <(printf '%s\n' "${_replay_keys[@]}" | LC_ALL=C sort -t$'\x1f' -k1,1 -k2,2 -k3,3)
                    # Single batched sqlite3 call: wrap FK toggle + all deltas in one
                    # transaction — per-statement auto-commit costs ~1 fsync each;
                    # a single transaction reduces N commits to 1.
                    #
                    # .bail on: abort on first error and return non-zero exit code,
                    # which rolls back the transaction and prevents partial replay.
                    # Manifest is only written after this succeeds.
                    #
                    # No FTS filter: wv_delta_changeset never emits nodes_fts or
                    # sqlite_sequence rows. Filtering multiline SQL by line prefix
                    # is unsafe against data values that start with those strings.
                    local replay_rc=0
                    # The guard below names the lineage columns and tombstones, so
                    # it is emitted only where the imported database has them: a
                    # pre-lineage state.sql is migrated after replay, and a guard
                    # naming absent columns aborted its whole replay (wv-c14ccf).
                    # Such a database holds no tombstone to honour.
                    local _tomb_guard=0
                    [ "$(sqlite3 -batch "$WV_DB" "SELECT
                        (SELECT count(*) FROM pragma_table_info('nodes') WHERE name IN ('lineage_seq','lineage_actor'))
                      + (SELECT count(*) FROM pragma_table_info('edges') WHERE name IN ('lineage_seq','lineage_actor'))
                      + (SELECT count(*) FROM pragma_table_info('tombstones') WHERE name IN ('lineage_seq','lineage_actor'));" 2>/dev/null)" = 6 ] \
                        && _tomb_guard=1
                    {
                        echo ".bail on"
                        echo "PRAGMA foreign_keys = OFF;"
                        # Tombstones hold during replay, not only after it
                        # (wv-c14ccf): a write to a node or edge its tombstone
                        # dominates (lineage 0, or (seq, actor) at or below the
                        # tombstone's, the _reconcile_tombstones rule) is a no-op,
                        # so a tombstoned node's old close never reaches the
                        # close-policy trigger. Session-scoped TEMP triggers.
                        [ "$_tomb_guard" = 1 ] && cat <<'GUARD'
CREATE TEMP TRIGGER _wv_replay_tomb_node_ins BEFORE INSERT ON main.nodes
WHEN EXISTS (SELECT 1 FROM tombstones t WHERE t.kind = 'node' AND t.id = NEW.id
    AND (COALESCE(NEW.lineage_seq, 0) = 0
         OR (NEW.lineage_seq, COALESCE(NEW.lineage_actor, '')) <= (t.lineage_seq, t.lineage_actor)))
BEGIN SELECT RAISE(IGNORE); END;
CREATE TEMP TRIGGER _wv_replay_tomb_node_upd BEFORE UPDATE ON main.nodes
WHEN EXISTS (SELECT 1 FROM tombstones t WHERE t.kind = 'node' AND t.id = NEW.id
    AND (COALESCE(NEW.lineage_seq, 0) = 0
         OR (NEW.lineage_seq, COALESCE(NEW.lineage_actor, '')) <= (t.lineage_seq, t.lineage_actor)))
BEGIN SELECT RAISE(IGNORE); END;
CREATE TEMP TRIGGER _wv_replay_tomb_edge_ins BEFORE INSERT ON main.edges
WHEN EXISTS (SELECT 1 FROM tombstones t WHERE t.kind = 'edge'
    AND t.id = NEW.source || ':' || NEW.target || ':' || NEW.type
    AND (COALESCE(NEW.lineage_seq, 0) = 0
         OR (NEW.lineage_seq, COALESCE(NEW.lineage_actor, '')) <= (t.lineage_seq, t.lineage_actor)))
BEGIN SELECT RAISE(IGNORE); END;
GUARD
                        echo "BEGIN;"
                        cat "${new_deltas[@]}"
                        echo "COMMIT;"
                        echo "PRAGMA foreign_keys = ON;"
                    } | sqlite3 "$WV_DB" || replay_rc=$?
                    if [ "$replay_rc" -ne 0 ]; then
                        # state.sql was already imported and the DB is valid.
                        # Warn but continue — returning non-zero here would cause
                        # callers that check $? to treat a successful load as failed.
                        # Don't update manifest: failed deltas will be retried on the
                        # next wv load (manifest was truncated to empty at line 601,
                        # so all deltas re-qualify if this load fails).
                        echo -e "${YELLOW}⚠ Delta replay failed (rc=$replay_rc) — will retry on next load${NC}" >&2
                        wv_load_gap "v1 replay rolled back (rc=$replay_rc)"
                        sqlite3 "$WV_DB" "PRAGMA foreign_keys = ON;" 2>/dev/null || true
                    else
                        # Manifest written only after successful replay
                        printf '%s\n' "${new_names[@]}" >> "$manifest"
                        # Reset the change log after replay: the INSERT/UPDATE statements
                        # fired the triggers, so _warp_changes now contains every
                        # replayed operation. Without this reset, the next auto_sync
                        # would emit a delta containing all of them — snowballing the
                        # same changes across all agents indefinitely. The load itself
                        # already succeeded (state.sql imported, replay applied), so a
                        # drain failure here doesn't undo that -- but it must not pass
                        # silently given exactly what it risks.
                        wv_delta_reset "$WV_DB" || echo -e "${YELLOW}⚠ Post-replay change tracker drain failed — next sync may re-emit replayed changes${NC}" >&2
                        # Re-derive nodes_fts AFTER replay, not only before it.
                        #
                        # db_rebuild_fts ran earlier against the state.sql import, so
                        # the index was consistent at that point. Replay then applies
                        # INSERT OR REPLACE INTO nodes. For a TEXT-PRIMARY-KEY table
                        # the rowid is implicit, so REPLACE deletes the conflicting
                        # row (new rowid) — and SQLite only fires DELETE triggers for
                        # that implicit delete when recursive_triggers is ON, which it
                        # is not (it is set nowhere in this codebase). So nodes_ad
                        # never runs, nodes_ai does, and every replaced node strands an
                        # orphaned nodes_fts entry at its old rowid.
                        #
                        # Orphans are invisible to both PRAGMA integrity_check and
                        # FTS5 'integrity-check' — they surface only later, as
                        # SQLITE_CORRUPT from the nodes_au sync trigger on ANY
                        # UPDATE to nodes, which takes out wv done graph-wide
                        # (wv-44993d 2026-08-08, again 2026-08-27; root cause wv-d2e6c6).
                        #
                        # 'rebuild' re-derives from nodes for an external-content
                        # table, so it discards orphans outright. Idempotent, and only
                        # paid when deltas actually replayed.
                        db_rebuild_fts || return 1
                        echo -e "${GREEN}✓${NC} Replayed $delta_count delta(s)" >&2
                    fi
                fi
                sqlite3 "$WV_DB" "PRAGMA foreign_keys = ON;" 2>/dev/null || true
                if [ "$skipped" -gt 0 ]; then
                    echo -e "${YELLOW}ℹ${NC} Skipped $skipped pre-prune delta(s)" >&2
                fi
                if [ "$skipped_legacy" -gt 0 ]; then
                    echo -e "${YELLOW}ℹ${NC} Skipped $skipped_legacy legacy pre-checkpoint delta(s)" >&2
                fi
                if [ "$skipped_cutover" -gt 0 ]; then
                    echo -e "${YELLOW}ℹ${NC} Skipped $skipped_cutover pre-cutover delta(s) (causal cutover @ lineage_seq $cutover_seq)" >&2
                fi
                if [ "$skipped_held" -gt 0 ]; then
                    echo -e "${YELLOW}ℹ${NC} Skipped $skipped_held delta(s) the snapshot already holds" >&2
                fi
            fi
        fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_load — Load database from git layer
# ═══════════════════════════════════════════════════════════════════════════

cmd_load() {
    # --if-changed (session start, wv-4dc121): skip the rebuild when the hot
    # zone's load receipt says the database already holds this .weave/
    # (scripts/lib/wv-load-receipt.sh). Any other argument is ignored, as before.
    local if_changed=false accept_unheld=false _arg
    for _arg in "$@"; do
        case "$_arg" in
            --if-changed) if_changed=true ;;
            # After the owner has checked each id a migrating load named
            # (R-q3 on wv-d41bea): accept the nodes the replay adds.
            --accept-unheld) accept_unheld=true ;;
        esac
    done
    # A rebuild without FTS5 would import state.sql's FTS tables as errors and
    # swap in a graph every write then fails on (wv-649510).
    db_require_fts5 || return 1
    # Snapshot of the graph as it was before the replace, for the dropped-node
    # diff at the end. Cleanup traps capture paths before these locals expire.
    local pre_load_db=""
    # Security: create hot zone 0700 so sibling users cannot read state, in a
    # base no other user controls (see wv-db.sh db_init; same rationale).
    local prev_umask
    prev_umask=$(umask)
    umask 077
    if ! hot_zone_ensure "$WV_HOT_ZONE"; then
        umask "$prev_umask"
        return 1
    fi
    db_harden_mode 700 "$WV_HOT_ZONE"
    umask "$prev_umask"

    if [ "$if_changed" = true ] && [ -f "$WEAVE_DIR/state.sql" ] \
        && wv_receipt_current "$WEAVE_DIR" "$WV_DB"; then
        echo -e "${GREEN}✓${NC} Hot zone already holds $WEAVE_DIR (load receipt current); rebuild skipped" >&2
        _load_finish
        return
    fi

    # Pre-flight: flush live DB → state.sql before loading to prevent status
    # regression when in-session wv done closures were throttled and not yet synced.
    # A silent failure here is the status regression this flush exists to prevent,
    # so the warning has to reach the operator before state.sql is replayed over it.
    # --bundle: writes reach only deltas (wv-8595fb), and the guards below
    # compare state.sql with the live database.
    auto_sync_or_warn --force --bundle

    # The receipt describes the database this load is about to replace: drop
    # it, and record the inputs this load reads, for the new receipt at the end.
    wv_receipt_clear
    local _receipt_state="" _receipt_catalog=""
    if [ -f "$WEAVE_DIR/state.sql" ]; then
        _receipt_state=$(_wv_receipt_sha < "$WEAVE_DIR/state.sql") || _receipt_state=""
        _receipt_catalog=$( (set -o pipefail; wv_receipt_catalog_listing "$WEAVE_DIR" | _wv_receipt_sha) ) \
            || _receipt_catalog=""
    fi

    if [ -f "$WEAVE_DIR/state.sql" ]; then
        # Atomic load: import to temp DB first, validate, then replace
        local tmp_db=$(mktemp "$WV_HOT_ZONE/.brain.db.XXXXXX")
        _wv_exit_trap "$(printf 'db_remove_file %q' "$tmp_db")"

        # Import ignoring non-zero exit: sqlite3 exits 1 on benign runtime errors
        # (e.g. malformed JSON in a generated column during INSERT) even when all
        # rows are imported. Validate the DB state instead of trusting the exit code.
        # The compactions this load runs under are read BEFORE state.sql: one a
        # pull adds meanwhile stays unrecorded, so the writer fence errs toward
        # refusing (wv-aac412).
        local _load_epochs
        _load_epochs=$(wv_compaction_epochs "$WEAVE_DIR") || _load_epochs=""
        # The catalog this attempt reads, digested in the background while
        # state.sql imports, and awaited before any delta is read (wv-4e35c0).
        # The same digest after the load is the acknowledgement's race check.
        WV_LOAD_GAPS=()
        local _ack_digest_file _ack_digest_pid _ack_before=""
        _ack_digest_file=$(mktemp "$WV_HOT_ZONE/.load-digest.XXXXXX")
        _wv_exit_trap "$(printf 'db_remove_file %q; rm -f -- %q 2>/dev/null' "$tmp_db" "$_ack_digest_file")"
        wv_load_catalog_digest "$WEAVE_DIR" > "$_ack_digest_file" 2>/dev/null &
        _ack_digest_pid="$!"
        # Import errors are counted, not shown: they are often benign (see
        # above), but a snapshot that did not import cleanly cannot vouch for
        # the deltas it records holding (wv-d41bea), so the held set is voided
        # after the migrations below and every delta replays, as before it.
        local _import_err _import_errs=0
        _import_err=$(mktemp "$WV_HOT_ZONE/.import-err.XXXXXX") || return 1
        strip_unistr < "$WEAVE_DIR/state.sql" | sqlite3 "$tmp_db" 2>"$_import_err"; true
        _import_errs=$(grep -c . "$_import_err" 2>/dev/null) || _import_errs=0
        rm -f -- "$_import_err"
        if sqlite3 "$tmp_db" "SELECT COUNT(*) FROM nodes;" >/dev/null 2>&1; then
            # Validate edges table exists and has data
            local edge_count
            edge_count=$(sqlite3 "$tmp_db" "SELECT COUNT(*) FROM edges;" 2>/dev/null || echo "-1")
            if [ "$edge_count" = "-1" ]; then
                # REFUSED, not warned. This used to print a warning and then
                # replace the live database anyway, so a state.sql missing a
                # graph table installed a database that loaded clean, passed
                # doctor, and then failed every sync and every commit-refs for
                # the life of that hot zone. The load is atomic by construction
                # -- import to a temp database, validate, then replace -- and a
                # missing graph table is exactly what validation is for.
                db_remove_file "$tmp_db"
                _wv_exit_trap
                echo -e "${RED}Error: edges table missing or corrupt in state.sql — refusing to load${NC}" >&2
                echo -e "${YELLOW}  The existing database is untouched. A snapshot without a graph table${NC}" >&2
                echo -e "${YELLOW}  cannot sync or persist commit-refs, so installing it would trade a${NC}" >&2
                echo -e "${YELLOW}  readable database for a silently broken one.${NC}" >&2
                echo -e "${YELLOW}  Regenerate the snapshot from a healthy clone, or run wv sync --gh to rebuild.${NC}" >&2
                return 1
            elif [ "$edge_count" = "0" ]; then
                local node_count
                node_count=$(sqlite3 "$tmp_db" "SELECT COUNT(*) FROM nodes;" 2>/dev/null || echo "0")
                if [ "$node_count" -gt 2 ]; then
                    echo -e "${YELLOW}Warning: ${node_count} nodes but 0 edges — possible data loss${NC}" >&2
                    echo -e "${YELLOW}  Consider running wv sync --gh to rebuild edges.${NC}" >&2
                fi
            fi
            # Stale state guard: warn if node count drops significantly
            local new_count old_count
            new_count=$(sqlite3 "$tmp_db" "SELECT COUNT(*) FROM nodes;" 2>/dev/null || echo "0")
            old_count=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM nodes;" 2>/dev/null || echo "0")
            if [ "$old_count" -gt 5 ] && [ "$new_count" -gt 0 ]; then
                local drop_pct=$(( (old_count - new_count) * 100 / old_count ))
                if [ "$drop_pct" -gt 50 ]; then
                    echo -e "${YELLOW}⚠ Warning: node count drops from ${old_count} → ${new_count} (${drop_pct}% loss)${NC}" >&2
                    echo -e "${YELLOW}  state.sql may be stale. Existing DB kept as backup: ${WV_DB}.bak${NC}" >&2
                    _load_snapshot_db "${WV_DB}.bak" || true
                fi
            fi
            # Status regression guard: warn if state.sql has more active nodes than current DB
            # This catches the case where wv done closures happened after the last wv sync
            local new_active old_done new_done
            new_active=$(sqlite3 "$tmp_db" "SELECT COUNT(*) FROM nodes WHERE status='active';" 2>/dev/null || echo "0")
            old_done=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM nodes WHERE status='done';" 2>/dev/null || echo "0")
            new_done=$(sqlite3 "$tmp_db" "SELECT COUNT(*) FROM nodes WHERE status='done';" 2>/dev/null || echo "0")
            if [ "$old_done" -gt "$new_done" ]; then
                local lost=$(( old_done - new_done ))
                echo -e "${YELLOW}⚠ Warning: state.sql has ${lost} fewer 'done' node(s) than current DB${NC}" >&2
                echo -e "${YELLOW}  Recent wv done closures may not have been synced — run wv sync before wv load${NC}" >&2
                echo -e "${YELLOW}  Current DB backed up: ${WV_DB}.bak${NC}" >&2
                _load_snapshot_db "${WV_DB}.bak" || true
            fi

            # Keep the pre-load graph aside so the drop diff below has something
            # to compare against. It is the whole database rather than an id list
            # because the comparison is then one ATTACH and one query, and the
            # copy is on tmpfs. Removed unconditionally once the diff has run.
            if [ -e "$WV_DB" ]; then
                pre_load_db=$(mktemp "$WV_HOT_ZONE/.preload.db.XXXXXX")
                _load_snapshot_db "$pre_load_db" || { db_remove_file "$pre_load_db"; pre_load_db=""; }
            fi

            # Validation passed, replace existing DB
            if ! _load_install_db "$tmp_db"; then
                db_remove_file "$tmp_db" "$pre_load_db"
                _wv_exit_trap
                if [ "${_WV_LOAD_INSTALL_WHY:-locked}" = "locked" ]; then
                    echo -e "${RED}Error: the live database stayed locked; it was not replaced${NC}" >&2
                    echo -e "${YELLOW}  Another wv process held it past the timeout. Retry wv load.${NC}" >&2
                else
                    echo -e "${RED}Error: the live database could not be replaced or checked; it was left as it is${NC}" >&2
                    echo -e "${YELLOW}  SQLite: ${_WV_LOAD_INSTALL_WHY}${NC}" >&2
                fi
                return 1
            fi
            _WV_DB_READY=""   # a new DB: db_ensure must migrate it again
            # Hand the EXIT trap over from the temp import to the pre-load
            # snapshot: the migration and strict-v2-replay paths below both
            # return early, and without this the snapshot outlives them in the
            # hot zone.
            _wv_exit_trap "$(printf 'db_remove_file %q' "$pre_load_db")"
        else
            db_remove_file "$tmp_db"
            _wv_exit_trap
            echo -e "${RED}Error: state.sql is corrupt, keeping existing database${NC}" >&2
            return 1
        fi
        
        # Re-apply performance pragmas (scaled to system RAM, capped to hot zone)
        validate_hot_size
        local pragmas
        read -r WV_CACHE WV_MMAP <<< "$(select_pragmas)"
        local max_pages=$(( WV_HOT_SIZE * 256 ))
        sqlite3 "$WV_DB" <<EOF >/dev/null
PRAGMA journal_mode = WAL;
PRAGMA busy_timeout = 5000;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
PRAGMA cache_size = $WV_CACHE;
PRAGMA mmap_size = $WV_MMAP;
PRAGMA temp_store = MEMORY;
PRAGMA max_page_count = $max_pages;
EOF
        # Migrate old schema if needed (adds weight/context/created_at to edges)
        db_migrate_edges
        # Migrate alias column (Sprint 3)
        db_migrate_alias
        # Migrate to virtual columns (Tier 1)
        db_migrate_virtual_columns
        # Migrate writer lineage (epic delta-causality). Must run before delta
        # replay below: replay orders and guards on these columns, and a state.sql
        # written by an older release carries neither.
        #
        # Propagated explicitly: replay below orders on these columns, and
        # continuing past a migration that could not establish them is how a
        # load reports success over a database that cannot sync.
        db_migrate_lineage || return 1
        _load_void_held "${_import_errs:-0}"
        # Migrate quality policy tables + trigger (language-aware thresholds, exempt paths).
        # Triggers are excluded from state.sql selective dump and must be reinstalled on load.
        db_migrate_policy_tables
        db_migrate_language_trigger
        db_migrate_quality_exempt
        db_migrate_test_results
        # MUST run last among policy migrations — authoritative trigger via emitter.
        db_migrate_test_gate
        # Rebuild FTS index from node data (selective dump excludes FTS tables)
        db_rebuild_fts || return 1
        # Initialize delta change tracking on the freshly loaded DB (idempotent).
        # Triggers are not stored in state.sql (selective dump excludes them),
        # so they must be reinstalled after every load. Without them local
        # changes are never captured, so a failed install fails the load.
        if ! wv_delta_init "$WV_DB"; then
            echo -e "${RED}Error: could not install delta change tracking on $WV_DB${NC}" >&2
            return 1
        fi

        # Delta v2 CAS replay (wv-ba9dc8) — runs BEFORE the v1 SQL replay so the
        # lineage it stamps is already in place when the lineage-guarded v1
        # statements run (they become no-ops for anything v2 advanced). The
        # writer defaults on post-cutover (S4 wv-806a6b); a pre-cutover catalog
        # carries no sidecars, so this is a no-op there.
        if wait "$_ack_digest_pid"; then
            _ack_before=$(cat "$_ack_digest_file" 2>/dev/null)
        fi
        rm -f "$_ack_digest_file"
        wv_load_attempt_begin "$WV_DB" >/dev/null 2>&1 \
            || wv_load_gap "load attempt could not be recorded"
        # The node ids state.sql imported, before any replay, for the account
        # check after it (wv-097e17). An unread list is a failed load, never an
        # empty snapshot (wv-4d45e6).
        local _snap_ids
        _snap_ids=$(mktemp "$WV_HOT_ZONE/.load-snapids.XXXXXX") || return 1
        _wv_exit_trap "$(printf 'db_remove_file %q; rm -f -- %q 2>/dev/null' "$pre_load_db" "$_snap_ids")"
        if ! sqlite3 -batch "$WV_DB" "SELECT id FROM nodes ORDER BY id;" > "$_snap_ids"; then
            echo -e "${RED}Error: could not read the imported snapshot's node ids; load not completed${NC}" >&2
            return 1
        fi
        # The committed projection is part of what must load (wv-bb8255): a
        # node nodes.jsonl holds that the load leaves out, with no tombstone or
        # delete, is named below even when state.sql never delivered it (a row
        # that did not import, a projection ahead of its snapshot).
        if [ -s "$WEAVE_DIR/nodes.jsonl" ]; then
            jq -r '.id // empty' "$WEAVE_DIR/nodes.jsonl" >> "$_snap_ids" 2>/dev/null || {
                echo -e "${RED}Error: could not read the committed nodes.jsonl ids; load not completed${NC}" >&2
                return 1
            }
        fi
        # A snapshot without the held-set:v1 marker, over a non-empty catalog,
        # was written before the held delta set (wv-d41bea): this load migrates it.
        local _migrating
        _migrating=$(_load_migrating "$WV_DB" "$WEAVE_DIR" "$accept_unheld") || return 1
        if ! _delta_v2_replay "$WEAVE_DIR" "$WV_DB"; then
            echo -e "${RED}Error: Delta v2 replay or node search index rebuild failed${NC}" >&2
            # Strict refused the catalog after the snapshot was installed: put
            # back the graph this hot zone held before the load rather than
            # leave the snapshot without its deltas (wv-1446ed).
            if [ "${WV_DELTA_V2_STRICT:-0}" = "1" ] && [ -n "${pre_load_db:-}" ] && [ -s "$pre_load_db" ]; then
                if _load_install_db "$pre_load_db"; then
                    _WV_DB_READY=""
                    echo -e "${YELLOW}  The hot zone holds the graph it held before this load; nothing from this catalog was installed.${NC}" >&2
                else
                    echo -e "${YELLOW}  The previous graph could not be put back: the hot zone holds the snapshot without its deltas. Run wv load without WV_DELTA_V2_STRICT to finish it.${NC}" >&2
                fi
            else
                echo -e "${YELLOW}  The hot zone holds the snapshot without its deltas (no earlier graph to put back). Run wv load without WV_DELTA_V2_STRICT to finish it.${NC}" >&2
            fi
            return 1
        fi

        # Delta replay — multi-agent merge: the v1 SQL back-catalog, after the
        # v2 dispatch above and before the tombstone reconcile below (wv-c92ac9).
        # Fenced so it cannot apply a write the v2 replay refused (wv-20c98c).
        # The phase reports a listing it could not run through a flag, not
        # its status, so errexit inside it stays as it was (wv-8ea297).
        _WV_LOAD_LISTING_FAILED=""
        _v2_fence_snapshot "$WV_DB"
        _load_v1_replay
        _v2_fence_restore "$WV_DB"
        if [ -n "$_WV_LOAD_LISTING_FAILED" ]; then
            echo -e "${YELLOW}  The hot zone holds the snapshot without its v1 deltas; run wv load again once the listing works.${NC}" >&2
            return 1
        fi

        # Enforce cross-machine deletion tombstones AFTER both delta blocks: the
        # v1 catalog may have resurrected a node/edge that a delete recorded a
        # tombstone for. Runs unconditionally (a tombstone can arrive via state.sql
        # with no deltas present) and is idempotent.
        _reconcile_tombstones "$WV_DB" || return 1

        # Every node the replay added or removed must be accounted for
        # (wv-097e17, judge panel q3: refuse, name the ids, exit non-zero).
        # Printing Loaded over such a graph let pruned nodes return as live
        # work in every fresh clone of a repository with no cutover marker.
        local _unaccounted _ua_rc=0
        _unaccounted=$(_load_unaccounted_nodes "$WV_DB" "$_snap_ids" "$WEAVE_DIR/deltas" "$_migrating") || _ua_rc=$?
        local _held_absent
        _held_absent=$(_load_held_absent "$WV_DB") || _ua_rc=2
        if [ -n "$_held_absent" ] && [ "$accept_unheld" = true ]; then
            _load_accept_held_absent "$WV_DB" "$_held_absent" || _ua_rc=2
            _held_absent=""
        fi
        [ -n "$_held_absent" ] && _unaccounted=$(printf '%s\n%s\n' "$_unaccounted" "$_held_absent" | grep -v '^$')
        rm -f -- "$_snap_ids"
        if [ "$_ua_rc" -ne 0 ] || [ -n "$_unaccounted" ]; then
            _load_refuse_unaccounted "$_ua_rc" "$_unaccounted" "$_migrating" "${pre_load_db:-}"
            return 1
        fi

        # This database now holds the state.sql of every compaction read above,
        # so its own dumps pass the writer fence (wv-aac412). A failed record
        # leaves the fence closed, which only refuses dumps until the next load.
        wv_compaction_mark_absorbed "$WV_DB" "$_load_epochs" || true

        # Close the load attempt (wv-4e35c0): an acknowledgement only when
        # every input applied and the catalog did not move underneath. A failed
        # attempt is reported once; the warnings above already named each gap.
        local _ack_reasons
        if ! _ack_reasons=$(wv_load_attempt_finish "$WV_DB" "$WEAVE_DIR" "$_ack_before" 2>&1 >/dev/null); then
            echo -e "${YELLOW}ℹ${NC} Load not acknowledged: ${_ack_reasons:-could not record the attempt}" >&2
        elif ! wv_held_sync "$WV_DB" "$WEAVE_DIR"; then
            # Unrecorded, the held set only stays smaller: later loads replay more.
            echo -e "${YELLOW}⚠${NC} Could not record the held delta set; the next load replays deltas this graph holds" >&2
        fi

        # AFTER the replay and the tombstone pass, so a node the deltas restore
        # or a delete intentionally removed is not reported as lost. What is left
        # was live, is gone, and nothing durable records why.
        if [ -n "${pre_load_db:-}" ]; then
            _load_report_dropped_nodes "$WV_DB" "$pre_load_db"
            db_remove_file "$pre_load_db"
            pre_load_db=""
            _wv_exit_trap
        fi

        echo -e "${GREEN}✓${NC} Loaded from $WEAVE_DIR/state.sql" >&2
    else
        # Initialize delta change tracking (idempotent)
        if ! db_init || ! wv_delta_init "$WV_DB"; then
            echo -e "${RED}Error: could not initialise the Weave database at $WV_DB${NC}" >&2
            return 1
        fi
        echo -e "${YELLOW}No state.sql found, initialized empty database${NC}" >&2
    fi

    _load_finish || return 1

    # The receipt (wv-4dc121), only when state.sql and the catalog are still
    # the ones read before the import: a pull or another zone's sync landing
    # mid-load leaves none, and the next --if-changed load runs in full.
    if [ -n "$_receipt_state" ] && [ -n "$_receipt_catalog" ]; then
        local _receipt_now
        if _receipt_now=$(wv_receipt_inputs "$WEAVE_DIR" "$WV_DB") \
            && [ "${_receipt_now%% *}" = "$_receipt_state" ] \
            && [ "$(cut -d' ' -f2 <<<"$_receipt_now")" = "$_receipt_catalog" ]; then
            wv_receipt_write "$WEAVE_DIR" "$WV_DB" "$_receipt_catalog"
        fi
    fi
}

# _load_finish -- what every load ends with, the skipped rebuild too: quality
# adjudications and configuration from .weave/, the idempotent trails
# migrations, and the session-start activity snapshot.
_load_finish() {
    if ! _quality_adjudications_import; then
        echo -e "${RED}Error: failed to restore quality adjudications${NC}" >&2
        return 1
    fi

    # Seed metadata.trails[0] from any legacy metadata.breadcrumbs (trails epic D1).
    # Runs after delta replay so it also covers nodes brought in by deltas.
    # Idempotent: only acts where breadcrumbs is present and trails is absent;
    # non-destructive (the legacy breadcrumbs key is left intact for one release).
    _migrate_trails_seed

    # Rename the legacy .weave/breadcrumbs.md rendered file to trails.md (D1).
    _migrate_trails_file

    # Load quality exemptions from .weave/quality.toml (if present) into brain.db.
    _load_quality_config

    # Save session start snapshot for activity summary
    _save_session_snapshot
}

# _migrate_trails_seed — back-fill metadata.trails[] from legacy metadata.breadcrumbs.
# Set-based UPDATE (one statement, no per-node loop). json(json_extract(...))
# re-parses the extracted object so json_array embeds it as an object element,
# not a quoted string. Safe to run on every load.
_migrate_trails_seed() {
    db_query "
        UPDATE nodes
        SET metadata = json_set(metadata, '\$.trails', json_array(json(json_extract(metadata, '\$.breadcrumbs'))))
        WHERE json_extract(metadata, '\$.breadcrumbs') IS NOT NULL
          AND json_extract(metadata, '\$.trails') IS NULL;
    " 2>/dev/null || true
}

# _migrate_trails_file — rename the legacy rendered file .weave/breadcrumbs.md to
# .weave/trails.md (trails epic D1). Only acts when the legacy file exists and the
# new file does not, so it is idempotent and never clobbers a fresh trails.md.
# Guarded by _should_persist_weave_state so it never materializes WEAVE_DIR for
# uninitialized repos or hooks running from $HOME.
_migrate_trails_file() {
    _should_persist_weave_state || return 0
    local legacy="$WEAVE_DIR/breadcrumbs.md"
    local current="$WEAVE_DIR/trails.md"
    if [ -f "$legacy" ] && [ ! -f "$current" ]; then
        mv "$legacy" "$current" 2>/dev/null || true
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_clean_ghosts — Delete ghost edges referencing non-existent nodes
# ═══════════════════════════════════════════════════════════════════════════

cmd_clean_ghosts() {
    local dry_run=false

    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) dry_run=true ;;
        esac
        shift
    done

    # Count ghost edges
    local ghost_count
    ghost_count=$(db_query "
        SELECT COUNT(*) FROM edges
        WHERE source NOT IN (SELECT id FROM nodes)
        OR target NOT IN (SELECT id FROM nodes);
    ") || return 1

    if [ "$ghost_count" -eq 0 ]; then
        echo "No ghost edges found."
        return 0
    fi

    if [ "$dry_run" = true ]; then
        echo -e "${YELLOW}Would delete $ghost_count ghost edge(s):${NC}"
        db_query "
            SELECT e.source, e.type, e.target FROM edges e
            WHERE e.source NOT IN (SELECT id FROM nodes)
            OR e.target NOT IN (SELECT id FROM nodes);
        " | while IFS='|' read -r src etype tgt; do
            echo "  $src --[$etype]--> $tgt"
        done
        return 0
    fi

    # Targets of ghost blocks edges: their status is recomputed below (wv-81338c).
    local ghost_blocked
    ghost_blocked=$(db_query "
        SELECT DISTINCT target FROM edges
        WHERE type='blocks' AND source NOT IN (SELECT id FROM nodes)
        AND target IN (SELECT id FROM nodes);
    ") || return 1

    # Delete ghost edges
    db_query "
        DELETE FROM edges
        WHERE source NOT IN (SELECT id FROM nodes)
        OR target NOT IN (SELECT id FROM nodes);
    " || return 1
    if [ -n "$ghost_blocked" ]; then
        # shellcheck disable=SC2086  # one ID per word
        _recompute_blocked_targets $ghost_blocked >/dev/null || return 1
    fi

    echo -e "${GREEN}✓${NC} Deleted $ghost_count ghost edge(s)"
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_commit_refs — Audit metadata.commit / metadata.commits provenance refs
#
# `wv done` records the SHAs whose messages carry the node's Weave-ID
# (_store_node_commits) and unions the child SHAs onto the parent epic
# (_aggregate_epic_commits). Both read the working clone at close time, so a
# ref that is later amended, soft-reset, rebased or gc'd goes stale in place
# and nothing notices. Finding wv-55d2de measured 97 stale refs across 118
# nodes, the bulk of them auto-checkpoint commits a later checkpoint replaced.
#
# Classes are decided by reachability, not by existence alone:
#   reachable   — an ancestor of the pushed branch. Durable provenance.
#   pending     — reachable from some local ref but not yet from the pushed
#                 branch: unpushed work, or work on another branch. NOT an
#                 orphan — pushing or merging turns it into `reachable`.
#   unreachable — the object exists but no ref reaches it: superseded by an
#                 amend, reset or rebase. Orphan.
#   missing     — not in the object database at all: gc'd, or recorded in a
#                 different clone. Orphan.
#
# Auto-checkpoint commits stay recorded on purpose. While one survives it is
# real provenance, and _node_commit_shas already sorts checkpoints behind
# regular commits so the primary ref is never a checkpoint when a regular
# commit exists. They are reported as their own kind instead, so the dominant
# orphan population is visible without a second query.
# ═══════════════════════════════════════════════════════════════════════════

# _commit_refs_pushed_ref — the ref that "pushed" means for this clone.
# Prefers the configured upstream, then the conventional origin heads.
# Returns 1 when no pushed ref exists (a clone with no remote), which puts the
# sweep in degraded mode rather than reporting every local commit as an orphan.
_commit_refs_pushed_ref() {
    local up cand
    up=$(git rev-parse --abbrev-ref --symbolic-full-name '@{upstream}' 2>/dev/null || echo "")
    if [ -n "$up" ] && git rev-parse --verify --quiet "$up" >/dev/null 2>&1; then
        printf '%s\n' "$up"
        return 0
    fi
    for cand in origin/main origin/master; do
        if git rev-parse --verify --quiet "$cand" >/dev/null 2>&1; then
            printf '%s\n' "$cand"
            return 0
        fi
    done
    return 1
}

# _commit_refs_keep_live <json-array> — drop SHAs no ref reaches any more.
#
# "Live" here means reachable from ANY ref (or HEAD), not "pushed": a commit on
# an unmerged branch is real provenance and must survive. That is the same
# boundary the sweep draws between `pending` and `unreachable`, so the filter
# and the report never disagree about a given SHA.
#
# Two git calls regardless of list length — `wv done` on a large epic
# aggregates dozens of child refs, and a per-SHA merge-base/--contains probe
# turned that into a per-close pile of subprocesses.
#
# Fails OPEN: when git cannot answer at all (no git, no repo, no HEAD) the
# input is returned untouched. Silently discarding real provenance because the
# clone was unavailable is a worse outcome than carrying a stale ref, which
# `wv commit-refs` reports and `wv commit-refs --prune` removes deliberately.
_commit_refs_keep_live() {
    local shas_json="$1"
    local live_file kept

    command -v git >/dev/null 2>&1 || { printf '%s' "$shas_json"; return 0; }
    git rev-parse --git-dir >/dev/null 2>&1 || { printf '%s' "$shas_json"; return 0; }
    git rev-parse --verify --quiet HEAD >/dev/null 2>&1 || { printf '%s' "$shas_json"; return 0; }

    live_file=$(mktemp "${TMPDIR:-/tmp}/wv-live-refs.XXXXXX") || { printf '%s' "$shas_json"; return 0; }
    if ! git rev-list --all HEAD > "$live_file" 2>/dev/null; then
        rm -f "$live_file"
        printf '%s' "$shas_json"
        return 0
    fi

    # Recorded refs may be abbreviated, so each is resolved to a full OID before
    # being looked up in the reachable set.
    kept=$(printf '%s' "$shas_json" | jq -r '.[]? // empty' 2>/dev/null \
        | git cat-file --batch-check='%(objectname) %(objecttype)' --buffer 2>/dev/null \
        | paste -d' ' <(printf '%s' "$shas_json" | jq -r '.[]? // empty' 2>/dev/null) - \
        | awk -v live="$live_file" '
            BEGIN { while ((getline l < live) > 0) { L[l] = 1 } }
            NF >= 3 && $3 == "commit" && ($2 in L) { print $1 }
          ' \
        | jq -R . | jq -sc . 2>/dev/null)
    rm -f "$live_file"

    [ -n "$kept" ] || { printf '%s' "$shas_json"; return 0; }
    printf '%s' "$kept"
}

# _commit_refs_scan <workdir> <pushed_ref> — classify every recorded ref.
#
# Writes "<node_id>\t<recorded_ref>\t<class>" to <workdir>/rows. Recorded refs
# may be abbreviated (7 of them are, historically), so every ref is resolved
# through `git cat-file --batch-check` first and classified on the full OID
# while still being REPORTED in the form the node actually stores — a prune
# that matched on the resolved form would not match the stored string.
_commit_refs_scan() {
    local workdir="$1" pushed_ref="$2"

    db_query "
        SELECT n.id || char(9) || j.value
        FROM nodes n, json_each(json_extract(n.metadata, '\$.commits')) j
        WHERE json_valid(n.metadata)
          AND json_type(n.metadata, '\$.commits') = 'array'
          AND j.type = 'text'
        UNION
        SELECT n.id || char(9) || json_extract(n.metadata, '\$.commit')
        FROM nodes n
        WHERE json_valid(n.metadata)
          AND json_type(n.metadata, '\$.commit') = 'text';
    " 2>/dev/null | awk -F'\t' '
        # Structural filter ONLY. A hex-width pattern here silently DROPPED every
        # ref it could not parse: junk vanished instead of being reported missing,
        # and a SHA-256 repository (64-char OIDs) dropped every ref it had, so the
        # sweep reported refs:0 orphaned:0 and doctor read it as clean. Let git
        # decide what resolves; anything it cannot resolve is classified missing.
        # Whitespace is still excluded because cat-file and the TSV are both
        # line- and field-delimited, and a ref containing either would misalign
        # the recorded-to-resolved pairing rather than merely fail to resolve.
        NF == 2 && $2 != "" && $2 !~ /[ \t]/
    ' | sort -u > "$workdir/pairs"

    : > "$workdir/rows"
    [ -s "$workdir/pairs" ] || return 0

    cut -f2 "$workdir/pairs" | sort -u > "$workdir/refs"

    # recorded -> resolved OID (or the "missing" marker), order-preserving.
    git cat-file --batch-check='%(objectname) %(objecttype)' --buffer \
        < "$workdir/refs" > "$workdir/check" 2>/dev/null || : > "$workdir/check"
    if [ "$(wc -l < "$workdir/check")" != "$(wc -l < "$workdir/refs")" ]; then
        # cat-file could not answer for this clone; treat every ref as unresolved
        # rather than silently mis-pairing lines against each other.
        awk '{print $1 " - missing"}' "$workdir/refs" > "$workdir/resolved"
    else
        paste -d' ' "$workdir/refs" "$workdir/check" > "$workdir/resolved"
    fi

    git rev-list --all HEAD 2>/dev/null | sort -u > "$workdir/anyref"
    if [ -n "$pushed_ref" ]; then
        git rev-list "$pushed_ref" 2>/dev/null | sort -u > "$workdir/pushed"
    else
        : > "$workdir/pushed"
    fi

    awk -v resolved="$workdir/resolved" -v anyref="$workdir/anyref" -v pushed="$workdir/pushed" '
        BEGIN {
            FS = "\t"
            while ((getline line < resolved) > 0) {
                n = split(line, f, " ")
                if (n >= 3 && f[3] == "commit") { OID[f[1]] = f[2] }
                else { OID[f[1]] = "" }
            }
            while ((getline line < anyref) > 0) { A[line] = 1 }
            while ((getline line < pushed) > 0) { P[line] = 1 }
        }
        {
            oid = OID[$2]
            if (oid == "")        cls = "missing"
            else if (oid in P)    cls = "reachable"
            else if (oid in A)    cls = "pending"
            else                  cls = "unreachable"
            print $1 "\t" $2 "\t" cls
        }
    ' "$workdir/pairs" > "$workdir/rows"
}

# _commit_refs_kinds <workdir> <rows-file> — emit
# "<recorded_ref>\t<kind>\t<reason>\t<why>" for each "<node>\t<ref>\t<class>" row.
# kind is checkpoint | regular | unknown. An orphan also carries why it is one
# (wv-6d53ec): the sweep offered --prune for refs it never explained, so a
# provenance loss could not be told from the churn of an amend.
#   amended      unreachable; a reachable commit has its author, author date and
#                parent, which is what `git commit --amend` leaves
#   rebased      a reachable commit has its author, author date and subject
#   reset        unreachable, still in HEAD's reflog: a reset or rebase dropped it
#   dropped      no ref or reflog reaches it: reset, squashed, or its branch deleted
#   not_in_clone not in this object database: made in another clone and never
#                pushed here, or garbage-collected after it was replaced
#   ambiguous    an abbreviation several objects share
#   not_a_commit the recorded value names no commit
# Git is asked in batches, never once per ref: a per-ref call over this graph
# took 21s.
_commit_refs_kinds() {
    local workdir="$1" src="$2"

    awk 'NF >= 3 && $3 == "commit" { print $1 "\t" $2 }' "$workdir/resolved" > "$workdir/oidmap"
    awk -F'\t' -v oidmap="$workdir/oidmap" '
        BEGIN { while ((getline line < oidmap) > 0) { split(line, f, "\t"); M[f[1]] = f[2] } }
        { if ($2 in M) print M[$2] }
    ' "$src" | sort -u > "$workdir/kind_oids"

    : > "$workdir/kind_subjects"
    if [ -s "$workdir/kind_oids" ]; then
        git log --no-walk --stdin --date=raw --format='%H%x09%ae %ad%x09%P%x09%s' < "$workdir/kind_oids" \
            > "$workdir/kind_subjects" 2>/dev/null || : > "$workdir/kind_subjects"
    fi
    # The replacement index and the reflog are read only when an unreachable
    # ref needs them.
    : > "$workdir/kind_reachable"; : > "$workdir/kind_reflog"
    if awk -F'\t' '$3 == "unreachable" { found = 1; exit } END { exit !found }' "$src"; then
        git log --all --date=raw --format='%ae %ad%x09%H%x09%P%x09%s' > "$workdir/kind_reachable" 2>/dev/null \
            || : > "$workdir/kind_reachable"
        git reflog --format=%H > "$workdir/kind_reflog" 2>/dev/null || : > "$workdir/kind_reflog"
    fi

    awk -F'\t' -v oidmap="$workdir/oidmap" -v subjects="$workdir/kind_subjects" \
        -v reach="$workdir/kind_reachable" -v reflog="$workdir/kind_reflog" -v resolved="$workdir/resolved" '
        BEGIN {
            while ((getline line < oidmap) > 0)   { split(line, f, "\t"); M[f[1]] = f[2] }
            # What cat-file said of each recorded ref: commit, tree, ambiguous, missing.
            while ((getline line < resolved) > 0) { n = split(line, f, " "); T[f[1]] = f[n] }
            while ((getline line < subjects) > 0) {
                split(line, f, "\t"); KEY[f[1]] = f[2]; PAR[f[1]] = f[3]; S[f[1]] = f[4]
            }
            # The newest reachable commit (git log lists newest first) per author,
            # author date and parent (an amend), and per author, author date and
            # subject (a rebase). Author and date alone are only second-precise.
            while ((getline line < reach) > 0) {
                split(line, f, "\t")
                if (!((f[1] SUBSEP f[3]) in AM)) AM[f[1] SUBSEP f[3]] = f[2]
                if (!((f[1] SUBSEP f[4]) in RB)) RB[f[1] SUBSEP f[4]] = f[2]
            }
            while ((getline line < reflog) > 0) { RL[line] = 1 }
        }
        {
            kind = "unknown"; reason = ""; why = ""
            oid = ($2 in M) ? M[$2] : ""
            if (oid != "") {
                subject = S[oid]
                if (subject ~ /^chore\(weave\): auto-checkpoint/ ||
                    subject ~ /^chore\(weave\): sync state/ ||
                    subject ~ /^chore\(weave\): session-start state/) { kind = "checkpoint" }
                else if (subject != "") { kind = "regular" }
            }
            if ($3 == "unreachable") {
                k = KEY[oid]
                if (k != "" && ((k SUBSEP PAR[oid]) in AM)) {
                    reason = "amended"; why = "amended: now " substr(AM[k SUBSEP PAR[oid]], 1, 9)
                } else if (k != "" && ((k SUBSEP S[oid]) in RB)) {
                    reason = "rebased"; why = "rebased: now " substr(RB[k SUBSEP S[oid]], 1, 9)
                } else if (oid in RL) {
                    reason = "reset"; why = "dropped by a reset or rebase (still in the reflog)"
                } else {
                    reason = "dropped"; why = "no ref or reflog reaches it: reset, squashed, or its branch deleted"
                }
            } else if ($3 == "missing") {
                if (T[$2] == "ambiguous") {
                    reason = "ambiguous"; why = "an abbreviation several objects share: record the full id"
                } else if (T[$2] != "missing" && T[$2] != "") {
                    reason = "not_a_commit"; why = "names a " T[$2] ", not a commit"
                } else if ($2 ~ /^[0-9a-f]+$/ && length($2) >= 4) {
                    reason = "not_in_clone"
                    why = "not in this clone: made in another clone and never pushed, or garbage-collected after it was replaced"
                } else {
                    reason = "not_a_commit"; why = "not a commit id"
                }
            }
            print $2 "\t" kind "\t" reason "\t" why
        }
    ' "$src"
}

# _commit_refs_print_detail <workdir> <rows-file> — one line per ref: node, ref,
# class, kind, and for an orphan why it is one. Reuses _commit_refs_kinds, of
# which this was a copy.
_commit_refs_print_detail() {
    local workdir="$1" src="$2"
    _commit_refs_kinds "$workdir" "$src" > "$workdir/detail_kinds" 2>/dev/null || : > "$workdir/detail_kinds"
    awk -F'\t' -v kinds="$workdir/detail_kinds" '
        BEGIN { while ((getline line < kinds) > 0) { split(line, f, "\t"); K[f[1]] = f[2]; W[f[1]] = f[4] } }
        {
            kind = ($2 in K) ? K[$2] : "unknown"
            printf "  %-12s %-40s %-11s %-10s %s\n", $1, $2, $3, kind, W[$2]
        }
    ' "$src"
}

# _commit_refs_prune_node <id> <drop-json-array> — remove the listed refs from
# one node's metadata, repairing the primary `commit` pointer.
#
# Prunes wherever a ref is recorded, aggregating epics included. Aggregators
# regenerate `commits` from their children (_aggregate_epic_commits), so an
# epic-only edit does not persist while a child still carries the ref — this is
# why cleanup has to reach the children, and why the prevention filter in the
# aggregator is what stops the epic re-acquiring it afterwards.
# The transformation is a SINGLE UPDATE, not a SELECT into jq and back. The
# round-trip version rewrote the whole metadata object from a value read moments
# earlier, so any concurrent write to an unrelated key on the same node — a
# claim, a learning, a touch — was silently reverted by the prune, and the write
# never advanced updated_at, leaving the row looking untouched to every
# last-write-wins consumer (delta replay included).
#
# $kept is the surviving commits array, recomputed in-statement from the row's
# own metadata. SQLite has no LATERAL, so it cannot be bound once in a FROM
# subquery and reused; it is spelled out per branch instead.
_commit_refs_prune_node() {
    local id="$1" drop_json="$2"
    local id_esc drop_esc kept

    id_esc=$(sql_escape "$id")
    drop_esc="${drop_json//\'/\'\'}"
    kept="(SELECT json_group_array(je.value)
            FROM json_each(json_extract(nodes.metadata, '\$.commits')) je
            WHERE je.value NOT IN (SELECT dv.value FROM json_each('$drop_esc') dv))"

    db_query "
        UPDATE nodes SET
          metadata = CASE
            WHEN json_array_length($kept) = 0
              -- Emptying the array does NOT authorise removing the primary: a
              -- node can record a live \$.commit alongside an array holding only
              -- dead refs, and dropping it there destroyed a reachable ref (three
              -- of them, in the wv-3ce8d9 cleanup run). Remove the primary only
              -- when the primary itself is being dropped.
              THEN CASE
                     WHEN json_extract(nodes.metadata, '\$.commit')
                          IN (SELECT dv.value FROM json_each('$drop_esc') dv)
                       THEN json_remove(nodes.metadata, '\$.commits', '\$.commit')
                     ELSE json_remove(nodes.metadata, '\$.commits')
                   END
            WHEN json_extract(nodes.metadata, '\$.commit')
                 IN (SELECT dv.value FROM json_each('$drop_esc') dv)
              THEN json_set(nodes.metadata,
                     '\$.commits', json($kept),
                     '\$.commit',  json_extract($kept, '\$[0]'))
            ELSE json_set(nodes.metadata, '\$.commits', json($kept))
          END,
          updated_at = CURRENT_TIMESTAMP
        WHERE id='$id_esc';
    " || return 1
}

# _commit_refs_trailers — the reverse audit: commit trailer -> node
#
# cmd_commit_refs asks whether a node's recorded SHAs still resolve. This asks
# the other direction: whether a Weave-ID trailer already pushed to the world
# still names a node this graph has. Nothing checked that, so a trailer
# pointing at nothing stayed invisible until a human noticed (wv-1dfa43, the
# detection half of wv-0f1092, which shipped `wv add --id` as the repair).
#
# Absence from the live graph is NOT the finding. Of 2347 trailer ids on the
# pushed branch, 1245 resolve to no live node, and almost all of them are
# ordinary pruned history. Reporting those would bury the real case in noise,
# which done_criteria rules out. An id is only dangling when the graph has no
# record of ever having WRITTEN it:
#
#   live      — a node exists under that id, at any status. Not a finding;
#               done, blocked and superseded nodes all still exist.
#   tombstoned— deliberately deleted. Not a finding.
#   pruned    — absent now, but the write log shows it existed. Not a finding.
#   dangling  — absent, untombstoned, and never written. The trailer names a
#               node this graph never had.
#
# The oracle is .weave/deltas, the git-tracked write log, which begins later
# than the repository does. A trailer on a commit at or before the log's first
# day cannot be adjudicated -- the node may have been created hours before
# logging started -- so those are counted as `unadjudicable` and never reported
# as dangling. That horizon is derived from the log, not hardcoded, so it moves
# as the log is pruned. Read-only and offline throughout: it opens the database
# with mode=ro and asks git only about objects already in this clone.
_commit_refs_trailers() {
    local format="text"
    while [ $# -gt 0 ]; do
        case "$1" in
            --trailers) ;;
            --json) format="json" ;;
            *) echo "wv commit-refs --trailers: unknown argument: $1" >&2; return 2 ;;
        esac
        shift
    done

    if ! git rev-parse --git-dir >/dev/null 2>&1; then
        echo "wv commit-refs --trailers: not a git repository" >&2
        return 1
    fi

    local pushed_ref
    pushed_ref=$(_commit_refs_pushed_ref) || {
        echo "wv commit-refs --trailers: no pushed ref in this clone — nothing to audit" >&2
        return 1
    }

    WV_TR_REF="$pushed_ref" WV_TR_DB="$WV_DB" WV_TR_FORMAT="$format" \
    WV_TR_WEAVE="$WEAVE_DIR" python3 - <<'PY'
import json, os, pathlib, re, sqlite3, subprocess, sys

ref = os.environ["WV_TR_REF"]
weave = pathlib.Path(os.environ["WV_TR_WEAVE"])
fmt = os.environ["WV_TR_FORMAT"]

# Every Weave-ID trailer on the pushed branch. Read from the raw body rather
# than %(trailers:key=Weave-ID,valueonly), which returns only ONE value when a
# commit carries several.
log = subprocess.run(
    ["git", "log", ref, "--format=%H%x1f%ad%x1f%B%x1e", "--date=short"],
    capture_output=True, text=True, check=False,
)
if log.returncode != 0:
    print("wv commit-refs --trailers: cannot read git log", file=sys.stderr)
    raise SystemExit(1)

trailer = re.compile(r"^\s*Weave-ID:\s*(wv-[0-9a-f]{4,})\s*$", re.M)
hits: dict[str, list[str]] = {}
when: dict[str, str] = {}
for record in log.stdout.split("\x1e"):
    parts = record.split("\x1f")
    if len(parts) < 3:
        continue
    sha, date, body = parts[0].strip(), parts[1].strip(), parts[2]
    for m in trailer.finditer(body):
        hits.setdefault(m.group(1), []).append(sha)
        when[sha] = date

db = os.environ.get("WV_TR_DB") or ""
con = sqlite3.connect(f"file:{db}?mode=ro", uri=True)
live = {r[0] for r in con.execute("SELECT id FROM nodes")}
tombs = {r[0] for r in con.execute("SELECT id FROM tombstones WHERE kind='node'")}

# Ids this graph ever wrote, from the tracked delta log plus the current export.
written = set()
sqlpat = re.compile(r"VALUES\s*\(\s*'(wv-[0-9a-f]+)'|\bid\s*=\s*'(wv-[0-9a-f]+)'")
days = []
for day in (weave / "deltas").glob("*"):
    if day.is_dir():
        days.append(day.name)
    for f in day.rglob("*.sql") if day.is_dir() else []:
        for m in sqlpat.finditer(f.read_text(errors="replace")):
            written.add(m.group(1) or m.group(2))
export = weave / "nodes.jsonl"
if export.exists():
    for m in re.finditer(r'"id":"(wv-[0-9a-f]+)"', export.read_text(errors="replace")):
        written.add(m.group(1))
horizon = min(days) if days else ""

dangling, unadjudicable = [], []
for node_id, shas in sorted(hits.items()):
    if node_id in live or node_id in tombs or node_id in written:
        continue
    after = sorted(s for s in shas if when.get(s, "") > horizon)
    if after:
        dangling.append({"id": node_id, "commits": sorted(shas), "adjudicable_commits": after})
    else:
        unadjudicable.append(node_id)

report = {
    "pushed_ref": ref,
    "trailer_ids": len(hits),
    "live": sum(1 for i in hits if i in live),
    "write_log_horizon": horizon,
    "unadjudicable": sorted(unadjudicable),
    "dangling": dangling,
}
if fmt == "json":
    print(json.dumps(report, indent=2, sort_keys=True))
    raise SystemExit(0)

print(f"Weave-ID trailers on {ref}: {len(hits)} distinct id(s), {report['live']} live")
if horizon:
    print(f"write log begins {horizon}; {len(unadjudicable)} id(s) predate it and cannot be adjudicated")
if not dangling:
    print("No dangling trailers: every adjudicable id was written by this graph at some point.")
    raise SystemExit(0)
print(f"\n{len(dangling)} dangling trailer id(s) — pushed, but this graph never wrote them:")
for row in dangling:
    shown = ", ".join(s[:9] for s in row["adjudicable_commits"][:4])
    more = "" if len(row["adjudicable_commits"]) <= 4 else f" (+{len(row['adjudicable_commits']) - 4} more)"
    print(f"  {row['id']}  {shown}{more}")
    print(f"    repair: wv add --id={row['id']} \"<what this node was>\"")
PY
}

cmd_commit_refs() {
    # Hook VALIDATION runs before every branch, including the one taken when
    # there are no orphans at all. Sitting inside the orphans-present branch, it
    # accepted an unrecognised value silently on a clean sweep -- the ordinary
    # case -- so "unknown values are rejected" held only when the data happened
    # to exercise the path. Only the fault EXECUTION stays at the site it
    # perturbs.
    local _kinds_stub=false
    if [ -n "${WV_TEST_FAIL_ORPHAN_KINDS:-}" ]; then
        if [ "${WV_TEST_MODE:-}" != "1" ]; then
            echo "wv commit-refs: WV_TEST_FAIL_ORPHAN_KINDS is set but WV_TEST_MODE=1 is not — ignoring it" >&2
        elif [ "${WV_TEST_FAIL_ORPHAN_KINDS}" = "1" ]; then
            _kinds_stub=true
        else
            echo "wv commit-refs: WV_TEST_FAIL_ORPHAN_KINDS='${WV_TEST_FAIL_ORPHAN_KINDS}' is not a recognised value (1)" >&2
            return 1
        fi
    fi

    local format="text" prune=false dry_run=false show_all=false

    while [ $# -gt 0 ]; do
        case "$1" in
            --json)    format="json" ;;
            --prune)   prune=true ;;
            --dry-run) dry_run=true ;;
            --all)     show_all=true ;;
            --trailers) _commit_refs_trailers "$@"; return $? ;;
            --help|-h) cmd_help commit-refs; return 0 ;;
            *) echo "wv commit-refs: unknown argument: $1" >&2; return 2 ;;
        esac
        shift
    done

    if ! git rev-parse --git-dir >/dev/null 2>&1; then
        echo "wv commit-refs: not a git repository — nothing to verify refs against" >&2
        return 1
    fi
    wv_require_graph || return 1

    local pushed_ref degraded=false
    pushed_ref=$(_commit_refs_pushed_ref) || { pushed_ref=""; degraded=true; }

    local workdir
    workdir=$(mktemp -d "${TMPDIR:-/tmp}/wv-commit-refs.XXXXXX") || return 1

    _commit_refs_scan "$workdir" "$pushed_ref"

    local total reachable pending unreachable missing orphan_nodes
    total=$(wc -l < "$workdir/rows" | tr -d ' ')
    reachable=$(awk -F'\t' '$3=="reachable"' "$workdir/rows" | wc -l | tr -d ' ')
    pending=$(awk -F'\t' '$3=="pending"' "$workdir/rows" | wc -l | tr -d ' ')
    unreachable=$(awk -F'\t' '$3=="unreachable"' "$workdir/rows" | wc -l | tr -d ' ')
    missing=$(awk -F'\t' '$3=="missing"' "$workdir/rows" | wc -l | tr -d ' ')

    awk -F'\t' '$3=="unreachable" || $3=="missing"' "$workdir/rows" | sort > "$workdir/orphans"
    orphan_nodes=$(cut -f1 "$workdir/orphans" | sort -u | wc -l | tr -d ' ')

    # Split the orphan population by kind. Auto-checkpoint refs are superseded
    # constantly and are the designed steady state; a REGULAR ref going
    # unreachable is a real provenance loss. Reporting one number for both let
    # expected churn sit as a permanent warning, which is how a genuine loss
    # would have gone unnoticed among it.
    local orphan_ckpt=0 orphan_reg=0 orphan_unknown=0 _kinds_rc=0
    if [ -s "$workdir/orphans" ]; then
        # Force the classifier to fail as a whole: a branch unreachable from the
        # CLI, since it only fails on an unreadable workdir it created itself,
        # and an untestable fail-open is what put that defect here. Validation
        # of the hook happened at the top of this function; only the fault
        # itself belongs here.
        _kinds_rc=0
        if [ "$_kinds_stub" = true ]; then
            : > "$workdir/orphan_kinds"
            _kinds_rc=1
        else
            _commit_refs_kinds "$workdir" "$workdir/orphans" > "$workdir/orphan_kinds" 2>/dev/null || _kinds_rc=$?
        fi
        if [ "$_kinds_rc" -ne 0 ]; then
            # Classification failed as a whole. The previous fallback emptied
            # the file, which zeroed all three counters -- so a sweep holding
            # orphans reported "0 checkpoint, 0 regular, 0 unknown", the exact
            # shape of a clean run. The one number that would have shown a
            # genuine provenance loss was the number the failure erased.
            # Attribute the whole population to unknown instead: conservative,
            # and it still says there is something here to look at.
            awk -F'\t' '{ print $2 "\tunknown" }' "$workdir/orphans" > "$workdir/orphan_kinds" 2>/dev/null \
                || : > "$workdir/orphan_kinds"
            echo "wv commit-refs: could not classify orphan refs by kind; counting them all as unknown" >&2
        fi
        orphan_ckpt=$(awk -F'\t' '$2=="checkpoint"' "$workdir/orphan_kinds" | wc -l | tr -d ' ')
        orphan_reg=$(awk -F'\t' '$2=="regular"' "$workdir/orphan_kinds" | wc -l | tr -d ' ')
        orphan_unknown=$(awk -F'\t' '$2=="unknown"' "$workdir/orphan_kinds" | wc -l | tr -d ' ')

        # Reconcile against the orphan population. Every orphan row is
        # classified into exactly one of the three kinds, so the three counts
        # must sum to the row total. A partial emission -- the classifier dying
        # mid-write, which leaves a nonzero exit AND a short file, or succeeding
        # with fewer rows than it read -- otherwise under-reports silently, the
        # same fail-open in a smaller size. Charge any shortfall to unknown.
        local orphan_rows orphan_classified
        orphan_rows=$(wc -l < "$workdir/orphans" | tr -d ' ')
        orphan_classified=$((orphan_ckpt + orphan_reg + orphan_unknown))
        if [ "${orphan_rows:-0}" -gt "$orphan_classified" ]; then
            orphan_unknown=$((orphan_unknown + orphan_rows - orphan_classified))
            echo "wv commit-refs: $((orphan_rows - orphan_classified)) orphan ref(s) could not be classified; counted as unknown" >&2
        fi
    fi

    local detail_src="$workdir/orphans"
    [ "$show_all" = true ] && { sort "$workdir/rows" > "$workdir/detail"; detail_src="$workdir/detail"; }

    # ── Prune runs BEFORE the report so the report can state what happened ────
    # (a --json consumer could not otherwise tell a persisted prune from an
    # unpersisted one: the disclosure used to be text-only.)
    local rc=0 pruned=0 failed=0 persisted=not_attempted
    if [ "$prune" = true ] && [ -s "$workdir/orphans" ] && [ "$dry_run" != true ]; then
        # Ensure change tracking EXISTS before mutating. An absent _warp_changes
        # is not an empty one: auto_sync would recreate the table after the
        # untracked UPDATE, then see no pending rows and report a clean sync
        # while state.sql never moved.
        if declare -f wv_delta_init >/dev/null 2>&1; then
            sqlite3 -cmd ".timeout 5000" "$WV_DB" "SELECT 1 FROM _warp_changes LIMIT 0;" >/dev/null 2>&1 \
                || wv_delta_init "$WV_DB" >/dev/null 2>&1 || true
        fi

        # A write publishes its delta, not state.sql (wv-8595fb): the proof is
        # a delta this prune published that names every node it changed.
        local deltas_before="$workdir/deltas-before" deltas_new="$workdir/deltas-new"
        # A walk that fails leaves no baseline, so the proof below could count
        # every delta as this prune's: refuse before changing anything
        # (wv-8ea297). No deltas directory yet is a real, empty baseline.
        : > "$deltas_before"
        if [ -d "$WEAVE_DIR/deltas" ] \
            && ! (set -o pipefail; find "$WEAVE_DIR/deltas" -name '*.sql' | sort > "$deltas_before"); then
            echo "wv commit-refs: could not list $WEAVE_DIR/deltas; nothing pruned" >&2
            rm -rf "$workdir"
            return 1
        fi

        local node drops
        while IFS= read -r node; do
            drops=$(awk -F'\t' -v n="$node" '$1==n {print $2}' "$workdir/orphans" | jq -R . | jq -sc .)
            if _commit_refs_prune_node "$node" "$drops"; then
                pruned=$((pruned + 1))
            else
                failed=$((failed + 1))
                echo "wv commit-refs: failed to prune $node" >&2
            fi
        done < <(cut -f1 "$workdir/orphans" | sort -u)

        # Persistence is proved against the AUTHORITATIVE snapshot. A drained
        # change log is not proof — with tracking absent it is vacuously empty,
        # and auto_sync returns 0 from five separate skip paths besides.
        if [ "${WV_AUTO_SYNC:-1}" = "0" ] || [ -n "${WV_DB_CUSTOM:-}" ] || [ -n "${_WV_IN_JOURNAL:-}" ]; then
            persisted=skipped
        else
            # stdout is noise here; stderr is the only explanation the operator
            # gets for a persisted=false verdict, so it is deliberately kept.
            auto_sync_or_warn --force >/dev/null
            if ! (set -o pipefail; find "$WEAVE_DIR/deltas" -name '*.sql' | sort | comm -13 "$deltas_before" - > "$deltas_new"); then
                echo "wv commit-refs: could not list $WEAVE_DIR/deltas after the sync; persistence unproved" >&2
                : > "$deltas_new"
            fi
            persisted=false
            if [ -s "$deltas_new" ]; then
                persisted=true
                local _dn _df _named
                while IFS= read -r _dn; do
                    _named=false
                    while IFS= read -r _df; do
                        grep -qF -- "$_dn" "$_df" 2>/dev/null && { _named=true; break; }
                    done < "$deltas_new"
                    [ "$_named" = true ] || { persisted=false; break; }
                done < <(cut -f1 "$workdir/orphans" | sort -u)
            fi
        fi
        { [ "$failed" -gt 0 ] || [ "$persisted" = false ]; } && rc=1
    elif [ "$prune" = true ] && [ -s "$workdir/orphans" ]; then
        persisted=dry_run
    elif [ "$prune" = true ]; then
        persisted=nothing_to_prune
    fi

    if [ "$format" = "json" ]; then
        # The rows go to jq through a FILE, never through an argv-sized argument:
        # --argjson with this repository's ~1900 refs blows the per-argument limit
        # (E2BIG), and the old form swallowed it, exiting 0 with empty stdout.
        # An orphan row carries its kind and why it is orphaned (wv-6d53ec).
        [ -f "$workdir/orphan_kinds" ] || : > "$workdir/orphan_kinds"
        if ! awk -F'\t' -v kinds="$workdir/orphan_kinds" '
                BEGIN { while ((getline line < kinds) > 0) { split(line, f, "\t"); K[f[1]] = f[2]; R[f[1]] = f[3]; W[f[1]] = f[4] } }
                { print $1 "\t" $2 "\t" $3 "\t" K[$2] "\t" R[$2] "\t" W[$2] }' "$detail_src" \
            | jq -R -s '
                [ split("\n")[] | select(length > 0) | split("\t")
                  | {node: .[0], ref: .[1], class: .[2]}
                    + (if (.[3] // "") != "" then {kind: .[3]} else {} end)
                    + (if (.[4] // "") != "" then {reason: .[4], why: .[5]} else {} end) ]' \
                > "$workdir/refs.json" 2>/dev/null; then
            echo "wv commit-refs: failed to serialize ref rows" >&2
            rm -rf "$workdir"
            return 1
        fi
        if ! jq -n \
            --arg pushed "${pushed_ref:-}" \
            --arg persisted "$persisted" \
            --argjson degraded "$([ "$degraded" = true ] && echo true || echo false)" \
            --argjson total "${total:-0}" \
            --argjson reachable "${reachable:-0}" \
            --argjson pending "${pending:-0}" \
            --argjson unreachable "${unreachable:-0}" \
            --argjson missing "${missing:-0}" \
            --argjson orphan_nodes "${orphan_nodes:-0}" \
            --argjson orphan_ckpt "${orphan_ckpt:-0}" \
            --argjson orphan_reg "${orphan_reg:-0}" \
            --argjson orphan_unknown "${orphan_unknown:-0}" \
            --argjson pruned "${pruned:-0}" \
            --argjson prune_failed "${failed:-0}" \
            --slurpfile refs "$workdir/refs.json" \
            '{
                pushed_ref: (if $pushed == "" then null else $pushed end),
                degraded: $degraded,
                totals: {
                    refs: $total,
                    reachable: $reachable,
                    pending: $pending,
                    unreachable: $unreachable,
                    missing: $missing,
                    orphaned: ($unreachable + $missing),
                    orphaned_nodes: $orphan_nodes,
                    orphaned_checkpoint: $orphan_ckpt,
                    orphaned_regular: $orphan_reg,
                    orphaned_unknown: $orphan_unknown
                },
                prune: {
                    attempted: ($persisted != "not_attempted"),
                    nodes_pruned: $pruned,
                    nodes_failed: $prune_failed,
                    persisted: $persisted
                },
                refs: ($refs[0] // [])
            }'; then
            echo "wv commit-refs: failed to render JSON output" >&2
            rm -rf "$workdir"
            return 1
        fi
    else
        echo "Commit-ref provenance — ${total} recorded ref(s)"
        if [ "$degraded" = true ]; then
            echo -e "  ${YELLOW}⊘${NC} no pushed ref (no upstream, origin/main or origin/master) — 'pending' cannot be distinguished from 'reachable'"
        else
            echo "  pushed ref: $pushed_ref"
        fi
        echo "  reachable:   $reachable (ancestor of the pushed ref)"
        echo "  pending:     $pending (local only — not pushed yet, or on another branch)"
        echo "  unreachable: $unreachable (object exists, no ref reaches it — superseded)"
        echo "  missing:     $missing (not in this object database)"
        if [ "$((unreachable + missing))" -gt 0 ]; then
            echo -e "  ${YELLOW}⚠${NC} $((unreachable + missing)) orphaned ref(s) across $orphan_nodes node(s)"
        else
            echo -e "  ${GREEN}✓${NC} no orphaned refs"
        fi
        if [ -s "$detail_src" ]; then
            echo ""
            _commit_refs_print_detail "$workdir" "$detail_src"
        fi
        # Offered after the reasons, so a ref is removed knowing why (wv-6d53ec).
        if [ "$prune" != true ] && [ "$((unreachable + missing))" -gt 0 ]; then
            echo ""
            echo "Remove the orphaned refs from their nodes: wv commit-refs --prune (preview: wv commit-refs --prune --dry-run)"
        fi
    fi

    if [ "$prune" = true ] && [ "$format" = "text" ]; then
        case "$persisted" in
            nothing_to_prune)
                echo -e "\n${GREEN}✓${NC} nothing to prune" ;;
            dry_run)
                echo -e "\n${YELLOW}Would prune $((unreachable + missing)) ref(s) from $orphan_nodes node(s)${NC}" ;;
            true)
                echo -e "\n${GREEN}✓${NC} pruned orphaned refs from $pruned node(s) and persisted" ;;
            skipped)
                echo -e "\n${GREEN}✓${NC} pruned orphaned refs from $pruned node(s) (auto-sync disabled — persist with: wv sync)" ;;
        esac
        [ "$failed" -gt 0 ] && echo -e "${RED}✗${NC} $failed node(s) failed to prune"
    fi
    if [ "$persisted" = false ]; then
        echo "wv commit-refs: pruned $pruned node(s) but .weave/state.sql did not change — NOT persisted" >&2
        echo "  The hot DB is ahead of the git layer; a wv load would restore the refs. Run: wv sync" >&2
    fi

    rm -rf "$workdir"
    return "$rc"
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_compact — Prune old delta files already incorporated into state.sql
# ═══════════════════════════════════════════════════════════════════════════

cmd_compact() {
    # Stage A of docs/PROPOSAL-delta-retention.md is the only compaction: its
    # own transaction, lock, recovery and claim gate (wv-28ef47). The age mode
    # that deleted deltas by filename age, with no proof they were durable in
    # a pushed state.sql, is retired (wv-00a3ba); Stage B (wv-42399a) is the
    # future emission-retention path.
    case " $* " in
        *" --pre-cutover "*)
            local _a; local -a _pc_args=()
            for _a in "$@"; do [ "$_a" = "--pre-cutover" ] || _pc_args+=("$_a"); done
            # shellcheck source=/dev/null
            source "${WV_LIB_DIR:-$SCRIPT_DIR}/lib/wv-compact-pre-cutover.sh" || return 1
            cmd_compact_pre_cutover "${_pc_args[@]}"
            return ;;
        *" --help "*|*" -h "*)
            echo "Usage: wv compact --pre-cutover [--dry-run] [--json]"
            echo "  Compact replayed deltas through Stage A: a transaction that proves"
            echo "  each delta is in the committed state before removing it."
            echo "  The age-based mode (no --pre-cutover) is retired: it deleted deltas"
            echo "  by filename age with no proof they were durable."
            return 0 ;;
    esac
    echo -e "${RED}Error: wv compact without --pre-cutover is retired; nothing was deleted.${NC}" >&2
    echo "  It deleted deltas by filename age, with no proof they were durable (wv-00a3ba)." >&2
    echo "  Use: wv compact --pre-cutover [--dry-run]" >&2
    return 1
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_cutover — Stamp the causal cutover (wv-2448dd)
# ═══════════════════════════════════════════════════════════════════════════
#
# Writes .weave/causal-cutover, a committed operator declaration naming the
# lineage_seq at which this graph became causal. After it is committed, cmd_load
# gives skipped_pre_cutover to every v1 SQL delta that carries no lineage
# statement — the 5.5-month back-catalog that predates wv-cdb45a — instead of
# clock-ranking it. Post-cutover deltas carry lineage_seq guards and still replay.
#
# This is the one operation in the delta path that can lose data: a delta a
# concurrent agent has not yet replayed becomes unreplayable once the marker is
# committed and pushed. So it mirrors cmd_compact's coordination gate (refuse
# while any node is claimed) and requires an explicit confirmation. It is never
# inferred and never run on load.
cmd_cutover() {
    local assume_yes=false force=false as_json=false
    while [ $# -gt 0 ]; do
        case "$1" in
            --yes|-y) assume_yes=true ;;
            --force) force=true ;;
            --json) as_json=true ;;
            *) echo "Unknown option: $1" >&2; return 1 ;;
        esac
        shift
    done

    _should_persist_weave_state || { echo -e "${RED}✗${NC} not a Weave repository" >&2; return 1; }
    mkdir -p "$WEAVE_DIR"
    local marker="$WEAVE_DIR/causal-cutover"

    if [ -f "$marker" ] && [ "$force" != true ]; then
        local existing
        existing=$(sed -n 's/.*"lineage_seq"[[:space:]]*:[[:space:]]*\([0-9]\{1,\}\).*/\1/p' "$marker" 2>/dev/null | sed -n 1p)
        echo -e "${YELLOW}ℹ${NC} causal cutover already stamped (lineage_seq ${existing:-?}) at $marker" >&2
        echo "  Use --force to restamp at the current lineage high-water." >&2
        $as_json && printf '{"status":"exists","lineage_seq":%s}\n' "${existing:-null}"
        return 0
    fi

    local seq
    seq=$(wv_lineage_seq_base "$WV_DB" "$WEAVE_DIR/deltas" 2>/dev/null || echo 0)
    case "$seq" in ''|*[!0-9]*) seq=0 ;; esac
    if [ "$seq" -lt 1 ]; then
        echo -e "${RED}✗${NC} lineage high-water is 0 — no causal writes to cut over from." >&2
        echo "  Do some tracked work and 'wv sync' first (wv-cdb45a stamps lineage on sync)." >&2
        return 1
    fi

    # Coordination gate — a claimed node may hold un-synced pre-cutover work.
    local active_claims
    # A count that cannot be read is not zero (wv-4ccc98): this gate guards a
    # deletion, and a busy or broken database used to read as "no claims".
    active_claims=$(db_query "SELECT COUNT(*) FROM nodes WHERE status='active' AND json_extract(metadata, '\$.claimed_by') IS NOT NULL;" 2>/dev/null) \
        && [[ "$active_claims" =~ ^[0-9]+$ ]] \
        || { echo -e "${RED}✗${NC} cannot count claimed nodes in $WV_DB; refusing (an unread count is not zero)." >&2; return 1; }
    if [ "$active_claims" -gt 0 ] && [ "$force" = true ]; then
        wv_policy_verdict cutover_waits_for_claims allow yes --force "cut over while agents held claims"
    elif [ "$active_claims" -gt 0 ]; then
        wv_policy_verdict cutover_waits_for_claims deny yes "" \
            "a cutover now would strand claimed agents' un-synced deltas"
        echo -e "${RED}✗${NC} $active_claims node(s) currently claimed by agents." >&2
        echo "  Their un-synced deltas would become unreplayable after the cutover." >&2
        echo "  Wait until every agent has closed and synced, or use --force." >&2
        return 1
    else
        wv_policy_verdict cutover_waits_for_claims allow no "" "no agent holds a claim"
    fi

    if [ "$assume_yes" != true ]; then
        echo -e "${YELLOW}⚠${NC} Stamp the causal cutover at lineage_seq $seq?" >&2
        echo "  Only run this when EVERY agent has synced. A committed, pushed cutover" >&2
        echo "  makes every pre-cutover v1 delta unreplayable in every clone." >&2
        printf "  Type 'yes' to continue: " >&2
        local reply; read -r reply
        [ "$reply" = "yes" ] || { echo "Aborted." >&2; return 1; }
    fi

    local actor created
    actor=$(resolve_agent_id 2>/dev/null || echo "unknown")
    created=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    printf '{"schema":"weave.causal-cutover.v1","lineage_seq":%s,"actor":"%s","created_at":"%s"}\n' \
        "$seq" "$(wv_json_escape "$actor")" "$created" > "$marker"

    if $as_json; then
        printf '{"status":"stamped","lineage_seq":%s,"actor":"%s","created_at":"%s","marker":"%s"}\n' \
            "$seq" "$(wv_json_escape "$actor")" "$created" "$(wv_json_escape "$marker")"
    else
        echo -e "${GREEN}✓${NC} Causal cutover stamped at lineage_seq $seq → $marker"
        echo "  Commit it to activate: git add .weave/causal-cutover && git commit"
    fi
}

# _prune_tombstone_floor_seq — the highest lineage seq under any v2 delta
# directory dated 90 or more days ago, or 0 when there is none. The tombstone
# table carries no timestamp (adding one would change the CREATE TABLE text
# that state.sql byte-compares between a fresh and a migrated database), so a
# tombstone's age is read from the dated catalog: a seq at or below the floor
# was written at least 90 days ago.
_prune_tombstone_floor_seq() {
    local cutoff floor=0 day seq f
    cutoff=$(wv_date_fmt -u $(( $(date +%s) - 90 * 86400 )) +%Y-%m-%d) || return 1
    [ -d "$WEAVE_DIR/deltas" ] || { echo 0; return 0; }
    for day in "$WEAVE_DIR"/deltas/[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]; do
        [ -d "$day/v2" ] || continue
        [[ "$(basename "$day")" < "$cutoff" || "$(basename "$day")" == "$cutoff" ]] || continue
        for f in "$day"/v2/[0-9]*.json; do
            [ -e "$f" ] || continue
            seq=${f##*/}; seq=${seq%%-*}; seq=$((10#$seq))
            [ "$seq" -gt "$floor" ] && floor=$seq
        done
    done
    echo "$floor"
}

# _wv_archive_rows DIR — every row of DIR/*.jsonl on stdout as compact JSON,
# files by name (dated), rows in file order (wv-63bc5f). Each file is read on
# its own: a file whose last row has no newline (an interrupted append) used to
# reach jq through one cat with the next file's first row fused onto it, so one
# torn row also corrupted an intact one. Every non-blank row must parse as a
# node row: a JSON object with an id of the node-id shape (wv- then lowercase
# letters and digits), a text, and no key outside WV_ARCHIVE_ROW_KEYS
# (wv-da0640: spliced fragments with keys like "updatatus", ids that were
# sentences, or no id at all passed as objects). An unparseable row refuses:
# nothing on stdout, status 1, and
# stderr names file:line, with the repair path for a torn final row. Callers
# check the status; an unreadable archive is never read as an empty one. No
# directory or no files: no rows, status 0.
# The keys an archive row may carry: the nodes table's columns, generated
# ones included (SELECT * FROM nodes), plus the edges prune attaches.
# tests/test-prune-policy.sh checks this against the live schema.
WV_ARCHIVE_ROW_KEYS='["alias","created_at","edges","id","lineage_actor","lineage_seq","metadata","priority","status","text","type","updated_at"]'

_wv_archive_rows() {
    local dir="$1" tmp f where rc i _ar_files=() _ar_bad=() _ar_line=()
    [ -d "$dir" ] || return 0
    mapfile -t _ar_files < <(printf '%s\n' "$dir"/*.jsonl | LC_ALL=C sort)
    tmp=$(mktemp) || return 1
    for f in "${_ar_files[@]}"; do
        [ -f "$f" ] || continue
        # Line numbers are counted here, not taken from input_line_number, which
        # counts newlines read and so is one short on a final row without one.
        where=$(jq -nRc --arg f "$f" --argjson allowed "$WV_ARCHIVE_ROW_KEYS" '
            foreach inputs as $l (0; . + 1; [., $l])
            | select(.[1] | length > 0) | .[0] as $n
            | (.[1] | try fromjson catch null)
            | if type == "object"
                 and ((.id | type) == "string") and (.id | test("^wv-[a-z0-9]+$"))
                 and has("text") and ((keys - $allowed) | length == 0)
              then . else ("\($n)" | halt_error(3)) end' "$f" 2>&1 >>"$tmp")
        rc=$?
        if [ "$rc" -eq 3 ]; then
            _ar_bad+=("$f"); _ar_line+=("$where")
        elif [ "$rc" -ne 0 ]; then
            echo -e "${RED}Error: could not read the archive file $f: $where${NC}" >&2
            _ar_bad+=("$f"); _ar_line+=(0)
        fi
    done
    if [ "${#_ar_bad[@]}" -eq 0 ]; then
        cat -- "$tmp"; rc=$?
        rm -f -- "$tmp"
        return "$rc"
    fi
    local file line text id intact
    for i in "${!_ar_bad[@]}"; do
        file=${_ar_bad[$i]}; line=${_ar_line[$i]}
        [ "$line" -gt 0 ] || continue
        echo -e "${RED}Error: unparseable archive row at $file:$line (not a node row: bad JSON, no wv- id or text, or a key a node row does not have); the archive was not read${NC}" >&2
        text=$(sed -n "${line}p" -- "$file")
        id=""
        [[ "$text" =~ \"id\"[[:space:]]*:[[:space:]]*\"([^\"]+)\" ]] && id=${BASH_REMATCH[1]}
        if [ -n "$(tail -c1 -- "$file")" ] && [ "$line" -eq "$(( $(wc -l < "$file") + 1 ))" ]; then
            intact=0
            [ -n "$id" ] && intact=$(jq -c --arg id "$id" 'select(.id == $id)' "$tmp" | grep -c .)
            echo "  It is the file's final row and has no newline: an interrupted append (a torn row)${id:+ of $id}." >&2
            if [ "$intact" -gt 0 ]; then
                echo "  $id has $intact intact row(s) elsewhere in the archive. Back up the archive outside the repository, then drop the torn row:" >&2
                echo "    tar -czf <backup outside the repository>.tar.gz -C $(dirname "$dir") archive" >&2
                echo "    sed -i.bak '\$d' $file && rm $file.bak" >&2
            else
                echo "  ${id:-This node} has no intact row elsewhere in the archive: recover the row from git history (git log -p -- $file) or a backup before dropping it." >&2
            fi
        else
            echo "  Repair the row from git history (git log -p -- $file) or a backup." >&2
        fi
    done
    rm -f -- "$tmp"
    return 1
}

# _wv_archive_latest DIR ID — the latest archive row for ID (files by name,
# rows in file order, last wins), or nothing when no row has that id. Status 1
# when the archive does not read (wv-63bc5f): a row that does not parse is not
# "not in the archive".
_wv_archive_latest() {
    local tmp rc
    tmp=$(mktemp) || return 1
    if _wv_archive_rows "$1" > "$tmp"; then
        jq -c --arg id "$2" 'select(.id == $id)' "$tmp" > "$tmp.sel"
        rc=$?
        [ "$rc" -eq 0 ] && tail -n 1 -- "$tmp.sel"
    else
        rc=1
    fi
    rm -f -- "$tmp" "$tmp.sel"
    return "$rc"
}

# _wv_archive_append FILE — append the rows on stdin to archive FILE
# (wv-63bc5f). A file whose last row has no newline gets one first, so an
# appended row never fuses onto it.
_wv_archive_append() {
    local file="$1"
    if [ -s "$file" ] && [ -n "$(tail -c1 -- "$file")" ]; then
        printf '\n' >> "$file" || return 1
    fi
    cat >> "$file"
}

# _prune_compact_archive DRY_RUN BACKUP — wv prune --compact-archive
# --backup=FILE (wv-9aba8b). Before the archive travelled, each prune appended
# a copy of every node it removed, so a local archive held many rows per node
# (one clone: 54,482 rows for 2,982 nodes). Keep the latest row per node, in
# file-name then file order, written as one dated file, after saving the whole
# archive as a tarball at BACKUP (required, outside the repository) and reading
# it back. Rows from other clones arrive by git and merge by union.
_prune_compact_archive() {
    local dry_run="$1" backup="$2" archive_dir="$WEAVE_DIR/archive"
    local files
    files=$(printf '%s\n' "$archive_dir"/*.jsonl | LC_ALL=C sort)
    if [ ! -d "$archive_dir" ] || [ ! -f "${files%%$'\n'*}" ]; then
        echo "No archive at $archive_dir: nothing to compact."
        return 0
    fi
    # Every row, read and checked file by file (wv-63bc5f). A row that does not
    # parse refuses the dry run and the real run alike: a count taken from an
    # unreadable archive used to print as 0.
    local all rc
    all=$(mktemp) || return 1
    if ! _wv_archive_rows "$archive_dir" > "$all"; then
        rm -f -- "$all"
        echo -e "${RED}Error: could not read the archive; nothing compacted${NC}" >&2
        return 1
    fi
    _prune_compact_archive_rows "$dry_run" "$backup" "$archive_dir" "$files" "$all"
    rc=$?
    rm -f -- "$all"
    return "$rc"
}

# _prune_compact_archive_rows DRY_RUN BACKUP ARCHIVE_DIR FILES ALL — the rest
# of _prune_compact_archive, over ALL, the archive's rows as _wv_archive_rows
# read them; FILES are the archive files it replaces.
_prune_compact_archive_rows() {
    local dry_run="$1" backup="$2" archive_dir="$3" files="$4" all="$5"
    local rows ids nodes
    rows=$(grep -c . "$all")
    # One line per row: the id JSON-encoded, so an id holding a newline is
    # still one id (wv-da0640).
    ids=$(jq -c '.id' "$all") || {
        echo -e "${RED}Error: could not read the node ids in the archive; nothing compacted${NC}" >&2; return 1; }
    nodes=$(LC_ALL=C sort -u <<< "$ids" | grep -c .)
    if [ "$dry_run" = true ]; then
        echo "Would compact $(printf '%s\n' "$files" | grep -c .) archive file(s), $rows row(s), to $nodes row(s): the latest per node."
        return 0
    fi
    if [ -z "$backup" ]; then
        echo -e "${RED}Error: --compact-archive needs --backup=FILE (a .tar.gz outside the repository): the older rows exist only in this archive.${NC}" >&2
        return 1
    fi
    local repo_root backup_abs
    repo_root=$(cd "$WEAVE_DIR/.." && pwd -P)
    backup_abs="$(cd "$(dirname "$backup")" 2>/dev/null && pwd -P)/$(basename "$backup")" || {
        echo -e "${RED}Error: the directory of --backup=$backup does not exist${NC}" >&2; return 1; }
    case "$backup_abs" in "$repo_root"/*)
        echo -e "${RED}Error: --backup must be outside the repository ($repo_root)${NC}" >&2; return 1 ;;
    esac
    [ ! -e "$backup_abs" ] || { echo -e "${RED}Error: $backup_abs exists; name a new file${NC}" >&2; return 1; }
    if ! tar -czf "$backup_abs" -C "$WEAVE_DIR" archive || ! tar -tzf "$backup_abs" >/dev/null; then
        echo -e "${RED}Error: could not write or read back the backup $backup_abs; archive unchanged${NC}" >&2
        rm -f "$backup_abs"
        return 1
    fi
    local out tmp
    out="$archive_dir/$(date +%Y-%m-%d).jsonl"
    tmp=$(mktemp "$archive_dir/.compact.XXXXXX") || return 1
    # The last row seen per id wins; output in first-seen order, one per node.
    if ! jq -c -n '
            reduce inputs as $r ({order: [], row: {}};
                (if .row[$r.id] == null then .order += [$r.id] else . end) | .row[$r.id] = $r)
            | .order[] as $id | .row[$id]' "$all" > "$tmp"; then
        rm -f "$tmp"
        echo -e "${RED}Error: could not compact the archive; it is unchanged (backup at $backup_abs)${NC}" >&2
        return 1
    fi
    local kept
    kept=$(grep -c . "$tmp")
    if [ "$kept" != "$nodes" ]; then
        rm -f "$tmp"
        echo -e "${RED}Error: compaction kept $kept rows for $nodes nodes; archive unchanged (backup at $backup_abs)${NC}" >&2
        return 1
    fi
    # shellcheck disable=SC2086
    rm -f -- $files && mv "$tmp" "$out" && chmod 0644 "$out" || {
        echo -e "${RED}Error: could not replace the archive files; restore from $backup_abs${NC}" >&2; return 1; }
    echo -e "${GREEN}✓${NC} Compacted the archive: $rows row(s) in $(printf '%s\n' "$files" | grep -c .) file(s) -> $kept row(s), one per node, in $out (backup: $backup_abs)"
}

# _wv_deltas_tracked — status 0 when this repository's delta catalog travels by
# git: .weave/deltas is inside a git work tree and not ignored. Anything else,
# an ignored catalog or no repository, is untracked; so is a check that cannot
# run (an unread answer is not "tracked", wv-4d45e6).
_wv_deltas_tracked() {
    local top rc=0
    top=$(git -C "$WEAVE_DIR" rev-parse --show-toplevel 2>/dev/null) || return 1
    git -C "$top" check-ignore -q -- "$WEAVE_DIR/deltas/.wv-tracked-probe.sql" 2>/dev/null || rc=$?
    [ "$rc" -eq 1 ]
}

# _prune_compact_tombstones DRY_RUN — wv prune --compact-tombstones (prune
# policy P3, wv-3937eb; templates/procedures/prune-policy.md). A tombstone is
# compacted only when every rostered clone's watermark is above its lineage
# seq AND it is below the 90-day floor; the roster check must pass (an
# undeclared writer may still replay) and WV_TOMBSTONE_COMPACTION=1 must be
# set (consumers ship with it off). Seq 0 tombstones (pre-cutover, age
# unknown) are never compacted.
_prune_compact_tombstones() {
    local dry_run="$1"
    if [ "${WV_TOMBSTONE_COMPACTION:-0}" != "1" ]; then
        echo -e "${RED}Error: tombstone compaction is off (set WV_TOMBSTONE_COMPACTION=1 in a repository whose clones are rostered with watermarks; see wv guide --procedure=prune-policy)${NC}" >&2
        return 1
    fi
    # Owner ruling R-q2 on wv-d41bea (2026-12-06): a replica of a repository
    # whose deltas are gitignored keeps its own copy of a delta after another
    # replica compacts it away, so once the tombstone is gone that copy is
    # unheld again and replays: the removed node comes back. Tombstones are
    # compacted only where the catalog travels by git. Lift path: a replica
    # registry census showing every replica synced (invariant I5).
    if ! _wv_deltas_tracked; then
        echo -e "${RED}Error: tombstone compaction refuses here: $WEAVE_DIR/deltas is not tracked by git (gitignored, or no repository).${NC}" >&2
        echo "  Another replica can keep a delta this one compacts away; with its tombstone gone, the deleted node would" >&2
        echo "  return from that copy (wv-d41bea). Compaction needs a git-tracked catalog, or a census of every replica (I5)." >&2
        return 1
    fi
    local roster_py="${WV_LIB_DIR:-$SCRIPT_DIR}/lib/wv-clone-roster.py"
    [ -f "$roster_py" ] || roster_py="${WV_LIB_DIR:-$SCRIPT_DIR}/wv-clone-roster.py"
    local unaccounted
    if ! unaccounted=$(python3 "$roster_py" check "$WEAVE_DIR" 2>&1); then
        echo -e "${RED}Error: the clone roster does not account for every writer; nothing compacted${NC}" >&2
        [ -n "$unaccounted" ] && echo "$unaccounted" | sed 's/^/  /' >&2
        return 1
    fi
    local watermark
    if ! watermark=$(python3 "$roster_py" watermark "$WEAVE_DIR" 2>&1); then
        echo -e "${RED}Error: every rostered clone needs a watermark line before tombstones compact; nothing compacted${NC}" >&2
        [ -n "$watermark" ] && echo "$watermark" | sed 's/^/  /' >&2
        return 1
    fi
    local floor
    floor=$(_prune_tombstone_floor_seq) && [[ "$floor" =~ ^[0-9]+$ ]] || {
        echo -e "${RED}Error: cannot date the 90-day tombstone floor; nothing compacted${NC}" >&2
        return 1
    }
    local where="lineage_seq > 0 AND lineage_seq < $watermark AND lineage_seq <= $floor"
    local n
    n=$(db_query "SELECT count(*) FROM tombstones WHERE $where;") || return 1
    echo "tombstones: $(db_query "SELECT count(*) FROM tombstones;") held; lowest clone watermark $watermark; 90-day floor at lineage seq $floor"
    if [ "${n:-0}" -eq 0 ]; then
        echo "No tombstone to compact."
        return 0
    fi
    if [ "$dry_run" = true ]; then
        echo -e "${YELLOW}Would compact $n tombstone(s)${NC}"
        return 0
    fi
    # Record what is removed (wv-ed2b49): with the tombstone gone, the held
    # creation delta is what keeps the node gone, and a load must not take its
    # absence for a hand edit.
    db_query "BEGIN IMMEDIATE;
        INSERT OR IGNORE INTO replay_held(id) SELECT 'compacted:' || kind || ':' || id FROM tombstones WHERE $where;
        DELETE FROM tombstones WHERE $where; COMMIT;" || {
        echo -e "${RED}Error: compaction refused by the database; nothing compacted${NC}" >&2
        return 1
    }
    _redump_state_after_removal "$n" || true
    echo -e "${GREEN}✓${NC} Compacted $n tombstone(s)"
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_prune — Archive old done nodes
# ═══════════════════════════════════════════════════════════════════════════

cmd_prune() {
    # Prune policy (owner ruling 2026-11-10, wv-3937eb; design note in
    # templates/procedures/prune-policy.md). A prune is an explicit command: it
    # never runs from a hook or a session end (the 2026-11-09 session-end prune
    # removed 615 nodes live work still cited, wv-5e5f18). The default age is
    # 30 days: 48 hours is what selected those 615.
    if [ "${WV_CALL_SOURCE:-}" = "hook" ]; then
        echo -e "${RED}Error: wv prune does not run from a hook or a session end; run it yourself (wv prune --dry-run first)${NC}" >&2
        return 1
    fi
    local age="30 days"
    local dry_run=false
    local orphans_only=false
    local compact=false
    local compact_archive=false backup=""

    while [ $# -gt 0 ]; do
        case "$1" in
            --age=*) age="${1#*=}" ;;
            --dry-run) dry_run=true ;;
            --orphans-only) orphans_only=true ;;
            --compact-tombstones) compact=true ;;
            --compact-archive) compact_archive=true ;;
            --backup=*) backup="${1#*=}" ;;
            # An unknown flag used to be dropped, so a typo ran an ordinary prune.
            *) _wv_reject_arg prune "$1"; return 1 ;;
        esac
        shift
    done
    wv_require_graph || return 1
    if [ "$compact" = true ]; then
        _prune_compact_tombstones "$dry_run"
        return $?
    fi
    if [ "$compact_archive" = true ]; then
        _prune_compact_archive "$dry_run" "$backup"
        return $?
    fi

    # Validate age format: must be Nh or Nd (numeric hours or days)
    local age_num age_unit
    case "$age" in
        *h) age_num="${age%h}"; age_unit="hours" ;;
        *d) age_num="${age%d}"; age_unit="days" ;;
        *" hours") age_num="${age% hours}"; age_unit="hours" ;;
        *" days") age_num="${age% days}"; age_unit="days" ;;
        *)
            echo -e "${RED}Error: invalid age format '$age' (use Nh or Nd, e.g. 48h, 7d)${NC}" >&2
            return 1
            ;;
    esac

    # Validate numeric part
    if ! [[ "$age_num" =~ ^[0-9]+$ ]]; then
        echo -e "${RED}Error: invalid age format '$age' (numeric value required)${NC}" >&2
        return 1
    fi

    # Minimum age guard: reject 0h/0d to prevent accidental mass deletion
    # (bypassed when --orphans-only: the orphan filter is its own safety constraint)
    if [ "$age_num" -eq 0 ] && [ "$orphans_only" = false ]; then
        echo -e "${RED}Error: age=0 would delete all done nodes — use a positive value${NC}" >&2
        return 1
    fi

    # Build age clause — skipped entirely for --orphans-only (no age gate needed)
    local age_clause=""
    if [ "$orphans_only" = false ]; then
        age_clause="AND updated_at < datetime('now', '-${age_num} ${age_unit}')"
    fi

    # Build orphan filter clause
    local orphan_clause=""
    if [ "$orphans_only" = true ]; then
        orphan_clause="AND id NOT IN (SELECT source FROM edges) AND id NOT IN (SELECT target FROM edges)"
    fi

    # Selection. base: done nodes past the age (or orphans). Each exclusion is
    # one row of excl(id, why), so --dry-run can say what each rule kept:
    #   - finding and memory nodes (by kind or text prefix): a finding is the
    #     record of a defect, a memory graduates project-locally (wv-ab5f6c);
    #   - epic, plan and decision nodes: the record of intent and rulings;
    #   - a node whose pitfall no resolver edge has addressed;
    #   - a node a live node still references: an edge INTO it from a node
    #     outside base, or its id in that node's text or metadata. The reference
    #     direction is what `wv impact` reads; a done node's own edge out to a
    #     live parent does not keep it.
    # tombstones has no _warp trigger, so this whole selection is read-only.
    local kind_sql
    kind_sql=$(wv_kind_sql b)
    local prune_cte="
        WITH base AS (
            SELECT id, text, updated_at, metadata FROM nodes
            WHERE status = 'done'
            $age_clause
            $orphan_clause
        ),
        excl AS (
            SELECT b.id, 'finding or memory' AS why FROM base b
            WHERE COALESCE($kind_sql, '') IN ('finding', 'memory')
               OR $(_wv_finding_prefix_sql b)
            UNION ALL
            SELECT b.id, 'epic, plan or decision' FROM base b
            WHERE COALESCE($kind_sql, '') IN ('epic', 'plan', 'decision')
               OR ltrim(b.text) LIKE 'epic(%' OR ltrim(b.text) LIKE 'plan(%'
               OR ltrim(b.text) LIKE 'decision(%'
            UNION ALL
            SELECT b.id, 'unresolved pitfall' FROM base b
            WHERE json_extract(b.metadata, '\$.pitfall') IS NOT NULL
              AND b.id NOT IN (SELECT pitfall FROM ($(wv_pitfall_resolver_edges_sql)))
            UNION ALL
            SELECT b.id, 'referenced by a live node' FROM base b
            WHERE EXISTS (SELECT 1 FROM edges e
                          WHERE e.target = b.id AND e.source NOT IN (SELECT id FROM base))
               OR EXISTS (SELECT 1 FROM nodes m
                          WHERE m.id NOT IN (SELECT id FROM base)
                            AND (instr(m.text, b.id) > 0 OR instr(COALESCE(m.metadata, ''), b.id) > 0))
        )"
    local candidates
    candidates=$(db_query "$prune_cte
        SELECT id, text, updated_at FROM base
        WHERE id NOT IN (SELECT id FROM excl)
        ORDER BY updated_at;") || { echo -e "${RED}Error: prune could not read the graph; nothing pruned${NC}" >&2; return 1; }
    local kept
    kept=$(db_query "$prune_cte
        SELECT why || ': ' || count(DISTINCT id) FROM excl GROUP BY why ORDER BY why;")

    # A node whose GitHub issue is still open is not pruned (owner ruling
    # 2026-11-10): an open issue is live work's claim on it. The gh calls are
    # per candidate with an issue, as the issue-closing loop before this ruling
    # was; a gh that cannot answer keeps the node (fail closed).
    if [ -n "$candidates" ] && command -v gh >/dev/null 2>&1; then
        local repo="" _with_issue
        _with_issue=$(echo "$candidates" | cut -d'|' -f1 | while read -r id; do
            [ -n "$id" ] || continue
            local gh_num
            gh_num=$(db_query "SELECT json_extract(metadata, '\$.gh_issue') FROM nodes WHERE id='$(sql_escape "$id")';" 2>/dev/null)
            [ -n "$gh_num" ] && [ "$gh_num" != "null" ] && printf '%s %s\n' "$id" "$gh_num"
        done)
        if [ -n "$_with_issue" ]; then
            repo=$(gh repo view --json nameWithOwner -q '.nameWithOwner' 2>/dev/null || echo "")
            local _open_ids="" _open_n=0 id gh_num gh_state
            while read -r id gh_num; do
                [ -n "$id" ] || continue
                if [ -n "$repo" ]; then
                    gh_state=$(gh issue view "$gh_num" --repo "$repo" --json state -q '.state' 2>/dev/null || echo "")
                else
                    gh_state=""
                fi
                if [ "$gh_state" != "CLOSED" ]; then
                    _open_ids+="$id"$'\n'; _open_n=$((_open_n + 1))
                fi
            done <<< "$_with_issue"
            if [ "$_open_n" -gt 0 ]; then
                # ids through ENVIRON: BSD awk refuses a newline in a -v value (wv-27b2f5)
                candidates=$(WV_AWK_IDS="$_open_ids" awk 'BEGIN{n=split(ENVIRON["WV_AWK_IDS"],a,"\n"); for(i=1;i<=n;i++) if(a[i]!="") skip[a[i]]=1} {split($0,f,"|"); if(!(f[1] in skip)) print}' <<< "$candidates")
                kept="${kept:+$kept$'\n'}open or unverified GitHub issue: $_open_n"
            fi
        fi
    fi

    if [ -z "$candidates" ]; then
        echo "No nodes to prune."
        [ -n "$kept" ] && echo "$kept" | sed 's/^/  kept — /'
        return 0
    fi
    
    # Today's archive dedups the archive WRITE below, never the candidates: a node
    # still in the graph is not pruned, whatever the archive says. Filtering the
    # candidates by it made a prune whose transaction failed, or a node a replay
    # resurrected, unprunable for the rest of the day, reported as "already
    # archived" with exit 0 (wv-aec7de).
    local archive_dir="$WEAVE_DIR/archive"
    local archive_file="$archive_dir/$(date +%Y-%m-%d).jsonl"

    local count
    count=$(( $(echo "$candidates" | wc -l) ))

    if [ "$dry_run" = true ]; then
        echo -e "${YELLOW}Would prune $count nodes:${NC}"
        echo "$candidates" | while IFS='|' read -r id text updated; do
            echo "  $id: $text (updated: $updated)"
        done
        [ -n "$kept" ] && echo "$kept" | sed 's/^/  kept — /'
        return 0
    fi

    # The archive is the cold tier: a pruned node is evicted, not deleted, so its
    # row must be in .weave/archive/ before its tombstone is written (wv-9aba8b).
    # A DB foreign to WEAVE_DIR is not this repository's graph (wv-5d5ef2,
    # wv-7ab3cd): prune refuses there. It used to skip the archive and still
    # tombstone the nodes and print an archive path it never wrote (wv-056f86).
    if _wv_db_foreign_to_weave_dir; then
        echo -e "${RED}Error: WV_DB is overridden without WEAVE_DIR, so this database is not this repository's graph; prune needs both to archive what it removes. Nothing pruned.${NC}" >&2
        return 1
    fi
    local ids
    ids=$(echo "$candidates" | cut -d'|' -f1 | while read -r _id; do printf '%s,' "$(sql_escape "$_id")"; done | sed 's/,$//')
    local id_list="'${ids//,/\',\'}'"
    mkdir -p "$archive_dir" || { echo -e "${RED}Error: cannot create $archive_dir; nothing pruned${NC}" >&2; return 1; }
    # One row per node, with its incident edges (unarchive --with-edges restores
    # them). A row identical to one any archive file already holds is not
    # appended again: the archive is committed and travels, so it holds the
    # latest row per node, not one copy per prune (wv-9aba8b).
    local _arch_nodes _arch_edges _arch_rows
    if ! _arch_nodes=$(db_query_json "SELECT * FROM nodes WHERE id IN ($id_list)") \
        || ! _arch_edges=$(db_query_json "SELECT * FROM edges WHERE source IN ($id_list) OR target IN ($id_list)"); then
        echo -e "${RED}Error: could not read the rows to archive; nothing pruned${NC}" >&2
        return 1
    fi
    # The archive and the edges reach jq as files, never as one argument: the
    # archive grows without bound (wv-a05dcd). An archive with a row that does
    # not parse refuses the prune (wv-63bc5f): read as empty, it hid every row
    # already there, and an append onto a torn row would fuse with it.
    local _arch_have
    _arch_have=$(mktemp) || return 1
    if ! _wv_archive_rows "$archive_dir" > "$_arch_have"; then
        rm -f -- "$_arch_have"
        echo -e "${RED}Error: could not read the archive; nothing pruned${NC}" >&2
        return 1
    fi
    if ! _arch_rows=$(jq -c \
            --slurpfile edges <(printf '%s\n' "${_arch_edges:-[]}") \
            --slurpfile have <(jq -c 'del(.edges)' "$_arch_have") '
            .[] | . as $n
            | select(any($have[]; . == $n) | not)
            | . + {edges: [($edges[0] // [])[] | select(.source == $n.id or .target == $n.id)]}' <<< "${_arch_nodes:-[]}"); then
        rm -f -- "$_arch_have"
        echo -e "${RED}Error: could not build the archive rows; nothing pruned${NC}" >&2
        return 1
    fi
    rm -f -- "$_arch_have"
    if [ -n "$_arch_rows" ] && ! printf '%s\n' "$_arch_rows" | _wv_archive_append "$archive_file"; then
        echo -e "${RED}Error: could not write $archive_file; nothing pruned${NC}" >&2
        return 1
    fi
    # No tombstone without a cold-tier row (wv-9aba8b): every candidate must be in
    # the archive now, whether written here or already there.
    local _arch_missing _arch_ids
    _arch_have=$(mktemp) || return 1
    if ! _wv_archive_rows "$archive_dir" > "$_arch_have" || ! _arch_ids=$(jq -r '.id' "$_arch_have"); then
        rm -f -- "$_arch_have"
        echo -e "${RED}Error: could not read the archive back after writing it; nothing pruned${NC}" >&2
        return 1
    fi
    rm -f -- "$_arch_have"
    _arch_missing=$(sort -u <<< "$_arch_ids" | comm -13 - <(echo "$candidates" | cut -d'|' -f1 | sort -u))
    if [ -n "$_arch_missing" ]; then
        echo -e "${RED}Error: not in the archive after writing it, so not pruned: $(printf '%s' "$_arch_missing" | paste -sd' ' -)${NC}" >&2
        return 1
    fi

    # Collect nodes affected by edge deletion for cache invalidation
    # Include: pruned nodes + any nodes connected to them
    local affected_nodes
    affected_nodes=$(echo "$candidates" | cut -d'|' -f1 | tr '\n' ' ')
    local connected_sources
    connected_sources=$(db_query "SELECT DISTINCT source FROM edges WHERE target IN ('${ids//,/\',\'}');" | tr '\n' ' ')
    local connected_targets
    connected_targets=$(db_query "SELECT DISTINCT target FROM edges WHERE source IN ('${ids//,/\',\'}');" | tr '\n' ' ')
    affected_nodes="$affected_nodes $connected_sources $connected_targets"
    # Nodes a pruned node blocks: their status is recomputed after the prune
    # (wv-81338c). Pruned nodes are done, so this only clears a status that was
    # already stale; the UPDATE runs after the non-propagating transaction on
    # purpose, so the corrected status reaches every clone.
    local prune_blocked
    # shellcheck disable=SC2046  # one ID per word
    prune_blocked=$(_blocks_targets_of $(echo "$candidates" | cut -d'|' -f1)) || return 1

    # No issue is closed here: a candidate with an open issue was kept above.

    # Capture the lineage of every node (and its incident edges) BEFORE the
    # DELETEs run, so the tombstones written below carry the highest lineage each
    # row held. Deletion intent then travels cross-machine as `tombstones` rows in
    # state.sql (wv-0d5e07), replacing the gitignored .weave/.prune_epoch.
    local _prune_agent
    _prune_agent="$(resolve_agent_id 2>/dev/null || echo unknown)"
    local _tomb_pairs="" _tomb_one   # db_capture_tombstones lines for every candidate
    while read -r id; do
        [ -n "$id" ] || continue
        if ! _tomb_one=$(db_capture_tombstones "$id"); then
            echo -e "${RED}Error: could not read the lineage of $id; nothing pruned${NC}" >&2
            return 1
        fi
        _tomb_pairs+="${_tomb_one}"$'\n'
    done < <(echo "$candidates" | cut -d'|' -f1)
    local _tomb_sql
    if ! _tomb_sql=$(db_tombstones_sql "$_prune_agent" <<< "$_tomb_pairs"); then
        echo -e "${RED}Error: could not build the prune tombstones; nothing pruned${NC}" >&2
        return 1
    fi

    # Delete nodes and orphaned edges in a single atomic transaction.
    # DELETEs must NOT leak into delta files. Prune decisions are local:
    # a node pruned on this agent may still be active on another agent's timeline.
    # If the DELETEs were emitted as a delta and replayed on that agent, it would
    # lose nodes it is still working with. Prune is intentionally non-propagating.
    #
    # The transaction wraps both the DELETEs and the _warp_changes reset in one
    # sqlite3 invocation — no window for a concurrent auto_sync to snapshot the
    # trigger-generated rows between DELETE and reset.
    #
    # The cross-machine tombstones (one per pruned node and incident edge) land in
    # the SAME transaction, as wv delete's do: on 2026-11-09 they were a separate,
    # unchecked call, failed while the DELETEs succeeded, and every fresh load then
    # resurrected 615 pruned nodes (wv-aec7de). tombstones has no _warp trigger,
    # so these INSERTs do not leak into deltas — prune stays non-propagating; the
    # rows travel only via state.sql and each clone's _reconcile_tombstones
    # re-enforces them after replay. A refused transaction prunes nothing.
    local prune_sql="BEGIN IMMEDIATE;"$'\n'"$_tomb_sql"$'\n'
    while read -r id; do
        local esc_id
        esc_id="$(sql_escape "$id")"
        prune_sql+="DELETE FROM edges WHERE source='$esc_id' OR target='$esc_id';"
        prune_sql+="DELETE FROM node_files WHERE node_id='$esc_id';"
        prune_sql+="DELETE FROM nodes WHERE id='$esc_id';"
    done < <(echo "$candidates" | cut -d'|' -f1)
    prune_sql+="DELETE FROM _warp_changes;COMMIT;"
    if ! db_query "$prune_sql"; then
        echo -e "${RED}Error: prune refused by the database; nothing pruned, no tombstones written (the archive at $archive_file lists what it would have removed)${NC}" >&2
        return 1
    fi
    if [ -n "$prune_blocked" ]; then
        # shellcheck disable=SC2086  # one ID per word
        _recompute_blocked_targets $prune_blocked >/dev/null || {
            echo -e "${RED}Error: pruned, but could not recompute the status of: $prune_blocked${NC}" >&2
            return 1
        }
    fi

    # Re-dump state.sql so it no longer contains pruned nodes.
    # Without this, wv load would resurrect them from the stale snapshot.
    _redump_state_after_removal "$(printf '%s\n' "$candidates" | grep -c .)" || true

    # Invalidate context cache for all affected nodes
    # shellcheck disable=SC2086  # word-split intentional — affected_nodes is space-delimited ID list
    invalidate_context_cache $affected_nodes

    echo -e "${GREEN}✓${NC} Pruned $count nodes → $archive_file"
    [ -n "$kept" ] && echo "$kept" | sed 's/^/  kept — /'
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# _learnings_dedup — Find similar learnings via token overlap (Jaccard)
# ═══════════════════════════════════════════════════════════════════════════

_learnings_dedup() {
    local results="$1"
    local format="$2"

    if [ -z "$results" ] || [ "$results" = "[]" ]; then
        if [ "$format" = "json" ]; then echo "[]"; else echo "No learnings to compare."; fi
        return
    fi

    # Extract id + combined learning text per node into TSV
    local learning_tsv
    learning_tsv=$(echo "$results" | jq -r '.[] |
        .id as $id |
        (.metadata // "{}") |
        (if type == "string" then fromjson else . end) |
        [$id, ([.decision, .pattern, .pitfall, .learning] | map(select(. != null)) | join(" "))] |
        @tsv' 2>/dev/null)

    if [ -z "$learning_tsv" ]; then
        if [ "$format" = "json" ]; then echo "[]"; else echo "No learnings to compare."; fi
        return
    fi

    # Use awk for pairwise Jaccard similarity (>60% threshold)
    local pairs
    pairs=$(echo "$learning_tsv" | awk -F'\t' '
    {
        id[NR] = $1
        text[NR] = tolower($2)
        n = NR
    }
    END {
        for (i = 1; i <= n; i++) {
            # Tokenize text[i]
            split(text[i], toks_i, /[^a-z0-9]+/)
            delete set_i
            ni = 0
            for (t in toks_i) {
                w = toks_i[t]
                if (length(w) > 2 && !(w in set_i)) { set_i[w] = 1; ni++ }
            }

            for (j = i + 1; j <= n; j++) {
                # Tokenize text[j]
                split(text[j], toks_j, /[^a-z0-9]+/)
                delete set_j
                nj = 0
                for (t in toks_j) {
                    w = toks_j[t]
                    if (length(w) > 2 && !(w in set_j)) { set_j[w] = 1; nj++ }
                }

                # Intersection
                inter = 0
                for (w in set_i) {
                    if (w in set_j) inter++
                }

                # Jaccard = intersection / union
                union_size = ni + nj - inter
                if (union_size > 0) {
                    jaccard = inter / union_size
                    if (jaccard >= 0.6) {
                        printf "%s\t%s\t%.0f\n", id[i], id[j], jaccard * 100
                    }
                }
            }
        }
    }')

    if [ -z "$pairs" ]; then
        if [ "$format" = "json" ]; then
            echo "[]"
        else
            echo "No duplicate learnings found (threshold: 60% token overlap)."
        fi
        return
    fi

    if [ "$format" = "json" ]; then
        echo "$pairs" | awk -F'\t' '{
            printf "{\"id_a\":\"%s\",\"id_b\":\"%s\",\"similarity\":%s}\n", $1, $2, $3
        }' | jq -s '.'
    else
        echo -e "${CYAN}Potential Duplicate Learnings${NC} (≥60% token overlap)"
        echo ""
        printf "  %-10s %-10s %s\n" "Node A" "Node B" "Similarity"
        printf "  %-10s %-10s %s\n" "──────────" "──────────" "──────────"
        echo "$pairs" | while IFS=$'\t' read -r id_a id_b sim; do
            printf "  ${YELLOW}%-10s${NC} ${YELLOW}%-10s${NC} %s%%\n" "$id_a" "$id_b" "$sim"
        done
        echo ""
        echo "Review with: wv show <id>"
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_unarchive — Restore a pruned node from .weave/archive/ JSONL
# ═══════════════════════════════════════════════════════════════════════════

cmd_unarchive() {
    local node_id=""
    local dry_run=false
    local with_edges=false

    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run)     dry_run=true ;;
            --with-edges)  with_edges=true ;;
            --help|-h)
                echo "Usage: wv unarchive <id> [--dry-run] [--with-edges]"
                echo ""
                echo "  Restore a pruned node from .weave/archive/ back into the live graph."
                echo "  The most recent archive entry is used when duplicates exist."
                echo ""
                echo "  --dry-run      Show what would be restored without writing"
                echo "  --with-edges   Also reconstruct edges whose other endpoint is live"
                return 0
                ;;
            wv-*)
                # A second id replaced the first, which was never restored (wv-51bd63).
                [ -z "$node_id" ] || { _wv_reject_arg unarchive "$1"; return 1; }
                node_id="$1" ;;
            *)
                echo -e "${RED}Error: unknown argument: $1${NC}" >&2
                echo "Usage: wv unarchive <id> [--dry-run] [--with-edges]" >&2
                return 1
                ;;
        esac
        shift
    done

    if [ -z "$node_id" ]; then
        echo -e "${RED}Error: node ID required (e.g. wv-a1b2c3)${NC}" >&2
        echo "Usage: wv unarchive <id> [--dry-run] [--with-edges]" >&2
        return 1
    fi

    local archive_dir="$WEAVE_DIR/archive"
    if [ ! -d "$archive_dir" ]; then
        echo -e "${RED}Error: no archive directory at $archive_dir${NC}" >&2
        return 1
    fi

    # The latest record for this id across every archive file: files by name
    # (dated), rows in file order, the last match wins. Matched on the id field,
    # never by grepping the line, which an edge or a text naming the id would
    # also match (wv-9aba8b). Read file by file; a row that does not parse
    # refuses, naming file:line, rather than reading as "not found" (wv-63bc5f).
    local record
    if ! record=$(_wv_archive_latest "$archive_dir" "$node_id"); then
        echo -e "${RED}Error: could not read the archive; nothing restored${NC}" >&2
        return 1
    fi

    if [ -z "$record" ]; then
        echo -e "${RED}Error: node $node_id not found in archive${NC}" >&2
        echo "  Archive: $archive_dir" >&2
        echo "  Available: $(( $(ls "$archive_dir"/*.jsonl 2>/dev/null | wc -l) )) file(s)" >&2
        return 1
    fi

    # Parse fields from the archive record
    local r_text r_status r_metadata r_alias r_created r_updated
    r_text=$(     echo "$record" | jq -r '.text     // ""' 2>/dev/null)
    r_status=$(   echo "$record" | jq -r '.status   // "done"' 2>/dev/null)
    r_metadata=$( echo "$record" | jq -c '.metadata // {}' 2>/dev/null)
    r_alias=$(    echo "$record" | jq -r '.alias    // ""' 2>/dev/null)
    r_created=$(  echo "$record" | jq -r '.created_at // ""' 2>/dev/null)
    r_updated=$(  echo "$record" | jq -r '.updated_at // ""' 2>/dev/null)

    # Check if node already exists in live DB
    local existing
    existing=$(db_query "SELECT id FROM nodes WHERE id='$(sql_escape "$node_id")';" 2>/dev/null || echo "")
    if [ -n "$existing" ]; then
        echo -e "${YELLOW}Warning: node $node_id already exists in live graph — skipping${NC}" >&2
        return 0
    fi

    if [ "$dry_run" = true ]; then
        echo -e "${CYAN}[dry-run] Would restore:${NC}"
        echo "  ID:     $node_id"
        echo "  Text:   $r_text"
        echo "  Status: $r_status"
        if [ -n "$r_alias" ]; then echo "  Alias:  $r_alias"; fi
        if [ "$with_edges" = true ]; then
            local edges_count
            edges_count=$(echo "$record" | jq '.edges // [] | length' 2>/dev/null || echo "0")
            echo "  Edges:  --with-edges (live-endpoint check at restore time)"
        fi
        return 0
    fi

    # Insert the node
    local alias_val="NULL"
    [ -n "$r_alias" ] && alias_val="'$(sql_escape "$r_alias")'"
    local created_val="CURRENT_TIMESTAMP"
    [ -n "$r_created" ] && created_val="'$(sql_escape "$r_created")'"
    local updated_val="CURRENT_TIMESTAMP"
    [ -n "$r_updated" ] && updated_val="'$(sql_escape "$r_updated")'"

    local insert_sql
    insert_sql="INSERT INTO nodes (id, text, status, metadata, alias, created_at, updated_at)
        VALUES (
            '$(sql_escape "$node_id")',
            '$(sql_escape "$r_text")',
            '$(sql_escape "$r_status")',
            '$(sql_escape "$r_metadata")',
            $alias_val,
            $created_val,
            $updated_val
        );"

    if ! db_query "$insert_sql" 2>/dev/null; then
        echo -e "${RED}Error: failed to insert node $node_id${NC}" >&2
        return 1
    fi

    # Clear any deletion tombstone for this id (wv-0d5e07). Without this the
    # restored row (lineage_seq 0 from the archive) sits at or below its tombstone
    # and _reconcile_tombstones would delete it again on the next wv load.
    db_query "DELETE FROM tombstones WHERE kind='node' AND id='$(sql_escape "$node_id")';" 2>/dev/null || true

    echo -e "${GREEN}✓${NC} Restored: $node_id — $r_text"

    if [ "$with_edges" = true ]; then
        # Prune archives each node with its incident edges (wv-9aba8b). Restore
        # those whose other endpoint is live now and that the graph does not
        # already hold, and clear their tombstones as for the node.
        local _ue_restored=0 _ue_skipped=0 _ue_row _ue_src _ue_tgt _ue_type _ue_w _ue_ctx _ue_ca _ue_other
        while IFS= read -r _ue_row; do
            [ -n "$_ue_row" ] || continue
            _ue_src=$(jq -r '.source' <<< "$_ue_row"); _ue_tgt=$(jq -r '.target' <<< "$_ue_row")
            _ue_type=$(jq -r '.type' <<< "$_ue_row")
            _ue_other=$_ue_tgt; [ "$_ue_src" = "$node_id" ] || _ue_other=$_ue_src
            if [ -z "$(db_query "SELECT 1 FROM nodes WHERE id='$(sql_escape "$_ue_other")';" 2>/dev/null)" ]; then
                _ue_skipped=$((_ue_skipped + 1)); continue
            fi
            _ue_w=$(jq -r 'if .weight == null then "NULL" else (.weight | tonumber | tostring) end' <<< "$_ue_row") || _ue_w=NULL
            if [ "$(jq -r '.context == null' <<< "$_ue_row")" = true ]; then
                _ue_ctx=NULL
            else
                _ue_ctx="'$(sql_escape "$(jq -r '.context | if type == "string" then . else tojson end' <<< "$_ue_row")")'"
            fi
            _ue_ca=$(jq -r '.created_at // empty' <<< "$_ue_row")
            if ! db_query "INSERT OR IGNORE INTO edges (source, target, type, weight, context, created_at)
                VALUES ('$(sql_escape "$_ue_src")', '$(sql_escape "$_ue_tgt")', '$(sql_escape "$_ue_type")',
                        $_ue_w, $_ue_ctx, $([ -n "$_ue_ca" ] && echo "'$(sql_escape "$_ue_ca")'" || echo CURRENT_TIMESTAMP));
                DELETE FROM tombstones WHERE kind='edge' AND id='$(sql_escape "$_ue_src:$_ue_tgt:$_ue_type")';" 2>/dev/null; then
                echo -e "${RED}Error: restored $node_id but could not restore edge $_ue_src -[$_ue_type]-> $_ue_tgt${NC}" >&2
                return 1
            fi
            _ue_restored=$((_ue_restored + 1))
        done < <(jq -c '.edges // [] | .[]' <<< "$record")
        echo -e "  ${DIM}Edges: $_ue_restored restored, $_ue_skipped skipped (other endpoint not in the graph)${NC}"
    fi

    echo -e "  ${DIM}Status: $r_status${NC}"
    if [ -n "$r_alias" ]; then echo -e "  ${DIM}Alias: $r_alias${NC}"; fi

    invalidate_context_cache "$node_id"
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_learnings — Show captured learnings
# ═══════════════════════════════════════════════════════════════════════════

cmd_learnings() {
    local format="text"
    local node_filter=""
    local show_graph=false
    local category_filter=""
    local grep_filter=""
    local recent_limit=""
    local min_quality=""
    local dedup=false
    local mode_arg=""
    local show_all=false

    while [ $# -gt 0 ]; do
        case "$1" in
            --json) format="json" ;;
            --node=*) node_filter="${1#*=}" ;;
            --show-graph) show_graph=true ;;
            --category=*|--cat=*) category_filter="${1#*=}" ;;
            --grep=*) grep_filter="${1#*=}" ;;
            --recent=*) recent_limit="${1#*=}" ;;
            --min-quality=*) min_quality="${1#*=}" ;;
            --dedup) dedup=true ;;
            --mode=*) mode_arg="${1#*=}" ;;
            --all) show_all=true ;;
            --stale=*)
                echo -e "${RED}Error: --stale is not supported by 'wv learnings'${NC}" >&2
                echo "Did you mean: wv findings list --stale=${1#--stale=} ?" >&2
                return 1
                ;;
            --*)
                echo -e "${RED}Error: unknown option: $1${NC}" >&2
                echo "Run 'wv help learnings' for usage." >&2
                return 1
                ;;
        esac
        shift
    done
    wv_require_graph || return 1
    local mode
    mode=$(wv_resolve_mode "$mode_arg")

    # Validate category filter
    if [ -n "$category_filter" ]; then
        case "$category_filter" in
            decision|pattern|pitfall|learning) ;; # valid
            *)
                echo -e "${RED}Error: invalid category '$category_filter'${NC}" >&2
                echo "Valid categories: decision, pattern, pitfall, learning" >&2
                return 1
                ;;
        esac
    fi

    # Validate recent limit
    if [ -n "$recent_limit" ]; then
        if ! [[ "$recent_limit" =~ ^[0-9]+$ ]]; then
            echo -e "${RED}Error: --recent must be a number${NC}" >&2
            return 1
        fi
    fi

    # Build query based on filters
    local where_parts=""
    if [ -n "$category_filter" ]; then
        where_parts="json_extract(metadata, '\$.$category_filter') IS NOT NULL"
    else
        where_parts="(json_extract(metadata, '\$.decision') IS NOT NULL
           OR json_extract(metadata, '\$.pattern') IS NOT NULL
           OR json_extract(metadata, '\$.pitfall') IS NOT NULL
           OR json_extract(metadata, '\$.learning') IS NOT NULL)"
    fi

    if [ -n "$node_filter" ]; then
        where_parts="id = '$node_filter' AND $where_parts"
    fi

    if [ -n "$min_quality" ]; then
        where_parts="$where_parts AND COALESCE(json_extract(metadata, '\$.learning_hygiene'), 0) >= $min_quality"
    fi

    local limit_clause=""
    if [ -n "$recent_limit" ]; then
        limit_clause="LIMIT $recent_limit"
    fi

    local query="
        SELECT id, text, status, metadata FROM nodes
        WHERE $where_parts
        ORDER BY updated_at DESC, rowid DESC $limit_clause;
    "

    local results
    if [ "$format" = "json-v2" ]; then
        results=$(db_query_json_v2 "$query")
    else
        results=$(db_query_json "$query")
    fi

    # Apply grep filter to results (searches text, metadata values)
    if [ -n "$grep_filter" ] && [ -n "$results" ] && [ "$results" != "[]" ]; then
        results=$(echo "$results" | jq --arg pat "$grep_filter" \
            '[.[] | select((.text | ascii_downcase | test($pat; "i"))
                or (.metadata | tostring | ascii_downcase | test($pat; "i")))]' \
            2>/dev/null || echo "$results")
    fi

    # Filter junk/template learnings unless --all is specified.
    # Nodes with structured keys (decision/pattern/pitfall) but no raw learning
    # key are always kept — the junk filter only applies to the raw learning string.
    if [ "$show_all" != true ] && [ -n "$results" ] && [ "$results" != "[]" ]; then
        results=$(echo "$results" | jq '
            [.[] | select(
                ((.metadata // "{}") | if type == "string" then fromjson else . end) as $m |
                if (($m.decision // "") != "" or ($m.pattern // "") != "" or ($m.pitfall // "") != "")
                   and ($m.learning // "") == ""
                then true  # structured-only: always keep
                else
                    ($m.learning // "") |
                    (test("^closed via (gh|github) issue"; "i")
                     or test("^knowledge captured"; "i")
                     or test("^trivial fix$"; "i")
                     or test("^$")) | not
                end
            )]' 2>/dev/null || echo "$results")
    fi

    # Handle --dedup mode: find similar learnings
    if [ "$dedup" = true ]; then
        _learnings_dedup "$results" "$format"
        return
    fi

    # Agent/non-tty callers default to discover mode. Only apply an automatic
    # cap when the caller did not already request --recent, so explicit filters
    # keep their full search behavior before we trim the final result set.
    # Execute/full also get a (looser) safety cap so an interactive `wv learnings`
    # without filters cannot dump the whole corpus into the agent's context.
    local mode_limit=""
    if [ -z "$recent_limit" ]; then
        case "$mode" in
            bootstrap) mode_limit="5" ;;
            discover)  mode_limit="10" ;;
            execute|full) mode_limit="20" ;;
        esac
    fi
    if [ -n "$mode_limit" ] && [ -n "$results" ] && [ "$results" != "[]" ]; then
        results=$(echo "$results" | jq --argjson lim "$mode_limit" '.[0:$lim]' \
            2>/dev/null || echo "$results")
    fi

    if [ "$format" = "json" ] || [ "$format" = "json-v2" ]; then
        [ -z "$results" ] && echo "[]" || echo "$results"
        return
    fi

    local count
    [ -z "$results" ] && count=0 || count=$(echo "$results" | jq 'length' 2>/dev/null || echo "0")

    if [ "$count" = "0" ] || [ "$count" = "" ]; then
        echo "No learnings recorded yet."
        return
    fi

    # wv-18b8f5 (external code review round 3 re-audit): wv resolve rewrites
    # a contradicts edge into a supersedes edge and that protects wv
    # preflight, but a retracted learning kept printing verbatim here with no
    # marker -- the text is deliberately KEPT (not mutated), so it must be
    # KEPT AND LABELLED. One query up front (loser id -> winner id) covers
    # both formatters below without a per-row query in the fast text path.
    # The target replaces the source (contracts/edge-types-v1.json), so the
    # loser is the source; this read winner -> loser, which matched what
    # resolve wrote and labelled every remember --supersedes successor as
    # superseded by its predecessor (wv-76b361).
    local superseded_map
    superseded_map=$(db_query_json "SELECT source AS loser, target AS winner FROM edges WHERE type='supersedes';" 2>/dev/null | \
        jq -c '[.[] | {(.loser): .winner}] | add // {}' 2>/dev/null || echo '{}')

    # Fast path: single jq call formats all output (avoids N*9 subprocess spawns)
    if [ "$show_graph" != true ]; then
        _learnings_format_text "$results" "$superseded_map"
    else
        _learnings_format_graph "$results" "$superseded_map"
    fi
}

# _learnings_format_text — Compact token-optimised output (single jq call)
# Parses inline markers (decision:/pattern:/pitfall:) from the learning field.
# Uses top-level metadata keys if present, falls back to inline parsing.
_learnings_format_text() {
    local results="$1"
    local superseded_map="${2:-{\}}"
    local _green _yellow _cyan _nc
    printf -v _green '%b' "$GREEN"
    printf -v _yellow '%b' "$YELLOW"
    printf -v _cyan '%b' "$CYAN"
    printf -v _nc '%b' "$NC"
    echo "$results" | jq -r --arg G "$_green" --arg Y "$_yellow" \
        --arg C "$_cyan" --arg N "$_nc" --slurpfile SUP <(printf '%s' "$superseded_map") '
        # Every supersedes edge in the graph: a file, not argv (wv-200d36).
        $SUP[0] as $SUP |
        .[] |
        .id as $id | .text as $text |
        ($SUP[$id] // null) as $winner |
        ((.metadata // "{}") | if type == "string" then fromjson else . end) as $m |

        # Use top-level keys if present, else parse inline markers from learning
        ($m.decision // null) as $td |
        ($m.pattern // null) as $tp |
        ($m.pitfall // null) as $tpi |
        ($m.learning // "") as $raw |

        (if ($td or $tp or $tpi) then
          {decision: $td, pattern: $tp, pitfall: $tpi, note: null}
        elif ($raw | test("^(decision|pattern|pitfall):"; "i")) then
          ($raw | gsub(";\\s*(?<m>(decision|pattern|pitfall):)"; " | \(.m)"; "i")
               | until(test("\\|\\s*\\|") | not; gsub("\\|\\s*\\|"; "|"))) as $norm |
          ($norm | split(" | ") | map(select(length > 0) | gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)) | reduce .[] as $seg (
            {};
            if ($seg | test("^decision:"; "i")) then .decision = ($seg | sub("^decision:\\s*"; ""; "i"))
            elif ($seg | test("^pattern:"; "i")) then .pattern = ($seg | sub("^pattern:\\s*"; ""; "i"))
            elif ($seg | test("^pitfall:"; "i")) then .pitfall = ($seg | sub("^pitfall:\\s*"; ""; "i"))
            else
              if .pitfall then .pitfall = .pitfall + " | " + $seg
              elif .pattern then .pattern = .pattern + " | " + $seg
              elif .decision then .decision = .decision + " | " + $seg
              else .note = ((.note // "") + (if .note then " | " else "" end) + $seg)
              end
            end
          ))
        elif ($raw | length > 0) then
          {note: $raw}
        else
          {}
        end) as $p |

        ($C + $id + $N + ": " + ($text | .[0:72])),
        (if $winner then "  " + $Y + "[SUPERSEDED by " + $winner + "]" + $N + " — retained verbatim below, not authoritative" else empty end),
        (if $p.decision then "  " + $G + "Decision:" + $N + " " + $p.decision else empty end),
        (if $p.pattern  then "  " + $G + "Pattern:"  + $N + "  " + $p.pattern  else empty end),
        (if $p.pitfall  then "  " + $Y + "Pitfall:"  + $N + "  " + $p.pitfall  else empty end),
        (if $p.note     then "  Note: " + $p.note else empty end),
        ""
    ' 2>/dev/null
}

# _learnings_format_graph — Slow path: per-row DB queries for --show-graph edges
_learnings_format_graph() {
    local results="$1"
    local superseded_map="${2:-{\}}"
    echo "$results" | jq -c '.[]' | while read -r row; do
        # Extract all fields in one jq call, parsing inline markers from learning
        eval "$(echo "$row" | jq -r '
            .id as $id | .text as $text | .status as $status |
            ((.metadata // "{}") | if type == "string" then fromjson else . end) as $m |
            ($m.decision // null) as $td |
            ($m.pattern // null) as $tp |
            ($m.pitfall // null) as $tpi |
            ($m.learning // "") as $raw |
            (if ($td or $tp or $tpi) then
              {d: ($td // ""), p: ($tp // ""), pi: ($tpi // ""), n: ""}
            elif ($raw | test("^(decision|pattern|pitfall):"; "i")) then
              ($raw | gsub(";\\s*(?<m>(decision|pattern|pitfall):)"; " | \(.m)"; "i")
                   | until(test("\\|\\s*\\|") | not; gsub("\\|\\s*\\|"; "|"))) as $norm |
              ($norm | split(" | ") | map(select(length > 0) | gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)) | reduce .[] as $seg (
                {d:"",p:"",pi:"",n:""};
                if ($seg | test("^decision:"; "i")) then .d = ($seg | sub("^decision:\\s*"; ""; "i"))
                elif ($seg | test("^pattern:"; "i")) then .p = ($seg | sub("^pattern:\\s*"; ""; "i"))
                elif ($seg | test("^pitfall:"; "i")) then .pi = ($seg | sub("^pitfall:\\s*"; ""; "i"))
                else
                  if (.pi | length > 0) then .pi = .pi + " | " + $seg
                  elif (.p | length > 0) then .p = .p + " | " + $seg
                  elif (.d | length > 0) then .d = .d + " | " + $seg
                  else .n = (if (.n | length > 0) then .n + " | " else "" end) + $seg
                  end
                end
              ))
            else
              {d:"",p:"",pi:"",n:$raw}
            end) as $parsed |
            "id=" + ($id | @sh) +
            " text=" + ($text | @sh) +
            " status=" + ($status | @sh) +
            " decision=" + ($parsed.d | @sh) +
            " pattern=" + ($parsed.p | @sh) +
            " pitfall=" + ($parsed.pi | @sh) +
            " learning_note=" + ($parsed.n | @sh)
        ' 2>/dev/null)"

        echo -e "${CYAN}$id${NC}: $text"
        # wv-18b8f5: see cmd_learnings' own comment on the map this is built
        # from -- a superseded learning is retained verbatim on purpose, so
        # it must be labelled, not just kept.
        local _lg_winner
        _lg_winner=$(echo "$superseded_map" | jq -r --arg id "$id" '.[$id] // empty' 2>/dev/null)
        if [ -n "$_lg_winner" ]; then
            echo -e "  ${YELLOW}[SUPERSEDED by $_lg_winner]${NC} — retained verbatim below, not authoritative"
            local _lg_rationale
            _lg_rationale=$(db_query_json "SELECT context FROM edges WHERE type='supersedes' AND source='$id' AND target='$_lg_winner';" 2>/dev/null | \
                jq -r '.[0].context // "" | (try fromjson catch {}).reason // empty' 2>/dev/null)
            [ -n "$_lg_rationale" ] && echo "    Rationale: $_lg_rationale"
        fi
        [ -n "$decision" ] && echo -e "  ${GREEN}Decision:${NC} $decision"
        [ -n "$pattern" ]  && echo -e "  ${GREEN}Pattern:${NC}  $pattern"
        [ -n "$pitfall" ]  && echo -e "  ${YELLOW}Pitfall:${NC}  $pitfall"
        [ -n "$learning_note" ] && echo -e "  Note: $learning_note"

        # Check for addresses edges (outbound)
        local addresses_edges
        addresses_edges=$(db_query "
            SELECT target FROM edges
            WHERE source='$id' AND type='addresses'
        " 2>/dev/null || echo "")

        if [ -n "$addresses_edges" ]; then
            echo -e "  ${GREEN}Addresses:${NC}"
            echo "$addresses_edges" | while IFS= read -r target_id; do
                [ -z "$target_id" ] && continue
                local target_text target_pitfall
                target_text=$(db_query "SELECT text FROM nodes WHERE id='$target_id';" 2>/dev/null)
                target_pitfall=$(db_query_json "SELECT json(metadata) as metadata FROM nodes WHERE id='$target_id';" \
                    | jq -r '.[0].metadata | fromjson | .pitfall // empty' 2>/dev/null || echo "")
                echo "    - $target_id: $target_text"
                [ -n "$target_pitfall" ] && echo "      Pitfall: $target_pitfall"
            done
        fi

        # Check for addressed_by edges (inbound)
        local addressed_by
        addressed_by=$(db_query "
            SELECT source FROM edges
            WHERE target='$id' AND type='addresses'
        " 2>/dev/null || echo "")

        if [ -n "$addressed_by" ]; then
            echo -e "  ${GREEN}Addressed by:${NC}"
            echo "$addressed_by" | while IFS= read -r source_id; do
                [ -z "$source_id" ] && continue
                local source_text
                source_text=$(db_query "SELECT text FROM nodes WHERE id='$source_id';" 2>/dev/null)
                echo "    - $source_id: $source_text"
            done
        fi

        echo ""
    done
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_refs — Extract cross-references from text
# ═══════════════════════════════════════════════════════════════════════════

# ═══════════════════════════════════════════════════════════════════════════
# cmd_refs — Extract cross-references (decomposed into helpers)
# ═══════════════════════════════════════════════════════════════════════════

# Shared state for cmd_refs helpers
_refs_count=0
_refs_data=""

# Extract all reference types from input text into _refs_data (pipe-delimited).
# Sets _refs_count and _refs_data.
# Args: $1=input text, $2=max_refs
_refs_extract() {
    local input="$1" max_refs="$2"
    _refs_count=0
    _refs_data=""

    # 1. Weave node IDs (wv-xxxxxx) — confidence 0.9
    while IFS= read -r match; do
        [ -z "$match" ] && continue
        [ "$_refs_count" -ge "$max_refs" ] && break
        _refs_count=$((_refs_count + 1))
        _refs_data="${_refs_data}${_refs_count}|${match}|wv show ${match}|weave_id|0.9\n"
    done < <(echo "$input" | grep -oE '\bwv-[0-9a-fA-F]{4,}\b' | sort -u | head -n "$max_refs")

    # 2. GitHub issue references (gh-N or #N with lookbehind) — confidence 0.6
    while IFS= read -r match; do
        [ -z "$match" ] && continue
        [ "$_refs_count" -ge "$max_refs" ] && break
        local num
        num=$(echo "$match" | grep -oE '[0-9]+')
        _refs_count=$((_refs_count + 1))
        _refs_data="${_refs_data}${_refs_count}|${match}|gh issue view ${num}|github_issue|0.6\n"
    done < <(echo "$input" | grep -oE '(^|[^a-zA-Z0-9])#[0-9]+|gh-[0-9]+' | grep -oE 'gh-[0-9]+|#[0-9]+' | sort -u | head -n "$max_refs")

    # 3. ADR/RFC references — confidence 0.6
    while IFS= read -r match; do
        [ -z "$match" ] && continue
        [ "$_refs_count" -ge "$max_refs" ] && break
        _refs_count=$((_refs_count + 1))
        _refs_data="${_refs_data}${_refs_count}|${match}|rg -l \"${match}\" docs/|adr_rfc|0.6\n"
    done < <(echo "$input" | grep -oE '\b(ADR|RFC)-[0-9]+\b' | sort -u | head -n "$max_refs")

    # 4. File path references (src/..., docs/..., scripts/..., tests/...) — confidence 0.5
    while IFS= read -r match; do
        [ -z "$match" ] && continue
        [ "$_refs_count" -ge "$max_refs" ] && break
        local clean
        clean=$(echo "$match" | sed 's/[,.:;)]*$//')
        _refs_count=$((_refs_count + 1))
        _refs_data="${_refs_data}${_refs_count}|${clean}|cat ${clean}|file_path|0.5\n"
    done < <(echo "$input" | grep -oE '\b(src|docs|scripts|tests)/[a-zA-Z0-9_/.-]+' | sort -u | head -n "$max_refs")

    # 5. Legacy bead IDs (BEAD-xxx, MEM-xxx, BD-xxx) — deprecated
    while IFS= read -r match; do
        [ -z "$match" ] && continue
        [ "$_refs_count" -ge "$max_refs" ] && break
        _refs_count=$((_refs_count + 1))
        _refs_data="${_refs_data}${_refs_count}|${match}|# Legacy bead: ${match} (deprecated)|legacy_bead|0.2\n"
    done < <(echo "$input" | grep -oE '\b(BEAD|MEM|BD)-[0-9a-zA-Z]+\b' | sort -u | head -n "$max_refs")

    # 6. "See Note N" style references — deprecated
    while IFS= read -r match; do
        [ -z "$match" ] && continue
        [ "$_refs_count" -ge "$max_refs" ] && break
        local note_id
        note_id=$(echo "$match" | grep -oE '[0-9]+')
        _refs_count=$((_refs_count + 1))
        _refs_data="${_refs_data}${_refs_count}|${match}|rg -n \"Note ${note_id}\" docs/|see_note|0.3\n"
    done < <(echo "$input" | grep -oiE 'see note [0-9]+' | sort -u | head -n "$max_refs")
}

# Create edges from --from node to detected references.
# Args: $1=from_node, $2=source_file, $3=interactive (true/false)
_refs_link() {
    local from_node="$1" source_file="$2" interactive="$3"
    local detected_at
    detected_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")

    # Collect affected nodes for cache invalidation (use temp file to escape subshell)
    local cache_nodes_file
    cache_nodes_file=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
    echo "$from_node" > "$cache_nodes_file"

    echo -e "$_refs_data" | while IFS='|' read -r num ref cmd ref_type confidence; do
        [ -z "$num" ] && continue

        # Only weave_id refs can auto-link; others need --interactive
        local target_node=""
        local auto_link=false

        if [ "$ref_type" = "weave_id" ]; then
            target_node=$(db_query "SELECT id FROM nodes WHERE id='$ref';" 2>/dev/null)
            if [ -n "$target_node" ]; then
                auto_link=true
            fi
        fi

        if [ "$auto_link" = false ] && [ "$interactive" = false ]; then
            echo -e "  ${YELLOW}Skip${NC} ${ref} [${ref_type}] — use --interactive to confirm"
            continue
        fi

        # Interactive confirmation for non-auto refs
        if [ "$auto_link" = false ] && [ "$interactive" = true ]; then
            echo -en "  Link ${ref} [${ref_type}]? (y/n/e=edit) "
            read -r answer </dev/tty
            case "$answer" in
                y|Y) ;;
                e|E)
                    echo -n "  Target node ID: "
                    read -r target_node </dev/tty
                    if [ -z "$target_node" ]; then
                        echo -e "  ${YELLOW}Skipped${NC}"
                        continue
                    fi
                    local exists
                    exists=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$target_node';" 2>/dev/null)
                    if [ "$exists" = "0" ]; then
                        echo -e "  ${RED}Node $target_node not found, skipping${NC}"
                        continue
                    fi
                    ;;
                *)
                    echo -e "  ${YELLOW}Skipped${NC}"
                    continue
                    ;;
            esac

            if [ -z "$target_node" ]; then
                echo -e "  ${YELLOW}No target node for ${ref}, skipping${NC}"
                continue
            fi
        fi

        [ -z "$target_node" ] && continue

        # Determine edge type and weight
        local edge_type="references"
        local weight="$confidence"
        case "$ref_type" in
            adr_rfc) edge_type="relates_to" ;;
        esac

        # Build context JSON
        local ctx
        ctx=$(jq -c -n \
            --arg sf "$source_file" \
            --arg pat "$ref_type" \
            --arg ref "$ref" \
            --arg det "$detected_at" \
            '{source_file: $sf, pattern: $pat, reference: $ref, detected_at: $det}')
        ctx="${ctx//\'/\'\'}"

        db_query "INSERT INTO edges (source, target, type, weight, context, created_at)
            VALUES ('$from_node', '$target_node', '$edge_type', $weight, '$ctx', CURRENT_TIMESTAMP)
            ON CONFLICT(source, target, type) DO UPDATE SET
                weight = excluded.weight,
                context = excluded.context,
                created_at = CURRENT_TIMESTAMP;"

        echo "$target_node" >> "$cache_nodes_file"
        echo -e "  ${GREEN}✓${NC} ${from_node} → ${target_node} [${edge_type}, w=${weight}]"
    done

    # Invalidate context cache for all affected nodes
    local affected_nodes
    affected_nodes=$(cat "$cache_nodes_file" | tr '\n' ' ')
    rm -f "$cache_nodes_file"
    # shellcheck disable=SC2086  # word-split intentional — affected_nodes is space-delimited ID list
    invalidate_context_cache $affected_nodes

    echo -e "${GREEN}✓${NC} Link pass complete."
}

cmd_refs() {
    local input="" input_given=0
    local source_file=""
    local max_refs=10
    local output_format="text"
    local link_mode=false
    local from_node=""
    local interactive=false

    # Parse arguments: wv refs <file>, wv refs -t "text", or stdin
    # A second input replaced the first, and an unknown option was read as the
    # text to scan; both are refused (wv-51bd63).
    while [ $# -gt 0 ]; do
        case "$1" in
            -t)
                [ "$input_given" = 0 ] || { _wv_reject_arg refs "$1"; return 1; }
                shift; input="${1:-}"; input_given=1 ;;
            --max=*) max_refs="${1#*=}" ;;
            --output=*) output_format="${1#*=}" ;;
            --json) output_format="json" ;;
            --link) link_mode=true ;;
            --from=*) from_node="${1#*=}" ;;
            --interactive) interactive=true ;;
            -*) _wv_reject_arg refs "$1"; return 1 ;;
            *)
                [ "$input_given" = 0 ] || { _wv_reject_arg refs "$1"; return 1; }
                input_given=1
                if [ -f "$1" ]; then
                    source_file="$1"
                    input=$(cat "$1")
                else
                    input="$1"
                fi
                ;;
        esac
        shift
    done

    # Read from stdin if no input yet. stdin_has_input, not [ ! -t 0 ]: a
    # non-terminal fd 0 is not the same thing as input, and an inherited idle
    # pipe blocked here forever (wv-f541e1).
    if [ -z "$input" ] && stdin_has_input; then
        input=$(cat)
    fi

    if [ -z "$input" ]; then
        echo -e "${RED}Error: input required${NC}" >&2
        echo "Usage: wv refs <file> | wv refs -t \"text\" | echo text | wv refs" >&2
        return 1
    fi

    # Validate --link mode
    if [ "$link_mode" = true ] && [ -z "$from_node" ]; then
        echo -e "${RED}Error: --link requires --from=<node-id>${NC}" >&2
        return 1
    fi
    if [ "$link_mode" = true ]; then
        local from_exists
        from_exists=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$from_node';")
        if [ "$from_exists" = "0" ]; then
            echo -e "${RED}Error: source node $from_node not found${NC}" >&2
            return 1
        fi
    fi

    # Extract all reference types
    _refs_extract "$input" "$max_refs"

    # Output results
    if [ "$_refs_count" -eq 0 ]; then
        if [ "$output_format" = "json" ]; then
            echo "[]"
        else
            echo "No references found."
        fi
        return 0
    fi

    if [ "$output_format" = "json" ]; then
        echo -e "$_refs_data" | while IFS='|' read -r num ref cmd ref_type confidence; do
            [ -z "$num" ] && continue
            local resolved=""
            if [ "$ref_type" = "weave_id" ]; then
                resolved=$(db_query "SELECT id FROM nodes WHERE id='$ref';" 2>/dev/null || echo "")
            fi
            local edge_type="references"
            case "$ref_type" in
                adr_rfc) edge_type="relates_to" ;;
            esac
            jq -c -n \
                --arg reference "$ref" \
                --arg type "$ref_type" \
                --argjson confidence "$confidence" \
                --arg suggested_cmd "$cmd" \
                --arg suggested_edge_type "$edge_type" \
                --argjson suggested_weight "$confidence" \
                --arg resolved_node_id "$resolved" \
                --arg source_file "$source_file" \
                '{reference: $reference, type: $type, confidence: $confidence, suggested_cmd: $suggested_cmd, suggested_edge_type: $suggested_edge_type, suggested_weight: $suggested_weight, resolved_node_id: ($resolved_node_id | if . == "" then null else . end), source_file: ($source_file | if . == "" then null else . end)}'
        done | jq -s '.'
    else
        echo -e "${CYAN}References found (${_refs_count}):${NC}"
        echo ""
        echo -e "$_refs_data" | while IFS='|' read -r num ref cmd ref_type confidence; do
            [ -z "$num" ] && continue
            echo -e "  ${GREEN}${num}.${NC} ${ref}  ${YELLOW}[${ref_type}]${NC}"
            echo -e "     → ${CYAN}${cmd}${NC}"
            echo ""
        done
        echo -e "${CYAN}Run commands manually to follow references.${NC}"
    fi

    # --link mode: create edges from --from node to detected references
    if [ "$link_mode" = true ] && [ "$_refs_count" -gt 0 ]; then
        _refs_link "$from_node" "$source_file" "$interactive"
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_batch — Execute multiple wv commands from stdin or file
# ═══════════════════════════════════════════════════════════════════════════

cmd_batch() {
    local file=""
    local dry_run=false
    local stop_on_error=false

    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) dry_run=true ;;
            --stop-on-error) stop_on_error=true ;;
            # A mistyped --dry-run was skipped and every command ran for real;
            # a second file replaced the first, which never ran (wv-51bd63).
            -*) _wv_reject_arg batch "$1"; return 1 ;;
            *)
                [ -z "$file" ] || { _wv_reject_arg batch "$1"; return 1; }
                file="$1" ;;
        esac
        shift
    done

    local input_source="/dev/stdin"
    if [ -n "$file" ]; then
        if [ ! -f "$file" ]; then
            echo -e "${RED}Error: file '$file' not found${NC}" >&2
            return 1
        fi
        input_source="$file"
    elif ! stdin_has_input; then
        # Without a file the loop below reads /dev/stdin, which blocks forever
        # on a terminal or an inherited idle pipe (wv-f541e1).
        echo -e "${RED}Error: no input on stdin${NC}" >&2
        echo "Usage: wv batch <file> | wv batch < commands.txt" >&2
        return 1
    fi

    wv_require_graph || return 1

    local total=0
    local success=0
    local failed=0
    local skipped=0

    while IFS= read -r line; do
        # Skip blank lines and comments. Whitespace-only counts as blank: a line
        # of spaces survived `[ -z ]`, ran a bare `wv`, printed the help text and
        # was counted as a succeeded command (wv-2c5615).
        [[ -z "${line//[[:space:]]/}" ]] && continue
        [[ "$line" =~ ^[[:space:]]*# ]] && continue

        total=$((total + 1))

        if [ "$dry_run" = true ]; then
            echo "  [$total] $line"
            skipped=$((skipped + 1))
            continue
        fi

        # Split the line by shell quoting rules, with no expansion. An unquoted
        # $line word-split on spaces, kept quotes as literal text ('add "a b"'
        # stored "a b" with its quotes) and expanded a * against the working
        # directory (wv-aa42a9). shlex quotes like the shell and expands nothing.
        # The first field is a status word so a parse error survives mapfile.
        local -a argv=()
        mapfile -d '' -t argv < <(printf '%s' "$line" | python3 -c '
import shlex, sys
try:
    args = shlex.split(sys.stdin.read())
except ValueError as e:
    args = ["err", str(e)]
else:
    args = ["ok"] + (args[1:] if args[:1] == ["wv"] else args)
sys.stdout.write("".join(a + "\0" for a in args))
')
        if [ "${argv[0]:-}" != "ok" ] || [ "${#argv[@]}" -lt 2 ]; then
            echo -e "${RED}✗ Line $total failed:${NC} $line (${argv[1]:-empty command})" >&2
            failed=$((failed + 1))
            if [ "$stop_on_error" = true ]; then
                echo -e "${RED}Stopping on error (--stop-on-error)${NC}" >&2
                break
            fi
            continue
        fi

        # Execute via the main dispatch (call ourselves). stdin is closed: the
        # loop reads the batch from fd 0, so a command that reads stdin (refs
        # with no argument) consumed the remaining lines and they never ran,
        # while the summary counted only the lines it saw (wv-aa42a9).
        local script_path
        script_path="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/wv"
        if bash "$script_path" "${argv[@]:1}" </dev/null 2>&1; then
            success=$((success + 1))
        else
            echo -e "${RED}✗ Line $total failed:${NC} $line" >&2
            failed=$((failed + 1))
            if [ "$stop_on_error" = true ]; then
                echo -e "${RED}Stopping on error (--stop-on-error)${NC}" >&2
                break
            fi
        fi
    done < "$input_source"

    # An empty stream, an empty file and a comments-only file all reached the
    # summary with nothing executed, and "0 succeeded, 0 failed (of 0)" with
    # rc 0 certified that no-op as success (wv-2c5615). Nothing ran, so nothing
    # is proven — the idle-pipe guard above only covers a stream that never
    # opens, not one that opens empty.
    if [ "$total" -eq 0 ]; then
        echo -e "${RED}Error: no commands to execute${NC}" >&2
        echo "Usage: wv batch <file> | wv batch < commands.txt" >&2
        return 1
    fi

    echo ""
    if [ "$dry_run" = true ]; then
        echo -e "${YELLOW}Dry run: $total command(s) would be executed${NC}"
    else
        echo -e "Batch complete: ${GREEN}$success succeeded${NC}, ${RED}$failed failed${NC} (of $total)"
    fi

    [ "$failed" -gt 0 ] && return 1
    return 0
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_import — Import from beads JSONL or JSON
# ═══════════════════════════════════════════════════════════════════════════

cmd_import() {
    local file="${1:-}"
    local filter=""
    local dry_run=false
    
    shift || true
    while [ $# -gt 0 ]; do
        case "$1" in
            --filter=*) filter="${1#*=}" ;;
            --dry-run) dry_run=true ;;
        esac
        shift
    done
    
    if [ -z "$file" ] || [ ! -f "$file" ]; then
        echo -e "${RED}Error: file required${NC}" >&2
        echo "Usage: wv import <file.jsonl> [--filter=\"id=xxx\"] [--dry-run]" >&2
        return 1
    fi
    wv_credential_refuse_file "wv import $file" "$file" || return 1  # wv-320587
    
    wv_require_graph || return 1
    
    local imported=0
    local skipped=0
    
    # Process JSONL or JSON array
    local content
    if grep -q '^\[' <<< "$(head -1 "$file")"; then
        # JSON array - convert to JSONL
        content=$(jq -c '.[]' "$file")
    else
        # Already JSONL
        content=$(cat "$file")
    fi
    
    # Count lines for summary
    local total=$(echo "$content" | grep -c '^' || echo 0)
    local imported=0
    
    while read -r line; do
        [ -z "$line" ] && continue
        
        # Extract fields - support both beads format and weave format
        local id text status priority created metadata

        # Try beads format first (title), then weave format (text)
        id=$(echo "$line" | jq -r '.id // empty')
        text=$(echo "$line" | jq -r '.title // .text // empty')
        priority=$(echo "$line" | jq -r '.priority // 2')
        created=$(echo "$line" | jq -r '.created_at // empty')

        # Check if this is a weave node (has .metadata field)
        local has_metadata=$(echo "$line" | jq 'has("metadata")')

        if [ "$has_metadata" = "true" ]; then
            # Weave node - preserve existing metadata and add imported_from
            local meta_type=$(echo "$line" | jq -r '.metadata | type')
            if [ "$meta_type" = "string" ]; then
                # Metadata is JSON string (from archive) - parse it
                metadata=$(echo "$line" | jq -c --arg original_id "$id" '.metadata | (fromjson? // {}) | . + {imported_from: $original_id}')
            else
                # Metadata is already object - use directly
                metadata=$(echo "$line" | jq -c --arg original_id "$id" '.metadata + {imported_from: $original_id}')
            fi

            # Preserve weave status
            status=$(echo "$line" | jq -r '.status // "todo"')
        else
            # Beads node - convert to weave format
            # Map beads status to weave status
            local bd_status=$(echo "$line" | jq -r '.status // "open"')
            case "$bd_status" in
                open) status="todo" ;;
                in_progress) status="active" ;;
                closed) status="done" ;;
                blocked) status="blocked" ;;
                *) status="todo" ;;
            esac

            # Build metadata from beads fields (compact JSON, no newlines)
            local issue_type=$(echo "$line" | jq -r '.issue_type // empty')
            local owner=$(echo "$line" | jq -r '.owner // empty')
            metadata=$(jq -c -n \
                --arg priority "$priority" \
                --arg type "$issue_type" \
                --arg owner "$owner" \
                --arg original_id "$id" \
                '{priority: ($priority | tonumber), type: $type, owner: $owner, imported_from: $original_id}')
        fi
        
        # Apply filter if specified
        if [ -n "$filter" ]; then
            local filter_key="${filter%%=*}"
            local filter_val="${filter#*=}"
            local actual_val=$(echo "$line" | jq -r ".$filter_key // empty")
            if [ "$actual_val" != "$filter_val" ]; then
                continue
            fi
        fi
        
        # Skip if empty text
        if [ -z "$text" ]; then
            continue
        fi
        
        # Generate new weave ID
        local new_id; new_id=$(generate_id) || return 1
        
        if [ "$dry_run" = true ]; then
            echo -e "${YELLOW}Would import:${NC} $id → $new_id: $text"
        else
            # Escape for SQL into separate variables — wv-360528: escaping in
            # place made the confirmation below print doubled apostrophes, the
            # same leak cmd_add had.
            local sql_text="${text//\'/\'\'}"
            local sql_metadata="${metadata//\'/\'\'}"

            db_query "INSERT INTO nodes (id, text, status, metadata) VALUES ('$new_id', '$sql_text', '$status', '$sql_metadata');" || return 1
            echo -e "${GREEN}✓${NC} $id → $new_id: $text"
        fi
        
        imported=$((imported + 1))
    done <<< "$content"
    
    if [ "$dry_run" = true ]; then
        echo -e "\n${YELLOW}Dry run: would import $imported nodes${NC}"
    else
        echo -e "\n${GREEN}✓ Imported $imported nodes${NC}"
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# _build_fts_expr — Build FTS5 MATCH expression from a query string
# ═══════════════════════════════════════════════════════════════════════════
# Single-word: text:"word"  (phrase match)
# Multi-word:  text:word1 OR text:word2 OR ...  (token match, BM25 ranked)
# Strips punctuation, stopwords, and short tokens for better recall.

_build_fts_expr() {
    local raw="$1"
    # Strip characters that break FTS5 syntax (dots, parens, colons, slashes, quotes, etc.)
    local cleaned
    cleaned=$(printf '%s' "$raw" | sed 's/[^a-zA-Z0-9 ]/ /g; s/  */ /g; s/^ //; s/ $//')

    # Split into words, filter stopwords and short tokens (<3 chars)
    local words=()
    local w
    for w in $cleaned; do
        # Lowercase for matching
        local lw
        lw=$(printf '%s' "$w" | tr '[:upper:]' '[:lower:]')
        # Skip stopwords and tokens < 3 chars
        case "$lw" in
            the|and|for|with|from|into|that|this|are|was|has|have|not|but|all|can|will|its) continue ;;
        esac
        if [ ${#lw} -lt 3 ]; then continue; fi
        words+=("$lw")
    done

    if [ ${#words[@]} -eq 0 ]; then
        # Fallback: use raw query as phrase match
        local safe="${raw//\"/\"\"}"
        safe="${safe//\'/\'\'}"
        printf 'text:"%s"' "$safe"
        return
    fi

    if [ ${#words[@]} -eq 1 ]; then
        # Single word: phrase match (exact)
        printf 'text:"%s"' "${words[0]}"
        return
    fi

    # Multi-word: OR-separated token match, cap at 12 tokens to keep query fast
    local expr="" i=0
    for w in "${words[@]}"; do
        if [ $i -ge 12 ]; then break; fi
        if [ -n "$expr" ]; then expr="$expr OR "; fi
        expr="${expr}text:${w}"
        i=$((i + 1))
    done
    # Escape single quotes for SQL embedding
    expr="${expr//\'/\'\'}"
    printf '%s' "$expr"
}

# ═══════════════════════════════════════════════════════════════════════════
# _wv_search_python — Invoke the weave_search Python module (hybrid code search)
# ═══════════════════════════════════════════════════════════════════════════

_wv_search_python() {
    local _wv_pypath
    _wv_pypath=$(_wv_python_module_path weave_search)
    _wv_agent_python_exec_module weave_search "$_wv_pypath" "$@"
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_search — Full-text search nodes using FTS5; --code for chunk/code search
# ═══════════════════════════════════════════════════════════════════════════

cmd_search() {
    local query=""
    local limit=10
    local format="text"
    local status_filter=""
    local type_filter=""
    local learning_only=0
    local code_search=0
    local extra_args=()

    while [ $# -gt 0 ]; do
        case "$1" in
            --code) code_search=1 ;;
            --limit=*) limit="${1#*=}"; extra_args+=("$1") ;;
            --limit) shift; limit="$1"; extra_args+=("--limit=$limit") ;;
            --json) format="json"; extra_args+=("--json") ;;
            --json-v2) format="json-v2"; extra_args+=("--json-v2") ;;
            --status=*) status_filter="${1#*=}" ;;
            --type=*) type_filter="${1#*=}" ;;
            --learning) learning_only=1 ;;
            --mode=*|--model=*|--graph|--quality-db=*|--filter=*) extra_args+=("$1") ;;
            --filter) shift; extra_args+=("--filter=$1") ;;
            --help|-h)
                echo "Usage: wv search <query> [--limit=N] [--json|--json-v2] [--status=STATUS] [--type=TYPE] [--learning]"
                echo "       wv search --code <query> [--limit=N] [--json] [--mode=hybrid|fts|vector] [--graph] [--filter=<expr>]"
                echo ""
                echo "  Without --code: searches Weave graph nodes (FTS5 BM25)"
                echo "  With --code:    searches indexed code chunks (RRF hybrid BM25+cosine)"
                echo "  --type=TYPE:    filter by metadata.type (finding, task, epic, ...)"
                echo "  --learning:     only nodes that have captured learning content"
                echo "  --graph:        attach active Weave nodes + quality churn to results"
                echo "  --filter=EXPR:  constrain code chunks by graph edge type"
                echo "                  Supported: edge-type=<type>, edge-type!=<type>"
                echo "                  Types: blocks, implements, relates_to, addresses, contradicts, resolves"
                echo '                  Example: wv search --code "auth" --filter=edge-type=blocks'
                return 0
                ;;
            -*) echo "Unknown option: $1" >&2; return 1 ;;
            *) query="$query $1" ;;
        esac
        shift
    done

    query="${query# }"  # trim leading space

    if [ -z "$query" ]; then
        echo "Usage: wv search <query> [--limit=N] [--json] [--status=STATUS]" >&2
        echo "       wv search --code <query> [--limit=N] [--mode=hybrid|fts|vector] [--filter=<expr>]" >&2
        return 1
    fi

    # Route --code to the Python hybrid search module
    if [ "$code_search" = "1" ]; then
        # Custom WV_DB overrides may point at a minimal or foreign SQLite file.
        # Skip graph migrations in that case so code search stays read-only.
        if [ -z "$WV_DB_CUSTOM" ]; then
            wv_require_graph || return 1
        fi
        WV_HOT_ZONE="${WV_HOT_ZONE:-}" _wv_search_python "$query" \
            --db="${WV_DB}" --limit="$limit" "${extra_args[@]+"${extra_args[@]}"}"
        return $?
    fi

    if [ -z "$query" ]; then
        echo "Usage: wv search <query> [--limit=N] [--json] [--status=STATUS]" >&2
        return 1
    fi

    wv_require_graph || return 1

    # Ensure FTS5 table exists (migration for existing DBs)
    db_migrate_fts5

    # Auto-repair FTS5 if the index is corrupt (probe query to detect before use)
    if ! sqlite3 "$WV_DB" "SELECT 1 FROM nodes_fts WHERE nodes_fts MATCH 'test' LIMIT 1;" \
            >/dev/null 2>&1; then
        db_reindex_fts5 >/dev/null 2>&1 || true
    fi

    # Build FTS5 match expression from query.
    # Single-word queries use phrase match; multi-word queries use OR-separated
    # tokens so that "define Middleware protocol" matches nodes containing any
    # of those words (ranked by BM25 relevance).  This is critical for
    # programmatic callers like _related_learnings that pass full node text.
    local fts_expr
    fts_expr=$(_build_fts_expr "$query")
    # nodes_learning_fts uses column `learning_text`, not `text` — rewrite prefix
    local learning_fts_expr
    learning_fts_expr="${fts_expr//text:/learning_text:}"
    # nodes_fts matches text and alias (wv-92b72c): an alias whose words are not
    # in the node text was unfindable, so an exact alias returned unrelated nodes
    # while wv show and wv query alias= resolved it. An exact alias ranks first.
    local node_fts_expr _fts_cols='{text alias}:'
    node_fts_expr="${fts_expr//text:/$_fts_cols}"
    local alias_exact="${query//\'/\'\'}"
    local alias_first="(id IN (SELECT id FROM nodes WHERE alias = '$alias_exact')) DESC,"
    local alias_first_n="(n.id IN (SELECT id FROM nodes WHERE alias = '$alias_exact')) DESC,"

    # Build filter clauses
    local status_clause=""
    if [ -n "$status_filter" ]; then
        local safe_status="${status_filter//\'/\'\'}"
        status_clause="AND n.status = '$safe_status'"
    fi

    local type_clause=""
    if [ -n "$type_filter" ]; then
        local safe_type="${type_filter//\'/\'\'}"
        type_clause="AND $(wv_kind_sql n) = '$safe_type'"
    fi

    local learning_clause=""
    if [ "$learning_only" = "1" ]; then
        learning_clause="AND (
            json_extract(n.metadata, '\$.decision') IS NOT NULL OR
            json_extract(n.metadata, '\$.pattern') IS NOT NULL OR
            json_extract(n.metadata, '\$.pitfall') IS NOT NULL OR
            json_extract(n.metadata, '\$.learning') IS NOT NULL
        )"
    fi

    # FTS5 search: UNION nodes_fts (title/text) and nodes_learning_fts (decision/pattern/pitfall/learning).
    # Learning matches get 2× weight (BM25 returns negative; multiply by 2.0 makes them more negative = higher rank).
    # Deduplicate by id, keeping the best (lowest) rank per node.
    local has_learning_fts
    has_learning_fts=$(sqlite3 "$WV_DB" \
        "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name='nodes_learning_fts';" 2>/dev/null || echo "0")

    # FTS5 bm25() is an auxiliary function and cannot be called inside subqueries
    # that participate in a UNION. Use the built-in `rank` hidden column instead
    # (equivalent to bm25, accessible anywhere). 2× weight for learning matches:
    # BM25 scores are negative; multiplying by 2.0 makes them more negative (higher rank).
    local sql
    if [ "${has_learning_fts:-0}" = "1" ]; then
        sql="
            SELECT id, text, status, MIN(rank) AS rank FROM (
                SELECT n.id, n.text, n.status, f.rank AS rank
                FROM nodes_fts f
                JOIN nodes n ON f.rowid = n.rowid
                WHERE nodes_fts MATCH '$node_fts_expr'
                $status_clause $type_clause $learning_clause
                UNION ALL
                SELECT n.id, n.text, n.status, lf.rank * 2.0 AS rank
                FROM nodes_learning_fts lf
                JOIN nodes n ON lf.rowid = n.rowid
                WHERE nodes_learning_fts MATCH '$learning_fts_expr'
                $status_clause $type_clause $learning_clause
            )
            GROUP BY id
            ORDER BY $alias_first rank
            LIMIT $limit;
        "
    else
        sql="
            SELECT n.id, n.text, n.status, f.rank AS rank
            FROM nodes_fts f
            JOIN nodes n ON f.rowid = n.rowid
            WHERE nodes_fts MATCH '$node_fts_expr'
            $status_clause $type_clause $learning_clause
            ORDER BY $alias_first_n rank
            LIMIT $limit;
        "
    fi

    if [ "$format" = "json" ] || [ "$format" = "json-v2" ]; then
        local json_sql
        if [ "${has_learning_fts:-0}" = "1" ]; then
            json_sql="
                SELECT id, text, status, metadata, MIN(rank) AS rank FROM (
                    SELECT n.id, n.text, n.status, n.metadata, f.rank AS rank
                    FROM nodes_fts f
                    JOIN nodes n ON f.rowid = n.rowid
                    WHERE nodes_fts MATCH '$node_fts_expr'
                    $status_clause $type_clause $learning_clause
                    UNION ALL
                    SELECT n.id, n.text, n.status, n.metadata, lf.rank * 2.0 AS rank
                    FROM nodes_learning_fts lf
                    JOIN nodes n ON lf.rowid = n.rowid
                    WHERE nodes_learning_fts MATCH '$learning_fts_expr'
                    $status_clause $type_clause $learning_clause
                )
                GROUP BY id
                ORDER BY $alias_first rank
                LIMIT $limit;
            "
        else
            json_sql="
                SELECT n.id, n.text, n.status, n.metadata, f.rank AS rank
                FROM nodes_fts f
                JOIN nodes n ON f.rowid = n.rowid
                WHERE nodes_fts MATCH '$node_fts_expr'
                $status_clause $type_clause $learning_clause
                ORDER BY $alias_first_n rank
                LIMIT $limit;
            "
        fi
        if [ "$format" = "json-v2" ]; then
            db_query_json_v2 "$json_sql"
        else
            db_query_json "$json_sql"
        fi
    else
        local results
        results=$(db_query "$sql")
        
        if [ -z "$results" ]; then
            echo "No matches found for: $query"
            return 0
        fi
        
        echo -e "${CYAN}Search results for:${NC} $query"
        echo ""
        
        local i=1
        while IFS='|' read -r id text status rank; do
            # Truncate text if too long
            local display_text="$text"
            if [ ${#display_text} -gt 60 ]; then
                display_text="${display_text:0:57}..."
            fi
            
            # Status indicator
            local status_color
            case "$status" in
                done) status_color="${GREEN}✓${NC}" ;;
                active) status_color="${YELLOW}►${NC}" ;;
                blocked|blocked-external) status_color="${RED}✗${NC}" ;;
                *) status_color="○" ;;
            esac
            
            printf "%2d. %b %b %s\n" "$i" "$status_color" "${CYAN}$id${NC}" "$display_text"
            i=$((i + 1))
        done <<< "$results"
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_reindex — Rebuild FTS5 index from scratch
# ═══════════════════════════════════════════════════════════════════════════

cmd_reindex() {
    local force=false
    
    while [ $# -gt 0 ]; do
        case "$1" in
            --force) force=true ;;
        esac
        shift
    done
    
    wv_require_graph || return 1
    
    echo "Rebuilding full-text search index..."
    
    # Force full rebuild by calling db_reindex_fts5
    if db_reindex_fts5; then
        local count
        count=$(db_query "SELECT COUNT(*) FROM nodes;")
        echo -e "${GREEN}✓${NC} Indexed $count nodes"
    else
        echo -e "${RED}Error: Failed to rebuild index${NC}" >&2
        return 1
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_trails — Session context dump/restore for continuity (trails epic S3).
# Canonical command is `wv trails`; `wv breadcrumbs` aliases here for one release.
# The on-disk file is .weave/trails.md; the legacy .weave/breadcrumbs.md is read
# as a fallback (and migrated by cmd_load) so existing repos keep working.
# ═══════════════════════════════════════════════════════════════════════════

cmd_trails() {
    local action="${1:-show}"
    shift || true
    local message="" entry_json="" target_id=""
    # Track which flags were *given*, not just which are non-empty: `--json=` with
    # a malformed value must be rejected, not silently treated as absent (Finding M).
    local message_given=0 json_given=0

    while [ $# -gt 0 ]; do
        case "$1" in
            --message=*|--msg=*) message="${1#*=}"; message_given=1 ;;
            --json=*) entry_json="${1#*=}"; json_given=1 ;;
            # The action is $1, so a second action word, a second id, or any
            # unmatched word (--message "x" saved an empty trail) is refused
            # instead of replacing or dropping what came first (wv-51bd63).
            wv-*)
                [ -z "$target_id" ] || { _wv_reject_arg trails "$1"; return 1; }
                target_id="$1" ;;
            *) _wv_reject_arg trails "$1"; return 1 ;;
        esac
        shift
    done

    local trail_file="$WEAVE_DIR/trails.md"
    local legacy_file="$WEAVE_DIR/breadcrumbs.md"

    # One flag name must not carry opposite contracts on sibling subcommands
    # (Finding M): --json belongs to capsule, --message to save. A flag given to
    # the wrong subcommand is an error, never a silent no-op.
    if [ "$json_given" -eq 1 ] && [ "$action" != "capsule" ]; then
        echo -e "${RED}Error: --json is only valid for 'wv trails capsule <id>'; 'wv trails $action' takes --message=\"...\"${NC}" >&2
        return 1
    fi
    if [ "$message_given" -eq 1 ] && [ "$action" != "save" ]; then
        echo -e "${RED}Error: --message is only valid for 'wv trails save'; 'wv trails $action' takes --json='{...}'${NC}" >&2
        return 1
    fi

    case "$action" in
        capsule)
            _trails_append "$target_id" "$entry_json"
            ;;
        save)
            _trails_save "$trail_file" "$message"
            ;;
        show)
            # Prefer the new file; fall back to the legacy breadcrumbs.md so a
            # repo that has not yet been migrated still shows its handoff state.
            if [ -f "$trail_file" ]; then
                cat "$trail_file"
            elif [ -f "$legacy_file" ]; then
                cat "$legacy_file"
            else
                echo "No trails found. Start a session and run: wv trails save"
            fi
            ;;
        clear)
            rm -f "$trail_file" "$legacy_file"
            echo -e "${GREEN}✓${NC} Trails cleared."
            ;;
        *)
            echo -e "${RED}Error: unknown action '$action'. Use: show, save, clear, capsule${NC}" >&2
            return 1
            ;;
    esac
}

# _trails_append — append a session-handoff capsule to a node's metadata.trails[]
# (S1 of the trails epic). Append-only: never overwrites. json_patch (used by
# `wv update --metadata`) replaces arrays atomically, so it cannot append — this
# helper does a read-modify-write. Seeds trails from any legacy
# metadata.breadcrumbs object on first append so existing capsules are preserved.
_trails_append() {
    local id="$1" entry_json="$2"

    if [ -z "$id" ]; then
        echo -e "${RED}Error: node id required (e.g. wv trails capsule wv-ab12 --json='{...}')${NC}" >&2
        return 1
    fi
    validate_id "$id" || return 1
    if ! echo "$entry_json" | jq -se 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1; then
        echo -e "${RED}Error: --json must be a JSON object${NC}" >&2
        return 1
    fi

    local cur_meta
    cur_meta=$(db_query "SELECT COALESCE(metadata,'{}') FROM nodes WHERE id='$(sql_escape "$id")';")
    if [ -z "$cur_meta" ]; then
        echo -e "${RED}Error: node $id not found${NC}" >&2
        return 1
    fi

    # Cap policy (S2): keep the last N entries so the append-only list stays
    # bounded on long-running nodes. Configurable via WV_TRAILS_CAP (default 8).
    local cap="${WV_TRAILS_CAP:-8}"
    [[ "$cap" =~ ^[0-9]+$ ]] && [ "$cap" -gt 0 ] || cap=8

    local new_meta
    new_meta=$(echo "$cur_meta" | jq -c --argjson e "$entry_json" --argjson cap "$cap" '
        # Seed trails from legacy breadcrumbs on first append, then push the entry.
        # Stamp "at" if the caller did not supply one (newest-last in storage).
        (.trails // (if .breadcrumbs then [.breadcrumbs] else [] end)) as $t
        | ($t + [ $e + (if ($e | has("at")) then {} else {at: (now | todateiso8601)} end) ]) as $all
        # Bounded growth: keep only the most recent $cap entries.
        | .trails = (if ($all | length) > $cap then $all[($all | length - $cap):] else $all end)
    ') || {
        echo -e "${RED}Error: failed to build trail entry${NC}" >&2
        return 1
    }
    new_meta="${new_meta//\'/\'\'}"
    db_query "UPDATE nodes SET metadata='$new_meta', updated_at=CURRENT_TIMESTAMP WHERE id='$(sql_escape "$id")';"

    local count
    count=$(echo "$new_meta" | jq '.trails | length' 2>/dev/null || echo "?")
    echo -e "${GREEN}✓${NC} Trail entry appended to $id ($count total)"
}

# _trails_release_lock <fd> — drop the lock _trails_save acquired: closing its
# fd releases it, whichever wv_lock_fd mechanism took it.
_trails_release_lock() {
    [ -z "${1:-}" ] || eval "exec ${1}>&-" 2>/dev/null || true
}

# _tr_flatten — collapse a free-form value to a single line for a generated row.
#
# Node text and learning fields are author-controlled and reach these rows
# verbatim. A value carrying a NEWLINE emits extra lines into the generated
# region, so a node whose text contained "## Health" forged a section heading
# there: it satisfied a structure check that should have failed, and it ended
# the row count of the section it appeared in early, which fails the save
# outright. Every row starts with "- **", so once a value is single-line it can
# no longer begin a line with "## " or a reserved marker.
_tr_flatten() {
    printf '%s' "$1" | tr '\n\r\t' '   ' | sed -e 's/  */ /g' -e 's/^ //' -e 's/ $//'
}

_tr_structure_ok() {
    # _trails_save owns the sentinel; validate only generated content, never
    # headings or row counts forged inside a free-form note body.
    local f="$1" last start gen manifest sec oldifs
    last=$(tail -n 1 "$f" 2>/dev/null)
    case "$last" in "$_TR_EOF_SENTINEL sections="*) ;; *) return 1 ;; esac
    manifest=${last#"$_TR_EOF_SENTINEL sections="}
    # Health is emitted unconditionally; its absence means a truncated manifest.
    case "|$manifest|" in *"|## Health|"*) ;; *) return 1 ;; esac
    # Only the region after the LAST notes marker is generated content.
    start=$(grep -n '^<!-- /wv-notes -->$' "$f" 2>/dev/null | tail -n 1 | cut -d: -f1)
    if [ -n "$start" ]; then
        gen=$(tail -n "+$((start + 1))" "$f" 2>/dev/null)
    else
        gen=$(cat "$f" 2>/dev/null)
    fi
    oldifs="$IFS"
    IFS='|'
    for sec in $manifest; do
        [ -n "$sec" ] || continue
        # heading@@N counts come from the query, not the row emission.
        local want=""
        case "$sec" in
            *"@@"*)
                want=${sec##*@@}
                sec=${sec%@@*}
                ;;
        esac
        if [ -n "$want" ]; then
            local got
            got=$(printf '%s\n' "$gen" | awk -v h="$sec" '
                $0 == h { inside = 1; next }
                inside && /^## / { inside = 0 }
                inside && /^- \*\*/ { n++ }
                END { print n + 0 }
            ')
            if [ "${got:-0}" -ne "$want" ] 2>/dev/null; then
                IFS="$oldifs"
                return 1
            fi
        fi
        if [ "$sec" = "## Notes" ]; then
            # Notes sits before the marker; check its heading in the whole file.
            grep -qxF -- "$sec" "$f" || { IFS="$oldifs"; return 1; }
        elif ! grep -qxF -- "$sec" <<< "$gen"; then
            IFS="$oldifs"
            return 1
        fi
    done
    IFS="$oldifs"
    return 0
}

_trails_acquire_lock() {
    # _trails_save owns the fd and releases it only after the whole
    # read-modify-write, including validation and atomic publication.
    local _tr_lock="${breadcrumb_file}.lock" _tr_lrc=0
    local _tr_lock_wait="${WV_TRAILS_LOCK_WAIT:-120}"
    [[ "$_tr_lock_wait" =~ ^[0-9]+$ ]] && [ "$_tr_lock_wait" -gt 0 ] || _tr_lock_wait=120
    # One mechanism on every host, wv_lock_fd (wv-lock.sh): flock(1), else
    # python3 fcntl on the same fd, both flock(2), so every holder sees every
    # other and a crashed save leaves no lock behind (wv-f38225; the mkdir lock
    # it replaces needed a human to rmdir it). A timeout is contention, not a
    # licence to proceed: it fails and the caller retries. The braces scope the
    # 2>/dev/null to the open; on a bare exec it silenced stderr for good.
    if ! { exec {_tr_lock_fd}>>"$_tr_lock"; } 2>/dev/null; then
        _tr_lock_fd=""
        echo -e "${RED}Error: cannot open trails lock $_tr_lock${NC}" >&2
        return 1
    fi
    wv_lock_fd "$_tr_lock_fd" -x "$_tr_lock_wait" || _tr_lrc=$?
    if [ "$_tr_lrc" -ne 0 ]; then
        eval "exec ${_tr_lock_fd}>&-" 2>/dev/null || true
        _tr_lock_fd=""
        # 2: wv_lock_fd has said that no mechanism exists.
        [ "$_tr_lrc" -eq 2 ] \
            || echo -e "${RED}Error: another trails save held the lock for more than ${_tr_lock_wait}s; nothing was written${NC}" >&2
        return 1
    fi
    return 0
}

_trails_save() {
    local breadcrumb_file="$1"
    local message="$2"

    # Guard: don't materialize WEAVE_DIR for empty/uninitialized repos — same
    # boundary rule as cmd_sync. Without this, hooks running from ~ create ~/.weave/.
    if ! _should_persist_weave_state; then
        return 0
    fi

    mkdir -p "$(dirname "$breadcrumb_file")"

    # Serialise the whole read/build/write. Unlocked saves lost 19 of 20 notes;
    # a timed-out lock never permits an unlocked or independently locked write.
    local _tr_lock_fd=""
    _trails_acquire_lock || return 1

    # ── Notes are append-only (Finding M) ────────────────────────────────────
    # Every other section of this file is regenerated from the graph, so Notes
    # holds the only content a save cannot reconstruct. Rewriting the file with
    # just the new message destroyed committed handoffs, including a session's
    # own CRASH RECOVERY note when a second save followed the first.
    # A note body is free-form markdown and may contain anything, including the
    # delimiters used here. Two rules keep that from truncating the section:
    #   - on write, any line that would collide with a reserved marker is
    #     neutralised with a single leading space (renders identically);
    #   - on read, the section ends at the LAST end marker in the file, since
    #     every generated marker is written after all note bodies.
    # Files written before the marker existed fall back to matching the
    # generated headings exactly ('## Blocked-looking note' is not one of them).
    # Completion records. `wv done` appends "## <date> — Completed <label>" to
    # the END of this file, below everything the generator writes. A save
    # regenerated the file and carried over the Notes block ALONE, so every
    # completion record was dropped -- and unlike Notes, they are not
    # reconstructable from the graph in the form they were written. A single
    # probe save in this repository destroyed 85 of them (647a6d48). They are
    # captured here and re-appended after the generated body is validated.
    local prior_completions=""
    if [ -f "$breadcrumb_file" ]; then
        prior_completions=$(awk '
            /^## [0-9]{4}-[0-9]{2}-[0-9]{2} [0-9]{2}:[0-9]{2} (—|--) Completed / { found = 1 }
            found { print }
        ' "$breadcrumb_file" 2>/dev/null || true)
    fi

    local prior_notes=""
    if [ -f "$breadcrumb_file" ]; then
        if grep -q '^<!-- /wv-notes -->$' "$breadcrumb_file"; then
            local _end_line
            _end_line=$(grep -n '^<!-- /wv-notes -->$' "$breadcrumb_file" | tail -1 | cut -d: -f1)
            prior_notes=$(awk -v endl="$_end_line" '
                NR >= endl                 { exit }
                /^## Notes[[:space:]]*$/   { inn = 1; next }
                inn                        { print }
            ' "$breadcrumb_file" | sed -e '/./,$!d')
        else
            prior_notes=$(awk '
                /^## Notes[[:space:]]*$/                         { inn = 1; next }
                inn && /^## (Active Work|Recent Learnings|Health)$/ { inn = 0 }
                inn && /^## Ready Work \([0-9]+ unblocked\)$/     { inn = 0 }
                inn && /^## Blocked \([0-9]+\)$/                  { inn = 0 }
                inn                                              { print }
            ' "$breadcrumb_file" | sed -e '/./,$!d')
        fi
    fi
    # Notes written before this release carry no entry marker; label them so
    # they stay attributable once newer entries are stacked above.
    if [ -n "$prior_notes" ] && ! grep -q '^<!-- wv-note -->$' <<< "$prior_notes"; then
        prior_notes=$(printf '<!-- wv-note -->\n### (undated, saved before notes became append-only)\n\n%s' "$prior_notes")
    fi

    # Bounded growth: keep the newest N entries, the new one included. Entries
    # are counted by their generated marker, never by '### ' headings — a note
    # body may contain its own subheadings and must not be split across the cap.
    local notes_cap="${WV_TRAILS_NOTES_CAP:-20}"
    [[ "$notes_cap" =~ ^[0-9]+$ ]] && [ "$notes_cap" -gt 0 ] || notes_cap=20

    local notes_body=""
    if [ -n "$message" ]; then
        # Neutralise reserved markers appearing in the note text itself.
        local safe_message
        safe_message=$(printf '%s\n' "$message" | sed -e 's|^<!-- /wv-notes -->$| <!-- /wv-notes -->|' -e 's|^<!-- wv-note -->$| <!-- wv-note -->|')
        notes_body=$(printf '<!-- wv-note -->\n### %s\n\n%s' "$(date '+%Y-%m-%d %H:%M:%S')" "$safe_message")
    fi
    if [ -n "$prior_notes" ]; then
        local keep="$notes_cap"
        [ -n "$message" ] && keep=$((notes_cap - 1))
        local kept=""
        if [ "$keep" -gt 0 ]; then
            kept=$(printf '%s\n' "$prior_notes" | awk -v cap="$keep" '
                /^<!-- wv-note -->$/ { n++; if (n > cap) exit }
                                     { print }
            ' | sed -e '/./,$!d')
        fi
        if [ -n "$kept" ]; then
            if [ -n "$notes_body" ]; then
                notes_body=$(printf '%s\n\n%s' "$notes_body" "$kept")
            else
                notes_body="$kept"
            fi
        fi
    fi

    local _tr_tmp="${breadcrumb_file}.tmp.$$" _tr_write_rc=0
    local _TR_EOF_SENTINEL="<!-- wv-trails-complete -->"
    # GENERATE, then write ONCE. Earlier attempts keyed on the exit status of a
    # redirected group or subshell; both report only their LAST command, so an
    # earlier failed write followed by successful output still returned 0.
    # `set -e` inside the subshell does not fix it either: measured here, errexit
    # reads as ON via `$-` inside the subshell, a bare `false` runs, and
    # execution CONTINUES — bash suppresses errexit for the dynamic extent of a
    # command invoked in a condition context and subshells inherit that
    # suppression whatever they set themselves. So the status of a multi-write
    # body is not trustworthy in this codebase, by construction.
    #
    # A single write has an unambiguous status, and its byte count is checkable
    # against the content that was supposed to land. Generation failures degrade
    # to shorter content, which the length check catches.
    local _tr_body _tr_bytes
    _tr_body=$(
        _tr_sections=""
        echo "# Session Trails"
        echo ""
        echo "_Saved: $(date '+%Y-%m-%d %H:%M:%S')_"
        echo ""

        # Notes — newest entry first, older entries preserved beneath it.
        # The closing marker delimits free-form note text from the generated
        # sections below, so the next save can read it back without guessing.
        if [ -n "$notes_body" ]; then
            _tr_sections="${_tr_sections}${_tr_sections:+|}## Notes"
            echo "## Notes"
            echo ""
            printf '%s\n' "$notes_body"
            echo ""
            echo "<!-- /wv-notes -->"
            echo ""
        fi

        # Active work
        local active_nodes
        active_nodes=$(db_query_json "
            SELECT id, text, metadata FROM nodes WHERE status='active'
            ORDER BY updated_at DESC, id ASC;
        " 2>/dev/null)
        local active_count
        active_count=$(echo "$active_nodes" | jq 'length' 2>/dev/null || echo "0")
        # Same normalisation as the other three counts, replacing a ${x:-0}
        # default plus a 2>/dev/null that hid the error instead of preventing it.
        [[ "$active_count" =~ ^[0-9]+$ ]] || active_count=0

        if [ "$active_count" -gt 0 ]; then
            _tr_sections="${_tr_sections}${_tr_sections:+|}## Active Work@@$active_count"
            echo "## Active Work"
            echo ""
            echo "$active_nodes" | jq -c '.[]' | while read -r row; do
                local nid ntext ntype
                nid=$(echo "$row" | jq -r '.id')
                ntext=$(_tr_flatten "$(echo "$row" | jq -r '.text')")
                local meta_raw
                meta_raw=$(echo "$row" | jq -r '.metadata // "{}"')
                [[ "$meta_raw" != "{"* ]] && meta_raw=$(echo "$meta_raw" | jq -r '.' 2>/dev/null || echo "{}")
                ntype=$(_tr_flatten "$(echo "$meta_raw" | jq -r '.node_kind // .type // "task"' 2>/dev/null)")
                echo "- **$nid** ($ntype): $ntext"
            done
            echo ""
        fi

        # Ready work (unblocked)
        local ready_count
        ready_count=$(cmd_ready --count 2>/dev/null || echo "0")
        # `|| echo 0` only covers a FAILING command. cmd_ready can succeed and
        # print nothing (fresh repo), and the empty value then reaches [ -gt ]
        # as 'integer expression expected' on stderr and as a blank in Health.
        [[ "$ready_count" =~ ^[0-9]+$ ]] || ready_count=0
        if [ "$ready_count" -gt 0 ]; then
            local ready_nodes ready_shown
            ready_nodes=$(cmd_ready --json 2>/dev/null || echo "[]")
            # The heading states the TOTAL ready count while the body is capped
            # at ten rows. The manifest must record what will be EMITTED, not the
            # total, or every repo with more than ten ready nodes fails its own
            # completeness check and `wv trails save` writes nothing — which is
            # what this repository did at 19 ready. The count is still derived
            # from the data rather than from the echo succeeding, so a failed row
            # write is still detected.
            ready_shown=$(printf '%s' "$ready_nodes" | jq -c '.[]' 2>/dev/null | sed -n '1,10p' | wc -l | tr -d ' ')
            [[ "$ready_shown" =~ ^[0-9]+$ ]] || ready_shown=0
            _tr_sections="${_tr_sections}${_tr_sections:+|}## Ready Work ($ready_count unblocked)@@$ready_shown"
            echo "## Ready Work ($ready_count unblocked)"
            echo ""
            echo "$ready_nodes" | jq -c '.[]' 2>/dev/null | sed -n '1,10p' | while read -r row; do
                local nid ntext
                nid=$(echo "$row" | jq -r '.id')
                ntext=$(_tr_flatten "$(echo "$row" | jq -r '.text')")
                echo "- **$nid**: $ntext"
            done
            echo ""
        fi

        # Blocked work
        local blocked_nodes
        blocked_nodes=$(db_query_json "
            SELECT n.id, n.text FROM nodes n WHERE n.status='blocked'
            ORDER BY n.updated_at DESC, n.id ASC;
        " 2>/dev/null)
        local blocked_count
        blocked_count=$(echo "$blocked_nodes" | jq 'length' 2>/dev/null || echo "0")
        [[ "$blocked_count" =~ ^[0-9]+$ ]] || blocked_count=0
        if [ "$blocked_count" -gt 0 ]; then
            _tr_sections="${_tr_sections}${_tr_sections:+|}## Blocked ($blocked_count)@@$blocked_count"
            echo "## Blocked ($blocked_count)"
            echo ""
            echo "$blocked_nodes" | jq -c '.[]' | while read -r row; do
                local nid ntext
                nid=$(echo "$row" | jq -r '.id')
                ntext=$(_tr_flatten "$(echo "$row" | jq -r '.text')")
                # Find what blocks it
                local blockers
                blockers=$(db_query "
                    SELECT source FROM edges
                    WHERE target='$nid' AND type='blocks'
                    AND source IN (SELECT id FROM nodes WHERE status != 'done');
                " 2>/dev/null | tr '\n' ', ' | sed 's/,$//')
                blockers=$(_tr_flatten "$blockers")
                if [ -n "$blockers" ]; then
                    echo "- **$nid**: $ntext _(blocked by: $blockers)_"
                else
                    echo "- **$nid**: $ntext"
                fi
            done
            echo ""
        fi

        # Recent learnings (last 5)
        local recent_learnings
        recent_learnings=$(db_query_json "
            SELECT id, text, metadata FROM nodes
            WHERE (json_extract(metadata, '$.decision') IS NOT NULL
                OR json_extract(metadata, '$.pattern') IS NOT NULL
                OR json_extract(metadata, '$.pitfall') IS NOT NULL
                OR json_extract(metadata, '$.learning') IS NOT NULL)
            ORDER BY updated_at DESC, id ASC LIMIT 5;
        " 2>/dev/null)
        local learn_count
        learn_count=$(echo "$recent_learnings" | jq 'length' 2>/dev/null || echo "0")
        # Same shape: jq exits 0 and prints nothing when handed empty input.
        [[ "$learn_count" =~ ^[0-9]+$ ]] || learn_count=0
        if [ "$learn_count" -gt 0 ]; then
            _tr_sections="${_tr_sections}${_tr_sections:+|}## Recent Learnings@@$learn_count"
            echo "## Recent Learnings"
            echo ""
            echo "$recent_learnings" | jq -c '.[]' | while read -r row; do
                local nid meta_raw learning decision pattern pitfall
                nid=$(echo "$row" | jq -r '.id')
                meta_raw=$(echo "$row" | jq -r '.metadata // "{}"')
                [[ "$meta_raw" != "{"* ]] && meta_raw=$(echo "$meta_raw" | jq -r '.' 2>/dev/null || echo "{}")
                decision=$(echo "$meta_raw" | jq -r '.decision // empty' 2>/dev/null)
                pattern=$(echo "$meta_raw" | jq -r '.pattern // empty' 2>/dev/null)
                pitfall=$(echo "$meta_raw" | jq -r '.pitfall // empty' 2>/dev/null)
                learning=$(echo "$meta_raw" | jq -r '.learning // empty' 2>/dev/null)
                local parts=""
                [ -n "$decision" ] && parts="decision: $decision" || true
                [ -n "$pattern" ] && parts="${parts:+$parts; }pattern: $pattern" || true
                [ -n "$pitfall" ] && parts="${parts:+$parts; }pitfall: $pitfall" || true
                [ -n "$learning" ] && parts="${parts:+$parts; }note: $learning" || true
                echo "- **$nid**: $(_tr_flatten "$parts")"
            done
            echo ""
        fi

        # Health snapshot
        _tr_sections="${_tr_sections}${_tr_sections:+|}## Health"
        echo "## Health"
        echo ""
        local total active ready blocked done_c
        total=$(db_query "SELECT COUNT(*) FROM nodes;" 2>/dev/null || echo "0")
        active=$(db_query "SELECT COUNT(*) FROM nodes WHERE status='active';" 2>/dev/null || echo "0")
        blocked=$(db_query "SELECT COUNT(*) FROM nodes WHERE status='blocked';" 2>/dev/null || echo "0")
        done_c=$(db_query "SELECT COUNT(*) FROM nodes WHERE status='done';" 2>/dev/null || echo "0")
        echo "Nodes: $total total ($active active, $ready_count ready, $blocked blocked, $done_c done)"
        echo ""

        # Reserved end-of-file sentinel, written LAST. The previous check
        # grepped for `^Nodes: ` anywhere in the file, which a note body can
        # forge — notes are written before the generated sections, so a note
        # line reading "Nodes: ..." satisfied the integrity check while the
        # real generated write had failed.
        echo "$_TR_EOF_SENTINEL sections=$_tr_sections"
    )
    printf '%s\n' "$_tr_body" > "$_tr_tmp"
    _tr_write_rc=$?
    # Byte-exactness: the file must hold exactly the generated content. A short
    # write leaves fewer bytes than were generated, whatever status it reported.
    local _tr_expect
    _tr_expect=$(( $(printf '%s\n' "$_tr_body" | wc -c 2>/dev/null || echo -1) ))
    _tr_bytes=$(( $(wc -c < "$_tr_tmp" 2>/dev/null || echo 0) ))
    if [ "${_tr_bytes:-0}" -ne "${_tr_expect:--1}" ]; then
        _tr_write_rc=1
    fi

    # A failed write or rename must not report success. An unwritable directory
    # previously returned 0 and printed "Trails saved" with the note absent —
    # the same fail-open shape as the --json flag this fix started from.
    # Three independent conditions, because they fail for different reasons:
    #   write status  — the single write itself
    #   byte count    — a short write (checked above)
    #   structure     — content that was never GENERATED, which a byte check
    #                   cannot see: a skipped section shortens the body and the
    #                   file matches it exactly.
    # Structure is validated only in the region after the LAST `<!-- /wv-notes -->`
    # marker. Everything there is generated, so a note body cannot forge it —
    # notes are written before that marker, which is why the previous
    # `grep '^Nodes: '` over the whole file was satisfiable by a crafted note.
    # Verifies EVERY section the generator DECLARED, not just one. The generator
    # records each heading in a manifest immediately before emitting it, so a
    # heading whose write fails stays declared but absent — the middle-generation
    # failure a byte check cannot see, because a skipped heading shortens the
    # body and the file then matches that shorter body exactly. Requiring only
    # Health left every other section unguarded.
    if [ "$_tr_write_rc" -ne 0 ] || [ ! -s "$_tr_tmp" ] || ! _tr_structure_ok "$_tr_tmp"; then
        rm -f "$_tr_tmp" 2>/dev/null || true
        _trails_release_lock "${_tr_lock_fd:-}"
        echo -e "${RED}Error: could not write $_tr_tmp; trails.md is unchanged${NC}" >&2
        return 1
    fi
    # Re-append the completion log, after validation and before the rename.
    # Order matters twice over: the generated body must still END at the
    # sentinel for the structure check to mean anything, and these records must
    # not be scanned as generated section content -- their "## <date>" lines
    # would read as section headings. Appending to the temp file keeps the
    # publish a single atomic rename.
    if [ -n "$prior_completions" ]; then
        if ! printf '\n%s\n' "$prior_completions" >> "$_tr_tmp" 2>/dev/null; then
            rm -f "$_tr_tmp" 2>/dev/null || true
            _trails_release_lock "${_tr_lock_fd:-}"
            echo -e "${RED}Error: could not preserve completion records; $breadcrumb_file is unchanged${NC}" >&2
            return 1
        fi
        # A dropped record is silent data loss, so prove the count survived
        # rather than trusting the append's exit status.
        local _tr_want_c _tr_got_c
        _tr_want_c=$(printf '%s\n' "$prior_completions" | grep -c '^## [0-9]\{4\}-' || true)
        _tr_got_c=$(grep -c '^## [0-9]\{4\}-' "$_tr_tmp" 2>/dev/null || true)
        if [ "${_tr_got_c:-0}" -lt "${_tr_want_c:-0}" ]; then
            rm -f "$_tr_tmp" 2>/dev/null || true
            _trails_release_lock "${_tr_lock_fd:-}"
            echo -e "${RED}Error: completion records were lost while saving; $breadcrumb_file is unchanged${NC}" >&2
            return 1
        fi
    fi

    if ! mv -f "$_tr_tmp" "$breadcrumb_file" 2>/dev/null; then
        rm -f "$_tr_tmp" 2>/dev/null || true
        _trails_release_lock "${_tr_lock_fd:-}"
        echo -e "${RED}Error: could not replace $breadcrumb_file; it is unchanged${NC}" >&2
        return 1
    fi
    _trails_release_lock "${_tr_lock_fd:-}"

    echo -e "${GREEN}✓${NC} Trails saved to .weave/trails.md"
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_plan — Import structured markdown into graph as epic + tasks
#
# Decomposed into:
#   _plan_show_template    — locate and output PLAN.md.template
#   _plan_parse_markdown   — extract epic title + task arrays from markdown
#   _plan_create_nodes     — create epic + task nodes, link to epic
#   _plan_inject_learnings — FTS5 lookup of related learnings for each task
#   _plan_wire_deps        — resolve (after: alias) into blocks edges
# ═══════════════════════════════════════════════════════════════════════════

# _plan_show_template — locate and print the plan template
_plan_show_template() {
    local template_path=""
    local config_dir="${WV_CONFIG_DIR:-$HOME/.config/weave}"
    if [ -f "$config_dir/PLAN.md.template" ]; then
        template_path="$config_dir/PLAN.md.template"
    elif [ -f "$WV_LIB_DIR/../templates/PLAN.md.template" ]; then
        template_path="$WV_LIB_DIR/../templates/PLAN.md.template"
    elif [ -f "$SCRIPT_DIR/../templates/PLAN.md.template" ]; then
        template_path="$SCRIPT_DIR/../templates/PLAN.md.template"
    fi
    if [ -n "$template_path" ] && [ -f "$template_path" ]; then
        cat "$template_path"
    else
        echo -e "${RED}Error: PLAN.md.template not found${NC}" >&2
        echo "  Checked: $config_dir/PLAN.md.template" >&2
        echo "  Checked: $WV_LIB_DIR/../templates/PLAN.md.template" >&2
        return 1
    fi
}

# _plan_parse_markdown — parse sprint section into parallel arrays
# Sets via nameref: _epic_title, _tasks, _task_aliases, _task_deps,
#                    _task_priorities, _task_statuses
_plan_parse_markdown() {
    local file="$1"
    local sprint="$2"

    _epic_title=""
    _tasks=()
    _task_aliases=()
    _task_deps=()
    _task_priorities=()
    _task_statuses=()

    local in_section=false

    while IFS= read -r line; do
        if [[ "$line" =~ ^###[[:space:]]+Sprint[[:space:]]+${sprint}[[:space:]]*[:—–-][[:space:]]*(.*) ]]; then
            in_section=true
            _epic_title="Sprint ${sprint}: ${BASH_REMATCH[1]}"
            continue
        fi

        if [ "$in_section" = true ]; then
            if [[ "$line" =~ ^#{2,3}[[:space:]] ]] || [[ "$line" =~ ^---+$ ]]; then
                break
            fi
        fi

        # Collect numbered items as tasks (with multi-line continuation)
        if [ "$in_section" = true ] && [[ "$line" =~ ^[0-9]+\.[[:space:]]+(.*) ]]; then
            local task_text="${BASH_REMATCH[1]}"
            local task_status="todo"
            if [[ "$task_text" == "[x] "* ]] || [[ "$task_text" == "[X] "* ]]; then
                task_text="${task_text#\[[xX]\] }"
                task_status="done"
            else
                task_text="${task_text#\[ \] }"
            fi
            local task_alias=""
            if [[ "$task_text" =~ ^\*\*([a-zA-Z0-9][a-zA-Z0-9_-]*)\*\*[[:space:]]*[—–:-][[:space:]]*(.*) ]]; then
                task_alias="${BASH_REMATCH[1]}"
                task_text="${BASH_REMATCH[2]}"
            fi
            task_text="${task_text//\*\*/}"
            local task_priority="2"
            local task_dep=""
            if [[ "$task_text" =~ \(priority:[[:space:]]*([0-9]+)\) ]]; then
                task_priority="${BASH_REMATCH[1]}"
                task_text="${task_text//${BASH_REMATCH[0]}/}"
            fi
            if [[ "$task_text" =~ \(after:[[:space:]]*([a-zA-Z0-9_-]+)\) ]]; then
                task_dep="${BASH_REMATCH[1]}"
                task_text="${task_text//${BASH_REMATCH[0]}/}"
            fi
            if [[ "$task_text" =~ \(status:[[:space:]]*(done|todo|blocked)\) ]]; then
                task_status="${BASH_REMATCH[1]}"
                task_text="${task_text//${BASH_REMATCH[0]}/}"
            fi
            task_text="${task_text%%[[:space:]]}"
            task_text="${task_text%% }"
            _tasks+=("$task_text")
            _task_aliases+=("$task_alias")
            _task_deps+=("$task_dep")
            _task_priorities+=("$task_priority")
            _task_statuses+=("$task_status")
        elif [ "$in_section" = true ] && [ ${#_tasks[@]} -gt 0 ] && [[ "$line" =~ ^[[:space:]]{3,}(.*) ]]; then
            local cont_text="${BASH_REMATCH[1]}"
            cont_text="${cont_text//\*\*/}"
            cont_text="${cont_text%%[[:space:]]}"
            if [ -n "$cont_text" ]; then
                local last_idx=$(( ${#_tasks[@]} - 1 ))
                _tasks[$last_idx]="${_tasks[$last_idx]} $cont_text"
            fi
        fi
    done < "$file"

    # Post-process: re-extract metadata tags from continuation lines
    for i in "${!_tasks[@]}"; do
        local full_text="${_tasks[$i]}"
        if [ -z "${_task_deps[$i]}" ] && [[ "$full_text" =~ \(after:[[:space:]]*([a-zA-Z0-9_-]+)\) ]]; then
            _task_deps[$i]="${BASH_REMATCH[1]}"
            _tasks[$i]="${full_text//${BASH_REMATCH[0]}/}"
        fi
        if [ "${_task_priorities[$i]}" = "2" ] && [[ "${_tasks[$i]}" =~ \(priority:[[:space:]]*([0-9]+)\) ]]; then
            _task_priorities[$i]="${BASH_REMATCH[1]}"
            _tasks[$i]="${_tasks[$i]//${BASH_REMATCH[0]}/}"
        fi
        if [[ "${_tasks[$i]}" =~ \(status:[[:space:]]*(done|todo|blocked)\) ]]; then
            _task_statuses[$i]="${BASH_REMATCH[1]}"
            _tasks[$i]="${_tasks[$i]//${BASH_REMATCH[0]}/}"
        fi
        _tasks[$i]="${_tasks[$i]%%[[:space:]]}"
        _tasks[$i]="${_tasks[$i]%% }"
    done
}

# _plan_create_nodes — create epic + task nodes, link tasks to epic
# Args: epic_title, create_gh, sprint
# Uses: _tasks, _task_aliases, _task_statuses, _task_priorities (from parse)
# Sets: _task_ids, _alias_to_id, _task_count, _fail_count, _epic_id
_plan_create_nodes() {
    local epic_title="$1"
    local create_gh="$2"
    local sprint="$3"

    local gh_flag=""
    [ "$create_gh" = true ] && gh_flag="--gh"

    local epic_output
    epic_output=$(cmd_add "Epic: $epic_title" --metadata="{\"type\":\"epic\",\"sprint\":$sprint}" $gh_flag --force 2>&1 || true)
    _epic_id=$(echo "$epic_output" | tail -1)
    if [ -z "$_epic_id" ] || [[ "$_epic_id" != wv-* ]]; then
        echo -e "${RED}Error: Failed to create epic node${NC}" >&2
        echo "$epic_output" >&2
        return 1
    fi
    echo -e "${GREEN}✓${NC} Epic: $_epic_id -- $epic_title"

    declare -gA _alias_to_id
    _task_ids=()
    _task_count=0
    _fail_count=0

    for i in "${!_tasks[@]}"; do
        local task="${_tasks[$i]}"
        local alias_flag=""
        [ -n "${_task_aliases[$i]}" ] && alias_flag="--alias=${_task_aliases[$i]}"
        local status_flag="--status=${_task_statuses[$i]}"
        local meta="{\"type\":\"task\",\"priority\":${_task_priorities[$i]}}"
        local task_id task_output
        task_output=$(cmd_add "$task" --metadata="$meta" $alias_flag $status_flag $gh_flag --force 2>&1 || true)
        task_id=$(echo "$task_output" | tail -1)
        if [ -z "$task_id" ] || [[ "$task_id" != wv-* ]]; then
            echo -e "${RED}✗ Failed:${NC} $task" >&2
            echo "$task_output" >&2
            _fail_count=$((_fail_count + 1))
            _task_ids+=("")
            continue
        fi
        cmd_link "$task_id" "$_epic_id" --type=implements 2>/dev/null
        _task_ids+=("$task_id")
        [ -n "${_task_aliases[$i]}" ] && _alias_to_id["${_task_aliases[$i]}"]="$task_id"
        local label="$task_id"
        [ -n "${_task_aliases[$i]}" ] && label="$task_id (${_task_aliases[$i]})"
        echo -e "${GREEN}✓${NC} Task: $label -- $task"
        _task_count=$((_task_count + 1))
        if [ "$create_gh" = true ]; then
            sleep 1
        fi
    done
}

# _plan_inject_learnings — FTS5 lookup of related learnings for each task
# Uses: _tasks, _task_ids (from create_nodes)
_plan_inject_learnings() {
    db_migrate_fts5 2>/dev/null || true
    local learnings_count=0

    for i in "${!_tasks[@]}"; do
        [ -z "${_task_ids[$i]}" ] && continue
        local keywords
        keywords=$(echo "${_tasks[$i]}" | tr -cs '[:alnum:]' ' ' | \
            awk '{for(j=1;j<=NF;j++) if(length($j)>4) {printf "%s ", $j; c++; if(c>=5) exit}}')
        keywords=$(echo "$keywords" | sed 's/[(){}*:^~"]//g' | xargs)
        [ -z "$keywords" ] && continue
        local kw_count
        kw_count=$(( $(echo "$keywords" | wc -w) ))
        [ "$kw_count" -lt 2 ] && continue
        local fts_query
        fts_query=$(echo "$keywords" | sed 's/ / OR /g')
        local learning_ids
        learning_ids=$(db_query "
            SELECT n.id FROM nodes_fts f
            JOIN nodes n ON f.rowid = n.rowid
            WHERE nodes_fts MATCH '$fts_query'
            AND (json_extract(n.metadata, '\$.learning') IS NOT NULL
                 OR json_extract(n.metadata, '\$.pitfall') IS NOT NULL
                 OR json_extract(n.metadata, '\$.decision') IS NOT NULL)
            AND n.id != '${_task_ids[$i]}'
            LIMIT 3;
        " 2>/dev/null || true)
        if [ -n "$learning_ids" ]; then
            local ids_json
            ids_json=$(echo "$learning_ids" | jq -R -s 'split("\n") | map(select(length > 0))' 2>/dev/null || echo "[]")
            local cur_meta_raw cur_meta
            cur_meta_raw=$(db_query_json "SELECT metadata FROM nodes WHERE id='${_task_ids[$i]}';" 2>/dev/null || echo "[]")
            cur_meta=$(echo "$cur_meta_raw" | jq -r '.[0].metadata // "{}"' 2>/dev/null || echo "{}")
            if [[ "$cur_meta" != "{"* ]]; then
                cur_meta=$(echo "$cur_meta" | jq -r '.' 2>/dev/null || echo "{}")
            fi
            local new_meta
            new_meta=$(echo "$cur_meta" | jq --argjson cl "$ids_json" '. + {context_learnings: $cl}' 2>/dev/null || echo "$cur_meta")
            new_meta="${new_meta//\'/\'\'}"
            db_query "UPDATE nodes SET metadata='$new_meta' WHERE id='${_task_ids[$i]}';" 2>/dev/null
            local match_count
            match_count=$(( $(echo "$learning_ids" | wc -l) ))
            learnings_count=$((learnings_count + match_count))
        fi
    done
    if [ "$learnings_count" -gt 0 ]; then
        echo -e "${CYAN}ℹ Found $learnings_count related learning(s)${NC}" >&2
    fi
}

# _plan_wire_deps — resolve (after: alias) dependencies into blocks edges
# Uses: _task_deps, _task_ids, _task_aliases, _alias_to_id (from create_nodes)
# Sets: _dep_count
_plan_wire_deps() {
    _dep_count=0

    for i in "${!_tasks[@]}"; do
        local dep="${_task_deps[$i]}"
        if [ -n "$dep" ] && [ -n "${_task_ids[$i]}" ]; then
            local dep_id="${_alias_to_id[$dep]:-}"
            if [ -z "$dep_id" ]; then
                dep_id=$(db_query "SELECT id FROM nodes WHERE alias='$(sql_escape "$dep")' ORDER BY CASE WHEN status='done' THEN 1 ELSE 0 END LIMIT 1;" 2>/dev/null)
            fi
            if [ -n "$dep_id" ]; then
                cmd_link "$dep_id" "${_task_ids[$i]}" --type=blocks 2>/dev/null
                echo -e "${CYAN}  ->  ${dep} blocks ${_task_aliases[$i]:-${_task_ids[$i]}}${NC}"
                _dep_count=$((_dep_count + 1))
            else
                echo -e "${YELLOW}Warning: dependency '${dep}' not found for task ${_task_aliases[$i]:-${_task_ids[$i]}}${NC}" >&2
            fi
        fi
    done
}

cmd_plan() {
    local file=""
    local sprint=""
    local dry_run=false
    local create_gh=false
    local show_template=false

    while [ $# -gt 0 ]; do
        case "$1" in
            --sprint=*) sprint="${1#*=}" ;;
            --dry-run)  dry_run=true ;;
            --gh)       create_gh=true ;;
            --template) show_template=true ;;
            # A mistyped --dry-run was skipped and the plan was imported; a
            # second file replaced the first (wv-51bd63).
            -*)         _wv_reject_arg plan "$1"; return 1 ;;
            *)
                [ -z "$file" ] || { _wv_reject_arg plan "$1"; return 1; }
                file="$1" ;;
        esac
        shift
    done

    if [ "$show_template" = true ]; then
        _plan_show_template
        return $?
    fi

    if [ -z "$file" ]; then
        echo -e "${RED}Error: markdown file required${NC}" >&2
        echo "Usage: wv plan <file.md> --sprint=N [--dry-run] [--gh]" >&2
        return 1
    fi

    if [ ! -f "$file" ]; then
        echo -e "${RED}Error: file '$file' not found${NC}" >&2
        return 1
    fi
    wv_credential_refuse_file "wv plan $file" "$file" || return 1  # wv-320587

    if [ -z "$sprint" ]; then
        echo -e "${RED}Error: --sprint=N required${NC}" >&2
        echo "Usage: wv plan <file.md> --sprint=N [--dry-run] [--gh]" >&2
        return 1
    fi

    wv_require_graph || return 1

    # Parse markdown into arrays
    _plan_parse_markdown "$file" "$sprint"

    if [ -z "$_epic_title" ]; then
        echo -e "${RED}Error: Sprint $sprint section not found in $file${NC}" >&2
        echo "Expected: ### Sprint ${sprint}: <title>" >&2
        return 1
    fi

    if [ ${#_tasks[@]} -eq 0 ]; then
        echo -e "${YELLOW}Warning: Sprint $sprint section found but no tasks parsed${NC}" >&2
        echo "" >&2
        echo "Expected numbered list format:" >&2
        echo "  1. **alias** -- Task description (priority: 1) (after: other-alias)" >&2
        echo "  2. [x] Already completed task (marks as done)" >&2
        echo "  3. Plain task without alias or metadata" >&2
        echo "" >&2
        echo "Common issues:" >&2
        echo "  - Using bullet points (- or *) instead of numbered list (1. 2. 3.)" >&2
        echo "  - Missing space after number+period (1.Task vs 1. Task)" >&2
        echo "  - Tasks outside the ### Sprint $sprint section boundary" >&2
        return 1
    fi

    # Display parsed plan
    echo -e "${CYAN}Epic:${NC} $_epic_title"
    echo -e "${CYAN}Tasks:${NC} ${#_tasks[@]}"
    for i in "${!_tasks[@]}"; do
        local display="${_tasks[$i]}"
        [ -n "${_task_aliases[$i]}" ] && display="[${_task_aliases[$i]}] $display"
        [ "${_task_statuses[$i]}" = "done" ] && display="$display (done)"
        [ -n "${_task_deps[$i]}" ] && display="$display (after: ${_task_deps[$i]})"
        [ "${_task_priorities[$i]}" != "2" ] && display="$display (P${_task_priorities[$i]})"
        echo "  - $display"
    done

    if [ "$dry_run" = true ]; then
        echo -e "\n${YELLOW}Dry run -- no nodes created${NC}"
        return 0
    fi

    # Create nodes, inject learnings, wire dependencies
    _plan_create_nodes "$_epic_title" "$create_gh" "$sprint" || return 1
    _plan_inject_learnings

    _plan_wire_deps

    # Unblock sweep: nodes imported as done (via [x]) may have blocks edges
    # that were wired after creation — run a full sweep to fix stale blocked status
    _do_unblock_cascade

    echo ""
    echo -e "${GREEN}Created $_task_count task(s) linked to epic $_epic_id${NC}"
    if [ "$_dep_count" -gt 0 ]; then
        echo -e "${GREEN}Created $_dep_count dependency edge(s)${NC}"
    fi
    if [ "$_fail_count" -gt 0 ]; then
        echo -e "${RED}$_fail_count task(s) failed -- re-run without --gh and use 'wv sync --gh' to batch-create issues${NC}" >&2
    fi

    auto_sync_or_warn
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_enrich_topology — Apply graph topology from JSON spec (one-command)
# ═══════════════════════════════════════════════════════════════════════════

cmd_enrich_topology() {
    local spec_file=""
    local dry_run=false
    local sync_gh=false

    if [ $# -gt 0 ] && [[ ! "$1" =~ ^-- ]]; then
        spec_file="$1"
        shift
    fi

    while [ $# -gt 0 ]; do
        case "$1" in
            --file=*) spec_file="${1#*=}" ;;
            --dry-run) dry_run=true ;;
            --sync-gh) sync_gh=true ;;
            --help|-h)
                cat <<EOF
Usage: wv enrich-topology <spec.json> [--dry-run] [--sync-gh]

Apply epic/task topology in one command from a JSON spec.

Spec keys:
  epic.id | epic.gh_issue           Canonical parent epic node
  epic.type                         Optional metadata.type update (e.g. epic)
  epic.alias                        Optional alias update for parent
  implements.ids[]                  Child node IDs to link --[implements]--> epic
  implements.gh_issues[]            Child GH issue numbers to resolve and link
  blocks.id_pairs[][]               Pairs: ["blocker_id", "blocked_id"]
  blocks.gh_pairs[][]               Pairs: [blocker_gh, blocked_gh]

Examples:
  wv enrich-topology templates/TOPOLOGY-ENRICH.json.template --dry-run
  wv enrich-topology ./topology.sprint13.json --sync-gh
EOF
                return 0
                ;;
            *)
                echo -e "${RED}Error: unknown flag '$1'${NC}" >&2
                return 1
                ;;
        esac
        shift
    done

    if [ -z "$spec_file" ]; then
        echo -e "${RED}Error: spec file required${NC}" >&2
        echo "Usage: wv enrich-topology <spec.json> [--dry-run] [--sync-gh]" >&2
        return 1
    fi
    if [ ! -f "$spec_file" ]; then
        echo -e "${RED}Error: spec file not found: $spec_file${NC}" >&2
        return 1
    fi
    if ! command -v jq >/dev/null 2>&1; then
        echo -e "${RED}Error: jq is required for enrich-topology${NC}" >&2
        return 1
    fi
    if ! jq -se 'length == 1 and (.[0] | .)' "$spec_file" >/dev/null 2>&1; then
        echo -e "${RED}Error: invalid JSON spec: $spec_file${NC}" >&2
        return 1
    fi

    wv_require_graph || return 1

    _resolve_id_by_gh() {
        local gh_num="$1"
        db_query "
            SELECT id FROM nodes
            WHERE CAST(json_extract(metadata, '$.gh_issue') AS INTEGER) = $gh_num
            ORDER BY updated_at DESC, id ASC
            LIMIT 1;
        " | head -n1
    }

    local epic_id epic_gh epic_type epic_alias
    epic_id=$(jq -r '.epic.id // empty' "$spec_file")
    epic_gh=$(jq -r '.epic.gh_issue // empty' "$spec_file")
    epic_type=$(jq -r '.epic.type // empty' "$spec_file")
    epic_alias=$(jq -r '.epic.alias // empty' "$spec_file")

    if [ -z "$epic_id" ] && [ -n "$epic_gh" ]; then
        epic_id=$(_resolve_id_by_gh "$epic_gh")
    fi
    if [ -z "$epic_id" ]; then
        echo -e "${RED}Error: could not resolve epic node (provide epic.id or epic.gh_issue)${NC}" >&2
        return 1
    fi
    validate_id "$epic_id" || return 1

    local action_count=0

    _run_or_echo() {
        if [ "$dry_run" = true ]; then
            echo "[dry-run] $*"
        else
            "$@"
        fi
        action_count=$((action_count + 1))
    }

    # Optional epic metadata.type merge
    if [ -n "$epic_type" ]; then
        local raw_meta merged_meta
        raw_meta=$(db_query "SELECT json(COALESCE(metadata,'{}')) FROM nodes WHERE id='$(sql_escape "$epic_id")';")
        [ -z "$raw_meta" ] && raw_meta='{}'
        merged_meta=$(printf '%s' "$raw_meta" | jq -c --arg t "$epic_type" '.type=$t')
        _run_or_echo "wv update '$epic_id' --metadata='${merged_meta}' >/dev/null"
    fi

    # Optional epic alias
    if [ -n "$epic_alias" ]; then
        _run_or_echo "wv update '$epic_id' --alias='${epic_alias}' >/dev/null"
    fi

    # implements.ids[]
    while IFS= read -r child_id; do
        [ -z "$child_id" ] && continue
        _run_or_echo "wv link '$child_id' '$epic_id' --type=implements >/dev/null"
    done < <(jq -r '.implements.ids[]? // empty' "$spec_file")

    # implements.gh_issues[]
    while IFS= read -r child_gh; do
        [ -z "$child_gh" ] && continue
        local resolved_id
        resolved_id=$(_resolve_id_by_gh "$child_gh")
        if [ -z "$resolved_id" ]; then
            echo -e "${YELLOW}Warning: could not resolve GH issue #$child_gh to node ID${NC}" >&2
            continue
        fi
        _run_or_echo "wv link '$resolved_id' '$epic_id' --type=implements >/dev/null"
    done < <(jq -r '.implements.gh_issues[]? // empty' "$spec_file")

    # blocks.id_pairs[][] — [blocker_id, blocked_id]
    while IFS=$'\t' read -r blocker_id blocked_id; do
        [ -z "$blocker_id" ] && continue
        [ -z "$blocked_id" ] && continue
        _run_or_echo "wv block '$blocked_id' --by='$blocker_id' >/dev/null"
    done < <(jq -r '.blocks.id_pairs[]? | @tsv' "$spec_file")

    # blocks.gh_pairs[][] — [blocker_gh, blocked_gh]
    while IFS=$'\t' read -r blocker_gh blocked_gh; do
        [ -z "$blocker_gh" ] && continue
        [ -z "$blocked_gh" ] && continue
        local blocker_id blocked_id
        blocker_id=$(_resolve_id_by_gh "$blocker_gh")
        blocked_id=$(_resolve_id_by_gh "$blocked_gh")
        if [ -z "$blocker_id" ] || [ -z "$blocked_id" ]; then
            echo -e "${YELLOW}Warning: could not resolve GH block pair [$blocker_gh,$blocked_gh]${NC}" >&2
            continue
        fi
        _run_or_echo "wv block '$blocked_id' --by='$blocker_id' >/dev/null"
    done < <(jq -r '.blocks.gh_pairs[]? | @tsv' "$spec_file")

    if [ "$sync_gh" = true ]; then
        if [ "$dry_run" = true ]; then
            echo "[dry-run] wv sync --gh"
        else
            cmd_sync --gh
        fi
    fi

    echo -e "${GREEN}✓${NC} Topology enrichment complete for epic $epic_id ($action_count actions)"
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_kind — the typed node kind (ontology S1, wv-f7dfd3)
# ═══════════════════════════════════════════════════════════════════════════

cmd_kind_help() {
    cat <<'EOF'
Usage: wv kind backfill [--apply] [--json]

Give every node a kind (metadata.node_kind, mirrored to metadata.type) by the
backfill rule in contracts/node-kinds-v1.json: node_kind, then type (a type
outside the kinds becomes task), then the text prefix (epic(, plan:, ...; any
other prefix is a task), then unknown.

Without --apply nothing is written; the report gives counts by kind and by
source, the types outside the kinds, the nodes whose prefix names another kind,
and what the backfill does to wv ready. --apply refuses when wv ready would
change, since no kind the backfill writes is meant to hide or surface work.
EOF
}

cmd_kind() {
    local sub="${1:-}"
    shift || true
    case "$sub" in
        backfill) _kind_backfill "$@" ;;
        --help|-h|help|"") cmd_kind_help ;;
        *)
            echo -e "${RED}Error: unknown kind subcommand '$sub'${NC}" >&2
            echo "Run 'wv kind --help' for usage." >&2
            return 1 ;;
    esac
}

# _kind_ready_ids — the ids wv ready --all lists, sorted, one per line.
_kind_ready_ids() {
    local out
    out=$(cmd_ready --all --json 2>/dev/null) || return 1
    printf '%s' "$out" | jq -r '.[].id' | sort
}

_kind_backfill() {
    local apply=false format=text
    while [ $# -gt 0 ]; do
        case "$1" in
            --apply) apply=true ;;
            --json) format=json ;;
            --help|-h) cmd_kind_help; return 0 ;;
            *) _wv_reject_arg "kind backfill" "$1"; return 1 ;;
        esac
        shift
    done
    db_ensure || return 1

    local work rc=0
    work=$(mktemp -d "${TMPDIR:-/tmp}/wv-kind-backfill.XXXXXX") || return 1
    _kind_backfill_run "$work" "$apply" "$format" || rc=$?
    rm -rf "$work"
    return "$rc"
}

_kind_backfill_run() {
    local work="$1" apply="$2" format="$3"
    local plan sql="$work/backfill.sql" copy="$work/copy.db"
    plan=$(db_query_json "SELECT id, text, status, metadata FROM nodes;" \
        | jq -c "$WV_KIND_JQ_DEFS"' [.[] | wv_backfill_kind]') || {
        echo -e "${RED}Error: could not read the nodes to plan the backfill${NC}" >&2
        return 1
    }

    # One transaction. json_set keeps every other key, and updated_at is left
    # alone: recording a node's kind is not an edit of the node.
    local jq_sql
    jq_sql=$(cat <<'JQ'
def sq: "'" + gsub("'"; "''") + "'";
"BEGIN IMMEDIATE;",
(.[] | select(.write)
 | "UPDATE nodes SET metadata = json_set(COALESCE(metadata, '{}'), '$.node_kind', \(.kind | sq), '$.type', \(.kind | sq)) WHERE id = \(.id | sq);"),
"COMMIT;"
JQ
)
    jq -r "$jq_sql" <<< "$plan" > "$sql" || return 1

    # Judge the effect on wv ready on a copy, so --apply can refuse before the
    # live graph changes. The copy is taken through SQLite (.backup), never by
    # copying the file under a live connection.
    local before after
    if ! sqlite3 -cmd ".timeout 5000" "$WV_DB" ".backup '$copy'" \
        || ! sqlite3 -batch -cmd ".timeout 5000" "$copy" < "$sql" >/dev/null; then
        echo -e "${RED}Error: could not rehearse the backfill on a copy of the graph${NC}" >&2
        return 1
    fi
    before=$(_kind_ready_ids) || { echo -e "${RED}Error: could not list wv ready${NC}" >&2; return 1; }
    after=$(WV_DB="$copy"; WV_DB_CUSTOM=1; _WV_DB_READY=""; _kind_ready_ids) || {
        echo -e "${RED}Error: could not list wv ready on the rehearsal copy${NC}" >&2
        return 1
    }

    local summary
    summary=$(jq -c --arg before "$before" --arg after "$after" '
        ($before | split("\n") | map(select(length > 0))) as $b
        | ($after | split("\n") | map(select(length > 0))) as $a
        | {nodes: length,
           to_write: (map(select(.write)) | length),
           by_kind: (group_by(.kind) | map({key: .[0].kind, value: length}) | from_entries),
           by_source: (group_by(.source) | map({key: .[0].source, value: length}) | from_entries),
           type_outside_kinds: [.[] | select(.source == "type_outside_kinds") | {id, status, type}],
           mirror_mismatches: [.[] | select(.mirror_mismatch) | {id, status, kind, type}],
           disagreements: [.[] | select(.disagrees) | {id, status, prefix, kind}],
           ready: {before: ($b | length), after: ($a | length), added: ($a - $b), removed: ($b - $a)},
           applied: false}' <<< "$plan") || return 1

    local ready_changed to_write refused=false
    ready_changed=$(jq -r '(.ready.added + .ready.removed) | length' <<< "$summary")
    to_write=$(jq -r '.to_write' <<< "$summary")
    if [ "$apply" = true ] && [ "$ready_changed" != 0 ]; then
        refused=true
    elif [ "$apply" = true ] && [ "$to_write" != 0 ]; then
        if ! sqlite3 -batch -cmd ".timeout 5000" "$WV_DB" < "$sql" >/dev/null; then
            echo -e "${RED}Error: the backfill transaction failed; nothing was written${NC}" >&2
            return 1
        fi
        # shellcheck disable=SC2046  # one id per word
        invalidate_context_cache $(jq -r '.[] | select(.write) | .id' <<< "$plan")
        if ! auto_sync --force; then
            echo -e "${RED}Error: kinds were written locally, but portable sync failed; resolve the error and run 'wv sync'${NC}" >&2
            return 1
        fi
        summary=$(jq -c '.applied = true' <<< "$summary")
    fi

    if [ "$format" = json ]; then
        printf '%s\n' "$summary"
    else
        jq -r --arg apply "$apply" '
            def counts: to_entries | sort_by(-.value) | map("\(.key) \(.value)") | join(", ");
            (if .applied then "Node kind backfill: applied"
             elif $apply == "true" then "Node kind backfill: refused"
             else "Node kind backfill: dry run (--apply writes)" end),
            "  nodes: \(.nodes), to write: \(.to_write)",
            "  by kind:   \(.by_kind | counts)",
            "  by source: \(.by_source | counts)",
            (if (.type_outside_kinds | length) > 0 then
                "  type outside the kinds, written as task: "
                + (.type_outside_kinds | map("\(.id) (\(.type))") | join(", ")) else empty end),
            (if (.mirror_mismatches | length) > 0 then
                "  node_kind and type disagreed, type rewritten to node_kind: "
                + (.mirror_mismatches | map("\(.id) (\(.type) -> \(.kind))") | join(", ")) else empty end),
            (if (.disagreements | length) > 0 then
                "  prefix names another kind: \(.disagreements | length) (\(.disagreements | map(select(.status != "done")) | length) open)",
                (.disagreements | map(select(.status != "done")) | .[] | "    \(.id) [\(.status)] \(.prefix) -> \(.kind)")
             else empty end),
            (if ((.ready.added + .ready.removed) | length) == 0 then
                "  wv ready: unchanged (\(.ready.before) nodes)"
             else
                "  wv ready: would change, \(.ready.before) -> \(.ready.after) nodes",
                (.ready.added[] | "    + \(.)"), (.ready.removed[] | "    - \(.)")
             end)' <<< "$summary"
    fi

    if [ "$refused" = true ]; then
        echo -e "${RED}Error: the backfill would change wv ready; nothing was written${NC}" >&2
        echo "  A kind that hides or surfaces work is a mapping question for the owner (D2, wv-f7dfd3)." >&2
        return 1
    fi
}

# _save_session_snapshot — session activity tracking for wv load.
# Moved unchanged from wv-cmd-ops.sh (wv-c153c4), so wv load no longer loads that module.
_save_session_snapshot() {
    local snapshot
    snapshot=$(wv_session_file "$WV_HOT_ZONE" snapshot)
    local total done_count learnings
    # Exclude internal session_history singleton from counts so cross-session
    # delta math (cmd_session_summary) is not skewed by the hygiene record.
    total=$(db_query "SELECT COUNT(*) FROM nodes WHERE $(wv_kind_sql) IS NOT 'session_history';" 2>/dev/null || echo 0)
    done_count=$(db_query "SELECT COUNT(*) FROM nodes WHERE status='done' AND $(wv_kind_sql) IS NOT 'session_history';" 2>/dev/null || echo 0)
    learnings=$(db_query "
        SELECT COUNT(*) FROM nodes
        WHERE (json_extract(metadata, '\$.learning') IS NOT NULL
           OR json_extract(metadata, '\$.decision') IS NOT NULL
           OR json_extract(metadata, '\$.pattern') IS NOT NULL
           OR json_extract(metadata, '\$.pitfall') IS NOT NULL)
          AND $(wv_kind_sql) IS NOT 'session_history';
    " 2>/dev/null || echo 0)
    printf '%s\t%s\t%s\t%s\n' "$(date -u +%s)" "$total" "$done_count" "$learnings" > "$snapshot"
}
