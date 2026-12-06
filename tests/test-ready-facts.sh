#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# Ready eligibility as structured facts (wv-2927bb, queue step S1a).
#
# scripts/lib/wv-ready-facts.sh holds the predicates wv ready is built from, and
# wv_ready_facts_json reports, for every open node, whether it is ready and
# which predicate excluded it. This suite proves three things on a graph with
# one node per predicate:
#   - each node's facts name the predicate that excludes it, and the nodes the
#     facts call ready are exactly the nodes 'wv ready --json' lists;
#   - each exclusion has a check that fails when its predicate is disabled
#     (a mutated copy of the library), so no predicate is untested;
#   - reading facts and running ready leave the durable graph unchanged, as
#     wv hotzone diff compares it (derived indexes and file bytes may change).
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WV="$ROOT/scripts/wv"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
TMP=$(mktemp -d /tmp/wv-ready-facts-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

R="$TMP/repo"; mkdir -p "$R" "$TMP/cfg" "$TMP/touched"
git -C "$R" init -q . && git -C "$R" config user.email t@t && git -C "$R" config user.name t
w() { (cd "$R" && WEAVE_DIR="$R/.weave" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" \
       WV_TOUCHED_DIR="$TMP/touched" "$WV" "$@"); }
DB="$TMP/hot/brain.db"
w init >/dev/null 2>&1
AGENT="agent-self-h0001"

# One node per predicate, written through SQLite (a fixture, not a workflow).
# The finding carries promoted_at as every wv add finding does: without it the
# open-time migration stamps it on the first read (finding wv-b3e8bd).
sqlite3 "$DB" "
INSERT INTO nodes(id,text,status,metadata) VALUES
 ('wv-f00001','task: ready','todo','{\"node_kind\":\"task\"}'),
 ('wv-f00002','task: own claim','todo','{\"node_kind\":\"task\",\"claimed_by\":\"$AGENT\"}'),
 ('wv-f00003','task: active','active','{\"node_kind\":\"task\"}'),
 ('wv-f00004','finding: a finding','todo','{\"node_kind\":\"finding\",\"promoted_at\":\"2026-11-26T00:00:00Z\"}'),
 ('wv-f00005','task: blocked status','blocked','{\"node_kind\":\"task\"}'),
 ('wv-f00006','task: deferred','todo','{\"node_kind\":\"task\",\"deferred\":true}'),
 ('wv-f00007','task: edge blocked','todo','{\"node_kind\":\"task\"}'),
 ('wv-f00008','task: reserved','todo','{\"node_kind\":\"task\",\"e5_reserved\":true}'),
 ('wv-f00009','task: foreign claim','todo','{\"node_kind\":\"task\",\"claimed_by\":\"agent-other-h0002\"}'),
 ('wv-f0000a','task: done blocker','done','{\"node_kind\":\"task\"}'),
 ('wv-f0000b','task: done-blocked is ready','todo','{\"node_kind\":\"task\"}');
INSERT INTO edges(source,target,type) VALUES ('wv-f00001','wv-f00007','blocks'), ('wv-f0000a','wv-f0000b','blocks');"

# facts <lib-dir> -> {id: exclusions} for every open node, read via the library.
facts() {
  (cd "$R" && WV_DB="$DB" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" bash -c "
    source '$ROOT/scripts/lib/wv-config.sh' 2>/dev/null
    source '$ROOT/scripts/lib/wv-db-lineage.sh' 2>/dev/null
    source '$ROOT/scripts/lib/wv-db.sh' 2>/dev/null
    source '$1/wv-ready-facts.sh'
    wv_ready_facts_json '$AGENT'" | jq -c 'map({key: .id, value: .exclusions}) | from_entries')
}

# expectations: node -> the exclusion its predicate must produce ("" = ready)
EXPECT='{"wv-f00001":[],"wv-f00002":[],"wv-f00003":["not_todo"],"wv-f00004":["not_ready_kind"],
 "wv-f00005":["not_todo","blocking:status"],"wv-f00006":["blocking:deferral"],"wv-f00007":["blocking:edge"],
 "wv-f00008":["reserved"],"wv-f00009":["claimed_by_other"],"wv-f0000b":[]}'

# check <lib-dir> -> 0 when every expectation holds
check() {
  local got; got=$(facts "$1") || return 1
  jq -en --argjson g "$got" --argjson e "$EXPECT" '$e | to_entries | all(.value == $g[.key])' >/dev/null
}


echo "=== facts name the excluding predicate ==="
sqlite3 "$DB" ".backup $TMP/before.db"
got=$(facts "$ROOT/scripts/lib")
for id in $(jq -r 'keys[]' <<<"$EXPECT"); do
  want=$(jq -c --arg i "$id" '.[$i]' <<<"$EXPECT"); have=$(jq -c --arg i "$id" '.[$i]' <<<"$got")
  [ "$want" = "$have" ] && ok "$id: $(jq -r --arg i "$id" '.[$i] | if length == 0 then "ready" else join(", ") end' <<<"$EXPECT")" ||
    bad "$id facts" "want $want have $have"
done
[ "$(jq -r 'has("wv-f0000a")' <<<"$got")" = false ] && ok "done nodes carry no facts" || bad "done nodes carry no facts" "$got"

echo "=== facts and wv ready agree ==="
ready_ids=$(WV_AGENT_ID="$AGENT" w ready --json 2>/dev/null | jq -r '.[].id' | sort | tr '\n' ' ')
fact_ids=$(jq -r 'to_entries[] | select(.value == []) | .key' <<<"$got" | sort | tr '\n' ' ')
own=$(WV_AGENT_ID="$AGENT" w ready --json 2>/dev/null | jq -r '.[].id' | grep -c wv-f00002)
if [ "$own" = 1 ]; then
  [ "$ready_ids" = "$fact_ids" ] && ok "the ready set equals the facts' ready set ($fact_ids)" ||
    bad "the ready set equals the facts' ready set" "ready: $ready_ids facts: $fact_ids"
else
  # The CLI resolved a different session id than the facts call: compare
  # without the own-claim node, whose readiness depends on that id.
  r2=$(tr ' ' '\n' <<<"$ready_ids" | grep -v wv-f00002 | tr '\n' ' ')
  f2=$(tr ' ' '\n' <<<"$fact_ids" | grep -v wv-f00002 | tr '\n' ' ')
  [ "$r2" = "$f2" ] && ok "the ready set equals the facts' ready set (own-claim node aside: CLI session differs)" ||
    bad "the ready set equals the facts' ready set" "ready: $ready_ids facts: $fact_ids"
fi

echo "=== each exclusion fails its check when its predicate is disabled ==="
mutate() {  # mutate <name> <sed-expression>: a library copy with one predicate disabled
  local d="$TMP/mut-$1"; mkdir -p "$d"
  sed "$2" "$ROOT/scripts/lib/wv-ready-facts.sh" > "$d/wv-ready-facts.sh"; echo "$d"
}
for m in \
  "todo|/^wv_ready_pred_todo()/,/^}/s/status = 'todo'/status = status/" \
  "work_kind|/^wv_ready_pred_work_kind()/,/^}/s/NOT IN ('finding', 'memory')/NOT IN ('none')/" \
  "unblocked|/^wv_ready_pred_unblocked()/,/^}/s/IS NULL\"/IS NULL OR 1\"/" \
  "reserved|/^wv_ready_pred_reserved()/,/^}/s/IN (1, 'true')\"/IN ('never')\"/" \
  "claimed_by_other|/^wv_ready_pred_claimed_by_other()/,/^}/s/!= '%s')\"/!= '%s' AND 0)\"/"; do
  name="${m%%|*}"; expr="${m#*|}"
  d=$(mutate "$name" "$expr")
  if cmp -s "$d/wv-ready-facts.sh" "$ROOT/scripts/lib/wv-ready-facts.sh"; then
    bad "mutation $name applied" "the sed expression matched nothing"
  elif check "$d"; then
    bad "disabling $name is detected" "the checks still pass with the predicate disabled"
  else
    ok "disabling $name is detected"
  fi
done
check "$ROOT/scripts/lib" && ok "the unmutated library passes the same check" || bad "the unmutated library passes the same check"

echo "=== reading leaves the graph unchanged ==="
# Identity is the durable graph (WV_DURABLE_TABLES: nodes, edges, node_files,
# tombstones) as wv hotzone diff compares it: derived indexes such as the FTS
# shadow tables and the file bytes may change on a read.
w ready >/dev/null 2>&1; w ready --all --json >/dev/null 2>&1; facts "$ROOT/scripts/lib" >/dev/null
out=$(w hotzone diff "$TMP/before.db" "$DB" 2>&1); rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"identical:"* ]] && ok "the durable graph is unchanged after facts and ready" ||
  bad "the durable graph is unchanged after facts and ready" "$out"

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
