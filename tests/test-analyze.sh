#!/bin/bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# test-analyze.sh — Tests for wv analyze sessions --call-stats
# Weave-ID: wv-ad7df8

set -e
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WV="$REPO_ROOT/scripts/wv"

# Every wv call resolves its hot zone under a private root. Run from the
# repository, wv used, and in a gate's frozen tree created, that tree's zone in
# the LIVE base, which the gate's guard refused (wv-0ee3f4); wv-e200f6 had
# isolated only the graph-repo section below.
SUITE_ZONES=$(mktemp -d /tmp/wv-analyze-zones-XXXXXX)
mkdir -p "$SUITE_ZONES/tmp"
export WV_TEST_MODE=1 WV_TEST_HOT_ZONE_ROOT="$SUITE_ZONES"
# One trap for every temporary this suite makes: each section used to replace
# the trap before it, dropping the earlier files from the cleanup.
cleanup() {
    rm -f "${LOG:-}" "${WLOG:-}" "${TRACELOG:-}" "${USAGELOG:-}" "${SUITELOG:-}"
    rm -rf "$SUITE_ZONES" "${ISOCONF:-}"
}
trap cleanup EXIT

# Counter for tests
TESTS_RUN=0
TESTS_PASSED=0

# Colors
RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-contains assertion}"
    if grep -qF -- "$needle" <<< "$haystack"; then
        echo -e "  ${GREEN}✓${NC} $msg"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "  ${RED}✗${NC} $msg"
        echo "    Expected to contain: '$needle'"
        echo "    Actual: '$haystack'"
    fi
    TESTS_RUN=$((TESTS_RUN + 1))
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local msg="${3:-not contains assertion}"
    if ! grep -qF -- "$needle" <<< "$haystack"; then
        echo -e "  ${GREEN}✓${NC} $msg"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "  ${RED}✗${NC} $msg"
        echo "    Expected NOT to contain: '$needle'"
        echo "    Actual: '$haystack'"
    fi
    TESTS_RUN=$((TESTS_RUN + 1))
}

assert_eq() {
    local expected="$1"
    local actual="$2"
    local msg="${3:-equality assertion}"
    if [ "$expected" = "$actual" ]; then
        echo -e "  ${GREEN}✓${NC} $msg"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "  ${RED}✗${NC} $msg"
        echo "    Expected: '$expected'"
        echo "    Actual:   '$actual'"
    fi
    TESTS_RUN=$((TESTS_RUN + 1))
}

# ═══════════════════════════════════════════════════════════════════════════
# Setup — synthetic call log
# ═══════════════════════════════════════════════════════════════════════════

LOG=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")

# Write 3 synthetic entries: wv show (largest), wv status, wv ready
cat >"$LOG" <<'EOF'
{"ts":1000000000.0,"cmd":"wv show","stdout_bytes":9000,"stderr_bytes":500,"elapsed_ms":80}
{"ts":1000000001.0,"cmd":"wv status","stdout_bytes":100,"stderr_bytes":0,"elapsed_ms":15}
{"ts":1000000002.0,"cmd":"wv ready","stdout_bytes":4500,"stderr_bytes":0,"elapsed_ms":30}
{"ts":1000000003.0,"cmd":"wv show","stdout_bytes":8000,"stderr_bytes":0,"elapsed_ms":75}
EOF

echo ""
echo "═══════════════════════════════════════════════════════════════════════════"
echo "  wv analyze sessions --call-stats"
echo "═══════════════════════════════════════════════════════════════════════════"
echo ""

# ───────────────────────────────────────────────────────────────────────────
# Test 1: basic output contains top command
# ───────────────────────────────────────────────────────────────────────────
output=$($WV analyze sessions --call-stats --log="$LOG" 2>&1)
assert_contains "$output" "wv show" "top command 'wv show' appears in output"

# ───────────────────────────────────────────────────────────────────────────
# Test 2: aggregation — wv show has 2 calls totalling 17500 bytes
# ───────────────────────────────────────────────────────────────────────────
output=$($WV analyze sessions --call-stats --log="$LOG" 2>&1)
assert_contains "$output" "17500" "wv show bytes aggregated correctly (9000+500+8000 = 17500)"

# ───────────────────────────────────────────────────────────────────────────
# Test 3: ordering — wv show before wv ready (17500 > 4500)
# Output may be single-line JSON, so check string position within line
# ───────────────────────────────────────────────────────────────────────────
show_pos=$(echo "$output" | tr ',' '\n' | grep -n '"wv show"' | head -1 | cut -d: -f1)
ready_pos=$(echo "$output" | tr ',' '\n' | grep -n '"wv ready"' | head -1 | cut -d: -f1)
if [ -n "$show_pos" ] && [ -n "$ready_pos" ] && [ "$show_pos" -lt "$ready_pos" ]; then
    echo -e "  ${GREEN}✓${NC} wv show ranked before wv ready"
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo -e "  ${RED}✗${NC} wv show ranked before wv ready"
    echo "    show_pos=$show_pos ready_pos=$ready_pos"
fi
TESTS_RUN=$((TESTS_RUN + 1))

# ───────────────────────────────────────────────────────────────────────────
# Test 4: --top=1 limits output to single entry
# ───────────────────────────────────────────────────────────────────────────
output=$($WV analyze sessions --call-stats --log="$LOG" --top=1 2>&1)
assert_contains "$output" "wv show" "--top=1 includes top entry"
assert_not_contains "$output" "wv status" "--top=1 excludes lower entries"

# ───────────────────────────────────────────────────────────────────────────
# Test 5: missing log produces informative message (not a crash)
# Output varies by mode (JSON in discover/bootstrap, human text otherwise),
# but both paths include "no call log found".
# ───────────────────────────────────────────────────────────────────────────
output=$($WV analyze sessions --call-stats --log=/nonexistent/path.jsonl 2>&1 || true)
assert_contains "$output" "no call log found" "missing log shows informative message"

# ───────────────────────────────────────────────────────────────────────────
# Test 6: WV_CALL_LOG env var picked up as default log path
# ───────────────────────────────────────────────────────────────────────────
output=$(WV_CALL_LOG="$LOG" $WV analyze sessions --call-stats 2>&1)
assert_contains "$output" "wv show" "WV_CALL_LOG env var used as default log"

# ───────────────────────────────────────────────────────────────────────────
# Test 7: --token-hogs still accepted as backwards-compat alias
# ───────────────────────────────────────────────────────────────────────────
output=$($WV analyze sessions --token-hogs --log="$LOG" 2>&1)
assert_contains "$output" "wv show" "--token-hogs alias still works"

# ───────────────────────────────────────────────────────────────────────────
# Test 8: byte-derived estimate is explicitly named, never presented as actual tokens
# ───────────────────────────────────────────────────────────────────────────
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$LOG" 2>&1)
assert_contains "$output" "estimated_output_tokens" "estimated output token field in JSON output"
assert_not_contains "$output" "approx_tokens" "legacy ambiguous token estimate name is absent"
show_estimate=$(printf '%s' "$output" | jq -r '.call_stats[] | select(.cmd == "wv show") | .estimated_output_tokens')
assert_eq "4250" "$show_estimate" "output token estimate derives from stdout bytes only"

# ───────────────────────────────────────────────────────────────────────────
# Checkpoint overlap is exposed through the CLI without changing its report.
# ───────────────────────────────────────────────────────────────────────────
checkpoint_help=$($WV analyze --help 2>&1)
assert_contains "$checkpoint_help" "checkpoints" "analyze help lists checkpoint overlap"
direct_checkpoints=$(python3 "$REPO_ROOT/profiling/checkpoint_overlap.py" \
    --days=1 --log="$LOG" --repo="$REPO_ROOT" --json)
cli_checkpoints=$($WV analyze checkpoints \
    --days=1 --log="$LOG" --repo="$REPO_ROOT" --json)
assert_eq "$(printf '%s' "$direct_checkpoints" | jq -S .)" \
    "$(printf '%s' "$cli_checkpoints" | jq -S .)" \
    "wv analyze checkpoints preserves the script report"

# ═══════════════════════════════════════════════════════════════════════════
# Windowing + sync exclusion (wv-079d76 — era-blind call-stats)
# Fixture: one 30-day-old entry, one fresh entry, one fresh sync entry,
# one entry with no timestamp.
# ═══════════════════════════════════════════════════════════════════════════
WLOG=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
NOW=$(date +%s)
OLD=$((NOW - 30 * 86400))
cat >"$WLOG" <<EOF
{"ts":$OLD.0,"cmd":"wv oldcmd","stdout_bytes":1000,"stderr_bytes":0,"elapsed_ms":5,"source":"shell"}
{"ts":$NOW.0,"cmd":"wv newcmd","stdout_bytes":2000,"stderr_bytes":0,"elapsed_ms":5,"source":"shell"}
{"ts":$NOW.0,"cmd":"wv synccmd","stdout_bytes":99999,"stderr_bytes":0,"elapsed_ms":5,"source":"sync"}
{"cmd":"wv notscmd","stdout_bytes":10,"stderr_bytes":0,"elapsed_ms":5,"source":"shell"}
{"ts":$NOW.0,"cmd":"wv testcmd","stdout_bytes":5000,"stderr_bytes":0,"elapsed_ms":5,"source":"test"}
{"ts":$NOW.0,"cmd":"wv agentcmd","stdout_bytes":3000,"stderr_bytes":0,"elapsed_ms":5,"source":"agent"}
EOF

# Test W1: source=sync excluded by default, exclusion reported
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" 2>&1)
assert_not_contains "$output" "wv synccmd" "sync traffic excluded by default"
assert_contains "$output" '"sync_calls": 1' "excluded sync call count reported"

# Test W2: --include-sync restores sync traffic
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" --include-sync 2>&1)
assert_contains "$output" "wv synccmd" "--include-sync counts sync traffic"

# Test W3: explicit --source=sync is an implicit opt-in
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" --source=sync 2>&1)
assert_contains "$output" "wv synccmd" "--source=sync includes sync traffic"
assert_not_contains "$output" "wv newcmd" "--source=sync excludes other sources"

# Test W4: --since-days=7 drops the 30-day-old entry and the no-ts entry
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" --since-days=7 2>&1)
assert_contains "$output" "wv newcmd" "--since-days keeps in-window entry"
assert_not_contains "$output" "wv oldcmd" "--since-days drops out-of-window entry"
assert_not_contains "$output" "wv notscmd" "--since-days drops entries with no timestamp"
assert_contains "$output" '"no_ts": 1' "no-timestamp exclusion count reported"
assert_contains "$output" '"window"' "window metadata present in JSON"

# Test W5: --since=<epoch> works as an absolute cutoff
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" --since=$((NOW - 86400)) 2>&1)
assert_contains "$output" "wv newcmd" "--since=<epoch> keeps recent entry"
assert_not_contains "$output" "wv oldcmd" "--since=<epoch> drops old entry"

# Test W6: --since=<YYYY-MM-DD> date form accepted
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" --since=2001-01-01 2>&1)
assert_contains "$output" "wv oldcmd" "--since=<date> includes entries after the date"

# Test W7: invalid --since / --since-days rejected with clear error
output=$($WV analyze sessions --call-stats --log="$WLOG" --since=notadate 2>&1 || true)
assert_contains "$output" "invalid --since" "invalid --since value rejected"
output=$($WV analyze sessions --call-stats --log="$WLOG" --since-days=abc 2>&1 || true)
assert_contains "$output" "invalid --since-days" "invalid --since-days value rejected"

# Test W8: --json forces JSON output even outside discover mode
output=$(WV_MODE=execute $WV analyze sessions --call-stats --log="$WLOG" --json 2>&1)
assert_contains "$output" '"call_stats"' "--json forces JSON output in execute mode"

# Test W9: no window + wide span emits lifetime-aggregate note
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" 2>&1)
assert_contains "$output" "lifetime aggregate" "wide unwindowed span carries era advisory note"

# Test W10: human table footer reports sync exclusion
output=$(WV_MODE=execute $WV analyze sessions --call-stats --log="$WLOG" 2>&1)
assert_contains "$output" "sync-internal" "table footer reports sync exclusion"

# Test W11: source=test excluded by default, exclusion reported (wv-67871d)
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" 2>&1)
assert_not_contains "$output" "wv testcmd" "test-suite traffic excluded by default"
assert_contains "$output" '"test_calls": 1' "excluded test call count reported"

# Test W12: --include-test restores suite traffic; --source=test is implicit opt-in
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" --include-test 2>&1)
assert_contains "$output" "wv testcmd" "--include-test counts suite traffic"
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" --source=test 2>&1)
assert_contains "$output" "wv testcmd" "--source=test includes suite traffic"
assert_not_contains "$output" "wv newcmd" "--source=test excludes other sources"

# Test W13: agent-tagged traffic counted normally and filterable
output=$(WV_MODE=discover $WV analyze sessions --call-stats --log="$WLOG" --source=agent 2>&1)
assert_contains "$output" "wv agentcmd" "--source=agent isolates agent traffic"

# Test W14b: hook-common keeps a test run's tag (wv-25903d, as scripts/wv does)
kept=$(WV_CALL_SOURCE="test" bash -c 'source "'"$REPO_ROOT"'/scripts/lib/wv-hook-common.sh" 2>/dev/null; echo "$WV_CALL_SOURCE"')
assert_eq "test" "$kept" "wv-hook-common.sh keeps a test run's tag"

# Test W14: hook-common forces WV_CALL_SOURCE=hook even when session env says agent
hooked=$(WV_CALL_SOURCE=agent bash -c 'source "'"$REPO_ROOT"'/scripts/lib/wv-hook-common.sh" 2>/dev/null; echo "$WV_CALL_SOURCE"')
if [ "$hooked" = "hook" ]; then
    echo -e "  ${GREEN}✓${NC} wv-hook-common.sh overrides inherited agent tag with hook"
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo -e "  ${RED}✗${NC} wv-hook-common.sh overrides inherited agent tag with hook (got: '$hooked')"
fi
TESTS_RUN=$((TESTS_RUN + 1))

echo ""
echo "═══════════════════════════════════════════════════════════════════════════"
echo "  wv analyze sessions --trace-eval"
echo "═══════════════════════════════════════════════════════════════════════════"

TRACELOG=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
USAGELOG=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
cat >"$TRACELOG" <<'EOF'
{"ts":1,"trace_id":"trace-a","call_id":"a1","turn_id":"turn-1","cmd":"wv query","argv":["query","x"],"exit_status":0,"graph_identity_before":{"kind":"sqlite_graph_fingerprint","value":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"graph_identity_after":{"kind":"sqlite_graph_fingerprint","value":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}}
{"ts":2,"trace_id":"trace-a","call_id":"a2","cmd":"wv query","argv":["query","x"],"exit_status":0,"graph_identity_before":{"kind":"sqlite_graph_fingerprint","value":"sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},"graph_identity_after":{"kind":"sqlite_graph_fingerprint","value":"sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}}
{"ts":3,"trace_id":"trace-a","call_id":"a3","cmd":"wv query","argv":["query","x"],"exit_status":0,"graph_identity_before":{"kind":"sqlite_graph_fingerprint","value":"sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"},"graph_identity_after":{"kind":"sqlite_graph_fingerprint","value":"sha256:cccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccccc"}}
{"ts":4,"trace_id":"trace-a","call_id":"a4","cmd":"wv query","argv":["query","x"],"exit_status":0,"graph_identity_after":{"status":"unavailable","reason":"old row"}}
EOF
cat >"$USAGELOG" <<'EOF'
{"format":"weave.provider-usage","version":1,"trace_id":"trace-a","usage_event_id":"usage-1","usage_kind":"incremental","provenance":{"host":"claude-code","adapter":"session-export","adapter_version":"1","provider":"anthropic","model":"claude-test"},"usage":{"input_tokens":12,"output_tokens":3,"cache_read_input_tokens":5,"cache_creation_input_tokens":7,"cost_usd":null}}
{"format":"weave.provider-usage","version":1,"trace_id":"not-in-call-log","usage_event_id":"usage-2","usage_kind":"incremental","provenance":{"host":"codex","adapter":"session-export","adapter_version":"1","provider":"openai","model":"gpt-test"},"usage":{"input_tokens":20,"output_tokens":4}}
EOF
output=$($WV analyze sessions --trace-eval --log="$TRACELOG" --usage-log="$USAGELOG" --json 2>&1)
assert_contains "$output" '"format": "weave.trace-observations"' "trace evaluator emits explicit format"
assert_contains "$output" '"repeated_query_context": 1' "only unchanged-state repeated query is observed"
assert_contains "$output" '"query_context_comparisons_available": 2' "changed identity is comparable but not repeated"
assert_contains "$output" '"query_context_comparisons_unavailable": 1' "missing identity comparison is unavailable"
assert_contains "$output" '"distinct": 1, "missing_turn_calls": 3' "turn unavailability is explicit"
assert_not_contains "$output" 'gate_outcome' "trace output has no gate outcome"
assert_not_contains "$output" '"pass"' "trace output has no pass authority"
assert_not_contains "$output" 'violations' "trace output does not label observations violations"
assert_contains "$output" '"provider": "anthropic"' "matched actual usage retains provider provenance"
assert_contains "$output" '"input_tokens": {"available_events": 1, "unavailable_events": 0, "value": 12}' "actual input usage is joined"
assert_contains "$output" '"unmatched_rows": 1' "unmatched usage remains explicit"

INSTALLED_LIB=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
mkdir -p "$INSTALLED_LIB/profiling"
cp "$REPO_ROOT/profiling/audit_sessions.py" "$INSTALLED_LIB/profiling/audit_sessions.py"
installed_output=$(WV_LIB_DIR="$INSTALLED_LIB" bash -c '
    wv_resolve_mode() { echo execute; }
    source "$1"
    cmd_analyze_sessions --trace-eval --log="$2" --json
' _ "$REPO_ROOT/scripts/cmd/wv-cmd-analyze.sh" "$TRACELOG")
assert_contains "$installed_output" '"format": "weave.trace-observations"' "installed library layout resolves trace evaluator"
if $WV analyze sessions --trace-eval --log="$TRACELOG" --unknown-trace-option >/dev/null 2>&1; then
    echo -e "  ${RED}✗${NC} trace evaluator rejects unknown options"
else
    echo -e "  ${GREEN}✓${NC} trace evaluator rejects unknown options"
    TESTS_PASSED=$((TESTS_PASSED + 1))
fi
TESTS_RUN=$((TESTS_RUN + 1))
rm -rf "$INSTALLED_LIB"

echo ""
echo "═══════════════════════════════════════════════════════════════════════════"
echo "  wv analyze suites (LL3 — durable suite-run history)"
echo "═══════════════════════════════════════════════════════════════════════════"
echo ""

# Synthetic suite history: test-core 3 runs (1 fail, durs 180k/200k/160k),
# test-graph 2 runs (durs 35k/40k). nearest-rank p95 of core = 200000.
SUITELOG=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
cat >"$SUITELOG" <<'EOF'
{"ts":"2026-05-31T10:00:00Z","repo":"r","suite":"tests/test-core.sh","files":"a.sh","exit":0,"duration_ms":180000,"sha":"aaa1"}
{"ts":"2026-05-31T10:05:00Z","repo":"r","suite":"tests/test-core.sh","files":"b.sh","exit":1,"duration_ms":200000,"sha":"aaa2"}
{"ts":"2026-05-31T10:10:00Z","repo":"r","suite":"tests/test-core.sh","files":"c.sh","exit":0,"duration_ms":160000,"sha":"aaa3"}
{"ts":"2026-05-31T09:00:00Z","repo":"r","suite":"tests/test-graph.sh","files":"x.sh","exit":0,"duration_ms":35000,"sha":"bbb1"}
{"ts":"2026-05-31T09:30:00Z","repo":"r","suite":"tests/test-graph.sh","files":"y.sh","exit":0,"duration_ms":40000,"sha":"bbb2"}
EOF

# Test 9: reads the durable history (suite name appears). Fixture uses repo="r";
# use --all so these aggregation tests are not affected by the default repo filter.
output=$(WV_MODE=discover $WV analyze suites --log="$SUITELOG" --all 2>&1)
assert_contains "$output" "tests/test-core.sh" "analyze suites reads the history log"

# Test 10: total_ms aggregated per suite (180000+200000+160000 = 540000)
assert_contains "$output" '"total_ms": 540000' "per-suite total duration aggregated"

# Test 11: avg + p95 reported (avg 180000, p95 nearest-rank = 200000)
assert_contains "$output" '"avg_ms": 180000' "avg duration reported"
assert_contains "$output" '"p95_ms": 200000' "p95 duration (nearest-rank) reported"

# Test 12: pass/fail counts (core: 2 pass, 1 fail)
assert_contains "$output" '"passed": 2' "pass count reported"
assert_contains "$output" '"failed": 1' "fail count reported"

# Test 13: heaviest suite sorted first (core total 540000 > graph 75000)
core_pos=$(echo "$output" | tr ',' '\n' | grep -n 'test-core.sh' | head -1 | cut -d: -f1)
graph_pos=$(echo "$output" | tr ',' '\n' | grep -n 'test-graph.sh' | head -1 | cut -d: -f1)
if [ -n "$core_pos" ] && [ -n "$graph_pos" ] && [ "$core_pos" -lt "$graph_pos" ]; then
    echo -e "  ${GREEN}✓${NC} heaviest suite (test-core) sorted first"
    TESTS_PASSED=$((TESTS_PASSED + 1))
else
    echo -e "  ${RED}✗${NC} heaviest suite sorted first (core_pos=$core_pos graph_pos=$graph_pos)"
fi
TESTS_RUN=$((TESTS_RUN + 1))

# Test 14: text table mode (execute) renders a P95_MS column header
output=$(WV_MODE=execute $WV analyze suites --log="$SUITELOG" --all 2>&1)
assert_contains "$output" "P95_MS" "text mode renders a table with P95_MS column"

# Test 15: --json forces JSON even in execute mode
output=$(WV_MODE=execute $WV analyze suites --log="$SUITELOG" --all --json 2>&1)
assert_contains "$output" '"suites"' "--json forces JSON output in execute mode"

# Test 16: malformed lines are skipped (still 5 valid runs)
echo 'not json {{{' >>"$SUITELOG"
output=$(WV_MODE=discover $WV analyze suites --log="$SUITELOG" --all 2>&1)
assert_contains "$output" '"total_runs": 5' "malformed log lines skipped (5 valid runs survive)"

# Test 17: empty/missing history is graceful (JSON)
output=$(WV_MODE=discover $WV analyze suites --log=/nonexistent/suite_runs.jsonl 2>&1 || true)
assert_contains "$output" "no suite history recorded yet" "missing history shows graceful message"

# Test 18: WV_SUITE_LOG env var used as default log path
output=$(WV_MODE=discover WV_SUITE_LOG="$SUITELOG" $WV analyze suites --all 2>&1)
assert_contains "$output" "tests/test-core.sh" "WV_SUITE_LOG env var used as default log"

# Test 19: --repo=r filters to fixture repo, shows data
output=$(WV_MODE=discover $WV analyze suites --log="$SUITELOG" --repo=r 2>&1)
assert_contains "$output" "tests/test-core.sh" "--repo=r filters to matching repo rows"

# Test 20: --repo=other returns empty (no rows for that repo)
output=$(WV_MODE=execute $WV analyze suites --log="$SUITELOG" --repo=other 2>&1)
assert_contains "$output" "No suite history for repo 'other'" "--repo=other shows no-data message"

# Test 21: JSON output includes repo scope field
output=$(WV_MODE=discover $WV analyze suites --log="$SUITELOG" --repo=r 2>&1)
assert_contains "$output" '"repo": "r"' "JSON output includes repo scope field"

# ═══════════════════════════════════════════════════════════════════════════
# Call instrumentation append safety (wv-ac0f6a — calllog-leak)
# Fresh WV_CONFIG_DIR so config.env cannot override the test's WV_CALL_LOG.
# ═══════════════════════════════════════════════════════════════════════════

# Test 22: unwritable WV_CALL_LOG produces zero stderr noise
ISOCONF=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
stderr_out=$(WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG=/nonexistent-dir/wv_calls.jsonl $WV --version 2>&1 >/dev/null)
assert_not_contains "$stderr_out" "nonexistent-dir" "unwritable WV_CALL_LOG leaks no redirection error"

# Test 23: writable WV_CALL_LOG still records the invocation
WRITELOG="$ISOCONF/calls.jsonl"
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV --version >/dev/null 2>&1
logged=$(cat "$WRITELOG" 2>/dev/null || true)
assert_contains "$logged" '"cmd":"wv --version"' "writable WV_CALL_LOG records invocation"
call_contract_ok=$(printf '%s' "$logged" | jq -r '.exit_status == 0 and (.call_id | length > 0) and .policy_revision.status == "unavailable" and .policy_revision.provenance == "wv_call_log"' 2>/dev/null || true)
assert_contains "$call_contract_ok" "true" "call record exposes exit, call identity, and unavailable policy revision"

# All externally supplied identity characters must remain valid JSONL.
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" WV_CALL_ID=$'call\tid\v' $WV --version >/dev/null 2>&1
control_row=$(tail -1 "$WRITELOG" 2>/dev/null || true)
control_json_ok=$(printf '%s' "$control_row" | jq -r '.call_id == "call\tid\u000b" and .trace_id == .call_id' 2>/dev/null || true)
assert_contains "$control_json_ok" "true" "control characters in correlation IDs are JSON escaped"

# Test 24: short free-text option values are structurally redacted
SHORT_SECRET="short-secret"
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV update wv-abc123 --metadata="{\"token\":\"$SHORT_SECRET\"}" >/dev/null 2>&1 || true
logged=$(tail -1 "$WRITELOG" 2>/dev/null || true)
assert_not_contains "$logged" "$SHORT_SECRET" "short free-text argv value is not logged"
assert_contains "$logged" '"--metadata=<redacted:' "inline free-text option retains only normalized option name"
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV update wv-abc123 --text=é >/dev/null 2>&1 || true
logged=$(tail -1 "$WRITELOG" 2>/dev/null || true)
assert_contains "$logged" '"--text=<redacted:2>"' "redaction marker records UTF-8 byte length"

# Flag-shaped, ID-shaped, split-form, nested-command, and invalid-operation values also fail closed.
: > "$WRITELOG"
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV guide --topic="$SHORT_SECRET" >/dev/null 2>&1 || true
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV config set CONFIG_VALUE --private-value >/dev/null 2>&1 || true
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV update wv-abc123 --text wv-badbad >/dev/null 2>&1 || true
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV update wv-abc123 --metadata "$SHORT_SECRET" >/dev/null 2>&1 || true
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV update wv-abc123 --metadata-file wv-dead >/dev/null 2>&1 || true
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV update wv-abc123 --metadata-file --json >/dev/null 2>&1 || true
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV "$SHORT_SECRET" >/dev/null 2>&1 || true
logged=$(cat "$WRITELOG" 2>/dev/null || true)
assert_not_contains "$logged" "$SHORT_SECRET" "all short secret shapes are absent from argv and cmd"
assert_not_contains "$logged" "--private-value" "flag-shaped config value is redacted"
assert_not_contains "$logged" "wv-badbad" "ID-shaped free text outside an ID position is redacted"
assert_not_contains "$logged" "wv-dead" "ID-shaped split-form option operand is redacted"
assert_not_contains "$logged" '"--metadata-file","--json"' "option-shaped split-form operand is redacted"
assert_contains "$logged" '"argv":["update","wv-abc123","--metadata","<redacted:12>"]' "split-form value redacts while positional node ID remains joinable"

# Canonical IDs remain visible only in declared ID-bearing positions.
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" $WV add "parent probe" --parent=wv-abc123 --force >/dev/null 2>&1 || true
logged=$(tail -1 "$WRITELOG" 2>/dev/null || true)
assert_contains "$logged" '"--parent=wv-abc123"' "inline parent node ID remains joinable"

# Test 25: trace_id defaults to workflow_id and accepts an explicit correlation id
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" WV_WORKFLOW_ID=workflow-123 $WV --version >/dev/null 2>&1
logged=$(tail -1 "$WRITELOG" 2>/dev/null || true)
assert_contains "$logged" '"workflow_id":"workflow-123","trace_id":"workflow-123"' "workflow id supplies default trace correlation"
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" WV_WORKFLOW_ID=workflow-123 WV_TRACE_ID=trace-456 $WV --version >/dev/null 2>&1
logged=$(tail -1 "$WRITELOG" 2>/dev/null || true)
assert_contains "$logged" '"trace_id":"trace-456"' "explicit trace correlation overrides workflow default"
WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" env -u WV_WORKFLOW_ID -u WV_TRACE_ID $WV --version >/dev/null 2>&1
logged=$(tail -1 "$WRITELOG" 2>/dev/null || true)
trace_fallback_ok=$(printf '%s' "$logged" | jq -r '.trace_id == .call_id and (.trace_id | length > 0)' 2>/dev/null || true)
assert_contains "$trace_fallback_ok" "true" "trace correlation falls back to generated call id"

# Test 25b: harness and model identity (wv-e83476). A suite run from an agent
# inherits its markers (wv-50640a), so every case clears them all, then sets one.
NOMARK=(env -u CLAUDECODE -u CLAUDE_CODE_SSE_PORT -u AI_AGENT -u CODEX_THREAD_ID -u CODEX_CI
        -u COPILOT_AGENT -u COPILOT_CLI -u AMP_CURRENT_THREAD_ID -u PI_SESSION_ID -u WV_MODEL)
idrow() { : > "$WRITELOG"; "${NOMARK[@]}" WV_CONFIG_DIR="$ISOCONF" WV_CALL_LOG="$WRITELOG" "$@" "$WV" --version >/dev/null 2>&1
          jq -r '"\(.harness) \(.model)"' "$WRITELOG" 2>/dev/null || true; }
assert_eq "codex test-model-1" "$(idrow CODEX_THREAD_ID=t1 WV_MODEL=test-model-1)" \
    "call row: harness from the resolver, model from WV_MODEL"
assert_eq "claude unknown" "$(idrow AI_AGENT=claude-code_2-1-0_agent)" "call row: an unset WV_MODEL reads unknown, never a default"
assert_eq "codex invalid" "$(idrow CODEX_CI=1 'WV_MODEL=not a model;')" "call row: a malformed WV_MODEL reads invalid"
assert_eq "human unknown" "$(idrow)" "call row: no marker records the resolver's answer as-is (finding wv-d0d57e)"

# Suite and gate rows carry the same two fields from the same function.
ID_REPO="$ISOCONF/id-repo"; mkdir -p "$ID_REPO" "$ISOCONF/id-cfg"
git -C "$ID_REPO" init -q . && git -C "$ID_REPO" config user.email t@t && git -C "$ID_REPO" config user.name t
idw() { (cd "$ID_REPO" && "${NOMARK[@]}" WEAVE_DIR="$ID_REPO/.weave" WV_HOT_ZONE="$ISOCONF/id-hot" WV_CONFIG_DIR="$ISOCONF/id-cfg" \
         WV_SUITE_LOG="$ISOCONF/suite_runs.jsonl" WV_GATE_LOG="$ISOCONF/gate_runs.jsonl" CODEX_THREAD_ID=t1 WV_MODEL=test-model-2 \
         "$WV" "$@") </dev/null; }
idw init >/dev/null 2>&1 || true
idw test-record tests/x.sh --exit=0 --duration=5 >/dev/null 2>&1 || true
idw test-record gate --gate --exit=0 --duration=10 --suites=tests/x.sh >/dev/null 2>&1 || true
assert_eq "codex test-model-2" "$(tail -1 "$ISOCONF/suite_runs.jsonl" 2>/dev/null | jq -r '"\(.harness) \(.model)"' 2>/dev/null || true)" \
    "suite row carries harness and model"
assert_eq "codex test-model-2" "$(tail -1 "$ISOCONF/gate_runs.jsonl" 2>/dev/null | jq -r '"\(.harness) \(.model)"' 2>/dev/null || true)" \
    "gate row carries harness and model"

# A hook observation carries them too, and validates against its closed schema.
OBSLOG="$ISOCONF/observations.jsonl"
"${NOMARK[@]}" CODEX_CI=1 WV_MODEL=test-model-3 WV_HOOK_OBSERVATIONS="$OBSLOG" WV_POLICY_IDENTITY="$(printf 'a%.0s' {1..64})" \
    bash -c "source '$REPO_ROOT/scripts/lib/wv-resolve-runtime.sh' 2>/dev/null; source '$REPO_ROOT/scripts/lib/wv-hook-observe.sh'; _hc_observe edit_source_not_installed_copy deny" 2>/dev/null || true
assert_eq "codex test-model-3" "$(jq -r '"\(.harness) \(.model)"' "$OBSLOG" 2>/dev/null || true)" "hook observation carries harness and model"
obs_valid=$(python3 -I - "$REPO_ROOT" "$OBSLOG" <<'PY' 2>&1
import json, sys
sys.path.insert(0, sys.argv[1] + "/scripts")
from weave_registry import apply_schema
schema = json.load(open(sys.argv[1] + "/contracts/hook-observation-v1.schema.json"))
problems = []
for line in open(sys.argv[2]):
    apply_schema(json.loads(line), schema, schema, "$", problems)
print("valid" if not problems else problems)
PY
)
assert_eq "valid" "$obs_valid" "the observation with harness and model validates against hook-observation-v1"
# One shape, stated twice by necessity: the schema's model pattern and the resolver's must be the same string.
schema_model=$(jq -r '.properties.model.pattern' "$REPO_ROOT/contracts/hook-observation-v1.schema.json")
resolver_model=$(sed -n 's/.*"\$WV_MODEL" =~ \(.*\) \]\]; then.*/\1/p' "$REPO_ROOT/scripts/lib/wv-resolve-runtime.sh")
assert_eq "$schema_model" "$resolver_model" "the schema and wv_telemetry_identity state the same model shape"

# --by runs the unchanged report once per value; a row without the field reads unrecorded.
BYLOG="$ISOCONF/by-calls.jsonl"; now_s=$(date +%s)
{ printf '{"ts":%s,"cmd":"wv list","stdout_bytes":10,"stderr_bytes":0,"elapsed_ms":1,"source":"agent","harness":"claude","model":"m1","exit_status":0}\n' "$now_s"
  printf '{"ts":%s,"cmd":"wv show","stdout_bytes":10,"stderr_bytes":0,"elapsed_ms":1,"source":"agent","harness":"codex","model":"m1","exit_status":0}\n' "$now_s"
  printf '\0\0{"ts":%s,"cmd":"wv load","stdout_bytes":1,"stderr_bytes":0,"elapsed_ms":1,"source":"shell","exit_status":0}\n' "$now_s"
  printf '{"ts":%s,"cmd":"wv load","stdout_bytes":1,"stderr_bytes":0,"elapsed_ms":1,"source":"shell","exit_status":0}\n' "$now_s"; } > "$BYLOG"
by_out=$(WV_CONFIG_DIR="$ISOCONF" $WV analyze sessions --call-stats --log="$BYLOG" --by=harness --json 2>/dev/null || true)
assert_eq "claude:wv list codex:wv show unrecorded:wv load" \
    "$(printf '%s' "$by_out" | jq -r '[.strata[] | "\(.value):\([.report.call_stats[].cmd] | join(","))"] | join(" ")' 2>/dev/null || true)" \
    "--by=harness: one report per harness, a corrupt line skipped, an old row unrecorded"
assert_eq "m1:2 unrecorded:1" \
    "$(WV_CONFIG_DIR="$ISOCONF" $WV analyze sessions --call-stats --log="$BYLOG" --by=model --json 2>/dev/null | jq -r '[.strata[] | "\(.value):\(.rows)"] | join(" ")' 2>/dev/null || true)" \
    "--by=model counts each value's rows"
by_rc=0; WV_CONFIG_DIR="$ISOCONF" $WV analyze sessions --call-stats --log="$BYLOG" --by=repo >/dev/null 2>&1 || by_rc=$?
assert_eq "1" "$by_rc" "--by refuses a field other than harness or model"
assert_eq "codex" "$(WV_CONFIG_DIR="$ISOCONF" $WV analyze suites --all --log="$ISOCONF/suite_runs.jsonl" --by=harness --json 2>/dev/null | jq -r '[.strata[].value] | join(" ")' 2>/dev/null || true)" \
    "--by works on the suites report"
assert_eq "codex" "$(WV_CONFIG_DIR="$ISOCONF" $WV analyze gates --all --log="$ISOCONF/suite_runs.jsonl" --gate-log="$ISOCONF/gate_runs.jsonl" --by=harness --json 2>/dev/null | jq -r '[.strata[].value] | join(" ")' 2>/dev/null || true)" \
    "--by works on the gates report"

# Test 26: graph fingerprints compare across wrapper connections and detect mutation
GRAPH_REPO="$ISOCONF/graph-repo"
GRAPH_CONFIG="$ISOCONF/graph-config"
GRAPH_LOG="$ISOCONF/graph-calls.jsonl"
mkdir -p "$GRAPH_REPO" "$GRAPH_CONFIG" "$ISOCONF/zones/tmp"
# The fixture repository's hot zone goes under $ISOCONF through the resolver's
# test root. With default placement each run left a directory in the LIVE hot
# zone owned by the deleted graph-repo (wv-e200f6; found by the gate's guard).
export WV_TEST_MODE=1 WV_TEST_HOT_ZONE_ROOT="$ISOCONF/zones"
git -C "$GRAPH_REPO" init -q
(cd "$GRAPH_REPO" && WV_CONFIG_DIR="$GRAPH_CONFIG" $WV init >/dev/null 2>&1)
(cd "$GRAPH_REPO" && WV_CONFIG_DIR="$GRAPH_CONFIG" WV_CALL_LOG="$GRAPH_LOG" $WV add "telemetry mutation" --force >/dev/null 2>&1)
mutation_row=$(tail -1 "$GRAPH_LOG" 2>/dev/null || true)
graph_mutation_ok=$(printf '%s' "$mutation_row" | jq -r '.graph_identity_before.kind == "composite_causal_identity" and .graph_identity_after.kind == "composite_causal_identity" and .graph_identity_before != .graph_identity_after' 2>/dev/null || true)
assert_contains "$graph_mutation_ok" "true" "graph fingerprint changes after a real mutation"
(cd "$GRAPH_REPO" && WV_CONFIG_DIR="$GRAPH_CONFIG" WV_CALL_LOG="$GRAPH_LOG" $WV status --json >/dev/null 2>&1)
read_row=$(tail -1 "$GRAPH_LOG" 2>/dev/null || true)
graph_read_ok=$(printf '%s' "$read_row" | jq -r '.graph_identity_before.kind == "composite_causal_identity" and .graph_identity_after.kind == "composite_causal_identity" and .graph_identity_before == .graph_identity_after' 2>/dev/null || true)
assert_contains "$graph_read_ok" "true" "graph fingerprint stays stable across a read-only call"
(cd "$GRAPH_REPO" && WV_CONFIG_DIR="$GRAPH_CONFIG" WV_CALL_LOG="$GRAPH_LOG" $WV ready --count >/dev/null 2>&1)
ready_row=$(tail -1 "$GRAPH_LOG" 2>/dev/null || true)
assert_contains "$ready_row" '"argv":["ready","--count"]' "supported ready flag remains visible in normalized operation identity"
(cd "$GRAPH_REPO" && WV_CONFIG_DIR="$GRAPH_CONFIG" WV_CALL_LOG="$GRAPH_LOG" $WV ready --subtree=wv-abc123 >/dev/null 2>&1) || true
subtree_inline_row=$(tail -1 "$GRAPH_LOG" 2>/dev/null || true)
assert_contains "$subtree_inline_row" '"--subtree=wv-abc123"' "inline subtree node ID remains joinable"
(cd "$GRAPH_REPO" && WV_CONFIG_DIR="$GRAPH_CONFIG" WV_CALL_LOG="$GRAPH_LOG" $WV ready --subtree wv-abc123 >/dev/null 2>&1) || true
subtree_split_row=$(tail -1 "$GRAPH_LOG" 2>/dev/null || true)
assert_contains "$subtree_split_row" '"argv":["ready","--subtree","wv-abc123"]' "split subtree node ID remains joinable"
(cd "$GRAPH_REPO" && WV_CONFIG_DIR="$GRAPH_CONFIG" WV_CALL_LOG="$GRAPH_LOG" $WV analyze sessions --call-stats --log="$TRACELOG" --json >/dev/null 2>&1)
analyze_row=$(tail -1 "$GRAPH_LOG" 2>/dev/null || true)
assert_contains "$analyze_row" '"argv":["analyze","sessions","--call-stats","--log=<redacted:' "analyze mode and log option remain visible while path is redacted"
export WV_TEST_HOT_ZONE_ROOT="$SUITE_ZONES"  # back to the suite-wide root
rm -rf "$ISOCONF"

echo ""

# ═══════════════════════════════════════════════════════════════════════════
# Direct-agent source attribution adapters (wv-67517b)
# Codex/Copilot direct CLI calls have no per-call env injection like Claude's
# settings.json, so without an adapter they record as shell — indistinguishable
# from a human terminal. The wrapper attests "agent" from host-guaranteed exec
# markers when WV_CALL_SOURCE is unset. Explicit WV_CALL_SOURCE (mcp/hook/...)
# must always win. Contract: docs/TELEMETRY-SOURCE-CONTRACT.md
# Each case uses a fresh WV_CONFIG_DIR so config.env cannot inject WV_CALL_SOURCE,
# and a sandbox-writable WV_CALL_LOG (the Codex sandbox cannot write the default).
# ───────────────────────────────────────────────────────────────────────────
adapter_source() {
    # Run wv with a clean provenance env, echo the recorded "source" field.
    local conf log
    conf=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
    log="$conf/calls.jsonl"
    env -u WV_CALL_SOURCE -u CODEX_THREAD_ID -u CODEX_CI -u COPILOT_AGENT \
        WV_CONFIG_DIR="$conf" WV_CALL_LOG="$log" "$@" "$WV" --version >/dev/null 2>&1
    grep -o '"source":"[^"]*"' "$log" 2>/dev/null | tail -1
    rm -rf "$conf"
}

# Test 27: Codex direct CLI (CODEX_THREAD_ID) attests agent, not shell
src=$(adapter_source CODEX_THREAD_ID=thr_abc123)
assert_contains "$src" '"source":"agent"' "Codex CODEX_THREAD_ID direct call records agent"
assert_not_contains "$src" '"source":"shell"' "Codex direct call is not silently shell"

# Test 28: Codex CI marker (CODEX_CI=1) attests agent
src=$(adapter_source CODEX_CI=1)
assert_contains "$src" '"source":"agent"' "Codex CODEX_CI=1 direct call records agent"

# Test 29: VS Code Copilot direct CLI (COPILOT_AGENT=1) attests agent, not shell
src=$(adapter_source COPILOT_AGENT=1)
assert_contains "$src" '"source":"agent"' "Copilot COPILOT_AGENT=1 direct call records agent"
assert_not_contains "$src" '"source":"shell"' "Copilot direct call is not silently shell"

# Test 30: no host marker and no WV_CALL_SOURCE -> shell (unproven origin preserved)
src=$(adapter_source)
assert_contains "$src" '"source":"shell"' "Bare terminal with no marker stays shell"

# Test 31: explicit WV_CALL_SOURCE=mcp wins over a Codex marker (MCP children stay mcp)
src=$(adapter_source CODEX_THREAD_ID=thr_abc123 WV_CALL_SOURCE=mcp)
assert_contains "$src" '"source":"mcp"' "MCP override beats Codex marker (children stay mcp)"

# Test 32: explicit WV_CALL_SOURCE=hook wins over a Copilot marker
src=$(adapter_source COPILOT_AGENT=1 WV_CALL_SOURCE=hook)
assert_contains "$src" '"source":"hook"' "hook override beats Copilot marker"

# Test 33: spurious COPILOT_AGENT value (not "1") does not attest agent
src=$(adapter_source COPILOT_AGENT=0)
assert_contains "$src" '"source":"shell"' "COPILOT_AGENT=0 does not attest agent"

# Tests 34-36: wv hook is the neutral lifecycle-hook entry and tags itself hook
# whatever the host attested (wv-b2f8a8): Codex's hooks.json carries
# CODEX_THREAD_ID, Claude adapters inherit WV_CALL_SOURCE=agent. The Stop event
# also spawns a nested wv call, which must inherit hook. Prints the distinct
# sources of every row the dispatch logged.
dispatch_sources() {
    local conf log
    conf=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
    log="$conf/calls.jsonl"
    echo '{"session_id":"s","hook_event_name":"Stop"}' \
        | env -u WV_CALL_SOURCE -u CODEX_THREAD_ID -u CODEX_CI -u COPILOT_AGENT \
            WV_CONFIG_DIR="$conf" WV_CALL_LOG="$log" "$@" \
            "$WV" hook dispatch --event=Stop --json >/dev/null 2>&1
    jq -r '.source' "$log" 2>/dev/null | sort -u | paste -sd ',' -
    rm -rf "$conf"
}
assert_eq "hook" "$(dispatch_sources CODEX_THREAD_ID=thr_abc123)" \
    "wv hook dispatch under a Codex marker logs hook, nested calls included"
assert_eq "hook" "$(dispatch_sources WV_CALL_SOURCE=agent)" \
    "wv hook dispatch inheriting Claude's agent tag logs hook, nested calls included"
assert_eq "test" "$(dispatch_sources WV_CALL_SOURCE=test)" \
    "wv hook dispatch keeps a test run's tag"

echo ""

# ═══════════════════════════════════════════════════════════════════════════
# wv analyze outcomes (wv-9c3fdd): counts, denominators, Wilson intervals,
# legacy rows, unknown reasons, malformed accounting and its 0.1% guard,
# missing or unreadable input, freezing, the rotated generation.
# ═══════════════════════════════════════════════════════════════════════════
echo "=== wv analyze outcomes ==="
OUTC=$(mktemp -d "$SUITE_ZONES/tmp/outcomes-XXXXXX")
# gen <path> <spec>...: spec is count:cmd:exit:class:reason:source[:ts], class
# "legacy" for a row written before outcome recording, "event"/"noexit" for the
# two well-formed non-call shapes, "malformed" for a broken line.
gen() {
    python3 - "$@" <<'PY'
import json, sys
path, specs = sys.argv[1], sys.argv[2:]
with open(path, "w") as out:
    for spec in specs:
        n, cmd, rc, cls, reason, src, *ts = spec.split(":")
        t = float(ts[0]) if ts else 1000.0
        for _ in range(int(n)):
            if cls == "malformed":
                out.write('{"ts":1,"cmd":"wv x","exit_status":\n'); continue
            if cls == "event":
                row = {"ts": t, "cmd": cmd, "event": "reopen_done_node", "source": src}
            elif cls == "noexit":
                row = {"ts": t, "cmd": cmd, "source": src}
            else:
                row = {"ts": t, "cmd": cmd, "exit_status": int(rc), "source": src}
                if cls != "legacy":
                    row.update(outcome_class=cls, reason=reason or None, error_catalog="sha256:test")
            out.write(json.dumps(row) + "\n")
PY
}
outc() { "$WV" analyze outcomes "$@" 2>/dev/null; }

F1="$OUTC/f1.jsonl"
gen "$F1" "50:wv done:0:success::agent" "5:wv done:1:internal:internal:agent" \
    "30:wv done:1:policy:policy_denied:agent" "10:wv done:1:usage:invalid_argument:agent" \
    "2:wv done:1:unclassified:made_up_code:agent" "3:wv done:1:unclassified::agent" \
    "16:wv done:0:legacy::agent" "4:wv done:1:legacy::agent" \
    "80:wv show:1:not_found:not_found:shell" "7:wv done:1:internal:internal:test" \
    "3:wv done:1:internal:internal:sync" "1:wv work:0:event::shell" "2:wv list:0:noexit::wvclient"
R=$(outc --log="$F1")
assert_eq "120 54 120" "$(jq -r '.commands["wv done"] | "\(.calls) \(.nonzero.count) \(.nonzero.of)"' <<< "$R")" \
    "outcomes: calls and non-zero exits use the call count as denominator"
assert_eq "20 4 50" "$(jq -r '.commands["wv done"] | "\(.legacy_calls) \(.legacy_nonzero) \(.classified_nonzero)"' <<< "$R")" \
    "outcomes: legacy rows are counted apart and never classified"
assert_eq "5 50 [0.0435,0.2136]" "$(jq -c -r '.commands["wv done"].classes.internal | "\(.count) \(.of) \(.wilson95|tojson)"' <<< "$R")" \
    "outcomes: a class share is over classified non-zero exits, Wilson 95% as published (5/50)"
assert_eq "true 0.0458" "$(jq -r '.commands["wv show"].classes.internal.wilson95 | "\(.[0] == 0) \(.[1])"' <<< "$R")" \
    "outcomes: zero of 80 still has an upper bound (0.0458)"
assert_eq "5 {\"made_up_code\":2}" "$(jq -c -r '.commands["wv done"] | "\(.classes.unclassified.count) \(.unknown_reasons|tojson)"' <<< "$R")" \
    "outcomes: an unknown reason is unclassified and listed by name"
assert_eq "true" "$(jq -r '.commands["wv list"] == null' <<< "$R")" \
    "outcomes: rows without an exit status make no command entry"
assert_eq '{"sync":3,"test":7} 1 2 0' "$(jq -c -r '"\(.excluded_source|tojson) \(.event_rows) \(.no_exit_status) \(.malformed)"' <<< "$R")" \
    "outcomes: test and sync are excluded and counted; event and status-less rows are not malformed"
assert_eq "10" "$(outc --log="$F1" --source=test,sync | jq -r '.commands["wv done"].calls')" \
    "outcomes: --source selects the named sources only"

B1="$OUTC/b1.jsonl"; gen "$B1" "999:wv show:0:success::agent" "1:wv x:1:malformed::agent"
rc=0; R=$(outc --log="$B1") || rc=$?
assert_eq "0 1 1000" "$rc $(jq -r '"\(.window_malformed) \(.window_rows)"' <<< "$R")" \
    "outcomes: exactly 0.1% malformed passes the guard"
B2="$OUTC/b2.jsonl"; gen "$B2" "998:wv show:0:success::agent" "2:wv x:1:malformed::agent"
rc=0; R=$(outc --log="$B2") || rc=$?
assert_eq "1 malformed_rows_above_threshold 2 1000" "$rc $(jq -r '"\(.refused) \(.window_malformed) \(.window_rows)"' <<< "$R")" \
    "outcomes: above 0.1% refuses, still reporting the count and denominator"
assert_eq "null" "$(jq -c '.commands' <<< "$R")" "outcomes: a refusal reports no aggregate"

W="$OUTC/w.jsonl"; gen "$W" "1:wv show:0:success::agent:100" "5:wv x:1:malformed::agent" "10:wv show:0:success::agent:1000"
rc=0; R=$(outc --log="$W" --since=500) || rc=$?
assert_eq "0 10 0 5" "$rc $(jq -r '"\(.window_rows) \(.window_malformed) \(.malformed)"' <<< "$R")" \
    "outcomes: a malformed row is placed at the row before it, so the guard judges the window"
rc=0; outc --log="$W" >/dev/null || rc=$?
assert_eq "1" "$rc" "outcomes: the same rows unwindowed refuse"
assert_eq "86400" "$(outc --log="$W" --since=1970-01-02 | jq -r '.window.since | floor')" \
    "outcomes: a bare date is UTC midnight"

rc=0; R=$(outc --log="$OUTC/absent.jsonl") || rc=$?
assert_eq "1 input_unreadable" "$rc $(jq -r '.error' <<< "$R")" "outcomes: a missing log refuses, never zero rows"
if [ "$(id -u)" != 0 ]; then
    cp "$F1" "$OUTC/locked.jsonl"; chmod 000 "$OUTC/locked.jsonl"
    rc=0; R=$(outc --log="$OUTC/locked.jsonl") || rc=$?
    assert_eq "1 input_unreadable" "$rc $(jq -r '.error' <<< "$R")" "outcomes: an unreadable log refuses"
    chmod 600 "$OUTC/locked.jsonl"
    cp "$F1" "$OUTC/gen.jsonl"; cp "$F1" "$OUTC/gen.jsonl.1"; chmod 000 "$OUTC/gen.jsonl.1"
    rc=0; R=$(outc --log="$OUTC/gen.jsonl") || rc=$?
    assert_eq "1 input_unreadable" "$rc $(jq -r '.error' <<< "$R")" "outcomes: an unreadable rotated generation refuses"
    chmod 600 "$OUTC/gen.jsonl.1"
fi

ROT="$OUTC/rot.jsonl"; gen "$ROT.1" "3:wv done:1:policy:policy_denied:agent"; gen "$ROT" "2:wv done:1:policy:policy_denied:agent"
assert_eq "2 5" "$(outc --log="$ROT" | jq -r '"\(.inputs|length) \(.commands["wv done"].calls)"')" \
    "outcomes: the rotated generation is read with the live log"

R=$(outc --log="$F1" --freeze="$OUTC/frozen")
assert_eq "$(sha256sum "$OUTC/frozen/rows.jsonl" | cut -d' ' -f1)" "$(jq -r '.rows_sha256' "$OUTC/frozen/manifest.json")" \
    "outcomes: the frozen manifest's sha256 is the frozen rows'"
assert_eq "$(jq -r '.rows_selected' <<< "$R") $(jq -r '.rows_selected' <<< "$R")" \
    "$(jq -r '.rows' "$OUTC/frozen/manifest.json") $(wc -l < "$OUTC/frozen/rows.jsonl" | tr -d ' ')" \
    "outcomes: the frozen rows are the selected rows"
assert_eq '["sha256:test"]' "$(jq -c '.error_catalogs' "$OUTC/frozen/manifest.json")" \
    "outcomes: the manifest names the catalog identities it saw"
rc=0; R=$(outc --log="$F1" --freeze="$OUTC/frozen") || rc=$?
assert_eq "1 freeze_target_not_empty" "$rc $(jq -r '.error' <<< "$R")" "outcomes: a frozen baseline is never overwritten"

echo ""

# ═══════════════════════════════════════════════════════════════════════════
# Summary
# ═══════════════════════════════════════════════════════════════════════════
echo "═══════════════════════════════════════════════════════════════════════════"
echo -e "Results: $TESTS_PASSED/$TESTS_RUN passed"
if [ "$TESTS_PASSED" -eq "$TESTS_RUN" ]; then
    echo -e "${GREEN}All tests passed!${NC}"
    exit 0
else
    echo -e "${RED}Some tests failed.${NC}"
    exit 1
fi
