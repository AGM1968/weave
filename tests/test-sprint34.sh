#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# test-sprint34.sh — Test Sprint 3+4 features
#
# Tests: wv tree, wv plan, aliases, learning quality scoring,
#        wv health --history, wv session-summary, wv learnings --dedup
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
NC='\033[0m'

# Test counters
TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

# Paths
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WV="$PROJECT_ROOT/scripts/wv"

# Test environment
TEST_DIR="/tmp/wv-sprint34-test-$$"
export WV_HOT_ZONE="$TEST_DIR"
export WV_DB="$TEST_DIR/brain.db"
export WV_REQUIRE_LEARNING=0
# No session identity from the parent: session-summary below writes the flat
# .session_snapshot, and an inherited harness session id would move wv's read
# to the per-session name (wv-9a867a, wv-595343). WV_SESSION_IDENTITY=0 keeps
# claims on the coarse owner.
unset WV_SESSION_ID CLAUDE_CODE_SESSION_ID CODEX_THREAD_ID PI_SESSION_ID AMP_CURRENT_THREAD_ID
export WV_SESSION_IDENTITY=0

cleanup() {
    cd /tmp
    if [ -d "$TEST_DIR" ]; then
        rm -rf "$TEST_DIR"
    fi
}
trap cleanup EXIT

# tests/run-all.sh runs up to 4 suites concurrently (documented there:
# "Launching every suite at once exhausts sandbox resources and causes
# mid-suite exits") -- under real contention a `git` subprocess can
# transiently fail to even fork, and under `set -e` that silently kills this
# whole suite with no error text (reproduced: dies right after echoing a
# section header, before any assertion runs). Every call here is idempotent
# (init/config/an --allow-empty commit), so retrying past a transient
# failure is safe; a real, persistent failure still surfaces after 3 tries.
_retry_or_die() {
    local attempt
    for attempt in 1 2 3; do
        "$@" && return 0
        sleep 0.3
    done
    echo "FATAL: '$*' failed 3 times (transient resource exhaustion?)" >&2
    return 1
}

setup_test_env() {
    rm -rf "$TEST_DIR"
    mkdir -p "$TEST_DIR/.weave"
    cd "$TEST_DIR"
    # Need git repo for WEAVE_DIR resolution
    _retry_or_die git init -q
    # Disable GPG signing and set identity (global config may lack user.email in CI/SSH)
    _retry_or_die git config commit.gpgsign false
    _retry_or_die git config user.email "test@weave.local"
    _retry_or_die git config user.name "Weave Test"
}

# ---------------------------------------------------------------------------
# Test helpers
# ---------------------------------------------------------------------------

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

strip_ansi() {
    # Remove ANSI escape sequences for clean text comparison
    LC_ALL=C sed $'s/\e\\[[0-9;]*m//g'
}

assert_contains() {
    local haystack="$1" needle="$2" message="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if grep -qF -- "$needle" <<< "$(strip_ansi <<< "$haystack")"; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Expected to find: $needle"
        echo "  In: $(echo "$haystack" | strip_ansi | sed -n '1,5p')"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

assert_not_contains() {
    local haystack="$1" needle="$2" message="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if ! grep -qF -- "$needle" <<< "$(strip_ansi <<< "$haystack")"; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Expected NOT to find: $needle"
        echo "  In: $(echo "$haystack" | strip_ansi | sed -n '1,5p')"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

assert_success() {
    local message="$1"; shift
    TESTS_RUN=$((TESTS_RUN + 1))
    if "$@" >/dev/null 2>&1; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Command failed: $*"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

assert_fails() {
    local message="$1"; shift
    TESTS_RUN=$((TESTS_RUN + 1))
    if ! "$@" >/dev/null 2>&1; then
        echo -e "${GREEN}✓${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} $message"
        echo "  Expected command to fail: $*"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

assert_json_field() {
    local json="$1" field="$2" expected="$3" message="$4"
    local actual
    actual=$(echo "$json" | jq -r "$field" 2>/dev/null)
    assert_equals "$expected" "$actual" "$message"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: wv tree
# ═══════════════════════════════════════════════════════════════════════════

test_tree() {
    echo ""
    echo "=== wv tree ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    # Create hierarchy: epic -> feature -> task
    local epic_id feature_id task1_id task2_id
    epic_id=$($WV add "Epic: Build auth system" 2>/dev/null | tail -1)
    # "Epic:" makes the root an epic (wv-f7dfd3), so its children are created
    # with --force and linked below, as the orphan guard would otherwise refuse.
    feature_id=$($WV add "Feature: Login flow" --force 2>/dev/null | tail -1)
    task1_id=$($WV add "Task: Create login form" --force 2>/dev/null | tail -1)
    task2_id=$($WV add "Task: Add JWT tokens" --force 2>/dev/null | tail -1)

    # Link: feature implements epic, tasks implement feature
    $WV link "$feature_id" "$epic_id" --type=implements >/dev/null 2>&1
    $WV link "$task1_id" "$feature_id" --type=implements >/dev/null 2>&1
    $WV link "$task2_id" "$feature_id" --type=implements >/dev/null 2>&1

    # Basic tree output
    local tree_out
    tree_out=$($WV tree 2>&1)
    assert_contains "$tree_out" "Epic: Build auth system" "tree: shows epic root"
    assert_contains "$tree_out" "Feature: Login flow" "tree: shows feature child"
    assert_contains "$tree_out" "Task: Create login form" "tree: shows task grandchild"
    assert_contains "$tree_out" "Task: Add JWT tokens" "tree: shows second task"

    # JSON output
    local tree_json
    tree_json=$($WV tree --json 2>&1)
    local json_count
    json_count=$(echo "$tree_json" | jq 'length' 2>/dev/null)
    assert_equals "4" "$json_count" "tree --json: returns all 4 nodes"

    # Check depth field exists in JSON
    local has_depth
    has_depth=$(echo "$tree_json" | jq '.[0] | has("depth")' 2>/dev/null)
    assert_equals "true" "$has_depth" "tree --json: nodes have depth field"

    # Depth limit
    local tree_depth1
    tree_depth1=$($WV tree --depth=1 2>&1)
    assert_contains "$tree_depth1" "Epic: Build auth system" "tree --depth=1: shows root"
    assert_contains "$tree_depth1" "Feature: Login flow" "tree --depth=1: shows depth 1"
    assert_not_contains "$tree_depth1" "Task: Create login form" "tree --depth=1: hides depth 2"

    # Active filter — mark epic done, create and claim a second active root.
    # Its feature is parked first: a parent does not close over an unaccounted
    # open child (wv-76b361).
    $WV update "$feature_id" --metadata='{"deferred":true,"deferred_reason":"fixture: the epic closes over it"}' >/dev/null 2>&1
    $WV "done" "$epic_id" >/dev/null 2>&1
    local active_epic
    active_epic=$($WV add "Epic: Active project" 2>/dev/null | tail -1)
    $WV work "$active_epic" >/dev/null 2>&1

    local tree_active
    tree_active=$($WV tree --active 2>&1)
    assert_not_contains "$tree_active" "Epic: Build auth system" "tree --active: hides done epics"
    assert_contains "$tree_active" "Epic: Active project" "tree --active: shows active roots"

    # Orphan nodes (no implements edges) become roots
    local orphan_id
    orphan_id=$($WV add "Orphan task" --force 2>/dev/null | tail -1)
    local tree_orphan
    tree_orphan=$($WV tree 2>&1)
    assert_contains "$tree_orphan" "Orphan task" "tree: orphan nodes appear as roots"

    # Multiple roots displayed
    local root_count
    root_count=$(echo "$tree_orphan" | grep -cE "Epic:|Orphan" || true)
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ "$root_count" -ge 2 ]; then
        echo -e "${GREEN}✓${NC} tree: multiple roots displayed"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} tree: multiple roots displayed (got $root_count)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: wv plan
# ═══════════════════════════════════════════════════════════════════════════

test_plan() {
    echo ""
    echo "=== wv plan ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    # Create test markdown file
    cat > "$TEST_DIR/plan.md" << 'PLANEOF'
# My Project Plan

## Prioritized Backlog

Some intro text.

### Sprint 1: Quick Wins — ~2 hours

1. **Fix login bug** — Users can't log in
2. **Add logout button** — Missing from nav
3. Update footer text

After this sprint: login works.

### Sprint 2: New Features — ~4 hours

1. **Add user profiles** — Display name, avatar
2. **Add settings page** — Theme, notifications

---

## What We're NOT Doing
PLANEOF

    # Dry run — no nodes created
    local dry_out
    dry_out=$($WV plan "$TEST_DIR/plan.md" --sprint=1 --dry-run 2>&1)
    assert_contains "$dry_out" "Sprint 1" "plan --dry-run: shows sprint title"
    assert_contains "$dry_out" "Fix login bug" "plan --dry-run: lists task 1"
    assert_contains "$dry_out" "Add logout button" "plan --dry-run: lists task 2"
    assert_contains "$dry_out" "Update footer text" "plan --dry-run: lists task 3"
    assert_contains "$dry_out" "Tasks: 3" "plan --dry-run: correct task count"
    assert_contains "$dry_out" "Dry run" "plan --dry-run: shows dry run label"

    # Verify no nodes were created
    local node_count
    node_count=$($WV list --all --json 2>/dev/null | jq 'length' 2>/dev/null)
    assert_equals "0" "$node_count" "plan --dry-run: no nodes created"

    # Actual import
    local plan_out
    plan_out=$($WV plan "$TEST_DIR/plan.md" --sprint=1 2>&1)
    assert_contains "$plan_out" "Epic:" "plan: creates epic"
    assert_contains "$plan_out" "Task:" "plan: creates tasks"

    # Check nodes exist
    node_count=$($WV list --all --json 2>/dev/null | jq 'length' 2>/dev/null)
    assert_equals "4" "$node_count" "plan: created 1 epic + 3 tasks"

    # Bold markers stripped
    local tasks_json
    tasks_json=$($WV list --all --json 2>/dev/null)
    local has_bold
    has_bold=$(echo "$tasks_json" | jq '[.[] | .text | contains("**")] | any' 2>/dev/null)
    assert_equals "false" "$has_bold" "plan: bold markers stripped from task text"

    # Sprint 2 import
    plan_out=$($WV plan "$TEST_DIR/plan.md" --sprint=2 2>&1)
    assert_contains "$plan_out" "Sprint 2" "plan: sprint 2 parsed"
    assert_contains "$plan_out" "Add user profiles" "plan: sprint 2 task 1"

    # Missing file
    local err_out
    err_out=$($WV plan "$TEST_DIR/nonexistent.md" --sprint=1 2>&1 || true)
    assert_contains "$err_out" "not found" "plan: error on missing file"

    # Missing sprint
    err_out=$($WV plan "$TEST_DIR/plan.md" --sprint=99 2>&1 || true)
    assert_contains "$err_out" "not found" "plan: error on missing sprint"

    # No sprint flag
    err_out=$($WV plan "$TEST_DIR/plan.md" 2>&1 || true)
    assert_contains "$err_out" "sprint=N required" "plan: error when no --sprint"

    # No file arg
    err_out=$($WV plan 2>&1 || true)
    assert_contains "$err_out" "file required" "plan: error when no file"

    # Section boundary: Sprint 2 stops at --- rule
    local sprint2_tasks
    sprint2_tasks=$($WV plan "$TEST_DIR/plan.md" --sprint=2 --dry-run 2>&1)
    assert_contains "$sprint2_tasks" "Tasks: 2" "plan: sprint 2 has 2 tasks (stops at ---)"
    assert_not_contains "$sprint2_tasks" "NOT Doing" "plan: doesn't bleed into next section"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: wv plan edge-wiring (after: on continuation lines)
# ═══════════════════════════════════════════════════════════════════════════

test_plan_edges() {
    echo ""
    echo "=== wv plan edge-wiring ==="
    setup_test_env

    # Plan with multi-line tasks where (after:) is on continuation lines
    cat > "$TEST_DIR/plan-edges.md" << 'PLANEOF'
# Edge Test Plan

### Sprint 1: Edge Wiring — Test

1. **task-a** -- First task with no dependencies.
   This is a multi-line description. (priority: 1)

2. **task-b** -- Second task depends on first.
   More details here. (after: task-a)

3. **task-c** -- Third task depends on second.
   Extended description spanning
   multiple continuation lines. (after: task-b)

4. **task-d** -- Fourth task also depends on first.
   (after: task-a)

PLANEOF

    # Import sprint
    local plan_out
    plan_out=$($WV plan "$TEST_DIR/plan-edges.md" --sprint=1 2>&1)
    assert_contains "$plan_out" "Epic:" "plan-edges: creates epic"

    # Check edge count reported
    assert_contains "$plan_out" "dependency edge" "plan-edges: reports edge creation"

    # Verify edges exist in DB: task-a blocks task-b
    local task_a_id task_b_id task_c_id task_d_id
    task_a_id=$(sqlite3 "$WV_DB" "SELECT id FROM nodes WHERE alias='task-a';")
    task_b_id=$(sqlite3 "$WV_DB" "SELECT id FROM nodes WHERE alias='task-b';")
    task_c_id=$(sqlite3 "$WV_DB" "SELECT id FROM nodes WHERE alias='task-c';")
    task_d_id=$(sqlite3 "$WV_DB" "SELECT id FROM nodes WHERE alias='task-d';")

    # task-a should block task-b
    local ab_edge
    ab_edge=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM edges WHERE source='$task_a_id' AND target='$task_b_id' AND type='blocks';")
    assert_equals "1" "$ab_edge" "plan-edges: task-a blocks task-b"

    # task-b should block task-c
    local bc_edge
    bc_edge=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM edges WHERE source='$task_b_id' AND target='$task_c_id' AND type='blocks';")
    assert_equals "1" "$bc_edge" "plan-edges: task-b blocks task-c"

    # task-a should block task-d
    local ad_edge
    ad_edge=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM edges WHERE source='$task_a_id' AND target='$task_d_id' AND type='blocks';")
    assert_equals "1" "$ad_edge" "plan-edges: task-a blocks task-d"

    # Verify priority extraction from continuation lines
    local task_a_priority
    task_a_priority=$(sqlite3 "$WV_DB" "SELECT json_extract(metadata, '$.priority') FROM nodes WHERE alias='task-a';")
    assert_equals "1" "$task_a_priority" "plan-edges: priority on continuation line extracted"

    # Total: 3 blocking edges + 4 implements edges = 7 edges
    local total_blocks
    total_blocks=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM edges WHERE type='blocks';")
    assert_equals "3" "$total_blocks" "plan-edges: exactly 3 blocking edges created"

    # Cross-sprint edge test: Sprint 2 references Sprint 1 alias via DB lookup
    setup_test_env

    cat > "$TEST_DIR/plan-xsprint.md" << 'PLANEOF'
# Cross-Sprint Plan

### Sprint 1: Foundation

1. **base-setup** -- Create the foundation module.

---

### Sprint 2: Extension

1. **ext-feature** -- Extend foundation with new capability.
   Requires base to be done first. (after: base-setup)

PLANEOF
    # Import Sprint 1 first
    $WV plan "$TEST_DIR/plan-xsprint.md" --sprint=1 >/dev/null 2>&1
    # Import Sprint 2 — must resolve base-setup alias from DB
    local s2_out
    s2_out=$($WV plan "$TEST_DIR/plan-xsprint.md" --sprint=2 2>&1)
    assert_contains "$s2_out" "dependency edge" "plan-xsprint: cross-sprint edge created"

    local base_id ext_id
    base_id=$(sqlite3 "$WV_DB" "SELECT id FROM nodes WHERE alias='base-setup';")
    ext_id=$(sqlite3 "$WV_DB" "SELECT id FROM nodes WHERE alias='ext-feature';")
    local xsprint_edge
    xsprint_edge=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM edges WHERE source='$base_id' AND target='$ext_id' AND type='blocks';")
    assert_equals "1" "$xsprint_edge" "plan-xsprint: base-setup blocks ext-feature across sprints"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: Human-readable aliases
# ═══════════════════════════════════════════════════════════════════════════

test_aliases() {
    echo ""
    echo "=== Aliases ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    # Create node with alias
    local id1
    id1=$($WV add "Fix authentication bug" --alias=auth-bug 2>/dev/null | tail -1)
    assert_success "alias: node created with alias" test -n "$id1"

    # Show via alias
    local show_out
    show_out=$($WV show auth-bug 2>&1)
    assert_contains "$show_out" "Fix authentication bug" "alias: show resolves alias"
    assert_contains "$show_out" "auth-bug" "alias: show displays alias"

    # Show via original ID still works
    show_out=$($WV show "$id1" 2>&1)
    assert_contains "$show_out" "Fix authentication bug" "alias: show by ID still works"

    # Done via alias
    local id2
    id2=$($WV add "Deploy hotfix" --alias=deploy 2>/dev/null | tail -1)
    $WV "done" deploy >/dev/null 2>&1
    local status
    status=$($WV show "$id2" --json 2>&1 | jq -r '.status' 2>/dev/null)
    assert_equals "done" "$status" "alias: done resolves alias"

    # Update via alias
    local id3
    id3=$($WV add "Refactor DB" --alias=refactor-db 2>/dev/null | tail -1)
    $WV update refactor-db --text="Refactor database layer" >/dev/null 2>&1
    local updated_text
    updated_text=$($WV show "$id3" --json 2>&1 | jq -r '.text' 2>/dev/null)
    assert_equals "Refactor database layer" "$updated_text" "alias: update resolves alias"

    # Change alias
    $WV update "$id3" --alias=db-refactor >/dev/null 2>&1
    show_out=$($WV show db-refactor 2>&1)
    assert_contains "$show_out" "Refactor database layer" "alias: updated alias resolves"

    # Work via alias
    local id4
    id4=$($WV add "Write tests" --alias=tests 2>/dev/null | tail -1)
    $WV work tests >/dev/null 2>&1
    status=$($WV show "$id4" --json 2>&1 | jq -r '.status' 2>/dev/null)
    assert_equals "active" "$status" "alias: work resolves alias"

    # Non-existent alias fails gracefully (exit 1, no crash)
    assert_fails "alias: non-existent alias fails gracefully" "$WV" show nonexistent-alias

    # Alias uniqueness — duplicate alias rejected for non-done nodes
    $WV add "Duplicate task" --alias=tests 2>/dev/null || true
    local alias_count
    alias_count=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM nodes WHERE alias='tests';" 2>/dev/null)
    assert_equals "1" "$alias_count" "alias: uniqueness enforced for active nodes"

    # Alias reuse — allowed when prior node is done
    $WV "done" "$id4" --learning="test" --no-overlap-check 2>/dev/null || true
    local id4_reuse
    id4_reuse=$($WV add "Reuse after done" --alias=tests 2>/dev/null | tail -1)
    local reuse_count
    reuse_count=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM nodes WHERE alias='tests';" 2>/dev/null)
    assert_equals "2" "$reuse_count" "alias: reuse allowed after done"
    # Resolve prefers the non-done node
    local resolved_id
    resolved_id=$($WV show tests --json 2>&1 | jq -r '.id' 2>/dev/null)
    assert_equals "$id4_reuse" "$resolved_id" "alias: resolve prefers non-done"

    # Block via alias
    local id5 id6
    id5=$($WV add "Blocker task" --alias=blocker 2>/dev/null | tail -1)
    id6=$($WV add "Blocked task" --alias=blocked 2>/dev/null | tail -1)
    $WV block blocked --by="$id5" >/dev/null 2>&1
    local blocked_status
    blocked_status=$($WV show "$id6" --json 2>&1 | jq -r '.status' 2>/dev/null)
    assert_equals "blocked" "$blocked_status" "alias: block resolves alias"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: duplicate task guards
# ═══════════════════════════════════════════════════════════════════════════

test_duplicate_task_guards() {
    echo ""
    echo "=== duplicate task guards ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    local first_id
    first_id=$($WV add "Task: document DISCOVERY_TOOLS constant" 2>/dev/null | tail -1)
    $WV "done" "$first_id" --learning="already documented" --no-overlap-check >/dev/null 2>&1

    local dup_add_out
    dup_add_out=$($WV add "Task: document DISCOVERY_TOOLS constant" 2>&1 || true)
    assert_contains "$dup_add_out" "Matching completed nodes exist" "dedup: add blocks exact recent done duplicate"

    local add_count
    add_count=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM nodes WHERE text='Task: document DISCOVERY_TOOLS constant';" 2>/dev/null)
    assert_equals "1" "$add_count" "dedup: add does not create duplicate node"

    local forced_id
    forced_id=$($WV add "Task: document DISCOVERY_TOOLS constant" --force 2>/dev/null | tail -1)
    local forced_count
    forced_count=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM nodes WHERE text='Task: document DISCOVERY_TOOLS constant';" 2>/dev/null)
    assert_equals "2" "$forced_count" "dedup: add --force still allows intentional duplicate"
    $WV "done" "$forced_id" --learning="forced duplicate for test" --no-overlap-check >/dev/null 2>&1

    local quick_before
    quick_before=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM nodes WHERE text='Task: document DISCOVERY_TOOLS constant';" 2>/dev/null)
    local quick_out
    quick_out=$($WV quick "Task: document DISCOVERY_TOOLS constant" 2>&1 || true)
    assert_contains "$quick_out" "Matching completed nodes exist" "dedup: quick blocks exact recent done duplicate"

    local quick_after
    quick_after=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM nodes WHERE text='Task: document DISCOVERY_TOOLS constant';" 2>/dev/null)
    assert_equals "$quick_before" "$quick_after" "dedup: quick does not create duplicate node"

    # wv-c2d02a: a reworded duplicate of an OPEN node. The previous rule ANDed
    # the first five long words, so changing one ("command" -> "wrapper") hid
    # it; the IDF-weighted overlap rule catches it. A real pair from the graph.
    $WV add "feat(agent): add ship-agent non-interactive lifecycle command" >/dev/null 2>&1
    $WV add "fix(install): prune stale skills from the config directory" >/dev/null 2>&1
    local reworded_out reworded_count
    reworded_out=$($WV add "Task: add ship-agent non-interactive lifecycle wrapper" 2>&1 || true)
    assert_contains "$reworded_out" "Similar active nodes exist" "dedup: a reworded duplicate of an open node is caught"
    reworded_count=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM nodes WHERE text='Task: add ship-agent non-interactive lifecycle wrapper';" 2>/dev/null)
    assert_equals "0" "$reworded_count" "dedup: the reworded duplicate is not created"
    local distinct_count
    $WV add "feat(query): typed metadata equality for booleans" >/dev/null 2>&1 || true
    distinct_count=$(sqlite3 "$WV_DB" "SELECT COUNT(*) FROM nodes WHERE text='feat(query): typed metadata equality for booleans';" 2>/dev/null)
    assert_equals "1" "$distinct_count" "dedup: distinct work sharing no rare words is not refused"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: Explicit done-node reopen
# ═══════════════════════════════════════════════════════════════════════════

test_explicit_reopen() {
    echo ""
    echo "=== Explicit Done-Node Reopen ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    local id
    id=$($WV add "Task: reopen fixture" 2>/dev/null | tail -1)
    $WV "done" "$id" --learning="fixture for explicit reopen semantics" --no-overlap-check >/dev/null 2>&1

    local update_out
    update_out=$($WV update "$id" --status=active 2>&1 || true)
    assert_contains "$update_out" "cannot reopen a done node with update" "reopen: update --status=active rejects done node"

    local status_after_update
    status_after_update=$(sqlite3 "$WV_DB" "SELECT status FROM nodes WHERE id='$id';" 2>/dev/null)
    assert_equals "done" "$status_after_update" "reopen: rejected update leaves node done"

    local work_out
    work_out=$($WV work "$id" 2>&1 || true)
    assert_contains "$work_out" "use 'wv work $id --reopen'" "reopen: plain work rejects done node"

    local log_file="$TEST_DIR/reopen-events.jsonl"
    local config_dir="$TEST_DIR/config"
    mkdir -p "$config_dir"
    printf 'WV_CALL_LOG="%s"\n' "$log_file" > "$config_dir/config.env"
    WV_CONFIG_DIR="$config_dir" $WV work "$id" --reopen >/dev/null 2>&1

    local status_after_reopen
    status_after_reopen=$(sqlite3 "$WV_DB" "SELECT status FROM nodes WHERE id='$id';" 2>/dev/null)
    assert_equals "active" "$status_after_reopen" "reopen: work --reopen moves node active"

    local reopened_at
    reopened_at=$(sqlite3 "$WV_DB" "SELECT json_extract(metadata, '$.reopened_at') FROM nodes WHERE id='$id';" 2>/dev/null)
    assert_contains "$reopened_at" "T" "reopen: work --reopen records reopen metadata"

    local log_out
    log_out=$(cat "$log_file" 2>/dev/null || true)
    assert_contains "$log_out" '"cmd":"wv work"' "reopen: telemetry records explicit work command"
    assert_contains "$log_out" '"event":"reopen_done_node"' "reopen: telemetry records Pattern E event"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: Learning quality scoring
# ═══════════════════════════════════════════════════════════════════════════

test_learning_hygiene() {
    echo ""
    echo "=== Learning Hygiene Scoring ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    # No learning — no score
    local id1
    id1=$($WV add "Simple task" 2>/dev/null | tail -1)
    $WV "done" "$id1" >/dev/null 2>&1
    local score1
    score1=$($WV show "$id1" --json 2>&1 | jq -r '.metadata | fromjson | .learning_hygiene // "null"' 2>/dev/null)
    assert_equals "null" "$score1" "quality: no learning = no score"

    # Short learning (>20 chars, no prefix, no code ref) = 1 point
    local id2
    id2=$($WV add "Task with short learning" 2>/dev/null | tail -1)
    $WV "done" "$id2" --learning="always check the edge cases first" >/dev/null 2>&1
    local score2
    score2=$($WV show "$id2" --json 2>&1 | jq -r '.metadata | fromjson | .learning_hygiene' 2>/dev/null)
    assert_equals "1" "$score2" "quality: length >20 chars = 1 point"

    # Categorized prefix (pattern:) = +2, plus length >20 = +1 = 3
    local id3
    id3=$($WV add "Task with pattern learning" 2>/dev/null | tail -1)
    $WV "done" "$id3" --learning="pattern: Use recursive CTE for tree traversal in SQLite" >/dev/null 2>&1
    local score3
    score3=$($WV show "$id3" --json 2>&1 | jq -r '.metadata | fromjson | .learning_hygiene' 2>/dev/null)
    assert_equals "3" "$score3" "quality: length + categorized prefix = 3"

    # All bonuses: prefix + length + code reference = 4
    local id4
    id4=$($WV add "Task with full quality" 2>/dev/null | tail -1)
    $WV "done" "$id4" --learning="pattern: Use validate_status() from wv-validate.sh for enum checking" >/dev/null 2>&1
    local score4
    score4=$($WV show "$id4" --json 2>&1 | jq -r '.metadata | fromjson | .learning_hygiene' 2>/dev/null)
    assert_equals "4" "$score4" "quality: length + prefix + code ref = 4"

    # Pitfall prefix also scores +2
    local id5
    id5=$($WV add "Task with pitfall" 2>/dev/null | tail -1)
    $WV "done" "$id5" --learning="pitfall: Never use echo with arrays, causes word splitting" >/dev/null 2>&1
    local score5
    score5=$($WV show "$id5" --json 2>&1 | jq -r '.metadata | fromjson | .learning_hygiene' 2>/dev/null)
    assert_equals "3" "$score5" "quality: pitfall prefix scores same as pattern"

    # Bench H4: inline learning with a file path reference scores 4 (wv-51b9ca)
    local id_h4
    id_h4=$($WV add "Task with file-ref learning" 2>/dev/null | tail -1)
    $WV "done" "$id_h4" --learning="pattern: Use scripts/cmd/wv-cmd-core.sh for all core logic" \
        --skip-verification >/dev/null 2>&1
    local score_h4
    score_h4=$($WV show "$id_h4" --json 2>&1 | jq -r '.metadata | fromjson | .learning_hygiene' 2>/dev/null)
    assert_equals "4" "$score_h4" "quality(H4): file-path ref in learning yields hygiene 4"

    # Bench B1: --learning-file with newline-form (decision/pattern/pitfall on separate lines)
    # parses all three fields and scores hygiene 4 due to file ref (wv-2f0a81)
    local lf_b1
    lf_b1=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
    printf 'pattern: walk implements edges via scripts/cmd/wv-cmd-graph.sh\npitfall: never skip edge validation\n' > "$lf_b1"
    local id_b1
    id_b1=$($WV add "Task with newline-form learning-file" 2>/dev/null | tail -1)
    $WV "done" "$id_b1" --learning-file="$lf_b1" --skip-verification >/dev/null 2>&1
    rm -f "$lf_b1"
    local b1_meta score_b1 b1_pattern b1_pitfall
    b1_meta=$($WV show "$id_b1" --json 2>&1 | jq -r '.metadata | fromjson' 2>/dev/null)
    score_b1=$(echo "$b1_meta" | jq -r '.learning_hygiene' 2>/dev/null)
    b1_pattern=$(echo "$b1_meta" | jq -r '.pattern // empty' 2>/dev/null)
    b1_pitfall=$(echo "$b1_meta" | jq -r '.pitfall // empty' 2>/dev/null)
    assert_contains "$b1_pattern" "walk implements edges" "quality(B1): newline-form pattern field parsed from --learning-file"
    assert_contains "$b1_pitfall" "never skip edge validation" "quality(B1): newline-form pitfall field parsed from --learning-file"
    assert_equals "4" "$score_b1" "quality(B1): newline-form learning-file with file ref scores hygiene 4"

    # --min-quality filter works
    local filtered
    filtered=$($WV learnings --min-quality=3 --json 2>&1)
    local filtered_count
    filtered_count=$(echo "$filtered" | jq 'length' 2>/dev/null)
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ "$filtered_count" -ge 2 ]; then
        echo -e "${GREEN}✓${NC} quality: --min-quality=3 filters correctly ($filtered_count results)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} quality: --min-quality=3 should return ≥2 (got $filtered_count)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: wv health --history
# ═══════════════════════════════════════════════════════════════════════════

test_health_history() {
    echo ""
    echo "=== Health History ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    # No history yet
    local no_hist
    no_hist=$($WV health --history 2>&1)
    assert_contains "$no_hist" "No health history" "history: no log yet message"

    # Run health to generate log entries
    $WV health >/dev/null 2>&1
    $WV health >/dev/null 2>&1
    $WV health >/dev/null 2>&1

    # Log file has 3 entries
    local log_file="$TEST_DIR/.weave/health.log"
    local line_count
    line_count=$(( $(wc -l < "$log_file" 2>/dev/null || echo 0) ))  # BSD wc pads (wv-2dbe9e)
    assert_equals "3" "$line_count" "history: 3 health calls = 3 log entries"

    # TSV format: timestamp\tscore\tnodes\tedges\torphans\tghosts
    local first_line
    first_line=$(head -1 "$log_file")
    local field_count
    field_count=$(echo "$first_line" | awk -F'\t' '{print NF}')
    assert_equals "6" "$field_count" "history: TSV has 6 fields"

    # --history shows entries
    local hist_out
    hist_out=$($WV health --history 2>&1)
    assert_contains "$hist_out" "Health History" "history: shows header"
    assert_contains "$hist_out" "Score" "history: shows column headers"

    # --history=2 limits output
    local hist_limited
    hist_limited=$($WV health --history=2 2>&1)
    assert_contains "$hist_limited" "last 2 of 3" "history: shows correct limit info"

    # --history --json
    local hist_json
    hist_json=$($WV health --history --json 2>&1)
    local json_count
    json_count=$(echo "$hist_json" | jq 'length' 2>/dev/null)
    assert_equals "3" "$json_count" "history --json: returns all 3 entries"

    # JSON has correct fields
    local has_fields
    has_fields=$(echo "$hist_json" | jq '[.[0] | has("timestamp", "score", "nodes", "edges", "orphans", "ghost_edges")] | all' 2>/dev/null)
    assert_equals "true" "$has_fields" "history --json: has all expected fields"

    # Score is a number
    local score_type
    score_type=$(echo "$hist_json" | jq '.[0].score | type' 2>/dev/null)
    assert_equals '"number"' "$score_type" "history --json: score is number"

    # Default limit is 10
    # Generate more entries
    for i in $(seq 1 12); do
        $WV health >/dev/null 2>&1
    done
    local default_hist
    default_hist=$($WV health --history --json 2>&1)
    local default_count
    default_count=$(echo "$default_hist" | jq 'length' 2>/dev/null)
    assert_equals "10" "$default_count" "history: default limit is 10"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: wv session-summary
# ═══════════════════════════════════════════════════════════════════════════

test_session_summary() {
    echo ""
    echo "=== Session Summary ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    # No snapshot yet
    local no_snap
    no_snap=$($WV session-summary 2>&1)
    assert_contains "$no_snap" "No session snapshot" "session-summary: no snapshot message"

    # Create snapshot by calling _save_session_snapshot via load
    # We simulate this by creating the snapshot file directly
    local snapshot="$WV_HOT_ZONE/.session_snapshot"
    local now_ts
    now_ts=$(date -u +%s)
    # Snapshot: 0 total, 0 done, 0 learnings
    printf '%s\t%s\t%s\t%s\n' "$now_ts" "0" "0" "0" > "$snapshot"

    # Create and complete a node with learning
    local id1
    id1=$($WV add "Test task" 2>/dev/null | tail -1)
    $WV "done" "$id1" --learning="pattern: test pattern" >/dev/null 2>&1

    # Summary shows deltas
    local summary
    summary=$($WV session-summary 2>&1)
    assert_contains "$summary" "+1" "session-summary: shows +1 created"
    assert_contains "$summary" "1 completed" "session-summary: shows 1 completed"
    assert_contains "$summary" "1 captured" "session-summary: shows 1 learning"

    # JSON output
    local json_out
    json_out=$($WV session-summary --json 2>&1)
    assert_json_field "$json_out" ".nodes_created" "1" "session-summary --json: nodes_created=1"
    assert_json_field "$json_out" ".nodes_completed" "1" "session-summary --json: nodes_completed=1"
    assert_json_field "$json_out" ".learnings_captured" "1" "session-summary --json: learnings=1"

    # Duration field exists
    local has_duration
    has_duration=$(echo "$json_out" | jq 'has("duration")' 2>/dev/null)
    assert_equals "true" "$has_duration" "session-summary --json: has duration field"

    # Elapsed seconds is a number
    local elapsed_type
    elapsed_type=$(echo "$json_out" | jq '.elapsed_seconds | type' 2>/dev/null)
    assert_equals '"number"' "$elapsed_type" "session-summary --json: elapsed_seconds is number"

    # Multiple operations
    local id2 id3
    id2=$($WV add "Task 2" 2>/dev/null | tail -1)
    id3=$($WV add "Task 3" 2>/dev/null | tail -1)
    $WV "done" "$id2" >/dev/null 2>&1

    json_out=$($WV session-summary --json 2>&1)
    assert_json_field "$json_out" ".nodes_created" "3" "session-summary: 3 total created"
    assert_json_field "$json_out" ".nodes_completed" "2" "session-summary: 2 total completed"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: wv session-summary hygiene score (C1)
# ═══════════════════════════════════════════════════════════════════════════

test_session_summary_hygiene() {
    echo ""
    echo "=== Session Summary Hygiene Score (C1) ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    # Snapshot at session start (zero baseline).
    local snapshot="$WV_HOT_ZONE/.session_snapshot"
    local now_ts
    now_ts=$(date -u +%s)
    printf '%s\t%s\t%s\t%s\n' "$((now_ts - 60))" "0" "0" "0" > "$snapshot"

    # --- Component 1: edit discipline (no edit data → defaults to 25) ---
    local json_out
    json_out=$($WV session-summary --json 2>&1)
    assert_json_field "$json_out" ".hygiene.edit_discipline" "25" "edit defaults to 25 when no edits recorded"

    # Seed edit counter: 4 of 5 edits had active node = 80% = 20pts.
    echo '{"total":5,"with_active":4}' > "$WV_HOT_ZONE/session-edits.json"
    json_out=$($WV session-summary --json 2>&1)
    assert_json_field "$json_out" ".hygiene.edit_discipline" "20" "edit_discipline = 25 * 4/5 = 20"
    assert_json_field "$json_out" ".hygiene.edits_total" "5" "edits_total surfaces in JSON"

    # 0% with active → 0 pts.
    echo '{"total":3,"with_active":0}' > "$WV_HOT_ZONE/session-edits.json"
    json_out=$($WV session-summary --json 2>&1)
    assert_json_field "$json_out" ".hygiene.edit_discipline" "0" "edit_discipline = 0 when no edits had active node"

    # --- Component 2: criteria discipline ---
    # Create 2 nodes: one with done_criteria, one without.
    rm -f "$WV_HOT_ZONE/session-edits.json"
    local id1 id2
    id1=$($WV add "with criteria" --criteria="must do X" 2>/dev/null | tail -1)
    id2=$($WV add "without criteria" 2>/dev/null | tail -1)
    json_out=$($WV session-summary --json 2>&1)
    assert_json_field "$json_out" ".hygiene.criteria_discipline" "12" "criteria_discipline = 25 * 1/2 = 12 (truncated)"

    # --- Component 3: learning discipline ---
    # Close one with structured learning, one without.
    $WV "done" "$id1" --learning="decision: do X | pattern: pattern" >/dev/null 2>&1
    $WV "done" "$id2" >/dev/null 2>&1
    json_out=$($WV session-summary --json 2>&1)
    assert_json_field "$json_out" ".hygiene.learning_discipline" "12" "learning_discipline = 25 * 1/2 = 12"

    # --- Component 4: call discipline ---
    # Below threshold = full 25 pts.
    echo '{"calls":15,"bytes":0,"advised":false}' > "$WV_HOT_ZONE/session-budget.json"
    json_out=$($WV session-summary --json 2>&1)
    assert_json_field "$json_out" ".hygiene.call_discipline" "25" "call_discipline = 25 below threshold"

    # 5 over threshold (default 20) → 25 - 5 = 20.
    echo '{"calls":25,"bytes":0,"advised":false}' > "$WV_HOT_ZONE/session-budget.json"
    json_out=$($WV session-summary --json 2>&1)
    assert_json_field "$json_out" ".hygiene.call_discipline" "20" "call_discipline drops 1pt per call past threshold"

    # Floors at 0 for runaway calls.
    echo '{"calls":100,"bytes":0,"advised":false}' > "$WV_HOT_ZONE/session-budget.json"
    json_out=$($WV session-summary --json 2>&1)
    assert_json_field "$json_out" ".hygiene.call_discipline" "0" "call_discipline floors at 0"

    # --- Total score sums components ---
    rm -f "$WV_HOT_ZONE/session-budget.json" "$WV_HOT_ZONE/session-edits.json"
    json_out=$($WV session-summary --json 2>&1)
    local total
    total=$(echo "$json_out" | jq -r '.hygiene.score')
    local edit_v crit_v learn_v call_v
    edit_v=$(echo "$json_out" | jq -r '.hygiene.edit_discipline')
    crit_v=$(echo "$json_out" | jq -r '.hygiene.criteria_discipline')
    learn_v=$(echo "$json_out" | jq -r '.hygiene.learning_discipline')
    call_v=$(echo "$json_out" | jq -r '.hygiene.call_discipline')
    local expected=$((edit_v + crit_v + learn_v + call_v))
    assert_equals "$expected" "$total" "hygiene.score = sum of four components"

    # --- Trend storage: history node grows on each call, capped at 20 ---
    local hist_count
    hist_count=$(sqlite3 "$WV_DB" "SELECT json_array_length(json_extract(metadata, '\$.history')) FROM nodes WHERE json_extract(metadata, '\$.type') = 'session_history';" 2>/dev/null)
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ -n "$hist_count" ] && [ "$hist_count" -gt 0 ]; then
        echo -e "${GREEN}✓${NC} hygiene history node persists (entries: $hist_count)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} hygiene history node should exist after session-summary calls"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # Text output renders the score line.
    local text_out
    text_out=$($WV session-summary 2>&1)
    assert_contains "$text_out" "Hygiene:" "text output includes Hygiene line"
    assert_contains "$text_out" "/100" "text output shows score over 100"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: wv learnings --dedup
# ═══════════════════════════════════════════════════════════════════════════

test_learnings_dedup() {
    echo ""
    echo "=== Learning Deduplication ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    # Empty — no learnings
    local empty_out
    empty_out=$($WV learnings --dedup 2>&1)
    assert_contains "$empty_out" "No learnings" "dedup: empty DB message"

    # Create identical learnings
    local id1 id2
    id1=$($WV add "Task A" 2>/dev/null | tail -1)
    $WV "done" "$id1" --learning="pattern: Always use recursive CTE for tree traversal in SQLite databases" >/dev/null 2>&1
    id2=$($WV add "Task B" 2>/dev/null | tail -1)
    $WV "done" "$id2" --learning="pattern: Always use recursive CTE for tree traversal in SQLite databases" >/dev/null 2>&1

    # Should detect duplicates
    local dedup_out
    dedup_out=$($WV learnings --dedup 2>&1)
    assert_contains "$dedup_out" "$id1" "dedup: shows first duplicate ID"
    assert_contains "$dedup_out" "$id2" "dedup: shows second duplicate ID"
    assert_contains "$dedup_out" "100%" "dedup: identical learnings = 100%"

    # JSON output
    local dedup_json
    dedup_json=$($WV learnings --dedup --json 2>&1)
    local pair_count
    pair_count=$(echo "$dedup_json" | jq 'length' 2>/dev/null)
    assert_equals "1" "$pair_count" "dedup --json: 1 duplicate pair"

    local sim
    sim=$(echo "$dedup_json" | jq '.[0].similarity' 2>/dev/null)
    assert_equals "100" "$sim" "dedup --json: similarity = 100"

    # Dissimilar learnings — should NOT be flagged
    local id3
    id3=$($WV add "Task C" 2>/dev/null | tail -1)
    $WV "done" "$id3" --learning="pitfall: Never use global variables for configuration management in large applications" >/dev/null 2>&1

    dedup_json=$($WV learnings --dedup --json 2>&1)
    pair_count=$(echo "$dedup_json" | jq 'length' 2>/dev/null)
    assert_equals "1" "$pair_count" "dedup: dissimilar learning not flagged (still 1 pair)"

    # Case insensitive
    local id4
    id4=$($WV add "Task D" 2>/dev/null | tail -1)
    $WV "done" "$id4" --learning="PATTERN: ALWAYS USE RECURSIVE CTE FOR TREE TRAVERSAL IN SQLITE DATABASES" >/dev/null 2>&1

    dedup_json=$($WV learnings --dedup --json 2>&1)
    pair_count=$(echo "$dedup_json" | jq 'length' 2>/dev/null)
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ "$pair_count" -ge 3 ]; then
        echo -e "${GREEN}✓${NC} dedup: case insensitive matching ($pair_count pairs)"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "${RED}✗${NC} dedup: case insensitive matching (expected ≥3 pairs, got $pair_count)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi

    # No duplicates scenario
    setup_test_env
    $WV init >/dev/null 2>&1
    local id5
    id5=$($WV add "Unique A" 2>/dev/null | tail -1)
    $WV "done" "$id5" --learning="decision: Chose PostgreSQL for relational data storage needs" >/dev/null 2>&1
    local id6
    id6=$($WV add "Unique B" 2>/dev/null | tail -1)
    $WV "done" "$id6" --learning="pitfall: Always sanitize user input before database queries" >/dev/null 2>&1

    local no_dup_out
    no_dup_out=$($WV learnings --dedup 2>&1)
    assert_contains "$no_dup_out" "No duplicate" "dedup: no duplicates found message"

    # JSON empty array when no dupes
    local no_dup_json
    no_dup_json=$($WV learnings --dedup --json 2>&1)
    assert_equals "[]" "$no_dup_json" "dedup --json: empty array when no duplicates"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: _resolve_first_id dispatch
# ═══════════════════════════════════════════════════════════════════════════

test_resolve_first_id() {
    echo ""
    echo "=== _resolve_first_id ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    # Flags pass through correctly with alias resolution
    local id1
    id1=$($WV add "Learning test node" --alias=learn-test 2>/dev/null | tail -1)
    $WV "done" learn-test --learning="pattern: always test your code thoroughly" >/dev/null 2>&1

    # Verify the learning was captured — "pattern: ..." is parsed into the .pattern field
    local learning
    learning=$($WV show "$id1" --json 2>&1 | jq -r '.metadata | fromjson | .pattern' 2>/dev/null)
    assert_equals "always test your code thoroughly" "$learning" "resolve: --learning flag preserved through alias resolution"

    # Alias with flags after
    local id2
    id2=$($WV add "Flag test" --alias=flagtest 2>/dev/null | tail -1)
    local show_json
    show_json=$($WV show flagtest --json 2>&1)
    assert_contains "$show_json" "Flag test" "resolve: alias with --json flag works"

    # wv-xxxxxx ID bypasses alias resolution
    local id3
    id3=$($WV add "Direct ID test" 2>/dev/null | tail -1)
    local show_direct
    show_direct=$($WV show "$id3" 2>&1)
    assert_contains "$show_direct" "Direct ID test" "resolve: wv-xxxxxx ID works directly"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: Weave-ID trailers in auto-checkpoint commits
# ═══════════════════════════════════════════════════════════════════════════

test_checkpoint_trailers() {
    echo ""
    echo "--- Checkpoint Trailers ---"
    # wv-config.sh derives WV_DB_CUSTOM="${WV_DB:+1}", and auto_sync skips the
    # git auto-checkpoint entirely whenever WV_DB_CUSTOM is set -- exactly
    # what this file's top-scope `export WV_DB="$TEST_DIR/brain.db"` does, for
    # every OTHER test's direct sqlite3 verification. This test never queries
    # $WV_DB itself (only $WV commands and git log), so unset it just here:
    # wv's own default DB resolution inside WV_HOT_ZONE is all it needs, and
    # this lets auto_sync's checkpoint actually run instead of being silently
    # skipped (found while diagnosing the round-5 resource-contention flake:
    # a retry fix for a real transient-fork issue in setup_test_env exposed
    # that this test could never have passed, contention or not, because of
    # this WV_DB_CUSTOM interaction -- the original "0/0" failure mode always
    # masked it before any assertion here ran).
    local _saved_wv_db="${WV_DB:-}"
    unset WV_DB
    setup_test_env

    # Need an initial commit so git log works
    # Disable GPG signing (global gpgsign=true fails in CI/SSH)
    _retry_or_die git config commit.gpgsign false
    _retry_or_die git commit --allow-empty -m "init" --no-verify -q

    # Disable throttle for all checkpoint tests
    export WV_CHECKPOINT_INTERVAL=0

    # Create an active node via wv work (sets primary) and trigger checkpoint
    local id1
    id1=$($WV add "Active work item" 2>/dev/null | tail -1)
    $WV work "$id1" >/dev/null 2>&1
    rm -f "$WV_HOT_ZONE/.last_checkpoint"
    $WV sync >/dev/null 2>&1

    # Check latest commit for Weave-ID trailer
    local commit_msg
    commit_msg=$(git log -1 --format='%B' 2>/dev/null)
    assert_contains "$commit_msg" "Weave-ID: $id1" "checkpoint: includes primary node trailer"
    assert_contains "$commit_msg" "auto-checkpoint" "checkpoint: has auto-checkpoint prefix"

    # Create second node (todo), claim it as primary — each wv work/add changes state.sql
    local id2
    id2=$($WV add "Second active item" 2>/dev/null | tail -1)
    $WV work "$id2" >/dev/null 2>&1
    rm -f "$WV_HOT_ZONE/.last_checkpoint"
    $WV sync >/dev/null 2>&1

    commit_msg=$(git log -1 --format='%B' 2>/dev/null)
    assert_contains "$commit_msg" "Weave-ID: $id2" "checkpoint: switched primary shows in trailer"

    # Complete primary — falls back to remaining active (id1)
    $WV "done" "$id2" >/dev/null 2>&1
    rm -f "$WV_HOT_ZONE/.last_checkpoint"
    $WV sync >/dev/null 2>&1

    commit_msg=$(git log -1 --format='%B' 2>/dev/null)
    assert_not_contains "$commit_msg" "Weave-ID: $id2" "checkpoint: completed node removed from trailers"
    assert_contains "$commit_msg" "Weave-ID: $id1" "checkpoint: remaining active node falls back as trailer"

    # No active nodes — no trailers
    $WV "done" "$id1" >/dev/null 2>&1
    $WV add "Just a todo" >/dev/null 2>&1  # status=todo, not active
    rm -f "$WV_HOT_ZONE/.last_checkpoint"
    $WV sync >/dev/null 2>&1

    commit_msg=$(git log -1 --format='%B' 2>/dev/null)
    assert_not_contains "$commit_msg" "Weave-ID:" "checkpoint: no trailers when no active nodes"

    # Verify consecutive checkpoints amend (collapse) rather than creating N commits.
    # After 3 syncs, commit count should still be 2 (init + one weave commit).
    local id3
    id3=$($WV add "Collapse test" 2>/dev/null | tail -1)
    $WV work "$id3" >/dev/null 2>&1
    rm -f "$WV_HOT_ZONE/.last_checkpoint"
    $WV sync >/dev/null 2>&1  # creates new weave commit (C1) — HEAD was init/done
    rm -f "$WV_HOT_ZONE/.last_checkpoint"
    $WV sync >/dev/null 2>&1  # should amend C1 (last commit is weave-only)
    rm -f "$WV_HOT_ZONE/.last_checkpoint"
    $WV sync >/dev/null 2>&1  # should amend again
    local commit_count
    commit_count=$(git log --oneline | wc -l | tr -d ' ')
    assert_equals "2" "$commit_count" "checkpoint: consecutive checkpoints collapse to single commit"

    unset WV_CHECKPOINT_INTERVAL
    [ -n "$_saved_wv_db" ] && export WV_DB="$_saved_wv_db"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: wv learnings surfaces supersession (wv-18b8f5)
# ═══════════════════════════════════════════════════════════════════════════

test_learnings_supersession_marker() {
    echo ""
    echo "=== Learnings Supersession Marker ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    local loser winner
    loser=$($WV add "stale claim" --standalone --force 2>/dev/null | tail -1)
    $WV update "$loser" --metadata='{"decision":"OLD claim that later turned out wrong"}' >/dev/null 2>&1
    winner=$($WV add "corrected claim" --standalone --force 2>/dev/null | tail -1)
    $WV link "$loser" "$winner" --type=contradicts >/dev/null 2>&1
    $WV resolve "$loser" "$winner" --winner="$winner" --rationale="found the real cause" >/dev/null 2>&1

    # Default text output (the more commonly hit path -- not just --show-graph)
    local text_out
    text_out=$($WV learnings --node="$loser" 2>&1)
    assert_contains "$text_out" "SUPERSEDED by $winner" "learnings (text): marks a superseded node"
    assert_contains "$text_out" "OLD claim" "learnings (text): retracted text still printed verbatim, not deleted"

    # --show-graph also carries the marker, plus the resolve rationale
    local graph_out
    graph_out=$($WV learnings --node="$loser" --show-graph 2>&1)
    assert_contains "$graph_out" "SUPERSEDED by $winner" "learnings --show-graph: marks a superseded node"
    assert_contains "$graph_out" "found the real cause" "learnings --show-graph: surfaces the resolve rationale"

    # The winner's own learning is unaffected
    local winner_out
    winner_out=$($WV learnings --node="$winner" 2>&1)
    assert_not_contains "$winner_out" "SUPERSEDED" "learnings: the winning node itself carries no marker"
}

# ═══════════════════════════════════════════════════════════════════════════
# Test: wv done --learning= warns on an undelimited category marker (wv-18b8f5)
# ═══════════════════════════════════════════════════════════════════════════

test_learning_undelimited_marker_warning() {
    echo ""
    echo "=== Undelimited Learning Marker Warning ==="

    setup_test_env
    $WV init >/dev/null 2>&1

    # Continuous prose with two embedded markers and no '|' -- the exact
    # shape that silently collapsed into .decision alone (wv-90c332's own
    # reproduction in the external audit).
    local id1 out1
    id1=$($WV add "undelimited test" --standalone --force 2>/dev/null | tail -1)
    $WV work "$id1" >/dev/null 2>&1
    out1=$($WV "done" "$id1" --skip-verification \
        --learning="Decision: some prose here. pattern: more prose with no pipe. pitfall: even more" 2>&1)
    assert_contains "$out1" "no '|' between them" "done --learning: warns on undelimited multi-marker prose"
    assert_contains "$out1" "wv update" "done --learning: names the fix-up command"
    local meta1
    meta1=$($WV show "$id1" --json 2>&1 | jq -r '.metadata | fromjson')
    assert_contains "$(echo "$meta1" | jq -r '.pattern // "MISSING"')" "MISSING" "done --learning: confirms .pattern really did NOT get split out"

    # Properly '|'-delimited multi-marker learning -- must stay silent
    local id2 out2
    id2=$($WV add "delimited test" --standalone --force 2>/dev/null | tail -1)
    $WV work "$id2" >/dev/null 2>&1
    out2=$($WV "done" "$id2" --skip-verification \
        --learning="decision: x | pattern: y | pitfall: z" 2>&1)
    assert_not_contains "$out2" "no '|' between them" "done --learning: silent when markers are properly '|'-delimited"

    # Single marker, no pipe needed -- must stay silent
    local id3 out3
    id3=$($WV add "single marker test" --standalone --force 2>/dev/null | tail -1)
    $WV work "$id3" >/dev/null 2>&1
    out3=$($WV "done" "$id3" --skip-verification --learning="decision: just one thing" 2>&1)
    assert_not_contains "$out3" "no '|' between them" "done --learning: silent for a single marker with nothing to split"
}

# ═══════════════════════════════════════════════════════════════════════════
# Run all tests
# ═══════════════════════════════════════════════════════════════════════════

main() {
    echo "Sprint 3+4: System Tests"
    echo "════════════════════════════════════"

    test_tree
    test_plan
    test_plan_edges
    test_aliases
    test_duplicate_task_guards
    test_explicit_reopen
    test_learning_hygiene
    test_health_history
    test_session_summary
    test_session_summary_hygiene
    test_learnings_dedup
    test_learnings_supersession_marker
    test_learning_undelimited_marker_warning
    test_resolve_first_id
    test_checkpoint_trailers

    echo ""
    echo "════════════════════════════════════"
    echo -e "Results: ${TESTS_PASSED}/${TESTS_RUN} passed"

    if [ "$TESTS_FAILED" -gt 0 ]; then
        echo -e "${RED}${TESTS_FAILED} tests FAILED${NC}"
        exit 1
    else
        echo -e "${GREEN}ALL TESTS PASSED${NC}"
        exit 0
    fi
}

main "$@"
