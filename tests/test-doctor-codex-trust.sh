#!/usr/bin/env bash
# wv doctor reads Codex hook trust from the Codex config (wv-f838ba). Codex
# runs a project hook only after a person trusts it in the TUI, and codex exec
# skips an untrusted one without a message (probe wv-f2dc79). Trust is one
# [hooks.state."<abs path>/.codex/hooks.json:<event>:<group>:<hook>"] entry per
# hook in $CODEX_HOME/config.toml. Doctor passes only when every hook has one,
# warns naming the untrusted events otherwise, and never writes the config.
# An entry edited after trust warns until Codex's trusted_hash moves (a person
# trusted it again), from doctor's own baseline (wv-d9f789).
# Plain doctor also names Weave adapter entries (Codex contract and hooks, VS
# Code hooks) that call a scripts/wv the repository lacks (wv-451529).
# shellcheck source=tests/lib/sed-inplace.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/sed-inplace.sh"  # sed -i is GNU-only (wv-076a98)
set -euo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
export WV_CALL_SOURCE=test

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WV="$ROOT/scripts/wv"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
export WV_HOT_ZONE="$TMP/hotzone"
export WV_CONFIG_DIR="$TMP/config"
export CODEX_HOME="$TMP/codex"
export WV_CODEX_TRUST_BASELINE="$TMP/baseline/codex-hook-trust.tsv"
trap 'cd /tmp; rm -rf "$TMP"' EXIT
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

TESTS=0
PASSED=0
check() { # message expected-status expected-substring
    local got status detail
    got=$({ "$WV" doctor --agent --json 2>/dev/null || true; } | jq -c '.checks[] | select(.check == "codex hooks")')
    status=$(jq -r '.status' <<< "$got")
    detail=$(jq -r '.detail' <<< "$got")
    TESTS=$((TESTS + 1))
    if [ "$status" = "$2" ] && grep -qF -- "$3" <<< "$detail"; then
        PASSED=$((PASSED + 1))
        echo "  ✓ $1"
    else
        echo "  ✗ $1 (wanted $2 with '$3', got $status: $detail)"
    fi
}
trust() { # event-key...
    local k
    mkdir -p "$CODEX_HOME"
    for k in "$@"; do
        printf '[hooks.state."%s:%s"]\ntrusted_hash = "sha256:%064d"\n\n' "$REPO/.codex/hooks.json" "$k" 0 >> "$CODEX_HOME/config.toml"
    done
}

REPO="$TMP/repo"
mkdir -p "$REPO/.codex"
REPO="$(cd "$REPO" && pwd -P)"
cd "$REPO"
git init -q .
# shellcheck disable=SC2016  # the command is literal: Codex expands it, not this suite
hook='{"type":"command","command":"\"$(git rev-parse --show-toplevel)/scripts/wv\" hook dispatch --format=host"}'
jq -n --argjson h "$hook" '{hooks: {
    SessionStart: [{matcher: "startup", hooks: [$h]}],
    PreToolUse: [{matcher: "Bash", hooks: [$h]}, {matcher: "apply_patch", hooks: [$h]}],
    PostToolUse: [{hooks: [$h]}], PreCompact: [{hooks: [$h]}], Stop: [{hooks: [$h]}]}}' > .codex/hooks.json

echo "=== Codex hook trust (wv-f838ba) ==="
check "no Codex config: every event pending trust" warn "pending trust for: SessionStart, PreToolUse, PostToolUse, PreCompact, Stop"

trust session_start:0:0 pre_tool_use:0:0 post_tool_use:0:0 pre_compact:0:0 stop:0:0
check "a second PreToolUse group without an entry is still pending" warn "pending trust for: PreToolUse"

trust pre_tool_use:1:0
check "an entry for every hook passes" pass "trust entry for all 6 hook(s)"
check "the pass says each entry is unchanged since first seen trusted" pass "each unchanged since first seen trusted"
TESTS=$((TESTS + 1))
if [ "$(( $(wc -l < "$WV_CODEX_TRUST_BASELINE") ))" -eq 6 ]; then PASSED=$((PASSED + 1)); echo "  ✓ the baseline records one row per trusted hook"
else echo "  ✗ the baseline does not hold 6 rows"; fi

# Editing a hook's entry after trust: Codex skips it silently (wv-514488).
cp .codex/hooks.json "$TMP/hooks.orig"
jq '.hooks.PreToolUse[0].hooks[0].command += " --edited"' "$TMP/hooks.orig" > .codex/hooks.json
check "an entry edited after trust warns, naming the event" warn "changed since Codex trusted them: PreToolUse"
check "the edit keeps warning on the next run" warn "review them again in the Codex TUI"
# A person trusts it again: Codex writes a new trusted_hash for that key.
sed_inplace "/hooks.json:pre_tool_use:0:0\"\]/{n;s/sha256:0*/sha256:$(printf '%064d' 1)/;}" "$CODEX_HOME/config.toml"  # BSD sed: ';' before '}' (wv-f6b909)
check "trusting the edited hook again passes" pass "each unchanged since first seen trusted"
# The script a hook runs is outside its entry; Codex kept such a hook trusted.
mkdir -p scripts && echo 'echo v2' > scripts/wv
check "a changed hook script stays trusted" pass "each unchanged since first seen trusted"
# A baseline that cannot be written is said, not passed off as checked.
mkdir -p "$TMP/ro" && chmod 555 "$TMP/ro"
WV_CODEX_TRUST_BASELINE="$TMP/ro/codex-hook-trust.tsv" check "an unwritable baseline is reported" pass "not checked for edits"
chmod 755 "$TMP/ro"
# A suite naming no baseline writes into its hot zone, never under HOME.
mkdir -p "$TMP/home"
(unset WV_CODEX_TRUST_BASELINE; HOME="$TMP/home" "$WV" doctor --agent --json >/dev/null 2>&1 || true)
TESTS=$((TESTS + 1))
if [ ! -e "$TMP/home/.local/share/weave/codex-hook-trust.tsv" ] && [ -s "$WV_HOT_ZONE/codex-hook-trust.tsv" ]; then
    PASSED=$((PASSED + 1)); echo "  ✓ in a suite the default baseline is the hot zone, not HOME"
else echo "  ✗ the suite's default baseline left the hot zone"; fi

before=$(sha256sum "$CODEX_HOME/config.toml")
"$WV" doctor --agent --json >/dev/null 2>&1 || true
TESTS=$((TESTS + 1))
if [ "$(sha256sum "$CODEX_HOME/config.toml")" = "$before" ]; then PASSED=$((PASSED + 1)); echo "  ✓ doctor leaves the Codex config unchanged"
else echo "  ✗ doctor wrote the Codex config"; fi

sed_inplace "s#$REPO/.codex/hooks.json:stop:0:0#/elsewhere/.codex/hooks.json:stop:0:0#" "$CODEX_HOME/config.toml"
check "an entry for another checkout path does not count" warn "pending trust for: Stop"

# Adapter commands (wv-451529). init-repo --update refreshes procedure
# projections only, so a consumer kept adapter entries naming a ./scripts/wv it
# lacks; plain doctor (no --agent) names them with the explicit command. These
# hooks name scripts/wv and this repository has none.
echo "=== adapter commands that cannot run (wv-451529) ==="
acheck() { # message expected-status expected-substring [file]
    local got status detail
    got=$({ "$WV" doctor --json 2>/dev/null || true; } |
        jq -c --arg f "${4:-}" '[.checks[] | select(.check == "adapter commands" and (.detail | startswith($f)))] | first // {}')
    status=$(jq -r '.status // "absent"' <<< "$got")
    detail=$(jq -r '.detail // ""' <<< "$got")
    TESTS=$((TESTS + 1))
    if [ "$status" = "$2" ] && grep -qF -- "$3" <<< "$detail"; then
        PASSED=$((PASSED + 1))
        echo "  ✓ $1"
    else
        echo "  ✗ $1 (wanted $2 with '$3', got $status: $detail)"
    fi
}
acheck "stale Codex hooks warn, naming every event" warn \
    "entries for PostToolUse, PreCompact, PreToolUse, SessionStart, Stop call ./scripts/wv" .codex/hooks.json
acheck "...with the explicit command and the re-trust step" warn \
    "wv init-repo --agent=codex --codex-hooks --update, then trust the rewritten hooks in Codex with /hooks" .codex/hooks.json
# shellcheck disable=SC2016  # literal: the reader expands $HOME
jq -n '{bootstrap: {command: "./scripts/wv bootstrap-agent --json", fallback: "$HOME/.local/bin/wv bootstrap-agent --json"},
    commands: {claim: {command: "./scripts/wv work"}}, runtime: {expected_prefix: "/tmp/weave-hotzone"}}' > .codex/weave.json
acheck "a stale Codex contract names its entries, fallbacks excluded" warn \
    "entries for bootstrap, commands.claim call ./scripts/wv" .codex/weave.json
acheck "...and the command that rewrites it" warn "run: wv init-repo --agent=codex --update" .codex/weave.json
# That command is an explicit --agent, which adopts surfaces (ruling
# wv-2d8b49), so the remedy names what it adds here (wv-ecd86e). With no
# projector installed the skill count is unknown and said so, never zero.
acheck "...and names what it also adopts, unknown count said so" warn \
    "it also adopts AGENTS.md and the neutral skills in .agents/skills here" .codex/weave.json
# A projector staged from this checkout gives the count.
mkdir -p "$WV_CONFIG_DIR/lib"
cp "$ROOT/scripts/project-procedures.sh" "$ROOT/scripts/gen-procedures.sh" "$WV_CONFIG_DIR/"
cp "$ROOT/scripts/lib/wv-repository-class.sh" "$ROOT/scripts/lib/wv-skill-retirement.sh" "$WV_CONFIG_DIR/lib/"
cp -a "$ROOT/templates/procedures" "$WV_CONFIG_DIR/procedures"
chmod +x "$WV_CONFIG_DIR/project-procedures.sh" "$WV_CONFIG_DIR/gen-procedures.sh"
_ae_tmp=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
"$WV_CONFIG_DIR/project-procedures.sh" --repo="$PWD" --out="$_ae_tmp" --agent=codex >/dev/null 2>&1
_ae_n=$(find "$_ae_tmp/.agents/skills" -mindepth 1 -maxdepth 1 -type d 2>/dev/null | wc -l | tr -d ' ')
rm -rf "$_ae_tmp"
acheck "...with the projector, the number of skills it adopts" warn \
    "it also adopts AGENTS.md and $_ae_n skills in .agents/skills here" .codex/weave.json
# Negative control: nothing is named once both are already adopted.
printf '%s\n' "project instructions" > AGENTS.md
mkdir -p .agents/skills/wv-x && printf '%s\n' '<!-- WEAVE-MANAGED-SKILL -->' > .agents/skills/wv-x/SKILL.md
acheck "...and names nothing once AGENTS.md and the skills are adopted" warn \
    "run: wv init-repo --agent=codex --update" .codex/weave.json
TESTS=$((TESTS + 1))
if { "$WV" doctor --json 2>/dev/null || true; } | jq -e '[.checks[] | select(.check == "adapter commands" and (.detail | startswith(".codex/weave.json")))] | first | .detail | contains("also adopts") | not' >/dev/null; then
    PASSED=$((PASSED + 1)); echo "  ✓ ...without an 'also adopts' clause"
else echo "  ✗ an adopted repository still names an adoption"; fi
rm -rf AGENTS.md .agents "${WV_CONFIG_DIR:?}/procedures" "${WV_CONFIG_DIR:?}/project-procedures.sh" \
    "${WV_CONFIG_DIR:?}/gen-procedures.sh" "${WV_CONFIG_DIR:?}/lib"
mkdir -p .github/hooks
# shellcheck disable=SC2016
jq -n '{hooks: {Stop: [{type: "command", command: "\"$(git rev-parse --show-toplevel)/scripts/wv\" hook dispatch --event=Stop --format=vscode"}]}}' > .github/hooks/weave.json
acheck "stale VS Code hooks name the copilot command" warn \
    "entries for Stop call ./scripts/wv, which this repository does not have: enforcement unavailable -- run: wv init-repo --agent=copilot --update" .github/hooks/weave.json
# Negative controls: the same entries resolve where scripts/wv exists (the
# source checkout), and a consumer's installed-wv entries resolve anywhere.
mkdir -p scripts && printf '#!/bin/sh\n' > scripts/wv && chmod +x scripts/wv
acheck "with a runnable scripts/wv the same entries pass" pass "every Weave adapter entry names a wv"
rm -rf scripts
# shellcheck disable=SC2016
jq '(.hooks[][].hooks[].command) |= sub("^\"\\$\\(git rev-parse --show-toplevel\\)/scripts/wv\""; "\"$HOME/.local/bin/wv\"")' \
    .codex/hooks.json > "$TMP/h" && mv "$TMP/h" .codex/hooks.json
rm -f .codex/weave.json .github/hooks/weave.json
acheck "a consumer whose hooks name the installed wv passes" pass "every Weave adapter entry names a wv"
rm -f .codex/hooks.json
acheck "with no adapter file the check stays silent" absent ""

echo "Results: $PASSED/$TESTS passed"
[ "$PASSED" -eq "$TESTS" ]
