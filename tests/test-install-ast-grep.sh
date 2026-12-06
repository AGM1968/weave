#!/bin/bash
# test-install-ast-grep.sh — installer must not download optional ast-grep by default.

set -euo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"

RED='\033[0;31m'
GREEN='\033[0;32m'
NC='\033[0m'

TESTS_RUN=0
TESTS_PASSED=0

assert_equals() {
    local expected="$1" actual="$2" msg="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if [ "$expected" = "$actual" ]; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        echo -e "${GREEN}✓${NC} $msg"
    else
        echo -e "${RED}✗${NC} $msg"
        echo "  expected: $expected"
        echo "  actual:   $actual"
    fi
}

assert_contains() {
    local haystack="$1" needle="$2" msg="$3"
    TESTS_RUN=$((TESTS_RUN + 1))
    if [[ "$haystack" == *"$needle"* ]]; then
        TESTS_PASSED=$((TESTS_PASSED + 1))
        echo -e "${GREEN}✓${NC} $msg"
    else
        echo -e "${RED}✗${NC} $msg"
        echo "  expected to contain: $needle"
    fi
}

make_stub() {
    local dir="$1" name="$2"
    cat > "$dir/$name" <<'SH'
#!/bin/bash
echo "$0 $*" >> "$WV_STUB_LOG"
exit 99
SH
    chmod +x "$dir/$name"
}

echo "=== Install ast-grep opt-in tests ==="

tmp=$(bash "$PROJECT_ROOT/scripts/lib/wv-scratch.sh")
trap 'rm -rf "$tmp"' EXIT

# Install current tracked bytes from a private source, including its own Git
# discovery boundary: describe --dirty refreshes an index even with optional
# locks disabled (wv-6900e1).
mkdir -p "$tmp/src"
# shellcheck source=tests/lib/copy-tracked.sh
source "$PROJECT_ROOT/tests/lib/copy-tracked.sh"
# Install never reads graph deltas, ~90% of the tracked files (wv-383313).
copy_tracked "$PROJECT_ROOT" "$tmp/src" ':!.weave/deltas' || { echo "could not copy the tracked tree into $tmp/src"; exit 1; }
git -C "$tmp/src" init -q
PROJECT_ROOT="$tmp/src"
cd "$PROJECT_ROOT"

stub_bin="$tmp/bin"
install_dir="$tmp/install-bin"
lib_dir="$tmp/lib"
config_dir="$tmp/config"
home_dir="$tmp/home"
mkdir -p "$stub_bin" "$install_dir" "$lib_dir" "$config_dir" "$home_dir/.claude"
mkdir -p "$lib_dir/weave_quality/default_patterns"
touch "$lib_dir/weave_quality/default_patterns/prose-casual-register.yaml"
touch "$lib_dir/weave_quality/default_patterns/prose-number-free-verification.yaml"

make_stub "$stub_bin" cargo
make_stub "$stub_bin" curl
make_stub "$stub_bin" unzip
# No python3 link of its own: under the fixed PATH below a Mac finds Apple's
# /usr/bin/python3 3.9 (Mac run 45343700542), and install.sh's python floor
# (wv-892318) puts a python >= 3.11 first. WV_PYTHON names the caller's, as a
# Mac with no Homebrew python would.
export WV_PYTHON
WV_PYTHON=$(command -v python3)

export WV_STUB_LOG="$tmp/stub.log"
touch "$WV_STUB_LOG"

PATH="$stub_bin:/usr/bin:/bin" \
HOME="$home_dir" \
WV_INSTALL_DIR="$install_dir" \
WV_LIB_DIR="$lib_dir" \
WV_CONFIG_DIR="$config_dir" \
SKIP_AST_GREP=0 \
"$BASH" "$PROJECT_ROOT/install.sh" --no-mcp >"$tmp/default.out" 2>&1 || {
    # Show why: a Mac run printed only rc=1 (wv-586cc3).
    rc=$?
    echo "default install exited $rc; its output (last 40 lines):"
    tail -40 "$tmp/default.out"
    exit 1
}

default_out=$(cat "$tmp/default.out")
default_calls=$(cat "$WV_STUB_LOG")

assert_contains "$default_out" "no download attempted" "default install reports ast-grep skipped without download"
assert_contains "$default_out" "wv init-repo --update" "install names required existing-repo refresh"
assert_equals "" "$default_calls" "default install does not call cargo/curl/unzip for ast-grep"
assert_equals "false" "$([ -e "$lib_dir/weave_quality/default_patterns/prose-casual-register.yaml" ] && echo true || echo false)" "default install prunes renamed built-in rule"
assert_equals "false" "$([ -e "$lib_dir/weave_quality/default_patterns/prose-number-free-verification.yaml" ] && echo true || echo false)" "default install prunes withdrawn built-in rule"
assert_equals "true" "$([ -e "$lib_dir/weave_quality/default_patterns/prose-register-review.yaml" ] && echo true || echo false)" "default install adds neutrally named replacement rule"

: > "$WV_STUB_LOG"
set +e
PATH="$stub_bin:/usr/bin:/bin" \
HOME="$home_dir" \
WV_INSTALL_DIR="$install_dir" \
WV_LIB_DIR="$lib_dir" \
WV_CONFIG_DIR="$config_dir" \
"$BASH" "$PROJECT_ROOT/install.sh" --no-mcp --with-ast-grep >"$tmp/optin.out" 2>&1
rc=$?
set -e

optin_out=$(cat "$tmp/optin.out")
optin_calls=$(cat "$WV_STUB_LOG")

assert_equals "0" "$rc" "explicit ast-grep install failure remains non-fatal"
assert_contains "$optin_out" "explicit install" "opt-in install advertises explicit ast-grep mode"
assert_contains "$optin_calls" "cargo install ast-grep" "opt-in install may call cargo"

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_PASSED" -eq "$TESTS_RUN" ]
