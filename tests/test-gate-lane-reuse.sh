#!/usr/bin/env bash
# L1's lane reuse in docs/PROPOSAL-wv-gate-tax.md (wv-1f6ce0, decision
# wv-2277a0): a candidate lane whose inputs did not change since its last
# green run is not rerun.
#
# Prepared red, landed by wv-0e38a0 and wv-f098ab: a keyed lane (a scripts/
# file, or an invoking file outside it) records its suite results in the same
# store as the protected pass, rows at '@inputs:<key>' in test_results, under
# the frozen key, which hashes every invoking file as that lane's code has it.
# The planned WV_GATE_LANE_LEDGER file was never built; its "unreadable
# record" case is the store's: a row that is gone, or red, reruns its pass.
# Each case carries a control showing the gate ran and was admitted, so a
# count that moves means the lever, never a broken fixture.
export WV_TEST_SUITE=1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$SCRIPT_DIR/lib/bounded.sh"  # timeout(1) is GNU-only; macOS has none (wv-412db3)
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
run=0; pass=0
# shellcheck source=tests/fixtures/gate-lanes/setup.sh
source "$SCRIPT_DIR/fixtures/gate-lanes/setup.sh" || exit 1
probe_outcome() { tail -1 "$WV_GATE_LOG" | jq -r '.outcomes["tests/test-probe.sh"].outcome // "none"'; }
# What each lane's pool did, counted from its outcomes (wv-e7456f): reused, ran.
lane_rows() { tail -1 "$WV_GATE_LOG" | jq -r '[.lanes[]? | "\(.path) \(.suites_reused) \(.suites_ran)"] | join(";")'; }
# The probe's reuse rows, one per pass whose key differs (protected and lane).
probe_rows() { sqlite3 "$WV_DB" "SELECT count(*) FROM test_results WHERE suite='tests/test-probe.sh' AND path LIKE '@inputs:%';"; }

echo "controls: a changed invoking gate file runs in its own lane"
reset_all; fresh scripts/lib/wv-gate-pool.sh
gate
check "(control) the gate is admitted" "0" "$RC"
check "(control) the probe ran in the protected pass and in the lane" "2" "$(runs probe)"
check "(control) the record names the lane as a rerun" "scripts/lib/wv-gate-pool.sh 0 1" "$(lane_rows)"
check "(control) each pass recorded its own row under its own key" "2" "$(probe_rows)"  # fresh store

echo "L1: a retry of the same staged tree reruns nothing"
before=$(runs probe)
gate
check "(control) the retry is admitted" "0" "$RC"
check "(control) the protected pass reused its green result for the unchanged key" "reused" "$(probe_outcome)"
check "...and the lane, whose inputs did not change either, reruns nothing" "0" "$(( $(runs probe) - before ))"
check "...and the record says that lane reused, though its reuse mark was off (wv-e7456f)" \
    "scripts/lib/wv-gate-pool.sh 1 0" "$(lane_rows)"

echo "L1: a lane whose gate file changed reruns"
before=$(runs probe)
fresh scripts/lib/wv-gate-pool.sh
gate
check "(control) the gate is admitted" "0" "$RC"
check "a changed gate file reruns its lane and the protected pass" "2" "$(( $(runs probe) - before ))"

echo "L1: a pass whose record is gone reruns, and only that pass"
before=$(runs probe)
gate
check "(control) the retry is admitted, rerunning nothing" "0 0" "$RC $(( $(runs probe) - before ))"
before=$(runs probe)
rows=$(probe_rows)
# The two passes' rows are the newest; older keys' rows are kept beside them.
sqlite3 "$WV_DB" "DELETE FROM test_results WHERE rowid = (SELECT max(rowid) FROM test_results
    WHERE suite='tests/test-probe.sh' AND path LIKE '@inputs:%');"
check "(control) one current row is gone" "$((rows - 1))" "$(probe_rows)"
gate
check "(control) the gate is admitted" "0" "$RC"
check "the pass without a record reruns while the other reuses" "1" "$(( $(runs probe) - before ))"
check "...recording its row again" "$rows" "$(probe_rows)"

echo "L1: a red record reruns its pass, never certifies it"
sqlite3 "$WV_DB" "UPDATE test_results SET exit_code = 1 WHERE suite='tests/test-probe.sh' AND path LIKE '@inputs:%';"
before=$(runs probe)
gate
check "(control) the gate is admitted" "0" "$RC"
check "both passes rerun the suite their red rows record" "2" "$(( $(runs probe) - before ))"

echo ""
echo "test-gate-lane-reuse: Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
