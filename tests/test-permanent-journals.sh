#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# Permanent journals (wv-5b58b5): the attempt journal and hook observations can
# be switched on from config.env without breaking isolation or evidence.
#
# This suite proves, with a scratch HOME (its own config.env) and scratch graphs:
#   - inside a suite the user's config.env cannot switch either journal on, and
#     an inherited path that is the user's own is dropped; a suite's own path
#     is kept;
#   - an exported journal path beats config.env outside a suite (E5 captures
#     and the policy suites keep their own journals);
#   - config.env alone switches the attempt journal on for wv calls and hook
#     observations on for a hook, which reads no config.env of its own;
#   - both journals rotate at their size bound through wv_log_rotate, an
#     evidence journal never does, and the journal scan reads only the call's
#     own window (a planted verdict before the call is not counted);
#   - wv_now us takes date's answer when it is well formed.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WV="$ROOT/scripts/wv"
LIB="$ROOT/scripts/lib"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
TMP=$(mktemp -d /tmp/wv-permanent-journals-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

H="$TMP/home"; mkdir -p "$H/.config/weave" "$TMP/out"
UJ="$TMP/out/user-attempts.jsonl"; UO="$TMP/out/user-observations.jsonl"
printf 'WV_ATTEMPT_JOURNAL="%s"\nWV_HOOK_OBSERVATIONS="%s"\n' "$UJ" "$UO" > "$H/.config/weave/config.env"
R="$TMP/repo"; mkdir -p "$R"
git -C "$R" init -q . && git -C "$R" config user.email t@t && git -C "$R" config user.name t
# base: a wv call with the scratch HOME and its default config dir (not
# exported), a pinned hot zone, and nothing else from this shell's journals.
base() { (cd "$R" && env -u WV_ATTEMPT_JOURNAL -u WV_HOOK_OBSERVATIONS -u WV_CONFIG_DIR -u WV_EVIDENCE_MODE \
    HOME="$H" WEAVE_DIR="$R/.weave" WV_HOT_ZONE="$TMP/hot" "$@"); }
base env -u WV_TEST_SUITE "$WV" init >/dev/null 2>&1
rm -f "$UJ" "$UO"   # init ran outside a suite, so the config journaled it
rows() { [ -f "$1" ] && wc -l < "$1" | tr -d ' ' || echo 0; }

echo "=== inside a suite ==="
base "$WV" status >/dev/null 2>&1
[ "$(rows "$UJ")" = 0 ] && ok "the user's config.env cannot switch the attempt journal on in a suite" ||
  bad "config.env switched the journal on in a suite" "$(rows "$UJ") rows in $UJ"
base env WV_ATTEMPT_JOURNAL="$UJ" "$WV" status >/dev/null 2>&1
[ "$(rows "$UJ")" = 0 ] && ok "an inherited path that is the user's own is dropped in a suite" ||
  bad "an inherited user journal was written by a suite" "$(rows "$UJ") rows"
SJ="$TMP/out/suite-own.jsonl"
base env WV_ATTEMPT_JOURNAL="$SJ" "$WV" status >/dev/null 2>&1
[ "$(rows "$SJ")" -ge 2 ] && ok "a suite's own journal path is kept" || bad "a suite's own path was dropped" "$(rows "$SJ") rows"
out=$(base bash -c ". '$LIB/wv-config.sh'; printf '%s' \"\${WV_HOOK_OBSERVATIONS-}\"")
[ -z "$out" ] && ok "inside a suite the loader resolves no hook observations path from config.env" ||
  bad "the loader resolved a hook path in a suite" "$out"

echo "=== inside a suite with its own config dir (wv-271ba4) ==="
# A gate that loaded the user's config.env exports their journal paths into a
# suite that names its own WV_CONFIG_DIR (tests/test-attempt-journal.sh).
C="$TMP/chosen"; mkdir -p "$C"; : > "$C/config.env"
base env WV_CONFIG_DIR="$C" WV_ATTEMPT_JOURNAL="$UJ" "$WV" status >/dev/null 2>&1
[ "$(rows "$UJ")" = 0 ] && ok "an inherited user journal is dropped when the suite chose a config dir" ||
  bad "a suite with its own config dir wrote the user's journal" "$(rows "$UJ") rows"
out=$(base env WV_CONFIG_DIR="$C" WV_HOOK_OBSERVATIONS="$UO" bash -c ". '$LIB/wv-config.sh'; printf '%s' \"\${WV_HOOK_OBSERVATIONS-}\"")
[ -z "$out" ] && ok "the same holds for the hook observations path" || bad "an inherited user observations path survived" "$out"
CJ="$TMP/out/chosen-own.jsonl"; C2="$TMP/chosen2"; mkdir -p "$C2"
printf 'WV_ATTEMPT_JOURNAL="%s"\n' "$CJ" > "$C2/config.env"
base env WV_CONFIG_DIR="$C2" WV_ATTEMPT_JOURNAL="$UJ" "$WV" status >/dev/null 2>&1
[ "$(rows "$CJ")" -ge 2 ] && [ "$(rows "$UJ")" = 0 ] && ok "the chosen config.env's own journal applies instead" ||
  bad "the chosen config's journal did not apply" "chosen $(rows "$CJ") rows, user $(rows "$UJ") rows"
SJ2="$TMP/out/suite-own-chosen.jsonl"
base env WV_CONFIG_DIR="$C" WV_ATTEMPT_JOURNAL="$SJ2" "$WV" status >/dev/null 2>&1
[ "$(rows "$SJ2")" -ge 2 ] && ok "a suite's own journal path is kept with a chosen config dir" ||
  bad "a suite's own path was dropped with a chosen config dir" "$(rows "$SJ2") rows"

echo "=== the gates clear the journals before a suite (wv-271ba4) ==="
# The frozen runner gives a suite a private HOME, so the suite-side rule above
# cannot recognise the user's journal there; the gate that exported it must
# clear it. Every site that clears the call log clears both journals too,
# until wv-217521 declares the list once.
gate_sites=$(grep -n -- '-u WV_CALL_LOG' "$ROOT/scripts/lib/wv-gate-pool.sh" "$ROOT/scripts/hooks/pre-commit-weave.sh")
missing=$(grep -v -- '-u WV_ATTEMPT_JOURNAL -u WV_HOOK_OBSERVATIONS' <<< "$gate_sites" || true)
[ -n "$gate_sites" ] && [ -z "$missing" ] && ok "every gate site that clears the call log clears both journals ($(wc -l <<< "$gate_sites" | tr -d ' ') sites)" ||
  bad "a gate site clears the call log but not the journals" "${missing:-no gate site found}"

echo "=== outside a suite ==="
base env -u WV_TEST_SUITE "$WV" status >/dev/null 2>&1
[ "$(rows "$UJ")" -ge 2 ] && ok "config.env alone switches the attempt journal on" ||
  bad "config.env did not switch the journal on" "$(rows "$UJ") rows"
EJ="$TMP/out/explicit.jsonl"; before=$(rows "$UJ")
base env -u WV_TEST_SUITE WV_ATTEMPT_JOURNAL="$EJ" "$WV" status >/dev/null 2>&1
[ "$(rows "$EJ")" -ge 2 ] && [ "$(rows "$UJ")" = "$before" ] &&
  ok "an exported journal path beats config.env (and the user's journal gets nothing)" ||
  bad "config.env overrode an exported journal" "explicit=$(rows "$EJ") user=$(rows "$UJ") (was $before)"
# A hook: hook-common loads no config.env, so the observer resolves it.
base env -u WV_TEST_SUITE bash -c "
  _HC_LIB_DIR='$LIB'; . '$LIB/wv-resolve-runtime.sh' 2>/dev/null; . '$LIB/wv-hook-observe.sh'
  _hc_observe edit_requires_active_node allow" >/dev/null 2>&1
[ "$(rows "$UO")" = 1 ] && jq -e '.format == "weave.hook-observation.v1" and .rule == "edit_requires_active_node"' "$UO" >/dev/null 2>&1 &&
  ok "a hook records an observation when only config.env names the path" ||
  bad "the hook wrote no observation from config.env" "$(cat "$UO" 2>/dev/null)"
EO="$TMP/out/explicit-obs.jsonl"
base env -u WV_TEST_SUITE WV_HOOK_OBSERVATIONS="$EO" bash -c "
  . '$LIB/wv-resolve-runtime.sh' 2>/dev/null; . '$LIB/wv-hook-observe.sh'; _hc_observe edit_requires_active_node deny" >/dev/null 2>&1
[ "$(rows "$EO")" = 1 ] && [ "$(rows "$UO")" = 1 ] && ok "an exported observations path beats config.env" ||
  bad "config.env overrode the exported observations path" "explicit=$(rows "$EO") user=$(rows "$UO")"

echo "=== rotation and the scan window ==="
RJ="$TMP/out/rot.jsonl"; head -c 4096 /dev/zero | tr '\0' 'x' > "$RJ"; echo >> "$RJ"
base env WV_ATTEMPT_JOURNAL="$RJ" WV_ATTEMPT_JOURNAL_MAX_BYTES=1024 "$WV" status >/dev/null 2>&1
[ -f "$RJ.1" ] && [ "$(wc -c < "$RJ.1")" -gt 4000 ] && [ "$(rows "$RJ")" -ge 2 ] &&
  ok "the attempt journal rotates past its bound, the call's rows land in the new file" ||
  bad "the attempt journal did not rotate" "$(ls -la "$TMP"/out/rot.* 2>&1)"
VJ="$TMP/out/evidence.jsonl"; head -c 4096 /dev/zero | tr '\0' 'x' > "$VJ"; echo >> "$VJ"
base env WV_ATTEMPT_JOURNAL="$VJ" WV_ATTEMPT_JOURNAL_MAX_BYTES=1024 WV_EVIDENCE_MODE=1 "$WV" status >/dev/null 2>&1
[ ! -f "$VJ.1" ] && [ "$(wc -c < "$VJ")" -gt 4000 ] && ok "an evidence journal is never rotated" ||
  bad "an evidence journal was rotated" "$(ls -la "$TMP"/out/evidence* 2>&1)"
RO="$TMP/out/rot-obs.jsonl"; head -c 4096 /dev/zero | tr '\0' 'x' > "$RO"; echo >> "$RO"
base env WV_HOOK_OBSERVATIONS="$RO" WV_HOOK_OBSERVATIONS_MAX_BYTES=1024 bash -c "
  . '$LIB/wv-resolve-runtime.sh' 2>/dev/null; . '$LIB/wv-hook-observe.sh'; _hc_observe edit_requires_active_node allow" >/dev/null 2>&1
[ -f "$RO.1" ] && [ "$(rows "$RO")" = 1 ] && ok "hook observations rotate past their bound" ||
  bad "hook observations did not rotate" "$(ls -la "$TMP"/out/rot-obs* 2>&1)"
out=$(bash -c ". '$LIB/wv-resolve-runtime.sh' 2>/dev/null
  wv_log_over_bound 10 5 && printf a; wv_log_over_bound 5 5 || printf b; wv_log_over_bound 10 0 || printf c
  wv_log_over_bound 10 x || printf d; wv_log_over_bound '' 5 || printf e")
[ "$out" = abcde ] && ok "wv_log_over_bound: past the bound only; 0 or a non-number is no bound" || bad "wv_log_over_bound" "$out"
# A verdict for this call id planted before the call starts is outside its window.
WJ="$TMP/out/window.jsonl"; CID="permanent-journals-window-call"
printf '{"event":"policy_verdict","call_id":"%s","rule":"close_tests_not_red"}\n' "$CID" > "$WJ"
base env WV_ATTEMPT_JOURNAL="$WJ" WV_CALL_ID="$CID" "$WV" status >/dev/null 2>&1
state=$(jq -r 'select(.event == "call_completed" and .call_id == "'"$CID"'") | .policy.state' "$WJ" | tail -1)
reason=$(jq -r 'select(.event == "call_completed" and .call_id == "'"$CID"'") | .policy.reason' "$WJ" | tail -1)
case "$reason" in *"disagree"*) bad "a verdict before the call's start was counted as the call's own" "$state: $reason" ;;
  "") bad "the windowed call left no call_completed" "$(tail -2 "$WJ")" ;;
  *) ok "the journal scan reads only the call's own window ($state)" ;; esac

echo "=== wv_now ==="
mkdir -p "$TMP/stub"; printf '#!/bin/sh\necho 1700000000.123456\n' > "$TMP/stub/date"; chmod +x "$TMP/stub/date"
out=$(PATH="$TMP/stub:$PATH" bash -c ". '$LIB/wv-resolve-runtime.sh' 2>/dev/null; wv_now us")
[ "$out" = 1700000000.123456 ] && ok "wv_now us takes date's well-formed answer (a stub steers it)" ||
  bad "wv_now us ignored date's answer" "$out"

echo ""
echo "Results: $pass/$run passed"
[ "$pass" = "$run" ]
