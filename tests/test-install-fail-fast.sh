#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# install.sh fails fast over a CLI it would leave broken (wv-7cbef3).
#
# install.sh exited 0 after installing a scripts/wv that sources a library its
# own file lists never installed (wv-ready-facts.sh, wv-2927bb); every installed
# wv command then failed. Owner ruling: before copying anything, install checks
# that every library the CLI sources is in both lists and refuses, naming each
# missing entry; after the copy it runs the installed wv once and exits nonzero
# when it cannot start. tests/test-install-asset-parity.sh is the second line.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
REAL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi; }

T=$(bash "$REAL_ROOT/scripts/lib/wv-scratch.sh") || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/bin" "$T/lib" "$T/config" "$T/src"
# Private source with its own Git boundary, never the checkout a gate reads (wv-6900e1).
# shellcheck source=tests/lib/copy-tracked.sh
source "$REAL_ROOT/tests/lib/copy-tracked.sh"
copy_tracked "$REAL_ROOT" "$T/src" ':!.weave/deltas' || exit 1  # install never reads graph deltas (wv-383313)
git -C "$T/src" init -q || exit 1
SRC="$T/src"
cp "$SRC/install.sh" "$T/install.good.sh"

install_with() {  # install_with <installer> — run it from $SRC into the sandbox
    (cd "$SRC" && HOME="$T/home" CLAUDE_CONFIG_DIR="$T/home/.claude" WV_INSTALL_DIR="$T/bin" \
        WV_LIB_DIR="$T/lib" WV_CONFIG_DIR="$T/config" bash "$1" --no-mcp --no-ast-grep) > "$T/install.log" 2>&1
}
installed_runs() {
    HOME="$T/home" WV_LIB_DIR="$T/lib" WV_CONFIG_DIR="$T/config" "$T/bin/wv" --version >/dev/null 2>&1 \
        && echo runs || echo broken
}
# Each file through the sourced sha256sum function (GNU or BSD); xargs would run
# a sha256sum binary macOS lacks.
tree_sum() {
    local f
    while IFS= read -r -d '' f; do sha256sum "$f"; done < <(find "$T/bin" "$T/lib" "$T/config" -type f -print0 | sort -z) | sha256sum
}

echo "=== a good installer installs a CLI that runs ==="
install_with "$SRC/install.sh"; rc=$?
check "install.sh succeeds" "0" "$rc"
[ "$rc" = 0 ] || sed 's/^/      /' "$T/install.log" | tail -20
check "the installed wv runs" "runs" "$(installed_runs)"

echo "=== a missing list entry refuses before anything is copied ==="
# Drop one entry from each list: the local one for a library scripts/wv sources
# directly, and the download one for an autoloaded command module. The
# installer's lines hold a literal $REPO, so the patterns are single-quoted.
# shellcheck disable=SC2016
sed -e '\#install_file ./scripts/lib/wv-ready-facts.sh #d' \
    -e '\#download_file "$REPO/scripts/cmd/wv-cmd-gate.sh" #d' "$T/install.good.sh" > "$SRC/install.sh"
before=$(tree_sum)
install_with "$SRC/install.sh"; rc=$?
check "install refuses (nonzero)" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
if grep -q 'scripts/lib/wv-ready-facts.sh is not in the local list' "$T/install.log"; then
    ok "the refusal names the missing local entry"
else bad "the refusal names the missing local entry" "$(tail -5 "$T/install.log")"; fi
if grep -q 'scripts/cmd/wv-cmd-gate.sh is not in the download list' "$T/install.log"; then
    ok "the refusal names the missing download entry"
else bad "the refusal names the missing download entry" "$(tail -5 "$T/install.log")"; fi
check "the existing install is byte-identical" "$before" "$(tree_sum)"
check "the existing install still runs" "runs" "$(installed_runs)"

echo "=== a copy that leaves the CLI unable to start fails the install ==="
# The lists still name the library, but the copy lands beside it, so the check
# passes and only the smoke run of the installed wv can see the break.
# shellcheck disable=SC2016  # a literal $LIB_DIR in the installer's text
sed -e 's#"\$LIB_DIR/lib/wv-ready-facts.sh"#"$LIB_DIR/lib/wv-ready-facts.sh.misplaced"#' \
    "$T/install.good.sh" > "$SRC/install.sh"
rm -f "$T/lib/lib/wv-ready-facts.sh"
install_with "$SRC/install.sh"; rc=$?
check "install exits nonzero" "1" "$([ "$rc" -ne 0 ] && echo 1 || echo 0)"
if grep -q 'the installed wv cannot start' "$T/install.log" && grep -q 'wv-ready-facts.sh' "$T/install.log"; then
    ok "the failure is named, with the CLI's own error"
else bad "the failure is named, with the CLI's own error" "$(tail -8 "$T/install.log")"; fi
if grep -q 'Installation Complete' "$T/install.log"; then
    bad "no success is reported" "the log still says Installation Complete"
else ok "no success is reported"; fi

echo "=== the pre-copy check costs under a second ==="
cp "$T/install.good.sh" "$SRC/install.sh"
fn=$(sed -n '/^check_install_lists() {/,/^}/p' "$SRC/install.sh")
# wv_now ms, not date +%s%N: BSD date prints %N as a literal N (wv-99f296).
ms=$(cd "$SRC" && RED='' NC='' WV_INSTALLER_PATH="$SRC/install.sh" bash -c "$fn"'
    . "$1/scripts/lib/wv-resolve-runtime.sh" || exit 8
    s=$(wv_now ms); check_install_lists || exit 9; e=$(wv_now ms); echo $(( e - s ))' _ "$REAL_ROOT")
rc=$?
check "the check passes on the shipped tree" "0" "$rc"
if [ "$rc" = 0 ] && [ "$ms" -lt 1000 ]; then ok "the check took ${ms}ms"; else bad "the check costs under a second" "took ${ms}ms (rc $rc)"; fi

echo ""
echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
