#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# test-doctor-pattern-shadow.sh — wv doctor's managed-pattern-rule shadow advisory
#
# Source: wv-3a0a40 — 'wv quality patterns list' already warns (stderr, both
# --json and text mode) when a project-local custom rule shares an id with a
# managed rule (see _shadowed_managed_pattern_ids in
# scripts/weave_quality/__main__.py) -- the local copy silently shadows the
# managed one, which was never actually applied. `wv doctor` (a separate,
# install-health-oriented entry point) had no equivalent advisory at all.
# The doctor check added here does NOT re-derive the shadow-detection logic
# -- it invokes the SAME 'patterns list' Python entry point and captures its
# own stderr, matching the same command's own already-tested behavior.
#
# Covers:
#   - WARN: a project-local rule shadows a managed rule (.overridden marker
#     names it, and a same-id custom rule file exists)
#   - PASS: .overridden marker present but no shadowing local rule exists
#   - Check absent entirely: no .weave/patterns/managed/ dir at all (cheap
#     short-circuit, matches _shadowed_managed_pattern_ids' own early return)
#   - WARN, never PASS: the delegated 'patterns list' invocation itself
#     fails (e.g. a malformed local rule) -- wv-92ca0e, found by external
#     code review. An unevaluated check must never report pass.
#
# Exit codes:
#   0 - All tests passed
#   1 - Unexpected failure

set -euo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0
TESTS_FAILED=0

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WV="$PROJECT_ROOT/scripts/wv"

TEST_DIR="/tmp/wv-doctor-shadow-fixture-$$"
export WV_HOT_ZONE="$TEST_DIR/hotzone"
export WV_CONFIG_DIR="$TEST_DIR/config"

cleanup() { cd /tmp && rm -rf "$TEST_DIR"; }
trap cleanup EXIT

setup_test_env() {
    rm -rf "$TEST_DIR"
    mkdir -p "$TEST_DIR/repo"
    cd "$TEST_DIR/repo"
}

assert_contains() {
    local haystack="$1"
    local needle="$2"
    local message="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if grep -qF -- "$needle" <<< "$haystack"; then
        echo -e "  ${GREEN}[PASS]${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    else
        echo -e "  ${RED}[FAIL]${NC} $message (expected '$needle' in output)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    fi
}

assert_not_contains() {
    local haystack="$1"
    local needle="$2"
    local message="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if grep -qF -- "$needle" <<< "$haystack"; then
        echo -e "  ${RED}[FAIL]${NC} $message (unexpected '$needle' in output)"
        TESTS_FAILED=$((TESTS_FAILED + 1))
    else
        echo -e "  ${GREEN}[PASS]${NC} $message"
        TESTS_PASSED=$((TESTS_PASSED + 1))
    fi
}

# ─── Tests ──────────────────────────────────────────────────────────────────

test_shadowed_rule_warns() {
    echo "-- .overridden marker + a same-id local rule → doctor WARN"
    mkdir -p .weave/patterns/managed
    mkdir -p "$WV_CONFIG_DIR/quality-patterns/managed"
    echo "shadowed-rule.yaml" > .weave/patterns/managed/.overridden
    echo "shadowed-rule.yaml" > "$WV_CONFIG_DIR/quality-patterns/managed/manifest.txt"
    cat > "$WV_CONFIG_DIR/quality-patterns/managed/shadowed-rule.yaml" <<'EOF'
id: shadowed-rule
language: prose
kind: regex
patterns:
  - managed
EOF
    cat > .weave/patterns/shadowed-rule.yaml <<'EOF'
id: shadowed-rule
language: prose
kind: regex
patterns:
  - absent
EOF
    local out
    out=$("$WV" doctor 2>&1 || true)
    assert_contains "$out" "pattern-shadow" "doctor emits a pattern-shadow check"
    assert_contains "$out" "managed rule(s) shadowed by a local copy" "doctor warns on the shadowing rule"
}

test_no_local_rule_passes() {
    echo "-- .overridden marker present but no matching local rule file → doctor PASS"
    mkdir -p .weave/patterns/managed
    echo "shadowed-rule.yaml" > .weave/patterns/managed/.overridden
    local out
    out=$("$WV" doctor 2>&1 || true)
    assert_contains "$out" "pattern-shadow" "doctor emits a pattern-shadow check"
    assert_contains "$out" "no managed-rule shadowing detected" "doctor reports no shadowing"
    assert_not_contains "$out" "shadowed by a local copy" "no shadow warning without a shadowing rule"
}

test_no_managed_dir_skips_check() {
    echo "-- no .weave/patterns/managed/ at all → check does not fire"
    local out
    out=$("$WV" doctor 2>&1 || true)
    assert_not_contains "$out" "pattern-shadow" "no pattern-shadow line without an .overridden marker"
}

test_delegate_failure_never_reports_pass() {
    echo "-- delegated 'patterns list' fails (unreadable local rule) → doctor WARN, never PASS (wv-92ca0e)"
    if [ "$(id -u)" -eq 0 ]; then
        echo "  (skipped: root reads a mode-000 file)"
        return 0
    fi
    mkdir -p .weave/patterns/managed
    echo "shadowed-rule.yaml" > .weave/patterns/managed/.overridden
    cat > .weave/patterns/shadowed-rule.yaml <<'EOF'
id: shadowed-rule
language: prose
kind: regex
patterns:
  - absent
EOF
    # Unrelated rule the loader cannot read -- it cannot say which rules it
    # lost, so the load fails before shadow detection would even run.
    printf 'id: unreadable-rule\nlanguage: prose\n' > .weave/patterns/unreadable-rule.yaml
    chmod 000 .weave/patterns/unreadable-rule.yaml
    local out
    out=$("$WV" doctor 2>&1 || true)
    chmod 644 .weave/patterns/unreadable-rule.yaml
    assert_contains "$out" "pattern-shadow" "doctor still emits a pattern-shadow check"
    assert_contains "$out" "could not evaluate managed-rule shadowing" "doctor reports the evaluation failure"
    assert_not_contains "$out" "pattern-shadow: no managed-rule shadowing detected" "never reports pass for an unevaluated check"
}

test_malformed_rule_does_not_stop_shadow_detection() {
    echo "-- a malformed local rule is skipped; shadowing is still evaluated (wv-d0e4d6)"
    mkdir -p .weave/patterns/managed
    mkdir -p "$WV_CONFIG_DIR/quality-patterns/managed"
    echo "shadowed-rule.yaml" > .weave/patterns/managed/.overridden
    echo "shadowed-rule.yaml" > "$WV_CONFIG_DIR/quality-patterns/managed/manifest.txt"
    cat > "$WV_CONFIG_DIR/quality-patterns/managed/shadowed-rule.yaml" <<'EOF'
id: shadowed-rule
language: prose
kind: regex
patterns:
  - managed
EOF
    cat > .weave/patterns/shadowed-rule.yaml <<'EOF'
id: shadowed-rule
language: prose
kind: regex
patterns:
  - absent
EOF
    printf 'id: [unclosed\n' > .weave/patterns/broken-rule.yaml
    local out
    out=$("$WV" doctor 2>&1 || true)
    assert_contains "$out" "managed rule(s) shadowed by a local copy" "shadowing is still detected beside a malformed rule"
    assert_not_contains "$out" "could not evaluate managed-rule shadowing" "a malformed rule no longer makes the check unevaluable"
}

test_json_mode_carries_the_same_advisory() {
    echo "-- wv doctor --json carries the same pattern-shadow check"
    mkdir -p .weave/patterns/managed
    echo "shadowed-rule.yaml" > .weave/patterns/managed/.overridden
    cat > .weave/patterns/shadowed-rule.yaml <<'EOF'
id: shadowed-rule
language: prose
kind: regex
patterns:
  - absent
EOF
    local out
    out=$("$WV" doctor --json 2>&1 || true)
    assert_contains "$out" '"check":"pattern-shadow"' "doctor --json includes the pattern-shadow check"
    assert_contains "$out" '"status":"warn"' "doctor --json marks it warn"
}

# pattern-rules (wv-0e4a57): doctor names each rule file the loader skips.

write_valid_rule() {
    cat > ".weave/patterns/$1.yaml" <<EOF
id: $1
language: prose
kind: regex
patterns:
  - absent
EOF
}

test_invalid_rule_file_is_named() {
    echo "-- a rule file that breaks the contract → doctor WARN naming it, and only it"
    mkdir -p .weave/patterns
    write_valid_rule sound-rule
    printf 'id: [unclosed\n' > .weave/patterns/broken-rule.yaml
    local out line
    out=$("$WV" doctor 2>&1 || true)
    line=$(grep -F "pattern-rules" <<< "$out" || true)
    assert_contains "$line" "1 pattern rule file(s) not applied" "doctor counts the invalid rule file"
    assert_contains "$line" ".weave/patterns/broken-rule.yaml" "doctor names the invalid rule file"
    assert_not_contains "$line" "sound-rule.yaml" "a valid rule file is not named"
    assert_not_contains "$line" "every pattern rule file is valid" "never reports pass beside an invalid rule"
}

test_valid_rule_files_pass() {
    echo "-- only valid rule files → doctor PASS"
    mkdir -p .weave/patterns
    write_valid_rule sound-rule
    local out
    out=$("$WV" doctor 2>&1 || true)
    assert_contains "$out" "pattern-rules: every pattern rule file is valid" "doctor passes when every rule file is valid"
    assert_not_contains "$out" "not applied" "no invalid-rule warning without one"
}

test_no_pattern_dir_skips_rule_check() {
    echo "-- no .weave/patterns/ at all → pattern-rules does not fire"
    local out
    out=$("$WV" doctor 2>&1 || true)
    assert_not_contains "$out" "pattern-rules" "no pattern-rules line without a pattern directory"
}

test_json_mode_names_the_invalid_rule() {
    echo "-- wv doctor --json carries the pattern-rules check and stays parsable"
    mkdir -p .weave/patterns
    printf 'id: [unclosed\n' > .weave/patterns/broken-rule.yaml
    local out row
    out=$("$WV" doctor --json 2>/dev/null || true)
    row=$(jq -c '.. | objects | select(.check? == "pattern-rules") | {status, named: (.detail | contains("broken-rule.yaml"))}' <<< "$out" 2>/dev/null || true)
    assert_contains "$row" '{"status":"warn","named":true}' "doctor --json marks pattern-rules warn and names the file"
}

# ─── Recorded overrides (wv-9857f1) ──────────────────────────────────────────
# A deliberate local override is recorded in .weave/quality-overrides.json
# against the sha256 of the managed file it was compared with. It stays quiet
# while that file is unchanged and warns again once it changes.

# shadow_fixture: a managed rule and a same-id local copy, as test_shadowed_rule_warns.
shadow_fixture() {
    mkdir -p .weave/patterns/managed "$WV_CONFIG_DIR/quality-patterns/managed"
    echo "shadowed-rule.yaml" > .weave/patterns/managed/.overridden
    echo "shadowed-rule.yaml" > "$WV_CONFIG_DIR/quality-patterns/managed/manifest.txt"
    printf 'id: shadowed-rule\nlanguage: prose\nkind: regex\npatterns:\n  - managed\n' \
        > "$WV_CONFIG_DIR/quality-patterns/managed/shadowed-rule.yaml"
    printf 'id: shadowed-rule\nlanguage: prose\nkind: regex\npatterns:\n  - managed\n  - superset\n' \
        > .weave/patterns/shadowed-rule.yaml
}

managed_sha() { sha256sum "$WV_CONFIG_DIR/quality-patterns/managed/shadowed-rule.yaml" | cut -d' ' -f1; }

test_unrecorded_shadow_prints_the_record_entry() {
    echo "-- an unrecorded shadow names the entry that would record it"
    shadow_fixture
    local err
    err=$("$WV" quality patterns list 2>&1 >/dev/null || true)
    assert_contains "$err" "shadows an available" "the shadow still warns"
    assert_contains "$err" "\"shadowed-rule\": \"$(managed_sha)\"" "the warning prints the record entry with the managed sha256"
}

test_recorded_override_is_quiet_until_managed_changes() {
    echo "-- a recorded override is quiet until the managed rule changes"
    shadow_fixture
    printf '{"patterns": {"shadowed-rule": "%s"}}\n' "$(managed_sha)" > .weave/quality-overrides.json
    local err out
    err=$("$WV" quality patterns list 2>&1 >/dev/null || true)
    assert_not_contains "$err" "shadows an available" "patterns list is quiet on a recorded override"
    out=$("$WV" doctor 2>&1 || true)
    assert_contains "$out" "no managed-rule shadowing detected" "doctor passes a recorded override"

    printf '  - improved\n' >> "$WV_CONFIG_DIR/quality-patterns/managed/shadowed-rule.yaml"
    err=$("$WV" quality patterns list 2>&1 >/dev/null || true)
    assert_contains "$err" "shadows an available" "a changed managed rule warns again"
    assert_contains "$err" "changed since its override was recorded" "the warning says the managed rule changed"
    out=$("$WV" doctor 2>&1 || true)
    assert_contains "$out" "managed rule(s) shadowed by a local copy" "doctor warns again after the managed rule changes"
}

test_unreadable_record_never_silences() {
    echo "-- an unreadable override record silences nothing"
    shadow_fixture
    printf '{"patterns": ' > .weave/quality-overrides.json
    local err
    err=$("$WV" quality patterns list 2>&1 >/dev/null || true)
    assert_contains "$err" "shadows an available" "the shadow warns under a malformed record"
    assert_contains "$err" "cannot be read" "the warning names the unreadable record"
}

test_guide_override_follows_the_same_record() {
    echo "-- guide-shadow: unrecorded warns, recorded passes, changed package guide warns"
    local pkg="$PROJECT_ROOT/scripts/weave_quality/guides/unquoted-expansion.md" out sha
    mkdir -p .weave/guides
    cp "$pkg" .weave/guides/unquoted-expansion.md
    out=$("$WV" doctor 2>&1 || true)
    assert_contains "$out" "shadowing a package guide of the same id: unquoted-expansion" "an unrecorded guide shadow warns"
    sha=$(sha256sum "$pkg" | cut -d' ' -f1)
    printf '{"guides": {"unquoted-expansion": "%s"}}\n' "$sha" > .weave/quality-overrides.json
    out=$("$WV" doctor 2>&1 || true)
    assert_contains "$out" "recorded against the current package guide: unquoted-expansion" "a recorded guide override passes"
    printf '{"guides": {"unquoted-expansion": "%s"}}\n' "$(printf '0%.0s' $(seq 64))" > .weave/quality-overrides.json
    out=$("$WV" doctor 2>&1 || true)
    assert_contains "$out" "unquoted-expansion (package guide changed since the recorded override)" "a record against another package version warns"
}

# ─── Main ─────────────────────────────────────────────────────────────────────

main() {
    echo "test-doctor-pattern-shadow.sh"
    echo ""

    setup_test_env; test_shadowed_rule_warns
    setup_test_env; test_no_local_rule_passes
    setup_test_env; test_no_managed_dir_skips_check
    setup_test_env; test_delegate_failure_never_reports_pass
    setup_test_env; test_malformed_rule_does_not_stop_shadow_detection
    setup_test_env; test_json_mode_carries_the_same_advisory
    setup_test_env; test_invalid_rule_file_is_named
    setup_test_env; test_valid_rule_files_pass
    setup_test_env; test_no_pattern_dir_skips_rule_check
    setup_test_env; test_json_mode_names_the_invalid_rule
    setup_test_env; test_unrecorded_shadow_prints_the_record_entry
    setup_test_env; test_recorded_override_is_quiet_until_managed_changes
    setup_test_env; test_unreadable_record_never_silences
    setup_test_env; test_guide_override_follows_the_same_record

    echo ""
    echo "========================================"
    echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
    echo "========================================"

    [ "$TESTS_FAILED" -eq 0 ] || exit 1
    exit 0
}

main "$@"
