#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# Queue facts and the proposal-table diagnostics (wv-a40b5a, queue step S1b).
#
# wv_queue_facts_json (scripts/lib/wv-ready-facts.sh) emits one facts document
# per graph. This suite proves, on scratch graphs only:
#   - the document validates against contracts/queue-facts-v1.schema.json, and
#     the schema refuses what the contract forbids (a zero standing in for an
#     unknown cost, an unknown code);
#   - every owner-reviewed S0 fixture gets exactly its labelled codes, and each
#     code has a check that fails when the code is disabled in a library copy;
#   - an unobserved test cost is unknown, never 0s, and a measured 0 stays 0;
#   - facts do not come from node text: rewriting every text changes only the
#     one advisory text heuristic;
#   - commit trailers are counted from every Weave-ID line of a commit;
#   - reading facts and observations leaves the durable graph unchanged.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WV="$ROOT/scripts/wv"
RUNNER="$ROOT/tests/lib/queue-facts-corpus.py"
CORPUS="$ROOT/tests/fixtures/queue-corpus"
# The fixture count is the directory's, never a pinned number (wv-0829fa); none is a failure.
FIXTURES=("$CORPUS"/*.json); NFX=${#FIXTURES[@]}; [ -e "${FIXTURES[0]}" ] || NFX=0
LIB="$ROOT/scripts/lib"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
TMP=$(mktemp -d /tmp/wv-queue-facts-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

R="$TMP/repo"; mkdir -p "$R" "$TMP/cfg" "$TMP/touched"
git -C "$R" init -q . && git -C "$R" config user.email t@t && git -C "$R" config user.name t
w() { (cd "$R" && WEAVE_DIR="$R/.weave" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" \
       WV_TOUCHED_DIR="$TMP/touched" "$WV" "$@"); }
w init >/dev/null 2>&1
DB="$TMP/hot/brain.db"
# The empty initialized graph every fixture is loaded into (a copy per fixture).
sqlite3 "$DB" ".backup $TMP/template.db"
runner() { python3 -I "$RUNNER" --template "$TMP/template.db" "$@"; }

# lib <dir> <function> <args...>: call one library function against $DB.
lib() {
  local dir="$1"; shift
  (cd "$R" && WV_DB="$DB" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" WV_AGENT_ID="agent-q" bash -c "
    for l in wv-config.sh wv-resolve-runtime.sh wv-db-lineage.sh wv-db.sh wv-validate.sh wv-work-order-policy.sh; do
      source '$ROOT/scripts/lib/'\$l 2>/dev/null; done
    source '$dir/wv-ready-facts.sh'
    \"\$@\"" facts "$@")
}

echo "=== the S0 corpus ==="
out=$(runner --lib-dir "$LIB" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$NFX" -gt 0 ] && [[ "$out" == *"$NFX fixtures judged, 28 codes, 0 problem(s)"* ]] &&
  ok "every fixture's labelled codes, fields and schema hold; every code has a fixture" ||
  bad "every fixture's labelled codes, fields and schema hold" "$out"
out=$(python3 -I "$ROOT/tests/lib/queue-corpus-check.py" --require-reviewed 2>&1); rc=$?
[ "$rc" = 0 ] && ok "the judged corpus is the owner-reviewed one" || bad "the judged corpus is the owner-reviewed one" "$out"

echo "=== each code fails its check when disabled ==="
# For every code in the schema vocabulary, a library copy whose reason
# constructor drops that code must fail the first fixture that expects it. The
# mutation is in reason() itself, so it reaches a code however its line names
# it: a literal, or one the contract supplies (declared_hints blocks, wv-df53b7).
codes=$(jq -r '."$defs".reason.properties.code.enum[]' "$ROOT/contracts/queue-facts-v1.schema.json")
for code in $codes; do
  fx=$(cd "$CORPUS" && for f in *.json; do
         jq -e --arg c "$code" '[.expected[] | (.reasons // []) + (.caveats // []) | .[]] | index($c)' "$f" >/dev/null && { echo "$f"; break; }
       done)
  d="$TMP/mut-$code"; mkdir -p "$d"
  sed "s/^def reason(\$code; \$ev): \(.*\);\$/def reason(\$code; \$ev): if \$code == \"$code\" then empty else \1 end;/" \
    "$LIB/wv-ready-facts.sh" > "$d/wv-ready-facts.sh"
  if [ -z "$fx" ]; then
    bad "disabling $code is detected" "no fixture expects $code"
  elif cmp -s "$d/wv-ready-facts.sh" "$LIB/wv-ready-facts.sh"; then
    bad "disabling $code is detected" "the mutation matched no reason constructor"
  elif out=$(runner --lib-dir "$d" --fixture "$fx" 2>&1); then
    bad "disabling $code is detected" "$fx still passes"
  elif [[ "$out" == *"misses $code"* ]]; then
    ok "disabling $code is detected ($fx)"
  else
    bad "disabling $code is detected" "$out"
  fi
done

echo "=== S1c rules fail their check when weakened (wv-202a30) ==="
# m <name> <fixture> <expected-error> <sed-expression>: weaken one rule in a copy.
m() {
  local d="$TMP/rule-$1"; mkdir -p "$d"
  sed "$4" "$LIB/wv-ready-facts.sh" > "$d/wv-ready-facts.sh"
  if cmp -s "$d/wv-ready-facts.sh" "$LIB/wv-ready-facts.sh"; then bad "$1" "the mutation matched nothing"
  elif out=$(runner --lib-dir "$d" --fixture "$2" 2>&1); then bad "$1" "$2 still passes"
  elif [[ "$out" == *"$3"* ]]; then ok "$1"
  else bad "$1" "$out"; fi
}
m "an overlap pair already joined by an edge raises nothing" 22-overlap-joined-pairs.json \
  "emits overlap_candidate" 's/select((\$joined\[\$pr\[0\]\] | index(\$pr\[1\])) == null)/select(true)/'
m "plans ordered by a blocks edge do not compete" 23-ordered-plans.json \
  "emits competing_open_plans" 's/groups(.value; \$links) >= 2/groups(.value; {}) >= 2/'
m "a decision under competing plans carries the code" 13-competing-plans.json \
  "wv-0d004 misses competing_open_plans" 's/(\$r.kind == "plan" or \$r.kind == "decision")/($r.kind == "plan")/'

echo "=== unknown cost is unknown, never 0s ==="
jq '.observations |= del(.test_cost)' "$CORPUS/12-suite-cost.json" > "$TMP/unobserved.json"
doc=$(runner --lib-dir "$LIB" --emit "$TMP/unobserved.json" 2>&1)
[ "$(jq -c '[.nodes[].facts.test_cost] | unique' <<<"$doc")" = '[{"state":"unknown"}]' ] &&
  [ "$(jq -r '.observed.test_cost' <<<"$doc")" = false ] &&
  ok "an unobserved cost is {state: unknown} and the document says it was not observed" ||
  bad "an unobserved cost is unknown" "$doc"
doc=$(runner --lib-dir "$LIB" --emit "$CORPUS/12-suite-cost.json" 2>&1)
[ "$(jq -c '.nodes[] | select(.id=="wv-0c001") | .facts.test_cost' <<<"$doc")" = '{"state":"measured","seconds":0}' ] &&
  ok "a measured zero stays a measured zero" || bad "a measured zero stays a measured zero" "$doc"
[ "$(jq -c '[.nodes[].facts.commit_trailers] | unique' <<<"$doc")" = '[null]' ] &&
  ok "unobserved commit trailers are null, not 0" || bad "unobserved commit trailers are null, not 0" "$doc"

echo "=== the schema refuses what the contract forbids ==="
jq '.nodes[0].facts.test_cost = {"state":"unknown","seconds":0}' <<<"$doc" > "$TMP/zero.json"
python3 -I "$RUNNER" --validate "$TMP/zero.json" >/dev/null 2>&1 &&
  bad "an unknown cost carrying 0 seconds is refused" || ok "an unknown cost carrying 0 seconds is refused"
jq '.nodes[0].reasons += [{"code":"made_up","confidence":"high","source":"x","evidence":{}}]' <<<"$doc" > "$TMP/code.json"
python3 -I "$RUNNER" --validate "$TMP/code.json" >/dev/null 2>&1 &&
  bad "a code outside the vocabulary is refused" || ok "a code outside the vocabulary is refused"
jq '.nodes[0].facts.disposition = "runnable"' <<<"$doc" > "$TMP/axis.json"
python3 -I "$RUNNER" --validate "$TMP/axis.json" >/dev/null 2>&1 &&
  bad "a disposition in the facts is refused (S2 owns it)" || ok "a disposition in the facts is refused (S2 owns it)"

echo "=== facts do not come from node text ==="
# Rewrite every node's text in every fixture: only the advisory text heuristic
# may change; every other fact and code must stay identical.
same=0; total=0
for f in "$CORPUS"/*.json; do
  total=$((total+1))
  jq '.graph.nodes[].text = "task(blocked): rewritten text"' "$f" > "$TMP/text.json"
  strip='del(.nodes[].reasons[] | select(.code == "text_says_blocked_without_edge"))'
  a=$(runner --lib-dir "$LIB" --emit "$f" 2>/dev/null | jq -S "$strip")
  b=$(runner --lib-dir "$LIB" --emit "$TMP/text.json" 2>/dev/null | jq -S "$strip")
  [ -n "$a" ] && [ "$a" = "$b" ] && same=$((same+1))
done
[ "$same" = "$total" ] && ok "rewriting every node text changes no fact in $total fixtures" ||
  bad "rewriting every node text changes no fact" "$same of $total fixtures unchanged"

echo "=== observations ==="
git -C "$R" commit -q --allow-empty -m "one" -m "Weave-ID: wv-aaa111
Weave-ID: wv-bbb222"
git -C "$R" commit -q --allow-empty -m "two" -m "Weave-ID: wv-aaa111"
obs=$(lib "$LIB" wv_queue_observations_json 2>&1)
[ "$(jq -c '.commit_trailers' <<<"$obs")" = '{"wv-aaa111":2,"wv-bbb222":1}' ] &&
  ok "every Weave-ID line of a commit is counted" || bad "every Weave-ID line of a commit is counted" "$obs"
[ "$(jq -r '.actor.session' <<<"$obs")" = agent-q ] && [ "$(jq 'has("live_local_actors")' <<<"$obs")" = false ] &&
  ok "the actor is resolved identity; liveness is left unobserved" || bad "the actor is resolved identity" "$obs"
E="$TMP/empty"; mkdir -p "$E"; git -C "$E" init -q .
obs=$( (cd "$E" && WV_DB="$DB" WV_AGENT_ID=agent-q bash -c "
  for l in wv-config.sh wv-resolve-runtime.sh wv-db-lineage.sh wv-db.sh wv-validate.sh wv-ready-facts.sh; do
    source '$ROOT/scripts/lib/'\$l 2>/dev/null; done
  wv_queue_observations_json") 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(jq -c '.commit_trailers' <<<"$obs")" = '{}' ] &&
  ok "a repository with no commit has no trailers, not an error" || bad "a repository with no commit has no trailers" "$obs"

echo "=== reading leaves the graph unchanged ==="
sqlite3 "$DB" "
INSERT INTO nodes(id,text,status,metadata) VALUES
 ('wv-e00001','task(blocked): parked','todo','{\"node_kind\":\"task\",\"deferred\":true,\"claimed_by\":\"agent-z\"}'),
 ('wv-e00002','task: blocker','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"superseded_by\":\"wv-e00003\"}'),
 ('wv-e00003','epic: parent','todo','{\"node_kind\":\"epic\",\"priority\":0,\"risk_level\":\"severe\"}');
INSERT INTO edges(source,target,type) VALUES ('wv-e00002','wv-e00001','blocks'), ('wv-e00002','wv-e00003','implements');
INSERT INTO node_files(node_id,path) VALUES ('wv-e00002','core/a.src');"
sqlite3 "$DB" ".backup $TMP/before.db"
doc=$(lib "$LIB" wv_queue_facts_json agent-q 2>&1); obs=$(lib "$LIB" wv_queue_observations_json 2>&1)
lib "$LIB" wv_queue_facts_json agent-q "$obs" > "$TMP/live.json" 2>&1
out=$(w hotzone diff "$TMP/before.db" "$DB" 2>&1); rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"identical:"* ]] && ok "the durable graph is unchanged after facts and observations" ||
  bad "the durable graph is unchanged after facts and observations" "$out"
python3 -I "$RUNNER" --validate "$TMP/live.json" >/dev/null 2>&1 && ok "the document from wv_queue_observations_json validates" ||
  bad "the document from wv_queue_observations_json validates" "$(head -c 300 "$TMP/live.json")"
lib "$LIB" wv_queue_facts_json agent-q 'not json' >/dev/null 2>&1 &&
  bad "observations that are not a JSON object are refused" || ok "observations that are not a JSON object are refused"

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
