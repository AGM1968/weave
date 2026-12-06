#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# Queue classification (wv-eae56f, queue step S2a of the work-order proposal).
#
# wv_queue_classify_json (scripts/lib/wv-ready-facts.sh) reads one facts
# document and gives every node a disposition, a work class and a leverage.
# This suite proves, on scratch graphs only:
#   - every labelled open node of the owner-reviewed S0 corpus gets exactly its
#     three axes, lists its reasons and caveats as the label does, and every
#     axis value is named by a reason's applies_to;
#   - each precedence rule, and each rule's place in the order, fails its
#     fixture when weakened, and no advisory code may decide a disposition;
#   - rewriting every node text changes no axis;
#   - the classification validates against
#     contracts/queue-classification-v1.schema.json, which refuses what the
#     contract forbids, and a document that is not a facts document is refused;
#   - classifying leaves the durable graph unchanged.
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
TMP=$(mktemp -d /tmp/wv-queue-classify-XXXXXX)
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

echo "=== the S0 corpus ==="
out=$(runner --lib-dir "$LIB" --classify 2>&1); rc="$?"
[ "$rc" = 0 ] && [ "$NFX" -gt 0 ] && [[ "$out" == *"facts and classification: $NFX fixtures judged"*"0 problem(s)"* ]] &&
  ok "every labelled node gets its three axes, reasons, caveats and an origin per axis" ||
  bad "every labelled node gets its three axes, reasons, caveats and an origin per axis" "$out"
out=$(python3 -I "$ROOT/tests/lib/queue-corpus-check.py" --require-reviewed 2>&1); rc="$?"
[ "$rc" = 0 ] && ok "the judged corpus is the owner-reviewed one" || bad "the judged corpus is the owner-reviewed one" "$out"

# m <name> <fixture> <expected-error> <sed-expression>: weaken the classifier in
# a library copy; the named fixture must then fail with the expected error.
m() {
  local d="$TMP/m$run"; mkdir -p "$d"
  sed "$4" "$LIB/wv-ready-facts.sh" > "$d/wv-ready-facts.sh"
  if cmp -s "$d/wv-ready-facts.sh" "$LIB/wv-ready-facts.sh"; then bad "$1" "the mutation matched nothing"
  elif out=$(runner --lib-dir "$d" --classify --fixture "$2" 2>&1); then bad "$1" "$2 still passes"
  elif [[ "$out" == *"$3"* ]]; then ok "$1"
  else bad "$1" "$out"; fi
}

# p <name> <fixture> <expected-error|PASS> <jq-program>: run the classifier
# with a policy copy the jq program rewrote (the precedence lives in the
# work-order policy contract, wv-56cb66). With PASS the fixture must still
# pass: a guard held. Otherwise it must fail with the expected error.
p() {
  local d="$TMP/p$run"; mkdir -p "$d"
  cp "$LIB/wv-ready-facts.sh" "$d/"
  local mutated
  mutated=$(bash -c "source '$LIB/wv-work-order-policy.sh'; printf '%s' \"\$WV_WORK_ORDER_POLICY_JSON\"" | jq -c "$4") ||
    { bad "$1" "the jq program failed"; return; }
  { cat "$LIB/wv-work-order-policy.sh"; printf "WV_WORK_ORDER_POLICY_JSON='%s'\n" "$mutated"; } > "$d/wv-work-order-policy.sh"
  if [ "$mutated" = "$(bash -c "source '$LIB/wv-work-order-policy.sh'; printf '%s' \"\$WV_WORK_ORDER_POLICY_JSON\"")" ]; then
    bad "$1" "the mutation changed nothing"
  elif out=$(runner --lib-dir "$d" --classify --fixture "$2" 2>&1); then
    [ "$3" = PASS ] && ok "$1" || bad "$1" "$2 still passes"
  elif [ "$3" != PASS ] && [[ "$out" == *"$3"* ]]; then ok "$1"
  else bad "$1" "$out"; fi
}

echo "=== each precedence rule fails its fixture when removed ==="
# rule <code> <fixture> <node> <disposition>: delete the rule from the policy.
rule() {
  p "the $1 rule decides $3 ($4)" "$2" "$3 disposition is" "del(.precedence[] | select(.code == \"$1\"))"
}
rule invalid_metadata_shape 18-invalid-metadata-shape.json wv-12001 reconcile
rule missing_done_criteria 05-missing-criteria.json wv-05002 reconcile
rule competing_open_plans 13-competing-plans.json wv-0d005 reconcile
rule formal_blocker 07-text-blocked-no-edge.json wv-07002 blocked
rule active_deferral 15-deferred-implementation-landed.json wv-0f001 deferred
rule reserved_slot 11-reserved-slots.json wv-0b001 blocked
rule kind_not_ready_work 17-overlap-clusters.json wv-11002 deferred
rule claimed_by_other 02-claims-remote-unknown.json wv-02001 coordinate
rule claimed_by_own_earlier_session 01-claims-local.json wv-01004 coordinate
rule container_has_open_children 03-p0-epic-unlinked-leaf.json wv-03001 container
p "the claimed_by_self rule lists the own claim as the reason" 01-claims-local.json \
  "wv-01001 does not list claimed_by_self under reasons" 'del(.precedence[] | select(.code == "claimed_by_self"))'
p "competing plans make only a plan reconcile, not a decision" 13-competing-plans.json \
  "wv-0d004 disposition is reconcile" '(.precedence[] | select(.code == "competing_open_plans")) |= del(.kind)'
p "liveness is listed beside the claim it qualifies" 02-claims-remote-unknown.json \
  "wv-02001 lists claimed_by_other_liveness_unknown under caveats" '.companions = {}'

echo "=== each rule keeps its place in the order ==="
# move <code> <after>: the jq program that moves one rule to just after another.
move() { printf '.precedence |= (map(select(.code != "%s")) as $r | ($r | map(.code) | index("%s")) as $i | $r[:$i+1] + map(select(.code == "%s")) + $r[$i+1:])' "$1" "$2" "$1"; }
# The deferral decides a deferred node that is also claimed (owner ruling Q8).
p "a deferral outranks a claim" 15-deferred-implementation-landed.json "wv-0f001 disposition is coordinate" \
  "$(move active_deferral container_has_open_children)"
# A claimed epic is coordinated, not offered as a container.
p "a claim outranks the container role" 16-epic-stale-claim.json "wv-10001 disposition is container" \
  "$(move claimed_by_other container_has_open_children)"
# No fixture is both structurally untrustworthy and blocked or deferred; the
# live graph below holds that case (wv-e00001).

echo "=== no advisory code may decide a disposition ==="
# first <code>: the jq program that makes the code the first precedence rule.
first() { printf '.precedence = [{"disposition": "reconcile", "code": "%s"}] + .precedence' "$1"; }
for pair in text_says_blocked_without_edge:07-text-blocked-no-edge.json:low \
            overlap_candidate:14-overlapping-measurements.json:low \
            suspicious_criteria_cardinality:08-criteria-cardinality.json:medium \
            missing_semantic_edge:19-missing-semantic-edge.json:medium \
            high_risk_orphan:04-high-risk-orphan.json:high \
            unmapped_test_cost:12-suite-cost.json:high \
            superseded_open:22-overlap-joined-pairs.json:high \
            implementation_commits_exist:15-deferred-implementation-landed.json:high; do
  IFS=: read -r code fx conf <<<"$pair"
  # A rule naming an advisory code is ignored.
  p "$code as the first rule decides nothing" "$fx" PASS "$(first "$code")"
  unlisted="$(first "$code") | .advisory_codes -= [\"$code\"]"
  if [ "$conf" = high ]; then
    # Without the advisory listing a high-confidence code would decide: the listing is the guard.
    p "$code would decide if it were not listed advisory" "$fx" "disposition is reconcile" "$unlisted"
  else
    # A $conf-confidence code cannot decide even unlisted: the confidence guard holds,
    p "$code ($conf) cannot decide even when not listed advisory" "$fx" PASS "$unlisted"
    # and is the guard: lowering the required confidence lets it decide.
    p "$code decides only if the required confidence is lowered" "$fx" "disposition is reconcile" \
      "$unlisted | .decides_with_confidence = \"$conf\""
  fi
done

echo "=== work class from kind or metadata, leverage from edges ==="
m "an explicit work_class sets the class" 10-evidence-recapture.json "wv-0a001 work_class is unknown" \
  's/if \$declared != null and (work_classes | index(\$declared)) != null then \$declared/if false then $declared/'
m "a decision node has class decision" 23-ordered-plans.json "wv-17004 work_class is unknown" \
  's/elif \$n.kind == "decision" then "decision"/elif false then "decision"/'
m "an open parent whose children are all done has class closure" 09-children-done-parent-open.json \
  "wv-09001 work_class is unknown" 's/then "closure"/then "unknown"/'
m "a path to a priority root is leverage root" 03-p0-epic-unlinked-leaf.json "wv-03002 leverage is" \
  's/elif (\$f.impact.priority_roots | length) > 0 then "root"/elif false then "root"/'
m "a direct unlock is leverage unblocker" 07-text-blocked-no-edge.json "wv-07003 leverage is" \
  's/elif (\$f.blocking.unblocks | length) > 0 then "unblocker"/elif false then "unblocker"/'
m "a node with no edge is leverage orphan" 04-high-risk-orphan.json "wv-04001 leverage is leaf" \
  's/elif \$f.relations.orphan then "orphan"/elif false then "orphan"/'
same=0; total=0
for f in "$CORPUS"/*.json; do
  total=$((total+1))
  jq '.graph.nodes[].text = "decision(blocked): implement, verify and publish the evidence"' "$f" > "$TMP/text.json"
  axes='[.items[] | {node_id, disposition, work_class, leverage}]'
  a=$(runner --lib-dir "$LIB" --emit-classification "$f" 2>/dev/null | jq -cS "$axes")
  b=$(runner --lib-dir "$LIB" --emit-classification "$TMP/text.json" 2>/dev/null | jq -cS "$axes")
  [ -n "$a" ] && [ "$a" = "$b" ] && same=$((same+1))
done
[ "$same" = "$total" ] && ok "rewriting every node text changes no axis in $total fixtures" ||
  bad "rewriting every node text changes no axis" "$same of $total fixtures unchanged"

echo "=== the contract ==="
doc=$(runner --lib-dir "$LIB" --emit-classification "$CORPUS/16-epic-stale-claim.json" 2>&1)
validate() { printf '%s' "$1" > "$TMP/v.json"; python3 -I - "$ROOT" "$TMP/v.json" <<'PY'
import json, sys
sys.path.insert(0, sys.argv[1] + "/scripts")
from weave_registry import apply_schema
schema = json.load(open(sys.argv[1] + "/contracts/queue-classification-v1.schema.json"))
errors = []
apply_schema(json.load(open(sys.argv[2])), schema, schema, "", errors)
sys.exit(1 if errors else 0)
PY
}
validate "$doc" && ok "a classification validates against the contract" || bad "a classification validates against the contract" "$doc"
validate "$(jq -c '.items[0].disposition = "urgent"' <<<"$doc")" &&
  bad "a disposition outside the vocabulary is refused" || ok "a disposition outside the vocabulary is refused"
validate "$(jq -c '.items[0].reasons[0] |= del(.applies_to)' <<<"$doc")" &&
  bad "a reason without applies_to is refused" || ok "a reason without applies_to is refused"
validate "$(jq -c '.items[0].reasons = []' <<<"$doc")" &&
  bad "an item with no reason is refused" || ok "an item with no reason is refused"
validate "$(jq -c '.items[0].order = {}' <<<"$doc")" &&
  bad "an order in the classification is refused (S2b owns it)" || ok "an order in the classification is refused (S2b owns it)"
out=$(bash -c "source '$LIB/wv-work-order-policy.sh'; source '$LIB/wv-ready-facts.sh'; wv_queue_classify_json" <<<'{"schema":"weave.work-queue.v1","nodes":[]}' 2>&1); rc="$?"
[ "$rc" != 0 ] && [[ "$out" == *"not a weave.queue-facts.v1 document"* ]] &&
  ok "a document that is not a facts document is refused" || bad "a document that is not a facts document is refused" "rc=$rc $out"

echo "=== classifying leaves the graph unchanged ==="
sqlite3 "$DB" "
INSERT INTO nodes(id,text,status,metadata) VALUES
 ('wv-e00001','task: parked','todo','{\"node_kind\":\"task\",\"deferred\":true,\"claimed_by\":\"agent-z\"}'),
 ('wv-e00002','task: blocker','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"work_class\":\"implementation\"}'),
 ('wv-e00003','epic: parent','todo','{\"node_kind\":\"epic\",\"priority\":0,\"done_criteria\":[\"c\"]}');
INSERT INTO edges(source,target,type) VALUES ('wv-e00002','wv-e00001','blocks'), ('wv-e00002','wv-e00003','implements');"
sqlite3 "$DB" ".backup $TMP/before.db"
cls=$( (cd "$R" && WV_DB="$DB" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" WV_AGENT_ID="agent-q" bash -c "
    for l in wv-config.sh wv-resolve-runtime.sh wv-db-lineage.sh wv-db.sh wv-validate.sh wv-work-order-policy.sh wv-ready-facts.sh; do
      source '$LIB/'\$l 2>/dev/null; done
    wv_queue_facts_json agent-q | wv_queue_classify_json") 2>&1)
out=$(w hotzone diff "$TMP/before.db" "$DB" 2>&1); rc="$?"
[ "$rc" = 0 ] && [[ "$out" == *"identical:"* ]] && ok "the durable graph is unchanged after classification" ||
  bad "the durable graph is unchanged after classification" "$out"
[ "$(jq -c '[.items[] | [.node_id, .disposition, .work_class, .leverage]]' <<<"$cls")" = \
  '[["wv-e00001","reconcile","unknown","leaf"],["wv-e00002","runnable","implementation","root"],["wv-e00003","container","unknown","container"]]' ] &&
  ok "a live graph is classified from its facts" || bad "a live graph is classified from its facts" "$cls"
# wv-e00001 has no done criteria and is also deferred and claimed: the
# structural check decides, and the outranked deferral and claim are caveats.
[ "$(jq -c '.items[0] | [[.reasons[] | select(.applies_to | index("disposition")) | .code], [.caveats[].code]]' <<<"$cls")" = \
  '[["missing_done_criteria"],["active_deferral","claimed_by_other","claimed_by_other_liveness_unknown"]]' ] &&
  ok "a structural check outranks a deferral and a claim, which stay caveats" ||
  bad "a structural check outranks a deferral and a claim, which stay caveats" "$(jq -c '.items[0]' <<<"$cls")"

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
