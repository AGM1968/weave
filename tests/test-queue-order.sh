#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# Queue order, the work-order policy contract and queue identity (wv-56cb66,
# queue step S2b of the work-order proposal).
#
# This suite proves, on scratch graphs only:
#   - contracts/work-order-policy.json validates against its schema, its
#     generated projection is in sync, and its identity is the
#     capability-registry construction; the generator refuses a contract that
#     redefines an invariant disposition or makes an advisory code a rule, and
#     a repository configuration may set only stream order and display bounds;
#   - runnable work orders by the contract's fields, each kept apart, with no
#     composite score; the corpus expected orders hold and each field's
#     direction and ranks fail their fixture when changed;
#   - insertion order, JSON key order, a terminal and the harness change nothing;
#   - queue_identity binds graph, policy and options; a graph change makes it
#     stale, time does not, and computing it leaves the graph unchanged;
#   - a string priority from an older graph orders as the default band 2 with
#     a reason naming the field.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WV="$ROOT/scripts/wv"
RUNNER="$ROOT/tests/lib/queue-facts-corpus.py"
TOOL="$ROOT/scripts/weave_work_order.py"
CORPUS="$ROOT/tests/fixtures/queue-corpus"
# The fixture count is the directory's, never a pinned number (wv-0829fa); none is a failure.
FIXTURES=("$CORPUS"/*.json); NFX=${#FIXTURES[@]}; [ -e "${FIXTURES[0]}" ] || NFX=0
LIB="$ROOT/scripts/lib"
CONTRACT="$ROOT/contracts/work-order-policy.json"
SCHEMA="$ROOT/contracts/work-order-policy-v1.schema.json"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
TMP=$(mktemp -d /tmp/wv-queue-order-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

R="$TMP/repo"; mkdir -p "$R" "$TMP/cfg" "$TMP/touched"
git -C "$R" init -q . && git -C "$R" config user.email t@t && git -C "$R" config user.name t
w() { (cd "$R" && WEAVE_DIR="$R/.weave" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" \
       WV_TOUCHED_DIR="$TMP/touched" "$WV" "$@"); }
w init >/dev/null 2>&1
DB="$TMP/hot/brain.db"
sqlite3 "$DB" ".backup $TMP/template.db"
runner() { python3 -I "$RUNNER" --template "$TMP/template.db" "$@"; }
policy_json() { bash -c "source '$LIB/wv-work-order-policy.sh'; printf '%s' \"\$WV_WORK_ORDER_POLICY_JSON\""; }
# q [env assignments...] -- <function> <args...>: call a library function against $DB.
q() {
  local envs=()
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  (cd "$R" && env -i PATH="$PATH" HOME="$TMP" WV_DB="$DB" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" \
      WV_TEST_SUITE=1 "${envs[@]}" bash -c "
    for l in wv-config.sh wv-resolve-runtime.sh wv-db-lineage.sh wv-db.sh wv-validate.sh wv-graph-diff.sh \
             wv-work-order-policy.sh wv-ready-facts.sh; do source '$LIB/'\$l 2>/dev/null; done
    \"\$@\"" queue "$@")
}

echo "=== the policy contract ==="
out=$(python3 -I "$TOOL" validate 2>&1) && ok "the contract validates against its schema" || bad "the contract validates" "$out"
out=$(python3 -I "$TOOL" check 2>&1) && ok "scripts/lib/wv-work-order-policy.sh matches the contract" ||
  bad "scripts/lib/wv-work-order-policy.sh matches the contract" "$out"
want=$(python3 -I - "$ROOT" <<'PY'
import hashlib, json, sys
root = sys.argv[1]
doc = json.load(open(root + "/contracts/work-order-policy.json"))
canon = json.dumps(doc, sort_keys=True, indent=2, ensure_ascii=False) + "\n"
schema_sha = hashlib.sha256(open(root + "/contracts/work-order-policy-v1.schema.json", "rb").read()).hexdigest()
contract_sha = hashlib.sha256(canon.encode()).hexdigest()
print(hashlib.sha256(f"{doc['schema']}\n{schema_sha}\n{contract_sha}\n".encode()).hexdigest())
PY
)
have=$(bash -c "source '$LIB/wv-work-order-policy.sh'; echo \$WV_WORK_ORDER_POLICY_IDENTITY")
[ -n "$want" ] && [ "$want" = "$have" ] && ok "the identity is schema id + schema sha256 + canonical contract sha256" ||
  bad "the identity is the registry construction" "want=$want have=$have"
# refused <name> <expected-error> <jq-program>: the generator refuses a contract copy.
refused() {
  jq "$3" "$CONTRACT" > "$TMP/c.json"
  out=$(python3 -I "$TOOL" validate --contract "$TMP/c.json" 2>&1)
  if [ "$?" != 0 ] && [[ "$out" == *"$2"* ]]; then ok "$1"; else bad "$1" "$out"; fi
}
refused "formal_blocker cannot be redefined as runnable" "formal_blocker must decide blocked" \
  '(.precedence[] | select(.code == "formal_blocker")).disposition = "runnable"'
refused "an advisory code cannot be a precedence rule" "advisory code text_says_blocked_without_edge may not decide" \
  '.precedence = [{"disposition": "blocked", "code": "text_says_blocked_without_edge"}] + .precedence'
refused "an invariant cannot be dropped from the precedence" "invariant reserved_slot has no rule" \
  'del(.precedence[] | select(.code == "reserved_slot"))'
refused "the invariant table is pinned by the schema" "invariant_dispositions" \
  '.invariant_dispositions.formal_blocker = "runnable"'
refused "only high confidence may decide, pinned by the schema" "decides_with_confidence" \
  '.decides_with_confidence = "low"'
refused "a composite score is refused by the schema" "composite_score" '.order.composite_score = true'
refused "tie_break must be the last field" "tie_break must be the last field" \
  '.order.fields |= (map(select(.field != "tie_break")) + [.[] | select(.field == "tie_break")] | reverse)'

echo "=== a repository may set only stream order and display bounds ==="
cfg() { printf '%s' "$1" > "$TMP/work-order.json"; q -- wv_work_order_repository_json "$TMP/work-order.json" 2>&1; }
for key in precedence invariant_dispositions decides_with_confidence advisory_codes formal_blocker order; do
  out=$(cfg "{\"$key\": {}}"); rc="$?"
  [ "$rc" != 0 ] && [[ "$out" == *"$key cannot be set by a repository"* ]] &&
    ok "a repository cannot set $key" || bad "a repository cannot set $key" "rc=$rc $out"
done
out=$(cfg '{"display_bounds": {"runnable": 0}}'); [ "$?" != 0 ] && ok "a display bound below 1 is refused" ||
  bad "a display bound below 1 is refused" "$out"
out=$(cfg '{"stream_order": ["release", "incident"], "display_bounds": {"runnable": 3}}'); rc="$?"
[ "$rc" = 0 ] && [ "$(jq -c .stream_order <<<"$out")" = '["release","incident"]' ] &&
  ok "stream_order and display_bounds are accepted" || bad "stream_order and display_bounds are accepted" "$out"
[ "$(q -- wv_work_order_repository_json "$TMP/absent.json")" = '{}' ] && ok "an absent configuration is {}" ||
  bad "an absent configuration is {}"

echo "=== runnable work orders by the contract's fields ==="
out=$(runner --lib-dir "$LIB" --classify --order 2>&1); rc="$?"
[ "$rc" = 0 ] && [ "$NFX" -gt 0 ] && [[ "$out" == *"facts and classification and order: $NFX fixtures judged"*"0 problem(s)"* ]] &&
  ok "the corpus queues: expected orders, an order only on runnable items, a reason per nontrivial field" ||
  bad "the corpus queues" "$out"
doc=$(runner --lib-dir "$LIB" --emit-queue "$CORPUS/10-evidence-recapture.json" 2>&1)
[ "$(jq -c '[.items[] | select(.disposition == "runnable") | .node_id]' <<<"$doc")" = '["wv-0a001","wv-0a002","wv-0a003"]' ] &&
  ok "fixture 10: source edits before the recapture they invalidate" || bad "fixture 10 expected order" "$doc"
[ "$(jq -c '.items[0].order | keys' <<<"$doc")" = "$(policy_json | jq -c '[.order.fields[].field] | sort')" ] &&
  ok "every contract field appears separately in the order" || bad "every field appears separately" "$(jq -c '.items[0].order' <<<"$doc")"
# po <name> <fixture> <jq-program>: order with a policy copy the program rewrote; the fixture must fail.
po() {
  local d="$TMP/po$run"; mkdir -p "$d"; cp "$LIB/wv-ready-facts.sh" "$d/"
  { cat "$LIB/wv-work-order-policy.sh"; printf "WV_WORK_ORDER_POLICY_JSON='%s'\n" "$(policy_json | jq -c "$3")"; } > "$d/wv-work-order-policy.sh"
  if out=$(runner --lib-dir "$d" --order --fixture "$2" 2>&1); then bad "$1" "$2 still passes"
  elif [[ "$out" == *"runnable order is"* ]]; then ok "$1"
  else bad "$1" "$out"; fi
}
po "direct unblocks order descending" 07-text-blocked-no-edge.json \
  '(.order.fields[] | select(.field == "direct_unblocks")).direction = "asc"'
po "downstream criticality orders descending" 03-p0-epic-unlinked-leaf.json \
  '(.order.fields[] | select(.field == "downstream_criticality")).direction = "asc"'
po "the evidence ranks put source edits before the recapture" 10-evidence-recapture.json \
  '(.order.fields[] | select(.field == "evidence_stage")).ranks = {"source_edit": 2, "none": 1, "recapture": 0}'
po "the id tie-break orders ascending" 10-evidence-recapture.json \
  '(.order.fields[] | select(.field == "evidence_stage")).ranks = {"source_edit": 0, "none": 0, "recapture": 0} | (.order.fields[] | select(.field == "tie_break")).direction = "desc" | (.order.fields[] | select(.field == "created_at")).direction = "desc"'
printf '%s' "$(jq -c '.items[0].order.score = 3' <<<"$doc")" > "$TMP/score.json"
python3 -I - "$ROOT" "$TMP/score.json" <<'PY' && bad "a composite score in an order is refused" || ok "a composite score in an order is refused"
import json, sys
sys.path.insert(0, sys.argv[1] + "/scripts")
from weave_registry import apply_schema
schema = json.load(open(sys.argv[1] + "/contracts/work-queue-v1.schema.json"))
errors = []
apply_schema(json.load(open(sys.argv[2])), schema, schema, "", errors)
sys.exit(1 if errors else 0)
PY

echo "=== nothing outside the graph and its options changes the queue ==="
sqlite3 "$DB" "
INSERT INTO nodes(id,text,status,metadata) VALUES
 ('wv-f00001','task: one','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"priority\":1}'),
 ('wv-f00002','task: two','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"]}'),
 ('wv-f00003','task: three','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"]}'),
 ('wv-f00004','decision: four','todo','{\"node_kind\":\"decision\",\"done_criteria\":[\"c\"]}');
INSERT INTO edges(source,target,type) VALUES ('wv-f00003','wv-f00002','blocks');"
base=$(q -- wv_work_queue_json agent-q 2>&1)
[ "$(jq -c '[.items[] | [.node_id, .disposition]]' <<<"$base")" = \
  '[["wv-f00001","runnable"],["wv-f00004","runnable"],["wv-f00003","runnable"],["wv-f00002","blocked"]]' ] &&
  ok "priority first, then a decision prerequisite, then the rest; the blocked node follows" ||
  bad "a live graph orders by priority and prerequisite" "$(jq -c '[.items[] | [.node_id, .disposition, .order]]' <<<"$base")"
same() { [ "$(jq -cS 'del(.items[].order.created_at)' <<<"$1")" = "$(jq -cS 'del(.items[].order.created_at)' <<<"$base")" ]; }
for env in "CLAUDECODE=1" "CODEX_SANDBOX=seatbelt" "TERM=xterm-256color" "WV_HARNESS=copilot"; do
  out=$(q "$env" -- wv_work_queue_json agent-q 2>&1)
  same "$out" && ok "$env changes nothing" || bad "$env changes nothing" "$out"
done
if command -v script >/dev/null 2>&1; then
  # util-linux takes the command after -c (script -qec CMD FILE); BSD script,
  # on macOS, takes it after the file (script -q FILE CMD...) and refuses -c
  # (wv-d1b24a). The flavour is probed as tests/test-data.sh probes it
  # (wv-f8e26d): --version is util-linux only. The running bash ("$BASH") is
  # named, never a bare bash (wv-586cc3).
  tty_cmd="for l in wv-config.sh wv-resolve-runtime.sh wv-db-lineage.sh wv-db.sh wv-validate.sh wv-graph-diff.sh wv-work-order-policy.sh wv-ready-facts.sh; do source $LIB/\$l 2>/dev/null; done; wv_work_queue_json agent-q"
  if script --version >/dev/null 2>&1; then
    tty_run=(script -qec "$BASH -c '$tty_cmd'" /dev/null)
  else
    tty_run=(script -q /dev/null "$BASH" -c "$tty_cmd")
  fi
  out=$(cd "$R" && WV_DB="$DB" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" "${tty_run[@]}" 2>&1 | tr -d '\r')
  same "$out" && ok "a terminal changes nothing" || bad "a terminal changes nothing" "$(head -c 300 <<<"$out")"
fi
# The same rows inserted in reverse order, into a fresh copy of the template.
cp "$TMP/template.db" "$TMP/rev.db"
sqlite3 "$TMP/rev.db" "
INSERT INTO edges(source,target,type) VALUES ('wv-f00003','wv-f00002','blocks');
INSERT INTO nodes(id,text,status,metadata) VALUES
 ('wv-f00004','decision: four','todo','{\"node_kind\":\"decision\",\"done_criteria\":[\"c\"]}'),
 ('wv-f00003','task: three','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"]}'),
 ('wv-f00002','task: two','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"]}'),
 ('wv-f00001','task: one','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"priority\":1}');"
out=$(cd "$R" && WV_DB="$TMP/rev.db" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" bash -c "for l in wv-config.sh wv-resolve-runtime.sh wv-db-lineage.sh wv-db.sh wv-validate.sh wv-graph-diff.sh wv-work-order-policy.sh wv-ready-facts.sh; do source '$LIB/'\$l 2>/dev/null; done; wv_work_queue_json agent-q" 2>&1)
# Lineage numbers follow insertion, and wv hotzone diff counts lineage, so the
# graph identity may differ; the order and every axis may not.
axes='[.items[] | {node_id, disposition, work_class, leverage, order: (.order | if . then del(.created_at) else . end)}]'
[ "$(jq -cS "$axes" <<<"$out")" = "$(jq -cS "$axes" <<<"$base")" ] &&
  ok "insertion order changes neither the order nor any axis" || bad "insertion order changes nothing" "$out"
o1='{"actor":{"id":"agent-q","session":"agent-q"},"commit_trailers":{"wv-f00001":1}}'
o2='{"commit_trailers":{"wv-f00001":1},"actor":{"session":"agent-q","id":"agent-q"}}'
a=$(q -- wv_work_queue_json agent-q "$o1" | jq -c .queue_identity); b=$(q -- wv_work_queue_json agent-q "$o2" | jq -c .queue_identity)
[ -n "$a" ] && [ "$a" = "$b" ] && ok "JSON key order of the observations changes nothing" || bad "key order changes nothing" "$a vs $b"

echo "=== queue identity ==="
ids() { jq -r ".queue_identity.$1" <<<"$2"; }
sqlite3 "$DB" ".backup $TMP/before.db"
sleep 1
later=$(q -- wv_work_queue_json agent-q 2>&1)
[ "$(ids identity_sha256 "$later")" = "$(ids identity_sha256 "$base")" ] && ok "time passing changes no identity" ||
  bad "time passing changes no identity"
[ "$(jq '[paths | map(tostring) | join(".") | select(test("generated|timestamp|_at$"; "i"))] | map(select(test("created_at") | not)) | length' <<<"$later")" = 0 ] &&
  ok "no generated time appears in the document" || bad "no generated time appears in the document"
out=$(w hotzone diff "$TMP/before.db" "$DB" 2>&1); [ "$?" = 0 ] && ok "computing the queue leaves the graph unchanged" ||
  bad "computing the queue leaves the graph unchanged" "$out"
sqlite3 "$DB" "UPDATE nodes SET text = 'task: two, reworded' WHERE id = 'wv-f00002';"
changed=$(q -- wv_work_queue_json agent-q 2>&1)
[ "$(ids graph_identity "$changed")" != "$(ids graph_identity "$base")" ] &&
  [ "$(ids identity_sha256 "$changed")" != "$(ids identity_sha256 "$base")" ] &&
  [ "$(ids policy_identity "$changed")" = "$(ids policy_identity "$base")" ] &&
  [ "$(ids options_identity "$changed")" = "$(ids options_identity "$base")" ] &&
  ok "a graph change makes a saved identity stale and leaves policy and options alone" ||
  bad "a graph change makes a saved identity stale" "$(jq -c .queue_identity <<<"$changed")"
other=$(q -- wv_work_queue_json agent-r 2>&1)
[ "$(ids options_identity "$other")" != "$(ids options_identity "$changed")" ] &&
  [ "$(ids graph_identity "$other")" = "$(ids graph_identity "$changed")" ] &&
  ok "another actor is another options identity over the same graph" || bad "another actor is another options identity"
[ "$(ids policy_identity "$base")" = "sha256:$have" ] && ok "the policy identity is the contract's" || bad "the policy identity is the contract's"

echo "=== a priority the stored shape does not admit ==="
# An older wv stored "P1" as a string (wv-edfa89); such a graph orders it as band 2.
sqlite3 "$DB" "INSERT INTO nodes(id,text,status,metadata) VALUES
 ('wv-f00005','task: legacy','todo','{\"node_kind\":\"task\",\"done_criteria\":[\"c\"],\"priority\":\"P1\"}');"
doc=$(q -- wv_work_queue_json agent-q 2>&1)
item() { jq -c --arg n "$1" '.items[] | select(.node_id == $n)' <<<"$doc"; }
[ "$(item wv-f00005 | jq -c '[.order.explicit_priority, [.reasons[] | select(.applies_to | index("order.explicit_priority")) | .code]]')" = '[2,["priority_default_band"]]' ] &&
  ok "a string priority orders as band 2 with a reason naming the field" || bad "a string priority orders as band 2" "$(item wv-f00005)"
[ "$(item wv-f00001 | jq -c '[.order.explicit_priority, [.reasons[] | select(.code == "explicit_priority") | .source]]')" = '[1,["metadata.priority"]]' ] &&
  ok "an integer priority orders as itself, sourced from metadata.priority" || bad "an integer priority orders as itself" "$(item wv-f00001)"

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
