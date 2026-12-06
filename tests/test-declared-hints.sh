#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# Declared scheduling hints (wv-58e7e6, queue S3a of the work-order proposal).
#
# This suite proves, on scratch graphs only:
#   - the hints live in one versioned contract (declared_hints in
#     contracts/work-order-policy.json): the schema pins the four names and
#     their shapes, work_class reads the work_classes list instead of a copy,
#     and the generator refuses a vocabulary it cannot resolve or a pattern
#     that does not compile;
#   - wv add, update, touch and quick refuse an invalid declared hint with the
#     catalogued error invalid_argument and store nothing, accept a valid one,
#     and judge only the keys being written, so a node with a stored invalid
#     hint stays writable;
#   - facts.declared carries work_class, work_stream, approval and environment;
#     a graph that arrives with an invalid hint carries invalid_metadata_shape
#     naming it, is classified reconcile, and reports the hint as undeclared;
#   - no hint is read from node text;
#   - totality: every hint the code reads is in the contract, and every
#     contract hint is in the facts and their schema;
#   - S3b (wv-df53b7): a declared approval blocks with approval_required for
#     an actor the repository's approvers do not name, and is runnable for one
#     they do; a declared environment is blocked as environment_unavailable
#     only when a provider reports a requirement absent, and as
#     environment_unknown when none can tell, never met; neither the order of
#     the requirements nor node text changes anything; a malformed observation
#     or approvers list is refused; wv ready and wv work are unchanged.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WV="$ROOT/scripts/wv"
LIB="$ROOT/scripts/lib"
RUNNER="$ROOT/tests/lib/queue-facts-corpus.py"
GEN="$ROOT/scripts/weave_work_order.py"
CONTRACT="$ROOT/contracts/work-order-policy.json"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
TMP=$(mktemp -d /tmp/wv-declared-hints-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

R="$TMP/repo"; mkdir -p "$R" "$TMP/cfg"
git -C "$R" init -q . && git -C "$R" config user.email t@t && git -C "$R" config user.name t
w() { (cd "$R" && WEAVE_DIR="$R/.weave" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" WV_AGENT_ID="agent-me" "$WV" "$@"); }
w init >/dev/null 2>&1
DB="$TMP/hot/brain.db"
meta() { sqlite3 "$DB" "SELECT metadata FROM nodes WHERE id='$1';"; }
count() { sqlite3 "$DB" "SELECT COUNT(*) FROM nodes;"; }
new_id() { sed -n 's/^.*✓ \(wv-[a-f0-9]\{6\}\):.*$/\1/p' <<<"$1" | sed -n 1p; }
# facts <session> [policy-file]: the facts document for $DB, with the
# checkout's policy projection unless another is named.
facts() {
  local policy="${2:-$LIB/wv-work-order-policy.sh}"
  (cd "$R" && WV_DB="$DB" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" bash -c "
    for l in wv-config.sh wv-resolve-runtime.sh wv-db-lineage.sh wv-db.sh wv-validate.sh; do
      source '$LIB/'\$l 2>/dev/null; done
    source '$policy'; source '$LIB/wv-ready-facts.sh'
    wv_queue_facts_json '$1'")
}
# facts_with <session> <observations-json> <repository-json>: the facts with
# explicit observations and repository configuration.
facts_with() {
  printf '%s' "$2" > "$TMP/obs.json"; printf '%s' "$3" > "$TMP/repo.json"
  (cd "$R" && WV_DB="$DB" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" bash -c "
    for l in wv-config.sh wv-resolve-runtime.sh wv-db-lineage.sh wv-db.sh wv-validate.sh; do
      source '$LIB/'\$l 2>/dev/null; done
    source '$LIB/wv-work-order-policy.sh'; source '$LIB/wv-ready-facts.sh'
    wv_queue_facts_json '$1' \"\$(cat '$TMP/obs.json')\" \"\$(cat '$TMP/repo.json')\"")
}
classify() {
  bash -c "source '$LIB/wv-work-order-policy.sh'; source '$LIB/wv-ready-facts.sh'; wv_queue_classify_json"
}
# raw_projection <contract> <out>: the projection of a contract the schema
# refuses, written as the generator writes one, so the runtime can read it.
raw_projection() {
  jq -cS . "$1" | jq -Rr '"WV_WORK_ORDER_POLICY_IDENTITY=mutant\nWV_WORK_ORDER_POLICY_JSON=\u0027" + . + "\u0027"' > "$2"
}

echo "=== the contract ==="
python3 -I "$GEN" validate >/dev/null 2>&1 && python3 -I "$GEN" check >/dev/null 2>&1 &&
  ok "the contract validates and its projection is current" || bad "the contract validates and its projection is current"
[ "$(jq -c '.declared_hints.fields | keys' "$CONTRACT")" = '["approval","environment","work_class","work_stream"]' ] &&
  ok "the contract declares exactly work_class, work_stream, approval and environment" ||
  bad "the contract declares the four hints" "$(jq -c '.declared_hints.fields | keys' "$CONTRACT")"
jq -e '.declared_hints.fields.work_class | .values_from == "work_classes" and (has("values") | not)' "$CONTRACT" >/dev/null &&
  ok "work_class reads the work_classes list and carries no copy of it" || bad "work_class reads the work_classes list"
for case in \
  'a fifth hint|.declared_hints.fields.priority_band = {"storage":"metadata.priority_band","shape":"enum","values":["a"],"rule":"r"}' \
  'a hint left out|del(.declared_hints.fields.approval)' \
  'a copied work-class list|.declared_hints.fields.work_class.values = .work_classes' \
  'a changed shape|.declared_hints.fields.work_stream.shape = "enum"' \
  'a list with no kinds|.declared_hints.fields.environment.kinds = []' \
  'a changed separator|.declared_hints.fields.environment.separator = "/"' \
  'an item rule left to the code|del(.declared_hints.fields.environment.unique_items)'; do
  label="${case%%|*}"; prog="${case#*|}"
  jq "$prog" "$CONTRACT" > "$TMP/m.json"
  out=$(python3 -I "$GEN" validate --contract "$TMP/m.json" 2>&1); rc=$?
  [ "$rc" = 1 ] && ok "the schema refuses $label" || bad "the schema refuses $label" "rc=$rc $out"
done
jq '.declared_hints.fields.work_stream.pattern = "^(unclosed$"' "$CONTRACT" > "$TMP/m.json"
out=$(python3 -I "$GEN" validate --contract "$TMP/m.json" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"work_stream pattern does not compile"* ]] &&
  ok "the generator refuses a pattern that does not compile" || bad "the generator refuses a bad pattern" "rc=$rc $out"
for pat in '^(?=a)[a-z]+$' '^(?<!x)a$' '^(a)\\1$'; do
  jq --arg p "$pat" '.declared_hints.fields.work_stream.pattern = $p' "$CONTRACT" > "$TMP/m.json"
  out=$(python3 -I "$GEN" validate --contract "$TMP/m.json" 2>&1); rc=$?
  [ "$rc" = 1 ] && [[ "$out" == *"look-around or a backreference"* ]] &&
    ok "the generator refuses the non-portable pattern $pat" || bad "the generator refuses the non-portable pattern $pat" "rc=$rc $out"
done
id_now=$(python3 -I "$GEN" identity | jq -r .identity_sha256)
jq '.declared_hints.fields.approval.values += ["maintainer"]' "$CONTRACT" > "$TMP/m.json"
id_alt=$(python3 -I "$GEN" identity --contract "$TMP/m.json" | jq -r .identity_sha256)
[ -n "$id_now" ] && [ "$id_now" != "$id_alt" ] &&
  ok "a changed hint vocabulary changes the policy identity" || bad "a changed hint changes the policy identity" "$id_now $id_alt"

echo "=== the write path ==="
id=$(new_id "$(w add "task: the hinted node" --standalone 2>&1)")
[ -n "$id" ] || bad "a scratch node is created"
before=$(count)
refuse() { # refuse <label> <command...>: exits nonzero with the typed error and writes nothing
  local label="$1"; shift
  local m0 out rc; m0=$(meta "$id")
  out=$(w "$@" 2>&1); rc=$?
  if [ "$rc" != 0 ] && [[ "$out" == *"Error [invalid_argument]"* ]] && [ "$(meta "$id")" = "$m0" ] && [ "$(count)" = "$before" ]; then
    ok "$label"; else bad "$label" "rc=$rc $(head -c 300 <<<"$out")"; fi
}
refuse "wv update refuses a work_class outside the work classes" update "$id" --metadata='{"work_class":"Evidence"}'
refuse "wv update refuses a work_stream that is not a name" update "$id" --metadata='{"work_stream":"Rust E6"}'
refuse "wv update refuses an empty work_stream" update "$id" --metadata='{"work_stream":""}'
refuse "wv update refuses an approval outside the contract" update "$id" --metadata='{"approval":"anyone"}'
refuse "wv update refuses an environment that is not a list" update "$id" --metadata='{"environment":"machine:gpu"}'
refuse "wv update refuses an environment kind outside the contract" update "$id" --metadata='{"environment":["human:someone"]}'
refuse "wv update refuses an environment item with no ref" update "$id" --metadata='{"environment":["machine:"]}'
refuse "wv update refuses a repeated environment requirement" update "$id" --metadata='{"environment":["repo:a","repo:a"]}'
printf '%s' '{"approval":"later"}' > "$TMP/meta.json"
refuse "wv update --metadata-file refuses an invalid hint" update "$id" --metadata-file="$TMP/meta.json"
refuse "wv touch refuses an invalid hint" touch "$id" --metadata='{"work_class":"chore"}'
refuse "wv add refuses an invalid hint and creates nothing" add "task: bad hint via add" --standalone --metadata='{"work_stream":"A B"}'
refuse "wv quick refuses an invalid hint and creates nothing" quick "bad hint via quick" --metadata='{"approval":"x"}'
out=$(w update "$id" --metadata='{"environment":[]}' 2>&1)
[[ "$out" == *"environment must be a list of at least 1 <kind>:<ref>"*'(got: [])'* ]] &&
  ok "the refusal names the field, the rule and the value" || bad "the refusal names the field, the rule and the value" "$out"
good='{"work_class":"evidence","work_stream":"rust-e6","approval":"owner","environment":["machine:gpu","service:github"]}'
out=$(w update "$id" --metadata="$good" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(meta "$id" | jq -c '{work_class, work_stream, approval, environment}')" = "$good" ] &&
  ok "wv update stores valid hints as given" || bad "wv update stores valid hints" "rc=$rc $out $(meta "$id")"
out=$(w update "$id" --metadata='{"approval":null}' 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(meta "$id" | jq -c 'has("approval")')" = false ] &&
  ok "null removes a hint" || bad "null removes a hint" "rc=$rc $out"
aid=$(new_id "$(w add "task: valid hint via add" --standalone --metadata='{"work_stream":"alpha"}' 2>&1)")
[ -n "$aid" ] && [ "$(meta "$aid" | jq -r .work_stream)" = alpha ] &&
  ok "wv add stores a valid hint" || bad "wv add stores a valid hint" "$aid"
# A node that arrived with an invalid hint (another clone, an older wv).
sqlite3 "$DB" "UPDATE nodes SET metadata=json_set(metadata,'\$.work_stream','Not A Name') WHERE id='$id';"
out=$(w update "$id" --metadata='{"risk_level":"low"}' 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(meta "$id" | jq -r .risk_level)" = low ] &&
  ok "an update of another field is not refused for a stored invalid hint" ||
  bad "an update of another field is not refused for a stored invalid hint" "rc=$rc $out"
out=$(w update "$id" --metadata='{"work_stream":"fixed"}' 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(meta "$id" | jq -r .work_stream)" = fixed ] &&
  ok "a stored invalid hint can be corrected" || bad "a stored invalid hint can be corrected" "rc=$rc $out"
out=$(bash -c "RED=; NC=; source '$LIB/wv-validate.sh' 2>/dev/null; unset WV_WORK_ORDER_POLICY_JSON; validate_metadata_hints '{}' --metadata" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"work-order policy"*"not loaded"* ]] &&
  ok "the judge refuses when the policy is not loaded, never passes unjudged" || bad "the judge refuses without the policy" "rc=$rc $out"

echo "=== one reading of the item grammar ==="
# The kind is the text before the first separator, judged by membership in
# kinds, never by a pattern of its own: a kind the schema admits (code shape,
# underscores allowed) is accepted by both judges once the contract lists it.
wide=$(jq -c '.declared_hints.fields.environment.kinds += ["ci_runner"]' <<<"$(bash -c "source '$LIB/wv-work-order-policy.sh'; printf '%s' \"\$WV_WORK_ORDER_POLICY_JSON\"")")
out=$(WIDE="$wide" bash -c "RED=; NC=; source '$LIB/wv-validate.sh' 2>/dev/null; WV_WORK_ORDER_POLICY_JSON=\"\$WIDE\"
  validate_metadata_hints '{\"environment\":[\"ci_runner:a:b\"]}' --metadata && echo accepted" 2>&1)
[ "$out" = accepted ] && ok "the jq judge accepts a listed kind with an underscore and a ref holding the separator" ||
  bad "the jq judge reads the kind by membership" "$out"
py=$(WIDE="$wide" python3 -I - "$ROOT/tests/lib/queue-corpus-check.py" <<'PY2'
import importlib.util, json, os, sys
spec = importlib.util.spec_from_file_location("qcc", sys.argv[1]); m = importlib.util.module_from_spec(spec)
spec.loader.exec_module(m)
pol = json.loads(os.environ["WIDE"])
print(m.hint_violation({"environment": ["ci_runner:a:b"]}, pol), m.hint_violation({"environment": ["human:x"]}, pol),
      m.hint_violation({"environment": ["machine"]}, pol))
PY2
)
[ "$py" = "False True True" ] && ok "the Python checker reads the item grammar the same way" ||
  bad "the Python checker reads the item grammar the same way" "$py"
stale=$(jq -c 'del(.declared_hints.fields.environment.min_items)' <<<"$wide")
out=$(STALE="$stale" bash -c "RED=; NC=; source '$LIB/wv-validate.sh' 2>/dev/null; WV_WORK_ORDER_POLICY_JSON=\"\$STALE\"
  validate_metadata_hints '{\"environment\":[]}' --metadata" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"cannot judge"* ]] &&
  ok "a projection missing an item rule refuses instead of accepting the list" || bad "a stale projection refuses" "rc=$rc $out"
cfg() { printf '%s' "$1" > "$TMP/wo.json"; (cd "$R" && WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" bash -c "
  for l in wv-config.sh wv-db.sh wv-validate.sh wv-work-order-policy.sh wv-ready-facts.sh; do source '$LIB/'\$l 2>/dev/null; done
  wv_work_order_repository_json '$TMP/wo.json'" 2>&1); }
out=$(cfg '{"stream_order":["release","rust-e6"]}'); rc=$?
[ "$rc" = 0 ] && ok "a repository stream_order of hint-shaped names is accepted" || bad "stream_order of names is accepted" "rc=$rc $out"
out=$(cfg '{"stream_order":["Rust E6"]}'); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"work_stream hint"* ]] &&
  ok "a stream_order name no node could declare is refused" || bad "a stream_order name no node could declare is refused" "rc=$rc $out"

echo "=== the facts ==="
sqlite3 "$DB" "DELETE FROM nodes; DELETE FROM edges;
INSERT INTO nodes(id,text,status,metadata) VALUES
 ('wv-f00001','task: all four declared','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"work_class\":\"evidence\",\"work_stream\":\"rust-e6\",\"approval\":\"owner\",\"environment\":[\"machine:gpu\"]}'),
 ('wv-f00002','task: bad stream','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"work_stream\":\"Rust E6\"}'),
 ('wv-f00003','task: bad class and environment','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"work_class\":\"chore\",\"environment\":[\"human:someone\"]}'),
 ('wv-f00004','task(blocked): approval: owner, work_stream: alpha, environment machine:gpu, work_class evidence','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"]}');"
doc=$(facts agent-me 2>&1); rc=$?
node() { jq -c --arg id "$1" '.nodes[] | select(.id == $id)' <<<"$doc"; }
[ "$rc" = 0 ] && [ "$(node wv-f00001 | jq -c .facts.declared)" = \
  '{"approval":"owner","environment":["machine:gpu"],"work_class":"evidence","work_stream":"rust-e6"}' ] &&
  ok "facts.declared carries work_class, work_stream, approval and environment" ||
  bad "facts.declared carries the four hints" "rc=$rc $(node wv-f00001 | jq -c .facts.declared)"
[ "$(node wv-f00001 | jq -c '[.reasons[].code] | index("invalid_metadata_shape")')" = null ] &&
  ok "valid hints raise no shape reason" || bad "valid hints raise no shape reason" "$(node wv-f00001)"
[ "$(node wv-f00002 | jq -c '[.facts.declared.work_stream, (.reasons[] | select(.code == "invalid_metadata_shape") | .evidence.fields)]')" = \
  '[null,["work_stream"]]' ] &&
  ok "an invalid stream is undeclared and named under invalid_metadata_shape" ||
  bad "an invalid stream is named under invalid_metadata_shape" "$(node wv-f00002)"
[ "$(node wv-f00003 | jq -c '.reasons[] | select(.code == "invalid_metadata_shape") | [.evidence.fields, [.evidence.hints[] | .field], .source]')" = \
  '[["environment","work_class"],["environment","work_class"],"node_field_registry+work_order_policy.declared_hints"]' ] &&
  ok "each invalid hint is named with its value and reason" || bad "each invalid hint is named" "$(node wv-f00003)"
[ "$(node wv-f00003 | jq -c '.reasons[] | select(.code == "invalid_metadata_shape") | .evidence.hints[0] | [.value, (.reason | length > 0)]')" = \
  '[["human:someone"],true]' ] && ok "the reason carries the stored value" || bad "the reason carries the stored value" "$(node wv-f00003)"
[ "$(node wv-f00004 | jq -c .facts.declared)" = '{"approval":null,"environment":null,"work_class":null,"work_stream":null}' ] &&
  ok "no hint is read from node text" || bad "no hint is read from node text" "$(node wv-f00004 | jq -c .facts.declared)"
printf '%s' "$doc" > "$TMP/facts.json"
out=$(python3 -I "$RUNNER" --validate "$TMP/facts.json" 2>&1) &&
  ok "the facts document validates against queue-facts-v1" || bad "the facts document validates" "$out"
cls=$(classify <<<"$doc" 2>&1)
[ "$(jq -c '[.items[] | [.node_id, .disposition]] | sort' <<<"$cls")" = \
  '[["wv-f00001","blocked"],["wv-f00002","reconcile"],["wv-f00003","reconcile"],["wv-f00004","runnable"]]' ] &&
  ok "a graph that arrives with an invalid hint is classified reconcile, not ignored" ||
  bad "an invalid hint is classified reconcile" "$(jq -c '[.items[] | [.node_id, .disposition]]' <<<"$cls")"
[ "$(jq -r '.items[] | select(.node_id == "wv-f00001") | .work_class' <<<"$cls")" = evidence ] &&
  [ "$(jq -r '.items[] | select(.node_id == "wv-f00003") | .work_class' <<<"$cls")" = unknown ] &&
  ok "a valid work_class sets the class; an invalid one falls back to the kind" || bad "work_class from the hint" "$cls"

echo "=== totality ==="
# Every hint the code reads through the facts is in the contract.
# A read is a jq path into the facts (.declared.<hint>) in shell, or a key
# lookup (["declared"]["<hint>"]) in Python; declared_hints is the contract.
read_by_code=$( { grep -rhoE '\.declared\.[a-z_]+' "$ROOT/scripts" --include='*.sh' | sed 's/^\.declared\.//'
  grep -rhoE '\["declared"\]\["[a-z_]+"\]' "$ROOT/scripts" --include='*.py' | sed -E 's/^\["declared"\]\["([a-z_]+)"\]$/\1/'
} | sort -u)
contract_hints=$(jq -r '.declared_hints.fields | keys[]' "$CONTRACT")
missing=$(comm -23 <(printf '%s\n' "$read_by_code") <(printf '%s\n' "$contract_hints"))
[ -n "$read_by_code" ] && [ -z "$missing" ] &&
  ok "every hint the code reads ($(tr '\n' ' ' <<<"$read_by_code"| sed 's/ $//')) is in the contract" ||
  bad "every hint the code reads is in the contract" "read but not declared: $missing"
# Every contract hint is in the facts and in their schema.
schema_hints=$(jq -r '.. | objects | select(has("properties") and (.properties | has("declared"))) | .properties.declared.properties | keys[]' \
  "$ROOT/contracts/queue-facts-v1.schema.json" | sort -u)
facts_hints=$(node wv-f00001 | jq -r '.facts.declared | keys[]')
[ "$schema_hints" = "$contract_hints" ] && [ "$facts_hints" = "$contract_hints" ] &&
  ok "every contract hint is in facts.declared and in the facts schema" ||
  bad "contract, facts and schema hints agree" "contract=[$contract_hints] facts=[$facts_hints] schema=[$schema_hints]"
# The reverse, by mutation: a hint added to the contract without a reader in
# the facts schema, and a hint the code reads removed from the contract.
jq '.declared_hints.fields.deadline = {"storage":"metadata.deadline","shape":"name","pattern":"^x$","rule":"r"}' \
  "$CONTRACT" > "$TMP/extra.json" && raw_projection "$TMP/extra.json" "$TMP/extra.sh"
facts agent-me "$TMP/extra.sh" > "$TMP/extra-facts.json" 2>/dev/null
out=$(python3 -I "$RUNNER" --validate "$TMP/extra-facts.json" 2>&1); rc=$?
[ "$rc" != 0 ] && [[ "$out" == *deadline* ]] && ok "a contract hint the facts schema does not carry fails validation" ||
  bad "a contract hint the facts schema does not carry fails validation" "rc=$rc $out"
jq 'del(.declared_hints.fields.work_stream)' "$CONTRACT" > "$TMP/gone.json" && raw_projection "$TMP/gone.json" "$TMP/gone.sh"
facts agent-me "$TMP/gone.sh" > "$TMP/gone-facts.json" 2>/dev/null
out=$(python3 -I "$RUNNER" --validate "$TMP/gone-facts.json" 2>&1); rc=$?
[ "$rc" != 0 ] && [[ "$out" == *work_stream* ]] && ok "a hint the code reads, removed from the contract, fails validation" ||
  bad "a hint removed from the contract fails validation" "rc=$rc $out"

echo "=== S3b: approval and environment as declared blockers ==="
sqlite3 "$DB" "DELETE FROM nodes; DELETE FROM edges;
INSERT INTO nodes(id,text,status,metadata) VALUES
 ('wv-f00011','task: settle the release scope','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"approval\":\"owner\"}'),
 ('wv-f00012','task: run on two hosts','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"environment\":[\"service:ci\",\"machine:gpu\"]}'),
 ('wv-f00013','task: same hosts, other order','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"environment\":[\"machine:gpu\",\"service:ci\"]}'),
 ('wv-f00014','decision(owner): awaits owner approval before any agent acts','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"]}');"
ME='{"actor":{"id":"agent-me","session":"agent-me"}}'
# disp <facts-doc> <id>: the disposition the classification gives the node.
disp() { classify <<<"$1" | jq -r --arg id "$2" '.items[] | select(.node_id == $id) | .disposition'; }
codes() { jq -c --arg id "$2" '[.nodes[] | select(.id == $id) | .reasons[].code]' <<<"$1"; }
fact() { jq -c --arg id "$2" ".nodes[] | select(.id == \$id) | $3" <<<"$1"; }

# Approval: the repository's approvers decide who holds the role, by exact id.
d=$(facts_with agent-me "$ME" '{}' 2>&1)
[ "$(disp "$d" wv-f00011)" = blocked ] && [ "$(codes "$d" wv-f00011)" = '["approval_required"]' ] &&
  [ "$(fact "$d" wv-f00011 '.reasons[0] | [.confidence, .source, .evidence.role, .evidence.holders]')" = \
    '["high","metadata.approval+repository.approvers","owner",[]]' ] &&
  ok "with no approvers configured, a declared approval is blocked approval_required for every actor" ||
  bad "no approvers: approval_required" "$(fact "$d" wv-f00011 .)"
d=$(facts_with agent-me "$ME" '{"approvers":{"owner":["agent-owner"]}}' 2>&1)
[ "$(disp "$d" wv-f00011)" = blocked ] && [ "$(fact "$d" wv-f00011 .facts.approval)" = \
  '{"role":"owner","holders":["agent-owner"],"actor_holds":false}' ] &&
  ok "an actor the approvers do not name is blocked approval_required" || bad "a non-holder is blocked" "$(fact "$d" wv-f00011 .)"
d=$(facts_with agent-owner '{"actor":{"id":"agent-owner","session":"agent-owner"}}' '{"approvers":{"owner":["agent-owner"]}}' 2>&1)
[ "$(disp "$d" wv-f00011)" = runnable ] && [ "$(codes "$d" wv-f00011)" = '[]' ] &&
  [ "$(jq -c .actor.roles <<<"$d")" = '["owner"]' ] &&
  ok "the approver named by the repository finds the node runnable, with its role on the actor" ||
  bad "the approver finds it runnable" "$(fact "$d" wv-f00011 .) $(jq -c .actor <<<"$d")"
d=$(facts_with agent-owner-2 '{"actor":{"id":"agent-owner-2","session":"agent-owner-2"}}' '{"approvers":{"owner":["agent-owner"]}}' 2>&1)
[ "$(disp "$d" wv-f00011)" = blocked ] &&
  ok "holding a role is exact id membership, never a prefix or pattern" || bad "role membership is exact" "$(fact "$d" wv-f00011 .)"

# Environment: absent decides over unknown; unknown is never met.
d=$(facts_with agent-me "$ME" '{}' 2>&1)
[ "$(disp "$d" wv-f00012)" = blocked ] && [ "$(codes "$d" wv-f00012)" = '["environment_unknown"]' ] &&
  [ "$(fact "$d" wv-f00012 .facts.environment)" = \
    '{"provider":null,"observed":false,"available":[],"absent":[],"unknown":["machine:gpu","service:ci"]}' ] &&
  ok "with no provider every requirement is unknown and the node is blocked environment_unknown, not met" ||
  bad "no provider: environment_unknown" "$(fact "$d" wv-f00012 .)"
OBS_PART='{"actor":{"id":"agent-me","session":"agent-me"},"environment":{"provider":"probe-a","requirements":{"machine:gpu":"available"}}}'
d=$(facts_with agent-me "$OBS_PART" '{}' 2>&1)
[ "$(disp "$d" wv-f00012)" = blocked ] && [ "$(fact "$d" wv-f00012 '[.facts.environment.available, .facts.environment.unknown]')" = \
  '[["machine:gpu"],["service:ci"]]' ] && [ "$(codes "$d" wv-f00012)" = '["environment_unknown"]' ] &&
  ok "a requirement the provider does not report stays unknown beside one it reports available" ||
  bad "an unreported requirement stays unknown" "$(fact "$d" wv-f00012 .)"
OBS_ABS='{"actor":{"id":"agent-me","session":"agent-me"},"environment":{"provider":"probe-a","requirements":{"machine:gpu":"absent"}}}'
d=$(facts_with agent-me "$OBS_ABS" '{}' 2>&1)
cls=$(classify <<<"$d")
[ "$(jq -c '.items[] | select(.node_id == "wv-f00012") | [.disposition, [.reasons[] | select(.applies_to | index("disposition")) | .code], [.caveats[].code]]' <<<"$cls")" = \
  '["blocked",["environment_unavailable"],["environment_unknown"]]' ] &&
  [ "$(fact "$d" wv-f00012 '.reasons[] | select(.code == "environment_unavailable") | .evidence')" = '{"absent":["machine:gpu"],"provider":"probe-a"}' ] &&
  ok "a provider's absent decides environment_unavailable, and the outranked unknown is a caveat" ||
  bad "absent decides environment_unavailable" "$(jq -c '.items[] | select(.node_id == "wv-f00012")' <<<"$cls")"
OBS_ALL='{"actor":{"id":"agent-me","session":"agent-me"},"environment":{"provider":"probe-a","requirements":{"service:ci":"available","machine:gpu":"available"}}}'
d=$(facts_with agent-me "$OBS_ALL" '{}' 2>&1)
[ "$(disp "$d" wv-f00012)" = runnable ] && [ "$(codes "$d" wv-f00012)" = '[]' ] &&
  ok "every requirement available raises no code and leaves the node runnable" || bad "all available is runnable" "$(fact "$d" wv-f00012 .)"
# Order independence (the Cedar audit's first practice): the same requirements
# in another order give the same facts, codes and disposition, observation by observation.
same=1
for o in "$ME" "$OBS_PART" "$OBS_ABS" "$OBS_ALL"; do
  d=$(facts_with agent-me "$o" '{}' 2>&1)
  [ "$(fact "$d" wv-f00012 '[.facts.environment, [.reasons[] | [.code, .evidence]]]')" = \
    "$(fact "$d" wv-f00013 '[.facts.environment, [.reasons[] | [.code, .evidence]]]')" ] &&
    [ "$(disp "$d" wv-f00012)" = "$(disp "$d" wv-f00013)" ] || same=0
done
[ "$same" = 1 ] && ok "the order of the requirements changes no fact, code or disposition" || bad "requirement order changes nothing"
# A malformed observation is refused, never read as no observation.
for o in '{"actor":{"id":"a"},"environment":{"provider":"p","requirements":{"machine:gpu":"maybe"}}}' \
         '{"actor":{"id":"a"},"environment":{"requirements":{"machine:gpu":"absent"}}}' \
         '{"actor":{"id":"a"},"environment":["machine:gpu"]}'; do
  out=$(facts_with a "$o" '{}' 2>&1); rc=$?
  [ "$rc" != 0 ] && [[ "$out" == *"environment observation"* ]] || { bad "a malformed environment observation is refused" "rc=$rc $o $out"; continue; }
  ok "a malformed environment observation is refused ($(jq -c .environment <<<"$o" | cut -c1-40))"
done

# Negative control: node text alone changes no disposition and raises no code.
d=$(facts_with agent-me "$ME" '{}' 2>&1)
[ "$(disp "$d" wv-f00014)" = runnable ] && [ "$(codes "$d" wv-f00014)" = '[]' ] &&
  [ "$(fact "$d" wv-f00014 .facts.approval)" = null ] &&
  ok "a node whose text alone says owner keeps its disposition and gets no approval code or caveat" ||
  bad "text alone changes nothing" "$(fact "$d" wv-f00014 .)"
sqlite3 "$DB" "UPDATE nodes SET text='task: settle the release scope (no owner needed, anyone may act)' WHERE id='wv-f00011';"
d=$(facts_with agent-me "$ME" '{}' 2>&1)
[ "$(disp "$d" wv-f00011)" = blocked ] &&
  ok "rewording a blocked node's text leaves it blocked: only the declared hint decides" || bad "text does not lift an approval"

# Repository approvers are refused unless each is a declared role with a list of distinct ids.
out=$(cfg '{"approvers":{"owner":["agent-owner","human-host-user"]}}'); rc=$?
[ "$rc" = 0 ] && ok "approvers naming exact actor ids for a declared role are accepted" || bad "valid approvers accepted" "rc=$rc $out"
for a in '{"approvers":{"admin":["x"]}}' '{"approvers":{"owner":[]}}' '{"approvers":{"owner":["x","x"]}}' \
         '{"approvers":{"owner":"x"}}' '{"approvers":{"owner":["two words"]}}'; do
  out=$(cfg "$a"); rc=$?
  [ "$rc" = 1 ] && [[ "$out" == *approvers* ]] && ok "approvers $(jq -c .approvers <<<"$a") are refused" ||
    bad "approvers $a are refused" "rc=$rc $out"
done

# The contract owns the codes: renaming one, or dropping its precedence rule, is refused.
jq '.declared_hints.fields.approval.blocks.codes.not_holder = "needs_owner"' "$CONTRACT" > "$TMP/rename.json"
out=$(python3 -I "$GEN" validate --contract "$TMP/rename.json" 2>&1); rc=$?
[ "$rc" = 1 ] && ok "the schema pins the blocking codes the contract names" || bad "a renamed blocking code is refused" "rc=$rc $out"
jq '.precedence |= map(select(.code != "environment_unknown"))' "$CONTRACT" > "$TMP/norule.json"
out=$(python3 -I "$GEN" validate --contract "$TMP/norule.json" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"environment_unknown has no rule"* ]] &&
  ok "a blocking code with no precedence rule is refused" || bad "a blocking code without a rule is refused" "rc=$rc $out"
jq '(.precedence[] | select(.code == "approval_required") | .disposition) = "runnable"' "$CONTRACT" > "$TMP/flip.json"
out=$(python3 -I "$GEN" validate --contract "$TMP/flip.json" 2>&1); rc=$?
[ "$rc" = 1 ] && ok "approval_required cannot be made to decide anything but blocked" || bad "approval_required stays blocked" "rc=$rc $out"

# The queue is advice: wv ready lists the node and wv work claims it.
w add "task: owner gated" --criteria="c" --metadata='{"approval":"owner","environment":["machine:gpu"]}' > "$TMP/add.out" 2>&1
gid=$(new_id "$(cat "$TMP/add.out")")
[ -n "$gid" ] && w ready --json 2>/dev/null | jq -e --arg id "$gid" 'any(.[]; .id == $id)' >/dev/null &&
  ok "wv ready still lists a node that declares approval and environment" || bad "wv ready eligibility is unchanged" "$(cat "$TMP/add.out")"
[ "$(w queue --json-v2 2>/dev/null | jq -r --arg id "$gid" '.items[] | select(.node_id == $id) | .disposition')" = blocked ] &&
  ok "wv queue shows that node blocked for an actor that is not the approver" || bad "wv queue shows it blocked"
printf '%s' '{"approvers":{"owner":["agent-me"]}}' > "$R/.weave/work-order.json"
[ "$(w queue --json-v2 2>/dev/null | jq -c --arg id "$gid" '[.actor.roles, (.items[] | select(.node_id == $id) | [.disposition, [.reasons[] | select(.applies_to | index("disposition")) | .code]])]')" = \
  '[["owner"],["blocked",["environment_unknown"]]]' ] &&
  ok "for the configured approver only the unknown environment still blocks it" ||
  { seen=$(w queue --json-v2 2>&1); bad "the approver sees environment_unknown only" "${seen:0:400}"; }
rm -f "$R/.weave/work-order.json"
out=$(w work "$gid" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "wv work claims it: no claim is refused because of the queue" || bad "wv work claims it" "rc=$rc $out"

echo "Results: $pass/$run passed"
[ "$pass" = "$run" ]
