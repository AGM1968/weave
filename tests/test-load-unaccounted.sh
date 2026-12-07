#!/usr/bin/env bash
# test-load-unaccounted.sh -- wv load refuses a node its replay cannot account for (wv-097e17).
#
# A load imports state.sql and replays the delta catalog over it. A node pruned
# before tombstones existed is absent from state.sql, but its creation delta,
# written before deltas carried a lineage, can still be in the catalog: every
# fresh clone of a repository with no causal-cutover marker loaded it back as
# live work and printed Loaded (three consumer graphs, 2026-12-06; wv-097e17).
#
# Owner ruling on wv-097e17 (option C, 2026-12-06), with the judge panel's q3
# answer: the load refuses, exits non-zero and names the ids, when its replay
#   - adds a node at lineage 0: only a pre-lineage delta writes one, and the
#     pre-lineage era dumped state.sql on every sync, so the snapshot had
#     removed it;
#   - removes a snapshot node with no tombstone and no delete in the catalog.
# A node added at a real lineage is accepted: under merge=ours the other side's
# new work arrives only through its deltas. Without a record of the deltas the
# snapshot holds (wv-d41bea) that cannot be told from a lineage-era node removed
# with no tombstone: the held delta set (wv-d41bea) covers that shape, case 4.
#
# Each zone is an explicit WV_HOT_ZONE/WV_DB pair as in
# scripts/canary-two-clone.sh; wv sync still emits deltas there.
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
export WV_CALL_SOURCE=test
set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WVBIN="$ROOT/scripts/wv"

RED='\033[0;31m'; GREEN='\033[0;32m'; NC='\033[0m'
run=0; pass=0
ok() { run=$((run+1)); pass=$((pass+1)); echo -e "  ${GREEN}✓${NC} $1"; }
bad() { run=$((run+1)); echo -e "  ${RED}✗${NC} $1"; [ -n "${2:-}" ] && echo "      $2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi; }
has() { if grep -qF -- "$2" <<< "$3"; then ok "$1"; else bad "$1" "missing [$2] in: ${3:0:400}"; fi; }
lacks() { if grep -qF -- "$2" <<< "$3"; then bad "$1" "unexpected [$2] in: ${3:0:400}"; else ok "$1"; fi; }

T=$(mktemp -d "${TMPDIR:-/tmp}/wv-load-unaccounted.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/cfg"
export WV_LIB_DIR="$ROOT/scripts" WV_CONFIG_DIR="$T/cfg"
export WV_AUTO_SYNC=0 WV_AUTO_CHECKPOINT=0 WV_REQUIRE_LEARNING=0 WV_RUN_CACHE=0 WV_SESSION_IDENTITY=0
export WV_SUITE_LOG="$T/suite_runs.jsonl" WV_GATE_LOG="$T/gate_runs.jsonl" WV_CALL_LOG="$T/calls.jsonl"
unset WV_DB WV_DB_CUSTOM WV_ACTIVE WV_HOOK_REEXEC WV_SESSION_ID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID PI_SESSION_ID AMP_CURRENT_THREAD_ID
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com

R=""
# zone <name> <actor> <args>... -- wv in repository $R, in hot zone <name>, as <actor>
zone() {
    local z=$1 actor=$2; shift 2
    ( umask 077 && mkdir -p "$T/hz-$z" )
    ( cd "$R" && WV_PROJECT_DIR="$R" WV_HOT_ZONE="$T/hz-$z" WV_DB="$T/hz-$z/brain.db" \
        WV_AGENT_ID="$actor" "$WVBIN" "$@" )
}
live() { sqlite3 "$T/hz-$1/brain.db" "SELECT count(*) FROM nodes WHERE id='$2';" 2>/dev/null || echo -1; }
ids() { sqlite3 "$T/hz-$1/brain.db" "SELECT group_concat(id) FROM (SELECT id FROM nodes ORDER BY id);" 2>/dev/null; }
new_id() { grep -oE 'wv-[0-9a-f]{6}' <<< "$1" | head -1; }
# repo <name> -- a new repository with one synced node, its id in $first
repo() {
    R="$T/$1"; git init -q -b main "$R"
    zone "$1-seed" actor-a init >/dev/null 2>&1 || return 1
    first=$(new_id "$(zone "$1-seed" actor-a add "keeper" --standalone 2>/dev/null)")
    zone "$1-seed" actor-a sync >/dev/null 2>&1
    [ -n "$first" ]
}
# legacy_delta <name> <sql> -- a v1 delta with no lineage header, the pre-cutover shape
legacy_delta() {
    mkdir -p "$R/.weave/deltas/2026-06-08"
    printf '%s\n' "$2" > "$R/.weave/deltas/2026-06-08/1780912800-000000000-000000-legacy-$1.sql"
}

echo "load: replay must account for every node it adds or removes (wv-097e17)"

# ── 1. a pre-lineage creation of a node the snapshot lacks refuses ───────────
echo "--- the observed shape: a pruned node returning from a pre-lineage delta ---"
repo r1 || { bad "fixture repository"; echo "  $pass/$run passed"; exit 1; }
out=$(zone r1-held actor-c load 2>&1); rc=$?
check "the clean catalog loads" "0" "$rc"
legacy="wv-1e9ac0"
legacy_delta 1 "INSERT INTO nodes(id,text,status,metadata,created_at,updated_at) VALUES('$legacy','legacy pruned node','todo','{}','2026-06-08 10:00:00','2026-06-08 10:00:00') ON CONFLICT(id) DO UPDATE SET text=excluded.text WHERE excluded.updated_at > nodes.updated_at;"
before=$(ids r1-held)
out=$(zone r1-held actor-c load 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok "the load refuses (exit $rc)" || bad "the load refuses" "exit 0: ${out:0:400}"
has "...naming the node and why" "$legacy: added by a delta with no lineage" "$out"
has "...and how to settle it" "wv cutover" "$out"
lacks "...without printing Loaded" "✓ Loaded from" "$out"
check "the hot zone keeps the graph it held before the load" "$before" "$(ids r1-held)"
out=$(zone r1-fresh actor-c load 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok "a fresh zone refuses too (exit $rc)" || bad "a fresh zone refuses too" "exit 0: ${out:0:400}"
has "...and names the node" "$legacy" "$out"
cp "$R/.weave/state.sql" "$T/r1.state"
zone r1-fresh actor-c add "a write in the refused zone" --standalone >/dev/null 2>&1
sync_out=$(zone r1-fresh actor-c sync 2>&1)
has "a sync from the refused fresh zone is refused (the load attempt never finished)" "Sync refused" "$sync_out"
check "...so no state.sql carries the node" "0" "$(grep -cF -- "'$legacy'" "$R/.weave/state.sql")"
cp "$T/r1.state" "$R/.weave/state.sql"
mkdir -p "$R/.weave"
printf '{"schema":"weave.causal-cutover.v1","lineage_seq":1,"actor":"t","created_at":"2026-12-06T00:00:00Z"}\n' > "$R/.weave/causal-cutover"
out=$(zone r1-cut actor-c load 2>&1); rc=$?
check "with the causal cutover stamped, the load succeeds" "0" "$rc"
check "...and the pruned node stays gone" "0" "$(live r1-cut "$legacy")"

# ── 2. a removal is accounted by its tombstone or a delete in the catalog ───
echo "--- a delete whose v2 sidecar failed: a v1 DELETE alone, no tombstone ---"
repo r2 || { bad "fixture repository"; echo "  $pass/$run passed"; exit 1; }
cp "$R/.weave/state.sql" "$T/r2.state"
zone r2-seed actor-a delete "$first" --force >/dev/null 2>&1
zone r2-seed actor-a sync >/dev/null 2>&1
grep -rlF -- "$first" "$R/.weave/deltas" | while read -r f; do
    case "$f" in *.json) grep -qF node_delete "$f" && rm -f -- "$f" ;; esac
done
cp "$T/r2.state" "$R/.weave/state.sql"
check "fixture: the snapshot holds the node and no tombstone" "1 0" \
    "$(grep -cF -- "'$first'" "$R/.weave/state.sql") $(grep -c "INSERT INTO tombstones" "$R/.weave/state.sql")"
out=$(zone r2-load actor-c load 2>&1); rc=$?
check "the load succeeds (no false refusal)" "0" "$rc"
check "...with the node deleted" "0" "$(live r2-load "$first")"

# ── 2b. a committed node the load leaves out is named (wv-bb8255) ───────────
echo "--- a committed node that does not load: Loaded must not hide it ---"
repo r2b || { bad "fixture repository"; echo "  $pass/$run passed"; exit 1; }
# The row no longer imports and no delta carries the node, so only the
# committed nodes.jsonl still says it exists.
sed -i "s/^\(INSERT INTO nodes VALUES('$first',.*\));$/\1,'extra');/" "$R/.weave/state.sql"
grep -rlF -- "$first" "$R/.weave/deltas" | while read -r f; do rm -f -- "$f"; done
check "fixture: nodes.jsonl holds the node" "1" "$(jq -r .id "$R/.weave/nodes.jsonl" | grep -cxF -- "$first")"
out=$(zone r2b-load actor-c load 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok "the load refuses (exit $rc)" || bad "the load refuses" "exit 0: ${out:0:400}"
has "...naming the committed node it did not load" "$first: committed but not loaded" "$out"
lacks "...without printing Loaded" "✓ Loaded from" "$out"

# ── 3. ordinary merges do not refuse ─────────────────────────────────────────
echo "--- merge=ours: the other side's work arrives only through its deltas ---"
repo r3 || { bad "fixture repository"; echo "  $pass/$run passed"; exit 1; }
cp "$R/.weave/state.sql" "$T/r3.state"
zone r3-b actor-b load >/dev/null 2>&1
z=$(new_id "$(zone r3-b actor-b add "actor b's new work" --standalone 2>/dev/null)")
zone r3-b actor-b sync >/dev/null 2>&1
cp "$T/r3.state" "$R/.weave/state.sql"
check "fixture: the new node is only in actor-b's delta" "0" "$(grep -cF -- "'$z'" "$R/.weave/state.sql")"
out=$(zone r3-c actor-c load 2>&1); rc=$?
check "the load succeeds" "0" "$rc"
check "...with actor-b's node replayed" "1" "$(live r3-c "$z")"
# The other side deleted the snapshot's only node: the replay empties the graph,
# and the delete's tombstone accounts for it.
repo r4 || { bad "fixture repository"; echo "  $pass/$run passed"; exit 1; }
cp "$R/.weave/state.sql" "$T/r4.state"
zone r4-seed actor-a delete "$first" --force >/dev/null 2>&1
zone r4-seed actor-a sync >/dev/null 2>&1
cp "$T/r4.state" "$R/.weave/state.sql"
out=$(zone r4-load actor-c load 2>&1); rc=$?
check "a replay that deletes every node, with its tombstone, loads" "0" "$rc"
check "...to an empty graph" "" "$(ids r4-load)"

# ── 4. a lineage-era node removed with no trace stays gone (wv-d41bea) ───────
echo "--- a lineage-era creation of a node removed without a tombstone ---"
repo r5 || { bad "fixture repository"; echo "  $pass/$run passed"; exit 1; }
y=$(new_id "$(zone r5-seed actor-a add "removed without a trace" --standalone 2>/dev/null)")
zone r5-seed actor-a sync >/dev/null 2>&1
zone r5-seed actor-a delete "$y" --force >/dev/null 2>&1
zone r5-seed actor-a sync >/dev/null 2>&1
# As a tombstone compaction plus a catalog compaction would leave it. The
# snapshot's held set still records the creation delta, so the load skips it.
sed -i "/INSERT INTO tombstones.*'$y'/d" "$R/.weave/state.sql"
grep -rlF -- "$y" "$R/.weave/deltas" | while read -r f; do
    grep -qE 'DELETE FROM nodes|node_delete' "$f" && rm -f -- "$f"
done
out=$(zone r5-fresh actor-c load 2>&1); rc=$?
check "a lineage-era node removed with no tombstone stays gone (its creation delta is held, wv-d41bea)" "0" "$(live r5-fresh "$y")"

echo ""
echo "  $pass/$run passed"
[ "$pass" -eq "$run" ]
