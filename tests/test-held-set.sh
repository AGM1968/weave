#!/usr/bin/env bash
# test-held-set.sh -- the held delta set in state.sql (wv-d41bea): conformance.
#
# state.sql records, as replay_held, the identity of every delta the dumping
# database holds (v1:<file name>, v2:<operation_id>), plus the marker
# held-set:v1. A load skips a held delta entirely, so a node removed without a
# tombstone cannot return from its own creation delta, whatever writer ids the
# replicas share. Owner rulings on wv-d41bea (2026-12-06):
#   R-q2  the held set is pruned to the catalog; tombstone compaction refuses
#         where .weave/deltas is not tracked by git (a replica can keep a copy
#         of a delta another replica compacted away).
#   R-q3  a snapshot written before the held set is migrated deliberately: its
#         first load names every node the replay adds (wv load --accept-unheld
#         once checked), or the first held set is seeded by a sync from a live
#         zone whose acknowledged load covered the catalog.
# Simulations, stated where used: catalog compaction removes the delta files
# (wv compact --pre-cutover retires only pre-lineage deltas), and a compacted
# tombstone is a removed row (the real command needs a roster and watermarks).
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

T=$(mktemp -d "${TMPDIR:-/tmp}/wv-held-set.XXXXXX") || exit 2
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/cfg"
export WV_LIB_DIR="$ROOT/scripts" WV_CONFIG_DIR="$T/cfg"
export WV_AUTO_SYNC=0 WV_AUTO_CHECKPOINT=0 WV_REQUIRE_LEARNING=0 WV_RUN_CACHE=0 WV_SESSION_IDENTITY=0
export WV_SUITE_LOG="$T/suite_runs.jsonl" WV_GATE_LOG="$T/gate_runs.jsonl" WV_CALL_LOG="$T/calls.jsonl"
unset WV_DB WV_DB_CUSTOM WV_ACTIVE WV_HOOK_REEXEC WV_SESSION_ID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID PI_SESSION_ID AMP_CURRENT_THREAD_ID
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.com GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.com
G() { git -c core.hooksPath=/dev/null -c commit.gpgsign=false "$@"; }

# on <dir> <zone> <args>... -- wv in repository <dir>, hot zone <zone>, one shared writer id (F1)
on() {
    local d=$1 z=$2; shift 2
    ( umask 077 && mkdir -p "$T/hz-$z" )
    ( cd "$T/$d" && WV_PROJECT_DIR="$T/$d" WV_HOT_ZONE="$T/hz-$z" WV_DB="$T/hz-$z/brain.db" \
        WV_AGENT_ID=shared-actor "$WVBIN" "$@" )
}
present() { sqlite3 "$T/hz-$1/brain.db" "SELECT count(*) FROM nodes WHERE id='$2';" 2>/dev/null || echo -1; }
new_id() { grep -oE 'wv-[0-9a-f]{6}' <<< "$1" | head -1; }
weave_repo() { # weave_repo <dir> <zone> <tracked yes|no>
    G init -q -b main "$T/$1"
    on "$1" "$2" repo-class set owned --acknowledge-upstream-fork >/dev/null 2>&1
    on "$1" "$2" init >/dev/null 2>&1
    sed -n '/BEGIN WEAVE GITATTRIBUTES/,/END WEAVE GITATTRIBUTES/p' "$ROOT/.gitattributes" > "$T/$1/.gitattributes"
    ( source "$ROOT/scripts/lib/wv-runtime-ignores.sh" && wv_runtime_ignores ) > "$T/$1/.gitignore"
    [ "$3" = no ] && echo ".weave/deltas/" >> "$T/$1/.gitignore"
    G -C "$T/$1" config merge.ours.driver true
}

echo "held delta set (wv-d41bea)"

# ── the held set travels in state.sql ────────────────────────────────────────
echo "--- the snapshot records what it holds ---"
weave_repo base zb yes
x=$(new_id "$(on base zb add "held keeper" --standalone 2>/dev/null)")
on base zb sync >/dev/null 2>&1
has "state.sql carries the held-set marker" "INSERT INTO replay_held VALUES('held-set:v1')" "$(cat "$T/base/.weave/state.sql")"
v1=$(find "$T/base/.weave/deltas" -name '*.sql'); v1=${v1%%$'\n'*}; v1=${v1##*/}
has "...and the v1 delta it emitted, by file name" "v1:$v1" "$(cat "$T/base/.weave/state.sql")"
out=$(on base zb-fresh load 2>&1); rc=$?
check "a fresh load succeeds" "0" "$rc"
has "...skipping the held deltas" "the snapshot already holds" "$out"
check "...with the node from the snapshot" "1" "$(present zb-fresh "$x")"
d=$("$WVBIN" hotzone diff "$T/hz-zb/brain.db" "$T/hz-zb-fresh/brain.db" 2>&1)
has "the writing zone and the fresh load agree, held set included" "identical:" "$d"

# A snapshot that did not import cleanly cannot vouch for what it holds: a row
# that fails to import must still come back from its (held) creation delta.
cp "$T/base/.weave/state.sql" "$T/base.state"
sed -i "s/^\(INSERT INTO nodes VALUES('$x',.*\));$/\1,'extra');/" "$T/base/.weave/state.sql"
check "fixture: the keeper's row no longer imports" "1" "$(grep -c -e "INSERT INTO nodes VALUES('$x',.*'extra');" -- "$T/base/.weave/state.sql")"
out=$(on base zb-broken load 2>&1); rc=$?
check "a snapshot with an import error still loads" "0" "$rc"
has "...saying its held set is not trusted" "held delta set is not trusted" "$out"
check "...and the row comes back from its delta" "1" "$(present zb-broken "$x")"
cp "$T/base.state" "$T/base/.weave/state.sql"

# ── a snapshot that claims a node it does not hold (wv-ed2b49) ──────────────
echo "--- held creation, node absent: named unless tombstoned or compacted ---"
weave_repo hr zhr yes
h=$(new_id "$(on hr zhr add "removed by hand" --standalone 2>/dev/null)")
dd=$(new_id "$(on hr zhr add "deleted properly" --standalone 2>/dev/null)")
on hr zhr sync >/dev/null 2>&1
on hr zhr delete "$dd" --force --no-gh >/dev/null 2>&1; on hr zhr sync >/dev/null 2>&1
out=$(on hr zhr-del load 2>&1); rc=$?
check "a node deleted with a tombstone is not named" "0" "$rc"
cp "$T/hr/.weave/state.sql" "$T/hr.state"; cp "$T/hr/.weave/nodes.jsonl" "$T/hr.nodes"
sed -i "/^INSERT INTO nodes VALUES('$h',/d" "$T/hr/.weave/state.sql"
jq -c --arg h "$h" 'select(.id != $h)' "$T/hr.nodes" > "$T/hr/.weave/nodes.jsonl"
out=$(on hr zhr-hand load 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok "a hand-removed node whose creation the snapshot holds refuses the load (exit $rc)" || bad "the load refuses" "rc=0: ${out:0:300}"
has "...naming it as a held creation" "$h: held creation, but the node is absent" "$out"
check "...and not restoring it" "0" "$(present zhr-hand "$h")"
out=$(on hr zhr-hand load --accept-unheld 2>&1); rc=$?
check "accepted once, the load succeeds" "0" "$rc"
check "...the node stays removed" "0" "$(present zhr-hand "$h")"
on hr zhr-hand add "a write after the acceptance" --standalone >/dev/null 2>&1
on hr zhr-hand sync >/dev/null 2>&1
has "...and the next dump carries the acceptance" "accepted:node:$h" "$(cat "$T/hr/.weave/state.sql")"
out=$(on hr zhr-clean load 2>&1); rc=$?
check "then a fresh reload is clean" "0" "$rc"
lacks "...naming nothing" "held creation" "$out"
# A real tombstone compaction: the catalog aged past the 90-day floor, a
# watermarked roster. It records what it removes, so later loads stay quiet.
weave_repo tc ztc yes
c=$(new_id "$(on tc ztc add "compacted away" --standalone 2>/dev/null)")
on tc ztc sync >/dev/null 2>&1
on tc ztc delete "$c" --force --no-gh >/dev/null 2>&1; on tc ztc sync >/dev/null 2>&1
for d in "$T/tc/.weave/deltas"/20*; do
    [ -d "$d" ] || continue; mkdir -p "$T/tc/.weave/deltas/2025-09-01"; cp -a "$d/." "$T/tc/.weave/deltas/2025-09-01/"; rm -rf "$d"
done
mkdir -p "$T/tc/.weave/clones"; printf 'id shared-actor\nconfirmed 2026-12-06\nwatermark 999999\n' > "$T/tc/.weave/clones/here.roster"
G -C "$T/tc" add -A; G -C "$T/tc" commit -qm "aged catalog, roster"
on tc ztc load >/dev/null 2>&1
out=$(WV_TOMBSTONE_COMPACTION=1 on tc ztc prune --compact-tombstones 2>&1); rc=$?
# The compaction's own re-dump leaves state.sql alone for a database an
# explicit WV_DB names (_wv_db_foreign_to_weave_dir); a write and a sync dump it.
on tc ztc add "a write after the compaction" --standalone >/dev/null 2>&1; on tc ztc sync >/dev/null 2>&1
check "fixture: the tombstone is compacted (rc=$rc)" "0" "$(grep -c -F -- "INSERT INTO tombstones VALUES('node','$c'" "$T/tc/.weave/state.sql")"
has "the compaction records what it removed" "compacted:node:$c" "$(cat "$T/tc/.weave/state.sql")"
out=$(on tc ztc-fresh load 2>&1); rc=$?
check "a later fresh load succeeds" "0" "$rc"
lacks "...not naming the compacted node" "held creation" "$out"
check "...which stays gone" "0" "$(present ztc-fresh "$c")"

# ── q2: the merge-return matrix ──────────────────────────────────────────────
# P and Q share a writer id. P deletes N, compacts N's creation delta out of
# the catalog and prunes its held set at a load, then merges Q (merge=ours keeps
# P's state.sql); Q pulls and loads a fresh zone.
q2() { # q2 <tracked yes|no> <tombstone kept|compacted>
    local tag="q2-$1-$2" n out rc f
    weave_repo "$tag-P" "$tag-p" "$1"
    G init -q --bare -b main "$T/$tag.git"; G -C "$T/$tag-P" remote add origin "$T/$tag.git"
    n=$(new_id "$(on "$tag-P" "$tag-p" add "node N" --standalone 2>/dev/null)")
    on "$tag-P" "$tag-p" sync >/dev/null 2>&1
    G -C "$T/$tag-P" add -A; G -C "$T/$tag-P" commit -qm N; G -C "$T/$tag-P" push -q origin main
    G clone -q "$T/$tag.git" "$T/$tag-Q"; G -C "$T/$tag-Q" config merge.ours.driver true
    [ "$1" = no ] && cp -a "$T/$tag-P/.weave/deltas" "$T/$tag-Q/.weave/deltas"   # an untracked catalog travels by hand, as eea's did
    on "$tag-Q" "$tag-q" load >/dev/null 2>&1
    on "$tag-Q" "$tag-q" add "Q's unrelated work" --standalone >/dev/null 2>&1; on "$tag-Q" "$tag-q" sync >/dev/null 2>&1
    G -C "$T/$tag-Q" add -A; G -C "$T/$tag-Q" commit -qm Q; G -C "$T/$tag-Q" push -q origin main
    on "$tag-P" "$tag-p" delete "$n" --force >/dev/null 2>&1; on "$tag-P" "$tag-p" sync >/dev/null 2>&1
    if [ "$2" = compacted ]; then
        # The real tombstone compaction.
        mkdir -p "$T/$tag-P/.weave/clones"
        printf 'id shared-actor\nconfirmed 2026-12-06\nwatermark 999999\n' > "$T/$tag-P/.weave/clones/p.roster"
        out=$(WV_TOMBSTONE_COMPACTION=1 on "$tag-P" "$tag-p" prune --compact-tombstones 2>&1); rc=$?
        rm -rf "$T/$tag-P/.weave/clones"
        if [ "$1" = no ]; then
            [ "$rc" -ne 0 ] && ok "$tag: tombstone compaction REFUSES (untracked catalog)" || bad "$tag: tombstone compaction refuses" "rc=0: ${out:0:300}"
            has "...naming why and wv-d41bea" "not tracked by git" "$out"
            return 0
        fi
        lacks "$tag: the tracked catalog passes the untracked check" "not tracked by git" "$out"
        sqlite3 "$T/hz-$tag-p/brain.db" "DELETE FROM tombstones WHERE id='$n';"   # simulated: the 90-day floor is not reachable here
    fi
    for f in $(grep -rlF -- "$n" "$T/$tag-P/.weave/deltas"); do rm -f -- "$f"; done   # simulated catalog compaction
    G -C "$T/$tag-P" add -A; G -C "$T/$tag-P" commit -qm "delete N, compact"
    on "$tag-P" "$tag-p" load >/dev/null 2>&1
    [ "$2" = compacted ] && sqlite3 "$T/hz-$tag-p/brain.db" "DELETE FROM tombstones WHERE id='$n';"
    on "$tag-P" "$tag-p" add "P's later work" --standalone >/dev/null 2>&1; on "$tag-P" "$tag-p" sync >/dev/null 2>&1
    G -C "$T/$tag-P" add -A; G -C "$T/$tag-P" commit -qm "P later"
    G -C "$T/$tag-P" pull -q --no-rebase --no-edit origin main >/dev/null 2>&1; G -C "$T/$tag-P" push -q origin main
    G -C "$T/$tag-Q" pull -q --no-rebase --no-edit origin main >/dev/null 2>&1
    on "$tag-Q" "$tag-qfresh" load >/dev/null 2>&1
    check "$tag: after the merge, N stays deleted on a fresh load" "0" "$(present "$tag-qfresh" "$n")"
}
echo "--- q2: merge-return (deltas tracked/untracked x tombstone kept/compacted) ---"
q2 yes kept; q2 yes compacted; q2 no kept; q2 no compacted

# ── q3: migrating a snapshot written before the held set ─────────────────────
echo "--- q3: migration ---"
weave_repo m zm yes
ids=(); for i in 1 2 3; do ids+=("$(new_id "$(on m zm add "absorbed $i" --standalone 2>/dev/null)")"); on m zm sync >/dev/null 2>&1; done
dt=$(new_id "$(on m zm add "deleted, tombstone kept" --standalone 2>/dev/null)"); on m zm sync >/dev/null 2>&1
dn=$(new_id "$(on m zm add "deleted, no tombstone" --standalone 2>/dev/null)"); on m zm sync >/dev/null 2>&1
on m zm delete "$dt" --force >/dev/null 2>&1; on m zm delete "$dn" --force >/dev/null 2>&1; on m zm sync >/dev/null 2>&1
# The pre-held-set shape: no replay_held rows; dn's tombstone and delete deltas gone.
sed -i "/^INSERT INTO replay_held /d; /INSERT INTO tombstones.*'$dn'/d" "$T/m/.weave/state.sql"
for f in $(grep -rlF -- "$dn" "$T/m/.weave/deltas"); do grep -qE 'DELETE FROM nodes|node_delete' "$f" && rm -f -- "$f"; done
cp "$T/m/.weave/state.sql" "$T/m.pre-held"
out=$(on m zm-fresh1 load 2>&1); rc=$?
[ "$rc" -ne 0 ] && ok "a fresh first load of a pre-held-set snapshot refuses (exit $rc)" || bad "the first load refuses" "rc=0: ${out:0:400}"
has "...naming the node with no tombstone" "$dn: added by a delta this snapshot does not record holding" "$out"
check "...and only that node" "1" "$(grep -cE '^    wv-' <<< "$out")"
has "...saying how to accept once checked" "wv load --accept-unheld" "$out"
# Seeded: the live zone that wrote the graph holds every delta in the catalog
# (its writer fence passes), so its next sync records the held set.
on m zm add "a write in the live zone" --standalone >/dev/null 2>&1
on m zm sync >/dev/null 2>&1
has "a sync from the acknowledged live zone seeds the held set" "INSERT INTO replay_held VALUES('held-set:v1')" "$(cat "$T/m/.weave/state.sql")"
out=$(on m zm-seeded load 2>&1); rc=$?
check "a fresh load of the seeded snapshot succeeds" "0" "$rc"
check "...with the node removed without a tombstone still gone" "0" "$(present zm-seeded "$dn")"
check "...and the tombstoned node gone" "0" "$(present zm-seeded "$dt")"
check "...and the absorbed nodes present" "1 1 1" "$(for i in "${ids[@]}"; do present zm-seeded "$i"; done | tr '\n' ' ' | sed 's/ $//')"
out=$(on m zm-seeded2 load 2>&1)
has "a second load after migration is identical to the first" "identical:" "$("$WVBIN" hotzone diff "$T/hz-zm-seeded/brain.db" "$T/hz-zm-seeded2/brain.db" 2>&1)"
# Accepted: the owner checked the named id and accepts it.
cp "$T/m.pre-held" "$T/m/.weave/state.sql"
out=$(on m zm-accept load --accept-unheld 2>&1); rc=$?
check "wv load --accept-unheld migrates the snapshot" "0" "$rc"
check "...keeping the accepted node" "1" "$(present zm-accept "$dn")"

echo ""
echo "  $pass/$run passed"
[ "$pass" -eq "$run" ]
