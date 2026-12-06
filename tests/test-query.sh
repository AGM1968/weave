#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# test-query.sh — Tests for wv query command
#
# Tests: predicate parsing, HAS (dual-schema), MATCH FTS, IN, stale,
#        --format, --include, --order, --limit, error handling
#
# Exit codes:
#   0 - All tests passed
#   1 - One or more tests failed

set -euo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WV="$PROJECT_ROOT/scripts/wv"

TEST_DIR="/tmp/wv-query-test-$$"
export WV_HOT_ZONE="$TEST_DIR"
export WV_DB="$TEST_DIR/brain.db"

cleanup() {
    cd /tmp
    [ -d "$TEST_DIR" ] && rm -rf "$TEST_DIR"
}
trap cleanup EXIT

setup_test_env() {
    rm -rf "$TEST_DIR"
    mkdir -p "$TEST_DIR/.weave"
    cd "$TEST_DIR"
    git init -q
    git config user.email "test@test.com"
    git config user.name "Test"
    "$WV" init 2>/dev/null
}

strip_ansi() {
    LC_ALL=C sed $'s/\e\\[[0-9;]*m//g'
}

# NORMALIZE FIRST, THEN MATCH ON A HERESTRING -- never `echo "$x" | strip_ansi |
# grep -q`. `grep -q` exits at its first match, which can kill the upstream `sed`
# with SIGPIPE (141); under `set -o pipefail` that becomes the pipeline's status,
# so a MATCHING assertion reports a failure. It is timing-dependent -- it needs
# the writer to still be writing when the reader leaves -- so it surfaces as a
# rare, load-sensitive single-assertion failure rather than a reproducible one.
# A herestring has no upstream process to signal. The same reasoning is written
# out in tests/test-assert-helper-safety.sh, for the same reason.
assert_contains() {
    local haystack="$1" needle="$2" message="$3" clean
    TESTS_RUN=$((TESTS_RUN + 1))
    clean=$(printf '%s' "$haystack" | strip_ansi)
    if grep -qF -- "$needle" <<<"$clean"; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Expected to find: $needle"
        echo "  In: $(head -5 <<<"$clean")"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" message="$3" clean
    TESTS_RUN=$((TESTS_RUN + 1))
    clean=$(printf '%s' "$haystack" | strip_ansi)
    if ! grep -qF -- "$needle" <<<"$clean"; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Did not expect to find: $needle"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

assert_equals() {
    local expected="$1" actual="$2" message="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ "$expected" = "$actual" ]; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Expected: $expected"
        echo "  Actual:   $actual"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

assert_exit_ok() {
    local cmd="$1" message="$2"
    TESTS_RUN=$((TESTS_RUN + 1))
    if eval "$cmd" >/dev/null 2>&1; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} $message"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

assert_exit_fail() {
    local cmd="$1" message="$2"
    TESTS_RUN=$((TESTS_RUN + 1))
    if ! eval "$cmd" >/dev/null 2>&1; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} $message"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

# ---------------------------------------------------------------------------
# Setup: populate test DB with known nodes
# ---------------------------------------------------------------------------

populate_nodes() {
    # active task (--force bypasses claim-ready hook in test env)
    TASK_ID=$("$WV" add "wq-test: active task node" --status=active --force 2>/dev/null)
    TASK_ID=${TASK_ID%%$'\n'*}

    # done node with learning (new schema)
    DONE_ID=$("$WV" add "wq-test: done node with decision learning" --status=done \
        --metadata='{"learning":"decision: use phrase-quote for FTS5 | pitfall: subshell loses state"}' \
        2>/dev/null)
    DONE_ID=${DONE_ID%%$'\n'*}

    # done node with dual-schema learning fields
    DUAL_ID=$("$WV" add "wq-test: dual-schema learning node" --status=done \
        --metadata='{"decision":"prefer indexes over full scans","pattern":"always EXPLAIN QUERY PLAN"}' \
        2>/dev/null)
    DUAL_ID=${DUAL_ID%%$'\n'*}

    # finding node (--force bypasses active-node check)
    FIND_ID=$("$WV" add "wq-test: finding about sqlite busy timeout" --status=active \
        --metadata='{"type":"finding","finding":{"fixable":1,"confidence":"high","violation_type":"perf"}}' \
        --force 2>/dev/null)
    FIND_ID=${FIND_ID%%$'\n'*}

    # node with metadata field
    META_ID=$("$WV" add "wq-test: node with custom priority" --status=todo \
        --metadata='{"priority":1}' \
        2>/dev/null)
    META_ID=${META_ID%%$'\n'*}

    export TASK_ID DONE_ID DUAL_ID FIND_ID META_ID
}

# ---------------------------------------------------------------------------
# Tests
# ---------------------------------------------------------------------------

echo ""
echo -e "${YELLOW}=== wv query: basic predicates ===${NC}"

setup_test_env
populate_nodes

out=$("$WV" query status=active 2>&1)
assert_contains "$out" "wq-test: active task node" "status=active returns active node"
assert_not_contains "$out" "wq-test: done node" "status=active excludes done node"

out=$("$WV" query status=done 2>&1)
assert_contains "$out" "wq-test: done node" "status=done returns done nodes"
assert_not_contains "$out" "wq-test: active task" "status=done excludes active"

out=$("$WV" query status!=active 2>&1)
assert_not_contains "$out" "wq-test: active task" "status!=active excludes active"

echo ""
echo -e "${YELLOW}=== wv query: HAS predicate ===${NC}"

out=$("$WV" query "HAS learning" 2>&1)
assert_contains "$out" "wq-test: done node with decision learning" "HAS learning matches learning field"

out=$("$WV" query "HAS decision" 2>&1)
assert_contains "$out" "wq-test: dual-schema learning node" "HAS decision matches dual-schema node"

out=$("$WV" query "HAS learning" 2>&1)
assert_contains "$out" "wq-test: dual-schema learning node" "HAS learning is dual-schema aware (decision field counts)"

out=$("$WV" query "HAS priority" 2>&1)
assert_contains "$out" "wq-test: node with custom priority" "HAS priority matches metadata field"
assert_not_contains "$out" "wq-test: active task" "HAS priority excludes nodes without it"

echo ""
echo -e "${YELLOW}=== wv query: MATCH FTS ===${NC}"

out=$("$WV" query "MATCH sqlite" 2>&1)
assert_contains "$out" "wq-test: finding about sqlite busy timeout" "MATCH sqlite finds sqlite node"

out=$("$WV" query "MATCH phrase-quote" 2>&1)
assert_contains "$out" "wq-test: done node with decision learning" "MATCH phrase-quote finds learning node"

out=$("$WV" query "MATCH nonexistent_xyz_term_abc" 2>&1)
assert_contains "$out" "No results" "MATCH nonexistent term returns no results"

echo ""
echo -e "${YELLOW}=== wv query: joined-predicate rejection ===${NC}"

# false-positive direction: parsed as status != 'done MATCH "x"' → matched all nodes
out=$("$WV" query 'status!=done MATCH "sqlite"' 2>&1 || true)
assert_contains "$out" "multiple predicates joined" "single-arg 'status!= MATCH' rejected with hint"
assert_exit_fail "\"$WV\" query 'status!=done MATCH \"sqlite\"'" "single-arg 'status!= MATCH' exits non-zero"

# false-negative direction: whole string fed to FTS5 → matched nothing
out=$("$WV" query 'MATCH "sqlite" status=done' 2>&1 || true)
assert_contains "$out" "multiple predicates joined" "single-arg 'MATCH ... status=' rejected with hint"

out=$("$WV" query 'status=done HAS learning' 2>&1 || true)
assert_contains "$out" "multiple predicates joined" "single-arg 'status= HAS key' rejected with hint"

# regression: correct multi-arg combination still filters
out=$("$WV" query status!=done MATCH sqlite 2>&1)
assert_contains "$out" "wq-test: finding about sqlite busy timeout" "multi-arg MATCH + status filter still works"

echo ""
echo -e "${YELLOW}=== wv query: MATCH dual-FTS learning recall ===${NC}"

# A node whose match phrase appears only in learning/decision, not in the text field.
# nodes_fts indexes metadata so both tables cover the same phrases — this test verifies
# that learning-content nodes are returned and not silently dropped.
LEARNING_ONLY_ID=$("$WV" add "wq-test: node with generic title" --status=done \
    --metadata='{"decision":"prefer unique sentinel phrase zxqvfoo for testing","pattern":"sentinel only in learning"}' \
    2>/dev/null)
LEARNING_ONLY_ID=${LEARNING_ONLY_ID%%$'\n'*}
export LEARNING_ONLY_ID

out=$("$WV" query "MATCH zxqvfoo" 2>&1)
assert_contains "$out" "wq-test: node with generic title" "MATCH phrase-in-learning-only returns the node"

out=$("$WV" query "MATCH unique sentinel phrase" 2>&1)
assert_contains "$out" "wq-test: node with generic title" "MATCH multi-word phrase-in-learning returns the node"

echo ""
echo -e "${YELLOW}=== wv query: IN predicate ===${NC}"

out=$("$WV" query "status IN (active,todo)" 2>&1)
assert_contains "$out" "wq-test: active task node" "status IN active,todo returns active"
assert_contains "$out" "wq-test: node with custom priority" "status IN active,todo returns todo"
assert_not_contains "$out" "wq-test: done node" "status IN active,todo excludes done"

echo ""
echo -e "${YELLOW}=== wv query: --format ===${NC}"

out=$("$WV" query status=active --format=short 2>&1)
# short format: ids only — no colon+text
assert_not_contains "$out" "wq-test:" "short format omits text"
assert_contains "$out" "wv-" "short format contains id prefix"

out=$("$WV" query status=active --format=json 2>&1)
assert_contains "$out" '"id"' "json format contains id key"
assert_contains "$out" '"status"' "json format contains status key"

echo ""
echo -e "${YELLOW}=== wv query: --include ===${NC}"

out=$("$WV" query "HAS learning" --include=learning 2>&1)
assert_contains "$out" "Decision:" "include=learning renders Decision label"

out=$("$WV" query "HAS decision" --include=learning 2>&1)
assert_contains "$out" "Decision:" "include=learning renders dual-schema decision"

out=$("$WV" query status=active --include=hygiene 2>&1)
assert_contains "$out" "hygiene=" "include=hygiene renders hygiene field"

echo ""
echo -e "${YELLOW}=== wv query: --limit ===${NC}"

# add 5 more nodes to ensure limit works
for i in 1 2 3 4 5; do
    "$WV" add "wq-test: limit-test node $i" --status=todo 2>/dev/null
done

out=$("$WV" query status=todo --limit=2 --format=short 2>&1)
count=$(echo "$out" | grep -c "wv-" || true)
assert_equals "2" "$count" "--limit=2 returns exactly 2 results"

# limit=0 means unbounded
out=$("$WV" query status=todo --limit=0 --format=short 2>&1)
count=$(echo "$out" | grep -c "wv-" || true)
[ "$count" -gt 2 ] && {
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_PASSED=$((TESTS_PASSED + 1))
    echo -e "${GREEN}✓${NC} --limit=0 returns more than 2 results (unbounded)"
} || {
    TESTS_RUN=$((TESTS_RUN + 1))
    TESTS_FAILED=$((TESTS_FAILED + 1))
    echo -e "${RED}✗${NC} --limit=0 should be unbounded, got $count"
}

echo ""
echo -e "${YELLOW}=== wv query: --order ===${NC}"

out=$("$WV" query status=done --order=oldest --limit=1 --format=short 2>&1)
assert_contains "$out" "wv-" "--order=oldest returns a result"

out=$("$WV" query "MATCH sqlite" --order=relevance --format=short 2>&1)
assert_contains "$out" "wv-" "--order=relevance with MATCH returns result"

# wv-f888c5: priority order puts priority 1 ahead of unset (ranked as 2), and an
# unknown order or format refuses instead of falling back silently.
first=$("$WV" query status!=done --order=priority --limit=1 --format=short 2>/dev/null)
assert_equals "$first" "$META_ID" "--order=priority ranks the priority-1 node first (unset = 2)"
assert_exit_fail "'$WV' query --order=alpha" "--order=alpha (unknown) refuses nonzero"
assert_exit_fail "'$WV' query --format=ids" "--format=ids (unknown) refuses nonzero"
out=$("$WV" query --order=alpha 2>&1 || true)
assert_contains "$out" "valid: recent" "unknown --order names the valid orders"

echo ""
echo -e "${YELLOW}=== Phase 2 gate: --code separation (wv-e1deb7) ===${NC}"

# --code is a cmd_search flag that routes to the Python hybrid engine.
# cmd_query MUST NOT have this flag; Phase 2 wrapper must preserve --code
# as a separate branch in cmd_search, not delegate it to cmd_query.
out=$("$WV" query --code "sqlite" 2>&1 || true)
assert_contains "$out" "Error" "--code is not a valid wv query flag (must stay in cmd_search)"

# Verify wv query --help does NOT advertise --code
out=$("$WV" query --help 2>&1)
assert_not_contains "$out" "--code" "--help does not mention --code (separation preserved)"

echo ""
echo -e "${YELLOW}=== Phase 2 gate: wv search / wv query MATCH recall parity (wv-e1deb7) ===${NC}"

# A node with learning content: both wv search and wv query MATCH must find it.
# This is the no-regression gate for Phase 2 wrapper — if _query_build_sql
# regresses (e.g. UNION removed), wv query MATCH would miss this node while
# wv search (which keeps its own UNION) would still find it.
PARITY_ID=$("$WV" add "wq-test: parity gate node" --status=done \
    --metadata='{"decision":"xq7paritysentinel Phase2 gate learning recall","pattern":"nodes_learning_fts UNION 2x weight"}' \
    2>/dev/null)
PARITY_ID=${PARITY_ID%%$'\n'*}
export PARITY_ID

# wv query MATCH must find the sentinel in learning fields
out=$("$WV" query 'MATCH "xq7paritysentinel"' --order=relevance --limit=10 2>&1)
assert_contains "$out" "$PARITY_ID" "wv query MATCH finds sentinel in learning fields (dual-FTS UNION active)"

# wv search must also find it (parity baseline — these should agree)
out=$("$WV" search "xq7paritysentinel" --limit=10 2>&1)
assert_contains "$out" "$PARITY_ID" "wv search finds same sentinel (parity baseline passes)"

echo ""
echo -e "${YELLOW}=== wv query: error handling ===${NC}"

out=$("$WV" query --unknown-flag 2>&1 || true)
assert_contains "$out" "Error" "unknown flag reports error"

out=$("$WV" query "bad predicate without op" 2>&1 || true)
assert_contains "$out" "Error" "unparseable predicate reports error"

echo ""
echo -e "${YELLOW}=== wv query: --help ===${NC}"

out=$("$WV" query --help 2>&1)
assert_contains "$out" "Predicates:" "--help shows Predicates section"
assert_contains "$out" "MATCH" "--help mentions MATCH"
assert_contains "$out" "HAS" "--help mentions HAS"
assert_contains "$out" "Examples:" "--help shows examples"

echo ""
echo -e "${YELLOW}=== wv help lists query ===${NC}"

out=$("$WV" help 2>&1)
assert_contains "$out" "query" "wv help lists query command"

out=$("$WV" help query 2>&1)
assert_contains "$out" "Predicates:" "wv help query delegates to --help"

# wv-e99999: metadata equality compared json_extract() against a quoted string,
# so a JSON true (json_extract -> 1) never equalled 'true' and a JSON 216 never
# equalled '216'. The query returned nothing, which reads as "no such nodes".
echo ""
echo -e "${YELLOW}=== wv query: typed metadata equality ===${NC}"

tq() { local id; id=$("$WV" add "$1" --status=todo --metadata="$2" 2>/dev/null); echo "${id%%$'\n'*}"; }
tq "wq-typed: bool true"    '{"structural":true,"commits":216}' >/dev/null
tq "wq-typed: string true"  '{"structural":"true","commits":"216"}' >/dev/null
tq "wq-typed: bool false"   '{"structural":false,"commits":7}' >/dev/null

out=$("$WV" query structural=true 2>&1)
assert_contains "$out" "wq-typed: bool true" "key=true matches a JSON boolean true"
assert_contains "$out" "wq-typed: string true" "key=true still matches the string 'true'"
assert_not_contains "$out" "wq-typed: bool false" "key=true excludes a JSON false"
out=$("$WV" query structural=false 2>&1)
assert_contains "$out" "wq-typed: bool false" "key=false matches a JSON boolean false"
out=$("$WV" query structural!=true 2>&1)
assert_contains "$out" "wq-typed: bool false" "key!=true keeps a JSON false"
assert_not_contains "$out" "wq-typed: bool true" "key!=true drops a JSON true"
assert_not_contains "$out" "wq-typed: string true" "key!=true drops the string 'true'"
assert_not_contains "$out" "wq-test: active task" "key!=true still excludes nodes without the key"
out=$("$WV" query commits=216 2>&1)
assert_contains "$out" "wq-typed: bool true" "key=<n> matches a JSON number"
assert_contains "$out" "wq-typed: string true" "key=<n> still matches the numeric string"
assert_not_contains "$out" "wq-typed: bool false" "key=<n> excludes other numbers"
out=$("$WV" query "structural IN (true,maybe)" 2>&1)
assert_contains "$out" "wq-typed: bool true" "key IN (true,...) matches a JSON boolean"
out=$("$WV" query --help 2>&1)
assert_contains "$out" "JSON boolean" "--help states how booleans and numbers compare"

# ---------------------------------------------------------------------------
# Results
# ---------------------------------------------------------------------------

echo ""
echo -e "${YELLOW}=== Results ===${NC}"
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
echo -e "Tests: $TESTS_RUN | Passed: ${GREEN}$TESTS_PASSED${NC} | Failed: ${RED}$TESTS_FAILED${NC}"

if [ "$TESTS_FAILED" -eq 0 ]; then
    echo -e "${GREEN}ALL TESTS PASSED${NC}"
    exit 0
else
    echo -e "${RED}$TESTS_FAILED TESTS FAILED${NC}"
    exit 1
fi
