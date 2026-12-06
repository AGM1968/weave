#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
# shellcheck source=tests/lib/sed-inplace.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/sed-inplace.sh"  # sed -i is GNU-only (wv-076a98)
export WV_CALL_SOURCE=test
# test-graph.sh — Test Weave graph commands
#
# Tests: block, link, resolve, related, edges, path
#
# Exit codes:
#   0 - All tests passed
#   1 - One or more tests failed

set -euo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m' # No Color

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Paths
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WV="$PROJECT_ROOT/scripts/wv"

# Test environment
SCRATCH=$(bash "$PROJECT_ROOT/scripts/lib/wv-scratch.sh")
export TMPDIR="$SCRATCH"
unset WV_SCRATCH_ROOT
TEST_DIR="$SCRATCH/repo"
export WV_HOT_ZONE="$TEST_DIR"
export WV_DB="$TEST_DIR/brain.db"
export WV_REQUIRE_LEARNING=0
export WV_PROJECT_DIR="$TEST_DIR"

# Cleanup function
cleanup() {
    if [ -d "$SCRATCH" ]; then
        rm -rf "$SCRATCH"
    fi
}
trap cleanup EXIT

# Test helpers
setup_test_env() {
    rm -rf "$TEST_DIR"
    mkdir -p "$TEST_DIR"
    export WV_PROJECT_DIR="$TEST_DIR"
    cd "$TEST_DIR"
    git init -q
    "$WV" init >/dev/null 2>&1
}

# Assertions record a failure and return 0: under set -e a nonzero return
# ended the suite at its first failed assertion, so every later result and
# the summary went unreported (wv-75e31a). TESTS_FAILED decides the exit.
assert_equals() {
    local expected="$1"
    local actual="$2"
    local message="$3"

    TESTS_RUN=$((TESTS_RUN + 1))

    if [ "$expected" = "$actual" ]; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        return 0
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Expected: $expected"
        echo "  Actual:   $actual"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 0
    fi
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local message="$3"

    TESTS_RUN=$((TESTS_RUN + 1))

    if grep -qF -- "$needle" <<< "$haystack"; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        return 0
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Expected to find: $needle"
        echo "  In: $haystack"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 0
    fi
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local message="$3"

    TESTS_RUN=$((TESTS_RUN + 1))

    if ! grep -qF -- "$needle" <<< "$haystack"; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        return 0
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Expected NOT to find: $needle"
        echo "  In: $haystack"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 0
    fi
}

assert_jq_true() {
    local json_input="$1"
    local jq_expr="$2"
    local message="$3"

    TESTS_RUN=$((TESTS_RUN + 1))

    if printf '%s' "$json_input" | jq -e "$jq_expr" >/dev/null 2>&1; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        return 0
    else
        echo -e "${RED}✗${NC} $message"
        echo "  jq expr failed: $jq_expr"
        echo "  JSON: $json_input"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 0
    fi
}

assert_success() {
    local message="$1"
    shift

    TESTS_RUN=$((TESTS_RUN + 1))

    if "$@" >/dev/null 2>&1; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        return 0
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Command failed: $*"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 0
    fi
}

assert_fails() {
    local message="$1"
    shift

    TESTS_RUN=$((TESTS_RUN + 1))

    if ! "$@" >/dev/null 2>&1; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
        return 0
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Expected command to fail: $*"
        TESTS_FAILED=$((TESTS_FAILED + 1))
        return 0
    fi
}

node_id_from_output() {
    sed -n 's/.*\(wv-[0-9a-f]\{6\}\).*/\1/p' | tail -1
}

# ============================================================================
# Test: block
# ============================================================================
test_block() {
    echo ""
    echo "Test: wv block"
    echo "=============="

    setup_test_env

    # Create two nodes
    local blocker target
    blocker=$("$WV" add "Blocker task" --force 2>&1 | node_id_from_output)
    target=$("$WV" add "Target task" --force 2>&1 | node_id_from_output)

    # Block target by blocker
    local output
    output=$("$WV" block "$target" --by="$blocker" 2>&1)
    assert_contains "$output" "blocked by" "block outputs confirmation"

    # Verify target status changed to blocked
    local status
    status=$("$WV" show "$target" --json 2>&1)
    assert_contains "$status" '"status":"blocked"' "block sets status to blocked"

    # Verify blocker appears in ready list (not blocked)
    output=$("$WV" ready 2>&1)
    assert_contains "$output" "$blocker" "blocker is in ready list"
    assert_not_contains "$output" "$target" "blocked node not in ready list"

    # Block requires both arguments
    assert_fails "block requires target ID" "$WV" block
    assert_fails "block requires --by argument" "$WV" block "$target"

    # Block prevents self-blocking
    assert_fails "block prevents self-blocking" "$WV" block "$blocker" --by="$blocker"

    # Block prevents circular blocking
    assert_fails "block prevents circular blocking" "$WV" block "$blocker" --by="$target"

    # `wv show` used to render every blocks edge under "Blocked by:" regardless
    # of the blocker's status, so a node whose blockers had all closed still
    # read as blocked while `wv context` reported blocked=false. A completed
    # blocker belongs under its own heading, not under the one that states the
    # node's current state.
    output=$("$WV" show "$target" 2>&1)
    assert_contains "$output" "Blocked by:" "an open blocker renders as blocking"
    assert_not_contains "$output" "Blockers cleared:" "no cleared heading while the blocker is open"

    "$WV" work "$blocker" >/dev/null 2>&1
    "$WV" "done" "$blocker" --skip-verification >/dev/null 2>&1
    output=$("$WV" show "$target" 2>&1)
    assert_contains "$output" "Blockers cleared:" "a completed blocker renders as cleared"
    assert_not_contains "$output" "Blocked by:" "a completed blocker no longer renders as blocking"
}

# ============================================================================
# Test: link
# ============================================================================
test_link() {
    echo ""
    echo "Test: wv link"
    echo "============="

    setup_test_env

    # Create nodes
    local from to
    from=$("$WV" add "Source node" --force 2>&1 | node_id_from_output)
    to=$("$WV" add "Target node" --force 2>&1 | node_id_from_output)

    # Create a link
    local output
    output=$("$WV" link "$from" "$to" --type=implements 2>&1)
    assert_contains "$output" "Linked" "link outputs confirmation"
    assert_contains "$output" "implements" "link shows edge type"

    # Verify link exists via edges command
    output=$("$WV" edges "$from" 2>&1)
    assert_contains "$output" "$to" "link appears in edges"
    assert_contains "$output" "implements" "edge type appears in edges"

    # Link with weight
    output=$("$WV" link "$from" "$to" --type=relates_to --weight=0.5 2>&1)
    assert_contains "$output" "weight: 0.5" "link shows custom weight"

    # Link requires both nodes
    assert_fails "link requires from ID" "$WV" link
    assert_fails "link requires to ID" "$WV" link "$from"

    # Link requires --type
    assert_fails "link requires --type argument" "$WV" link "$from" "$to"

    # Link validates edge type
    assert_fails "link rejects invalid edge type" "$WV" link "$from" "$to" --type=invalid

    # wv-cccf70: every other flag in this CLI is hyphenated
    # (--verification-method) while VALID_EDGE_TYPES is underscored
    # (relates_to) -- accept the hyphenated spelling as an input alias.
    output=$("$WV" link "$from" "$to" --type=relates-to 2>&1)
    assert_contains "$output" "relates_to" "link accepts a hyphenated edge type alias, stored canonically"
    output=$("$WV" edges "$from" 2>&1)
    assert_contains "$output" "relates_to" "the hyphen-aliased edge is actually stored as relates_to"

    # Link validates nodes exist
    assert_fails "link fails for non-existent source" "$WV" link "wv-0000" "$to" --type=relates_to
    assert_fails "link fails for non-existent target" "$WV" link "$from" "wv-0000" --type=relates_to

    # Link validates weight range
    assert_fails "link rejects weight > 1" "$WV" link "$from" "$to" --type=relates_to --weight=1.5
    assert_fails "link rejects negative weight" "$WV" link "$from" "$to" --type=relates_to --weight=-0.5
}

# ============================================================================
# Test: resolve
# ============================================================================
test_resolve() {
    echo ""
    echo "Test: wv resolve"
    echo "================"

    setup_test_env

    # Create contradicting nodes
    local node1 node2
    node1=$("$WV" add "Approach A" --force 2>&1 | node_id_from_output)
    node2=$("$WV" add "Approach B" --force 2>&1 | node_id_from_output)

    # Create contradiction edge
    "$WV" link "$node1" "$node2" --type=contradicts >/dev/null 2>&1

    # Resolve with winner
    local output
    output=$("$WV" resolve "$node1" "$node2" --winner="$node1" --rationale="A is better" 2>&1)
    assert_contains "$output" "supersedes" "resolve --winner creates supersedes"
    assert_contains "$output" "$node1" "resolve shows winner"

    # Verify loser is marked done
    local loser_status
    loser_status=$("$WV" show "$node2" --json 2>&1)
    assert_contains "$loser_status" '"status":"done"' "resolve marks loser as done"

    # Test merge resolution
    setup_test_env
    node1=$("$WV" add "Idea X" --force 2>&1 | node_id_from_output)
    node2=$("$WV" add "Idea Y" --force 2>&1 | node_id_from_output)
    "$WV" link "$node1" "$node2" --type=contradicts >/dev/null 2>&1

    output=$("$WV" resolve "$node1" "$node2" --merge 2>&1)
    assert_contains "$output" "merged" "resolve --merge creates merged node"

    # Both original nodes should be done
    local n1_status n2_status
    n1_status=$("$WV" show "$node1" --json 2>&1)
    n2_status=$("$WV" show "$node2" --json 2>&1)
    assert_contains "$n1_status" '"status":"done"' "merge marks node1 done"
    assert_contains "$n2_status" '"status":"done"' "merge marks node2 done"

    # Test defer resolution
    setup_test_env
    node1=$("$WV" add "Option 1" --force 2>&1 | node_id_from_output)
    node2=$("$WV" add "Option 2" --force 2>&1 | node_id_from_output)
    "$WV" link "$node1" "$node2" --type=contradicts >/dev/null 2>&1

    output=$("$WV" resolve "$node1" "$node2" --defer 2>&1)
    assert_contains "$output" "deferred" "resolve --defer works"
    assert_contains "$output" "related" "defer converts to relates_to"

    # Resolve requires mode
    setup_test_env
    node1=$("$WV" add "A" --force 2>&1 | node_id_from_output)
    node2=$("$WV" add "B" --force 2>&1 | node_id_from_output)
    assert_fails "resolve requires resolution mode" "$WV" resolve "$node1" "$node2"

    # Winner must be one of the nodes
    assert_fails "resolve requires valid winner" "$WV" resolve "$node1" "$node2" --winner="wv-0000"
}

# ============================================================================
# Test: related
# ============================================================================
test_related() {
    echo ""
    echo "Test: wv related"
    echo "================"

    setup_test_env

    # Create nodes with relationships
    local epic feature1 feature2
    epic=$("$WV" add "Epic" --force 2>&1 | node_id_from_output)
    feature1=$("$WV" add "Feature 1" --force 2>&1 | node_id_from_output)
    feature2=$("$WV" add "Feature 2" --force 2>&1 | node_id_from_output)

    # Create edges
    "$WV" link "$feature1" "$epic" --type=implements >/dev/null 2>&1
    "$WV" link "$feature2" "$epic" --type=implements >/dev/null 2>&1
    "$WV" link "$feature1" "$feature2" --type=relates_to >/dev/null 2>&1

    # Related shows all relationships
    local output
    output=$("$WV" related "$epic" 2>&1)
    assert_contains "$output" "$feature1" "related shows feature1"
    assert_contains "$output" "$feature2" "related shows feature2"

    # Related with --type filter
    output=$("$WV" related "$epic" --type=implements 2>&1)
    assert_contains "$output" "implements" "related --type filters by type"

    # Related with --direction filter
    output=$("$WV" related "$feature1" --direction=outbound 2>&1)
    assert_contains "$output" "$epic" "related --direction=outbound shows targets"

    output=$("$WV" related "$epic" --direction=inbound 2>&1)
    assert_contains "$output" "$feature1" "related --direction=inbound shows sources"

    # Related --json
    output=$("$WV" related "$epic" --json 2>&1)
    assert_contains "$output" "[" "related --json outputs JSON array"

    # Related requires node ID
    assert_fails "related requires node ID" "$WV" related

    # Related fails for non-existent node
    assert_fails "related fails for non-existent node" "$WV" related "wv-0000"
}

# ============================================================================
# Test: edges
# ============================================================================
test_edges() {
    echo ""
    echo "Test: wv edges"
    echo "=============="

    setup_test_env

    # Create nodes with edges
    local node1 node2 node3
    node1=$("$WV" add "Node 1" --force 2>&1 | node_id_from_output)
    node2=$("$WV" add "Node 2" --force 2>&1 | node_id_from_output)
    node3=$("$WV" add "Node 3" --force 2>&1 | node_id_from_output)

    # Create various edges
    "$WV" link "$node1" "$node2" --type=implements >/dev/null 2>&1
    "$WV" link "$node1" "$node3" --type=relates_to >/dev/null 2>&1
    "$WV" block "$node2" --by="$node3" >/dev/null 2>&1

    # Edges shows all edges for a node
    local output
    output=$("$WV" edges "$node1" 2>&1)
    assert_contains "$output" "$node2" "edges shows target node"
    assert_contains "$output" "implements" "edges shows edge type"
    assert_contains "$output" "relates_to" "edges shows multiple types"

    # Edges with --type filter
    output=$("$WV" edges "$node1" --type=implements 2>&1)
    assert_contains "$output" "implements" "edges --type filters results"
    assert_not_contains "$output" "relates_to" "edges --type excludes other types"

    # Edges --json
    output=$("$WV" edges "$node1" --json 2>&1)
    assert_contains "$output" "[" "edges --json outputs JSON"

    # No matching edge is an empty array, not empty output (wv-fea2e9): a
    # caller's jq length check read nothing and 'test "" = 0' failed.
    local lonely
    lonely=$("$WV" add "Lonely" --force 2>&1 | node_id_from_output)
    assert_equals "[]" "$("$WV" edges "$lonely" --json 2>/dev/null)" \
        "edges --json prints [] for a node with no edges"
    assert_equals "[]" "$("$WV" edges "$node1" --type=blocks --json 2>/dev/null)" \
        "edges --type --json prints [] when no edge of that type matches"

    # Edges requires node ID
    assert_fails "edges requires node ID" "$WV" edges

    # Edges fails for non-existent node
    assert_fails "edges fails for non-existent node" "$WV" edges "wv-0000"

    # Edges validates edge type
    assert_fails "edges rejects invalid edge type" "$WV" edges "$node1" --type=invalid
}

# ============================================================================
# Test: path
# ============================================================================
test_path() {
    echo ""
    echo "Test: wv path"
    echo "============="

    setup_test_env

    # Create a dependency chain: task <- feature <- epic
    local epic feature task
    epic=$("$WV" add "Epic" --force 2>&1 | node_id_from_output)
    feature=$("$WV" add "Feature" --force 2>&1 | node_id_from_output)
    task=$("$WV" add "Task" --force 2>&1 | node_id_from_output)

    # Create blocking edges (emulates dependency chain)
    "$WV" block "$feature" --by="$epic" >/dev/null 2>&1
    "$WV" block "$task" --by="$feature" >/dev/null 2>&1

    # Path shows ancestry chain
    local output
    output=$("$WV" path "$task" 2>&1)
    assert_contains "$output" "Epic" "path includes root"
    assert_contains "$output" "Feature" "path includes intermediate"
    assert_contains "$output" "Task" "path includes leaf"

    # Path --format=chain shows as arrows
    output=$("$WV" path "$task" --format=chain 2>&1)
    assert_contains "$output" "→" "path --format=chain uses arrows"

    # Path requires node ID
    assert_fails "path requires node ID" "$WV" path

    # Path fails for non-existent node
    assert_fails "path fails for non-existent node" "$WV" path "wv-0000"
}

# ============================================================================
# Test: impact
# ============================================================================
test_impact() {
    echo ""
    echo "Test: wv impact"
    echo "==============="

    # --- fixture 1: single seed, forward ---
    setup_test_env
    local seed dep1
    seed=$("$WV" add "Seed task" --force 2>&1 | node_id_from_output)
    dep1=$("$WV" add "Dep of seed" --force 2>&1 | node_id_from_output)
    "$WV" block "$dep1" --by="$seed" >/dev/null 2>&1

    local out
    out=$("$WV" impact "$seed" 2>&1)
    assert_contains "$out" "Dep of seed" "single-seed: forward traversal finds dep"
    assert_contains "$out" "impacted" "single-seed: summary line present"

    # --- fixture 2: multi-seed ---
    setup_test_env
    local s1 s2 dep2
    s1=$("$WV" add "Seed 1" --force 2>&1 | node_id_from_output)
    s2=$("$WV" add "Seed 2" --force 2>&1 | node_id_from_output)
    dep2=$("$WV" add "Shared dep" --force 2>&1 | node_id_from_output)
    "$WV" block "$dep2" --by="$s1" >/dev/null 2>&1
    "$WV" block "$dep2" --by="$s2" >/dev/null 2>&1

    out=$("$WV" impact "$s1" "$s2" 2>&1)
    assert_contains "$out" "Shared dep" "multi-seed: shared dep found"

    # --- fixture 3: cycle guard ---
    setup_test_env
    local ca cb
    ca=$("$WV" add "Cycle A" --force 2>&1 | node_id_from_output)
    cb=$("$WV" add "Cycle B" --force 2>&1 | node_id_from_output)
    "$WV" block "$cb" --by="$ca" >/dev/null 2>&1
    "$WV" link "$ca" "$cb" --type=implements >/dev/null 2>&1

    out=$("$WV" impact "$ca" 2>&1)
    assert_contains "$out" "impacted" "cycle: completes without infinite loop"

    # --- fixture 4: archived-seed error ---
    setup_test_env
    assert_fails "archived (nonexistent) seed: impact errors" "$WV" impact "wv-dead00"

    # --- fixture 5: done intermediate is transparent ---
    setup_test_env
    local root mid leaf
    root=$("$WV" add "Root todo" --force 2>&1 | node_id_from_output)
    mid=$("$WV" add "Mid done" --force 2>&1 | node_id_from_output)
    leaf=$("$WV" add "Leaf todo" --force 2>&1 | node_id_from_output)
    "$WV" block "$mid" --by="$root" >/dev/null 2>&1
    "$WV" block "$leaf" --by="$mid" >/dev/null 2>&1
    "$WV" "done" "$mid" --learning="decision: test" >/dev/null 2>&1

    out=$("$WV" impact "$root" --include-done 2>&1)
    assert_contains "$out" "Leaf todo" "done-intermediate: leaf reachable via done mid with --include-done"

    # --- fixture 6: done seed + fwd direction → error ---
    setup_test_env
    local dseed dchild
    dseed=$("$WV" add "Done seed" --force 2>&1 | node_id_from_output)
    dchild=$("$WV" add "Child of done" --force 2>&1 | node_id_from_output)
    "$WV" block "$dchild" --by="$dseed" >/dev/null 2>&1
    "$WV" "done" "$dseed" --learning="decision: test" >/dev/null 2>&1

    assert_fails "done-seed+fwd: errors on done seed with default direction" "$WV" impact "$dseed"

    out=$("$WV" impact "$dseed" --include-done 2>&1)
    assert_contains "$out" "Child of done" "done-seed+include-done: force traversal from done seed"

    out=$("$WV" impact "$dseed" --direction=rev 2>&1)
    assert_success "done-seed+rev: succeeds with --direction=rev" "$WV" impact "$dseed" --direction=rev

    # --- fixture 7: contradicts edge excluded from traversal ---
    setup_test_env
    local base contra
    base=$("$WV" add "Base node" --force 2>&1 | node_id_from_output)
    contra=$("$WV" add "Contradicts node" --force 2>&1 | node_id_from_output)
    "$WV" link "$base" "$contra" --type=contradicts >/dev/null 2>&1

    out=$("$WV" impact "$base" 2>&1)
    assert_not_contains "$out" "Contradicts node" "contradicts-edge: node excluded from traversal"

    # --- fixture 7b: relates_to excluded by default, included under --full ---
    setup_test_env
    local rel_base rel_node
    rel_base=$("$WV" add "Relates base" --force 2>&1 | node_id_from_output)
    rel_node=$("$WV" add "Relates node" --force 2>&1 | node_id_from_output)
    "$WV" link "$rel_base" "$rel_node" --type=relates_to >/dev/null 2>&1

    out=$("$WV" impact "$rel_base" 2>&1)
    assert_not_contains "$out" "Relates node" "relates_to-edge: node excluded from default traversal"

    out=$("$WV" impact "$rel_base" --full 2>&1)
    assert_contains "$out" "Relates node" "relates_to-edge: --full traversal includes node"

    # --- fixture 8: file-to-test map (--json returns affected_suites) ---
    setup_test_env
    local fnode
    fnode=$("$WV" add "File-mapped node" --force 2>&1 | node_id_from_output)
    # inject touched_files into metadata
    "$WV" update "$fnode" --metadata='{"touched_files":["scripts/cmd/wv-cmd-graph.sh"]}' >/dev/null 2>&1
    # create a test-map.conf so _impact_suites_for_files has something to read
    mkdir -p "$TEST_DIR/.weave"
    printf '[map]\nscripts/cmd/wv-cmd-graph.sh = tests/test-graph.sh\n' > "$TEST_DIR/.weave/test-map.conf"

    local dep_f
    dep_f=$("$WV" add "Dep for file node" --force 2>&1 | node_id_from_output)
    "$WV" block "$dep_f" --by="$fnode" >/dev/null 2>&1
    "$WV" update "$dep_f" --metadata='{"touched_files":["scripts/cmd/wv-cmd-graph.sh"]}' >/dev/null 2>&1

    # quality fixture for --quality path: one scanned file + git stats
    local quality_db
    quality_db="$TEST_DIR/quality.db"
    sqlite3 "$quality_db" <<'SQL'
CREATE TABLE IF NOT EXISTS scan_meta (
    id INTEGER PRIMARY KEY,
    scanned_at TEXT NOT NULL,
    git_head TEXT NOT NULL,
    files_count INTEGER,
    duration_ms INTEGER,
    scanner_version TEXT DEFAULT '',
    bash_cc_backend TEXT DEFAULT 'regex',
    ts_cc_backend TEXT DEFAULT 'unavailable'
);
CREATE TABLE IF NOT EXISTS files (
    path TEXT NOT NULL,
    scan_id INTEGER NOT NULL,
    language TEXT,
    loc INTEGER,
    complexity REAL,
    functions INTEGER,
    max_nesting INTEGER,
    avg_fn_len REAL,
    essential_complexity REAL,
    indent_sd REAL,
    category TEXT DEFAULT 'production',
    PRIMARY KEY(path, scan_id)
);
CREATE TABLE IF NOT EXISTS git_stats (
    path TEXT PRIMARY KEY,
    churn INTEGER,
    authors INTEGER,
    age_days INTEGER,
    hotspot REAL,
    ownership_fraction REAL,
    minor_contributors INTEGER
);
INSERT INTO scan_meta(id, scanned_at, git_head, files_count, duration_ms) VALUES
    (1, '2026-05-28T00:00:00', 'quality-fixture-head', 1, 100);
INSERT INTO files(
    path, scan_id, language, loc, complexity, functions,
    max_nesting, avg_fn_len, essential_complexity, indent_sd, category
) VALUES
    ('scripts/cmd/wv-cmd-graph.sh', 1, 'sh', 120, 23.0, 6, 2, 12.0, 1.0, 1.5, 'production');
INSERT INTO git_stats(path, churn, authors, age_days, hotspot, ownership_fraction, minor_contributors) VALUES
    ('scripts/cmd/wv-cmd-graph.sh', 11, 2, 10, 0.75, 0.9, 0);
SQL

    local jout
    jout=$("$WV" impact "$fnode" --json 2>&1)
    assert_contains "$jout" "affected_suites" "file-to-test: --json output has affected_suites key"
    assert_contains "$jout" "test-graph.sh" "file-to-test: correct suite mapped from touched_files"
    assert_jq_true "$jout" '.impacted | length > 0' "risk: impacted list present"
    assert_jq_true "$jout" '.impacted[0] | has("risk_score") and has("risk_factors")' "risk: risk fields present in impacted node"
    assert_jq_true "$jout" '.impacted[0].risk_score >= 0 and .impacted[0].risk_score <= 1' "risk: risk_score bounded to [0,1]"
    assert_jq_true "$jout" '.impacted[0].risk_factors.blocks_count >= 0 and .impacted[0].risk_factors.blocks_count <= 0.3' "risk: blocks_count contribution bounded"
    assert_jq_true "$jout" '.impacted[0].risk_factors.missing_criteria == 0.25' "risk: missing_criteria contributes 0.25 when done_criteria absent"
    assert_jq_true "$jout" '.impacted[0] | has("code_quality") | not' "quality: code_quality absent without --quality"

    local jout_quality
    jout_quality=$("$WV" impact "$fnode" --json --quality 2>&1)
    assert_not_contains "$jout_quality" "Warning: --quality not implemented" "quality: --quality no longer warns as unimplemented"
    assert_jq_true "$jout_quality" '.impacted | length > 0' "quality: impacted list present with --quality"
    assert_jq_true "$jout_quality" '.impacted[0] | has("code_quality") and has("quality_as_of")' "quality: fields present with --quality"
    assert_jq_true "$jout_quality" '.impacted[0].code_quality | type == "array"' "quality: code_quality is array"
    assert_jq_true "$jout_quality" '.impacted[0].code_quality | length >= 1' "quality: fixture returns at least one code_quality item"
    assert_jq_true "$jout_quality" '.impacted[0].quality_as_of == "quality-fixture-head"' "quality: quality_as_of sourced from latest scan"
    assert_jq_true "$jout_quality" '.impacted[0].code_quality[0].path == "scripts/cmd/wv-cmd-graph.sh"' "quality: fixture path propagated"
    assert_jq_true "$jout_quality" '.impacted[0].code_quality[0].complexity == 23' "quality: fixture complexity propagated"
    assert_jq_true "$jout_quality" '.impacted[0].code_quality[0].hotspot == 0.75' "quality: fixture hotspot propagated"

    local jout_plain_after_quality
    jout_plain_after_quality=$("$WV" impact "$fnode" --json 2>&1)
    assert_jq_true "$jout_plain_after_quality" '.impacted[0] | has("code_quality") | not' "quality cache parity: plain output stays quality-free after quality run"

    # --help output
    out=$("$WV" impact --help 2>&1)
    assert_contains "$out" "direction" "impact --help: shows --direction flag"
    assert_contains "$out" "depth" "impact --help: shows --depth flag"
    assert_contains "$out" "files" "impact --help: shows --files flag"

    # --- fixture 9: --files seed enrichment ---
    setup_test_env

    local fnode_a fnode_b fnode_dep
    fnode_a=$("$WV" add "File-seeded node A" --force 2>&1 | node_id_from_output)
    fnode_b=$("$WV" add "File-seeded node B (unrelated file)" --force 2>&1 | node_id_from_output)
    fnode_dep=$("$WV" add "Dep of file-seeded A" --force 2>&1 | node_id_from_output)
    "$WV" block "$fnode_dep" --by="$fnode_a" >/dev/null 2>&1
    "$WV" update "$fnode_a" --metadata='{"touched_files":["scripts/probe/alpha.sh"]}' >/dev/null 2>&1
    "$WV" update "$fnode_b" --metadata='{"touched_files":["scripts/probe/beta.sh"]}' >/dev/null 2>&1

    # Known file resolves to correct seed node
    out=$("$WV" impact --files=scripts/probe/alpha.sh 2>&1)
    assert_contains "$out" "File-seeded node A" "files: known file finds seed node as root"
    assert_contains "$out" "Dep of file-seeded A" "files: dep of file-seeded node appears in impacted"

    # JSON: seeds list reflects resolved node IDs
    local jfiles
    jfiles=$("$WV" impact --files=scripts/probe/alpha.sh --json 2>&1)
    assert_jq_true "$jfiles" '.seeds | length == 1' "files JSON: exactly one seed resolved"
    assert_jq_true "$jfiles" '.seeds[0].node_id == "'"$fnode_a"'"' "files JSON: seed matches the node with that touched_file"

    # Multiple files → union of seeds
    local jmulti
    jmulti=$("$WV" impact --files=scripts/probe/alpha.sh,scripts/probe/beta.sh --json 2>&1)
    assert_jq_true "$jmulti" '.seeds | length == 2' "files JSON: two files → two seeds"

    # Done file owners are intentionally hidden by default, but proposal/docs audits
    # often need to seed from completed authoring nodes.
    "$WV" update "$fnode_a" --status=done >/dev/null 2>&1
    local jdone_default jdone_included
    jdone_default=$("$WV" impact --files=scripts/probe/alpha.sh --json 2>&1)
    assert_jq_true "$jdone_default" '.seeds | length == 0' "files JSON: done file owner hidden by default"
    jdone_included=$("$WV" impact --files=scripts/probe/alpha.sh --include-done --json 2>&1)
    assert_jq_true "$jdone_included" '.seeds | length == 1' "files JSON: --include-done allows done file owner seed"
    assert_jq_true "$jdone_included" '.seeds[0].node_id == "'"$fnode_a"'"' "files JSON: done seed matches touched_files owner"

    # Canonical attribution table → seed resolution without touched_files metadata.
    local fnode_nf fnode_nf_dep jnodefiles
    fnode_nf=$("$WV" add "File-seeded via node_files" --force 2>&1 | node_id_from_output)
    fnode_nf_dep=$("$WV" add "Dep of node_files seed" --force 2>&1 | node_id_from_output)
    "$WV" block "$fnode_nf_dep" --by="$fnode_nf" >/dev/null 2>&1
    sqlite3 "$WV_DB" "INSERT OR IGNORE INTO node_files(node_id, path) VALUES ('$fnode_nf', 'scripts/probe/node-files.sh');" 2>/dev/null
    jnodefiles=$("$WV" impact --files=scripts/probe/node-files.sh --json 2>&1)
    assert_jq_true "$jnodefiles" '.seeds | length == 1' "files JSON: node_files attribution resolves one seed"
    assert_jq_true "$jnodefiles" '.seeds[0].node_id == "'"$fnode_nf"'"' "files JSON: node_files seed matches attributed node"
    assert_jq_true "$jnodefiles" '.impacted | map(.node_id) | index("'"$fnode_nf_dep"'") != null' "files JSON: node_files seed traverses graph dependencies"

    # Duplicate attribution via node_files + metadata must dedupe to one seed.
    "$WV" update "$fnode_nf" --metadata='{"touched_files":["scripts/probe/node-files.sh"]}' >/dev/null 2>&1
    jnodefiles=$("$WV" impact --files=scripts/probe/node-files.sh --json 2>&1)
    assert_jq_true "$jnodefiles" '.seeds | length == 1' "files JSON: node_files plus metadata duplicate dedupes"

    # Unknown file → no graph seed: must WARN (not a bland "0 impacted" that reads
    # as "safe") and still surface affected suites via test-map.conf (wv-70ea8e).
    out=$("$WV" impact --files=no/such/file.py 2>&1)
    assert_contains "$out" "blast radius unknown" "files: unknown path warns instead of silent 0-impacted"
    assert_success "files: unknown path exits 0" "$WV" impact --files=no/such/file.py

    # Unknown file JSON → structured empty + graph_seed_matched flag + suites key
    local jempty
    jempty=$("$WV" impact --files=no/such/file.py --json 2>&1)
    assert_jq_true "$jempty" '.seeds | length == 0' "files JSON: unknown path has empty seeds"
    assert_jq_true "$jempty" '.impacted | length == 0' "files JSON: unknown path has empty impacted"
    assert_jq_true "$jempty" '.graph_seed_matched == false' "files JSON: graph_seed_matched=false when no node owns the file"
    assert_jq_true "$jempty" '.affected_suites | type == "array"' "files JSON: affected_suites present even with no graph seed"

    # Mapped-but-unattributed file: no node owns it, but test-map.conf maps a suite.
    # The suite must still surface — this is the wv-70ea8e false-0-impacted fix.
    mkdir -p "$TEST_DIR/.weave"
    printf '[map]\nscripts/probe/orphan.sh = tests/test-probe.sh\n' > "$TEST_DIR/.weave/test-map.conf"
    out=$("$WV" impact --files=scripts/probe/orphan.sh 2>&1)
    assert_contains "$out" "test-probe.sh" "files: mapped-but-unattributed file surfaces its suite via test-map.conf"
    local jorphan
    jorphan=$("$WV" impact --files=scripts/probe/orphan.sh --json 2>&1)
    assert_jq_true "$jorphan" '.affected_suites | map(.name) | index("tests/test-probe.sh") != null' "files JSON: mapped suite present in affected_suites despite no graph seed"
}

# ============================================================================
# test_impact_suites_matching — test-map.conf glob/prefix/[default] keys
# Regression for wv-3ddc61: exact-match-only conf silently leaves consumer
# src trees ungated. --suites mode is DB-free, so we exercise it directly.
# ============================================================================
test_impact_suites_matching() {
    echo ""
    echo "=== test-map glob/prefix/default matching (wv-3ddc61) ==="
    setup_test_env
    mkdir -p "$TEST_DIR/.weave"
    cat > "$TEST_DIR/.weave/test-map.conf" <<'EOF'
[map]
scripts/cmd/wv-cmd-graph.sh = tests/test-exact.sh
src/runners/ = tests/test-prefix.sh
src/**/*.py = tests/test-glob.sh
* = tests/test-default.sh
EOF

    local out
    out=$("$WV" impact --suites --files=scripts/cmd/wv-cmd-graph.sh 2>&1)
    assert_contains "$out" "test-exact.sh" "suites: exact key contributes its suite"
    assert_not_contains "$out" "test-default.sh" "suites: exact match does not fall to default"

    out=$("$WV" impact --suites --files=src/runners/job.py 2>&1)
    assert_contains "$out" "test-prefix.sh" "suites: prefix key (src/runners/) matches file under dir"

    # Adding an exact row must not remove a suite inherited from a broader
    # prefix. VERSION lost its E6 route this way before explicit matches were
    # unioned with patterns.
    sed_inplace '/scripts\/cmd\/wv-cmd-graph.sh/c\
scripts/cmd/wv-cmd-graph.sh = tests/test-exact.sh\
scripts/cmd/ = tests/test-broad.sh' \
        "$TEST_DIR/.weave/test-map.conf"
    out=$("$WV" impact --suites --files=scripts/cmd/wv-cmd-graph.sh 2>&1)
    assert_contains "$out" "test-exact.sh" "suites: exact mapping remains selected"
    assert_contains "$out" "test-broad.sh" "suites: exact mapping cannot suppress broader prefix suite"

    out=$("$WV" impact --suites --files=src/utils/models.py 2>&1)
    assert_contains "$out" "test-glob.sh" "suites: glob key (src/**/*.py) matches nested file"

    # A file matching no exact/glob/prefix/heuristic entry falls to [default]
    # (fail safe) instead of selecting nothing (fail open).
    out=$("$WV" impact --suites --files=README.md 2>&1)
    assert_contains "$out" "test-default.sh" "suites: unmatched file falls to default (fail safe)"

    # A changed suite runs itself even when a broader row covers tests/
    # (wv-a8ab96). Only the suite's own exact row can redirect it, as for a
    # suite another suite drives.
    printf 'tests/ = tests/test-guard.sh\ntests/test-driven.sh = tests/test-driver.sh\n' \
        >> "$TEST_DIR/.weave/test-map.conf"
    out=$("$WV" impact --suites --files=tests/test-self.sh 2>&1)
    assert_contains "$out" '"name":"tests/test-self.sh"' "suites: a test suite selects itself under a tests/ prefix row"
    assert_contains "$out" "test-guard.sh" "suites: the tests/ prefix row still applies to the suite"
    out=$("$WV" impact --suites --files=tests/test-driven.sh 2>&1)
    assert_contains "$out" "test-driver.sh" "suites: a suite's own exact row is honoured"
    assert_not_contains "$out" '"name":"tests/test-driven.sh"' "suites: a suite's own exact row can redirect it"

    # --files0-from (wv-b2293f): a NUL list carries a path holding a comma or a
    # non-ASCII byte whole; --files= splits on the comma and routes the pieces.
    printf '%s\0' "src/runners/café, b.py" > "$TEST_DIR/files0"
    out=$("$WV" impact --suites --files0-from="$TEST_DIR/files0" 2>&1)
    assert_contains "$out" "test-prefix.sh" "suites: --files0-from routes a comma/non-ASCII path whole"
    assert_not_contains "$out" "test-default.sh" "suites: --files0-from does not split the path into pieces"
    local rc=0
    "$WV" impact --suites --files0-from="$TEST_DIR/no-such-list" >/dev/null 2>&1 || rc=$?
    assert_equals "1" "$rc" "suites: an unreadable --files0-from list refuses, never reads as no files"

    # No conf at all + no default → empty (gate inert, surfaced by the hook).
    rm -f "$TEST_DIR/.weave/test-map.conf"
    out=$("$WV" impact --suites --files=src/whatever.go 2>&1)
    assert_equals "[]" "$out" "suites: no conf + non-heuristic file selects nothing"
}

# ============================================================================
# Test: discover
# ============================================================================
test_discover() {
    echo ""
    echo "Test: wv discover"
    echo "================="

    setup_test_env

    local seed blocker extra_blocker finding learning learning_combined impacted jout limited string_meta scalar_risk_meta done_out ctx boot
    seed=$("$WV" add "Discovery seed" \
        --metadata='{"done_criteria":["report buckets exist"],"risks":["report shape may drift"],"risk_level":"medium"}' \
        --force 2>&1 | node_id_from_output)
    blocker=$("$WV" add "Discovery blocker" --force 2>&1 | node_id_from_output)
    finding=$("$WV" add "Discovery related finding" \
        --metadata='{"type":"finding","finding":{"violation_type":"test:gap","root_cause":"missing report coverage","proposed_fix":"add discover regression","confidence":"medium","fixable":true}}' \
        --force 2>&1 | node_id_from_output)
    learning=$("$WV" add "Discovery prior learning" \
        --metadata='{"decision":"compose query and impact rather than overloading bootstrap"}' \
        --force 2>&1 | node_id_from_output)
    # Canonical combined-learning form: wv done --learning="decision: ... | pattern: ... | pitfall: ..."
    # stores a single learning string with no separate decision/pattern/pitfall keys.
    learning_combined=$("$WV" add "Discovery combined learning" \
        --metadata='{"learning":"decision: keep candidates non-blocking | pattern: probe before promoting to finding | pitfall: unevidenced candidates become graph debt"}' \
        --force 2>&1 | node_id_from_output)
    impacted=$("$WV" add "Discovery impacted child" --force 2>&1 | node_id_from_output)

    "$WV" block "$seed" --by="$blocker" >/dev/null 2>&1
    # More blockers than the context embedding limit used to starve risks and
    # findings because known_unknowns concatenated sources before slicing.
    for _ in 1 2 3 4 5; do
        extra_blocker=$("$WV" add "Discovery extra blocker $_" --force 2>&1 | node_id_from_output)
        "$WV" block "$seed" --by="$extra_blocker" >/dev/null 2>&1
    done
    "$WV" link "$finding" "$seed" --type=relates_to >/dev/null 2>&1
    "$WV" update "$learning" --status=done >/dev/null 2>&1
    "$WV" link "$learning" "$seed" --type=relates_to >/dev/null 2>&1
    "$WV" update "$learning_combined" --status=done >/dev/null 2>&1
    "$WV" link "$learning_combined" "$seed" --type=relates_to >/dev/null 2>&1
    "$WV" link "$impacted" "$seed" --type=implements >/dev/null 2>&1

    jout=$("$WV" discover "$seed" --json --depth=2 2>&1)

    assert_jq_true "$jout" '.schema == "weave.discovery.v1"' "discover JSON: schema present"
    assert_jq_true "$jout" '.known_knowns | any(.category == "known_known" and .source == "done_criteria")' "discover JSON: criteria become known_knowns"
    assert_jq_true "$jout" '.known_unknowns | any(.source == "blocks_edge" and .evidence.node_id == "'"$blocker"'")' "discover JSON: blockers become known_unknowns"
    assert_jq_true "$jout" '.known_unknowns | any(.source == "risk_metadata")' "discover JSON: risks become known_unknowns"
    assert_jq_true "$jout" '.known_unknowns | any(.source == "query" and .evidence.node_id == "'"$finding"'")' "discover JSON: related findings come from query"
    assert_jq_true "$jout" '.unknown_knowns | any(.source == "query" and .evidence.node_id == "'"$learning"'")' "discover JSON: related learnings become unknown_knowns"
    assert_jq_true "$jout" '.unknown_knowns | any(.evidence.node_id == "'"$learning"'" and .evidence.decision != null)' "discover JSON: separate-key learning populates decision"
    assert_jq_true "$jout" '.unknown_knowns | any(.evidence.node_id == "'"$learning_combined"'" and .evidence.decision == "keep candidates non-blocking" and .evidence.pattern == "probe before promoting to finding" and .evidence.pitfall == "unevidenced candidates become graph debt")' "discover JSON: combined-learning string parses into decision/pattern/pitfall"
    assert_jq_true "$jout" '.unknown_unknown_candidates | any(.source == "impact" and .evidence.node_id == "'"$impacted"'")' "discover JSON: impact nodes become candidates"
    assert_jq_true "$jout" '.sources.query.blockers == 6 and .sources.impact.impacted >= 1' "discover JSON: source counts summarize query and impact"

    limited=$("$WV" discover "$seed" --json --depth=2 --limit=5 2>&1)
    assert_jq_true "$limited" '.known_unknowns | length == 5 and any(.source == "blocks_edge") and any(.source == "risk_metadata") and any(.source == "query")' "discover JSON: bucket limit interleaves blockers, risks, and findings"

    # Simulate a query adapter returning metadata as JSON text instead of an
    # already-decoded object. Discovery should match context's defensive shape
    # handling rather than silently dropping criteria and risks.
    sqlite3 "$WV_DB" "UPDATE nodes SET metadata=json_quote('{\"done_criteria\":[\"string metadata criterion\"],\"risks\":[\"string metadata risk\"]}') WHERE id='$seed';"
    string_meta=$("$WV" discover "$seed" --json --depth=2 --limit=5 2>&1)
    assert_jq_true "$string_meta" '.known_knowns | any(.source == "done_criteria" and .meaning == "Done criterion: string metadata criterion")' "discover JSON: JSON-string metadata preserves criteria"
    assert_jq_true "$string_meta" '.known_unknowns | any(.source == "risk_metadata" and .meaning == "Recorded risk: string metadata risk")' "discover JSON: JSON-string metadata preserves risks"

    # Legacy metadata can contain a single risk as a scalar rather than an
    # array. Discovery must normalize that shape before applying jq map.
    sqlite3 "$WV_DB" "UPDATE nodes SET metadata='{\"risks\":\"scalar metadata risk\"}' WHERE id='$seed';"
    scalar_risk_meta=$("$WV" discover "$seed" --json --depth=2 --limit=5 2>&1)
    assert_jq_true "$scalar_risk_meta" '.known_unknowns | any(.source == "risk_metadata" and .meaning == "Recorded risk: scalar metadata risk")' "discover JSON: scalar risks metadata emits risk evidence"

    # wv-a1c40b: the keys the pre-mortem, blindspot-pass and clarify-spec
    # procedures write are read back, so the next agent inherits them.
    sqlite3 "$WV_DB" "UPDATE nodes SET metadata='{\"risks\":[{\"scenario\":\"migration drops rows\",\"impact\":\"critical\",\"likelihood\":\"medium\",\"tripwire\":\"row count differs\"}],\"assumptions\":[{\"claim\":\"helper exists\",\"status\":\"verified\",\"evidence\":\"lib/h.sh\"},{\"claim\":\"api returns json\",\"status\":\"unverified\",\"check\":\"call it\"},{\"claim\":\"cache is warm\",\"status\":\"falsified\"},\"bare assumption\"],\"spec\":{\"what\":\"w\",\"must_not_break\":[\"ordering\"]}}' WHERE id='$seed';"
    proc_meta=$("$WV" discover "$seed" --json --depth=2 2>&1)
    assert_jq_true "$proc_meta" '.known_unknowns | any(.source == "risk_metadata" and .meaning == "Recorded risk: migration drops rows (critical/medium); tripwire: row count differs")' "discover JSON: a pre-mortem risk object renders its scenario, not raw JSON"
    assert_jq_true "$proc_meta" '.known_knowns | any(.source == "assumption_metadata" and .meaning == "Verified assumption: helper exists (lib/h.sh)")' "discover JSON: a verified assumption is a known_known"
    assert_jq_true "$proc_meta" '.known_knowns | any(.source == "assumption_metadata" and .meaning == "Falsified assumption: cache is warm")' "discover JSON: a falsified assumption is a known_known the plan must not rely on"
    assert_jq_true "$proc_meta" '.known_unknowns | any(.source == "assumption_metadata" and .meaning == "Unverified assumption: api returns json [unverified]" and .probe == "Check before building on it: call it")' "discover JSON: an unverified assumption is a known_unknown with its check"
    assert_jq_true "$proc_meta" '.known_unknowns | any(.source == "assumption_metadata" and .meaning == "Unverified assumption: bare assumption")' "discover JSON: an untagged assumption is open"
    assert_jq_true "$proc_meta" '.known_knowns | any(.source == "spec_metadata" and .meaning == "Must not break: ordering")' "discover JSON: spec must_not_break is a known_known"

    ctx=$("$WV" context "$seed" --json --mode=discover 2>&1)
    assert_jq_true "$ctx" '.discovery.schema == "weave.discovery.v1" and (.discovery.unknown_unknown_candidates | length >= 1)' "context discover-mode: embeds bounded discovery report"

    # Claimed, not just activated: only the owner's claim is its active context (wv-43d6be).
    # The seed's open blockers make it unclaimable (wv-627ba0), so they close first;
    # its risks metadata still feeds known_unknowns for the assertions below.
    local refused_claim blocker_id
    refused_claim=$("$WV" work "$seed" 2>&1 || true)
    assert_contains "$refused_claim" "is blocked; refusing to claim it" "work: a seed with open blockers is not claimable"
    while read -r blocker_id; do
        [ -n "$blocker_id" ] && "$WV" update "$blocker_id" --status=done >/dev/null 2>&1
    done < <(sqlite3 "$WV_DB" "SELECT source FROM edges WHERE target='$seed' AND type='blocks';")
    "$WV" work "$seed" >/dev/null 2>&1
    boot=$("$WV" bootstrap --json 2>/dev/null)
    assert_jq_true "$boot" '.context.discovery.schema == "weave.discovery.v1" and (.context.discovery.unknown_unknown_candidates | length >= 1)' "bootstrap JSON: active context includes bounded discovery report"

    # wv-183684: the bounded coaching projection rides the discovery envelope,
    # so context and bootstrap inherit it without inventing their own rendering.
    # It is ADDITIVE: absent when no related finding carries promoted
    # occurrences, which is why the negative case is asserted first.
    assert_jq_true "$jout" '(has("coaching") | not) or (.coaching.format == "weave.coaching-response.v1")' \
        "discover JSON: coaching is absent or a valid coaching-response envelope"

    coach_meta=$(printf '%s' '{"type":"finding","finding":{"violation_type":"code:swallowed-exception","root_cause":"r","proposed_fix":"f","policy":"advisory","guide":{"id":"swallowed-exception","language":"python","source":"package"},"quality":{"promotion_id":"cp-aaaa","occurrences":[{"anchor":{"path":"app.py","normalized_match":"except Exception: pass","normalized_context":"except Exception: pass"},"merged":false,"detectors":[{"rule_id":"bare-except-pass","finding_key":"qf-bbbb","disposition":"accepted_defect","scan_count":2}],"location":{"scan_id":1,"line":12}}]}}}')
    coach_finding=$("$WV" add "Finding: code:swallowed-exception (1 occurrence)" --standalone --metadata="$coach_meta" --force 2>/dev/null | grep -o "wv-[0-9a-f]\{6\}" | sed -n 1p)
    "$WV" link "$coach_finding" "$seed" --type=references >/dev/null 2>&1
    coached=$("$WV" discover "$seed" --json 2>/dev/null)
    assert_jq_true "$coached" '.coaching.format == "weave.coaching-response.v1" and (.coaching.blocks | length >= 1) and (.coaching.blocks[0].occurrence_count >= 1)' \
        "discover JSON: a related promoted finding renders a bounded coaching block"
    assert_jq_true "$coached" '(.known_unknowns | length) >= 1 and (.schema == "weave.discovery.v1")' \
        "discover JSON: existing discovery fields keep their meaning alongside coaching"
    ctx_coached=$("$WV" context "$seed" --json --mode=discover 2>&1)
    assert_jq_true "$ctx_coached" '.discovery.coaching.format == "weave.coaching-response.v1"' \
        "context discover-mode: inherits the coaching projection from discovery"

    # The impacted child stays open for the reverse-impact assertions, so it is
    # parked: a parent does not close over an unaccounted open child (wv-76b361).
    "$WV" update "$impacted" --metadata='{"deferred":true,"deferred_reason":"fixture: seed closes over it"}' >/dev/null 2>&1
    "$WV" update "$seed" --status=done >/dev/null 2>&1
    done_out=$("$WV" discover "$seed" --json --depth=2 --limit=5 2>&1)
    assert_jq_true "$done_out" '.seed.status == "done" and .sources.impact.direction == "rev" and .sources.impact.available == true' "discover JSON: done seeds use explicit reverse impact"
    assert_jq_true "$done_out" '.sources.impact.impacted > 0 and (.unknown_unknown_candidates | length > 0)' "discover JSON: done seed reverse impact remains useful"
}

# ============================================================================
# Test: unified blocking signal (wv_blocking_reason) — cmd_context surfaces
# status / deferral / edge blocking, and agrees with cmd_ready. Closes the
# metadata-vs-edge dual representation (wv-f752a5).
# ============================================================================
test_unified_blocking() {
    echo ""
    echo "Test: unified blocking signal (context/ready agreement)"
    echo "======================================================="

    setup_test_env

    local ready_node deferred_node blocker target ctx
    ready_node=$("$WV" add "plain ready node" --force 2>&1 | node_id_from_output)
    deferred_node=$("$WV" add "deferred-todo node" --force 2>&1 | node_id_from_output)
    "$WV" update "$deferred_node" --metadata='{"deferred":true}' >/dev/null 2>&1

    # 'status' reason: wv block sets status=blocked (precedence status > edge)
    blocker=$("$WV" add "live blocker" --force 2>&1 | node_id_from_output)
    target=$("$WV" add "edge-blocked target" --force 2>&1 | node_id_from_output)
    "$WV" block "$target" --by="$blocker" >/dev/null 2>&1

    # context surfaces each reason
    ctx=$("$WV" context "$deferred_node" --json 2>/dev/null)
    assert_jq_true "$ctx" '.blocked == true and .blocked_reason == "deferral"' \
        "context: deferred-todo node is blocked (reason=deferral)"

    ctx=$("$WV" context "$target" --json 2>/dev/null)
    assert_jq_true "$ctx" '.blocked == true and .blocked_reason == "status"' \
        "context: wv-block'd node is blocked (reason=status)"

    # 'edge' reason: drift case — a todo node that still has a live inbound blocks
    # edge must stay excluded (the guard the original NOT EXISTS check provided).
    # Use a fresh node and reset status to todo so the blocks edge outranks status.
    local edge_blocker edge_target
    edge_blocker=$("$WV" add "edge-case blocker" --force 2>&1 | node_id_from_output)
    edge_target=$("$WV" add "edge-case target" --force 2>&1 | node_id_from_output)
    "$WV" block "$edge_target" --by="$edge_blocker" >/dev/null 2>&1
    "$WV" update "$edge_target" --status=todo >/dev/null 2>&1
    ctx=$("$WV" context "$edge_target" --json 2>/dev/null)
    assert_jq_true "$ctx" '.blocked == true and .blocked_reason == "edge"' \
        "context: todo node with a live blocks edge is blocked (reason=edge)"

    ctx=$("$WV" context "$ready_node" --json 2>/dev/null)
    assert_jq_true "$ctx" '.blocked == false and .blocked_reason == null' \
        "context: plain todo node is not blocked"

    # bootstrap mode carries the same signal
    ctx=$("$WV" context "$deferred_node" --json --mode=bootstrap 2>/dev/null)
    assert_jq_true "$ctx" '.blocked == true and .blocked_reason == "deferral"' \
        "context bootstrap-mode: deferral signal present"

    # ready AGREES: blocked nodes are excluded, the plain node is present
    local ready_json
    ready_json=$("$WV" ready --json 2>/dev/null)
    assert_jq_true "$ready_json" "any(.[]; .id == \"$ready_node\")" \
        "ready: plain todo node is ready"
    assert_jq_true "$ready_json" "all(.[]; .id != \"$deferred_node\")" \
        "ready: deferred-todo node excluded (agrees with context)"
    assert_jq_true "$ready_json" "all(.[]; .id != \"$target\")" \
        "ready: edge-blocked node excluded (agrees with context)"

    # wv-31d8c2: bootstrap's ready rows are wv ready's, not a second predicate.
    # Its hand-written query admitted parked, reserved, memory and foreign-claimed
    # nodes, so step 0 of every session advertised work wv ready hid.
    local reserved_node memory_node claimed_node boot
    reserved_node=$("$WV" add "reserved capture slot" --force --metadata='{"e5_reserved":true}' 2>&1 | node_id_from_output)
    memory_node=$("$WV" add "a remembered fact" --force --kind=memory 2>&1 | node_id_from_output)
    claimed_node=$("$WV" add "claimed elsewhere" --force --metadata='{"claimed_by":"another-agent"}' 2>&1 | node_id_from_output)
    boot=$("$WV" bootstrap --json --ready=50 2>/dev/null)
    assert_jq_true "$boot" "any(.ready[]; .id == \"$ready_node\")" \
        "bootstrap: plain todo node is ready"
    local excluded
    for excluded in "$deferred_node" "$target" "$edge_target" "$reserved_node" "$memory_node" "$claimed_node"; do
        assert_jq_true "$boot" "all(.ready[]; .id != \"$excluded\")" \
            "bootstrap: $excluded excluded (agrees with wv ready)"
    done
    assert_equals "$("$WV" ready --json-v2 2>/dev/null | jq -c '[.[].id]')" "$(echo "$boot" | jq -c '[.ready[].id]')" \
        "bootstrap: ready rows equal wv ready's, in its order"
    assert_equals "$("$WV" ready --json-v2 2>/dev/null | jq -c '[.[:2][].id]')" \
        "$("$WV" bootstrap --json --ready=2 2>/dev/null | jq -c '[.ready[].id]')" \
        "bootstrap --ready=2: wv ready's first two rows"
    assert_contains "$("$WV" bootstrap --json --ready=x 2>&1)" "--ready" \
        "bootstrap: a non-numeric --ready is refused"

    # wv-31d8c2 widening: the completion trail's "Unblocked:" line named every
    # todo target of the closed node's blocks edges, including one a deferral
    # or another open blocker still holds. Driven directly: wv done skips the
    # trail under this suite's custom WV_DB.
    local closer freed parked held other_blocker trail
    closer=$("$WV" add "closing blocker" --force 2>&1 | node_id_from_output)
    freed=$("$WV" add "freed target" --force 2>&1 | node_id_from_output)
    parked=$("$WV" add "parked target" --force 2>&1 | node_id_from_output)
    held=$("$WV" add "still-held target" --force 2>&1 | node_id_from_output)
    other_blocker=$("$WV" add "other open blocker" --force 2>&1 | node_id_from_output)
    "$WV" block "$freed" --by="$closer" >/dev/null 2>&1
    "$WV" block "$parked" --by="$closer" >/dev/null 2>&1
    "$WV" update "$parked" --metadata='{"deferred":true}' >/dev/null 2>&1
    "$WV" block "$held" --by="$closer" >/dev/null 2>&1
    "$WV" block "$held" --by="$other_blocker" >/dev/null 2>&1
    "$WV" update "$held" --status=todo >/dev/null 2>&1
    "$WV" "done" "$closer" --no-warn --skip-verification >/dev/null 2>&1
    mkdir -p "$TEST_DIR/.weave"
    : > "$TEST_DIR/.weave/trails.md"
    (cd "$TEST_DIR" && WEAVE_DIR="$TEST_DIR/.weave" WV_DB="$WV_DB" bash -c "
        source '$PROJECT_ROOT/scripts/lib/wv-validate.sh'
        source '$PROJECT_ROOT/scripts/lib/wv-db.sh'
        source '$PROJECT_ROOT/scripts/lib/wv-attempt-journal.sh'
        source '$PROJECT_ROOT/scripts/cmd/wv-cmd-graph.sh'
        source '$PROJECT_ROOT/scripts/cmd/wv-cmd-core.sh'
        _done_write_trail '$closer'
    ")
    trail=$(grep '^- Unblocked:' "$TEST_DIR/.weave/trails.md" || true)
    assert_contains "$trail" "$freed" "trail: a target with no other hold is reported unblocked"
    assert_not_contains "$trail" "$parked" "trail: a deferred target is not reported unblocked"
    assert_not_contains "$trail" "$held" "trail: a target another open blocker holds is not reported unblocked"
}

# ============================================================================
# Test: wv context --json surfaces gate metadata (wv-cccf70)
# ============================================================================
test_context_node_gate_fields() {
    echo ""
    echo "Test: wv context --json surfaces done_criteria/risks/risk_level"
    echo "================================================================"

    setup_test_env

    local id ctx
    id=$("$WV" add "gate metadata test" --standalone --force \
        --criteria="c1|c2" --risks=medium 2>&1 | node_id_from_output)

    # wv-cccf70: {id,text,status} used to drop done_criteria/risks/
    # risk_level entirely from .node -- wv preflight was the only reliable
    # read path for has_done_criteria, confirmed exact match to an
    # external audit repro (agent misdiagnosed --risks as also dropped
    # because .node returned no metadata at all to check against).
    ctx=$("$WV" context "$id" --json --mode=bootstrap 2>&1)
    assert_jq_true "$ctx" '.node.done_criteria == ["c1", "c2"]' \
        "context bootstrap-mode: .node.done_criteria present and correct"
    assert_jq_true "$ctx" '.node.risk_level == "medium"' \
        "context bootstrap-mode: .node.risk_level present and correct"

    ctx=$("$WV" context "$id" --json --mode=discover 2>&1)
    assert_jq_true "$ctx" '.node.done_criteria == ["c1", "c2"]' \
        "context discover-mode: .node.done_criteria present and correct"
    assert_jq_true "$ctx" '.node.risk_level == "medium"' \
        "context discover-mode: .node.risk_level present and correct"

    # A node with no gate metadata at all must still resolve to the
    # documented default shape (empty array / null), not a jq error from
    # indexing a missing key.
    local bare_id bare_ctx
    bare_id=$("$WV" add "no gate metadata" --standalone --force 2>&1 | node_id_from_output)
    bare_ctx=$("$WV" context "$bare_id" --json --mode=discover 2>&1)
    assert_jq_true "$bare_ctx" '.node.done_criteria == [] and .node.risk_level == null' \
        "context discover-mode: bare node defaults done_criteria=[] risk_level=null"
}

# ============================================================================
# Test: wv context survives oversized payloads and fails loudly (wv-5850d4)
#
# cmd_context used to hand every payload to jq as an --argjson argv string.
# One argument over MAX_ARG_STRLEN (131072 on Linux) makes execve fail with
# E2BIG before jq starts, and the old `jq | tee` pipeline reported tee's exit
# status — so the command printed nothing and returned 0. On the live graph
# that silently broke `wv context <id> --json` for every node on the pre-Rust
# evidence epic. The payloads now arrive via --slurpfile, so size is not a
# correctness boundary, and a compose failure propagates.
# ============================================================================
test_context_oversized_payload() {
    echo ""
    echo "Test: wv context composes oversized packs and fails loudly"
    echo "================================================================"

    setup_test_env

    local seed pad meta_file i pid
    seed=$("$WV" add "oversized pack seed" --standalone --force 2>&1 | node_id_from_output)

    # 50KB of pitfall text per node. Three survive the LIMIT 3 slice, so the
    # composed pitfalls payload is ~150KB — still past MAX_ARG_STRLEN. The
    # per-query LIMIT alone would not save this; only reading from files does.
    pad=$(printf 'x%.0s' $(seq 1 50000))
    meta_file="$TEST_DIR/pitfall-meta.json"

    for i in 1 2 3 4; do
        pid=$("$WV" add "oversized pitfall node $i" --standalone --force 2>&1 | node_id_from_output)
        jq -n --arg p "PITFALL_MARKER_$i $pad" '{pitfall: $p}' > "$meta_file"
        "$WV" update "$pid" --metadata-file "$meta_file" >/dev/null 2>&1
        "$WV" link "$pid" "$seed" --type=relates_to >/dev/null 2>&1
    done

    local ctx rc
    ctx=$("$WV" context "$seed" --json 2>/dev/null)
    rc=$?

    assert_equals "0" "$rc" "context: oversized pitfall payload still exits 0"
    assert_jq_true "$ctx" '.node.id != null' \
        "context: oversized pitfall payload still emits a parseable pack"
    assert_jq_true "$ctx" '(.pitfalls | length) == 3' \
        "context: pitfalls bounded to 3 regardless of neighborhood size"
    assert_jq_true "$ctx" '(.related | length) <= 5' \
        "context: related bounded to 5"

    # The pitfalls query selected json(n.metadata) with no AS metadata alias,
    # so the composer's .metadata was always null and every entry rendered
    # pitfall: null — the section existed but carried nothing.
    assert_jq_true "$ctx" \
        '(.pitfalls | map(.pitfall) | all(type == "string" and startswith("PITFALL_MARKER_")))' \
        "context: pitfall text actually reaches the pack (metadata alias)"

    # A failing composer must not look like a successful empty pack.
    local shim_dir real_jq out
    real_jq=$(command -v jq)
    shim_dir="$TEST_DIR/jq-shim"
    mkdir -p "$shim_dir"
    {
        echo '#!/bin/bash'
        echo 'for a in "$@"; do'
        # shellcheck disable=SC2016  # writes a script whose $ expands when that script runs
        echo '    if [ "$a" = "--slurpfile" ]; then'
        echo '        echo "forced compose failure" >&2'
        echo '        exit 5'
        echo '    fi'
        echo 'done'
        echo "exec $real_jq \"\$@\""
    } > "$shim_dir/jq"
    chmod +x "$shim_dir/jq"

    rm -rf "$TEST_DIR/context_cache"
    assert_fails "context: compose failure returns non-zero" \
        env PATH="$shim_dir:$PATH" "$WV" context "$seed" --json

    rm -rf "$TEST_DIR/context_cache"
    # set -euo pipefail is active: the failing command must not abort the suite.
    out=$(PATH="$shim_dir:$PATH" "$WV" context "$seed" --json 2>/dev/null) || true
    assert_equals "" "$out" "context: compose failure writes nothing to stdout"

    # ...and must not leave the failure behind as a servable cache entry.
    rm -rf "$TEST_DIR/context_cache"
    PATH="$shim_dir:$PATH" "$WV" context "$seed" --json >/dev/null 2>&1 || true
    ctx=$("$WV" context "$seed" --json 2>/dev/null)
    assert_jq_true "$ctx" '.node.id != null' \
        "context: a failed compose is not cached as an empty pack"
}

# ============================================================================
# Mutation refusal through the public dispatcher (wv-ccd364). Each trigger
# lives only in setup_test_env's disposable repository, never the live graph.
test_graph_mutation_refusal() {
    local scenario source target out rc sql success
    for scenario in block_insert block_update link_insert link_update unlink_delete; do
        setup_test_env
        source=$("$WV" add "Refusal source" --force 2>&1 | node_id_from_output)
        target=$("$WV" add "Refusal target" --force 2>&1 | node_id_from_output)
        local -a args
        case "$scenario" in
            block_insert|block_update)
                args=(block "$target" --by="$source")
                success="is now blocked by"
                if [ "$scenario" = block_insert ]; then
                    sql="BEFORE INSERT ON edges"
                else
                    sql="BEFORE UPDATE OF status ON nodes WHEN NEW.id='$target' AND NEW.status='blocked'"
                fi
                ;;
            link_insert|link_update)
                args=(link "$source" "$target" --type=relates_to --weight=0.5)
                success="Linked:"
                sql="BEFORE INSERT ON edges"
                if [ "$scenario" = link_update ]; then
                    "$WV" link "$source" "$target" --type=relates_to --context='{"summary":"keep explicit"}' >/dev/null 2>&1
                    sql="BEFORE UPDATE ON edges"
                fi
                ;;
            unlink_delete)
                "$WV" link "$source" "$target" --type=relates_to >/dev/null 2>&1
                args=(unlink "$source" "$target" --type=relates_to)
                success="Unlinked:"
                sql="BEFORE DELETE ON edges"
                ;;
        esac
        local before
        before=$(sqlite3 "$WV_DB" "SELECT source,target,type,weight,context,created_at FROM edges; SELECT id,status,updated_at FROM nodes ORDER BY id;")
        sqlite3 "$WV_DB" "CREATE TRIGGER refuse_graph $sql BEGIN SELECT RAISE(ABORT, 'forced graph refusal'); END;"
        rc=0
        out=$("$WV" "${args[@]}" 2>&1) || rc=$?
        assert_equals "1" "$rc" "$scenario: refusal exits 1"
        assert_contains "$out" "forced graph refusal" "$scenario: real SQLite refusal surfaced"
        assert_not_contains "$out" "$success" "$scenario: no success announcement"
        assert_equals "$before" "$(sqlite3 "$WV_DB" "SELECT source,target,type,weight,context,created_at FROM edges; SELECT id,status,updated_at FROM nodes ORDER BY id;")" "$scenario: no partial graph mutation"
        sqlite3 "$WV_DB" "DROP TRIGGER refuse_graph;"
        rc=0
        out=$("$WV" "${args[@]}" 2>&1) || rc=$?
        assert_equals "0" "$rc" "$scenario: retry succeeds"
        assert_contains "$out" "$success" "$scenario: retry announces success"
        case "$scenario" in
            block_*)
                assert_equals "1|blocked" "$(sqlite3 "$WV_DB" "SELECT count(*), (SELECT status FROM nodes WHERE id='$target') FROM edges WHERE source='$source' AND target='$target' AND type='blocks';")" "$scenario: retry commits edge and status"
                ;;
            link_*)
                assert_equals "0.5" "$(sqlite3 "$WV_DB" "SELECT weight FROM edges WHERE source='$source' AND target='$target';")" "$scenario: retry commits weight"
                if [ "$scenario" = link_update ]; then
                    assert_equals "keep explicit" "$(sqlite3 "$WV_DB" "SELECT json_extract(context,'$.summary') FROM edges;")" "$scenario: auto upsert preserves explicit context"
                fi
                ;;
            unlink_delete)
                assert_equals "0" "$(sqlite3 "$WV_DB" 'SELECT count(*) FROM edges;')" "$scenario: retry deletes edge"
                ;;
        esac
    done
}

# Main
# ============================================================================
main() {
    echo "========================================"
    echo "Weave Graph Command Tests"
    echo "========================================"

    test_block
    test_link
    test_graph_mutation_refusal
    test_resolve
    test_related
    test_edges
    test_path
    test_impact
    test_impact_suites_matching
    test_discover
    test_unified_blocking
    test_context_node_gate_fields
    test_context_oversized_payload

    echo ""
    echo "========================================"
    echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
    echo "========================================"

    if [ "$TESTS_FAILED" -gt 0 ]; then
        echo -e "${RED}$TESTS_FAILED test(s) failed${NC}"
        exit 1
    else
        echo -e "${GREEN}All tests passed${NC}"
        exit 0
    fi
}

main "$@"
