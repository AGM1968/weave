#!/bin/bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# test-mcp-parity.sh — MCP-vs-CLI flag parity guard (wv-0eb81a)
#
# For every MCP tool with a CLI counterpart, each CLI --flag must appear in
# the tool's inputSchema properties (snake_case-normalized) or in the baseline
# below. Implements the test sketched in
# docs/findings/v1.51.0-mcp-unarchive-with-edges-parity.md:145 after the
# weave_unarchive --with-edges drift shipped unnoticed in v1.51.0.
#
# The BASELINE lists gaps that existed when this test was introduced
# (2026-06-12). They are accepted-but-tracked: shrink the list when exposing
# a flag, never grow it silently — a NEW gap fails this test.
# Weave-ID: wv-0eb81a

set -e
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WV="$REPO_ROOT/scripts/wv"
MCP_DIST="$REPO_ROOT/mcp/dist/index.js"

TESTS_RUN=0
TESTS_PASSED=0

RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
NC='\033[0m'

pass() {
    echo -e "  ${GREEN}✓${NC} $1"
    TESTS_PASSED=$((TESTS_PASSED + 1))
    TESTS_RUN=$((TESTS_RUN + 1))
}

fail() {
    echo -e "  ${RED}✗${NC} $1"
    [ -n "${2:-}" ] && echo "    $2"
    TESTS_RUN=$((TESTS_RUN + 1))
}

# MCP-only tools and composites with no single CLI counterpart.
SKIP_TOOLS="edit_guard close_session code_search breadcrumbs"

# Irregular tool-name -> CLI command mappings.
declare -A OVERRIDE=(
    [structural_search]="quality structural-search"
    [record_edit]="touch"
)

# Flags MCP handles implicitly for every tool.
GLOBAL_IGNORE='^--(help|json)$'

# Accepted gaps at baseline date (see header). Format: "<tool> <--flag>".
# Triaged 2026-06-12 (wv-3599d4). Categories:
#   policy-network    server-owned: handlers inject --no-gh / gate gh behind
#                     WV_MCP_ALLOW_NETWORK (gh hangs on Codex sandbox network
#                     denial — the timeout that defines the lite/no-network
#                     contract). Never expose to callers.
#   safety-bypass     deliberate: verification/claim bypasses stay CLI-only
#                     (work --continue too: MCP is read-only for ownership
#                     under session identity, wv-116cbd).
#   renamed           equivalent exists under a different property name.
#   inline-equiv      *-file flag; MCP takes the content inline instead.
#   tool-split        covered by a dedicated MCP tool.
#   format/tty        output-shaping or interactive; meaningless over MCP.
#   server-default    tuning knob the server owns.
#   EXPOSE            real drift; expose then delete the line (wv-4a1de6).
BASELINE="# --- policy-network (WV_MCP_ALLOW_NETWORK owns these) ---
weave_done --no-gh
weave_batch_done --no-gh
# --- tool-split: weave_findings covers findings list only ---
# The findings command also carries promote, which creates nodes from
# historical learnings. weave_findings is published in the read-only inspect
# scope and reviews existing findings; putting promote flags on it would make a
# mutating operation reachable from a scope that documents itself read-only
# (see wv-18ae68). Canonical quality promotion lives on
# weave_quality_patterns promote, where parent/dry-run/apply already are.
# No backticks in this string: BASELINE is double-quoted, so they would run.
weave_findings --apply
weave_findings --dry-run
weave_findings --include-guardrails
weave_findings --include-root-causes
weave_findings --include-tooling
weave_findings --parent
weave_findings --top
# --- safety-bypass ---
weave_done --skip-verification
weave_done --force
weave_ship --skip-verification
weave_work --force
weave_work --continue
# --- renamed: no_overlap_check / from_id+to_id / mode / limit / work.reopen ---
weave_done --acknowledge-overlap
weave_block --by
weave_resolve --defer
weave_resolve --merge
weave_quality_hotspots --top
weave_update --reopen
weave_record_edit --files
# --- inline-equiv (content passed inline over MCP) ---
weave_done --learning-file
weave_done --verification-evidence-file
weave_ship --learning-file
weave_ship --verification-evidence-file
weave_update --metadata-file
# --- tool-split (dedicated tool covers it) ---
weave_search --code
weave_search --learning
weave_search --mode
weave_search --graph
weave_search --filter
weave_touch --files
# --- format/tty ---
weave_list --json-v
weave_show --json-v
weave_ready --json-v
weave_ready --findings
weave_show --mode
weave_learnings --show-graph
weave_update --echo
weave_work --quiet
weave_work --allowed-tools
weave_health --fast
# --- server-default tuning ---
weave_index --chunk-size
weave_index --model
weave_index --overlap
# --- gate plumbing: the test-map router the hooks call (wv-da768b) ---
weave_impact --suites
weave_impact --unmatched
# --- git-hook plumbing: post-rewrite/post-merge re-projection commits graph state; MCP stays off git transport (wv-6729a0) ---
weave_recover --reproject
weave_recover --event
# --- EXPOSE tier 1: exposed 2026-06-12 (wv-4a1de6) — lines deleted ---
# --- EXPOSE tier 2: exposed/reclassified 2026-06-12 (wv-8e217e) ---
# weave_search.type, weave_code_search.filter, weave_impact.files exposed;
# search --mode/--graph/--filter reclassified tool-split (code-path flags,
# already on weave_code_search).
# --- EXPOSE tier 3: exposed 2026-06-12 (wv-db8aeb) — lines deleted ---
# All nine exposed incl. quality_patterns 'promote' subcommand (was absent
# from the enum entirely)."

# ═══════════════════════════════════════════════════════════════════════════
# Fetch the live tool schemas over stdio (one-shot tools/list, all scopes)
# ═══════════════════════════════════════════════════════════════════════════

echo ""
echo "═══════════════════════════════════════════════════════════════════════════"
echo "  MCP-vs-CLI flag parity"
echo "═══════════════════════════════════════════════════════════════════════════"
echo ""

TEST_DIR=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'cd /tmp && rm -rf "$TEST_DIR"' EXIT
SCHEMA="$TEST_DIR/mcp-schema.json"

# The server runs against a FIXTURE project, never the repository's own graph
# (wv-a160a4): in place it used to read the operator's live graph, and from any
# other path (a snapshot) it opened a new live hot zone. Graph, config and call
# logs are the suite's own, and WV_PATH pins the CHECKOUT's wv: the server
# otherwise prefers ~/.local/bin/wv, the installed copy, over the code under test.
FIX="$TEST_DIR/proj"
mkdir -p "$FIX" "$TEST_DIR/hz" "$TEST_DIR/cfg"
git -C "$FIX" init -q
MCP_ENV=(env -u WV_CALL_LOG -u WV_MCP_CALL_LOG -u WV_PROJECT_ROOT
    WV_PATH="$WV" WV_PROJECT_DIR="$FIX" WV_HOT_ZONE="$TEST_DIR/hz" WV_DB="$TEST_DIR/hz/brain.db"
    WV_CONFIG_DIR="$TEST_DIR/cfg" WV_AGENT_ID=mcp-parity-test WV_AUTO_CHECKPOINT=0)
(cd "$FIX" && "${MCP_ENV[@]}" "$WV" init >/dev/null 2>&1 \
    && "${MCP_ENV[@]}" "$WV" add "mcp parity fixture node" --standalone --force >/dev/null 2>&1) \
    || { fail "fixture graph created" "wv init/add failed in $FIX"; echo "Results: $TESTS_PASSED/$TESTS_RUN passed"; exit 1; }
# bounded, not timeout(1): GNU coreutils, absent on macOS, where the server
# never started (wv-f8e26d). bounded execs env, env execs node.
# shellcheck source=tests/lib/bounded.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/bounded.sh"
mcp_server() { (cd "$FIX" && bounded 20 "${MCP_ENV[@]}" node "$MCP_DIST" --scope=all 2>/dev/null); }

# The server must resolve the checkout's wv, not an installed copy.
startup=$(printf '%s\n' '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"parity-test","version":"0"}}}' \
    | (cd "$FIX" && bounded 20 "${MCP_ENV[@]}" WV_MCP_STARTUP_REPORT=1 node "$MCP_DIST" --scope=all 2>&1 >/dev/null) \
    | grep -m1 '"event":"weave_mcp_startup"' || true)
if [ "$(jq -r '.wv_path // empty' <<< "$startup" 2>/dev/null)" = "$WV" ]; then
    pass "the server resolves the checkout's wv ($WV)"
else
    fail "the server resolves the checkout's wv" "startup report: '${startup:0:200}'"
fi

if [ ! -f "$MCP_DIST" ]; then
    fail "mcp/dist/index.js exists" "run: npm --prefix mcp run build"
    echo ""
    echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
    exit 1
fi

printf '%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"parity-test","version":"0"}}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' \
    | mcp_server \
    | jq -s '[.[] | select(.id==2)][0].result.tools' > "$SCHEMA" || true

tool_count=$(jq 'length' "$SCHEMA" 2>/dev/null || echo 0)
if [ "${tool_count:-0}" -ge 40 ]; then
    pass "tools/list served $tool_count tools (scope=all)"
else
    fail "tools/list served $tool_count tools (scope=all)" "expected >= 40; is mcp/dist stale?"
    echo ""
    echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
    exit 1
fi

# ═══════════════════════════════════════════════════════════════════════════
# Parity check
# ═══════════════════════════════════════════════════════════════════════════

# Map weave_<rest> to its CLI command; echoes the command, rc=1 if none.
map_tool() {
    local rest="$1" cand first help
    local cands=()
    [ -n "${OVERRIDE[$rest]:-}" ] && cands+=("${OVERRIDE[$rest]}")
    cands+=("${rest//_/ }" "${rest//_/-}")
    for cand in "${cands[@]}"; do
        first=${cand%% *}
        # Multi-word commands expand intentionally.
        # shellcheck disable=SC2086
        help=$(cd "$FIX" && "${MCP_ENV[@]}" "$WV" $cand --help 2>&1 || true)
        # Real subcommand help starts "Usage: wv <cmd>"; the global fallback
        # for unknown commands starts "Usage: wv <command>".
        if grep -qE -- "^Usage: wv $first" <<< "$help"; then
            echo "$cand"
            return 0
        fi
    done
    return 1
}

# CLI flags missing from a tool's schema (after normalization + ignores),
# one "<tool> <--flag>" per line. $1=tool $2=cli_cmd $3=schema_file
parity_gaps() {
    local tool="$1" cli_cmd="$2" schema_file="$3" cli_flags props
    # shellcheck disable=SC2086
    cli_flags=$(cd "$FIX" && "${MCP_ENV[@]}" "$WV" $cli_cmd --help 2>&1 | grep -oE '\-\-[a-z][a-z-]*' | sort -u || true)
    props=$(jq -r --arg t "$tool" \
        '.[] | select(.name==$t) | .inputSchema.properties // {} | keys[]' \
        "$schema_file" | sed 's/_/-/g; s/^/--/' | sort -u)
    comm -23 <(echo "$cli_flags") <(echo "$props") \
        | grep -E '^--' | grep -vE -- "$GLOBAL_IGNORE" | sed "s/^/$tool /" || true
}

new_gaps=""
checked=0
skipped=0
while read -r tool; do
    rest=${tool#weave_}
    if echo "$SKIP_TOOLS" | tr ' ' '\n' | grep -qxF -- "$rest"; then
        skipped=$((skipped + 1))
        continue
    fi
    if ! cli_cmd=$(map_tool "$rest"); then
        echo -e "  ${YELLOW}⊘${NC} $tool — no CLI counterpart found (skipped)"
        skipped=$((skipped + 1))
        continue
    fi
    checked=$((checked + 1))
    while read -r gap; do
        [ -z "$gap" ] && continue
        grep -qxF -- "$gap" <<< "$BASELINE" && continue
        new_gaps="$new_gaps$gap"$'\n'
    done < <(parity_gaps "$tool" "$cli_cmd" "$SCHEMA")
done < <(jq -r '.[].name' "$SCHEMA")

if [ "$checked" -ge 35 ]; then
    pass "parity checked on $checked tools ($skipped skip-documented)"
else
    fail "parity checked on $checked tools ($skipped skip-documented)" "expected >= 35; mapping regression?"
fi

if [ -z "$new_gaps" ]; then
    pass "no NEW CLI flag missing from MCP schemas (baseline: $(echo "$BASELINE" | grep -c '^weave_') accepted gaps)"
else
    fail "no NEW CLI flag missing from MCP schemas" "new drift: $(echo "$new_gaps" | tr '\n' ' ')"
fi

# ═══════════════════════════════════════════════════════════════════════════
# Execution smoke — tools/call must actually run, not just list schemas.
# Catches spawn-layer breakage (e.g. Codex spawnSync error.code=EPERM with
# exit 0, treated as fatal pre-fix) that schema/list parity cannot see.
# ═══════════════════════════════════════════════════════════════════════════

call_out=$(printf '%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"parity-test","version":"0"}}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"weave_guide","arguments":{"topic":"workflow"}}}' \
    | mcp_server \
    | jq -rs '[.[] | select(.id==3)][0].result.content[0].text // empty' || true)
if [ -n "$call_out" ] && ! grep -qi "^Error:" <<< "$call_out"; then
    pass "tools/call executes a real command (weave_guide returned content)"
else
    fail "tools/call executes a real command (weave_guide returned content)" "output: '${call_out:0:120}'"
fi

# DB-read smoke: weave_query routes through the read path against the fixture
# graph, catching read-path breakage (e.g. wvRead --mode appended to a command
# that rejects it) that the shell-out smoke above cannot see. The reply must
# carry the fixture node, so the read demonstrably reached a graph.
query_out=$(printf '%s\n%s\n%s\n' \
    '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2024-11-05","capabilities":{},"clientInfo":{"name":"parity-test","version":"0"}}}' \
    '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
    '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"weave_query","arguments":{"predicates":["status=todo"],"limit":5}}}' \
    | mcp_server \
    | jq -rs '[.[] | select(.id==4)][0].result.content[0].text // empty' || true)
# Structural assertion only: the failure shape is an Error:-prefixed reply
# (e.g. "Error: unknown option: --mode=discover"). Never grep result CONTENT
# for the error string — node text/evidence in the graph may legitimately
# quote it (self-referential false positive, found on dev 2026-06-12).
if [ -n "$query_out" ] && ! printf '%s' "$query_out" | head -1 | grep -qE "^Error:" \
    && grep -qF "mcp parity fixture node" <<< "$query_out"; then
    pass "tools/call weave_query reads the fixture graph (its node returned, no Error reply)"
else
    fail "tools/call weave_query reads the fixture graph (its node returned, no Error reply)" "output: '${query_out:0:160}'"
fi

# ═══════════════════════════════════════════════════════════════════════════
# Value parity — weave_query's order/format enums equal wv query's (wv-f888c5)
# ═══════════════════════════════════════════════════════════════════════════
# Flag parity above sees names only; the order enum advertised alpha and
# priority, which the CLI sorted by recency without a word. The CLI help's
# Order:/Format: lines list the values cmd_query accepts.

# help_values <label>: the first word of each comma-separated entry on the
# help line "<label>: a (default), b (note), c", sorted, one per line.
help_values() {
    (cd "$FIX" && "${MCP_ENV[@]}" "$WV" query --help 2>&1) \
        | sed -n "s/^$1: //p" | tr ',' '\n' | awk '{print $1}' | sed '/^$/d' | sort
}
# schema_values <schema> <property>: weave_query's enum for it, sorted.
schema_values() {
    jq -r --arg p "$2" '.[] | select(.name=="weave_query") | .inputSchema.properties[$p].enum[]?' "$1" | sort
}

for pair in order:Order format:Format; do
    prop=${pair%%:*} label=${pair#*:}
    cli=$(help_values "$label")
    mcp=$(schema_values "$SCHEMA" "$prop")
    if [ -n "$cli" ] && [ "$cli" = "$mcp" ]; then
        pass "weave_query.$prop enum equals wv query's $label values ($(tr '\n' ' ' <<< "$cli"))"
    else
        fail "weave_query.$prop enum equals wv query's $label values" "cli: $(tr '\n' ' ' <<< "$cli")| mcp: $(tr '\n' ' ' <<< "$mcp")"
    fi
done

# Red: the old enum shape (alpha added) must be flagged.
DRIFTED="$TEST_DIR/drifted-schema.json"
jq 'map(if .name == "weave_query" then .inputSchema.properties.order.enum += ["alpha"] else . end)' \
    "$SCHEMA" > "$DRIFTED"
if [ "$(help_values Order)" != "$(schema_values "$DRIFTED" order)" ]; then
    pass "red-test: an order value the CLI does not accept (alpha) is flagged"
else
    fail "red-test: an order value the CLI does not accept (alpha) is flagged" "drifted enum compared equal"
fi

# The CLI refuses what it does not accept, so a drifted caller fails loudly.
for bad in --order=alpha --format=ids; do
    if (cd "$FIX" && "${MCP_ENV[@]}" "$WV" query "$bad" >/dev/null 2>&1); then
        fail "wv query $bad refuses nonzero" "exit 0"
    else
        pass "wv query $bad refuses nonzero"
    fi
done

# ═══════════════════════════════════════════════════════════════════════════
# Red-tests — the v1.51.0 weave_unarchive --with-edges bug shape
# ═══════════════════════════════════════════════════════════════════════════

# Control: the v1.51.0 fix holds — with_edges is exposed today.
gaps=$(parity_gaps "weave_unarchive" "unarchive" "$SCHEMA")
if ! grep -qF -- "--with-edges" <<< "$gaps"; then
    pass "control: weave_unarchive exposes --with-edges (v1.51.0 fix holds)"
else
    fail "control: weave_unarchive exposes --with-edges (v1.51.0 fix holds)" "$gaps"
fi

# Red: strip with_edges from a schema copy; the checker must flag it.
MUTILATED="$TEST_DIR/mutilated-schema.json"
jq 'map(if .name == "weave_unarchive" then del(.inputSchema.properties.with_edges) else . end)' \
    "$SCHEMA" > "$MUTILATED"
gaps=$(parity_gaps "weave_unarchive" "unarchive" "$MUTILATED")
if grep -qxF "weave_unarchive --with-edges" <<< "$gaps"; then
    pass "red-test: removing with_edges from the schema is flagged (v1.51.0 bug shape)"
else
    fail "red-test: removing with_edges from the schema is flagged (v1.51.0 bug shape)" "checker output: '$gaps'"
fi

# ═══════════════════════════════════════════════════════════════════════════
# Summary
# ═══════════════════════════════════════════════════════════════════════════
echo ""
echo "═══════════════════════════════════════════════════════════════════════════"
echo -e "Results: $TESTS_PASSED/$TESTS_RUN passed"
if [ "$TESTS_PASSED" -eq "$TESTS_RUN" ]; then
    echo -e "${GREEN}All tests passed!${NC}"
    exit 0
else
    echo -e "${RED}Some tests failed.${NC}"
    exit 1
fi
