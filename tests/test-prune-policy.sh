#!/usr/bin/env bash
# test-prune-policy.sh — the prune policy (owner ruling 2026-11-10, wv-3937eb).
#
# Pins: prune refuses from a hook; the default age is 30 days; a prune keeps
# findings and memories, epics/plans/decisions, unresolved pitfalls, nodes a live
# node references (inbound edge, or id in text or metadata) and nodes with an
# open or unverifiable GitHub issue; --dry-run names what each rule kept; the
# kept nodes survive a real prune and the plain aged node does not.
set -u
export WV_TEST_SUITE=1
export WV_CALL_SOURCE=test
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WV="$REPO_ROOT/scripts/wv"
TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf "$TEST_DIR"' EXIT
export WV_HOT_ZONE="$TEST_DIR/hot"
WV_DB="$WV_HOT_ZONE/brain.db"
export WEAVE_DIR="$TEST_DIR/.weave"
export WV_PROJECT_DIR="$TEST_DIR"
export WV_AGENT_ID="prune-policy-test-agent"
export WV_REQUIRE_LEARNING=0 WV_AUTO_CHECKPOINT=0 WV_SYNC_INTERVAL=0 WV_DISABLE_AUTOPRUNE=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
mkdir -p "$WV_HOT_ZONE" "$WEAVE_DIR" "$TEST_DIR/bin"
cd "$TEST_DIR" || exit 1
git init -q && git config user.email t@t && git config user.name t && git config commit.gpgsign false

# A fake gh: issue 7 is open, issue 8 is closed, anything else is unanswerable.
cat > "$TEST_DIR/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$1 $2" in
    "repo view") echo "t/t" ;;
    "issue view") case "$3" in 7) echo OPEN ;; 8) echo CLOSED ;; *) exit 1 ;; esac ;;
    *) exit 1 ;;
esac
GH
chmod +x "$TEST_DIR/bin/gh"
export PATH="$TEST_DIR/bin:$PATH"

pass=0; run=0
ok()  { echo "  ✓ $1"; pass=$((pass + 1)); run=$((run + 1)); }
bad() { echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; run=$((run + 1)); }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi; }
has()   { if grep -qF -- "$2" <<< "$3"; then ok "$1"; else bad "$1" "no [$2] in: $3"; fi; }
q() { sqlite3 "$WV_DB" "$1"; }
alive() { q "SELECT count(*) FROM nodes WHERE id='$1';"; }

"$WV" init >/dev/null 2>&1
OLD="datetime('now','-40 days')"
NEW="datetime('now','-10 days')"
q "BEGIN;
INSERT INTO nodes(id,text,status,metadata,created_at,updated_at) VALUES
 ('wv-live00','task(live): still open and cites wv-cited0 in its text','todo','{}',$OLD,$OLD),
 ('wv-plain0','task(plain): aged done, nothing keeps it','done','{}',$OLD,$OLD),
 ('wv-young0','task(young): done ten days ago','done','{}',$NEW,$NEW),
 ('wv-find00','task text without prefix','done','{\"node_kind\":\"finding\"}',$OLD,$OLD),
 ('wv-fpref0','finding(x): kept by its text prefix','done','{}',$OLD,$OLD),
 ('wv-memo00','memory text','done','{\"node_kind\":\"memory\"}',$OLD,$OLD),
 ('wv-epic00','epic(x): kept','done','{}',$OLD,$OLD),
 ('wv-plan00','plan text','done','{\"node_kind\":\"plan\"}',$OLD,$OLD),
 ('wv-decis0','decision(x): kept','done','{}',$OLD,$OLD),
 ('wv-pitf00','task(pitfall): unresolved pitfall','done','{\"pitfall\":\"never do x\"}',$OLD,$OLD),
 ('wv-edged0','task(edged): a live node points at it','done','{}',$OLD,$OLD),
 ('wv-cited0','task(cited): a live node names it in text','done','{}',$OLD,$OLD),
 ('wv-meta00','task(meta): a live node names it in metadata','done','{}',$OLD,$OLD),
 ('wv-chain0','task(chain): referenced only by another candidate','done','{}',$OLD,$OLD),
 ('wv-chain1','task(chain): the other candidate','done','{}',$OLD,$OLD),
 ('wv-ghopen','task(gh): issue 7 is open','done','{\"gh_issue\":7}',$OLD,$OLD),
 ('wv-ghshut','task(gh): issue 8 is closed','done','{\"gh_issue\":8}',$OLD,$OLD),
 ('wv-ghunkn','task(gh): issue 9 cannot be checked','done','{\"gh_issue\":9}',$OLD,$OLD);
UPDATE nodes SET metadata='{\"learning_overlap_noted\":\"wv-meta00\"}' WHERE id='wv-live00';
INSERT INTO edges(source,target,type) VALUES ('wv-live00','wv-edged0','blocks'),('wv-chain1','wv-chain0','relates_to');
COMMIT;" || { echo "could not plant the fixture"; exit 1; }
"$WV" sync >/dev/null 2>&1
total=$(q "SELECT count(*) FROM nodes;")

echo "a hook cannot prune"
out=$(WV_CALL_SOURCE=hook "$WV" prune --age=1h 2>&1); rc=$?
check "prune from a hook exits nonzero" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
has "...naming the rule" "does not run from a hook" "$out"
check "...and removed nothing" "$total" "$(q "SELECT count(*) FROM nodes;")"

echo "dry run with the default age"
out=$("$WV" prune --dry-run 2>&1); rc=$?
check "dry run exits 0" "0" "$rc"
has "the plain aged node is a candidate" "wv-plain0" "$out"
has "the closed-issue node is a candidate" "wv-ghshut" "$out"
has "the chain pair, referenced only by each other, are candidates" "wv-chain0" "$out"
check "the ten-day-old node is not (default age is 30 days)" "0" "$(grep -c wv-young0 <<< "$out")"
has "kept: finding or memory" "finding or memory: 3" "$out"
has "kept: epic, plan or decision" "epic, plan or decision: 3" "$out"
has "kept: unresolved pitfall" "unresolved pitfall: 1" "$out"
has "kept: referenced by a live node" "referenced by a live node: 3" "$out"
has "kept: open or unverified issue" "open or unverified GitHub issue: 2" "$out"
check "...and the dry run removed nothing" "$total" "$(q "SELECT count(*) FROM nodes;")"

echo "the prune"
out=$("$WV" prune 2>&1); rc=$?
check "prune exits 0" "0" "$rc"
has "it reports the count" "Pruned 4 nodes" "$out"
check "the plain aged node is gone" "0" "$(alive wv-plain0)"
check "the closed-issue node is gone" "0" "$(alive wv-ghshut)"
check "the chain pair are gone" "0" "$(q "SELECT count(*) FROM nodes WHERE id IN ('wv-chain0','wv-chain1');")"
check "each has a tombstone" "4" "$(q "SELECT count(*) FROM tombstones WHERE kind='node' AND id IN ('wv-plain0','wv-ghshut','wv-chain0','wv-chain1');")"
for id in wv-young0 wv-find00 wv-fpref0 wv-memo00 wv-epic00 wv-plan00 wv-decis0 wv-pitf00 wv-edged0 wv-cited0 wv-meta00 wv-ghopen wv-ghunkn wv-live00; do
    check "$id stays" "1" "$(alive "$id")"
done
check "the live node's edge stays" "1" "$(q "SELECT count(*) FROM edges WHERE target='wv-edged0';")"

echo "tombstone compaction"
# Three tombstones by hand: seq 3 (old and below the watermark), seq 7 (above the
# 90-day floor), seq 0 (pre-cutover, age unknown). The floor comes from a v2
# delta directory dated long ago whose highest seq is 5; its sidecar names our
# agent so the roster accounts for it.
q "INSERT OR REPLACE INTO tombstones(kind,id,lineage_seq,lineage_actor) VALUES
   ('node','wv-old003',3,'$WV_AGENT_ID'),('node','wv-new007',7,'$WV_AGENT_ID'),('node','wv-pre000',0,'');"
mkdir -p "$WEAVE_DIR/deltas/2025-01-01/v2"
printf '{"format":"weave.delta.v2","actor_id":"%s"}\n' "$WV_AGENT_ID" > "$WEAVE_DIR/deltas/2025-01-01/v2/000000000005-floor.json"
tomb_total=$(q "SELECT count(*) FROM tombstones;")
# The prune above wrote tombstones at the fixture's own lineage seqs, which wv
# sync stamped small, so they too sit below the planted floor: the expected
# count is every tombstone under the policy predicate, not the one hand row.
expect_n=$(q "SELECT count(*) FROM tombstones WHERE lineage_seq > 0 AND lineage_seq < 10 AND lineage_seq <= 5;")
above_floor=$(q "SELECT count(*) FROM tombstones WHERE lineage_seq > 5;")
out=$("$WV" prune --compact-tombstones --dry-run 2>&1); rc=$?
check "compaction is off by default" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
has "...naming the knob" "WV_TOMBSTONE_COMPACTION" "$out"
out=$(WV_TOMBSTONE_COMPACTION=1 "$WV" prune --compact-tombstones --dry-run 2>&1); rc=$?
check "with no roster: refuses" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
has "...because a writer is unaccounted" "does not account" "$out"
mkdir -p "$WEAVE_DIR/clones"
printf 'id %s\nconfirmed 2026-11-10\n' "$WV_AGENT_ID" > "$WEAVE_DIR/clones/here.roster"
out=$(WV_TOMBSTONE_COMPACTION=1 "$WV" prune --compact-tombstones --dry-run 2>&1); rc=$?
check "a roster without a watermark: refuses" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
has "...naming the clone" "unwatermarked here" "$out"
printf 'id %s\nconfirmed 2026-11-10\nwatermark 10\n' "$WV_AGENT_ID" > "$WEAVE_DIR/clones/here.roster"
out=$(WV_TOMBSTONE_COMPACTION=1 "$WV" prune --compact-tombstones --dry-run 2>&1); rc=$?
check "dry run exits 0" "0" "$rc"
has "...reporting the watermark and the floor" "lowest clone watermark 10; 90-day floor at lineage seq 5" "$out"
has "...and would compact every tombstone below both" "Would compact $expect_n tombstone" "$out"
check "...the hand-planted old one among them" "1" "$([ "$expect_n" -ge 1 ] && echo 1 || echo 0)"
check "...removing nothing" "$tomb_total" "$(q "SELECT count(*) FROM tombstones;")"
out=$(WV_TOMBSTONE_COMPACTION=1 "$WV" prune --compact-tombstones 2>&1); rc=$?
check "compaction exits 0" "0" "$rc"
has "...and reports it" "Compacted $expect_n tombstone" "$out"
check "the old tombstone below the watermark and the floor is gone" "0" "$(q "SELECT count(*) FROM tombstones WHERE id='wv-old003';")"
check "the tombstone above the floor stays" "1" "$(q "SELECT count(*) FROM tombstones WHERE id='wv-new007';")"
check "the seq-0 tombstone stays" "1" "$(q "SELECT count(*) FROM tombstones WHERE id='wv-pre000';")"
check "every tombstone above the floor stays" "$above_floor" "$(q "SELECT count(*) FROM tombstones WHERE lineage_seq > 5;")"
check "nothing below the floor and the watermark remains" "0" "$(q "SELECT count(*) FROM tombstones WHERE lineage_seq > 0 AND lineage_seq < 10 AND lineage_seq <= 5;")"
printf 'id %s\nconfirmed 2026-11-10\nwatermark 2\n' "$WV_AGENT_ID" > "$WEAVE_DIR/clones/here.roster"
q "INSERT INTO tombstones(kind,id,lineage_seq,lineage_actor) VALUES ('node','wv-old004',4,'$WV_AGENT_ID');"
out=$(WV_TOMBSTONE_COMPACTION=1 "$WV" prune --compact-tombstones 2>&1); rc=$?
check "a watermark below the tombstone keeps it" "1" "$(q "SELECT count(*) FROM tombstones WHERE id='wv-old004';")"
has "...and says there is nothing to compact" "No tombstone to compact" "$out"

echo "--- the cold tier: the archive holds what prune evicts (wv-9aba8b) ---"
ARCH="$WEAVE_DIR/archive"
q "INSERT INTO nodes(id,text,status,metadata,created_at,updated_at) VALUES
 ('wv-cold01','task(cold): done, with an edge to a live node','done','{}',$OLD,$OLD),
 ('wv-cold02','task(cold): done, already archived elsewhere','done','{}',$OLD,$OLD);
INSERT INTO edges(source,target,type,weight) VALUES ('wv-cold01','wv-live00','relates_to',1.0);"
mkdir -p "$ARCH"
db_row=$(sqlite3 -json "$WV_DB" "SELECT * FROM nodes WHERE id='wv-cold02';" | jq -c '.[0]')
printf '%s\n' "$db_row" > "$ARCH/2026-01-01.jsonl"
out=$("$WV" prune --age=30d 2>&1); rc=$?
check "prune removes the cold nodes" "0 0" "$(alive wv-cold01) $(alive wv-cold02)"
check "...the archive holds wv-cold01 with its edge to the live node" "wv-live00" \
    "$(cat "$ARCH"/*.jsonl | jq -r 'select(.id == "wv-cold01") | .edges[] | select(.source == "wv-cold01") | .target' | head -1)"
check "...and a row any archive file already holds is not appended again" "1" \
    "$(cat "$ARCH"/*.jsonl | jq -r 'select(.id == "wv-cold02") | .id' | grep -c .)"
out=$("$WV" unarchive wv-cold01 --with-edges 2>&1); rc=$?
check "unarchive --with-edges restores the node" "0 1" "$rc $(alive wv-cold01)"
check "...and its edge to the live node" "1" "$(q "SELECT count(*) FROM edges WHERE source='wv-cold01' AND target='wv-live00' AND type='relates_to';")"
check "...and clears both tombstones" "0" "$(q "SELECT count(*) FROM tombstones WHERE id IN ('wv-cold01','wv-cold01:wv-live00:relates_to');")"
q "INSERT INTO nodes(id,text,status,metadata,created_at,updated_at) VALUES ('wv-cold03','task(cold): the archive cannot be written','done','{}',$OLD,$OLD);"
# Read-only directory and files: today's file already exists, and a directory
# without write permission still lets an existing file be appended to.
chmod a-w "$ARCH"/*.jsonl; chmod 500 "$ARCH"
out=$("$WV" prune --age=30d 2>&1); rc=$?
chmod 700 "$ARCH"; chmod u+w "$ARCH"/*.jsonl
check "prune refuses when the archive cannot be written" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
check "...and evicts nothing: no tombstone without a cold-tier row" "1 0" "$(alive wv-cold03) $(q "SELECT count(*) FROM tombstones WHERE id='wv-cold03';")"
q "INSERT INTO nodes(id,text,status,metadata,created_at,updated_at) VALUES ('wv-c0de03','task(cold): pruned, then shown','done','{}',$OLD,$OLD);"
"$WV" prune --age=30d >/dev/null 2>&1
out=$("$WV" show wv-c0de03 2>&1); rc=$?
check "wv show of a pruned id still exits 1: the live graph does not hold it" "1" "$rc"
has "...names who removed it and that the archive holds it" "removed by $WV_AGENT_ID (pruned or deleted), held in the archive" "$out"
has "...and how to restore it" "wv unarchive wv-c0de03 --with-edges" "$out"
q "INSERT INTO tombstones(kind,id,lineage_seq,lineage_actor) VALUES ('node','wv-90e999',7,'other-replica');"
out=$("$WV" show wv-90e999 2>&1); rc=$?
has "wv show of a tombstoned id with no archive row names the replica and says the content is not here" \
    "removed by other-replica and its content is not in this graph's archive" "$out"
printf '%s\n' '{"id":"wv-dup001","text":"older"}' > "$ARCH/2026-01-02.jsonl"
printf '%s\n' '{"id":"wv-dup001","text":"newer"}' > "$ARCH/2026-01-03.jsonl"

echo "--- a torn archive row: read file by file, refused by name (wv-63bc5f) ---"
# An interrupted append: the file's final row is cut short with no newline, and
# the next file's first row is intact. cat across the two fused them.
printf '%s\n%s' '{"id":"wv-tear01","text":"intact"}' '{"id":"wv-dup001","text":"torn' > "$ARCH/2026-01-04.jsonl"
printf '%s\n' '{"id":"wv-tear02","text":"first row of the next file"}' > "$ARCH/2026-01-05.jsonl"
arch_sum() { cat "$ARCH"/*.jsonl | sha256sum; }
sum0=$(arch_sum)
out=$("$WV" prune --compact-archive --dry-run 2>&1); rc=$?
check "--compact-archive --dry-run refuses on a torn row" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
has "...naming file:line" "2026-01-04.jsonl:2" "$out"
check "...and never reports a count read from it" "0" "$(grep -c 'to 0 row' <<< "$out")"
has "...it says the row is a torn final row of wv-dup001" "interrupted append (a torn row) of wv-dup001" "$out"
has "...that the id has intact rows elsewhere" "wv-dup001 has 2 intact row(s) elsewhere" "$out"
has "...and how to drop it after a backup" "sed -i.bak '\$d' $ARCH/2026-01-04.jsonl" "$out"
BK0=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
out=$("$WV" prune --compact-archive --backup="$BK0/archive.tar.gz" 2>&1); rc=$?
check "--compact-archive refuses on a torn row and leaves the archive unchanged" "1 $sum0" \
    "$([ "$rc" -ne 0 ] && echo 1 || echo 0) $(arch_sum)"
rm -rf "$BK0"
out=$("$WV" unarchive wv-tear02 --dry-run 2>&1); rc=$?
check "unarchive refuses on a torn row" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
has "...naming file:line, not 'not found'" "2026-01-04.jsonl:2" "$out"
out=$("$WV" show wv-c0de03 2>&1); rc=$?
check "wv show of a pruned id with a torn archive still exits 1" "1" "$rc"
has "...and names the torn row" "2026-01-04.jsonl:2" "$out"
q "INSERT INTO nodes(id,text,status,metadata,created_at,updated_at) VALUES ('wv-cold04','task(cold): pruned past a torn archive','done','{}',$OLD,$OLD);"
out=$("$WV" prune --age=30d 2>&1); rc=$?
check "prune refuses on a torn archive and evicts nothing" "1 1 0" \
    "$([ "$rc" -ne 0 ] && echo 1 || echo 0) $(alive wv-cold04) $(q "SELECT count(*) FROM tombstones WHERE id='wv-cold04';")"
sed -i.bak '$d' "$ARCH/2026-01-04.jsonl" && rm "$ARCH/2026-01-04.jsonl.bak"
out=$("$WV" unarchive wv-tear02 --dry-run 2>&1); rc=$?
check "with the torn row dropped, the next file's first row reads whole" "0" "$rc"

echo "--- spliced fragments are not node rows (wv-da0640) ---"
# The three shapes found in a consumer's untracked archive: a key no node row
# has, an id that is a sentence, and no id at all. Each parses as an object.
SPL="$ARCH/2026-01-06.jsonl"
for frag in '{"id":"wv-sp1ce1","text":"t","updatatus":"done"}' '{"id":"wv-this is a sentence","text":"t"}' '{"text":"no id here"}'; do
    printf '%s\n' "$frag" > "$SPL"
    out=$("$WV" prune --compact-archive --dry-run 2>&1); rc=$?
    check "a spliced row refuses the archive read: ${frag:0:40}" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
    has "...naming file:line" "2026-01-06.jsonl:1" "$out"
done
has "...and saying what a node row needs" "not a node row" "$out"
rm -f "$SPL"
out=$("$WV" prune --compact-archive --dry-run 2>&1); rc=$?
check "with the fragment gone, the archive reads again" "0" "$rc"
# Every column of the live nodes table may appear in an archive row (SELECT *).
cols=$(q "SELECT json_group_array(name) FROM pragma_table_xinfo('nodes');")
allowed=$(sed -n "s/^WV_ARCHIVE_ROW_KEYS='\(.*\)'\$/\1/p" "$REPO_ROOT/scripts/cmd/wv-cmd-data.sh")
missing=$(jq -nc --argjson c "$cols" --argjson a "${allowed:-[]}" '$c - $a')
check "WV_ARCHIVE_ROW_KEYS covers every nodes column" "[]" "$missing"
# A last row that parses but has no newline: an append must not fuse onto it.
TODAY_ARCH="$ARCH/$(date +%Y-%m-%d).jsonl"
printf '%s' '{"id":"wv-nonl01","text":"no newline"}' >> "$TODAY_ARCH"
q "INSERT INTO nodes(id,text,status,metadata,created_at,updated_at) VALUES ('wv-c01d05','task(cold): pruned after a row without a newline','done','{}',$OLD,$OLD);"
out=$("$WV" prune --age=30d 2>&1); rc=$?
check "prune appends after a final row without a newline" "0 0" "$rc $(alive wv-c01d05)"
check "...and every line of that file parses alone, both ids present" "2" \
    "$(jq -rR 'fromjson | select(.id == "wv-nonl01" or .id == "wv-c01d05") | .id' "$TODAY_ARCH" | sort -u | grep -c .)"
q "INSERT INTO nodes(id,text,status,metadata,created_at,updated_at) VALUES ('wv-de1001','task(cold): deleted','todo','{}',$OLD,$OLD);"
printf '%s' '{"id":"wv-nonl02","text":"no newline"}' >> "$TODAY_ARCH"
# The status is not checked: this fixture's floor delta stops delete's re-dump
# of state.sql after the archive row is written; the row is what is tested.
"$WV" delete wv-de1001 --force --no-gh >/dev/null 2>&1
check "delete appends its row after a final row without a newline" "2" \
    "$(jq -rR 'fromjson | select(.id == "wv-nonl02" or .id == "wv-de1001") | .id' "$TODAY_ARCH" | sort -u | grep -c .)"

before_nodes=$(cat "$ARCH"/*.jsonl | jq -r .id | sort -u | grep -c .)
out=$("$WV" prune --compact-archive 2>&1); rc=$?
check "--compact-archive refuses without --backup" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
out=$("$WV" prune --compact-archive --backup="$TEST_DIR/inside.tar.gz" 2>&1); rc=$?
check "...and a backup inside the repository" "1 no" "$([ "$rc" -ne 0 ] && echo 1 || echo 0) $([ -e "$TEST_DIR/inside.tar.gz" ] && echo yes || echo no)"
BK=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
out=$("$WV" prune --compact-archive --backup="$BK/archive.tar.gz" 2>&1); rc=$?
check "--compact-archive keeps one row per node" "0 $before_nodes $before_nodes" \
    "$rc $(cat "$ARCH"/*.jsonl | grep -c .) $(cat "$ARCH"/*.jsonl | jq -r .id | sort -u | grep -c .)"
check "...the latest row wins" "newer" "$(cat "$ARCH"/*.jsonl | jq -r 'select(.id == "wv-dup001") | .text')"
check "...after a backup that reads back with every old file" "1" "$(tar -tzf "$BK/archive.tar.gz" | grep -c '2026-01-02.jsonl')"
rm -rf "$BK"

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
