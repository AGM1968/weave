#!/usr/bin/env bash
# Input-keyed suite reuse (wv-cb4913, gate-latency S5).
#
# The gate reuses a suite's green result only for exact frozen execution
# inputs: protected enforcement, provisioning, tools, environment and history,
# plus the frozen conf, suite file and mode/blob of changed files. For
# a suite whose complete input scope is declared under [inputs], the changed
# files in that scope or routed to it; for any other suite, every changed
# file, since routing records which suites catch a planted break, not what a
# suite reads (wv-f0bcc4). Pinned here:
#   - a retry after a one-file fix reruns only the declared suites that file
#     is an input of, and every undeclared selected suite;
#   - reuse never serves a result for different input bytes: a staged blob
#     differing from the tested one, a staged conf edit, a moved base, a deleted
#     input (also one still on disk), a mode change, an unrouted file staged
#     beside an undeclared suite's route, or a failed run all run the suite;
#   - unstaged repairs and map edits cannot change the frozen subject;
#   - a history-independent declaration permits scoped reuse across commits;
#   - the reuse decision is one timed call, reported apart from the suites;
#   - P3c's shadow sample (wv-7edbcb, WV_GATE_AUDIT=shadow), Fixture A through
#     the real hook: a reused green whose omitted dependency flipped is rerun
#     alone and recorded red, without changing the verdict or the reuse; with
#     its controls, cancellation, timeout, store failures, setup refusal,
#     errexit and candidate-lane exclusion.
#
# Every wv call runs in the fixture repository with this checkout's wv, and the
# last check proves the ledger rows landed in the fixture's database.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
export WV_CALL_SOURCE=test

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
HOOKS="$ROOT/scripts/hooks"

run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi; }
# Herestrings, not `printf | grep -q`: under pipefail grep leaving early makes
# the writer's SIGPIPE the pipeline's status (tests/test-assert-helper-safety.sh).
has()   { if grep -qF -- "$3" <<< "$2"; then ok "$1"; else bad "$1" "missing [$3] in: $(tail -5 <<< "$2")"; fi; }
hasnt() { if grep -qF -- "$3" <<< "$2"; then bad "$1" "unexpected [$3]"; else ok "$1"; fi; }

T=$(mktemp -d /tmp/wv-input-reuse-XXXXXX)
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/bin" "$T/cfg" "$T/marks"
ln -s "$ROOT/scripts/wv" "$T/bin/wv"
export PATH="$T/bin:$PATH"
# scripts/wv resolves its modules beside itself, and through a symlink that is
# $T/bin, so without this it falls back to the INSTALLED modules.
export WV_LIB_DIR="$ROOT/scripts"
export WV_HOT_ZONE="$T" WV_DB="$T/brain.db" WV_CONFIG_DIR="$T/cfg" WV_PROJECT_DIR="$T/work"
export WV_SUITE_LOG="$T/suite_runs.jsonl" WV_GATE_LOG="$T/gate_runs.jsonl"
export WV_AUTO_SYNC=0 WV_AUTO_CHECKPOINT=0 WV_REQUIRE_LEARNING=0 WV_RUN_CACHE=0
unset WV_GATE_PHASE WV_GATE_ID WV_GATE_CONTEXT WV_HOOK_REEXEC
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
MARK="$T/marks"

git init -q --bare "$T/remote.git"
git init -q -b main "$T/work"
cd "$T/work" || exit 1
git config user.name "Gate Test"; git config user.email gate@example.com; git config commit.gpgsign false
git remote add origin "$T/remote.git"
mkdir -p src tests .weave
# Frozen reuse belongs to the self-hosting boundary, not consumer checkout
# mode. Carry the actual protected gate so this still exercises real hooks.
cp -R "$ROOT/scripts" scripts
# Like the gate-lane fixture, this repository owns only scripts/ enforcement;
# source-only external checks are not dependencies of these reuse controls.
jq '.enforcement = ["scripts/"] | .invoking |= map(select(startswith("scripts/")))
    | .entry_points |= with_entries(select(.key | startswith("scripts/"))) | .shared = []' \
    scripts/hooks/gate-roles.json > "$T/fixture-roles.json" &&
    cat "$T/fixture-roles.json" > scripts/hooks/gate-roles.json
# Each suite logs a run and fails when its fail-marker exists.
for s in a b u; do
    printf '#!/bin/sh\necho run >> "%s/%s"\n[ -f "%s/%s-fail" ] && { echo "✗ planted %s failure"; exit 1; }\nexit 0\n' \
        "$MARK" "$s" "$MARK" "$s" "$s" > "tests/test-$s.sh"
    chmod +x "tests/test-$s.sh"
done
cat > .weave/test-map.conf <<'EOF'
[map]
src/a.sh = tests/test-a.sh
src/b.sh = tests/test-b.sh
src/c.sh = tests/test-a.sh
tests/test-a.sh = tests/test-a.sh
tests/test-b.sh = tests/test-b.sh
src/u.sh = tests/test-u.sh
[inputs]
tests/test-a.sh = src/a.sh src/c.sh tests/test-a.sh
tests/test-b.sh = src/b.sh tests/test-b.sh
EOF
printf '#!/bin/sh\necho a\n' > src/a.sh
printf '#!/bin/sh\necho b\n' > src/b.sh
printf '#!/bin/sh\necho c\n' > src/c.sh
printf '#!/bin/sh\necho u\n' > src/u.sh
printf 'helper\n' > src/x.sh
printf 'notes\n' > README
git add -A && git -c core.hooksPath=/dev/null commit -q -m "fixture"
wv add "reuse fixture node" --status=active --force --criteria="c1|c2" --risks=low >/dev/null 2>&1

runs() { [ -f "$MARK/$1" ] && wc -l < "$MARK/$1" | tr -d ' ' || echo 0; }
reset_runs() { rm -f "$MARK/a" "$MARK/b" "$MARK/u" "$MARK/d"; }
# Restores the caller's errexit rather than forcing it on: a forced set -e
# silently ended the suite when a section that had turned it off made a
# failing assignment, with no message (wv-7edbcb, epic wv-eb2307).
precommit() {
    local errexit=0
    case $- in *e*) errexit=1 ;; esac
    set +e
    OUT=$(bash "$HOOKS/pre-commit-weave.sh" 2>&1)
    RC=$?
    [ "$errexit" = 0 ] || set -e
}
commit_nohook() { git -c core.hooksPath=/dev/null commit -q -m "$1"; }
state() { wv test-status --inputs --suites="$1" ${2:+"$2"} 2>/dev/null | cut -f1; }
set -e

echo "router: [inputs] declares scopes, never routes"
check "a suite file named in [inputs] still routes only to itself" "tests/test-a.sh" \
    "$(wv impact --suites --files=tests/test-a.sh 2>/dev/null | jq -r '[.[].name] | sort | join(" ")')"

echo "test-status --inputs: states and usage"
printf '#!/bin/sh\necho a2\n' > src/a.sh
check "a suite with no row is unknown" "unknown" "$(state tests/test-a.sh)"
out=$(wv test-status --inputs --suites=tests/test-a.sh,tests/test-b.sh 2>/dev/null || true)
check "one line per suite, in order" "tests/test-a.sh tests/test-b.sh" "$(cut -f3 <<< "$out" | paste -sd ' ' -)"
check "each key is a 40-hex hash" "2" "$(cut -f2 <<< "$out" | grep -cE '^[0-9a-f]{40}$')"
key_a=$(awk -F'\t' '$3 == "tests/test-a.sh" { print $2 }' <<< "$out")
wv test-record tests/test-a.sh --exit=0 --inputs-key="$key_a" >/dev/null 2>&1
check "a green row for the current key is green" "green" "$(state tests/test-a.sh)"
check "...and only for that suite" "unknown" "$(state tests/test-b.sh)"
check "the unstaged edit is not what the index holds: staged is stale" "stale" "$(state tests/test-a.sh --staged)"
wv test-record tests/test-a.sh --exit=1 --inputs-key="$key_a" >/dev/null 2>&1
check "a failed run on the current key is red" "red" "$(state tests/test-a.sh)"
set +e; wv test-status --inputs >/dev/null 2>&1; rc=$?; set -e
check "--inputs without --suites is a usage error" "2" "$rc"
for i in $(seq 1 25); do wv test-record tests/test-b.sh --exit=0 --inputs-key="k$i" >/dev/null 2>&1; done
check "the ledger keeps the newest 20 keys per suite" "20 k25" \
    "$(sqlite3 "$T/brain.db" "SELECT COUNT(*) FROM test_results WHERE suite='tests/test-b.sh' AND path LIKE '@inputs:%';") $(
       sqlite3 "$T/brain.db" "SELECT fingerprint FROM test_results WHERE suite='tests/test-b.sh' AND path LIKE '@inputs:%' ORDER BY ran_at DESC, rowid DESC LIMIT 1;")"
wv test-record tests/test-b.sh --exit=0 --inputs-key=changed-during-run >/dev/null 2>&1
check "...and records no key for a run whose inputs moved under it" "0" \
    "$(sqlite3 "$T/brain.db" "SELECT COUNT(*) FROM test_results WHERE path = '@inputs:changed-during-run';")"
sqlite3 "$T/brain.db" "DELETE FROM test_results WHERE suite='tests/test-b.sh';"
git checkout -q -- src/a.sh

echo "pre-commit: a retry after a one-file fix reruns only what that file routes to"
printf '#!/bin/sh\necho a3\n' > src/a.sh
printf '#!/bin/sh\necho b3\n' > src/b.sh
git add src/a.sh src/b.sh
touch "$MARK/b-fail"; reset_runs; precommit
check "the first attempt fails on test-b" "1" "$RC"
check "...having run test-a" "1" "$(runs a)"
has "...and times the reuse decision apart from the suites" "$OUT" "reuse check: 2 suite(s) in"
rm -f "$MARK/b-fail"
printf '#!/bin/sh\necho b4\n' > src/b.sh; git add src/b.sh
reset_runs; precommit
check "the retry passes" "0" "$RC"
check "...reusing test-a, whose inputs did not change" "0" "$(runs a)"
has "...and says so" "$OUT" "reusing fresh green result for tests/test-a.sh (exact frozen execution inputs)"
check "...and running test-b, whose input did" "1" "$(runs b)"
# L0 of the gate-tax proposal (wv-f8c0ae): the gate record says what happened
# to each selected suite and why.
last_gate() { tail -1 "$WV_GATE_LOG" | jq -r "$1"; }
check "the gate record holds one outcome per selected suite" "tests/test-a.sh=reused tests/test-b.sh=ran" \
    "$(last_gate '.outcomes | to_entries | map("\(.key)=\(.value.outcome)") | sort | join(" ")')"
check "...a reuse names the input key it reused" "true" \
    "$(last_gate '.outcomes["tests/test-a.sh"].detail | test("^snapshot-v2:[0-9a-f]{64}$")')"
check "...a run names its exit and why it was not reused" "exit=0;stale" \
    "$(last_gate '.outcomes["tests/test-b.sh"].detail')"

echo "pre-commit: reuse never serves a result for different input bytes"
reset_runs; precommit
check "an unchanged retry reuses both" "0 0" "$(runs a) $(runs b)"
printf '#!/bin/sh\necho a5\n' > src/a.sh
reset_runs; precommit
check "an unstaged edit leaves the staged bytes' green result standing" "0" "$(runs a)"
printf '# routing note\n' >> .weave/test-map.conf
reset_runs; precommit
check "an unstaged map edit cannot change frozen reuse" "0 0" "$(runs a) $(runs b)"
git add .weave/test-map.conf
reset_runs; precommit
check "a staged map edit reruns every suite" "1 1" "$(runs a) $(runs b)"
git checkout -q -- src/a.sh
reset_runs; precommit
check "restoring only checkout bytes leaves frozen results reusable" "0" "$(runs a)"
reset_runs; precommit
check "...and are reused after that" "0" "$(runs a)"
git rm -q --cached src/c.sh; rm -f src/c.sh
reset_runs; precommit
check "a deleted routed input reruns its suite, not the other" "1 0" "$(runs a) $(runs b)"
git checkout -q HEAD -- src/c.sh
# The frozen suite cannot see a deleted input left in the checkout. A new
# a.sh distinguishes this combination from the earlier deletion's green key.
printf '#!/bin/sh\necho a9\n' > src/a.sh; git add src/a.sh
git rm -q --cached src/c.sh
reset_runs; precommit
check "a deletion still on disk runs its suite" "1" "$(runs a)"
reset_runs; precommit
check "...and is reused: the frozen suite never read the checkout copy" "0" "$(runs a)"
git add src/c.sh
printf '#!/bin/sh\necho a3\n' > src/a.sh; git add src/a.sh
reset_runs; precommit
check "restoring it returns to bytes already green: reused" "0" "$(runs a)"
commit_nohook "change a and b"
# The base pins every input the changed set does not list. Commit a routed
# input (c) under a staged one (a): the changed set is {a} before and after,
# so only the base can tell the key that c's bytes moved.
printf '#!/bin/sh\necho a8\n' > src/a.sh; git add src/a.sh
reset_runs; precommit
check "test-a runs for a staged change" "1" "$(runs a)"
reset_runs; precommit
check "...and its frozen result is reused" "0" "$(runs a)"
printf '#!/bin/sh\necho c9\n' > src/c.sh
git -c core.hooksPath=/dev/null commit -q -m "c only" -- src/c.sh
check "...the commit kept a staged" "src/a.sh" "$(git diff --cached --name-only)"
reset_runs; precommit
check "no upstream: a committed input under a staged one reruns its suite" "1" "$(runs a)"
git -c core.hooksPath=/dev/null commit -q -m "a8"

echo "pre-commit: upstream routing and conservative history-bound snapshot reuse"
git -c core.hooksPath=/dev/null push -q origin main 2>/dev/null
git branch -q --set-upstream-to=origin/main main
printf '#!/bin/sh\necho a6\n' > src/a.sh; git add src/a.sh
reset_runs; precommit
check "test-a runs for its change" "1" "$(runs a)"
commit_nohook "change a on top"
printf '#!/bin/sh\necho b6\n' > src/b.sh; git add src/b.sh
printf '#!/bin/sh\necho a6\n' > src/a.sh
reset_runs; precommit
check "the next commit (b only) runs test-b" "1" "$(runs b)"
check "...and does not select test-a" "0" "$(runs a)"
check "snapshot results do not certify legacy content-only keys" "stale" "$(state tests/test-a.sh --staged)"
printf '#!/bin/sh\necho a7\n' > src/a.sh; git add src/a.sh
reset_runs; precommit
check "...and a changed scoped input reruns its suite" "1" "$(runs a)"
git checkout -q HEAD -- src/a.sh

echo "pre-commit: undeclared suites key on every changed file (wv-f0bcc4)"
# src/x.sh routes nowhere, as prose_shape.py did for test-quality.sh although
# the module that selects it imports it. Staged beside src/u.sh, it is tested
# by test-u's run, so an edit to it must rerun test-u.
printf '#!/bin/sh\necho u2\n' > src/u.sh; printf 'helper 2\n' > src/x.sh
git add src/u.sh src/x.sh
reset_runs; precommit
check "test-u runs for its route" "1" "$(runs u)"
printf 'helper 3\n' > src/x.sh; git add src/x.sh
reset_runs; precommit
check "an edit to an unrouted file staged with it reruns the undeclared suite" "1" "$(runs u)"
printf 'helper 4\n' > src/x.sh; git add src/x.sh
reset_runs; precommit
check "a second unrouted edit cannot reuse the undeclared suite" "1" "$(runs u)"
chmod +x src/a.sh; git add src/a.sh
reset_runs; precommit
check "a mode-only input change reruns its suite" "1" "$(runs a)"

echo "frozen snapshot keys have a separate ledger namespace"
python3 -I "$ROOT/scripts/lib/wv-gate-suite.py" --repo "$PWD" \
    --tree "$(git write-tree)" --base "$(git rev-parse HEAD)" \
    --describe --work "$T/description" --provenance "$T/snapshot-plan.json" tests/test-a.sh
snapshot_state() {
    wv test-status --inputs --suites=tests/test-a.sh --snapshot-plan="$T/snapshot-plan.json" | cut -f1
}
check "legacy live-checkout green cannot certify a snapshot" "stale" "$(snapshot_state)"
snapshot_key=$(jq -r '.suites["tests/test-a.sh"].key' "$T/snapshot-plan.json")
wv test-record tests/test-a.sh --inputs-key="$snapshot_key" --exit=0 >/dev/null
check "a recorded frozen key is available independently of legacy rows" "green" "$(snapshot_state)"
wv test-record tests/test-a.sh --inputs-key="$snapshot_key" --exit=1 >/dev/null
check "a failed snapshot replaces its own green result" "red" "$(snapshot_state)"
printf '{"suites":{}}\n' > "$T/snapshot-plan.json"
snapshot_rc=0
wv test-status --inputs --suites=tests/test-a.sh --snapshot-plan="$T/snapshot-plan.json" \
    > "$T/missing-plan.out" 2>&1 || snapshot_rc=$?
check "an incomplete plan refuses instead of falling back to a legacy key" "1" "$snapshot_rc"

echo "P3c shadow sample, Fixture A through the real hook (wv-7edbcb)"
set +e
git add -A && commit_nohook "settle before the shadow fixture"
# d declares src/d.sh but reads src/dep.txt. Markers outside the tree make it
# sleep (cancellation, timeout) without touching its inputs.
# d-lock-store names a file the suite makes read-only while it runs: the
# shadow sample's outcome write then fails after its attempt was recorded.
# shellcheck disable=SC2016 # suite text: the suite expands it when it runs
printf '#!/bin/sh\necho run >> "%s/d"\n[ -f "%s/d-sleep" ] && { echo $$ > "%s/d-pid"; sleep 60; }\n[ -f "%s/d-lock-store" ] && { chmod 444 "$(cat "%s/d-lock-store")" && echo locked >> "%s/d-locked"; }\ngrep -qx ok src/dep.txt || { echo "✗ src/dep.txt is not ok"; exit 1; }\nexit 0\n' \
    "$MARK" "$MARK" "$MARK" "$MARK" "$MARK" "$MARK" > tests/test-d.sh
chmod +x tests/test-d.sh
printf '#!/bin/sh\necho d\n' > src/d.sh
echo ok > src/dep.txt
awk '{ print } /^\[map\]$/ { print "src/d.sh = tests/test-d.sh"; print "tests/test-d.sh = tests/test-d.sh" }
     /^\[inputs\]$/ { print "tests/test-d.sh = src/d.sh tests/test-d.sh" }' .weave/test-map.conf > "$T/map" &&
    cat "$T/map" > .weave/test-map.conf
git add -A && commit_nohook "shadow fixture"
git -c core.hooksPath=/dev/null push -q origin main 2>/dev/null
AUDIT_PY="$ROOT/scripts/lib/wv-gate-audit.py"
export WV_GATE_AUDIT_LOG="$T/audit/gate_audit.jsonl"
shadow() { WV_GATE_AUDIT=shadow precommit; }
# last_event <jq filter over the newest event of a kind>
last_event() { jq -sr --arg k "$1" "[.[] | select(.kind == \$k)] | last | $2" "$WV_GATE_AUDIT_LOG" 2>/dev/null; }
count_kind() { jq -s --arg k "$1" '[.[] | select(.kind == $k)] | length' "$WV_GATE_AUDIT_LOG" 2>/dev/null || echo 0; }
outcome_of() { last_gate ".outcomes[\"$1\"].outcome"; }

printf '#!/bin/sh\necho d2\n' > src/d.sh; git add src/d.sh
reset_runs; shadow
check "the original green: test-d runs and passes" "0 1" "$RC $(runs d)"
hasnt "...nothing was reused, so nothing was sampled" "$OUT" "shadow sample: rerunning"
suite_sha=$(git rev-parse :tests/test-d.sh)
echo bad > src/dep.txt; git add src/dep.txt
reset_runs; shadow
check "the omitted dependency flipped: the gate still passes, shadow observes" "0" "$RC"
check "...the ordinary path reused test-d (its key is unchanged)" "reused" "$(outcome_of tests/test-d.sh)"
check "...the all-reused gate still sampled: test-d reran alone, once" "1" "$(runs d)"
has "...and warned loudly, naming the suite" "$OUT" "SHADOW AUDIT: the reused green for tests/test-d.sh did not hold up"
check "(control) the suite script is unchanged since the original green" "$suite_sha" "$(git rev-parse :tests/test-d.sh)"
check "the store holds a conclusive shadow red for the reused key" \
    "fail shadow 1 $(last_gate '.outcomes["tests/test-d.sh"].detail')" \
    "$(last_event outcome '"\(.outcome) \(.mode) \(.recording) \(.key)"')"
check "...its evidence outlives the gate's cleanup: supervisor, completion and classification" "exited completed fail" \
    "$(last_event outcome '"\(.detail.supervisor.observed) \(.detail.completion.phase) \(.detail.classification.outcome)"')"
check "...the namespace is the admitted base's declaration, the plan's identity beside it" "true true" \
    "$(last_event outcome '"\(.declaration == .detail.declaration) \(.detail.identity.key == .key)"')"
out_sha=$(last_event outcome '.output_sha256')
has "...and the failing output is kept beside the store under its sha256" \
    "$(cat "$WV_GATE_AUDIT_LOG.d/$out_sha.log" 2>/dev/null)" "src/dep.txt is not ok"
check "shadow writes no revoke and no hold" "0 0" "$(count_kind revoke) $(count_kind hold)"
decl=$(last_event outcome '.declaration'); dkey=$(last_event outcome '.key')
check "...and leaves the namespace clear, with nothing pending" "clear {} []" \
    "$(python3 -I "$AUDIT_PY" status --repo "$PWD" --suite tests/test-d.sh --declaration "$decl" --key "$dkey" |
       jq -r '"\(.state) \(.shadow_pending_attempts) \(.pending_keys)"')"
reset_runs; shadow
check "the next same-input gate still reuses the ordinary green: shadow does not revoke" "0 reused" \
    "$RC $(outcome_of tests/test-d.sh)"
reset_runs; precommit
check "with shadow off the same green is reused: the audit variables are in no key" "0 reused 0" \
    "$RC $(outcome_of tests/test-d.sh) $(runs d)"
hasnt "...and nothing is sampled" "$OUT" "shadow sample"

printf '#!/bin/sh\necho b7\n' > src/b.sh; git add src/b.sh
reset_runs; shadow
check "a mixed selection: test-b runs, test-d is reused and sampled red, the gate passes" "0 1 1 ran reused" \
    "$RC $(runs b) $(runs d) $(outcome_of tests/test-b.sh) $(outcome_of tests/test-d.sh)"
reset_runs; shadow
check "(control) the independent suite, never checked, is sampled first and stays green" "0 1 0" \
    "$RC $(runs b) $(runs d)"
has "...and says so" "$OUT" "shadow sample: tests/test-b.sh passed again (recorded"
echo ok > src/dep.txt; git add src/dep.txt
reset_runs; shadow
check "(control) a passing omitted value: the least recently checked suite reruns green" "0 1" "$RC $(runs d)"
has "...recorded as a pass" "$OUT" "shadow sample: tests/test-d.sh passed again (recorded"
printf '#!/bin/sh\necho d3\n' > src/d.sh; git add src/d.sh
reset_runs; shadow
check "(control) an in-scope change takes the ordinary path" "0 ran" "$RC $(outcome_of tests/test-d.sh)"

echo "P3c shadow sample: cancellation, timeout and store failures"
touch "$MARK/d-sleep"; rm -f "$MARK/d-pid"
# The probe runs under gate_run_bounded, in its own process group, as in
# tests/test-gate-pool-order.sh: the cancelled gate's cleanup reaches its group.
cancel_out=$(WV_GATE_AUDIT=shadow bash -c '
    source "$1/scripts/lib/wv-gate-pool.sh"
    gate_run_bounded cancel-probe 300 bash -c "
        bash \"\$1/scripts/hooks/pre-commit-weave.sh\" > \"\$2/cancel.out\" 2>&1 & hook=\$!
        for ((n=0; n<600; n++)); do [ -s \"\$3/d-pid\" ] && break; sleep 0.1; done
        [ -s \"\$3/d-pid\" ] || { echo sample_started=no; kill -TERM \$hook; wait \$hook; exit 0; }
        kill -TERM \$hook; wait \$hook; result=\$?
        sleep 0.5
        kill -0 \$(cat \"\$3/d-pid\") 2>/dev/null && left=alive || left=gone
        echo hook_exit=\$result sample=\$left
    " _ "$1" "$2" "$3"
' _ "$ROOT" "$T" "$MARK" 2>&1)
check "a cancellation during the sample still cancels the gate and drains the sample" \
    "hook_exit=130 sample=gone" "$(grep -oE 'sample_started=no|hook_exit=[0-9]+ sample=[a-z]+' <<< "$cancel_out")"
check "...leaving a shadow attempt that is never enforcing pending state" "clear 0" \
    "$(python3 -I "$AUDIT_PY" status --repo "$PWD" --suite tests/test-d.sh --declaration "$decl" --key "$(last_event attempt .key)" |
       jq -r '"\(.state) \(.pending_keys | length)"')"
rm -f "$MARK/d-sleep" "$MARK/d-pid"
printf '#!/bin/sh\necho d4\n' > src/d.sh; git add src/d.sh
# The per-suite bound applies to every suite of the gate, not only the
# sample: a tight bound (3 s) failed the ordinary fixture suite on a loaded
# gate host before the sample ran (wv-88d2c7). SAMPLE_BOUND leaves an
# ordinary suite ample room; only the sleeping sample (60 s) reaches it, so
# only that case waits it out. Every case below keeps the same bound.
SAMPLE_BOUND=30
reset_runs; WV_GATE_TIMEOUT=$SAMPLE_BOUND shadow
check "(control) a green recorded under the sample bound" "0 ran" "$RC $(outcome_of tests/test-d.sh)"
touch "$MARK/d-sleep"
printf '#!/bin/sh\necho b8\n' > src/b.sh; git add src/b.sh
reset_runs; WV_GATE_TIMEOUT=$SAMPLE_BOUND shadow
check "a sample past the planned timeout leaves the verdict alone" "0 ran reused" \
    "$RC $(outcome_of tests/test-b.sh) $(outcome_of tests/test-d.sh)"
check "...and is recorded inconclusive, never a pass" "inconclusive timeout" \
    "$(last_event outcome '"\(.outcome) \(.reason | split(" ")[0])"')"
rm -f "$MARK/d-sleep"
log_sha() { cat "$WV_GATE_AUDIT_LOG" "$WV_GATE_AUDIT_LOG.head" 2>/dev/null | sha256sum | cut -d' ' -f1; }
# The store's own mode, restored by the EXIT trap too, so a suite that dies
# between a permission change and its restore leaves nothing read-only.
log_mode=$(stat -c %a "$WV_GATE_AUDIT_LOG" 2>/dev/null || stat -f %Lp "$WV_GATE_AUDIT_LOG")
restore_log() { chmod "$log_mode" "$WV_GATE_AUDIT_LOG" 2>/dev/null; rm -f "$MARK/d-lock-store"; }
trap 'restore_log; rm -rf "$T"' EXIT
before=$(log_sha); chmod 444 "$WV_GATE_AUDIT_LOG"
reset_runs; WV_GATE_TIMEOUT=$SAMPLE_BOUND shadow
restore_log
check "a failed attempt write: the gate passes and the sample runs unrecorded" "0 1" "$RC $(( $(runs b) + $(runs d) ))"
has "...and says it was not recorded" "$OUT" "UNRECORDED"
check "...the store is unchanged" "$before" "$(log_sha)"
# A failed outcome write after a recorded attempt. test-b is staged so it runs
# ordinarily, leaving test-d the only reused green and so the one sampled.
printf '#!/bin/sh\necho b9\n' > src/b.sh; git add src/b.sh
# conclusive <declaration> <key> — pass and fail outcomes for test-d there: the 30-rerun count.
conclusive() {
    jq -s --arg d "$1" --arg k "$2" '[.[] | select(.kind == "outcome" and .suite == "tests/test-d.sh"
        and .declaration == $d and .key == $k and (.outcome == "pass" or .outcome == "fail"))] | length' "$WV_GATE_AUDIT_LOG"
}
d_key=$(last_gate '.outcomes["tests/test-d.sh"].detail')  # the key the last gate reused for test-d
counted=$(conclusive "$decl" "$d_key")
echo "$WV_GATE_AUDIT_LOG" > "$MARK/d-lock-store"; rm -f "$MARK/d-locked"
reset_runs; WV_GATE_TIMEOUT=$SAMPLE_BOUND shadow
restore_log
check "(control) test-d alone was reused and sampled, and the store went read-only during that sample" \
    "ran reused 1 locked" "$(outcome_of tests/test-b.sh) $(outcome_of tests/test-d.sh) $(runs d) $(cat "$MARK/d-locked" 2>/dev/null)"
check "a failed outcome write: the verdict is unchanged" "0" "$RC"
has "...the warning says the outcome was not recorded" "$OUT" "the outcome could not be recorded"
has "...and names the observation UNRECORDED" "$OUT" "UNRECORDED"
repo_id=$(python3 -I "$AUDIT_PY" identity --repo "$PWD" | jq -r .repo)
gate_attempt=$(jq -sr --arg r "$repo_id" --arg d "$decl" --arg k "$d_key" '[.[] | select(.kind == "attempt"
    and .repo == $r and .suite == "tests/test-d.sh" and .declaration == $d and .key == $k)] | last | .attempt' "$WV_GATE_AUDIT_LOG")
check "the attempt was recorded first, under this namespace, key and attempt id, in shadow mode" "1 shadow" \
    "$(jq -sr --arg r "$repo_id" --arg d "$decl" --arg k "$d_key" --arg a "$gate_attempt" '[.[] | select(.kind == "attempt"
        and .repo == $r and .suite == "tests/test-d.sh" and .declaration == $d and .key == $k and .attempt == $a)]
        | "\(length) \(.[0].mode)"' "$WV_GATE_AUDIT_LOG")"
check "...and no outcome names that attempt" "0" \
    "$(jq -s --arg r "$repo_id" --arg d "$decl" --arg k "$d_key" --arg a "$gate_attempt" '[.[] | select(.kind == "outcome"
        and .repo == $r and .suite == "tests/test-d.sh" and .declaration == $d and .key == $k and .attempt == $a)] | length' "$WV_GATE_AUDIT_LOG")"
check "...it stays unresolved as shadow pending, never enforcing pending state" "clear true 0" \
    "$(python3 -I "$AUDIT_PY" status --repo "$PWD" --suite tests/test-d.sh --declaration "$decl" --key "$d_key" |
       jq -r --arg k "$d_key" --arg a "$gate_attempt" '"\(.state) \(.shadow_pending_attempts[$k] // [] | index($a) != null) \(.pending_keys | length)"')"
check "...and does not count toward the conclusive reruns" "$counted" "$(conclusive "$decl" "$d_key")"
reset_runs; WV_GATE_TIMEOUT=$SAMPLE_BOUND shadow
check "the next gate on the same inputs reuses the same ordinary green" "0 reused $d_key" \
    "$RC $(outcome_of tests/test-d.sh) $(last_gate '.outcomes["tests/test-d.sh"].detail')"
cp "$WV_GATE_AUDIT_LOG" "$T/torn.jsonl"; cp "$WV_GATE_AUDIT_LOG.head" "$T/torn.jsonl.head"; printf 'x' >> "$T/torn.jsonl"
reset_runs; WV_GATE_AUDIT_LOG="$T/torn.jsonl" WV_GATE_TIMEOUT=$SAMPLE_BOUND shadow
check "an unreadable store: the gate passes, nothing is sampled" "0 0" "$RC $(( $(runs b) + $(runs d) ))"
has "...and the sample is reported unavailable" "$OUT" "shadow sample: unavailable"

echo "P3c shadow sample: functions (setup refusal, malformed evidence, errexit, lanes)"
# The pool's own functions, sourced, with a stub worker that writes the
# evidence a setup refusal and a malformed completion leave.
fn() {
    (
        set -e
        source "$ROOT/scripts/lib/wv-gate-pool.sh"
        hook_progress() { echo "$*"; }
        # shellcheck disable=SC2030 # the subshell owns this pool state
        REPO_ROOT=$PWD _pc_pool_context=precommit _pc_pool_tag=fn WV_GATE_ID="fn-$1"
        _pc_suite_base=${FN_BASE:-$(git rev-parse HEAD)}
        _pc_out_dir=$(mktemp -d "$T/fn.XXXXXX"); mkdir "$_pc_out_dir/scratch"
        _pc_snapshot_args=(python3 -I "$ROOT/scripts/lib/wv-gate-suite.py" --repo "$PWD" --tree "$(git write-tree)"
            --mode auto --policy "$ROOT/scripts/lib/wv-gate-provision.json" --timeout 1800 --base "$(git rev-parse HEAD)")
        _pc_describe --work "$_pc_out_dir/scratch/d" --provenance "$_pc_out_dir/plan.json" tests/test-d.sh >/dev/null 2>&1
        _pc_suite_worker() {
            local p="$_pc_out_dir/plan.json"
            printf '{"version":1,"observed":"exited","status":1}\n' > "$_pc_out_dir/$1.outcome.json"
            case "$FN_EVIDENCE" in
                setup) jq -c --arg s "$2" '{version: 1, phase: "setup", launched: false, reason: "injected refusal",
                        suite: $s, tree, base, authority, context: "precommit", key: .suites[$s].key}' "$p" \
                        > "$_pc_out_dir/$1.completion.json" ;;
                malformed) echo 'not json' > "$_pc_out_dir/$1.completion.json" ;;
            esac
            return 1
        }
        _pc_sample_suite=tests/test-d.sh
        _pc_shadow_sample
        echo "survived errexit"
    ) 2>&1
}
fn_out=$(FN_EVIDENCE=setup fn setup)
has "a sample's nonzero status does not abort a caller under errexit" "$fn_out" "survived errexit"
check "a setup refusal is recorded inconclusive, never a pass" "inconclusive setup" \
    "$(last_event outcome '"\(.outcome) \(.reason | split(" ")[0])"')"
fn_out=$(FN_EVIDENCE=malformed fn malformed)
check "a malformed completion is recorded inconclusive" "fn-malformed inconclusive" \
    "$(last_event outcome '"\(.attempt) \(.outcome)"')"
before=$(log_sha)
fn_out=$(FN_BASE=0000000000000000000000000000000000000000 FN_EVIDENCE=setup fn nobase)
has "an unavailable admitted-base describe is reported unavailable" "$fn_out" "unavailable, no declaration at the admitted base"
check "...and records nothing" "$before" "$(log_sha)"
lane() {  # lane <repo> <slots|norecord> [audit] — the selection under a candidate lane, with a store call tripwire
    (
        source "$ROOT/scripts/lib/wv-gate-pool.sh"
        hook_progress() { echo "$*"; }
        _pc_audit() { touch "$T/lane-store-called"; }
        REPO_ROOT=$1 _pc_suite_base=$(git rev-parse HEAD)
        if [ "${3-shadow}" = unset ]; then unset WV_GATE_AUDIT; else WV_GATE_AUDIT=${3-shadow}; fi
        if [ "$2" = slots ]; then WV_GATE_SLOTS="$T/slots"; else _pc_pool_record=0; fi
        _pc_shadow_select '[{"suite":"tests/test-d.sh","cost":1}]'
        echo "picked=[$_pc_sample_suite]"
    ) 2>&1
}
store_called() { [ -e "$T/lane-store-called" ] && echo yes || echo no; rm -f "$T/lane-store-called"; }
git init -q "$T/fresh"; rm -f "$T/lane-store-called"
before=$(log_sha)
lane_out=$(lane "$T/fresh" slots)
check "a keyed lane job (WV_GATE_SLOTS, records) asks the store for a sample (wv-4f4141)" "yes" "$(store_called)"
lane_out=$(WV_GATE_AUDIT_LOG="$T/lane/gate_audit.jsonl" lane "$T/fresh" norecord)
has "a lane pool that records nothing never samples" "$lane_out" "not applicable (candidate lane records nothing)"
check "...makes no store call, creates no store and mints no repository identity" "no no no" \
    "$(store_called) $([ -e "$T/lane" ] && echo yes || echo no) $(
       [ -e "$T/fresh/.git/weave-repository-id" ] && echo yes || echo no)"
lane_out=$(lane "$PWD" norecord)
check "...and leaves an existing store unchanged" "no $before" "$(store_called) $(log_sha)"
# The switch (wv-4f4141): WV_GATE_AUDIT when set, else the checkout's local
# git config weave.gateAudit; neither set means no sample and no store call.
lane_out=$(lane "$T/fresh" slots unset)
check "with WV_GATE_AUDIT unset and no git config key, nothing is sampled" "no" "$(store_called)"
git -C "$T/fresh" config --local weave.gateAudit shadow
lane_out=$(lane "$T/fresh" slots unset)
check "...the checkout's git config weave.gateAudit=shadow switches it on" "yes" "$(store_called)"
lane_out=$(lane "$T/fresh" slots off)
check "...and an explicit WV_GATE_AUDIT overrides the git config key" "no" "$(store_called)"
git -C "$T/fresh" config --local --unset weave.gateAudit
set -e

echo "isolation"
check "ledger rows landed in the fixture's database" "yes" \
    "$( [ "$(sqlite3 "$T/brain.db" "SELECT COUNT(*) FROM test_results WHERE path LIKE '@inputs:%';" 2>/dev/null)" -gt 0 ] && echo yes || echo no)"

echo ""
echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
