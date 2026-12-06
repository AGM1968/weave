#!/bin/bash
# wv-cmd-hold.sh — wv hold: pin this checkout's HEAD for a long run
#
# Commands: hold
# Sourced by: wv entry point (autoloaded on first use)
# Dependencies: wv-gate-hold.sh (wv_autocommit_hold_state), wv-checkpoint-ci.sh
#   (wv_auto_commit_enabled reads the same file), wv-cmd-data.sh (cmd_sync)
#
# A pinned evidence run executes suites against one commit for hours. Every
# commit Weave makes on its own (auto-checkpoint, wv sync's sync-state commit,
# the SessionEnd and PreCompact checkpoints) moves HEAD beneath it; on
# 2026-12-01 that moved a pin three times and produced one false failure
# (wv-91a7d9). Those commits already defer while the hold file
# $(git rev-parse --git-path weave-autocommit-hold) exists. A pin is that file
# holding a record of the run's process (owner ruling 2026-12-02):
#   wv hold pin      writes the record; graph writes still reach .weave/, only
#                    the commits wait
#   wv hold release  removes it and runs wv sync, so the deferred commit lands
#   wv hold status   none, held (a bare hand-made file), pin, or stale
# A pin whose process has exited counts as released and is reported as stale.
# A bare hand-made file keeps its old meaning, held until removed by hand, and
# neither pin nor release replaces it.

# _hold_usage — the command's usage, on stderr.
_hold_usage() {
    cat >&2 <<'EOF'
Usage: wv hold [status] [--json]
       wv hold pin [--pid=<pid>] [--reason=<text>] [--json]
       wv hold release [--json]

pin      Weave makes no commit of its own in this checkout while <pid> (default:
         the calling process) lives; graph writes still reach .weave/.
release  Remove the pin and commit the deferred graph state (wv sync).
status   none, held (a hand-made hold file), pin, or stale (the pin's process
         has exited, so it no longer holds).
EOF
}

# _hold_state <file> — sets _HOLD_STATE and _HOLD_REC from the hold file.
_hold_state() {
    local out
    out=$(wv_autocommit_hold_state "$1")
    _HOLD_STATE=${out%%$'\n'*}
    _HOLD_REC=""
    [ "$out" = "$_HOLD_STATE" ] || _HOLD_REC=${out#*$'\n'}
}

# _hold_describe — one line naming the current pin record.
_hold_describe() {
    jq -r '"pid \(.pid) since \(.pinned_at // "?") at \((.head // "")[0:9])\(if (.reason // "") == "" then "" else " (\(.reason))" end)"' \
        <<< "$_HOLD_REC" 2>/dev/null
}

cmd_hold() {
    local sub="status" json=0 reason="" pid="$PPID" a file
    case "${1:-}" in status|pin|release) sub="$1"; shift ;; esac
    for a in "$@"; do
        case "$a" in
            --json) json=1 ;;
            --reason=*) reason=${a#--reason=} ;;
            --pid=*) pid=${a#--pid=} ;;
            -h|--help) _hold_usage; return 0 ;;
            *) echo "wv hold: unknown argument: $a" >&2; _hold_usage; return 2 ;;
        esac
    done
    git rev-parse --git-dir >/dev/null 2>&1 || { echo "wv hold: not inside a git repository" >&2; return 2; }
    if ! declare -F wv_autocommit_hold_state >/dev/null; then
        # shellcheck source=scripts/lib/wv-gate-hold.sh
        source "$WV_LIB_DIR/lib/wv-gate-hold.sh" 2>/dev/null \
            || { echo "wv hold: cannot load wv-gate-hold.sh" >&2; return 2; }
    fi
    file=$(git rev-parse --git-path weave-autocommit-hold 2>/dev/null) \
        || { echo "wv hold: cannot locate the hold file" >&2; return 2; }
    _hold_state "$file"
    case "$sub" in
        status) _hold_status "$file" "$json" ;;
        pin) _hold_pin "$file" "$json" "$pid" "$reason" ;;
        release) _hold_release "$file" "$json" ;;
    esac
}

# _hold_emit <json> <state> <file> <message> — the result, as JSON or a line.
_hold_emit() {
    if [ "$1" = 1 ]; then
        jq -cn --arg state "$2" --arg file "$3" --arg rec "${_HOLD_REC:-null}" --arg msg "$4" \
            '{state: $state, file: $file, record: ($rec | fromjson? // null), message: $msg}'
    else
        printf '%s\n' "$4"
    fi
}

_hold_status() {
    local msg
    case "$_HOLD_STATE" in
        none) msg="not held: Weave's own commits run normally here" ;;
        held) msg="held by a hand-made file ($1): Weave makes no commit of its own here until it is removed" ;;
        pin) msg="pinned: $(_hold_describe); Weave makes no commit of its own here until 'wv hold release' or that process exits" ;;
        stale) msg="released: the pin's process has exited ($(_hold_describe)); run 'wv hold release' to commit the deferred graph state" ;;
    esac
    _hold_emit "$2" "$_HOLD_STATE" "$1" "$msg"
}

# _hold_pin <file> <json> <pid> <reason>
_hold_pin() {
    local file="$1" pid="$3" reason="$4" start head ident rec id mode harness
    case "$pid" in ''|*[!0-9]*) echo "wv hold pin: --pid must be a process id, got '$pid'" >&2; return 2 ;; esac
    start=$(_wv_gate_hold_start "$pid") \
        || { echo "wv hold pin: no process $pid to hold the pin" >&2; return 1; }
    case "$_HOLD_STATE" in
        held)
            echo "wv hold pin: a hand-made hold file is in place ($file); it already holds every commit, and a pin over it would lapse when its process exits. Leave it, or remove it and pin again." >&2
            return 1 ;;
        pin)
            if [ "$(jq -r '"\(.pid) \(.start)"' <<< "$_HOLD_REC" 2>/dev/null)" = "$pid $start" ]; then
                _hold_emit "$2" pin "$file" "already pinned: $(_hold_describe)"
                return 0
            fi
            echo "wv hold pin: already pinned by $(_hold_describe); wait for that run, or release it with 'wv hold release'" >&2
            return 1 ;;
    esac
    head=$(git rev-parse HEAD 2>/dev/null) || head=""
    ident=$(_wv_gate_hold_identity)
    IFS=$'\t' read -r id mode harness <<< "$ident"
    rec=$(jq -cn --arg pid "$pid" --arg start "$start" --arg head "$head" --arg reason "$reason" \
        --arg id "$id" --arg mode "$mode" --arg harness "$harness" \
        --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{kind: "pin", pid: ($pid | tonumber), start: $start, head: $head, reason: $reason,
          agent_id: $id, ownership_mode: $mode, harness: $harness, pinned_at: $at}') \
        || { echo "wv hold pin: could not build the pin record" >&2; return 1; }
    _wv_gate_hold_write "$file" "$rec" \
        || { echo "wv hold pin: could not write $file" >&2; return 1; }
    _hold_state "$file"
    [ "$_HOLD_STATE" = pin ] \
        || { echo "wv hold pin: wrote $file but it reads as '$_HOLD_STATE', not a live pin" >&2; return 1; }
    _hold_emit "$2" pin "$file" "pinned: $(_hold_describe); Weave makes no commit of its own here until 'wv hold release' or that process exits"
}

# _hold_release <file> <json>
_hold_release() {
    local file="$1" before after rc=0 msg
    case "$_HOLD_STATE" in
        none) _hold_emit "$2" none "$file" "not held: nothing to release"; return 0 ;;
        held)
            echo "wv hold release: $file is a hand-made hold, not a pin; remove it by hand when its owner is done" >&2
            return 1 ;;
    esac
    rm -f "$file" || { echo "wv hold release: could not remove $file" >&2; return 1; }
    before=$(git rev-parse HEAD 2>/dev/null) || before=""
    # The commits that waited: wv sync exports and makes the sync-state commit,
    # under the same rules as any other (wv_auto_commit_enabled, nothing
    # outside graph state already staged).
    cmd_sync >&2 || rc="$?"
    after=$(git rev-parse HEAD 2>/dev/null) || after=""
    if [ "$rc" -ne 0 ]; then
        echo "wv hold release: the pin is released, but wv sync failed (exit $rc); run wv sync to commit the deferred graph state" >&2
        return 1
    fi
    # Graph state only (WV_GRAPH_STATE_PATHS): other .weave/ files are
    # configuration and reach HEAD through a gated commit, never through sync.
    local top pending
    top=$(git rev-parse --show-toplevel 2>/dev/null) || top=.
    pending=$(cd "$top" && git status --porcelain --untracked-files=all -- "${WV_GRAPH_STATE_PATHS[@]}" 2>/dev/null) \
        || pending="(the graph state could not be listed)"
    if [ -n "$pending" ]; then
        echo "wv hold release: the pin is released, but graph state is still uncommitted (see wv sync's message above); commit it, or run wv sync once nothing else is staged" >&2
        return 1
    fi
    if [ "$before" != "$after" ]; then
        msg="released: the deferred graph state is committed at ${after:0:9}"
    else
        msg="released: no deferred graph state needed a commit"
    fi
    _HOLD_STATE=none
    _hold_emit "$2" released "$file" "$msg"
}
