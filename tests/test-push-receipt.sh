#!/usr/bin/env bash
# Prepared suite for L2 of docs/PROPOSAL-wv-gate-tax.md (wv-1f6ce0): the push
# reads one revision-bound receipt for its tip, and each receipt state gets
# the outcome the owner ruled (decision wv-2277a0, panel wv-75befb):
#   green, verified, matching, full coverage  admit
#   running (live lease)                      wait, never start a second run
#   missing or stale                          run the heavy tier inline
#   red                                       refuse
#   outcome unknown, or running past its lease refuse
#   fails verification or binding mismatch    refuse, as tamper
#   narrower than the tip's route map         refuse
# The receipt is host-independent from the start (panel Q5, wv-a2eb8a): tree,
# base, suites with input keys, map revision, tools, host, verdict, lease.
#
# Named target, for L2 to satisfy or rename here:
#   python3 -I scripts/lib/wv-gate-receipt.py check --repo R --receipts DIR
#       --tree T --base B --suites a,b --allow-host H --now EPOCH
#   reads DIR/<tree>.json and prints {"outcome": admit|wait|run|refuse,
#   "reason": "..."}.
# Every case is an expected failure (xfail) today because the checker is
# absent; the controls show the fixture receipts are real: the green one
# carries the keys describe() gives the tip, so its admit is a current receipt.
set -uo pipefail
export WV_TEST_SUITE=1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SUITE_PY="$ROOT/scripts/lib/wv-gate-suite.py"
CHECKER="$ROOT/scripts/lib/wv-gate-receipt.py"

run=0; pass=0; xfail=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi; }
xfail() {
    if [ "$2" = "$3" ]; then ok "$1 (L2 landed: promote to check)"
    else xfail=$((xfail+1)); echo "  [XFAIL] $1"; echo "      desired [$2], today [$3]: $4"; fi
}

T=$(mktemp -d "${TMPDIR:-/tmp}/wv-push-receipt-XXXXXX")
trap 'rm -rf "$T"' EXIT
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
unset WV_GATE_BASE WV_GATE_TREE WV_GATE_PHASE WV_GATE_ID WV_GATE_CONTEXT
W="$T/work"
git init -q -b main "$W"; cd "$W" || exit 1
git config user.name "Gate Test"; git config user.email gate@example.com; git config commit.gpgsign false
mkdir -p src tests .weave
echo one > src/x
printf '#!/bin/sh\nexit 0\n' > tests/test-heavy-a.sh
printf '#!/bin/sh\nexit 0\n' > tests/test-heavy-b.sh
printf '[map]\nsrc/ = tests/test-heavy-a.sh tests/test-heavy-b.sh\n' > .weave/test-map.conf
git add -A && git -c core.hooksPath=/dev/null commit -q -m base
BASE=$(git rev-parse HEAD)
echo two > src/x; git add -A && git -c core.hooksPath=/dev/null commit -q -m tip
TIP=$(git rev-parse HEAD); TREE=$(git rev-parse "HEAD^{tree}")
OLD_TREE=$(git rev-parse "HEAD~1^{tree}")
SUITES="tests/test-heavy-a.sh,tests/test-heavy-b.sh"
HOST=verifier-1
NOW=2000000000

python3 -I "$SUITE_PY" --repo "$W" --tree "$TIP" --base "$BASE" --describe --work "$T/describe" \
    --provenance "$T/plan.json" tests/test-heavy-a.sh tests/test-heavy-b.sh >/dev/null 2>"$T/describe.err"
desc_rc=$?
# green — the receipt a finished verifier writes for the tip.
jq --arg tree "$TREE" --arg base "$BASE" --arg host "$HOST" '{
    version: 1, tree: $tree, base: $base, host: $host, state: "done", verdict: "green",
    map_revision: (.suites | to_entries[0].value.identity.maps),
    tools: (.suites | to_entries[0].value.identity.tools),
    suites: (.suites | map_values({key, verdict: "green"}))}' "$T/plan.json" > "$T/green.json" 2>/dev/null

echo "controls: the fixture receipts are real"
check "(control) describe keyed both heavy suites for the tip" "0 2" \
    "$desc_rc $(jq -r '[.suites[].key | select(startswith("snapshot-v2:"))] | length' "$T/plan.json" 2>/dev/null)"
check "(control) the green receipt carries the tip's keys for every selected suite" "true" \
    "$(jq -rn --slurpfile r "$T/green.json" --slurpfile p "$T/plan.json" \
        '($r[0].suites | map_values(.key)) == ($p[0].suites | map_values(.key)) and $r[0].tree != null' 2>/dev/null)"
check "(control) the tip and the stale receipt's tree are different trees" "true" \
    "$([ "$TREE" != "$OLD_TREE" ] && echo true || echo false)"

# outcome <dir> [extra args] — the checker's outcome, or "absent" today.
outcome() {
    local dir=$1; shift
    [ -f "$CHECKER" ] || { echo absent; return; }
    python3 -I "$CHECKER" check --repo "$W" --receipts "$dir" --tree "$TREE" --base "$BASE" \
        --suites "$SUITES" --allow-host "$HOST" --now "$NOW" "$@" 2>/dev/null | jq -r '.outcome // "none"' 2>/dev/null
}
# case <name> <jq filter over green> — a receipt directory holding that variant for the tip.
case_dir() {
    mkdir -p "$T/$1"
    jq "$2" "$T/green.json" > "$T/$1/$TREE.json"
    echo "$T/$1"
}
why="scripts/lib/wv-gate-receipt.py does not exist"

echo "L2: receipt states and their outcomes"
xfail "green, verified, matching and covering every selected suite: admit" "admit" "$(outcome "$(case_dir green .)")" "$why"
xfail "running under a live lease: wait for that run" "wait" \
    "$(outcome "$(case_dir running ".state = \"running\" | .verdict = null | .lease_expires = $((NOW + 600))")")" "$why"
mkdir -p "$T/missing"
xfail "missing: run the heavy tier inline" "run" "$(outcome "$T/missing")" "$why"
mkdir -p "$T/stale"; jq --arg t "$OLD_TREE" '.tree = $t' "$T/green.json" > "$T/stale/$OLD_TREE.json"
xfail "stale (only an older tree's receipt): run the heavy tier inline" "run" "$(outcome "$T/stale")" "$why"
xfail "red: refuse, since a rerun would be the retry that turns a red green" "refuse" \
    "$(outcome "$(case_dir red '.verdict = "red" | .suites["tests/test-heavy-b.sh"].verdict = "red"')")" "$why"
xfail "outcome unknown (the run was killed or the host shut down): refuse" "refuse" \
    "$(outcome "$(case_dir unknown '.state = "unknown" | .verdict = null')")" "$why"
xfail "running past its lease (writer dead): refuse as outcome unknown" "refuse" \
    "$(outcome "$(case_dir dead ".state = \"running\" | .verdict = null | .lease_expires = $((NOW - 600))")")" "$why"
mkdir -p "$T/malformed"; printf '{"version": 1, "tree": ' > "$T/malformed/$TREE.json"
xfail "fails verification (malformed): refuse as tamper" "refuse" "$(outcome "$T/malformed")" "$why"
xfail "fails verification (a binding field missing): refuse as tamper" "refuse" "$(outcome "$(case_dir nohost 'del(.host)')")" "$why"
xfail "forged tree (filed under the tip, bound to another tree): refuse" "refuse" \
    "$(outcome "$(case_dir forged ".tree = \"$OLD_TREE\"")")" "$why"
xfail "an input key that does not match the tip's: refuse" "refuse" \
    "$(outcome "$(case_dir badkey '.suites["tests/test-heavy-a.sh"].key = "snapshot-v1:0000"')")" "$why"
xfail "a tool identity that does not match: refuse" "refuse" \
    "$(outcome "$(case_dir badtool '.tools = {"bash": "forged"}')")" "$why"
xfail "a host outside the allowed set: refuse" "refuse" "$(outcome "$(case_dir badhost '.host = "elsewhere"')")" "$why"
xfail "green but narrower than the tip's route map: refuse" "refuse" \
    "$(outcome "$(case_dir narrow 'del(.suites["tests/test-heavy-b.sh"])')")" "$why"
xfail "green citing a map revision the tip does not have, with no retirement record: refuse" "refuse" \
    "$(outcome "$(case_dir badmap '.map_revision = ["0000000000000000000000000000000000000000"]')")" "$why"

variants=0; broken=""
for f in "$T"/*/"$TREE".json; do
    case "$f" in */malformed/*|*/green/*) continue ;; esac
    variants=$((variants+1))
    jq -e . "$f" >/dev/null 2>&1 && ! cmp -s "$f" "$T/green.json" || broken+=" ${f#"$T"/}"
done
check "(control) each of the 11 tip variants is valid JSON and differs from the green receipt" "11:" \
    "$variants:$broken"

echo ""
echo "test-push-receipt: Results: $pass/$run passed, $xfail expected failure(s) for L2"
[ "$pass" -eq "$run" ]
