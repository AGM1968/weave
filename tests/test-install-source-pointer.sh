#!/usr/bin/env bash
# A release asset installed over an earlier clone install must not leave the
# source-path pointer naming the old clone (wv-4aad72).
#
# install.sh wrote ~/.config/weave/source-path only when run from a git clone
# and never cleared it. Installing rc20 from the published archive over an
# rc19 clone install left the pointer on rc19: wv doctor and the pre-commit
# advisory reported drift on 41 files against the older code, and doctor's
# advice, wv self-update, would have run rc19's install.sh, a silent
# downgrade. install.sh now clears the pointer on a non-clone install, and
# every reader goes through wv_source_root, which calls a pointer stale when
# INSTALL_PROVENANCE says the running install came from somewhere else.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
export WV_CALL_SOURCE=test
REAL_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi; }

T=$(bash "$REAL_ROOT/scripts/lib/wv-scratch.sh") || exit 1
trap 'rm -rf "$T"' EXIT
mkdir -p "$T/home" "$T/bin" "$T/lib" "$T/config" "$T/clone"
# A private clone with its own Git boundary, never the checkout a gate reads (wv-6900e1).
# shellcheck source=tests/lib/copy-tracked.sh
source "$REAL_ROOT/tests/lib/copy-tracked.sh"
copy_tracked "$REAL_ROOT" "$T/clone" ':!.weave/deltas' || exit 1  # install never reads graph deltas (wv-383313)
git -C "$T/clone" init -q || exit 1
# The release asset: the same files with no .git.
cp -a "$T/clone" "$T/archive" && rm -rf "$T/archive/.git"
CLONE=$(cd "$T/clone" && pwd -P); ARCHIVE=$(cd "$T/archive" && pwd -P)
PTR="$T/config/source-path"

sandbox() {  # sandbox <cmd...> — run with the sandbox's HOME, lib and config
    HOME="$T/home" CLAUDE_CONFIG_DIR="$T/home/.claude" WV_INSTALL_DIR="$T/bin" \
        WV_LIB_DIR="$T/lib" WV_CONFIG_DIR="$T/config" PATH="$T/bin:$PATH" "$@"
}
install_from() {  # install_from <dir> — run that directory's install.sh from it
    (cd "$1" && sandbox bash ./install.sh --no-mcp --no-ast-grep) > "$T/install.log" 2>&1
}
source_root() {  # prints "<rc>|<output>" of wv_source_root
    sandbox bash -c "source '$REAL_ROOT/scripts/lib/wv-config.sh' >/dev/null 2>&1
out=\$(wv_source_root); printf '%s|%s' \"\$?\" \"\$out\""
}
# The self-update stand-ins: a clone installer and the release updater that
# each leave a marker instead of installing. install.sh installs the real
# wv-update into the sandbox bin, which downloads the published release, so the
# stub is written fresh before every self-update: this suite never reaches the
# network.
self_update() {
    rm -f "$T/clone-install-ran" "$T/wv-update-ran"
    printf '#!/usr/bin/env bash\ntouch "%s/wv-update-ran"\n' "$T" > "$T/bin/wv-update"; chmod +x "$T/bin/wv-update"
    (cd "$T" && sandbox "$T/bin/wv" self-update) > "$T/su.log" 2>&1
}
ran() { [ -f "$T/clone-install-ran" ] && echo clone; [ -f "$T/wv-update-ran" ] && echo wv-update; true; }

echo "=== a clone install records its clone ==="
install_from "$T/clone"; rc=$?
check "install from the clone succeeds" "0" "$rc"
[ "$rc" = 0 ] || sed 's/^/      /' "$T/install.log" | tail -20
check "source-path names the clone" "$CLONE" "$(cat "$PTR" 2>/dev/null)"
check "wv_source_root trusts it" "0|$CLONE" "$(source_root)"
# From here the clone's installer only leaves a marker.
cp "$T/clone/install.sh" "$T/clone-install.real.sh"
printf '#!/usr/bin/env bash\ntouch "%s/clone-install-ran"\n' "$T" > "$T/clone/install.sh"
self_update
check "self-update reinstalls from a current clone pointer" "clone" "$(ran)"

echo "=== a release asset installed over it clears the pointer ==="
install_from "$T/archive"; rc=$?
check "install from the archive succeeds" "0" "$rc"
[ "$rc" = 0 ] || sed 's/^/      /' "$T/install.log" | tail -20
[ -f "$PTR" ] && bad "source-path is removed" "still: $(cat "$PTR")" || ok "source-path is removed"
grep -qF -- "Clearing source-path (was $CLONE)" "$T/install.log" \
    && ok "the installer says what it cleared" || bad "the installer says what it cleared" "$(grep -i source-path "$T/install.log")"
check "wv_source_root reports no pointer" "1|" "$(source_root)"
self_update
check "self-update falls back to the release updater, not the old clone" "wv-update" "$(ran)"

echo "=== a stale pointer left by an earlier installer is named, never followed ==="
printf '%s\n' "$CLONE" > "$PTR"   # the state the pre-fix installer left
check "wv_source_root calls it stale and says where the install came from" "2|$CLONE"$'\t'"$ARCHIVE" "$(source_root)"
self_update
check "self-update does not run the stale clone's install.sh" "wv-update" "$(ran)"
grep -qF -- "source-path names $CLONE, but this install came from $ARCHIVE" "$T/su.log" \
    && ok "self-update names the stale pointer" || bad "self-update names the stale pointer" "$(cat "$T/su.log")"
drift=$(sandbox bash -c "source '$REAL_ROOT/scripts/lib/wv-config.sh' >/dev/null 2>&1
if out=\$(_wv_source_drift); then printf 'drift:%s' \"\$out\"; else printf clean; fi")
check "the drift advisory does not compare against the stale clone" "clean" "$drift"
echo '# edited after the archive install' >> "$T/clone/scripts/lib/wv-config.sh"
doctor=$(sandbox bash -c "source '$REAL_ROOT/scripts/lib/wv-config.sh' >/dev/null 2>&1
_doctor_record() { printf '%s|%s|%s\n' \"\$1\" \"\$2\" \"\$3\"; }
eval \"\$(sed -n '/^_doctor_check_install_drift() {/,/^}/p' '$REAL_ROOT/scripts/cmd/wv-cmd-doctor.sh')\"
_doctor_check_install_drift")
[[ "$doctor" == "install drift|warn|stale source-path: it names $CLONE, but this install came from $ARCHIVE"* ]] \
    && ok "doctor names the mismatch instead of counting drift" || bad "doctor names the mismatch instead of counting drift" "$doctor"
[[ "$doctor" != *"self-update"* ]] \
    && ok "doctor does not advise self-update over a stale pointer" || bad "doctor does not advise self-update over a stale pointer" "$doctor"

echo "=== reinstalling from the clone makes the pointer current again ==="
cp "$T/clone-install.real.sh" "$T/clone/install.sh"
install_from "$T/clone"; rc=$?
check "install from the clone succeeds" "0" "$rc"
check "wv_source_root trusts the clone again" "0|$CLONE" "$(source_root)"

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
