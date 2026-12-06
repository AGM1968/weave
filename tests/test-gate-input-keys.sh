#!/usr/bin/env bash
# Reuse keys follow the content of a suite's inputs, not the commit: L1 of
# docs/PROPOSAL-wv-gate-tax.md, key v2 (wv-4a6d5e, decision wv-bc53ce).
#
# describe() in scripts/lib/wv-gate-suite.py keys a suite by the blob ids of
# its whole input set in the frozen tree: a declared [inputs] scope that
# covers every route to the suite, else the whole tree. Graph state is in the
# key only for a suite that reads it; the base commit (history) only for one
# that reads it, declares it, or runs under an executor. The v1 key held the
# base commit twice and every scripts/ file at the base, so no key survived a
# new base (prepared under wv-1f6ce0; L0 measured 0 of 115 reused).
#
# The backing of a declaration is a sampled differential rerun (wv-bc53ce,
# phase 3). Fixture A, key level (P3c, wv-7edbcb): a suite that reads a file
# its declaration omits keeps its key when that file flips, so a recorded
# green would be reused, and only a solo rerun shows it red. The real hook's
# shadow sample is pinned in tests/test-gate-input-reuse.sh.
set -uo pipefail
export WV_TEST_SUITE=1
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
SUITE_PY="$ROOT/scripts/lib/wv-gate-suite.py"
POLICY="$ROOT/scripts/lib/wv-gate-provision.json"

run=0; pass=0; xfail=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi; }
# xfail <label> <desired> <actual> <why it fails today>
xfail() {
    if [ "$2" = "$3" ]; then ok "$1 (landed: promote to check)"
    else xfail=$((xfail+1)); echo "  [XFAIL] $1"; echo "      desired [$2], today [$3]: $4"; fi
}

T=$(mktemp -d "${TMPDIR:-/tmp}/wv-input-keys-XXXXXX")
trap 'rm -rf "$T"' EXIT
unset GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE
unset WV_GATE_BASE WV_GATE_TREE WV_GATE_PHASE WV_GATE_ID WV_GATE_CONTEXT
W="$T/work"
git init -q -b main "$W"; cd "$W" || exit 1
git config user.name "Gate Test"; git config user.email gate@example.com; git config commit.gpgsign false
mkdir -p src/a src/b src/c scripts/lib tests .weave
echo a1 > src/a/x; echo b1 > src/b/y; echo c1 > src/c/z
printf '#!/bin/sh\nexit 0\n' > scripts/lib/unused.sh
printf '#!/bin/sh\nexit 0\n' > tests/test-a.sh
printf '#!/bin/sh\nexit 0\n' > tests/test-b.sh
printf '#!/bin/sh\nexit 0\n' > tests/test-u.sh
printf '#!/bin/sh\ncat .weave/state.sql >/dev/null\n' > tests/test-graph.sh
# shellcheck disable=SC2016 # suite text: the suite expands it when it runs
printf '#!/bin/sh\ngit show "$WV_GATE_BASE:src/a/x" >/dev/null\n' > tests/test-hist.sh
printf '#!/bin/sh\nexit 0\n' > tests/test-wide.sh
printf '#!/bin/sh\nwv status >/dev/null\n' > tests/test-wvbare.sh
# shellcheck disable=SC2016 # suite text: the suite expands it when it runs
printf '#!/bin/sh\nexport WV_HOT_ZONE="$TMPDIR/z"\nwv status >/dev/null\n' > tests/test-wviso.sh
echo s0 > .weave/state.sql
cat > .weave/test-map.conf <<'MAP_EOF'
[map]
src/a/ = tests/test-a.sh
src/b/ = tests/test-b.sh
src/c/ = tests/test-wide.sh
[inputs]
tests/test-a.sh = src/a/
tests/test-b.sh = src/b/
tests/test-hist.sh = src/a/
tests/test-wide.sh = src/a/
MAP_EOF
git add -A && git -c core.hooksPath=/dev/null commit -q -m fixture

# key <suite> [plan-copy] — the key describe() gives the staged tree on HEAD.
# Called in $(...), so each call makes its own directory: a counter would not
# survive the subshell, and describe refuses a work directory that exists.
key() {
    local d
    d=$(mktemp -d "$T/describe.XXXXXX") || { echo "mktemp-failed"; return; }
    python3 -I "$SUITE_PY" --repo "$W" --tree "$(git write-tree)" --base "$(git rev-parse HEAD)" \
        --describe --work "$d/work" --provenance "$d/plan.json" "$1" >/dev/null 2>"$d/err" || { echo "describe-failed"; return; }
    [ -z "${2:-}" ] || cp "$d/plan.json" "$2"
    jq -r --arg s "$1" '.suites[$s].key' "$d/plan.json"
}
v2() { [[ "$1" =~ ^snapshot-v2:[0-9a-f]{64}$ ]] && echo yes || echo "no: $1"; }
land() { git add -A && git -c core.hooksPath=/dev/null commit -q -m "$1"; }
clean() { git reset -q; git checkout -q -- .; }

echo "controls: the harness computes v2 keys"
ka=$(key tests/test-a.sh "$T/ka.json")
check "describe gives suite a a snapshot-v2 key" "yes" "$(v2 "$ka")"
check "the same tree on the same base gives the same key" "$ka" "$(key tests/test-a.sh)"
check "the identity names no base commit for a suite that does not read history" "null null false" \
    "$(jq -r '.suites["tests/test-a.sh"].identity | "\(.history) \(.input_base) \(has("enforcement"))"' "$T/ka.json")"
check "a complete declared scope lists its inputs, the suite and src/a/x" "src/a/x tests/test-a.sh" \
    "$(jq -r '.suites["tests/test-a.sh"].identity.inputs | keys | join(" ")' "$T/ka.json")"
echo a2 > src/a/x; git add src/a/x
check "a staged change to a's declared input changes a's key" "changed" \
    "$([ "$(key tests/test-a.sh)" != "$ka" ] && echo changed || echo same)"
clean

echo "a key follows declared inputs, not the commit"
echo b2 > src/b/y; git add src/b/y
ka1=$(key tests/test-a.sh); land "b2"
echo b3 > src/b/y; git add src/b/y
ka2=$(key tests/test-a.sh)
check "(control) both gates computed a's key" "yes yes" "$(v2 "$ka1") $(v2 "$ka2")"
check "a change to b's input, at the next base, leaves a's key unchanged" "$ka1" "$ka2"
clean

echo "a .weave/-only commit reuses its work commit's results"
echo b4 > src/b/y; git add src/b/y
kb_work=$(key tests/test-b.sh); ka_work=$(key tests/test-a.sh); ku_work=$(key tests/test-u.sh)
land "work"
echo s1 > .weave/state.sql; git add .weave/state.sql
kb_sync=$(key tests/test-b.sh); ka_sync=$(key tests/test-a.sh); ku_sync=$(key tests/test-u.sh)
check "(control) the sync gate computed every key" "yes yes yes" "$(v2 "$kb_sync") $(v2 "$ka_sync") $(v2 "$ku_sync")"
check "a sync commit keeps the key of a suite that declares a scope" "$ka_work" "$ka_sync"
check "...and of the suite whose input the work commit changed" "$kb_work" "$kb_sync"
check "...and of a suite that declares nothing, keyed by the whole tree without graph state" "$ku_work" "$ku_sync"
clean

echo "graph state and history stay in the key where a suite reads them"
kg0=$(key tests/test-graph.sh)
echo s2 > .weave/state.sql; git add .weave/state.sql
check "a suite that reads graph state gets a new key when graph state changes" "changed" \
    "$([ "$(key tests/test-graph.sh)" != "$kg0" ] && echo changed || echo same)"
kb0=$(key tests/test-wvbare.sh); ki0=$(key tests/test-wviso.sh)
echo s3 > .weave/state.sql; git add .weave/state.sql
check "a suite calling wv in the snapshot unisolated keeps graph state in its key" "changed" \
    "$([ "$(key tests/test-wvbare.sh)" != "$kb0" ] && echo changed || echo same)"
check "...one that isolates its own hot zone does not" "$ki0" "$(key tests/test-wviso.sh)"
clean
kh0=$(key tests/test-hist.sh "$T/kh.json")
check "(control) a suite that reads WV_GATE_BASE keeps the base commit in its key" "$(git rev-parse HEAD)" \
    "$(jq -r '.suites["tests/test-hist.sh"].identity.history' "$T/kh.json")"
echo b5 > src/b/y; land "b5"
check "...so its key changes at a new base though its declared inputs did not" "changed" \
    "$([ "$(key tests/test-hist.sh)" != "$kh0" ] && echo changed || echo same)"

echo "a scope that misses a route to its suite widens to the whole tree"
kw0=$(key tests/test-wide.sh "$T/kw.json")
check "(control) its identity is the whole-tree digest, not a listing" "true" \
    "$(jq -r '.suites["tests/test-wide.sh"].identity.inputs | has("tree_sha256")' "$T/kw.json")"
echo b6 > src/b/y; git add src/b/y
check "...so an edit outside its scope changes its key" "changed" \
    "$([ "$(key tests/test-wide.sh)" != "$kw0" ] && echo changed || echo same)"
clean

echo "an unloaded scripts/ edit leaves a declared suite's key alone"
ka0=$(key tests/test-a.sh)
printf '#!/bin/sh\n# edited\nexit 0\n' > scripts/lib/unused.sh; land "edit an unloaded script"
ka3=$(key tests/test-a.sh)
check "(control) a's key computed after the scripts/ edit" "yes" "$(v2 "$ka3")"
check "an edit to a scripts/ file outside a's scope leaves a's key unchanged" "$ka0" "$ka3"
ku0=$(key tests/test-u.sh)
printf '#!/bin/sh\n# edited again\nexit 0\n' > scripts/lib/unused.sh; git add scripts/lib/unused.sh
check "...while a suite that declares nothing reruns for it" "changed" \
    "$([ "$(key tests/test-u.sh)" != "$ku0" ] && echo changed || echo same)"
clean

echo "no key, no reuse"
rc=0
python3 -I "$SUITE_PY" --repo "$W" --tree 0000000000000000000000000000000000000000 --base "$(git rev-parse HEAD)" \
    --describe --work "$T/dbad" --provenance "$T/pbad.json" tests/test-a.sh >/dev/null 2>&1 || rc=$?
check "a key that cannot be computed (the tree does not resolve) refuses, writing no key" "refused" \
    "$([ "$rc" -ne 0 ] && ! jq -e '.suites' "$T/pbad.json" >/dev/null 2>&1 && echo refused || echo "rc=$rc")"

echo "Fixture A, key level: an omitted dependency flips under an unchanged key (P3c, wv-7edbcb)"
# a declares src/a/ but reads src/b/y. The suite script is written once,
# before the original green, and not touched again.
printf '#!/bin/sh\ngrep -qx b-ok src/b/y || { echo "src/b/y is not b-ok"; exit 1; }\nexit 0\n' > tests/test-a.sh
echo b-ok > src/b/y; land "a reads an input its declaration omits"
suite_sha=$(git rev-parse HEAD:tests/test-a.sh)
frozen() {  # frozen <name> — run a alone, frozen, on the staged tree, with P3a evidence
    local d="$T/$1"
    mkdir -p "$d"
    python3 -I "$SUITE_PY" --repo "$W" --tree "$(git write-tree)" --base "$(git rev-parse HEAD)" \
        --policy "$POLICY" --describe --work "$d/describe" --provenance "$d/plan.json" tests/test-a.sh \
        >/dev/null 2>"$d/describe.err" || { echo describe-failed; return; }
    local rc=0
    python3 -I "$SUITE_PY" --repo "$W" --tree "$(git write-tree)" --base "$(git rev-parse HEAD)" \
        --policy "$POLICY" --plan "$d/plan.json" --completion "$d/completion.json" \
        --work "$d/work" --provenance "$d/identity.json" tests/test-a.sh >"$d/out" 2>&1 || rc=$?
    echo "$rc"
}
check "the original green: a passes, run alone and frozen" "0" "$(frozen green)"
k_green=$(jq -r '.suites["tests/test-a.sh"].key' "$T/green/plan.json")
echo b-bad > src/b/y; git add src/b/y
check "(control) the suite script is unchanged since the original green" "$suite_sha" \
    "$(git rev-parse :tests/test-a.sh)"
check "the omitted dependency flipped leaves a's key unchanged, computed independently" "$k_green" \
    "$(key tests/test-a.sh)"
check "...so the ordinary path would reuse the green, while a solo rerun is red" "1" "$(frozen candidate)"
check "...and its completion evidence records the suite's own failing return" "completed 1 $k_green" \
    "$(jq -r '"\(.phase) \(.returncode) \(.key)"' "$T/candidate/completion.json" 2>/dev/null)"
check "(control) a passing value of the omitted dependency stays green under the same key" "0 $k_green" \
    "$(echo b-ok > src/b/y; git add src/b/y; frozen control) $(jq -r '.suites["tests/test-a.sh"].key' "$T/control/plan.json")"
clean

echo ""
echo "test-gate-input-keys: Results: $pass/$run passed, $xfail expected failure(s)"
[ "$pass" -eq "$run" ]
