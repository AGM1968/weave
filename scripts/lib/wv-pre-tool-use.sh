#!/bin/bash
# wv-pre-tool-use.sh -- the PreToolUse guards, one implementation for every host
# (agnostic-cutover S4b, wv-d3fbcb).
#
# Four guards decide whether a tool call may run: the edit guard (graph-first
# before edits), the claim preflight, the close verification and the Bash
# duplicate/poller lock. Each Claude Code hook in .claude/hooks sources this
# file and calls one guard; `wv hook dispatch --event=PreToolUse` runs them in
# sequence for Codex. Claude's adapters run the guard in-process rather than
# spawning wv on every tool call (judge panel 2026-10-01, Q2 in_process).
#
# Each guard is a subshell function holding what its hook script held, so an
# `exit` decides exactly as it did there: exit 2 with the reason on stderr is a
# hard block, exit 0 with permissionDecision=deny JSON on stdout is a soft deny,
# exit 0 with no output allows. Claude Code and Codex both read those shapes.
# Variables and the cwd a guard changes stay inside it.
#
# Hook semantics, not wv's: every guard runs under `set -e` alone, as the hook
# scripts did, whatever the caller's shell options are.
#
# No side effects on source: wv-cmd-hook.sh loads it for every PreToolUse.

[ -n "${_WV_PRE_TOOL_USE_LOADED:-}" ] && return 0
_WV_PRE_TOOL_USE_LOADED=1
_PTU_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# _ptu_install_wait -- once per process, wait (up to 10 s) while an
# ./install.sh holds $CONFIG_DIR/.install-in-progress, so the libraries below
# all come from one side of the install (wv-f854f6; the lock is described in
# install.sh). The installer's own children carry WV_INSTALLING and skip.
_ptu_install_wait() {
    [ -z "${WV_INSTALLING:-}" ] && [ -z "${_WV_INSTALL_WAITED:-}" ] || return 0
    _WV_INSTALL_WAITED=1
    local lock="${WV_CONFIG_DIR:-${HOME}/.config/weave}/.install-in-progress" i=0
    while [ "$i" -lt 100 ] && [ -f "$lock" ] && kill -0 "$(cat "$lock" 2>/dev/null)" 2>/dev/null; do
        sleep 0.1
        i=$((i + 1))
    done
}

# _ptu_source <lib> -- load a library from beside this file, then from the
# installed locations. Readable is not loadable, and a copy that dies part way
# has already set its double-source guard: leaving it set makes every fallback
# return there, so the library never loads and the guard dies at its first
# _hc_* call with 127, which PreToolUse reads as ALLOW (wv-769c69).
_ptu_source() {
    local lib="$1" dir guard
    _ptu_install_wait
    for dir in "$_PTU_LIB_DIR" "${HOME}/.config/weave/lib" "${HOME}/.local/lib/weave/lib"; do
        [ -r "$dir/$lib.sh" ] || continue
        # shellcheck source=/dev/null
        . "$dir/$lib.sh" 2>/dev/null && return 0
        while read -r guard; do unset "$guard"; done < <(compgen -v | grep -E '^_WV_[A-Z0-9_]*_LOADED$')
    done
    return 1
}

# _ptu_tag_hook -- tag the guard's own wv calls hook, keeping a test run's tag.
# Claude Code's settings export WV_CALL_SOURCE=agent and the in-process adapters
# inherit it. wv-hook-common sets the same tag when it loads, but the claim
# preflight never loaded it and the others load it with `|| true`, so each
# guard sets it itself at entry (wv-a093ea).
_ptu_tag_hook() {
    [ "${WV_CALL_SOURCE:-}" = "test" ] || export WV_CALL_SOURCE=hook
}

# _ptu_note <key> <value> -- tell a dispatch caller what a guard resolved (the
# active node it judged). A no-op unless the caller names a notes file.
_ptu_note() {
    [ -n "${_PTU_NOTES:-}" ] && printf '%s\t%s\n' "$1" "$2" >> "$_PTU_NOTES" 2>/dev/null
    return 0
}

# _ptu_terminal_payload <input> -- whether a payload is a terminal command, the
# only kind the claim and close guards judge. Codex's apply_patch also carries
# tool_input.command, holding patch text, and a patch to a note that mentions
# `wv done <id>` is not that close (wv-d3eb63). Claude Code registered those
# guards for Bash alone; a payload naming no tool is judged as before.
_ptu_terminal_payload() {
    case "$(printf '%s' "$1" | jq -r '.tool_name // empty' 2>/dev/null)" in
        ""|Bash|run_in_terminal) return 0 ;;
        *) return 1 ;;
    esac
}

# _ptu_input_paths <tool> <tool_input> -- every path a tool call names: the
# file_path/filePath/path field, plus each file header of an apply_patch patch
# (Codex), which has no path field at all. Codex sends the patch text as
# tool_input.command (codex-rs apply_patch handler, rust-v0.146.0, wv-d3eb63);
# patchText and patch are older shapes, still read.
_ptu_input_paths() {
    local tool="$1" tool_input="$2" path patch
    path=$(printf '%s' "$tool_input" | jq -r '.file_path // .filePath // .notebook_path // .path // empty' 2>/dev/null)
    [ -z "$path" ] || printf '%s\n' "$path"

    [ "$tool" = "apply_patch" ] || return 0
    patch=$(printf '%s' "$tool_input" | jq -r '.command // .patchText // .patch // empty' 2>/dev/null)
    [ -n "$patch" ] || return 0
    printf '%s\n' "$patch" | sed -nE \
        's/^\*\*\* (Add File|Update File|Delete File|Move to): (.*)$/\2/p'
}

# _ptu_edit_repo <tool> <tool_input> -- the git toplevel of the checkout the
# call's first path is in, when that checkout keeps a Weave graph; else nothing.
# A path that does not exist yet (Write creates it) is placed by its nearest
# existing ancestor.
_ptu_edit_repo() {
    local p d top
    p=$(_ptu_input_paths "$1" "$2" | head -n 1)
    [ -n "$p" ] || return 0
    case "$p" in /*) ;; *) p="$PWD/$p" ;; esac
    d=$(dirname -- "$p")
    while [ ! -d "$d" ] && [ "$d" != / ]; do d=$(dirname -- "$d"); done
    top=$(git -C "$d" rev-parse --show-toplevel 2>/dev/null) || return 0
    [ -n "$top" ] && [ -d "$top/.weave" ] && printf '%s\n' "$top"
    return 0
}

# _ptu_command_repo <payload-cwd> <command> <verb-regex> -- the Weave checkout a
# terminal command's wv verb runs in (wv-7ab9d4). A harness pinned to one
# checkout sends every call with that checkout as .cwd and reaches a linked
# worktree only by `cd <dir> && wv ...` inside the command, so the close and
# claim guards judged a worktree's wv done against the first checkout's graph
# and git history: a worktree commit read as unattributed and the worktree's
# own uncommitted files went unchecked.
#
# The command before the verb is read as the shell would run it, without
# evaluating anything: simple commands split at ; & | ( ) { } and newlines
# outside quotes; each `cd <dir>` or `pushd <dir>` moves the directory,
# relative to the one before (the payload cwd first); a subshell's `cd` ends
# with it. The verb's own simple command may carry assignments, `env` (whose
# -C/--chdir moves the directory), or a wrapper that keeps the directory
# (time, timeout, nohup, nice, command, exec), and may name wv by a path.
# Prints the checkout's top level. Returns 1, printing the reason instead, when
# the directory cannot be known without evaluating the command (a $var or
# backtick, `cd -`, popd, any other wrapper such as ssh, sudo or bash -c) or
# does not exist: the caller refuses, it never guesses the session cwd.
# Returns 2, with the reason, when the directory is in no Weave checkout:
# nothing to enforce there, as for an edit. Returns 3, printing nothing, when
# nothing before the verb moves the directory: the caller keeps its own
# resolution (payload cwd, WV_PROJECT_DIR), as before wv-7ab9d4.
_ptu_command_repo() {
    local cwd="$1" cmd="$2" verb="$3" head seg="" q="" c i top
    local -a stack=()
    [[ "$cmd" =~ $verb ]] || return 1
    head="${cmd%%"${BASH_REMATCH[0]}"*}"
    _PTU_CR_DIR="${cwd:-$PWD}" _PTU_CR_WHY="" _PTU_CR_MOVED=""
    for ((i = 0; i < ${#head}; i++)); do
        c="${head:i:1}"
        if [ -n "$q" ]; then
            seg+="$c"; [ "$c" = "$q" ] && q=""
            continue
        fi
        case "$c" in
            \'|\") q="$c"; seg+="$c" ;;
            ';'|'&'|'|'|'{'|'}'|$'\n') _ptu_cr_step "$seg"; seg="" ;;
            '(') _ptu_cr_step "$seg"; seg=""; stack+=("$_PTU_CR_DIR"$'\x1f'"$_PTU_CR_WHY") ;;
            ')') _ptu_cr_step "$seg"; seg=""
                 if [ "${#stack[@]}" -gt 0 ]; then
                     _PTU_CR_DIR="${stack[-1]%%$'\x1f'*}"; _PTU_CR_WHY="${stack[-1]#*$'\x1f'}"
                     unset 'stack[-1]'
                 fi ;;
            *) seg+="$c" ;;
        esac
    done
    # An open quote: the verb is inside a string some other program runs.
    [ -z "$q" ] || _PTU_CR_WHY="wv runs inside a quoted string"
    [ -n "$_PTU_CR_WHY" ] || _ptu_cr_prefix "$seg"
    if [ -n "$_PTU_CR_WHY" ]; then
        echo "cannot tell which checkout wv runs in: $_PTU_CR_WHY"
        return 1
    fi
    [ -n "$_PTU_CR_MOVED" ] || return 3
    if [ ! -d "$_PTU_CR_DIR" ]; then
        echo "the directory the command runs in ('$_PTU_CR_DIR') does not exist"
        return 1
    fi
    top=$(git -C "$_PTU_CR_DIR" rev-parse --show-toplevel 2>/dev/null) || top=""
    if [ -z "$top" ] || [ ! -d "$top/.weave" ]; then
        echo "$_PTU_CR_DIR is in no Weave checkout"
        return 2
    fi
    printf '%s\n' "$top"
}

# _ptu_cr_move <dir-word> -- move _PTU_CR_DIR to a cd/pushd/env -C argument,
# or set _PTU_CR_WHY when it cannot be known without evaluating it.
_ptu_cr_move() {
    local d="$1"
    _PTU_CR_MOVED=1
    case "$d" in
        \"*\"|\'*\') d="${d:1:${#d}-2}" ;;
    esac
    case "$d" in
        *'$'*|*'`'*|-) _PTU_CR_WHY="'$d' is not a literal directory" ;;
        \~) _PTU_CR_DIR="$HOME" ;;
        \~/*) _PTU_CR_DIR="$HOME/${d#\~/}" ;;
        /*) _PTU_CR_DIR="$d" ;;
        *) _PTU_CR_DIR="$_PTU_CR_DIR/$d" ;;
    esac
}

# _ptu_cr_step <simple-command> -- apply one simple command before the verb.
_ptu_cr_step() {
    local s="$1" w
    s="${s#"${s%%[![:space:]]*}"}"
    w="${s%%[[:space:]]*}"
    case "$w" in
        cd|pushd)
            s="${s#"$w"}"; s="${s#"${s%%[![:space:]]*}"}"
            if [ -z "$s" ]; then
                _PTU_CR_MOVED=1
                [ "$w" = cd ] && _PTU_CR_DIR="$HOME" || _PTU_CR_WHY="pushd with no directory"
            elif [[ "$s" =~ ^(\"[^\"]*\"|\'[^\']*\'|[^[:space:]]+) ]]; then
                _ptu_cr_move "${BASH_REMATCH[1]}"
            fi ;;
        popd) _PTU_CR_WHY="popd" ;;
    esac
}

# _ptu_cr_prefix <text> -- the verb's own simple command up to wv: assignments,
# env (with -C/--chdir), and wrappers that keep the directory are understood;
# a path naming wv (./scripts/wv) is part of the verb.
_ptu_cr_prefix() {
    local s="$1" w want=""
    [[ "$s" =~ ^(.*[[:space:]])?[^[:space:]]*/$ ]] && s="${BASH_REMATCH[1]}"
    # shellcheck disable=SC2086  # word splitting is the point
    set -- $s
    for w in "$@"; do
        if [ -n "$want" ]; then
            case "$want" in
                chdir) _ptu_cr_move "$w" ;;
            esac
            want=""
            continue
        fi
        case "$w" in
            *=*) [[ "$w" == --chdir=* ]] && _ptu_cr_move "${w#--chdir=}" ;;
            env|time|nohup|command|exec|nice|timeout|-i|-u|--unset|-s|-k|--signal|--kill-after|-n|--adjustment) 
                case "$w" in -u|--unset|-s|-k|--signal|--kill-after|-n|--adjustment) want=skip ;; esac ;;
            -C|--chdir) want=chdir ;;
            -*) ;;
            [0-9]*) ;;
            *) _PTU_CR_WHY="wv runs under '$w'"; return ;;
        esac
    done
}

# _ptu_enter_command_repo <payload-cwd> <command> <verb-regex> -- run the rest
# of the guard from the command's checkout (_ptu_command_repo), resolving
# project and hot zone afresh when it is not the payload cwd's, as the edit
# guard does for a file (wv-455739). A command that moves nowhere changes
# nothing: the guard keeps its own resolution. Returns _ptu_command_repo's 1
# (refuse) or 2 (no Weave checkout: nothing to enforce), reason in _PTU_WHY.
_ptu_enter_command_repo() {
    local top here rc=0
    _PTU_WHY=""
    top=$(_ptu_command_repo "$@") || rc=$?
    [ "$rc" -eq 3 ] && return 0
    if [ "$rc" -ne 0 ]; then _PTU_WHY="$top"; return "$rc"; fi
    # The project the guard would otherwise judge: WV_PROJECT_DIR, else the
    # payload cwd's checkout.
    here="${WV_PROJECT_DIR:-}"
    [ -n "$here" ] || { [ -n "$1" ] && [ -d "$1" ] && here=$(git -C "$1" rev-parse --show-toplevel 2>/dev/null); } || true
    [ -n "$here" ] && [ -d "$here" ] && here=$(cd "$here" && pwd -P)
    top=$(cd "$top" && pwd -P) || { _PTU_WHY="cannot enter $top"; return 1; }
    cd "$top" || { _PTU_WHY="cannot enter $top"; return 1; }
    if [ "$top" != "$here" ]; then
        unset WV_PROJECT_DIR WV_HOT_ZONE WV_DB WV
    fi
    export CLAUDE_PROJECT_DIR="$top"
}

# _ptu_checkout_unknown_deny <reason> -- refuse a close or claim whose checkout
# cannot be known (wv-7ab9d4): the guard could not evaluate it, so no rule was
# applied (policy contract: infrastructure_failure, not a rule's decision).
_ptu_checkout_unknown_deny() {
    jq -n --arg detail "$1" \
        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $detail}}'
}

# _ptu_fail_closed <reason> -- the edit guard could not run. It used to exit 0
# with a warning, so a half-installed library or a missing graph database
# admitted every edit with no claim (wv-187945). Owner ruling 2026-11-03: an
# edit to a file in a Weave checkout is blocked (exit 2) with the fix named;
# a non-edit tool, or a file in no Weave checkout, passes with the warning,
# since there is no claim to enforce there. Reads TOOL, TOOL_INPUT and
# _ptu_repo (the edited file's checkout) from the guard. The fix is Bash, which
# this guard does not block.
_ptu_fail_closed() {
    local reason="$1" root fix="wv self-update, then wv init-repo --update"
    case "${TOOL:-}" in
        Edit|Write|MultiEdit|NotebookEdit|apply_patch) ;;
        *) echo "⚠ Weave guard inactive: $reason" >&2; exit 0 ;;
    esac
    root="${_ptu_repo:-}"
    if [ -z "$root" ] && [ -z "$(_ptu_input_paths "$TOOL" "${TOOL_INPUT:-}")" ]; then
        root=$(git rev-parse --show-toplevel 2>/dev/null) || root=""
    fi
    if [ -z "$root" ] || [ ! -d "$root/.weave" ]; then
        echo "⚠ Weave guard inactive: $reason" >&2
        exit 0
    fi
    [ "$(git -C "$root" ls-tree HEAD -- install.sh scripts/wv 2>/dev/null | wc -l)" -eq 2 ] && fix="./install.sh"
    echo "🛑 Weave edit guard could not run: $reason." >&2
    echo "   Edits in $root are blocked until it can. Fix: $fix (wv-187945)." >&2
    exit 2
}

# ─── Edit guard (was pre-action.sh) ──────────────────────────────────────────
# Graph-first before edits: require a claimed, current, unblocked node with a
# Context Pack. Decisions live in the _hc_* helpers in wv-hook-common.sh; this
# wires them up and maps return codes onto exits.
#
# WV_PTU_RECHECK_STAMP=1 re-reads the Context Pack on a context-stamp hit
# instead of trusting the stamp. Dispatch sets it: on Codex it may be the only
# policy gate in a mixed-host session, so a stamp another host wrote is no
# authority to skip graph policy. Claude's adapter keeps the stamp, which saves
# a wv context call on every edit.
wv_ptu_edit_guard() (
    set -e; set +u; set +o pipefail
    _ptu_tag_hook
    # The wait budget's start, without a fork (bash 5); empty on older bash.
    _ptu_t0_us="${EPOCHREALTIME/[.,]/}"
    INPUT="$1"
    TOOL=$(echo "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)
    TOOL_INPUT=$(echo "$INPUT" | jq -r '.tool_input // empty' 2>/dev/null)

    # Judge the edit against the graph of the checkout the file is in, not the
    # hook's cwd (wv-455739). A harness pinned to one checkout guarded an edit
    # in a linked worktree with the first checkout's graph, so a peer's claim
    # there admitted it. When they differ, run from the file's checkout and let
    # project and hot zone resolve afresh -- both resolvers read the cwd.
    _ptu_repo=$(_ptu_edit_repo "$TOOL" "$TOOL_INPUT")
    if [ -n "$_ptu_repo" ] && [ "$_ptu_repo" != "$(git rev-parse --show-toplevel 2>/dev/null)" ]; then
        cd "$_ptu_repo" || _ptu_fail_closed "cannot enter $_ptu_repo"
        unset WV_PROJECT_DIR WV_HOT_ZONE WV_DB
    fi

    # Order matters: wv-resolve-project sets the WV_PROJECT_DIR wv-resolve-runtime reads.
    # A library that will not load fails closed for an edit (wv-187945).
    _ptu_source wv-resolve-project || _ptu_fail_closed "wv-resolve-project.sh could not be loaded"
    for _lib in wv-validate wv-config wv-hook-common; do _ptu_source "$_lib" || true; done
    _ptu_source wv-resolve-runtime || _ptu_fail_closed "wv-resolve-runtime.sh could not be loaded"
    declare -F wv_adopt_hook_session_id >/dev/null && wv_adopt_hook_session_id "${1:-}"
    command -v _hc_refresh >/dev/null 2>&1 \
        || _ptu_fail_closed "wv-hook-common.sh could not be loaded (wv-376de3)"
    _hc_refresh
    # The wv calls' budget runs from the guard's start (wv-3a8c06); without
    # EPOCHREALTIME, _hc_wv starts it at the first call.
    _HC_WV_START_US="${_ptu_t0_us:-}"

    # Liveness heartbeat (wv-4efe06): the last tool call's time. Session start
    # compares it with stop-check's last stop record to tell a session that died
    # mid-turn from one that stopped and then ended without SessionEnd.
    # Per session (wv-9a867a): a peer in the same checkout keeps its own.
    if [ -d "${_HC_HOT_ZONE:-}" ]; then
        _ptu_hb="${_HC_HOT_ZONE}/.session_heartbeat"
        declare -F wv_session_file >/dev/null && _ptu_hb=$(wv_session_file "$_HC_HOT_ZONE" heartbeat)
        date +%s > "$_ptu_hb" 2>/dev/null || true
    fi

    _hc_check_read_size "$TOOL" "$TOOL_INPUT" || exit 0
    # apply_patch is an edit whose paths are its patch headers: each one meets
    # the installed-copy guard, and the call classifies as an edit.
    CLASS_TOOL="$TOOL"
    if [ "$TOOL" = "apply_patch" ]; then
        CLASS_TOOL=Edit
        while IFS= read -r _path; do
            [ -n "$_path" ] || continue
            _hc_check_installed_path Edit "$(jq -cn --arg p "$_path" '{file_path:$p}')" || exit $?
        done < <(_ptu_input_paths "$TOOL" "$TOOL_INPUT")
    fi
    _hc_check_installed_path "$TOOL" "$TOOL_INPUT" || exit $?

    _hc_classify_tool "$CLASS_TOOL" "$TOOL_INPUT"
    _hc_check_payload "$INPUT" || exit $?
    [ "${_HC_BYPASS_CMD:-false}" = true ] && exit 0
    [ "${_HC_SHOULD_CHECK:-false}" = false ] && exit 0

    # A tool call whose every file is in no Weave checkout has no claim to
    # enforce (wv-7ab9d4). It was judged by the session checkout's phase and
    # claim instead, so a scratch file outside every repository was refused
    # for want of a claim there. The installed-copy guard and the payload check
    # above still apply.
    _ptu_any_path="" _ptu_weave_path=""
    while IFS= read -r _path; do
        [ -n "$_path" ] || continue
        _ptu_any_path=1
        if [ -n "$(_ptu_edit_repo Edit "$(jq -cn --arg p "$_path" '{file_path:$p}')")" ]; then
            _ptu_weave_path=1
            break
        fi
    done < <(_ptu_input_paths "$TOOL" "$TOOL_INPUT")
    [ -n "$_ptu_any_path" ] && [ -z "$_ptu_weave_path" ] && exit 0

    # No Weave project here is a decision, not a failure: nothing to enforce.
    if [ -z "${WV_PROJECT_DIR:-}" ] || [ ! -d "${WV_PROJECT_DIR}/.weave" ]; then exit 0; fi
    # A Weave project the guard cannot judge fails closed for an edit (wv-187945).
    [ -x "$WV" ] || _ptu_fail_closed "no runnable wv for ${WV_PROJECT_DIR} (looked for ${WV})"
    _hc_db_preflight \
        || _ptu_fail_closed "the graph database ${_HC_DB:-} is missing; run any wv command (e.g. wv status) to load it"
    _hc_init_hygiene_tally "$TOOL"

    PHASE_RC=0  # _hc_check_phase: 2 blocks the edit, other nonzero means stop-and-allow
    _hc_check_phase "${_HC_NEW_TOTAL:-}" "${_HC_WITH_ACTIVE:-}" "${_HC_TALLY_FILE:-}" || PHASE_RC=$?
    [ "$PHASE_RC" -eq 0 ] || { [ "$PHASE_RC" -eq 2 ] && exit 2; exit 0; }

    _hc_check_active_node "${_HC_NEW_TOTAL:-}" "${_HC_WITH_ACTIVE:-}" "${_HC_TALLY_FILE:-}" || exit $?
    _ptu_note active_node "$(echo "${_HC_ACTIVE_NODES:-[]}" | jq -r '.[0].id // empty' 2>/dev/null)"
    _hc_check_stale_node || exit $?
    _hc_resolve_primary_node || exit 0
    _ptu_note active_node "$_HC_NODE_ID"

    _hc_check_context_pack "$_HC_NODE_ID" || exit $?
    if [ "${_HC_CONTEXT_STAMP_HIT:-false}" = true ]; then
        [ "${WV_PTU_RECHECK_STAMP:-0}" = 1 ] || exit 0
        rm -f "$(resolve_context_stamp "$_HC_NODE_ID" "$_HC_HOT_ZONE")" 2>/dev/null || true
        _hc_check_context_pack "$_HC_NODE_ID" || exit $?
    fi
    _hc_check_contradictions "$_HC_NODE_ID" || exit $?
    _hc_check_blockers "$_HC_NODE_ID" || exit $?

    # The stamp is this owner's (wv-43d6be): it never satisfies another session.
    local _ptu_stamp
    if _ptu_stamp=$(resolve_context_stamp "$_HC_NODE_ID" "$_HC_HOT_ZONE"); then
        { (umask 077 && mkdir -p "${_ptu_stamp%/*}") && touch "$_ptu_stamp"; } 2>/dev/null || true
    fi
    exit 0
)

# The edit guard's adapter stops here. It is the slowest of the four Claude
# hooks, which run in parallel, so its time is the tool call's; bash parses a
# sourced file only as far as it executes, and the rest is about half the parse.
[ "${WV_PTU_EDIT_ONLY:-0}" = 1 ] && return 0

# ─── Claim preflight (was pre-claim-skills.sh) ───────────────────────────────
# Triggers on: wv work <id>, wv update <id> --status=active
wv_ptu_claim_guard() (
    set -e; set +u; set +o pipefail
    _ptu_tag_hook
    INPUT="$1"

    # Fast path: skip jq if stdin doesn't contain our trigger pattern
    case "$INPUT" in
        *"wv update"*"--status=active"*) ;;
        *"wv work"*) ;;
        *) exit 0 ;;
    esac

    _ptu_terminal_payload "$INPUT" || exit 0

    # Extract the command from Bash tool use.
    # Real PreToolUse payloads nest terminal commands under tool_input.{cmd,command},
    # while older tests used a top-level .command field.
    COMMAND=$(echo "$INPUT" | jq -r '.tool_input.cmd // .tool_input.command // .command // empty' 2>/dev/null)

    # Check if this is a claim command in either the old or current workflow.
    if [[ "$COMMAND" =~ wv[[:space:]]update[[:space:]]wv-[0-9a-f]{4,6}.*--status=active ]] || \
       [[ "$COMMAND" =~ wv[[:space:]]work[[:space:]]wv-[0-9a-f]{4,6} ]]; then
        # Extract the node ID
        NODE_ID=$(echo "$COMMAND" | grep -oE 'wv-[0-9a-f]{4,6}')

        # Read the node from the checkout the command runs in (wv-7ab9d4): a
        # worktree's claim was judged against the session checkout's graph.
        _PAYLOAD_CWD=$(echo "$INPUT" | jq -r '.cwd // empty' 2>/dev/null || echo "")
        _ptu_enter_command_repo "$_PAYLOAD_CWD" "$COMMAND" \
            'wv[[:space:]]+(work|update)[[:space:]]+wv-[0-9a-f]{4,6}' || {
            [ "$?" -eq 2 ] && exit 0
            _ptu_checkout_unknown_deny "Cannot check this claim: $_PTU_WHY. Run it from the node's checkout, either as the session cwd or after a literal cd <path> &&."
            exit 0
        }

        # Get node details
        _ptu_source wv-resolve-project || exit 0
        _ptu_source wv-hook-observe || _hc_observe() { return 0; }
        if [ -x "$WV" ]; then
            # wv show --json returns a compact object (not array) for single-ID queries.
            # Fail-open when node is missing or DB is unreadable — let wv work surface errors.
            NODE_JSON=$("$WV" show "$NODE_ID" --json 2>/dev/null || true)
            if [[ -z "$NODE_JSON" ]] || [[ "$NODE_JSON" = "[]" ]]; then
                exit 0
            fi

            NODE_TEXT=$(echo "$NODE_JSON" | jq -r '.text // ""' 2>/dev/null || echo "")
            HAS_SHIP_IT=$(echo "$NODE_JSON" | jq -r '.metadata | fromjson | has("done_criteria")' 2>/dev/null || echo "false")
            # The pre-mortem procedure and --risks= both write "risks"; a "premortem" key
            # (hand-written on older nodes, never written by a shipped procedure) is accepted
            # too, so a node with a real assessment is not nagged (finding wv-cd5ddb).
            HAS_PRE_MORTEM=$(echo "$NODE_JSON" | jq -r '.metadata | fromjson | (has("risks") or has("premortem"))' 2>/dev/null || echo "false")
            NODE_ALIAS=$(echo "$NODE_JSON" | jq -r '.alias // ""' 2>/dev/null || echo "")

            # Impact-grounded blast radius (advisory only). Replaces the static risk-string
            # heuristic with real graph coupling from `wv impact` (PROPOSAL §10, finding
            # wv-cd5ddb). Fail-open to an empty string so the claim is never errored or blocked.
            IMPACT_LINE=""
            IMPACT_JSON=$("$WV" impact --json "$NODE_ID" 2>/dev/null || true)
            if [[ -n "$IMPACT_JSON" ]] && echo "$IMPACT_JSON" | jq -se 'length == 1 and (.[0] | .)' >/dev/null 2>&1; then
                IMPACT_LINE=$(echo "$IMPACT_JSON" | jq -r '
                    (.impacted | length) as $n
                    | ([.impacted[].risk_score] | max // 0) as $maxr
                    | ([.impacted[] | select(.risk_score >= 0.5) | .node_id] | join(", ")) as $hi
                    | ((.affected_suites // []) | join(", ")) as $suites
                    | "Blast radius (wv impact): \($n) impacted, max risk_score \($maxr)"
                      + (if $hi != "" then "; high-risk: \($hi)" else "" end)
                      + (if $suites != "" then "; suites: \($suites)" else "" end)
                      + "."' 2>/dev/null || echo "")
            fi

            # Combined preflight (wv-7c28f4): evaluate ALL gates and report every
            # unmet one in a single answer, instead of serial discovery across retries.
            #   done_criteria missing   → required: deny (node is unplanned)
            #   alias missing           → required: deny (graph unreadable without short names)
            #   premortem/risks missing → advisory: never denies (wv-6e4798)
            # The advisory was listed among the "unmet gates" of the deny and told
            # the agent to satisfy all of them, and with no other gate unmet it
            # denied on its own on every retry: an advisory that blocked. It now
            # rides along with a deny under its own heading, or comes back as
            # context on a claim that proceeds.
            required="" advisory=""
            if [[ "$HAS_SHIP_IT" == "false" ]]; then
                required="${required}[1] done_criteria not set (wv guide --procedure=quality-gate) — use --criteria= on wv add, or: wv update $NODE_ID --metadata='{\"done_criteria\":[...]}'. "
            fi
            if [[ -z "$NODE_ALIAS" ]]; then
                required="${required}[2] alias not set — graph is unreadable without short names: wv update $NODE_ID --alias=<short-name>. "
            fi
            if [[ "$HAS_PRE_MORTEM" == "false" ]]; then
                advisory="risks/premortem not set — consider wv guide --procedure=pre-mortem, or record them with --risks= on wv add or wv update $NODE_ID --metadata='{\"risks\":[...]}'."
            fi
            # Each unmet gate is its own rule's decision (wv-664b7f).
            [[ "$HAS_SHIP_IT" == "false" ]] && _hc_observe claim_requires_done_criteria deny
            [[ -z "$NODE_ALIAS" ]] && _hc_observe claim_requires_alias deny
            [[ -n "$advisory" ]] && _hc_observe claim_premortem_advisory advisory
            if [[ -n "$required" ]]; then
                reason="Claim preflight for $NODE_ID ($NODE_TEXT) — required before claiming: $required"
                reason="${reason}Satisfy these, then re-run the claim."
                [[ -n "$advisory" ]] && reason="$reason Advisory, does not block the claim: $advisory"
                [[ -n "$IMPACT_LINE" ]] && reason="$reason $IMPACT_LINE"
                jq -n --arg reason "$reason" \
                    '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":$reason}}'
                exit 0
            fi
            if [[ -n "$advisory" ]]; then
                # No decision, only context: the host's normal permission flow
                # decides the claim, and the advice reaches the agent beside it.
                context="Claim preflight advisory for $NODE_ID, not a requirement; the claim proceeds: $advisory"
                [[ -n "$IMPACT_LINE" ]] && context="$context $IMPACT_LINE"
                jq -n --arg context "$context" \
                    '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":$context}}'
                exit 0
            fi
        fi
    fi

    # No suggestion needed — allow silently
    exit 0
)

# ─── Close verification (was pre-close-verification.sh) ──────────────────────
# Require verification evidence before closing work. Triggers on: wv done <id>
_agent_hook_mode() {
    [ "${WV_AGENT_MODE:-0}" = "1" ]
}

_agent_hook_progress() {
    _agent_hook_mode || return 0
    echo "[wv-agent-mode] pre-close: $1" >&2
}

_agent_hook_timeout_deny() {
    local stage="$1"
    local timeout_s="${WV_AGENT_HOOK_TIMEOUT:-15s}"
    jq -n \
        --arg detail "pre-close verification timed out during $stage after $timeout_s. Retry the close command, or run wv doctor --agent to inspect the agent environment." \
        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $detail}}'
    exit 0
}

_agent_hook_run() {
    local stage="$1"
    shift

    _agent_hook_progress "$stage"
    if _agent_hook_mode && [ "${WV_AGENT_TEST_TIMEOUT_STAGE:-}" = "$stage" ]; then
        return 124
    fi
    # The stage deadline is Weave's on every host (wv-ea88cd): wv_bound is
    # the one mechanism, perl-backed, with --foreground semantics (the stage
    # keeps the terminal's signals). Before, a host without timeout(1)
    # (macOS) ran the stage unbounded, up to the harness's own hook limit.
    declare -F wv_bound >/dev/null 2>&1 || _ptu_source wv-resolve-runtime || true
    if declare -F wv_bound >/dev/null 2>&1; then
        wv_bound "${WV_AGENT_HOOK_TIMEOUT:-15s}" "$@"
    else
        # The library did not load: refuse the stage as a timeout would,
        # rather than run it without a deadline.
        return 124
    fi
}

wv_ptu_close_guard() (
    set -e; set +u; set +o pipefail
    _ptu_tag_hook
    INPUT="$1"

    # Fast path: skip jq if stdin doesn't contain our trigger pattern
    case "$INPUT" in
        *"wv done"*) ;;
        *"wv ship-agent"*) ;;
        *"wv ship"*) ;;
        *) exit 0 ;;
    esac

    _ptu_terminal_payload "$INPUT" || exit 0

    # Extract the command from Bash tool use.
    # Real PreToolUse payloads nest terminal commands under tool_input.{cmd,command},
    # while older tests used a top-level .command field.
    COMMAND=$(echo "$INPUT" | jq -r '.tool_input.cmd // .tool_input.command // .command // empty' 2>/dev/null)

    # Check if this is a wv done/ship/ship-agent command
    if [[ "$COMMAND" =~ wv[[:space:]](done|ship|ship-agent)[[:space:]]wv-[0-9a-f]{4,6} ]]; then
        # Extract the node ID
        NODE_ID=$(echo "$COMMAND" | grep -oE 'wv-[0-9a-f]{4,6}')

        # Judge the close in the checkout the command runs in: the payload cwd,
        # or the `cd <dir>` before the verb (wv-7ab9d4). One that cannot be
        # known is refused: guessing the session cwd judged a worktree's close
        # against another checkout's history and uncommitted files.
        _PAYLOAD_CWD=$(echo "$INPUT" | jq -r '.cwd // empty' 2>/dev/null || echo "")
        # Anchor project resolution to the session cwd -- prevents a hot zone
        # race when the hook subshell's cwd is not the project dir.
        if [[ -n "$_PAYLOAD_CWD" ]] && [[ -d "$_PAYLOAD_CWD" ]]; then
            export CLAUDE_PROJECT_DIR="$_PAYLOAD_CWD"
            cd "$_PAYLOAD_CWD" 2>/dev/null || true
        fi
        _ptu_enter_command_repo "$_PAYLOAD_CWD" "$COMMAND" \
            'wv[[:space:]]+(done|ship|ship-agent)[[:space:]]+wv-[0-9a-f]{4,6}' || {
            [ "$?" -eq 2 ] && exit 0
            _ptu_checkout_unknown_deny "Cannot verify this close: $_PTU_WHY. Run wv done from the node's checkout, either as the session cwd or after a literal cd <path> &&."
            exit 0
        }
        _ptu_source wv-resolve-project || exit 0
        _ptu_source wv-validate || true
        # wv-822bea/wv-37e2e0: node_files (uncapped) is the authoritative
        # file-attribution table; metadata.touched_files is a capped (50-entry)
        # display copy of the same signal. Need _HC_DB to query node_files
        # directly below.
        _ptu_source wv-hook-common || true
        command -v _hc_refresh >/dev/null 2>&1 && _hc_refresh
        declare -F _hc_observe >/dev/null || _hc_observe() { return 0; }
        if [ -x "$WV" ]; then
            _agent_hook_progress "load node metadata"
            NODE_JSON=$(_agent_hook_run "node-json" "$WV" show "$NODE_ID" --json 2>/dev/null) || {
                rc=$?
                if [ "$rc" -eq 124 ]; then
                    _agent_hook_timeout_deny "node metadata lookup"
                fi
                exit 0
            }
            NODE_TEXT=$(echo "$NODE_JSON" | jq -r '.text // empty' 2>/dev/null || echo "")
            NODE_META=$(echo "$NODE_JSON" | jq -r '.metadata // "{}"' 2>/dev/null || echo "{}")
            NODE_TYPE=$(echo "$NODE_META" | jq -r '.node_kind // .type // "unknown"' 2>/dev/null || echo "unknown")
            # Node not in local DB (e.g. command targets a remote machine via SSH) — allow passthrough.
            NODE_EXISTS=$(echo "$NODE_JSON" | jq -r '.id // empty' 2>/dev/null || echo "")
            if [[ -z "$NODE_EXISTS" ]]; then
                exit 0
            fi
            IS_TRIVIAL=false
            if [[ "$NODE_TYPE" == "trails" ]] || [[ "$NODE_TYPE" == "breadcrumbs" ]] || [[ "$NODE_TEXT" =~ ^Test ]]; then
                IS_TRIVIAL=true
            fi

            if [[ "$NODE_TYPE" == "finding" ]]; then
                # Prefer explicit WV_CLI when provided, otherwise use the resolved project-local WV.
                _VF_BIN="${WV_CLI:-$WV}"
                if [[ -z "$_VF_BIN" ]]; then
                    _VF_BIN="wv"
                fi
                _VF_OUT=$("$_VF_BIN" validate-finding "$NODE_ID" 2>/dev/null || true)
                # Keep explicit false values; jq's `//` treats false as empty.
                _VF_VALID=$(printf '%s' "$_VF_OUT" | jq -r 'if has("valid") then (.valid | tostring) else "true" end' 2>/dev/null || echo "true")
                if [[ "$_VF_VALID" != "true" ]]; then
                    _hc_observe finding_close_requires_violation_type deny
                    _VF_ERRORS=$(printf '%s' "$_VF_OUT" | jq -r '.errors | join(", ")' 2>/dev/null || echo "unknown")
                    _VF_ENUM="${FINDING_VIOLATION_TYPES:-}"
                    jq -n \
                        --arg detail "finding node requires violation_type before close. Missing or invalid: $_VF_ERRORS${_VF_ENUM:+. Enum: $_VF_ENUM}. Minimal: wv update $NODE_ID --metadata='{\"finding\":{\"violation_type\":\"repo:hygiene\"}}'" \
                        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $detail}}'
                    exit 0
                fi
            fi

            # --skip-verification is checked BEFORE the attribution gate, not after
            # it (wv-e22386). The flag is the operator saying "this close does not
            # need the evidence path", and commit attribution is part of that path;
            # denying on attribution first made the flag unreachable for exactly the
            # closes it exists for, and the deny then advised an amend to satisfy a
            # requirement the caller had already waived.
            if [[ "$COMMAND" =~ --skip-verification ]]; then
                # The override is recorded, not silent (wv-664b7f); a trivial node
                # was never going to be asked for evidence, so there is nothing to bypass.
                [[ "$IS_TRIVIAL" == "false" ]] && _hc_observe close_requires_verification_evidence allow --skip-verification
                exit 0
            fi

            HAS_COMMIT_METADATA=$(echo "$NODE_META" | jq -r '((.commit // "") != "" or ((.commits // []) | length > 0))' 2>/dev/null || echo "false")
            if [[ "$HAS_COMMIT_METADATA" != "true" && "$IS_TRIVIAL" == "false" ]] \
                && git -C "$WV_PROJECT_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
                _agent_hook_progress "check commit hygiene"
                # Refresh index to clear stat-only mtime changes (hooks touch themselves on invocation)
                git -C "$WV_PROJECT_DIR" update-index --refresh >/dev/null 2>&1 || true
                # -z, then lines: touched_files holds raw names, and line mode
                # quoted a non-ASCII one, so a node's own dirty file never
                # matched and closing passed with it uncommitted (wv-b2293f).
                DIRTY_FILES=$(
                    {
                        _agent_hook_run "git diff" git -C "$WV_PROJECT_DIR" diff -z --name-only 2>/dev/null || {
                            rc=$?
                            [ "$rc" -eq 124 ] && _agent_hook_timeout_deny "git diff"
                        }
                        _agent_hook_run "git diff --cached" git -C "$WV_PROJECT_DIR" diff --cached -z --name-only 2>/dev/null || {
                            rc=$?
                            [ "$rc" -eq 124 ] && _agent_hook_timeout_deny "git diff --cached"
                        }
                        _agent_hook_run "git ls-files" git -C "$WV_PROJECT_DIR" ls-files -z --others --exclude-standard 2>/dev/null || {
                            rc=$?
                            [ "$rc" -eq 124 ] && _agent_hook_timeout_deny "git ls-files"
                        }
                    } | tr '\0' '\n' | sort -u | grep -v '^$' \
                      | grep -v '^\.weave/' \
                      | grep -v '^\.claude/hooks/' \
                      | grep -v '^\.claude/skills/' \
                      | grep -v '^\.claude/agents/' || true
                )
                # wv-e48993: scope the block to files THIS node touched (Edit/Write/
                # NotebookEdit attribution captured live by wv-touched-files.sh into
                # metadata.touched_files), not every dirty file in the repo. Blocking
                # on unrelated dirt from an earlier, already-closed session forces
                # the wrong remedy -- committing foreign work under THIS node's
                # Weave-ID -- or leaving a finished node open. When touched_files is
                # empty/absent (no signal -- a non-Claude-Code session, or a node
                # older than this tracking), fall back to the prior strict behavior
                # and block on any dirt, since we can't tell foreign from own.
                #
                # wv-822bea/wv-37e2e0: metadata.touched_files is capped at 50 paths
                # (wv-touched-files.sh's WV_TOUCHED_NODE_CAP) -- a node whose 51st
                # touched file drops off the ring can fail this ownership check even
                # though that file is still genuinely its own, and the gate would
                # then treat a dirty 51st file as foreign. node_files is the same
                # attribution signal written UNCAPPED (INSERT OR IGNORE, no trim) --
                # union both so the cap only ever ADDS false-foreign risk, never
                # subtracts real ownership.
                TOUCHED_FILES=$(echo "$NODE_META" | jq -r '(.touched_files // [])[]' 2>/dev/null || true)
                NODE_FILES_DB=""
                _PCV_DB="${WV_DB:-${_HC_DB:-}}"
                if [ -n "$_PCV_DB" ] && command -v sql_escape >/dev/null 2>&1; then
                    NODE_FILES_DB=$(_agent_hook_run "node_files lookup" sqlite3 "$_PCV_DB" \
                        "SELECT path FROM node_files WHERE node_id='$(sql_escape "$NODE_ID")';" 2>/dev/null || true)
                fi
                # wv-cdafa1: inside an E5 capture window an edit's attribution
                # waits in a queue until wv done itself applies it, after this
                # guard has run. A queued path is already the node's own.
                NODE_FILES_QUEUED=""
                if [ -n "$_PCV_DB" ] && _ptu_source wv-attribution; then
                    NODE_FILES_QUEUED=$(wv_attribution_pending "$_PCV_DB" "$NODE_ID" || true)
                fi
                OWN_FILES=$(printf '%s\n%s\n%s\n' "$TOUCHED_FILES" "$NODE_FILES_DB" "$NODE_FILES_QUEUED" \
                    | sed '/^$/d' | sort -u)
                if [[ -n "$OWN_FILES" ]]; then
                    OWN_DIRTY=$(comm -12 <(printf '%s\n' "$DIRTY_FILES" | sort -u) <(printf '%s\n' "$OWN_FILES" | sort -u))
                else
                    OWN_DIRTY="$DIRTY_FILES"
                fi
                if [[ -n "$OWN_DIRTY" ]]; then
                    _hc_observe close_requires_committed_work deny
                    DIRTY_SAMPLE=$(echo "$OWN_DIRTY" | head -3 | paste -sd ', ' -)
                    jq -n \
                        --arg detail "Commit work before close. Non-.weave changes are still uncommitted: $DIRTY_SAMPLE. Run git add <files> && git commit while $NODE_ID is active, then retry wv done." \
                        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $detail}}'
                    exit 0
                fi

                ATTRIBUTED_COMMITS=$(_agent_hook_run "git log Weave-ID" git -C "$WV_PROJECT_DIR" log --format="%H" --grep="Weave-ID: $NODE_ID" --since="90 days ago" 2>/dev/null | head -10) || {
                    rc=$?
                    [ "$rc" -eq 124 ] && _agent_hook_timeout_deny "git log Weave-ID"
                }
                if [[ -z "$ATTRIBUTED_COMMITS" ]]; then
                    ATTRIBUTED_COMMITS=$(_agent_hook_run "git log node-id" git -C "$WV_PROJECT_DIR" log --format="%H" --grep="$NODE_ID" --since="90 days ago" 2>/dev/null | head -10) || {
                        rc=$?
                        [ "$rc" -eq 124 ] && _agent_hook_timeout_deny "git log node-id"
                    }
                fi
                if [[ -z "$ATTRIBUTED_COMMITS" ]]; then
                    _hc_observe close_requires_attributed_commit deny
                    jq -n \
                        --arg detail "No commit attributed to $NODE_ID. Make a commit while $NODE_ID is active so prepare-commit-msg adds the Weave-ID: $NODE_ID trailer, then retry wv done. If the work is already committed, add the trailer to a NEW commit (an empty one is fine: git commit --allow-empty) rather than amending — the earlier commit may already be pushed, and rewriting a pushed commit orphans the refs recorded against it. For a close that does not need the evidence path, use --skip-verification." \
                        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $detail}}'
                    exit 0
                fi
            fi

            # Check for --skip-verification flag
            _agent_hook_progress "check verification inputs"
            if [[ "$COMMAND" =~ --skip-verification ]]; then
                exit 0
            fi

            # Inline verification flags satisfy the requirement without a prior wv update
            if [[ "$COMMAND" =~ --verification-method= ]] || [[ "$COMMAND" =~ --verification-evidence= ]] || [[ "$COMMAND" =~ --verification-evidence-file= ]]; then
                exit 0
            fi

            # Check if verification metadata already exists
            HAS_VERIFICATION=$(echo "$NODE_META" | jq -r 'has("verification")' 2>/dev/null || echo "false")

            # Also check old schema for backward compatibility
            HAS_LEGACY_VERIFICATION=$(echo "$NODE_META" | jq -r '(has("verification_method") or has("verification_evidence"))' 2>/dev/null || echo "false")

            # Require verification for non-trivial work
            if [[ "$HAS_VERIFICATION" == "false" && "$HAS_LEGACY_VERIFICATION" == "false" ]]; then
                if [[ "$IS_TRIVIAL" == "false" ]]; then
                    # wv-734186: verification_method/verification_evidence were
                    # only ever askable at THIS close-time gate -- "what would
                    # count as done" was discovered as a fresh question once
                    # the work was already finished. wv add --verification-plan
                    # lets it be recorded upfront; surface it back here as a
                    # reminder if one was recorded, so answering the gate means
                    # confirming the plan rather than inventing one cold.
                    _VF_PLAN=$(echo "$NODE_META" | jq -r '.verification_plan // empty' 2>/dev/null)
                    _VF_PLAN_HINT=""
                    if [[ -n "$_VF_PLAN" ]]; then
                        _VF_PLAN_HINT=" Recorded plan: \"$_VF_PLAN\" — confirm it held and cite the evidence."
                    fi
                    # PreToolUse soft deny (exit 0 + hookSpecificOutput JSON)
                    # Schema: hookSpecificOutput.permissionDecision (current API, not deprecated top-level)
                    # "deny" is lowercase — "DENY" silently fails (original bug)
                    _hc_observe close_requires_verification_evidence deny
                    jq -n \
                        --arg node "$NODE_ID" \
                        --arg detail "Run: wv done $NODE_ID --verification-method=\"make check\" --verification-evidence=\"all tests pass\" ... — or wv update $NODE_ID --metadata='{\"verification_method\":\"...\"}' first — or --skip-verification for trivial tasks.${_VF_PLAN_HINT}" \
                        '{hookSpecificOutput: {hookEventName: "PreToolUse", permissionDecision: "deny", permissionDecisionReason: $detail}}'
                    exit 0
                fi
            fi
        fi
    fi

    # No issues found — allow the command to proceed
    exit 0
)

# ─── Bash duplicate and poller lock (was bash-dedup.sh) ──────────────────────
# Block duplicate long-running Bash commands.
#
# When make check / wv sync --gh / git push / etc. go to background, Claude Code
# can issue the same command again before the first finishes. This guard keeps
# a per-repo lock file to detect and deny duplicates.
#
# Lock lifecycle:
#   PreToolUse  (this guard) — creates lock atomically with phase=pending, denies if locked
#   PostToolUse (bash-dedup-post.sh) — promotes background to phase=running; clears foreground
#   SessionStart (session start) — clears all locks (cross-session stale cleanup)
#   Liveness check — pending locks expire after GRACE_PERIOD; running locks expire after TTL
#
# Dispatch runs this guard last for Codex, so a call another guard refuses never
# takes a lock, and its PostToolUse releases it (wv-594381). Codex runs every
# command in the foreground, so its locks never reach the running phase.
#
# Two-phase lock (fixes orphaned locks from hard-blocked tool calls):
#   pending — lock was created in PreToolUse but PostToolUse has not yet confirmed
#             that the tool actually ran. Expires after GRACE_PERIOD (120s).
#             Covers the window between a PreToolUse block (tool denied, PostToolUse
#             never fires) and the next attempt.
#   running — PostToolUse confirmed the tool started (background path only).
#             Expires after TTL. Foreground completions skip this state; PostToolUse
#             clears the lock directly.
#
# Why GRACE_PERIOD=120s: all foreground commands protected here complete in <90s
# (sync/push/install <60s; make check foreground ~90s). 120s gives 30s headroom.
# Background commands are promoted to "running" by PostToolUse within ~2s of
# launch, so GRACE_PERIOD is irrelevant for them.
#
# Concurrency safety: lock is acquired with set -o noclobber (atomic O_EXCL
# semantics). Two simultaneous PreToolUse calls cannot both succeed.
#
# Hook parallelism: Claude Code runs all matching PreToolUse hooks concurrently.
# If another hook hard-blocks the tool (exit 2), PostToolUse does not fire and
# the lock is orphaned. GRACE_PERIOD is the self-healing mechanism for this case.

# _first_live_bg_lock -- live background-lock scan (shared by the poller guard).
# Prints "<lock-key>|<original-cmd>" for the first running lock whose background
# task is still alive, else nothing. Liveness is the same signal the lock
# expiry uses: a running lock's task-output file still held by a process (fuser
# /lsof) means in-flight; once released the task has finished and the lock is
# treated as stale (skipped). With no task id (foreground) or no fuser/lsof,
# fall back to a generous age window so a fresh lock still reads as live.
_first_live_bg_lock() {
    local lf key phase epoch task_id cmd now age out claude_uid
    now=$(date +%s)
    claude_uid=$(id -u 2>/dev/null || echo "$UID")
    for lf in "$LOCK_DIR"/*.lock; do
        [[ -f "$lf" ]] || continue
        epoch=$(sed -n '1p' "$lf" 2>/dev/null || echo 0)
        phase=$(sed -n '2p' "$lf" 2>/dev/null || echo running)
        cmd=$(sed -n '3p'  "$lf" 2>/dev/null || echo "(unknown)")
        task_id=$(sed -n '4p' "$lf" 2>/dev/null || echo "")
        [[ "$phase" == "running" ]] || continue
        [[ "$epoch" =~ ^[0-9]+$ ]] || continue
        age=$(( now - epoch ))
        key="${lf##*/}"; key="${key%.lock}"
        if [[ "$task_id" =~ ^[a-z0-9]+$ ]]; then
            out=$(ls "/tmp/claude-${claude_uid}"/*/*/tasks/"${task_id}".output 2>/dev/null | head -1 || echo "")
            if [[ -n "$out" ]]; then
                if command -v fuser >/dev/null 2>&1; then
                    fuser "$out" >/dev/null 2>&1 || continue   # released → finished → stale
                elif command -v lsof >/dev/null 2>&1; then
                    lsof "$out" >/dev/null 2>&1 || continue
                elif [[ "$age" -ge 600 ]]; then
                    continue
                fi
                printf '%s|%s\n' "$key" "$cmd"
                return 0
            fi
        fi
        # No task id / output file gone: a recently-created running lock is
        # probably still live — use the age window.
        if [[ "$age" -lt 600 ]]; then
            printf '%s|%s\n' "$key" "$cmd"
            return 0
        fi
    done
    return 1
}

wv_ptu_dedup_guard() (
    set -e; set +u; set +o pipefail
    _ptu_tag_hook
    INPUT="$1"

    GRACE_PERIOD=120   # seconds before a pending lock is treated as stale
    SPAWN_WINDOW=10    # seconds a pending lock denies before its process can be seen

    TOOL=$(echo "$INPUT" | jq -r '.tool_name // empty' 2>/dev/null)

    [[ "$TOOL" != "Bash" && "$TOOL" != "run_in_terminal" ]] && exit 0

    CMD=$(echo "$INPUT" | jq -r '.tool_input.command // .tool_input.cmd // empty' 2>/dev/null)
    [[ -z "$CMD" ]] && exit 0

    # ── Strip quoted argument regions before classifying ───────────────────────
    # A substring like `make check` inside `--learning="... make check passes ..."`
    # must NOT trigger the make-build lock — the user is writing prose into a
    # quoted argument, not invoking make. sed removes "..." and '...' regions so
    # the regexes only see the outer shell syntax. Escaped quotes are rare in the
    # commands we match; failing-closed (not matching) is safe.
    CMD_STRIPPED=$(printf '%s' "$CMD" | sed -E 's/"[^"]*"//g; s/'"'"'[^'"'"']*'"'"'//g')

    # ── Classify command and assign TTL (seconds) ──────────────────────────────
    # TTL applies to phase=running (background commands). Must reflect realistic
    # worst-case completion time for each command type. All anchors use structural
    # shell separators (^, ;, &, |, whitespace) — they are evaluated against
    # CMD_STRIPPED, so substrings inside quoted arguments cannot match.

    LOCK_KEY=""
    TTL=0

    # ── Busy-wait poller detection ─────────────────────────────────────────────
    # An `until …; do … sleep N; done` / `while …; do … sleep N; done` loop spawned
    # to watch a backgrounded task is the anti-pattern this guard closes: it is not a
    # classified expensive command, so without this check it sails past the lock and
    # busy-waits (the v1.59.1 zombie-watcher regression). Detected on CMD_STRIPPED so
    # the words "until"/"sleep" inside a quoted argument (prose) do not trigger it.
    # The deny decision is gated on an actually-live background lock below, so a
    # legitimate poll loop with nothing in flight is still allowed.
    IS_POLLER=false
    if [[ "$CMD_STRIPPED" =~ (^|[;&|[:space:]])(until|while)[[:space:]] ]] \
       && [[ "$CMD_STRIPPED" =~ (^|[;&|[:space:]])sleep[[:space:]] ]]; then
        IS_POLLER=true
    fi

    if [[ "$CMD_STRIPPED" =~ (^|[;[:space:]])(make[[:space:]]+(check|test|build)|make[[:space:]]*$) ]]; then
        LOCK_KEY="make-build"
        TTL=600      # 10 min — covers slow CI machines (local suite runs ~90s)
    elif [[ "$CMD_STRIPPED" =~ (^|[[:space:]]*[;&|]+[[:space:]]*)wv[[:space:]]+sync ]]; then
        LOCK_KEY="wv-sync"
        TTL=60       # sync completes in <15s under normal conditions
    elif [[ "$CMD_STRIPPED" =~ (^|[[:space:]]*[;&|]+[[:space:]]*)git[[:space:]]+commit ]]; then
        LOCK_KEY="git-commit"
        TTL=600      # pre-commit hook runs impact-selected test suites; p95 373s (test-core)
    elif [[ "$CMD_STRIPPED" =~ (^|[[:space:]]*[;&|]+[[:space:]]*)git[[:space:]]+push ]]; then
        LOCK_KEY="git-push"
        TTL=60       # push to remote; allow up to 60s for slow connections
    elif [[ "$CMD_STRIPPED" =~ (^|[[:space:]])\.\/install\.sh ]]; then
        LOCK_KEY="install"
        TTL=120      # first-run install can be slow; <2min in practice
    elif [[ "$CMD_STRIPPED" =~ (^|[;[:space:]])npm[[:space:]]+(run|test|build|install) ]]; then
        LOCK_KEY="npm-build"
        TTL=300      # npm install can be slow on cold cache
    elif [[ "$CMD_STRIPPED" =~ (^|[;[:space:]])poetry[[:space:]]+run[[:space:]]+pytest ]]; then
        LOCK_KEY="pytest"
        TTL=120      # test suite runs in <90s
    fi

    # A normal command with no lock key and not a poller: nothing to do.
    [[ -z "$LOCK_KEY" && "$IS_POLLER" != "true" ]] && exit 0

    # ── Repo hash ─────────────────────────────────────────────────────────────
    # md5sum is wv-resolve-runtime's portable stand-in (wv-7d7d41); the old
    # md5sum || md5 || sha256sum chain never fell through, since a pipeline's
    # status is cut's.
    # Per-uid and created through the hot-zone base guard (wv-80be32).
    _ptu_source wv-resolve-runtime || exit 0
    REPO_ROOT=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
    # Use echo (not printf) to match the newline convention used by all other hooks
    # and wv-config.sh — they all hash "$REPO_ROOT\n". Diverging here causes a
    # different hash and a different lock directory from the rest of the system.
    REPO_HASH=$(echo "$REPO_ROOT" | md5sum 2>/dev/null | cut -c1-8)
    REPO_HASH=${REPO_HASH:-default}
    # Keyed by session as well (wv-da7c28): another session's command never
    # denies this one. A call naming no session shares the repository's lock,
    # and its deny says so, since the holder may be a session whose
    # notification never reaches this one.
    _dd_session=$(hook_session_lock_key "$INPUT")
    LOCK_DIR=$(resolve_bash_lock_dir "$REPO_HASH" "$_dd_session")
    _dd_wait="wait for the task-notification"
    [ -n "$_dd_session" ] || _dd_wait="this call names no session, so the lock is shared by every session on this repository: wait for the task-notification if the previous command is yours, else for the lock to lapse"
    hot_zone_ensure "$LOCK_DIR" || exit 0

    # Name the rule when denying (wv-664b7f). Loaded only past the fast exits, so
    # the common allow path pays nothing for it.
    _ptu_source wv-hook-observe || _hc_observe() { return 0; }

    # ── Poller guard ────────────────────────────────────────────────────────────
    # Deny a busy-wait loop only while a tracked background task is actually live —
    # that is exactly the regression (background a commit/make, then spawn a watcher
    # loop instead of yielding for the completion notification). With nothing in
    # flight the loop is allowed, so legitimate `until cond; do sleep; done` waits
    # are unaffected.
    if [[ "$IS_POLLER" == "true" ]]; then
        _live=$(_first_live_bg_lock || true)
        if [[ -n "$_live" ]]; then
            _lkey="${_live%%|*}"
            _lcmd="${_live#*|}"
            _hc_observe no_busy_wait_polling deny
            jq -n --arg key "$_lkey" --arg prev "$_lcmd" \
                '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":("Busy-wait poller blocked: a background [\($key)] task is still running. Do not poll it with until/while+sleep — yield the turn and the harness will send a task-notification when it completes. Running: \($prev)")}}'
            exit 0
        fi
        # No live background task — allow the loop. (If it also matched a lock key,
        # the loop form is pathological for that command; we still allow without
        # taking the key lock, which is harmless.)
        exit 0
    fi

    LOCK_FILE="${LOCK_DIR}/${LOCK_KEY}.lock"
    # The lock keeps one line per field, so it stores the command's first line;
    # a multi-line command would otherwise spill into the task-id line.
    CMD_LINE1=${CMD%%$'\n'*}

    # ── Check for existing lock ────────────────────────────────────────────────
    # Lock file format (4 lines):
    #   line 1: epoch timestamp of lock creation
    #   line 2: phase — "pending" or "running"
    #   line 3: original command
    #   line 4: backgroundTaskId (set by bash-dedup-post.sh on promotion to running;
    #            empty string for foreground commands or when ID was unavailable)

    if [[ -f "$LOCK_FILE" ]]; then
        LOCK_EPOCH=$(sed -n '1p' "$LOCK_FILE" 2>/dev/null || echo "0")
        LOCK_PHASE=$(sed -n '2p' "$LOCK_FILE" 2>/dev/null || echo "running")
        PREV_CMD=$(sed -n '3p'  "$LOCK_FILE" 2>/dev/null || echo "(unknown)")
        TASK_ID=$(sed -n '4p'   "$LOCK_FILE" 2>/dev/null || echo "")
        NOW=$(date +%s)

        # Guard: treat non-integer epoch as stale
        if [[ "$LOCK_EPOCH" =~ ^[0-9]+$ ]]; then
            LOCK_AGE=$(( NOW - LOCK_EPOCH ))
        else
            LOCK_AGE=$GRACE_PERIOD  # force stale
        fi

        # Backward compat: old 2-line format has cmd on line 2 (not a phase keyword).
        # Treat any unrecognised phase as "running" (conservative: use TTL).
        if [[ "$LOCK_PHASE" != "pending" && "$LOCK_PHASE" != "running" ]]; then
            PREV_CMD="$LOCK_PHASE"  # line 2 was the cmd in old format; capture before overwrite
            LOCK_PHASE="running"
        fi

        # ── Liveness check for running locks ──────────────────────────────────
        # bash-dedup-post.sh stores the backgroundTaskId in lock line 4 on promotion.
        # Claude Code writes task output to: /tmp/claude-*/*/tasks/<taskId>.output
        # If no process has that file open (fuser/lsof), the background subprocess
        # has exited and the lock is stale — regardless of TTL.
        # Falls back to TTL if task ID unknown or fuser/lsof unavailable.
        if [[ "$LOCK_PHASE" == "running" && "$TASK_ID" =~ ^[a-z0-9]+$ ]]; then
            # Glob for the task output file — path is /tmp/claude-<uid>/<repo-slug>/<session>/tasks/<id>.output
            # Restrict to our own UID so cross-user TASK_ID collisions cannot
            # trick us into reading another user's output file (security L4).
            CLAUDE_UID=$(id -u 2>/dev/null || echo "$UID")
            OUTPUT_FILE=$(ls "/tmp/claude-${CLAUDE_UID}"/*/*/tasks/"${TASK_ID}".output 2>/dev/null | head -1 || echo "")
            if [[ -n "$OUTPUT_FILE" ]]; then
                if command -v fuser >/dev/null 2>&1; then
                    # fuser exits 1 when no process has the file open
                    fuser "$OUTPUT_FILE" >/dev/null 2>&1 || LOCK_AGE=$TTL
                elif command -v lsof >/dev/null 2>&1; then
                    lsof "$OUTPUT_FILE" >/dev/null 2>&1 || LOCK_AGE=$TTL
                fi
                # No fuser/lsof: fall through to TTL-based check
            fi
            # Output file not found: task may not have written yet (very recent launch)
            # or file was cleaned up. Fall through to TTL — safe, conservative.
        fi

        # ── Liveness check for pending locks (wv-d3af9a) ──────────────────────
        # A command another PreToolUse hook blocks (e.g. the wv done verification
        # gate) never starts, so PostToolUse never clears its pending lock, and that
        # lock denied the corrected retry and every wv sync --gh for the whole grace
        # period. A pending lock denies only while its command is really running:
        # the harness runs a tool command as `bash -c ... <command>`, so its first
        # line shows in the process table. Inside SPAWN_WINDOW an identical command
        # still denies unchecked, since two identical calls issued together arrive
        # before either process exists; a different command is checked at once, so
        # a retry corrected after a refusal is not denied for 10s (wv-5362e2).
        # ps is captured first so the search cannot match its own grep.
        _dd_reason="already running — ${_dd_wait} before re-issuing"
        if [[ "$LOCK_PHASE" == "pending" ]] && { [[ "$LOCK_AGE" -ge "$SPAWN_WINDOW" ]] || [[ "$PREV_CMD" != "$CMD_LINE1" ]]; }; then
            _dd_needle=${PREV_CMD%%$'\n'*}
            _dd_needle=${_dd_needle:0:80}
            _dd_procs=$(ps -eo args= 2>/dev/null || true)
            if [[ -n "$_dd_procs" && -n "$_dd_needle" ]] && ! grep -qF -- "$_dd_needle" <<< "$_dd_procs"; then
                LOCK_AGE=$GRACE_PERIOD   # never started: stale
            fi
        elif [[ "$LOCK_PHASE" == "pending" ]]; then
            # Unchecked, so the deny must not claim the earlier call is running.
            # Constant text: the age is in the bracket, so the reason has no clock.
            _dd_reason="the identical call has not been seen running yet; if another hook refused it, it never ran, so re-issue it once the lock is ${SPAWN_WINDOW}s old"
        fi

        if [[ "$LOCK_PHASE" == "pending" ]]; then
            THRESHOLD=$GRACE_PERIOD
            PHASE_LABEL="pending, blocked or slow-start"
        else
            THRESHOLD=$TTL
            PHASE_LABEL="running"
        fi

        if [[ "$LOCK_AGE" -lt "$THRESHOLD" ]]; then
            _hc_observe no_duplicate_inflight_command deny
            jq -n --arg key "$LOCK_KEY" --arg prev "$PREV_CMD" \
                   --argjson age "$LOCK_AGE" --arg phase "$PHASE_LABEL" --arg reason "$_dd_reason" \
                '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":("Duplicate command blocked [\($key), \($age)s old, \($phase)]: \($reason). Previous: \($prev)")}}'
            exit 0
        fi
        # Lock expired or stale pending — clear before atomic acquisition
        rm -f "$LOCK_FILE"
    fi

    # ── Atomic lock acquisition (O_EXCL via noclobber — no TOCTOU) ────────────────
    # set -o noclobber makes '>' fail if the file already exists. Two concurrent
    # invocations racing here will have exactly one succeed and one fall through to
    # the "already locked" denial path.

    LOCK_CONTENT="$(date +%s)
pending
${CMD_LINE1}"

    if (set -o noclobber; printf '%s\n' "$LOCK_CONTENT" > "$LOCK_FILE") 2>/dev/null; then
        exit 0  # Lock acquired — allow command
    fi

    # Race: another invocation just acquired the lock between our check and write
    PREV_CMD=$(sed -n '3p' "$LOCK_FILE" 2>/dev/null || echo "(unknown)")
    _hc_observe no_duplicate_inflight_command deny
    jq -n --arg key "$LOCK_KEY" --arg prev "$PREV_CMD" --arg wait "$_dd_wait" \
        '{"hookSpecificOutput":{"hookEventName":"PreToolUse","permissionDecision":"deny","permissionDecisionReason":("Duplicate command blocked [\($key)]: just acquired by concurrent call — \($wait). Previous: \($prev)")}}'
    exit 0
)
