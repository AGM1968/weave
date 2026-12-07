#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# wv update applies or refuses every argument it is given (wv-51605f).
#
# The parser had no default branch: an option it did not know was skipped with
# its value, and only --metadata/--metadata-file had a space-separated form. So
# 'wv update <id> --text "new"' dropped the text, and alongside any =-form
# option it printed the success line: a text correction reported as applied
# reached the GitHub projection stale. Every value option now takes both forms,
# and an unknown argument fails the command before anything is written.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WV="$ROOT/scripts/wv"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
TMP=$(mktemp -d /tmp/wv-update-args-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

R="$TMP/repo"; mkdir -p "$R" "$TMP/cfg"
git -C "$R" init -q . && git -C "$R" config user.email t@t && git -C "$R" config user.name t
w() { (cd "$R" && WEAVE_DIR="$R/.weave" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" "$WV" "$@"); }
DB="$TMP/hot/brain.db"
w init >/dev/null 2>&1
id=$(w add "original text" --standalone 2>/dev/null | grep -oE 'wv-[a-f0-9]{6}' | sed -n 1p)
[ -n "$id" ] && ok "fixture node created" || bad "fixture node created"
col() { sqlite3 "$DB" "SELECT COALESCE($1,'') FROM nodes WHERE id='$id';"; }

echo "=== the space-separated form applies ==="
out=$(w update "$id" --text "spaced text" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(col text)" = "spaced text" ] && ok "--text <value>" || bad "--text <value>" "rc=$rc text=$(col text) $out"
out=$(w update "$id" --status blocked 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(col status)" = "blocked" ] && ok "--status <value>" || bad "--status <value>" "rc=$rc status=$(col status) $out"
out=$(w update "$id" --alias spaced-alias 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(col alias)" = "spaced-alias" ] && ok "--alias <value>" || bad "--alias <value>" "rc=$rc alias=$(col alias) $out"
out=$(w update "$id" --text "mixed text" --metadata='{"k":1}' 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(col text)" = "mixed text" ] && [ "$(col "json_extract(metadata,'\$.k')")" = 1 ] &&
    ok "a space form beside an =-form both apply" || bad "a space form beside an =-form both apply" "rc=$rc text=$(col text) $out"
w update "$id" --metadata='{"drop_me":1}' >/dev/null 2>&1
out=$(w update "$id" --remove-key drop_me 2>&1); rc=$?
[ "$rc" = 0 ] && [ -z "$(col "json_extract(metadata,'\$.drop_me')")" ] && ok "--remove-key <key>" || bad "--remove-key <key>" "rc=$rc $out"
out=$(w update "$id" --text=equals-text --status=todo 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(col text)" = "equals-text" ] && [ "$(col status)" = "todo" ] &&
    ok "the =-forms still apply" || bad "the =-forms still apply" "rc=$rc $out"

echo "=== nothing is dropped silently ==="
before=$(col "text||'|'||status||'|'||metadata")
out=$(w update "$id" --bogus-flag x --metadata='{"k":2}' 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$(col "text||'|'||status||'|'||metadata")" = "$before" ] && [[ "$out" == *"--bogus-flag"* ]] &&
    ok "an unknown option fails, names itself, and writes nothing" || bad "an unknown option fails, names itself, and writes nothing" "rc=$rc $out"
out=$(w update "$id" --metadata='{"k":3}' stray-word 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$(col "text||'|'||status||'|'||metadata")" = "$before" ] && [[ "$out" == *"stray-word"* ]] &&
    ok "a stray positional fails and writes nothing" || bad "a stray positional fails and writes nothing" "rc=$rc $out"
out=$(w update "$id" --text 2>&1); rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"--text requires"* ]] &&
    ok "a value option with no value fails" || bad "a value option with no value fails" "rc=$rc $out"
out=$(w update "$id" --text --status=todo 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$(col text)" = "equals-text" ] &&
    ok "a value option does not swallow the next option as its value" || bad "a value option does not swallow the next option as its value" "rc=$rc text=$(col text) $out"

echo "=== rejected writes are not reported as applied ==="
w update "$id" --metadata='{"hold":true}' >/dev/null 2>&1
# Reject the requested changes, not lineage bookkeeping during sync: otherwise
# a later sync failure can accidentally hide the unchecked write (wv-ccd364).
sqlite3 "$DB" "CREATE TRIGGER test_update_refused BEFORE UPDATE ON nodes
    WHEN OLD.id='$id' AND (NEW.text IS NOT OLD.text OR
        json_extract(NEW.metadata,'$.hold') IS NOT json_extract(OLD.metadata,'$.hold'))
    BEGIN SELECT RAISE(ABORT, 'simulated write failure'); END;"
out=$(w update "$id" --text='rejected text' 2>&1); rc=$?
[ "$rc" != 0 ] && [[ "$out" != *"Updated:"* ]] && [ "$(col text)" = "equals-text" ] &&
    ok "a rejected text write fails without reporting success" || bad "a rejected text write fails without reporting success" "rc=$rc $out"
out=$(w update "$id" --metadata='{"hold":false}' --echo 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$(col "json_extract(metadata,'$.hold')")" = 1 ] &&
    ok "a rejected metadata write fails with --echo" || bad "a rejected metadata write fails with --echo" "rc=$rc $out"
out=$(w update "$id" --remove-key=hold 2>&1); rc=$?
[ "$rc" != 0 ] && [[ "$out" != *"Removed metadata key"* ]] && [ "$(col "json_extract(metadata,'$.hold')")" = 1 ] &&
    ok "a rejected key removal fails without reporting success" || bad "a rejected key removal fails without reporting success" "rc=$rc $out"
sqlite3 "$DB" "DROP TRIGGER test_update_refused;"
out=$(w update "$id" --text='persisted text' --metadata='{"hold":false}' 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(col text)" = "persisted text" ] && [ "$(col "json_extract(metadata,'$.hold')")" = 0 ] &&
    ok "an ordinary update persists after the failure is removed" || bad "an ordinary update persists after the failure is removed" "rc=$rc $out"

# --remove-key wrote and returned mid-parse, so every other flag was dropped
# with exit 0 (wv-bc5b55): it now joins the one validated UPDATE.
echo "=== --remove-key composes with every other write flag ==="
mk() { w update "$id" --metadata="$1" >/dev/null 2>&1; }
mk '{"claimed_by":"x"}'; w update "$id" --status=active >/dev/null 2>&1
out=$(w update "$id" --status=todo --remove-key=claimed_by 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(col status)" = "todo" ] && [ -z "$(col "json_extract(metadata,'\$.claimed_by')")" ] &&
    ok "--status before --remove-key both apply" || bad "--status before --remove-key both apply" "rc=$rc status=$(col status) $out"
mk '{"r1":1,"r2":2}'
out=$(w update "$id" --remove-key=r1 --remove-key r2 --status=blocked --text='composed text' 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(col status)" = "blocked" ] && [ "$(col text)" = "composed text" ] &&
    [ -z "$(col "json_extract(metadata,'\$.r1')")$(col "json_extract(metadata,'\$.r2')")" ] &&
    ok "two removals, then --status and --text, all apply" || bad "two removals, then --status and --text, all apply" "rc=$rc $out"
mk '{"r3":3}'
out=$(w update "$id" --remove-key=r3 --metadata='{"added":1}' 2>&1); rc=$?
[ "$rc" = 0 ] && [ -z "$(col "json_extract(metadata,'\$.r3')")" ] && [ "$(col "json_extract(metadata,'\$.added')")" = 1 ] &&
    ok "a removal and a --metadata patch both apply" || bad "a removal and a --metadata patch both apply" "rc=$rc $out"
mk '{"r4":4}'
before=$(col "text||'|'||status||'|'||metadata")
out=$(w update "$id" --remove-key=r4 --bogus-after 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$(col "text||'|'||status||'|'||metadata")" = "$before" ] && [[ "$out" == *"--bogus-after"* ]] &&
    ok "an unknown option after --remove-key fails and writes nothing" || bad "an unknown option after --remove-key fails and writes nothing" "rc=$rc $out"
out=$(w update "$id" --remove-key=r4 --metadata='{"r4":5}' 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$(col "text||'|'||status||'|'||metadata")" = "$before" ] && [[ "$out" == *"'r4'"* ]] &&
    ok "a key both patched and removed is refused by name" || bad "a key both patched and removed is refused by name" "rc=$rc $out"
out=$(w update "$id" --remove-key=r4 --status=not-a-status 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$(col "json_extract(metadata,'\$.r4')")" = 4 ] &&
    ok "a removal is not written when another flag is invalid" || bad "a removal is not written when another flag is invalid" "rc=$rc $out"
out=$(printf '%s' "[{\"id\":\"$id\",\"remove-keys\":[\"r4\"],\"status\":\"not-a-status\"}]" | w bulk-update 2>&1); rc=$?
[ "$rc" != 0 ] && [ "$(col "json_extract(metadata,'\$.r4')")" = 4 ] &&
    ok "bulk-update: a removal is not written when the item's other fields fail" || bad "bulk-update: a removal is not written when the item's other fields fail" "rc=$rc $out"
out=$(printf '%s' "[{\"id\":\"$id\",\"remove-keys\":[\"r4\"],\"status\":\"todo\"}]" | w bulk-update 2>&1); rc=$?
[ "$rc" = 0 ] && [ -z "$(col "json_extract(metadata,'\$.r4')")" ] && [ "$(col status)" = "todo" ] &&
    ok "bulk-update: remove-keys and status apply together" || bad "bulk-update: remove-keys and status apply together" "rc=$rc $out"

echo "=== an id the live graph lacks is refused, never reported updated (wv-1aed7f) ==="
# An UPDATE matching no row is not an SQLite error, so every form below once
# exited 0 with the success line and stored nothing: after a load that missed a
# node, that was a silently lost write (wv-bb8255).
absent=wv-0000a1
nodes() { sqlite3 "$DB" "SELECT COUNT(*) FROM nodes;"; }
n0=$(nodes); real0=$(col "text||'|'||status||'|'||metadata")
for form in "--metadata={\"k\":1}" "--status=todo" "--text=t" "--alias=a" "--remove-key=k" "--kind=task"; do
    out=$(w update "$absent" "$form" 2>&1); rc=$?
    [ "$rc" != 0 ] && [[ "$out" == *"$absent not found"* ]] && [[ "$out" != *"Updated"* ]] && [ "$(nodes)" = "$n0" ] &&
        ok "update $form on an absent id fails and writes nothing" || bad "update $form on an absent id fails and writes nothing" "rc=$rc $out"
done
out=$(w touch "$absent" --metadata='{"k":1}' 2>&1); rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"$absent not found"* ]] && [ "$(nodes)" = "$n0" ] &&
    ok "touch on an absent id fails on stderr and writes nothing" || bad "touch on an absent id fails on stderr and writes nothing" "rc=$rc $out"
[ "$(col "text||'|'||status||'|'||metadata")" = "$real0" ] &&
    ok "the real node is untouched by the refused writes" || bad "the real node is untouched by the refused writes"
out=$(w touch "$id" --metadata='{"touched":1}' 2>&1); rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && [ "$(col "json_extract(metadata,'\$.touched')")" = 1 ] &&
    ok "touch on a live id stays silent and writes" || bad "touch on a live id stays silent and writes" "rc=$rc $out"
out=$(w update "$absent" --help 2>&1); rc=$?
[ "$rc" = 0 ] && [[ "$out" == *"Usage"* || "$out" == *"usage"* ]] &&
    ok "--help still answers for any id" || bad "--help still answers for any id" "rc=$rc $(printf '%s' "$out" | sed -n '1,2p')"

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
