#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# Call-log operation normalization.
#
# An operation name is not a secret; an unrecognized first argument may be. The
# set of names that are not secret is exactly the dispatch table, and the
# capability registry already declares it. A separate allowlist inside scripts/wv
# claimed to be that set and was not: cutover and repo-class were dispatched for
# months while every call line recorded <redacted:N>, which is how the E1
# denominator came to be missing two mutating commands.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
WV="$ROOT/scripts/wv"

RED='\033[0;31m'; GREEN='\033[0;32m'; NC='\033[0m'
run=0; pass=0
ok() { run=$((run+1)); pass=$((pass+1)); echo -e "  ${GREEN}✓${NC} $1"; }
bad() { run=$((run+1)); echo -e "  ${RED}✗${NC} $1"; [ -n "${2:-}" ] && echo "      $2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi; }

TEST_DIR=$(mktemp -d /tmp/wv-telemetry-norm-XXXXXX)
trap 'rm -rf "$TEST_DIR"' EXIT
export WEAVE_DIR="$TEST_DIR/.weave"
export WV_HOT_ZONE="$TEST_DIR/hot"
export WV_CONFIG_DIR="$TEST_DIR/config"; mkdir -p "$WV_CONFIG_DIR"
export WV_CALL_LOG="$TEST_DIR/calls.jsonl"
cd "$TEST_DIR" || exit 1
git init -q . >/dev/null 2>&1
git config user.email test@test.com; git config user.name Test; git config commit.gpgsign false
"$WV" init >/dev/null 2>&1

echo "=== call-log operation normalization ==="

logged() { tail -1 "$WV_CALL_LOG" | jq -r '.cmd'; }

for op in cutover repo-class quality trails breadcrumbs; do
    "$WV" "$op" --help >/dev/null 2>&1
    check "$op logs as itself, not a redaction" "wv $op" "$(logged)"
done

"$WV" definitely-not-a-command >/dev/null 2>&1
check "an unknown first argument is still redacted" "wv <redacted:24>" "$(logged)"
"$WV" --help >/dev/null 2>&1
check "a help flag is not treated as a secret" "wv --help" "$(logged)"

# DERIVATION. A command the registry declares normalizes with no edit anywhere
# else: the projection below is regenerated from a registry with one row added,
# and nothing in scripts/wv is touched. If normalization were still an allowlist,
# this would come back redacted.
LIB_OVERRIDE="$TEST_DIR/lib-override"
mkdir -p "$LIB_OVERRIDE"
cp -a "$ROOT/scripts/lib" "$ROOT/scripts/cmd" "$LIB_OVERRIDE/"
python3 - "$ROOT" "$TEST_DIR/registry.json" "$LIB_OVERRIDE/lib/wv-command-capabilities.sh" <<'PY'
import json, sys
from pathlib import Path
root, registry_out, artifact = (Path(p) for p in sys.argv[1:4])
sys.path.insert(0, str(root / "scripts"))
from weave_registry import shell  # noqa: E402
doc = json.loads((root / "contracts" / "command-capabilities.json").read_text(encoding="utf-8"))
doc["commands"].append({
    "operation": "fictional-command",
    "cache": {"serve": False, "invalidate": False},
    "evidence_class": "observation",
    "mutation_targets": [],
})
doc["commands"].sort(key=lambda row: (row["operation"], row.get("suboperation", "")))
registry_out.write_text(json.dumps(doc, sort_keys=True, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
artifact.write_text(shell(registry_out), encoding="utf-8")
PY
WV_LIB_DIR="$LIB_OVERRIDE" "$WV" fictional-command >/dev/null 2>&1
check "a command the registry declares needs no allowlist edit" "wv fictional-command" "$(logged)"
"$WV" fictional-command >/dev/null 2>&1
check "and is redacted again against the real registry" "wv <redacted:17>" "$(logged)"

# shellcheck disable=SC2016  # the pattern matches literal $ in the source text it reads
check "scripts/wv keeps no operation allowlist of its own" "1" \
  "$(grep -c '_wv_cap_known "$operation"' "$WV")"

# ═══ OUTCOME CLASSES (wv-9c3fdd) ═══════════════════════════════════════════
# A failing site names a contracts/error-catalog-v1.json code; scripts/wv
# derives the class from the generated catalog block, and only there. Real
# done/show/unlink calls first, then seams injected into a copy of cmd_show for
# the paths no real call reaches on demand: a reason from a child process, a
# nested wv, an unknown code, an unwritable reason file.
echo ""
echo "=== call-log outcome classes ==="
export TMPDIR="$TEST_DIR/tmp"; mkdir -p "$TMPDIR"
outcome() { tail -1 "$WV_CALL_LOG" | jq -r '"\(.exit_status) \(.reason) \(.outcome_class)"'; }
# wv add prints the new id alone on stdout; the ✓ lines go to stderr.
id=$("$WV" add "outcome probe" --standalone 2>/dev/null)
check "the probe node was created" "1" "$([[ "$id" =~ ^wv-[0-9a-f]{6}$ ]] && echo 1)"

"$WV" show "$id" >/dev/null 2>&1;            check "exit 0 is success with no reason" "0 null success" "$(outcome)"
"$WV" show wv-ffffff >/dev/null 2>&1;         check "show of a missing node is not_found" "1 not_found not_found" "$(outcome)"
"$WV" show >/dev/null 2>&1;                   check "show with no id is a usage error" "1 invalid_argument usage" "$(outcome)"
"$WV" show "$id" --bogus >/dev/null 2>&1;     check "show with an unknown flag is a usage error" "1 invalid_argument usage" "$(outcome)"
"$WV" unlink no-such-alias "$id" --type=blocks >/dev/null 2>&1
check "a missing alias, resolved inside \$(...), reaches the row" "1 not_found not_found" "$(outcome)"
"$WV" unlink "$id" wv-eeeeee --type=blocks >/dev/null 2>&1
check "unlink of a missing edge is not_found" "1 not_found not_found" "$(outcome)"
"$WV" unlink "$id" wv-eeeeee --type=depends_on >/dev/null 2>&1
check "unlink with an invalid edge type is a usage error" "1 invalid_argument usage" "$(outcome)"
"$WV" unlink "$id" >/dev/null 2>&1;           check "unlink with too few arguments is a usage error" "1 invalid_argument usage" "$(outcome)"
"$WV" "done" "$id" >/dev/null 2>&1;             check "a close without a learning is the rule's deny" "1 policy_denied policy" "$(outcome)"
"$WV" "done" wv-dddddd --skip-verification >/dev/null 2>&1
check "a close of a missing node is not_found" "1 not_found not_found" "$(outcome)"
"$WV" "done" "$id" --bogus >/dev/null 2>&1;     check "done with an unknown flag is a usage error" "1 invalid_argument usage" "$(outcome)"
"$WV" "done" "$id" --learning-file="$TEST_DIR/absent" >/dev/null 2>&1
check "done with an unreadable option file is a usage error" "1 invalid_argument usage" "$(outcome)"
"$WV" "done" "$id" --skip-verification >/dev/null 2>&1
"$WV" "done" "$id" --skip-verification >/dev/null 2>&1
check "closing a closed node is a conflict (expected_conflict)" "1 conflict transient" "$(outcome)"
"$WV" definitely-not-a-command >/dev/null 2>&1
check "an uninstrumented failure is unclassified, with no reason" "1 null unclassified" "$(outcome)"
check "the row names the catalog it was classified against" \
  "sha256:$(sha256sum "$ROOT/contracts/error-catalog-v1.json" | cut -d' ' -f1)" \
  "$(tail -1 "$WV_CALL_LOG" | jq -r '.error_catalog')"
check "no reason file outlives its call" "0" "$(find "$TMPDIR" -name '*.reason' | wc -l | tr -d ' ')"

# Exit codes and stdout are the same with the log on and off.
same=1
for args in "show $id --json" "show wv-ffffff" "unlink $id wv-eeeeee --type=blocks" "done wv-dddddd --skip-verification"; do
    # shellcheck disable=SC2086  # args is a word list on purpose
    on=$("$WV" $args 2>/dev/null; echo "rc=$?")
    # shellcheck disable=SC2086
    off=$(env -u WV_CALL_LOG "$WV" $args 2>/dev/null; echo "rc=$?")
    [ "$on" = "$off" ] || { same=0; echo "      differs: wv $args"; }
done
check "exit codes and stdout match with the call log on and off" "1" "$same"

SEAMED="$TEST_DIR/seamed"
mkdir -p "$SEAMED"
cp -a "$ROOT/scripts/lib" "$ROOT/scripts/cmd" "$SEAMED/"
python3 - "$SEAMED/cmd/wv-cmd-core.sh" <<'PY'
import sys
p = sys.argv[1]
text = open(p).read()
seam = '''cmd_show() {
    case "${WV_TEST_OUTCOME_SEAM:-}" in
        reason_then_success) wv_call_reason policy_denied ;;
        child_process) bash -c 'printf "%s\\n" provider_unavailable > "$WV_CALL_REASON_FILE"'; return 1 ;;
        unknown_reason) wv_call_reason made_up_code; return 1 ;;
        cleared) wv_call_reason not_found; wv_call_reason_clear; return 1 ;;
        nested) WV_TEST_OUTCOME_SEAM= "$WV_TEST_WV" show wv-ffffff >/dev/null 2>&1; return 1 ;;
        nested_unwrapped) WV_TEST_OUTCOME_SEAM= env -u WV_CALL_LOG "$WV_TEST_WV" show wv-ffffff >/dev/null 2>&1; return 1 ;;
        unwritable) mkdir -p "$WV_CALL_REASON_FILE"; wv_call_reason not_found; return 1 ;;
    esac
'''
assert text.count("cmd_show() {\n") == 1
open(p, "w").write(text.replace("cmd_show() {\n", seam, 1))
PY
seam() { WV_LIB_DIR="$SEAMED" WV_TEST_WV="$WV" WV_TEST_OUTCOME_SEAM="$1" "$WV" show "${2:-$id}" >/dev/null 2>&1; echo $?; }

seam reason_then_success >/dev/null
check "a reason recorded by a call that then succeeds is dropped" "0 null success" "$(outcome)"
seam reason_then_success wv-ffffff >/dev/null
check "the failing site's own reason wins over an earlier one" "1 not_found not_found" "$(outcome)"
seam child_process >/dev/null
check "a reason written by a child process reaches the row" "1 provider_unavailable transient" "$(outcome)"
seam unknown_reason >/dev/null
check "a code the catalog does not list is kept and unclassified" "1 made_up_code unclassified" "$(outcome)"
seam cleared >/dev/null
check "a cleared reason leaves the failure unclassified" "1 null unclassified" "$(outcome)"
seam nested >/dev/null
check "a nested wv's reason stays out of its parent's row" "1 null unclassified" "$(outcome)"
mapfile -t last2 < <(tail -n 2 "$WV_CALL_LOG")
check "and is recorded in its own row" "1 not_found not_found" \
  "$(jq -r '"\(.exit_status) \(.reason) \(.outcome_class)"' <<< "${last2[0]}")"
check "the nested row names its parent" "$(jq -r '.call_id' <<< "${last2[1]}")" \
  "$(jq -r '.parent_call_id' <<< "${last2[0]}")"
seam nested_unwrapped >/dev/null
check "an unlogged nested wv cannot write into its parent's row" "1 null unclassified" "$(outcome)"
rc=$(WV_LIB_DIR="$SEAMED" WV_TEST_WV="$WV" WV_TEST_OUTCOME_SEAM=unwritable "$WV" show "$id" 2>"$TEST_DIR/unwritable.err" >/dev/null; echo $?)
check "an unwritable reason file leaves the exit code alone" "1" "$rc"
check "and prints no error of its own" "0" "$(grep -c -i 'reason\|directory' "$TEST_DIR/unwritable.err")"
check "and the row is still written, unclassified" "1 null unclassified" "$(outcome)"
rm -rf "$TMPDIR"/*.reason

# The catalog block is generated, and a stale one is caught.
check "the catalog block matches contracts/error-catalog-v1.json" "0" \
  "$(python3 "$ROOT/scripts/weave_errors.py" check >/dev/null 2>&1; echo $?)"
STALE="$TEST_DIR/stale"
mkdir -p "$STALE/scripts/lib" "$STALE/contracts"
cp "$ROOT/scripts/weave_errors.py" "$STALE/scripts/"
cp "$ROOT/contracts/error-catalog-v1.json" "$STALE/contracts/"
sed 's/not_found) printf %s not_found/not_found) printf %s usage/' "$ROOT/scripts/lib/wv-attempt-journal.sh" \
  > "$STALE/scripts/lib/wv-attempt-journal.sh"
check "a hand-edited class in the block is refused" "1" \
  "$(python3 "$STALE/scripts/weave_errors.py" check >/dev/null 2>&1; echo $?)"

echo ""
echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
