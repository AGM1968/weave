#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# The wv queue read command (wv-d8e957, queue step S2c of the work-order
# proposal).
#
# This suite proves, on scratch graphs only:
#   - the text view is bounded, every bucket prints its exact total, and a
#     hidden or truncated bucket prints the command that shows the rest;
#     --all lifts the bound and changes no disposition;
#   - --json-v2 validates against contracts/work-queue-v1.schema.json, and the
#     text view renders that document without recomputing it;
#   - --explain shows every fact and every derivation of one node, and refuses
#     an unknown or closed node with distinct exits;
#   - --subtree, --stream and --actor select without reordering or
#     reclassifying an item, leave wv ready byte-identical, and --stream counts
#     the nodes that declare no stream instead of returning an empty set;
#   - unknown and contradictory options are refused;
#   - the command writes nothing (graph identity, git HEAD and .weave/ are
#     unchanged) and calls nothing outside the machine;
#   - queue is an observation in the capability registry, and the S0 corpus
#     passes end to end through the CLI.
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
TMP=$(mktemp -d /tmp/wv-queue-cli-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

R="$TMP/repo"; mkdir -p "$R" "$TMP/cfg" "$TMP/touched" "$TMP/stub"
git -C "$R" init -q . && git -C "$R" config user.email t@t && git -C "$R" config user.name t
# Any network client the command reached would leave a mark here.
for tool in gh curl wget ssh; do
  printf '#!/bin/sh\necho "%s $*" >> "%s/external-calls"\nexit 1\n' "$tool" "$TMP" > "$TMP/stub/$tool"
  chmod +x "$TMP/stub/$tool"
done
w() { (cd "$R" && PATH="$TMP/stub:$PATH" WEAVE_DIR="$R/.weave" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" \
       WV_TOUCHED_DIR="$TMP/touched" WV_AGENT_ID="agent-me" "$WV" "$@"); }
w init >/dev/null 2>&1
DB="$TMP/hot/brain.db"
sqlite3 "$DB" ".backup $TMP/template.db"

# Twelve runnable tasks (more than the runnable bound of 10), one claimed by
# another agent, one blocked, one deferral-free reconcile (no criteria), and an
# epic with two implementers, one of which declares a stream.
sqlite3 "$DB" "
INSERT INTO nodes(id,text,status,metadata) VALUES
 ('wv-e00001','epic: the subtree root','todo','{\"node_kind\":\"epic\",\"done_criteria\":[\"c\"]}'),
 ('wv-e00002','task: child in stream','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"work_stream\":\"alpha\"}'),
 ('wv-e00003','task: child without stream','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"]}'),
 ('wv-c00001','task: claimed by the other agent','active','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"claimed_by\":\"agent-other\"}'),
 ('wv-b00001','task: blocked','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"]}'),
 ('wv-d00001','task: no criteria','todo','{\"node_kind\":\"task\"}'),
 ('wv-900001','task: closed','done','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"]}');
INSERT INTO edges(source,target,type) VALUES
 ('wv-e00002','wv-e00001','implements'), ('wv-e00003','wv-e00001','implements'),
 ('wv-e00003','wv-b00001','blocks');"
for i in 01 02 03 04 05 06 07 08 09 10 11 12; do
  sqlite3 "$DB" "INSERT INTO nodes(id,text,status,metadata) VALUES ('wv-a000$i','task: runnable $i','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"]}');"
done

identity() { WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" bash -c "for l in wv-config.sh wv-db.sh wv-graph-diff.sh; do source '$LIB/'\$l 2>/dev/null; done; wv_graph_identity '$1'"; }
# Each file through the sourced sha256sum function (GNU or BSD), not xargs's binary.
weave_state() {
    (cd "$R" && while IFS= read -r -d '' f; do sha256sum "$f" 2>/dev/null; done < <(find .weave -type f ! -name '*.log' -print0 | sort -z))
}
id0=$(identity "$DB"); head0=$(git -C "$R" rev-parse -q --verify HEAD || echo none); weave0=$(weave_state)
ready0=$(w ready --json 2>/dev/null)

echo "=== the registry ==="
jq -e '.commands[] | select(.operation == "queue") | .evidence_class == "observation" and .mutation_targets == []
       and .cache.invalidate == false' "$ROOT/contracts/command-capabilities.json" >/dev/null &&
  ok "queue is an observation with no mutation targets" || bad "queue is an observation with no mutation targets"

echo "=== --json-v2 ==="
doc=$(w queue --json-v2 2>"$TMP/err") && ok "--json-v2 exits 0" || bad "--json-v2 exits 0" "$(cat "$TMP/err")"
printf '%s' "$doc" > "$TMP/doc.json"
out=$(python3 -I - "$ROOT" "$TMP/doc.json" <<'PY' 2>&1
import json, sys
sys.path.insert(0, sys.argv[1] + "/scripts")
from weave_registry import apply_schema
schema = json.load(open(sys.argv[1] + "/contracts/work-queue-v1.schema.json"))
errors = []
apply_schema(json.load(open(sys.argv[2])), schema, schema, "", errors)
print("\n".join(errors)); sys.exit(1 if errors else 0)
PY
) && ok "the document validates against work-queue-v1" || bad "the document validates against work-queue-v1" "$out"
jq -e '.actor.id == "agent-me" and .actor.liveness_scope == "local" and (.items | all(has("probes")))
       and .selection == {subtree: null, stream: null, open_nodes: 18, selected: 18, stream_undeclared: null}' \
  <<<"$doc" >/dev/null && ok "actor, liveness scope, probes and the whole-graph selection are present" ||
  bad "actor, liveness scope, probes and selection" "$(jq -c '{actor, selection}' <<<"$doc")"
jq -e '[.items[] | select(.node_id == "wv-c00001")][0].disposition == "coordinate"' <<<"$doc" >/dev/null &&
  ok "another agent's claim is coordinate for this agent" || bad "another agent's claim is coordinate"

echo "=== the text view ==="
txt=$(w queue 2>"$TMP/err") && ok "the text view exits 0" || bad "the text view exits 0" "$(cat "$TMP/err")"
runnable=$(jq '.summary.runnable' <<<"$doc")
grep -qx -- "Runnable $runnable" <<<"$txt" && ok "the runnable bucket prints its exact total ($runnable)" ||
  bad "the runnable bucket prints its exact total" "$txt"
rows=$(grep -cE '^  [0-9]+ +wv-' <<<"$txt")
[ "$rows" = 10 ] && ok "the runnable bucket is bounded to 10 rows" || bad "the runnable bucket is bounded" "$rows rows"
grep -qx "  $((runnable - 10)) more: wv queue --all" <<<"$txt" && ok "a truncated bucket names the command that shows the rest" ||
  bad "a truncated bucket names its expansion" "$txt"
for d in blocked container deferred; do
  n=$(jq ".summary.$d" <<<"$doc")
  grep -qx -- "${d^} $n: wv queue --include=$d" <<<"$txt" && ok "the hidden $d bucket prints its total and its --include" ||
    bad "the hidden $d bucket prints its total and its --include" "$txt"
done
order_json=$(jq -r '[.items[] | select(.disposition == "runnable") | .node_id][0:10] | join(" ")' <<<"$doc")
order_txt=$(grep -E '^  [0-9]+ +wv-' <<<"$txt" | awk '{print $2}' | xargs)
[ "$order_json" = "$order_txt" ] && ok "the text view shows the document's order, recomputing nothing" ||
  bad "the text view shows the document's order" "json: $order_json | text: $order_txt"
all=$(w queue --all 2>&1)
[ "$(grep -cE '^  [0-9]+ +wv-' <<<"$all")" = "$runnable" ] && ! grep -q 'more: wv queue' <<<"$all" &&
  ok "--all shows every runnable row" || bad "--all shows every runnable row" "$all"
for d in blocked container deferred; do
  grep -qx -- "${d^} $(jq ".summary.$d" <<<"$doc")" <<<"$all" || bad "--all shows the $d bucket" "$all"
done
[ "$(w queue --json-v2 | jq -c .summary)" = "$(jq -c .summary <<<"$doc")" ] &&
  ok "--all changes no disposition (the document is the same)" || bad "--all changes no disposition"
inc=$(w queue --include=blocked 2>&1)
grep -q '^  -   wv-b00001' <<<"$inc" && ok "--include=blocked lists the blocked node" || bad "--include=blocked lists it" "$inc"

echo "=== --explain ==="
ex=$(w queue --explain=wv-a00001 2>&1) && ok "--explain exits 0 for open work" || bad "--explain exits 0" "$ex"
missing=""
for k in $(jq -r '[.nodes[] | select(.id == "wv-a00001")][0].facts | keys[]' < <(cd "$R" && WV_DB="$DB" WV_HOT_ZONE="$TMP/hot" WEAVE_DIR="$R/.weave" WV_CONFIG_DIR="$TMP/cfg" bash -c "
    for l in wv-config.sh wv-resolve-runtime.sh wv-db-lineage.sh wv-db.sh wv-validate.sh wv-graph-diff.sh wv-work-order-policy.sh wv-ready-facts.sh; do source '$LIB/'\$l 2>/dev/null; done
    wv_queue_facts_json agent-me")); do
  grep -q -- "^  $k: " <<<"$ex" || missing="$missing $k"
done
[ -z "$missing" ] && ok "--explain prints every fact" || bad "--explain prints every fact" "missing:$missing"
missing=""
for c in $(jq -r '[.items[] | select(.node_id == "wv-a00001")][0].reasons[].code' <<<"$doc"); do
  grep -q -- "^  $c \[" <<<"$ex" || missing="$missing $c"
done
[ -z "$missing" ] && ok "--explain prints every derivation" || bad "--explain prints every derivation" "missing:$missing"
grep -q '^  order.explicit_priority: ' <<<"$ex" && ok "--explain prints the order fields" || bad "--explain prints the order fields" "$ex"
w queue --explain=wv-ffffff >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok "--explain refuses an unknown node (exit 2)" || bad "--explain refuses an unknown node" "exit $rc"
w queue --explain=wv-900001 >/dev/null 2>&1; rc=$?
[ "$rc" = 1 ] && ok "--explain refuses a closed node (exit 1), told apart from unknown" || bad "--explain refuses a closed node" "exit $rc"

echo "=== selection ==="
sub=$(w queue --json-v2 --subtree=wv-e00001 2>&1)
[ "$(jq -c '[.items[].node_id] | sort' <<<"$sub")" = '["wv-e00001","wv-e00002","wv-e00003"]' ] &&
  ok "--subtree keeps the node and its implementers" || bad "--subtree keeps the node and its implementers" "$sub"
same_items() {  # every selected item equals its whole-queue item
  jq -e --slurpfile whole "$TMP/doc.json" \
    '($whole[0].items | map({key: .node_id, value: .}) | from_entries) as $w | all(.items[]; . == $w[.node_id])' <<<"$1" >/dev/null
}
same_items "$sub" && ok "a subtree item is the whole queue's item, unreordered and unreclassified" || bad "subtree items are unchanged"
[ "$(jq -r '.queue_identity.options_identity' <<<"$sub")" != "$(jq -r '.queue_identity.options_identity' <<<"$doc")" ] &&
  ok "the selection is bound into the options identity" || bad "the selection is bound into the options identity"
st=$(w queue --json-v2 --stream=alpha 2>&1)
[ "$(jq -c '[.items[].node_id]' <<<"$st")" = '["wv-e00002"]' ] && same_items "$st" &&
  ok "--stream keeps the nodes declaring that work_stream" || bad "--stream keeps the declaring nodes" "$st"
[ "$(jq '.selection.stream_undeclared' <<<"$st")" = 17 ] && ok "--stream counts the open nodes that declare no stream" ||
  bad "--stream counts the undeclared nodes" "$(jq -c .selection <<<"$st")"
none=$(w queue --stream=nosuch 2>&1)
grep -q 'Stream: nosuch, 0 selected; 17 open node(s) declare no work_stream' <<<"$none" &&
  ok "an unmatched stream says how many nodes declare none, never a bare empty queue" || bad "an unmatched stream is told apart" "$none"
both=$(w queue --json-v2 --subtree=wv-e00001 --stream=alpha 2>&1)
[ "$(jq -c '[[.items[].node_id], .selection.stream_undeclared]' <<<"$both")" = '[["wv-e00002"],2]' ] &&
  ok "--subtree and --stream compose; the undeclared count is the subtree's" || bad "subtree and stream compose" "$both"
other=$(w queue --json-v2 --actor=agent-other 2>&1)
[ "$(jq -r '[.items[] | select(.node_id == "wv-c00001")][0].disposition' <<<"$other")" = runnable ] &&
  [ "$(jq -r '.actor.id' <<<"$other")" = agent-other ] &&
  ok "--actor judges claims for that actor: its own claim is runnable for it" || bad "--actor judges claims for that actor" "$other"
[ "$(w ready --json 2>/dev/null)" = "$ready0" ] && ok "wv ready is byte-identical after every selection" || bad "wv ready is unchanged"
ready_sub=$(w ready --json --subtree=wv-e00001 2>/dev/null | jq -c '[.[].id] | sort')
[ "$ready_sub" = '["wv-e00001","wv-e00002","wv-e00003"]' ] && ok "wv ready --subtree reads the shared subtree walk" ||
  bad "wv ready --subtree reads the shared subtree walk" "$ready_sub"

echo "=== refusals ==="
refused() {  # refused <label> <args...>: exit 1 and a message on stderr, nothing on stdout
  local label="$1"; shift
  local o e rc
  o=$(w queue "$@" 2>"$TMP/err"); rc=$?; e=$(cat "$TMP/err")
  [ "$rc" != 0 ] && [ -z "$o" ] && [ -n "$e" ] && ok "$label" || bad "$label" "exit $rc stdout=$o stderr=$e"
}
refused "an unknown option is refused" --bogus
refused "a positional argument is refused" wv-a00001
refused "an empty --stream is refused" --stream=
refused "an empty --subtree is refused" --subtree=
refused "an unknown --include disposition is refused" --include=bogus
refused "--all with --json-v2 is refused, not ignored" --json-v2 --all
refused "--include with --json-v2 is refused, not ignored" --json-v2 --include=blocked
refused "--explain with --json-v2 is refused" --json-v2 --explain=wv-a00001
w queue --subtree=wv-ffffff >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok "an unknown subtree node is refused (exit 2), never an empty selection" || bad "an unknown subtree node is refused" "exit $rc"
grep -q "^Error: unknown argument '--bogus' for wv queue" < <(w queue --bogus 2>&1) &&
  ok "the refusal goes through _wv_reject_arg" || bad "the refusal goes through _wv_reject_arg"
grep -q '^Usage: wv queue ' <<<"$(w queue --help 2>&1)" && ok "wv queue --help prints its usage" || bad "wv queue --help prints its usage"
grep -q '^  queue ' <<<"$(w help 2>&1)" && ok "wv help lists queue" || bad "wv help lists queue"

echo "=== the command writes nothing ==="
[ "$(identity "$DB")" = "$id0" ] && ok "the graph identity is unchanged after every call" || bad "the graph identity is unchanged"
[ "$(git -C "$R" rev-parse -q --verify HEAD || echo none)" = "$head0" ] && ok "no commit was made" || bad "no commit was made"
[ "$(weave_state)" = "$weave0" ] && ok ".weave/ is unchanged" || bad ".weave/ is unchanged" "$(diff <(echo "$weave0") <(weave_state))"
[ ! -s "$TMP/external-calls" ] && ok "no network client was called" || bad "no network client was called" "$(cat "$TMP/external-calls")"

echo "=== the S0 corpus through the CLI ==="
C="$TMP/corpus"; mkdir -p "$C/repo" "$C/hot" "$C/cfg"
git -C "$C/repo" init -q . && git -C "$C/repo" config user.email t@t && git -C "$C/repo" config user.name t
(cd "$C/repo" && WEAVE_DIR="$C/repo/.weave" WV_HOT_ZONE="$C/hot" WV_CONFIG_DIR="$C/cfg" "$WV" init >/dev/null 2>&1)
out=$(python3 -I "$RUNNER" --template "$TMP/template.db" --lib-dir "$LIB" --cli "$WV" \
      --cli-repo "$C/repo" --cli-hot "$C/hot" --cli-config "$C/cfg" "$CORPUS" 2>&1)
rc=$?
summary=$(grep '^queue through the CLI' <<<"$out")
[ "$rc" = 0 ] && [ "$NFX" -gt 0 ] && grep -qF -- "$NFX fixtures at parity, 15 label-judged" <<<"$summary" &&
  ok "the corpus passes through the CLI: $summary" || bad "the corpus passes through the CLI" "$out"

echo ""
echo "Results: $pass/$run passed"
[ "$pass" = "$run" ]
