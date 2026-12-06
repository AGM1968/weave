#!/usr/bin/env bash
# The frozen classification corpus for the read-only work-order queue (wv-5099c3).
#
# tests/fixtures/queue-corpus/ holds graph snapshots with owner-reviewed expected
# labels (disposition, work class, leverage). This suite proves the checker
# loads the corpus and refuses it when a label is missing, a value is outside
# the proposal vocabulary, a required shape has no fixture, or fixture text
# carries repository-sensitive content. A checker run only over a clean corpus
# reports clean whether it works or not, so each refusal is made real on a copy.

set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/tests/lib/queue-corpus-check.py"
CORPUS="$ROOT/tests/fixtures/queue-corpus"
# The fixture count is the directory's, never a pinned number (wv-0829fa); none is a failure.
FIXTURES=("$CORPUS"/*.json); NFX=${#FIXTURES[@]}; [ -e "${FIXTURES[0]}" ] || NFX=0
TMP=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf "$TMP"' EXIT

pass=0
run=0
ok()  { echo "  ✓ $1"; pass=$((pass + 1)); run=$((run + 1)); }
bad() { echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; run=$((run + 1)); }
check() { python3 -I "$TOOL" --root "$ROOT" "$@"; }

# copy the corpus, apply one jq edit to one fixture, return the copy's path
mutate() {
  local file="$1" prog="$2" dir="$TMP/case$run"
  rm -rf "$dir"; cp -r "$CORPUS" "$dir"
  jq "$prog" "$CORPUS/$file" > "$dir/$file"
  echo "$dir"
}

echo "=== Queue Corpus Tests ==="

echo "--- the corpus itself ---"
out=$(check 2>&1); rc=$?
[ "$rc" = 0 ] && ok "the corpus loads clean" || bad "the corpus loads clean" "$out"
[ "$NFX" -gt 0 ] && [[ "$out" == *"queue corpus: $NFX fixtures,"* ]] && ok "every fixture file is loaded" || bad "every fixture file is loaded" "$out"
# The labels were ruled on 2026-11-26 (judge panel plus owner); the committed corpus
# stays fully reviewed, so a new fixture cannot land with proposed labels unnoticed.
out=$(check --require-reviewed 2>&1); rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"0 proposed"* ]] && [[ "$out" == *"extension codes in use: none"* ]] &&
  ok "every committed fixture is owner-reviewed and uses only ruled codes" ||
  bad "every committed fixture is owner-reviewed and uses only ruled codes" "$out"

echo "--- refusals ---"
dir=$(mutate 03-p0-epic-unlinked-leaf.json 'del(.expected["wv-03003"])')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"missing label for open node wv-03003"* ]] &&
  ok "a missing node label fails and names the node" || bad "a missing node label fails and names the node" "$out"

dir=$(mutate 07-text-blocked-no-edge.json 'del(.expected["wv-07002"].leverage)')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-07002: missing label leverage"* ]] &&
  ok "a missing axis fails and names the axis" || bad "a missing axis fails and names the axis" "$out"

dir=$(mutate 09-children-done-parent-open.json '.expected["wv-09002"] = {"disposition":"runnable","work_class":"unknown","leverage":"leaf"}')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"not an open snapshot node"* ]] &&
  ok "a label on a done node fails" || bad "a label on a done node fails" "$out"

dir=$(mutate 04-high-risk-orphan.json '.expected["wv-04001"].disposition = "urgent"')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"disposition 'urgent' is not in the proposal vocabulary"* ]] &&
  ok "an axis value outside the vocabulary fails" || bad "an axis value outside the vocabulary fails" "$out"

dir=$(mutate 04-high-risk-orphan.json '.expected["wv-04001"].caveats += ["made_up_code"]')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"unknown caveat code 'made_up_code'"* ]] &&
  ok "an unknown reason code fails" || bad "an unknown reason code fails" "$out"

dir=$(mutate 06-task-as-container.json '.graph.edges += [{"source":"wv-06002","target":"wv-06999","type":"implements"}]')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"is not a snapshot node"* ]] &&
  ok "an edge to a node outside the snapshot fails" || bad "an edge to a node outside the snapshot fails" "$out"

dir=$(mutate 06-task-as-container.json '.graph.edges[0].type = "depends_on"')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"edge type 'depends_on' is not a contract type"* ]] &&
  ok "an edge type outside the contract fails" || bad "an edge type outside the contract fails" "$out"

dir=$(mutate 10-evidence-recapture.json '.expected_order |= .[0:2]')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"expected_order must list each runnable node exactly once"* ]] &&
  ok "an order that drops a runnable node fails" || bad "an order that drops a runnable node fails" "$out"

dir="$TMP/case-shape"; rm -rf "$dir"; cp -r "$CORPUS" "$dir"; rm "$dir/11-reserved-slots.json"
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"no fixture for required shape 'reserved-slot-nodes'"* ]] &&
  ok "a required shape with no fixture fails" || bad "a required shape with no fixture fails" "$out"

dir="$TMP/case-empty"; mkdir -p "$dir"
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"no fixtures"* ]] &&
  ok "an empty corpus fails rather than reading as clean" || bad "an empty corpus fails rather than reading as clean" "$out"

echo "--- graph meaning (wv-d92d61) ---"
# supersedes runs old -> new (contracts/edge-types-v1.json, target_newer_or_declared).
dir=$(mutate 13-competing-plans.json '(.graph.edges[] | select(.type=="supersedes")) |= (.source="wv-0d004" | .target="wv-0d003")')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"supersedes wv-0d004 -> wv-0d003 runs new -> old"* ]] &&
  ok "a supersedes edge against the declared order fails" || bad "a supersedes edge against the declared order fails" "$out"
dir=$(mutate 13-competing-plans.json 'del(.graph.nodes[] | select(.id=="wv-0d003") | .metadata.superseded_by)')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"supersedes wv-0d003 -> wv-0d004 declares no order"* ]] &&
  ok "a supersedes edge with no declared order fails" || bad "a supersedes edge with no declared order fails" "$out"
dir=$(mutate 13-competing-plans.json 'del(.graph.nodes[] | select(.id=="wv-0d003") | .metadata.superseded_by)
  | (.graph.nodes[] | select(.id=="wv-0d003")) += {"created_at":"2026-11-01T00:00:00Z"}
  | (.graph.nodes[] | select(.id=="wv-0d004")) += {"created_at":"2026-11-20T00:00:00Z"}')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "created_at order alone satisfies the contract" || bad "created_at order alone satisfies the contract" "$out"
# A deferral is what wv_deferral_metadata_predicate reads: deferred, blocked_until, blocked_on.
dir=$(mutate 15-deferred-implementation-landed.json 'del(.graph.nodes[0].metadata.deferred)')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-0f001 marks deferral only by deferral_kind"* ]] &&
  [[ "$out" == *"wv-0f001 is labelled active_deferral but carries no deferral"* ]] &&
  ok "a deferral marked only by deferral_kind fails" || bad "a deferral marked only by deferral_kind fails" "$out"
dir=$(mutate 15-deferred-implementation-landed.json 'del(.graph.nodes[0].metadata.deferred) | .graph.nodes[0].metadata.blocked_on = "an outside release"')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "blocked_on is a deferral the authority reads" || bad "blocked_on is a deferral the authority reads" "$out"
dir=$(mutate 15-deferred-implementation-landed.json 'del(.graph.nodes[0].metadata.deferred) | .graph.nodes[0].metadata.blocked_until = "2020-01-01"')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"labelled active_deferral but carries no deferral"* ]] &&
  ok "a blocked_until in the past is not a deferral" || bad "a blocked_until in the past is not a deferral" "$out"

# Q9 ruling: wv ready never lists a finding, so the queue labels one deferred.
dir=$(mutate 17-overlap-clusters.json '.expected["wv-11002"] = {"disposition":"runnable","work_class":"unknown","leverage":"leaf"}')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-11002 is kind finding, which wv ready never lists"* ]] &&
  ok "a finding labelled like a task fails" || bad "a finding labelled like a task fails" "$out"
dir=$(mutate 04-high-risk-orphan.json '.expected["wv-04001"].reasons += ["kind_not_ready_work"]')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-04001 carries kind_not_ready_work but is kind"* ]] &&
  ok "kind_not_ready_work on a kind ready lists fails" || bad "kind_not_ready_work on a kind ready lists fails" "$out"

echo "--- authority agreement (wv-acfa1e) ---"
# Claim policy: --continue adopts only the coarse or legacy id (_work_claim_held_by_other).
dir=$(mutate 01-claims-local.json '(.graph.nodes[] | select(.id=="wv-01004") | .metadata.claimed_by) = "agent-a-h0002"')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-01004 is labelled claimed_by_own_earlier_session, which its authority does not support"* ]] &&
  ok "another session digest of the same actor is not an adoptable earlier claim" ||
  bad "another session digest of the same actor is not an adoptable earlier claim" "$out"
dir=$(mutate 01-claims-local.json '(.graph.nodes[] | select(.id=="wv-01004") | .metadata.claimed_by) = "agent-a-s0002"
  | .observations.actor.legacy = "agent-a-s0002"')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "the legacy -s id is an adoptable earlier claim" || bad "the legacy -s id is an adoptable earlier claim" "$out"
dir=$(mutate 01-claims-local.json '.expected["wv-01001"].reasons = []')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-01001 meets claimed_by_self by its authority but the label omits it"* ]] &&
  ok "a label omitting the observing session's own claim fails" || bad "a label omitting the observing session's own claim fails" "$out"
# Field registry: contracts/node-field-registry-v1.json.
dir=$(mutate 18-invalid-metadata-shape.json '(.graph.nodes[] | select(.id=="wv-12003") | .metadata.risk_level) = "critical"')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-12003 meets invalid_metadata_shape by its authority but the label omits it"* ]] &&
  ok "a risk level outside the registry enum needs invalid_metadata_shape" ||
  bad "a risk level outside the registry enum needs invalid_metadata_shape" "$out"
dir=$(mutate 18-invalid-metadata-shape.json '(.graph.nodes[] | select(.id=="wv-12002") | .metadata.claimed_by) = "agent-z"')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-12002 is labelled invalid_metadata_shape, which its authority does not support"* ]] &&
  ok "a string claim is not invalid metadata" || bad "a string claim is not invalid metadata" "$out"
# superseded_by names a node: the supersedes edge must join them.
dir=$(mutate 19-missing-semantic-edge.json '.graph.edges += [{"source":"wv-13001","target":"wv-13002","type":"supersedes"}]')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-13001 is labelled missing_semantic_edge, which its authority does not support"* ]] &&
  ok "a superseded_by joined by its edge is not a missing edge" || bad "a superseded_by joined by its edge is not a missing edge" "$out"
# Criteria threshold: more than 50 is suspicious (owner ruling 2026-11-26).
dir=$(mutate 20-criteria-threshold.json '(.graph.nodes[] | select(.id=="wv-14001") | .metadata.done_criteria) += ["criterion 51"]')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-14001 meets suspicious_criteria_cardinality by its authority but the label omits it"* ]] &&
  ok "51 criteria need suspicious_criteria_cardinality" || bad "51 criteria need suspicious_criteria_cardinality" "$out"

# S1c (wv-202a30): superseded_open follows the supersedes edge, overlap the provider's pairs.
dir=$(mutate 21-superseded-open.json '.graph.edges |= map(select(.type != "supersedes" or .source != "wv-15002"))')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-15002 is labelled superseded_open, which its authority does not support"* ]] &&
  ok "superseded_open without a supersedes edge fails" || bad "superseded_open without a supersedes edge fails" "$out"
dir=$(mutate 22-overlap-joined-pairs.json '.graph.edges += [{"source":"wv-16009","target":"wv-1600a","type":"relates_to"}]')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-16009 is labelled overlap_candidate, which its authority does not support"* ]] &&
  ok "an overlap pair an edge joins cannot carry overlap_candidate" || bad "an overlap pair an edge joins cannot carry overlap_candidate" "$out"
dir=$(mutate 14-overlapping-measurements.json 'del(.observations.overlap_pairs)')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"wv-0e003 is labelled overlap_candidate, which its authority does not support"* ]] &&
  ok "overlap_candidate with no provider observation fails" || bad "overlap_candidate with no provider observation fails" "$out"

echo "--- neutral text ---"
for case in "a path|/home/someone/repo" "a URL|see https://example.org/x" "a host:path|mirror at box:/srv/repo" \
            "an email address|ask someone@example.org" "an IP address|on 192.168.0.4"; do
  label="${case%%|*}"; text="${case#*|}"
  dir=$(T="$text" mutate 12-suite-cost.json '.graph.nodes[0].text = env.T')
  out=$(check "$dir" 2>&1); rc=$?
  [ "$rc" = 1 ] && [[ "$out" == *"repository-sensitive text"* ]] &&
    ok "fixture text with $label fails" || bad "fixture text with $label fails" "$out"
done
dir=$(mutate 12-suite-cost.json '.graph.nodes[0].text = "fix: follows wv-abc123"')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"node id wv-abc123 is not in this snapshot"* ]] &&
  ok "a graph node id from outside the snapshot fails" || bad "a graph node id from outside the snapshot fails" "$out"
dir=$(mutate 12-suite-cost.json '.provenance.note = "copied from /home/someone/notes"')
out=$(check "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && ok "provenance may cite node ids but not paths" || bad "provenance may cite node ids but not paths" "$out"

echo "--- owner review ---"
dir="$TMP/case-reviewed"; rm -rf "$dir"; mkdir -p "$dir"
for f in "$CORPUS"/*.json; do jq '.review.state = "owner-reviewed"' "$f" > "$dir/$(basename "$f")"; done
out=$(check --require-reviewed "$dir" 2>&1); rc=$?
[ "$rc" = 0 ] && ok "--require-reviewed passes when every fixture is owner-reviewed" ||
  bad "--require-reviewed passes when every fixture is owner-reviewed" "$out"
jq '.review.state = "proposed"' "$CORPUS/05-missing-criteria.json" > "$dir/05-missing-criteria.json"
out=$(check --require-reviewed "$dir" 2>&1); rc=$?
[ "$rc" = 1 ] && [[ "$out" == *"05-missing-criteria.json: labels not owner-reviewed"* ]] &&
  ok "--require-reviewed fails on a proposed fixture and names it" ||
  bad "--require-reviewed fails on a proposed fixture and names it" "$out"

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
