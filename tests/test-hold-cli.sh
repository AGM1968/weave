#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# wv hold: a pinned run's HEAD stays put (wv-91a7d9, plan step 2c; owner
# ruling 2026-12-02).
#
# On 2026-12-01 Weave's own commits moved a pinned evidence run's HEAD three
# times and produced one false failure. This suite proves, on a scratch
# repository:
#   - controls: with no hold, a wv write's sync, the PreCompact checkpoint and
#     the SessionEnd checkpoint each commit, so a held HEAD below is the pin's
#     doing and not a path that never commits;
#   - while a pin's process lives, the same three paths leave HEAD unchanged
#     and the graph write still reaches .weave/;
#   - wv hold release commits the deferred graph state and clears the pin;
#   - a pin whose process has exited no longer holds and reads as stale;
#   - a bare hand-made hold file keeps holding, and pin and release refuse it;
#   - a malformed pin record holds (fails closed), bad --pid is refused;
#   - bootstrap reports the pin.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WV="$ROOT/scripts/wv"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1" "expected [$2], got [$3]"; fi; }
TMP=$(mktemp -d /tmp/wv-hold-cli-XXXXXX)
HOLDERS=()
cleanup() { local p; for p in "${HOLDERS[@]}"; do kill "$p" 2>/dev/null; done; rm -rf "$TMP"; }
trap cleanup EXIT

R="$TMP/repo"; mkdir -p "$R" "$TMP/cfg" "$TMP/stub"
git -C "$R" init -q -b main . && git -C "$R" config user.email t@t && git -C "$R" config user.name t
git -C "$R" config commit.gpgsign false
for tool in gh curl wget ssh; do
    printf '#!/bin/sh\nexit 1\n' > "$TMP/stub/$tool"; chmod +x "$TMP/stub/$tool"
done
# Every Weave path below runs in this environment: no checkpoint throttle, no
# inherited switch, the scratch repository as the project.
envw() { (cd "$R" && env -u WV_AUTO_CHECKPOINT -u WV_ACTIVE PATH="$TMP/stub:$PATH" \
    WEAVE_DIR="$R/.weave" WV_HOT_ZONE="$TMP/hot" WV_DB="$TMP/hot/brain.db" WV_CONFIG_DIR="$TMP/cfg" \
    WV_PROJECT_DIR="$R" CLAUDE_PROJECT_DIR="$R" WV_CHECKPOINT_INTERVAL=0 WV_CHECKPOINT_PULL=0 \
    WV_AUTO_SYNC=1 WV_REQUIRE_LEARNING=0 WV_AGENT_ID=agent-hold "$@"); }
w() { envw "$WV" "$@"; }
head_of() { git -C "$R" rev-parse HEAD; }
hold_file() { (cd "$R" && git rev-parse --path-format=absolute --git-path weave-autocommit-hold); }
graph_dirty() { (cd "$R" && git status --porcelain --untracked-files=all -- .weave/state.sql .weave/nodes.jsonl .weave/edges.jsonl .weave/deltas) | wc -l | tr -d ' '; }
precompact() { printf '%s' '{"hook_event_name":"PreCompact"}' | w hook dispatch --event=PreCompact --json >/dev/null 2>&1 || true; }
sessionend() { printf '%s' '{"hook_event_name":"SessionEnd","reason":"other"}' | w hook dispatch --event=SessionEnd --json >/dev/null 2>&1 || true; }
state_of() { w hold status --json 2>/dev/null | jq -r '.state'; }
holder() { sleep 600 & HOLDER_PID="$!"; HOLDERS+=("$HOLDER_PID"); }

w init >/dev/null 2>&1
printf 'seed\n' > "$R/README"
git -C "$R" add -A && git -C "$R" -c core.hooksPath=/dev/null commit -q -m seed
w add "seed node" >/dev/null 2>&1; w sync >/dev/null 2>&1
git -C "$R" add -A && git -C "$R" -c core.hooksPath=/dev/null commit -q -m "seed graph" >/dev/null 2>&1 || true

echo "controls: with no hold, each path commits graph state"
check "(control) status reads none" "none" "$(state_of)"
h=$(head_of); w add "control write" >/dev/null 2>&1; w sync >/dev/null 2>&1
[ "$(head_of)" != "$h" ] && ok "(control) a wv write then wv sync commits" || bad "(control) a wv write then wv sync commits" "HEAD stayed at $h"
h=$(head_of); w add "control precompact" >/dev/null 2>&1; precompact
[ "$(head_of)" != "$h" ] && ok "(control) the PreCompact checkpoint commits" || bad "(control) the PreCompact checkpoint commits" "HEAD stayed at $h"
h=$(head_of); w add "control sessionend" >/dev/null 2>&1; sessionend
[ "$(head_of)" != "$h" ] && ok "(control) the SessionEnd checkpoint commits" || bad "(control) the SessionEnd checkpoint commits" "HEAD stayed at $h"

echo "a live pin holds HEAD for every path"
holder; P="$HOLDER_PID"
pinned=$(head_of)
out=$(w hold pin --pid="$P" --reason="suite run" 2>&1); rc="$?"
check "pin succeeds for a live process" "0" "$rc"
check "status reads pin" "pin" "$(state_of)"
check "the pin records the pinned HEAD" "$pinned" "$(jq -r '.head' "$(hold_file)")"
check "...and its process" "$P" "$(jq -r '.pid' "$(hold_file)")"
w add "write during the pin" >/dev/null 2>&1; w sync >/dev/null 2>&1
check "a wv write and wv sync during the pin leave HEAD unchanged" "$pinned" "$(head_of)"
[ "$(graph_dirty)" -gt 0 ] && ok "...while the write still reaches .weave/" || bad "...while the write still reaches .weave/" "no graph state is pending"
precompact
check "the PreCompact checkpoint defers under the pin" "$pinned" "$(head_of)"
sessionend
check "the SessionEnd checkpoint defers under the pin" "$pinned" "$(head_of)"
out=$(w hold pin --pid="$P" 2>&1); rc="$?"
check "pinning again for the same process is a no-op" "0" "$rc"
holder; Q="$HOLDER_PID"
out=$(w hold pin --pid="$Q" 2>&1); rc="$?"
check "a second process cannot take a live pin" "1" "$rc"
grep -qF -- "already pinned by pid $P" <<< "$out" && ok "...and is told who holds it" || bad "...and is told who holds it" "$out"
boot=$(w bootstrap --json 2>/dev/null)
check "bootstrap reports the pin" "pin" "$(jq -r '.readiness.gate.autocommit_hold.state' <<< "$boot")"
jq -e --arg p "pid $P" '.readiness.advisories | map(select(contains("HEAD pinned") and contains($p))) | length == 1' <<< "$boot" >/dev/null \
    && ok "...with an advisory naming the run's process" || bad "...with an advisory naming the run's process" "$(jq -c '.readiness.advisories' <<< "$boot")"

echo "release lands the deferred commit"
out=$(w hold release 2>&1); rc="$?"
check "release succeeds" "0" "$rc"
[ "$(head_of)" != "$pinned" ] && ok "the deferred commit lands after release" || bad "the deferred commit lands after release" "$out"
check "...leaving no graph state uncommitted" "0" "$(graph_dirty)"
check "...and no hold" "none" "$(state_of)"
[ ! -e "$(hold_file)" ] && ok "...with the hold file removed" || bad "...with the hold file removed"
out=$(w hold release 2>&1); rc="$?"
check "release with nothing held is a no-op" "0" "$rc"

echo "a pin whose process has exited no longer holds"
holder; S="$HOLDER_PID"
w hold pin --pid="$S" >/dev/null 2>&1
kill "$S" 2>/dev/null; wait "$S" 2>/dev/null
check "status reads stale" "stale" "$(state_of)"
h=$(head_of); w add "write after the run ended" >/dev/null 2>&1; w sync >/dev/null 2>&1
[ "$(head_of)" != "$h" ] && ok "a stale pin does not hold the commit" || bad "a stale pin does not hold the commit" "HEAD stayed at $h"
out=$(w hold release 2>&1); rc="$?"
check "release clears a stale pin" "0 none" "$rc $(state_of)"

echo "a hand-made hold file keeps its meaning"
: > "$(hold_file)"
check "status reads held" "held" "$(state_of)"
h=$(head_of); w add "write under a bare hold" >/dev/null 2>&1; w sync >/dev/null 2>&1
check "a bare hold file holds the commit" "$h" "$(head_of)"
out=$(w hold pin --pid="$P" 2>&1); rc="$?"
check "pin refuses to replace a bare hold" "1" "$rc"
out=$(w hold release 2>&1); rc="$?"
check "release refuses to remove a bare hold" "1" "$rc"
[ -e "$(hold_file)" ] && ok "...and the file stays" || bad "...and the file stays"
printf '{"kind":"pin"}\n' > "$(hold_file)"
check "a pin record without its process reads as held (fails closed)" "held" "$(state_of)"
w add "write under a malformed pin" >/dev/null 2>&1; w sync >/dev/null 2>&1
check "...and holds the commit" "$h" "$(head_of)"
rm -f "$(hold_file)"

echo "argument checks"
out=$(w hold pin --pid=abc 2>&1); rc="$?"
check "a non-numeric --pid is refused as usage" "2" "$rc"
out=$(w hold pin --pid=999999999 2>&1); rc="$?"
check "a --pid naming no process is refused" "1" "$rc"
check "...leaving nothing held" "none" "$(state_of)"
out=$(w hold frobnicate 2>&1); rc="$?"
check "an unknown argument is refused as usage" "2" "$rc"

echo ""
echo "test-hold-cli: Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
