#!/usr/bin/env bash
# wv-gate-pool.sh — the bounded parallel suite pool shared by the pre-commit
# and pre-push gates (wv-8138ec, wv-862ac0).
#
# Sourced by: scripts/hooks/pre-commit-weave.sh, scripts/hooks/pre-push-weave.sh
# The caller provides: hook_progress <msg>, REPO_ROOT, WV, _pc_files_csv (the file set results are keyed on), and
# optionally _pc_pool_context (precommit|prepush, passed to suites as
# WV_GATE_CONTEXT), _pc_pool_reuse (staged|worktree, which content the
# ledger reuse check fingerprints; off, none: every suite runs) and
# _pc_pool_record (0: write no ledger rows; a candidate lane, S2b wv-7ee8fe).
# wv-clock.sh, sourced here, provides the clock readings and hook_duration_ms
# (kept where the caller defines its own).
# Entry point: run_hook_suites.
# P3c (wv-7edbcb): WV_GATE_AUDIT=shadow turns on the shadow sample, else the
# checkout's own git config weave.gateAudit=shadow (wv-4f4141), and
# WV_GATE_AUDIT_LOG names the audit store (default: the durable-data path).
# shellcheck disable=SC2153 # REPO_ROOT is the caller's, named above

# Resolve beside this pool, including in a protected candidate tree.
# shellcheck source=scripts/lib/wv-scratch.sh
source "$(dirname "${BASH_SOURCE[0]}")/wv-scratch.sh"
# shellcheck source=scripts/lib/wv-clock.sh
source "$(dirname "${BASH_SOURCE[0]}")/wv-clock.sh"
_GATE_SUITE_LIB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
unset WV_GATE_EXECUTION_MODE

# ── Suite pool (wv-8138ec) ── The selected suites run concurrently, at most
# hook_gate_jobs at a time. Every suite already isolates itself (temp hot zone,
# temp repos, temp HOME): make check runs the same suites four at a time through
# tests/run-all.sh. What the pool must not share is the ledger, so workers only
# run the suite and write "<rc> <ms>" to a file; the parent alone calls
# test-record, one suite at a time, after the last suite has finished (the
# ledger is in the live DB, which some suites read). Output is captured per
# suite and replayed in selection order, not interleaved.

# hook_gate_jobs — the pool bound: WV_GATE_JOBS, else 4 (run-all.sh's default
# too). WV_GATE_JOBS=1 is the serial gate. `wait -n` needs bash 4.3, so an
# older bash (macOS /bin/bash 3.2) runs serially. Not run-all.sh's test-jobs
# knob: tests/test-test-hook-registry.sh reads any name with that prefix in
# production code as a test-injection hook, which this is not.
# WV_GATE_LANE_JOBS comes first: it is a candidate lane's share of the bound,
# set by gate_lanes_run (wv-d7af8d). A name of its own, because config.env,
# which the hook sources with set -a, could otherwise replace the share with
# the user's WV_GATE_JOBS; the suite worker strips it, so no suite inherits it.
hook_gate_jobs() {
    local j="${WV_GATE_LANE_JOBS:-${WV_GATE_JOBS:-4}}"
    case "$j" in
        ''|*[!0-9]*|0)
            echo "Weave gate: WV_GATE_JOBS='$j' is not a positive integer — using 4" >&2
            j=4 ;;
    esac
    if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] || { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 3 ]; }; then
        j=1
    fi
    echo "$j"
}

# _pc_outcome <suite> <outcome> [detail] -- L0 of the gate-tax proposal
# (wv-f8c0ae): one line per selected suite in the gate's outcomes file, when
# its hook made one (_GATE_OUTCOMES_FILE, never exported; a candidate lane's
# hook makes its own in its lane directory, which the starting gate counts for
# the lane's label, wv-e7456f). outcome is ran, reused, dropped_absent,
# not_run_after_failure, skip or lost; detail says why (an exit code, the
# reused input key, the prior state of a frozen suite that ran). Best-effort,
# as the gate record is: a line that cannot be written changes nothing.
_pc_outcome() {
    [ -n "${_GATE_OUTCOMES_FILE:-}" ] || return 0
    printf '%s\t%s\t%s\n' "$1" "$2" "${3:-}" >> "$_GATE_OUTCOMES_FILE" 2>/dev/null || true
}

# _pc_outcomes_flush -- the outcome of every suite the pool meant to run,
# read from gate_pool_run's order and results (bash's dynamic scope).
_pc_outcomes_flush() {
    local i d
    for i in "${order[@]}"; do
        d=${_pc_run_done[$i]:-}
        case "$d" in
            '') _pc_outcome "${_pc_q_suite[$i]}" not_run_after_failure "${_pc_q_why[$i]:-}" ;;
            skip|lost) _pc_outcome "${_pc_q_suite[$i]}" "$d" "${_pc_q_why[$i]:-}" ;;
            *) _pc_outcome "${_pc_q_suite[$i]}" ran "exit=$d;${_pc_q_why[$i]:-}" ;;
        esac
    done
}

# gate_pool_require_present <suites-json> <present-fn> <retired-record-text>
# — the selection without the suites that may be absent, on stdout. present-fn
# <suite> answers 0 present, 1 absent, anything else unknown. A suggestion
# (declared false: a changed suite's own run) may be
# absent, and so may a declared suite the retirement record names; any other
# declared suite that is absent refuses the gate: a preserved route whose suite
# is gone is not a passed check (R3, wv-fb861c). A selection from a router that
# does not say counts every suite as declared. Exits 1 on a refusal; callers
# run it in a command substitution and must check its status.
gate_pool_require_present() {
    local json=$1 present=$2 retired=$3 name declared rc drop='[]'
    while IFS=$'\t' read -r name declared; do
        [ -n "$name" ] || continue
        rc=0; "$present" "$name" || rc=$?
        case "$rc" in
            0) continue ;;
            1) ;;
            *) echo "✗ Weave gate: $present $name (status $rc): cannot tell whether the selected suite is present — refusing" >&2
               exit 1 ;;
        esac
        if [ "$declared" = true ]; then
            if ! awk -v s="$name" '$0 !~ /^[[:space:]]*#/ && $2 == s { f = 1 } END { exit !f }' <<< "$retired"; then
                echo "✗ Weave gate: the test map selects $name, but the judged tree does not contain it — refusing rather than counting it as passed." >&2
                echo "  To delete a suite, first commit its retirement (.weave/test-map-retired.conf) with its routes removed, then delete it (wv-fb861c)." >&2
                exit 1
            fi
            hook_progress "selected suite $name is absent and retired; not run"
            _pc_outcome "$name" dropped_absent retired
        else
            hook_progress "suggested suite $name does not exist; not run"
            _pc_outcome "$name" dropped_absent suggestion
        fi
        drop=$(jq -c --arg n "$name" '. + [$n]' <<< "$drop") || { echo "gate_pool_require_present: build exclusions (status $?) — refusing" >&2; exit 1; }
    done < <(jq -r '.[] | [.name, (if has("declared") then .declared else true end | tostring)] | @tsv' <<< "$json")
    wait $! || { echo "gate_pool_require_present: could not read the suite selection (status $?) — refusing" >&2; exit 1; }
    jq -c --argjson d "$drop" 'map(select(.name as $n | $d | index($n) | not))' <<< "$json" \
        || { echo "gate_pool_require_present: filter selection (status $?) — refusing" >&2; exit 1; }
}

# gate_pool_estimates <suites-json> — each suite's last_cost_s as wv impact
# --suites priced it: the median of recent runs in the durable suite log,
# keyed by the repository and not the worktree (_suite_cost_estimates,
# wv-cmd-graph.sh; wv-870f67, wv-1e4c01). This pool used to price again from
# wv analyze, floor()ing to whole seconds, so a sub-second suite and one with
# no history in this worktree both read 0. Kept as the one place the pool
# accepts a price: anything but a positive number becomes null, unmeasured.
# Unmeasured runs first (gate_pool_launch_order) and runs in preflight.
gate_pool_estimates() {
    jq -c 'map(.last_cost_s = (.last_cost_s | if type == "number" and . > 0 then . else null end))' \
        <<< "$1" 2>/dev/null || printf '%s' "$1"
}

# gate_pool_preflight_select <suites-json> <fast-seconds> — the suites a
# preflight runs by default, on stdout: each measured at <fast-seconds> or
# less, and each light suite not yet measured. An unmeasured light suite is
# unknown, not slow: dropping it skipped tests/test-hook-common.sh, which the
# worktree's history had never timed, and the commit gate then refused on it
# (wv-f4e3d2). A heavy-tier suite (still selected when no pre-push gate is
# installed) is declared slow, so unmeasured it is named, not run. Each
# unmeasured suite is named, and the pool prints a run's time when it ends,
# so a new slow suite shows rather than costing silently. A selection it
# cannot read is returned whole: preflight then runs more, never less.
gate_pool_preflight_select() {
    local all=$1 fast=$2 sel unmeasured heavy
    unmeasured=$(jq -r '[.[] | select((.last_cost_s // 0) <= 0 and .tier != "heavy") | .name] | join(", ")' <<< "$all" 2>/dev/null) || unmeasured=""
    heavy=$(jq -r '[.[] | select((.last_cost_s // 0) <= 0 and .tier == "heavy") | .name] | join(", ")' <<< "$all" 2>/dev/null) || heavy=""
    sel=$(jq -c --arg s "$fast" '[.[] | (.last_cost_s // 0) as $c
            | select(if $c <= 0 then .tier != "heavy" else $c <= ($s | tonumber) end)]' <<< "$all" 2>/dev/null) || {
        hook_progress "preflight: could not narrow the selection; running every selected suite"
        printf '%s' "$all"
        return 0
    }
    hook_progress "preflight: $(jq 'length' <<< "$sel") of $(jq 'length' <<< "$all") selected suite(s) are measured at ${fast}s or less, or light and not yet measured, and run; --suites runs every light one"
    [ -z "$unmeasured" ] || hook_progress "preflight: not yet measured, so run to learn their time: $unmeasured"
    [ -z "$heavy" ] || hook_progress "preflight: heavy tier and not yet measured, so not run: $heavy"
    printf '%s' "$sel"
}

# gate_pool_launch_order <suites-json> — the "<idx>\t<suite>\t<cost_s>" lines
# run_hook_suites reads, longest first (unmeasured count as longest), so the
# slowest suite is not the one left running alone at the end. idx keeps the
# selection order for the replay. Callers feed it through a herestring, not
# <(...): `wait -n` in the pool can also be satisfied by a process substitution.
# Not cheap-first (owner ruling 2026-11-07, wv-ab1889): c2edd58d6 launched
# suites measured at 20s or less first, on a simulation that it would cut
# failed-gate verdicts by 43%. Measured over the window stated in advance (52
# failed and 222 green gates, each replayed under both orders), it made first
# failures 9.3% later and green gates 2.9% longer: 19 of 52 failures were in
# suites over 60s, which cheap-first starts later
# (docs/findings/launch-order-measure-2026-11-07).
gate_pool_launch_order() {
    jq -r 'to_entries
        | sort_by((.value.last_cost_s // 0) as $c | (if $c <= 0 then -1e9 else -$c end))
        | .[] | [.key, .value.name, ((.value.last_cost_s // 0) | tostring)] | join("\t")' \
        <<< "$1" || { echo "gate_pool_launch_order: decode/order selection (status $?) — refusing" >&2; return 1; }
}

# gate_isolated <command...> — run a TEST process without the git variables that
# locate a repository. Git runs hooks with GIT_INDEX_FILE set (a temporary
# index for 'git commit -- <paths>' and -a), and a test that runs git in its own
# temp repository then read and wrote THIS commit's index: "Error building
# trees" (wv-34ef3d). The hook's own reads of the staged blobs keep them.
gate_isolated() {
    env -u GIT_INDEX_FILE -u GIT_DIR -u GIT_WORK_TREE -u GIT_PREFIX -u GIT_COMMON_DIR \
        -u GIT_OBJECT_DIRECTORY -u GIT_ALTERNATE_OBJECT_DIRECTORIES -u GIT_NAMESPACE "$@"
}

# ── Live hot-zone leak guard (wv-e200f6) ── The header above says every suite
# isolates itself. Two did not: their temp repositories ran wv with default
# placement, so each run left a per-repository directory in the LIVE hot zone,
# owned by a repository the suite's trap had already deleted (40 such orphans
# by 2026-10-07). The pool now checks the claim instead of assuming it: it
# lists the live zones' per-repository directories before the suites start,
# and fails the gate on any that appeared since and belongs to a temporary or
# vanished repository. A real repository on this host opening its zone
# meanwhile is not a leak and is not reported. Nothing is removed here.
#
# Ownership (wv-7061a0). Candidate lanes run their pools at the same time,
# and a before/after scan of the live root cannot tell this pool's zones from
# a sibling's: one lane refused a commit on a sibling's in-flight zones, gone
# minutes later. Each pool gives its suites a tag (WV_GATE_POOL_TAG) that wv
# stamps beside a zone's .repo_root, and judges only zones carrying its own
# tag; a sibling's are the sibling's to judge. A zone with no tag was made
# outside any gate pool (another session's suites), or by a suite that cleared
# its whole environment, and is reported without failing this gate, since
# nothing says it is this pool's. Placement is not moved: a private zone root
# per pool would also move suites that read this repository's own live graph
# (test-trailer-refs.sh audits a copy of it, and skips when it finds none).

# _pc_live_zones — each live hot-zone base once, by physical path: both names
# of the /tmp zone, /dev/shm/weave and /tmp/weave-<uid>. Under WV_TEST_MODE=1,
# WV_TEST_HOT_ZONE_ROOT prefixes them, as the resolver does, so a test of
# this guard never touches the real zone. On macOS and Windows the zone a
# suite resolves is the temp-directory one ($TMPDIR, $TEMP), prefixed the same
# way (wv-19572f); without it the guard watched only Linux paths there and saw
# no leak at all.
_pc_live_zones() {
    local root="" z tmpz=()
    if [ "${WV_TEST_MODE:-}" = "1" ] && [ "${WV_TEST_HOT_ZONE_ROOT:0:1}" = "/" ]; then
        root="${WV_TEST_HOT_ZONE_ROOT%/}"
    fi
    case "${OSTYPE:-}" in
        darwin*) z="${TMPDIR:-/tmp}"; z="${z%/}"; tmpz=("$root${z:-}/weave-$UID") ;;
        msys*|cygwin*|win32*) z="${TEMP:-/tmp}"; z="${z%/}"; tmpz=("$root${z:-}/weave-$UID") ;;
    esac
    for z in "$root/tmp/weave-hotzone-$UID" "$root/tmp/weave-codex-$UID" \
             "$root/dev/shm/weave" "$root/tmp/weave-$UID" ${tmpz[@]+"${tmpz[@]}"}; do
        [ -d "$z" ] && (cd "$z" 2>/dev/null && pwd -P)
    done | LC_ALL=C sort -u
}

# _pc_zone_entries — every per-repository directory in the live zones, sorted.
# A herestring, not <(...): a process substitution can satisfy the pool's
# `wait -n` (see gate_pool_launch_order).
_pc_zone_entries() {
    local z d zones
    zones=$(_pc_live_zones)
    [ -n "$zones" ] || return 0
    while IFS= read -r z; do
        for d in "$z"/*/; do
            [ -d "$d" ] && printf '%s\n' "${d%/}"
        done
    done <<< "$zones" | LC_ALL=C sort
}

# _pc_zone_leaks <before> — each per-repository directory that appeared since
# the sorted list <before> and whose .repo_root names a repository that no
# longer exists or lives under the temp directory, with that owner, when its
# .gate_pool is this pool's tag (_pc_pool_tag). Untagged ones print with an
# "untagged" mark for the caller to report; another pool's are skipped. A
# zone with no .repo_root yet is not judged. wv init stamps one only when it
# can name the owner (WV_PROJECT_DIR or the working directory's git toplevel,
# wv-29e416); an init from outside any repository leaves it to the first later
# command's db_ensure.
_pc_zone_leaks() {
    local d owner tag tmp="${TMPDIR:-/tmp}" ctmp
    tmp="${tmp%/}"
    # An owner is recorded canonical (git's toplevel), and macOS reaches /tmp
    # and $TMPDIR through /private: match either spelling (wv-e6ca42).
    ctmp=$(cd "$tmp" 2>/dev/null && pwd -P) || ctmp="$tmp"
    _pc_zone_entries | LC_ALL=C comm -13 "$1" - | while IFS= read -r d; do
        owner=$(cat "$d/.repo_root" 2>/dev/null)
        [ -n "$owner" ] || continue
        [ ! -d "$owner" ] || [[ "$owner" == "$tmp"/* || "$owner" == "$ctmp"/* || "$owner" == "${_pc_out_dir:-/nonexistent}"/* ]] || continue
        tag=$(cat "$d/.gate_pool" 2>/dev/null)
        if [ -z "$tag" ]; then
            printf 'untagged\t%s  (owner %s)\n' "$d" "$owner"
            continue
        fi
        [ "$tag" = "${_pc_pool_tag:-}" ] || continue
        printf '%s  (owner %s)\n' "$d" "$owner"
    done
}

# ── Real call-log leak guard (wv-6b0f57) ── config.env enables the user's
# durable call log for every wv process, and suites isolated the graph but not
# that: 12k+ rows from temp repositories by 2026-10-07, enough to rotate real
# history out. Every suite exports WV_TEST_SUITE=1, under which config.env
# cannot enable the log, and so does the worker below, for a suite that cannot
# carry it yet (test-call-log-isolation.sh names the exemptions; a suite run on
# its own is held to its export by that file's structural check). The gate
# checks the outcome: it notes the log before the suites start and fails on any
# row appended since that is tagged source=test or names a repository under the
# temp directory, which is how a suite escaping the marker shows. Such a row
# counts against this gate only when it carries this pool's tag (gate_pool,
# from WV_GATE_POOL_TAG, as hot zones do): another session's wv calls in a
# scratch clone under the temp directory look the same and are not this
# gate's (wv-4cbc3a). Untagged ones are reported without failing the gate.

# _pc_inode <file> — its inode number, or 0. ls, not stat: the flags differ on
# macOS, where this pool also runs.
_pc_inode() {
    local out
    out=$(ls -di -- "$1" 2>/dev/null) || { echo 0; return; }
    echo "${out%% *}"
}

# _pc_call_log_mark — "<log>\t<inode>\t<bytes>" for the call log the user's
# config writes, or nothing when it is off. Asked of wv, so a gate nested in a
# suite (WV_TEST_SUITE=1) finds it off and checks nothing.
_pc_call_log_mark() {
    local log
    log=$("$WV" config get WV_CALL_LOG 2>/dev/null) || return 0
    [ -n "$log" ] || return 0
    printf '%s\t%s\t%s\n' "$log" "$(_pc_inode "$log")" "$(wc -c < "$log" 2>/dev/null || echo 0)"
}

# _pc_call_log_leaks <mark-file> [other] — the rows this pool's suites
# appended to the log since the mark: a count line, then up to five of them.
# With "other", the matching rows that do not carry this pool's tag instead.
# A log rotated meanwhile is read from the mark on in <log>.1 and whole in <log>.
_pc_call_log_leaks() {
    local log ino size tmp="${TMPDIR:-/tmp}" want="${2:-ours}" ctmp
    IFS=$'\t' read -r log ino size < "$1" 2>/dev/null || return 0
    [ -n "$log" ] || return 0
    tmp="${tmp%/}"
    ctmp=$(cd "$tmp" 2>/dev/null && pwd -P) || ctmp="$tmp"  # either spelling (wv-e6ca42)
    tmp="$tmp/" ctmp="${ctmp%/}/"
    {
        if [ "$ino" != "0" ] && [ "$(_pc_inode "$log")" = "$ino" ]; then
            tail -c +"$(( size + 1 ))" -- "$log"
        else
            [ "$ino" != "0" ] && [ "$(_pc_inode "$log.1")" = "$ino" ] && tail -c +"$(( size + 1 ))" -- "$log.1"
            cat -- "$log"
        fi
    } 2>/dev/null | jq -Rnr --arg tmp "$tmp" --arg ctmp "$ctmp" --arg tag "${_pc_pool_tag:-}" --arg want "$want" '
        [inputs | fromjson? // empty
         | select(.source == "test" or ((.repo_root // "") | startswith($tmp) or startswith($ctmp)))
         | select(((.gate_pool // "") == $tag and $tag != "") == ($want == "ours"))]
        | select(length > 0)
        | "\(length)", (.[:5][] | "\(.cmd)  (source \(.source), repo \(.repo_root))")' 2>/dev/null || true
}

# _pc_failure_excerpt <output> — the lines of a failed suite's output the
# report replays: a timeout diagnostic whole, then up to 15 failure lines. The
# harness's own refusals ("gate supervisor: ...", argparse's "error:") match
# none of the suite markers; without them a macOS ownership refusal read as a
# bare exit 2 (wv-5ab927).
_pc_failure_excerpt() {
    LC_ALL=C sed $'s/\e\\[[0-9;]*m//g' "$1" \
        | awk '/^TIMEOUT / { diagnostic=1 } diagnostic { print "    " $0; next }
            !/✓/ && /✗|FAIL|Error|error:|gate supervisor:|Weave snapshot refused:/ && shown < 15 { print "    " $0; shown++ }'
}

# _pc_ns_to_ms <ns> — epoch milliseconds from a `date +%s%N` reading, or "-"
# where date has no %N (BSD prints a literal N) or the reading failed.
_pc_ns_to_ms() {
    case "$1" in ''|0|*[!0-9]*) echo - ;; *) echo $(( $1 / 1000000 )) ;; esac
}

# gate_suite_timeout: the bound, in seconds, every suite of a gate runs under.
# The frozen backend also takes it as --timeout, where it is part of the reuse
# key: a green under one bound never stands for a run under another (L1).
gate_suite_timeout() { printf '%s\n' "${WV_GATE_TIMEOUT:-1800}"; }

# gate_run_bounded <label> <seconds> <command...> — used only in a worker
# subshell. The Python supervisor owns descendants on Linux, or a private
# process group on macOS; this worker forwards cancellation and awaits cleanup.
# Resolve beside the protected pool, never through the judged working tree.
gate_run_bounded() {
    local pid="" rc=0 saved cancelled=0
    saved=$(trap -p INT TERM HUP)
    trap 'cancelled=1; if [ -n "$pid" ]; then kill -TERM "$pid" 2>/dev/null || true; wait "$pid" 2>/dev/null; exit 143; fi' INT TERM HUP
    python3 -I "$(dirname "${BASH_SOURCE[0]}")/wv-gate-supervisor.py" "$@" &
    pid=$!
    if [ "$cancelled" -eq 1 ]; then
        kill -TERM "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
        exit 143
    fi
    wait "$pid" || rc=$?
    trap - INT TERM HUP
    [ -z "$saved" ] || eval "$saved"
    return "$rc"
}

# _pc_suite_worker <idx> <suite> — background body. The rc file is written via
# rename so the parent never reads half a line. It holds "<rc> <ms> <start>
# <end> <clock>": the suite's start and exit in epoch ms, read here as it
# starts and exits (wv-4666cb), and the clock <ms> was measured on (wv-b17a85). The suite log's ts is the drain time, written after the
# last suite ends, so a failure's own time can only come from these.
#
# Under a candidate lane's shared slots (WV_GATE_SLOTS, wv-428a92) the
# supervisor waits for a slot before it launches the suite and stamps when it
# took one; the suite is timed from that stamp, so the ledger and the gate
# record never count the wait as the suite's cost. A supervisor stopped while
# waiting (exit 125, no stamp) ran nothing: the result is "skip", not a failure.
#
# _pc_suite_worker <id> <suite> [<mode>] — <id> names its files in the output
# directory: a queue index, or "sample" for the shadow sample (wv-7edbcb),
# which passes its mode since it has no queue entry. With _pc_w_evidence=1 the
# run also writes P3a completion evidence: <id>.outcome.json (the
# supervisor's observation) and <id>.completion.json (the runner's record).
_pc_suite_worker() {
    local _w_t0 _w_t1 _w_rc _w_slot _w_acq _w_ms _w_el _w_kind _w_clock=wall
    local WV_GATE_EXECUTION_MODE="${3:-${_pc_q_mode[$1]}}"
    local plan_args=() evidence_args=() outcome_path=""
    [ "$WV_GATE_EXECUTION_MODE" != frozen ] || plan_args=(--plan "$_pc_out_dir/plan.json")
    if [ "${_pc_w_evidence:-0}" = 1 ]; then
        evidence_args=(--completion "$_pc_out_dir/$1.completion.json")
        outcome_path="$_pc_out_dir/$1.outcome.json"
    fi
    _w_t0=$(wv_now ns 2>/dev/null || echo 0)
    # Like gate_isolated, but clear the worker's own environment before the
    # supervisor forks, so its PID is also the PID cancellation can signal.
    unset GIT_INDEX_FILE GIT_DIR GIT_WORK_TREE GIT_PREFIX GIT_COMMON_DIR \
        GIT_OBJECT_DIRECTORY GIT_ALTERNATE_OBJECT_DIRECTORIES GIT_NAMESPACE
    # WV_GATE_CONTEXT lets a suite tell "you are the gate for a change that has
    # not landed" from "you are the full suite or a release gate". A suite that
    # cannot tell them apart has to pick one policy for a condition that is only
    # this caller's business in one of the two (wv-4ccafa).
    # WV_CALL_LOG is dropped: the hook sourced config.env with set -a, so it is
    # exported here, and a suite inheriting it has named the user's log as its
    # own; WV_TEST_SUITE=1 keeps only a log the environment chose (wv-6b0f57).
    # The journals are dropped for the same reason (wv-271ba4): the frozen
    # runner gives a suite a private HOME, so no suite-side rule can tell the
    # user's journal from the suite's own, and a frozen suite journalled into the
    # user's file. The audit variables likewise (wv-7edbcb): a suite that
    # drives a fixture gate would sample into the user's audit store, and the
    # ambient environment is in every key, so turning shadow on or off would
    # change every key. The list is copied at three sites until wv-217521 makes it one.
    # Imports read shared source; they must not write __pycache__ beside it.
    GIT_CONFIG_COUNT=1 \
        GIT_CONFIG_KEY_0=core.hooksPath \
        GIT_CONFIG_VALUE_0=/dev/null \
        WV_CALL_SOURCE=test \
        WV_TEST_SUITE=1 \
        PYTHONDONTWRITEBYTECODE=1 \
        WV_GATE_CONTEXT="${_pc_pool_context:-precommit}" \
        WV_GATE_BASE="$_pc_suite_base" \
        WV_GATE_POOL_TAG="$_pc_pool_tag" \
        TMPDIR="$_pc_out_dir/scratch" \
        WV_GATE_SLOT_STAMP="$_pc_out_dir/$1.slot" \
        WV_GATE_SLOT_STOP="$_pc_out_dir/stop" \
        WV_GATE_ELAPSED="$_pc_out_dir/$1.elapsed" \
        WV_GATE_OUTCOME="$outcome_path" \
        gate_run_bounded "$2" "$(gate_suite_timeout)" \
        env -u WV_CALL_LOG -u WV_ATTEMPT_JOURNAL -u WV_HOOK_OBSERVATIONS -u WV_GATE_AUDIT -u WV_GATE_AUDIT_LOG -u WV_GATE_LANE_JOBS -u WV_GATE_SLOTS -u WV_GATE_SLOT_STAMP -u WV_GATE_SLOT_STOP -u WV_GATE_ELAPSED -u WV_SCRATCH_ROOT -u WV_GATE_KEEP_GOING \
        "${_pc_snapshot_args[@]}" "${plan_args[@]}" "${evidence_args[@]}" \
        --work "$_pc_out_dir/scratch/$1" --provenance "$_pc_out_dir/$1.identity.json" \
        "$2" </dev/null >"$_pc_out_dir/$1.out" 2>&1
    _w_rc=$?
    if [ -s "$_pc_out_dir/$1.slot" ]; then
        read -r _w_slot _w_acq < "$_pc_out_dir/$1.slot" || _w_acq=""
        case "$_w_acq" in ''|*[!0-9]*) ;; *) _w_t0=$_w_acq ;; esac
    elif [ "$_w_rc" = 125 ] && [ -n "${WV_GATE_SLOTS:-}" ]; then
        printf 'skip 0 - - unknown\n' > "$_pc_out_dir/$1.rc.tmp" && mv "$_pc_out_dir/$1.rc.tmp" "$_pc_out_dir/$1.rc"
        return 0
    fi
    if [ "$_w_rc" = 0 ] && [ "$WV_GATE_EXECUTION_MODE" = frozen ] \
        && ! jq -se --arg suite "$2" --slurpfile plan "$_pc_out_dir/plan.json" \
        'length == 1 and (.[0] | .suite == $suite and .tree == $plan[0].tree and .base == $plan[0].base
         and .execution_mode == "frozen" and .key == $plan[0].suites[$suite].key)' "$_pc_out_dir/$1.identity.json" >/dev/null 2>&1; then
        echo "✗ frozen suite receipt does not match its planned inputs" >> "$_pc_out_dir/$1.out"
        _w_rc=1
    fi
    _w_t1=$(wv_now ns 2>/dev/null || echo 0)
    # The suite's cost is the supervisor's monotonic reading, which leaves out
    # time the host spent suspended (wv-b17a85); the wall clock is the fallback
    # only when there is no such reading. Start and end stay epoch timestamps.
    _w_ms=$(hook_duration_ms "$_w_t0")
    if read -r _w_el _w_kind < "$_pc_out_dir/$1.elapsed" 2>/dev/null \
        && [ "$_w_kind" = monotonic ] && [[ "$_w_el" =~ ^[0-9]+$ ]]; then
        _w_ms=$_w_el _w_clock=monotonic
    fi
    printf '%s %s %s %s %s\n' "$_w_rc" "$_w_ms" "$(_pc_ns_to_ms "$_w_t0")" "$(_pc_ns_to_ms "$_w_t1")" "$_w_clock" \
        > "$_pc_out_dir/$1.rc.tmp" && mv "$_pc_out_dir/$1.rc.tmp" "$_pc_out_dir/$1.rc"
}

# _pc_reap — note every finished suite and report it. Recording waits for
# _pc_record_all: the ledger lives in the live hot-zone DB, and a row written
# while a sibling is still running changes the graph under a suite that reads
# it (test-trailer-refs.sh hashes the live DB around its audit).
_pc_reap() {
    local i rc dur start end clock
    for i in "${!_pc_run_pid[@]}"; do
        [ -n "${_pc_run_done[$i]:-}" ] && continue
        [ -f "$_pc_out_dir/$i.rc" ] || continue
        read -r rc dur start end clock < "$_pc_out_dir/$i.rc"
        _pc_run_done[i]="$rc"
        _pc_run_clock[i]="${clock:-unknown}"
        _pc_run_dur[i]="$dur"
        _pc_run_start[i]="$start"
        _pc_run_end[i]="$end"
        if [ "$rc" = "0" ]; then
            hook_progress "passed ${_pc_q_suite[$i]} ($(( dur / 1000 ))s)"
        elif [ "$rc" = "skip" ]; then
            # Launched, but stopped while waiting for a shared slot: it ran nothing.
            skipped="${skipped:+$skipped, }${_pc_q_suite[$i]}"
        else
            hook_progress "FAILED ${_pc_q_suite[$i]} (exit $rc, $(( dur / 1000 ))s)"
            # WV_GATE_KEEP_GOING=1 (gate-preflight.sh --keep-going, wv-7df799):
            # run every selected suite and report all failures at once. The
            # verdict is unchanged: it comes from every suite's result below.
            if [ "${WV_GATE_KEEP_GOING:-0}" != "1" ]; then
                _pc_pool_failed=1
                # Workers still waiting for a shared slot must not start now.
                : > "$_pc_out_dir/stop"
            fi
        fi
    done
}

# _pc_record_all — once no suite is running, record its immutable planned key
# and its cost with the clock that measured it, in selection order. Each row
# names the tree run_hook_suites froze (_pc_suite_tree, wv-abc855). A live edit cannot change the bytes
# this suite tested, or turn that result into certification of the new edit.
_pc_record_all() {
    local i est key mode
    local plan_args=()
    [ "${_pc_pool_record:-1}" = "0" ] && return 0
    for i in $(printf '%s\n' "${!_pc_run_done[@]}" | sort -n); do
        case "${_pc_run_done[$i]}" in lost|skip) continue ;; esac
        est=""
        [ "${_pc_q_cost[$i]:-0}" -gt 0 ] 2>/dev/null && est=$(( _pc_q_cost[i] * 1000 ))
        key=""
        mode=${_pc_q_mode[$i]}
        plan_args=()
        if [ "$mode" = frozen ]; then
            key=$(jq -r --arg s "${_pc_q_suite[$i]}" '.suites[$s].key' "$_pc_out_dir/plan.json")
            plan_args=(--snapshot-plan="$_pc_out_dir/plan.json")
        fi
        "$WV" test-record "${_pc_q_suite[$i]}" --files="${_pc_files_csv:-}" --exit="${_pc_run_done[$i]}" \
            --execution-mode="$mode" \
            --duration="${_pc_run_dur[$i]}" --clock="${_pc_run_clock[$i]:-unknown}" \
            --estimate="$est" ${key:+--inputs-key="$key"} \
            "${plan_args[@]}" \
            --started-ms="${_pc_run_start[$i]:-}" --ended-ms="${_pc_run_end[$i]:-}" \
            --tree="${_pc_suite_tree:-}" \
            --start-fingerprints="$_pc_out_dir/start.fps" >/dev/null 2>&1 || true
    done
}

# _pc_pool_kill — Ctrl-C reaches the hook but not the workers: bash starts
# background jobs with SIGINT ignored when job control is off, so an
# interrupted gate would leave its suites running. Workers forward TERM to
# their supervisors; wait until each has drained its owned descendants.
_pc_pool_kill() {
    local i
    for i in "${!_pc_run_pid[@]}"; do
        [ -n "${_pc_run_done[$i]:-}" ] && continue
        [ "${_pc_run_pid[$i]}" -gt 0 ] 2>/dev/null || continue
        kill -TERM "${_pc_run_pid[$i]}" 2>/dev/null || true
    done
    for i in "${!_pc_run_pid[@]}"; do
        wait "${_pc_run_pid[$i]}" 2>/dev/null || true
    done
    # The shadow sample is the pool's child too (wv-7edbcb): a cancelled gate
    # stops it and waits until its supervisor has drained its descendants.
    if [ -n "${_pc_sample_pid:-}" ]; then
        kill -TERM "$_pc_sample_pid" 2>/dev/null || true
        wait "$_pc_sample_pid" 2>/dev/null || true
        _pc_sample_pid=""
    fi
}

# _pc_describe <wv-gate-suite.py args...> — freeze a reuse plan with the
# pool's snapshot arguments; later options override them (argparse keeps the
# last), which is how the shadow sample describes the admitted base.
_pc_describe() {
    WV_GATE_CONTEXT="${_pc_pool_context:-precommit}" PYTHONDONTWRITEBYTECODE=1 \
        env -u WV_CALL_LOG -u WV_ATTEMPT_JOURNAL -u WV_HOOK_OBSERVATIONS -u WV_GATE_AUDIT -u WV_GATE_AUDIT_LOG -u WV_GATE_LANE_JOBS -u WV_GATE_SLOTS -u WV_GATE_SLOT_STAMP -u WV_GATE_SLOT_STOP -u WV_SCRATCH_ROOT -u WV_GATE_KEEP_GOING \
        "${_pc_snapshot_args[@]}" --describe "$@"
}

# ── P3c shadow sample (wv-7edbcb) ───────────────────────────────────────────
# Opt-in (owner ruling: off by default, this repository only, for the
# measurement window): WV_GATE_AUDIT=shadow, or, when WV_GATE_AUDIT is unset,
# the repository-local git config key weave.gateAudit=shadow. config.env is
# machine-wide and would switch the sample on in every consumer checkout on
# the host; a local git config key is set per checkout by its operator and is
# never committed (wv-4f4141). At most one reused green per
# gate reruns alone in a fresh private snapshot of the frozen plan, with the
# planned timeout, and its P3a evidence is classified and recorded in the P3b
# store (scripts/lib/wv-gate-audit.py). Observation only: it never changes the
# verdict, the reuse ledger or the stop-on-red logic, and it writes no revoke
# or hold. A store, describe, pick or classification failure is a warning and
# the result unrecorded or inconclusive, never a pass. A cancellation still
# cancels the gate (_pc_pool_kill drains the sample), and the pool's call-log
# and zone leak guards cover it like any suite. Failure direction: toward
# observation; latency: one suite run and one base describe, only on a gate
# that reused a green.

_pc_audit() { python3 -I "$_GATE_SUITE_LIB/wv-gate-audit.py" "$@"; }

# _pc_shadow_select <reused-json> — sets _pc_sample_suite, or leaves it empty.
_pc_shadow_select() {
    _pc_sample_suite=""
    local mode="${WV_GATE_AUDIT-}"
    [ -n "${WV_GATE_AUDIT+set}" ] || mode=$(git -C "$REPO_ROOT" config --local --get weave.gateAudit 2>/dev/null) || mode=""
    [ "$mode" = shadow ] || return 0
    [ "$1" != "[]" ] || return 0
    # A pool that records nothing (an unkeyed candidate lane, S2b) reuses only
    # by its mark and reads and writes no P3 state: it stops here, before any
    # store call. A keyed lane records and reuses under the frozen key
    # (wv-0e38a0), so its reused greens are sampled like the main pool's,
    # under the lane's own key (wv-4f4141); the store's flock serialises
    # concurrent lanes.
    if [ "${_pc_pool_record:-1}" = "0" ]; then
        hook_progress "shadow sample: not applicable (candidate lane records nothing)"
        return 0
    fi
    if [ -z "${_pc_suite_base:-}" ]; then
        hook_progress "shadow sample: not applicable (unborn base: no admitted declaration)"
        return 0
    fi
    local picked
    picked=$(_pc_audit pick --repo "$REPO_ROOT" --candidates "$1" 2>&1) || picked=""
    if [ "$(jq -r '.state // empty' <<< "$picked" 2>/dev/null)" != known ]; then
        echo "⚠ shadow sample: unavailable, the audit store gave no selection: $(jq -r '.reason // .error // empty' <<< "$picked" 2>/dev/null || true)" >&2
        return 0
    fi
    _pc_sample_suite=$(jq -r '.suite // empty' <<< "$picked" 2>/dev/null) || _pc_sample_suite=""
}

# _pc_base_declaration <suite> — the suite's declaration digest at the
# admitted base, the namespace a revocation lives under (P3b handoff): a
# staged edit of its own declaration must not read as a new namespace.
_pc_base_declaration() {
    local d="$_pc_out_dir/scratch/sample-base"
    _pc_describe --tree "$_pc_suite_base" --base "$_pc_suite_base" --work "$d" \
        --provenance "$_pc_out_dir/sample-base.json" "$1" >/dev/null 2>&1 || return 1
    jq -re --arg s "$1" '.suites[$s].declaration // empty' "$_pc_out_dir/sample-base.json" 2>/dev/null
}

# _pc_json <file> — the file as compact JSON, or null when absent or invalid.
_pc_json() { jq -c . "$1" 2>/dev/null || echo null; }

# _pc_shadow_sample — run, classify, record and report the chosen sample.
# Always returns 0; the caller adds || true so errexit cannot fire inside.
_pc_shadow_sample() {
    local suite="$_pc_sample_suite" plan="$_pc_out_dir/plan.json"
    local key tree base authority context decl attempt result outcome reason recorded=yes seq=""
    local ident=() out_arg=()
    key=$(jq -r --arg s "$suite" '.suites[$s].key // empty' "$plan" 2>/dev/null) || key=""
    tree=$(jq -r '.tree // empty' "$plan" 2>/dev/null) || tree=""
    base=$(jq -r '.base // "null"' "$plan" 2>/dev/null) || base=null
    authority=$(jq -r '.authority // empty' "$plan" 2>/dev/null) || authority=""
    context="${_pc_pool_context:-precommit}"
    attempt="${WV_GATE_ID:-$_pc_pool_tag}"
    if [ -z "$key" ] || [ -z "$tree" ] || [ -z "$authority" ]; then
        echo "⚠ shadow sample of $suite: unavailable, the frozen plan names no key for it; nothing recorded" >&2
        return 0
    fi
    if ! decl=$(_pc_base_declaration "$suite") || [ -z "$decl" ]; then
        echo "⚠ shadow sample of $suite: unavailable, no declaration at the admitted base ${_pc_suite_base:0:12}; nothing recorded" >&2
        return 0
    fi
    ident=(--repo "$REPO_ROOT" --suite "$suite" --declaration "$decl" --key "$key" --attempt "$attempt" --mode shadow)
    if ! _pc_audit record --kind attempt "${ident[@]}" >/dev/null 2>"$_pc_out_dir/sample.audit.err"; then
        recorded=no
        echo "⚠ shadow sample of $suite: the attempt could not be recorded ($(head -c 300 "$_pc_out_dir/sample.audit.err")); running it unrecorded" >&2
    fi
    hook_progress "shadow sample: rerunning $suite alone (observation only, WV_GATE_AUDIT=shadow)"
    _pc_sample_ran="$suite"
    _pc_w_evidence=1
    _pc_suite_worker sample "$suite" frozen &
    _pc_sample_pid=$!
    _pc_w_evidence=0
    wait "$_pc_sample_pid" 2>/dev/null || true
    _pc_sample_pid=""
    result=$(python3 -I "$_GATE_SUITE_LIB/wv-gate-suite.py" classify \
        --outcome "$_pc_out_dir/sample.outcome.json" --completion "$_pc_out_dir/sample.completion.json" \
        --expect-suite "$suite" --expect-tree "$tree" --expect-base "$base" --expect-authority "$authority" \
        --expect-context "$context" --expect-key "$key" 2>/dev/null) || result=""
    outcome=$(jq -r '.outcome // empty' <<< "$result" 2>/dev/null) || outcome=""
    reason=$(jq -r '.reason // empty' <<< "$result" 2>/dev/null) || reason=""
    case "$outcome" in
        pass|fail|inconclusive) ;;
        pending) outcome=inconclusive reason="no supervisor record (${reason})" ;;
        *) outcome=inconclusive reason="classification unavailable" ;;
    esac
    # What this observation consumed, kept in the store: the gate deletes its
    # output directory when it passes (constraint 3). Records are read from
    # files, never passed as arguments (argument size, wv-0d8460).
    jq -c . <<< "${result:-null}" > "$_pc_out_dir/sample.classification.json" 2>/dev/null \
        || echo null > "$_pc_out_dir/sample.classification.json"
    _pc_json "$_pc_out_dir/sample.outcome.json" > "$_pc_out_dir/sample.supervisor.json"
    _pc_json "$_pc_out_dir/sample.completion.json" > "$_pc_out_dir/sample.runner.json"
    jq -n --arg gate "$attempt" --arg context "$context" --arg tree "$tree" --arg base "$base" \
        --arg authority "$authority" --arg key "$key" --arg declaration "$decl" \
        --arg candidate_declaration "$(jq -r --arg s "$suite" '.suites[$s].declaration // empty' "$plan" 2>/dev/null)" \
        --arg worker "$(cat "$_pc_out_dir/sample.rc" 2>/dev/null)" \
        --slurpfile classification "$_pc_out_dir/sample.classification.json" \
        --slurpfile supervisor "$_pc_out_dir/sample.supervisor.json" \
        --slurpfile completion "$_pc_out_dir/sample.runner.json" \
        '{gate: $gate, identity: {tree: $tree, base: (if $base == "null" then null else $base end),
          authority: $authority, context: $context, key: $key},
          declaration: $declaration, candidate_declaration: $candidate_declaration, worker_rc: $worker,
          classification: $classification[0], supervisor: $supervisor[0], completion: $completion[0]}' \
        > "$_pc_out_dir/sample.detail.json" 2>/dev/null || echo '{}' > "$_pc_out_dir/sample.detail.json"
    [ "$outcome" = pass ] || out_arg=(--output-file "$_pc_out_dir/sample.out")
    if [ "$recorded" = yes ]; then
        if seq=$(_pc_audit record --kind outcome "${ident[@]}" --outcome "$outcome" --reason "${reason:-none}" \
            --detail-file "$_pc_out_dir/sample.detail.json" "${out_arg[@]}" 2>"$_pc_out_dir/sample.audit.err"); then
            seq=$(jq -r '.seq // empty' <<< "$seq" 2>/dev/null) || seq=""
        else
            recorded=no
            echo "⚠ shadow sample of $suite: the outcome could not be recorded ($(head -c 300 "$_pc_out_dir/sample.audit.err"))" >&2
        fi
    fi
    local where="recorded${seq:+ as audit event $seq}"
    [ "$recorded" = yes ] || where="UNRECORDED"
    if [ "$outcome" = pass ]; then
        hook_progress "shadow sample: $suite passed again ($where)"
    else
        echo "" >&2
        echo "⚠ SHADOW AUDIT: the reused green for $suite did not hold up when rerun alone: $outcome ($reason)" >&2
        echo "  Observation only (WV_GATE_AUDIT=shadow): this gate's verdict and the reused result are unchanged; $where." >&2
        [ "$recorded" = yes ] || { echo "  output until this gate cleans up: $_pc_out_dir/sample.out" >&2; return 0; }
        echo "  The output tail is kept beside the audit store, named by its sha256 in that event." >&2
    fi
    return 0
}

# gate_pool_execution_mode <candidate-tree> — also called before hooks' early
# no-suite exits, so an unsupported declaration cannot slip into the base.
gate_pool_execution_mode() {
    # One loader owns both hooks' validation and per-suite adoption. It reads
    # protected Git blobs, never the checkout file or an inherited mode.
    local head args=()
    head=$(git -C "$REPO_ROOT" rev-parse --verify --quiet 'HEAD^{commit}') || head=""
    [ -z "$head" ] || args+=(--base "$head")
    if ! _GATE_PROVISION=$(python3 -I "$_GATE_SUITE_LIB/wv-gate-suite.py" \
        --declarations --policy "$_GATE_SUITE_LIB/wv-gate-provision.json" \
        --repo "$REPO_ROOT" --tree "$1" "${args[@]}"); then
        echo "✗ Weave gate: cannot inspect provisioning declaration — refusing before mode selection" >&2
        exit 1
    fi
    WV_GATE_EXECUTION_MODE=$(jq -r '
        if .policy == null then .default_mode
        elif (.policy.suites | length) == 0 then "checkout" else "mixed" end' <<< "$_GATE_PROVISION") || exit 1
    export WV_GATE_EXECUTION_MODE
}

# gate_pool_suite_mode <suite> — absent means checkout, never an installed
# default, except while bootstrapping the legacy self-host policy.
gate_pool_suite_mode() {
    jq -r --arg s "$1" '
        if .policy == null then .default_mode
        elif (.policy.suites | has($s)) then "frozen" else "checkout" end' <<< "$_GATE_PROVISION"
}

# gate_pool_mode_reason — why this gate's suites run as they do. A mode named
# without its cause left a consumer guessing which file to change (wv-1bc77b).
gate_pool_mode_reason() {
    jq -r 'if .policy == null then
             (if .default_mode == "frozen"
              then "legacy self-host: no .weave/gate-provision.json at the base, which carries scripts/hooks/pre-commit-weave.sh and scripts/wv"
              else "no .weave/gate-provision.json at the base" end)
           elif (.policy.suites | length) == 0 then ".weave/gate-provision.json at the base adopts no suites"
           else ".weave/gate-provision.json at the base adopts \(.policy.suites | length) suite(s); the rest run in the checkout" end' \
        <<< "$_GATE_PROVISION"
}

# gate_pool_frozen_reason <suite> — why this one suite ran frozen: the legacy
# self-host default, or the base's declaration and the recipes it names.
gate_pool_frozen_reason() {
    local recipes=""
    if jq -se 'length == 1 and (.[0] | .policy == null)' <<< "$_GATE_PROVISION" >/dev/null; then
        gate_pool_mode_reason
        return
    fi
    recipes=$(git -C "$REPO_ROOT" show "${_pc_suite_base:-HEAD}:.weave/gate-provision.json" 2>/dev/null \
        | jq -r --arg s "$1" '.suites[$s].recipes // [] | join(", ")' 2>/dev/null) || recipes=""
    printf '.weave/gate-provision.json at the base adopts it%s\n' "${recipes:+, with recipes $recipes}"
}

# gate_pool_frozen_rerun <suite> — a command that repeats the frozen run: the
# same tree, base and private environment. "bash <suite>" runs the checkout,
# whose untracked inputs and local tools can pass what the snapshot failed.
gate_pool_frozen_rerun() {
    local cmd
    cmd=$(printf 'WV_GATE_CONTEXT=%q WV_TEST_SUITE=1 python3 -I %q --repo %q --tree %q' \
        "${_pc_pool_context:-precommit}" "$_GATE_SUITE_LIB/wv-gate-suite.py" "$REPO_ROOT" "$_pc_suite_tree")
    [ -z "$_pc_suite_base" ] || cmd+=$(printf ' --base %q' "$_pc_suite_base")
    [ -z "${_PC_EXEC_TREE:-}" ] || cmd+=$(printf ' --authority %q' "$_PC_EXEC_TREE")
    cmd+=$(printf ' --mode auto --policy %q' "$_GATE_SUITE_LIB/wv-gate-provision.json")
    # The run's work tree (a snapshot, about 266 MB) goes under the scratch
    # root, never a bare mktemp on a small /tmp, and the subshell removes it
    # however the run ends, keeping the suite's status (wv-fd4b7b).
    # shellcheck disable=SC2016 # the printed command expands $w when the user runs it
    printf '(mkdir -p -- %q && w=$(mktemp -d %q) || exit; trap '\''rm -rf -- "$w"'\'' EXIT; trap '\''exit 130'\'' INT TERM; %s --work "$w/run" --provenance /dev/null %q)\n' \
        "$(wv_scratch_root)" "$(wv_scratch_root)/wv-rerun.XXXXXX" "$cmd" "$1"
}

# gate_pressure_totals — "cpu,io[,mem_some,mem_full]": the host's cumulative
# PSI stall totals in microseconds, read at a gate's start and end for its
# record (wv-58b10e); nothing where the kernel exposes no PSI. Memory, some and
# full, follows where the kernel exposes it (wv-f59b35: a one-off refusal under
# load could not be checked against memory stalls); without it the reading
# stays "cpu,io". WV_PRESSURE_DIR stands in for /proc/pressure in tests.
gate_pressure_totals() {
    local d="${WV_PRESSURE_DIR:-/proc/pressure}" kind line total out="" some full
    for kind in cpu io; do
        total=""
        while IFS= read -r line; do
            case "$line" in "some "*total=*) total=${line##*total=} ;; esac
        done 2>/dev/null < "$d/$kind" || return 0
        [[ "$total" =~ ^[0-9]+$ ]] || return 0
        out+="${out:+,}$total"
    done
    some="" full=""
    if [ -r "$d/memory" ]; then
        while IFS= read -r line; do
            case "$line" in "some "*total=*) some=${line##*total=} ;; "full "*total=*) full=${line##*total=} ;; esac
        done 2>/dev/null < "$d/memory"
    fi
    [[ "$some" =~ ^[0-9]+$ && "$full" =~ ^[0-9]+$ ]] && out+=",$some,$full"
    printf '%s\n' "$out"
}

# gate_pool_suite_modes <suites-csv> — "suite=mode,..." for the gate record:
# each selected route's provisioning mode, reused receipts included, so the
# gate log can count routes still in checkout mode (transition rule 5, S4
# wv-0ee3f4). Empty before the declaration is read.
gate_pool_suite_modes() {
    [ -n "${_GATE_PROVISION:-}" ] && [ -n "$1" ] || return 0
    jq -r --arg csv "$1" '. as $p | $csv | split(",") | map(select(. != ""))
        | map(. as $s | $s + "=" + (if $p.policy == null then $p.default_mode
                         elif ($p.policy.suites | has($s)) then "frozen" else "checkout" end))
        | join(",")' <<< "$_GATE_PROVISION" 2>/dev/null || true
}

# run_hook_suites — reads "<idx>\t<suite>\t<cost_s>" lines (idx = selection
# order) from stdin in launch order, and exits 1 if any suite failed.
run_hook_suites() {
    local idx suite cost jobs i launched=0 failed_any=0 skipped="" rc
    local _pc_suite_tree="${WV_GATE_TREE:-}" _pc_suite_base="${WV_GATE_BASE:-}"
    local _pc_snapshot_args=() names=()
    # Hooks provide frozen identities. Standalone pools freeze once too; a
    # push judges HEAD, not an index left over from an enclosing commit gate.
    if [ "${_pc_pool_context:-precommit}" = prepush ]; then
        if ! _pc_suite_tree=$(git -C "$REPO_ROOT" rev-parse --verify 'HEAD^{tree}') \
            || ! _pc_suite_base=$(git -C "$REPO_ROOT" rev-parse --verify 'HEAD^{commit}'); then
            echo "✗ Weave gate: cannot freeze pushed suite inputs (git rev-parse failed) — refusing" >&2
            exit 1
        fi
    elif [ -z "$_pc_suite_tree" ]; then
        _pc_suite_tree=$(git -C "$REPO_ROOT" write-tree) || {
            echo "✗ Weave gate: cannot freeze staged suite inputs (git write-tree failed) — refusing" >&2
            exit 1
        }
    fi
    if [ -z "$_pc_suite_base" ]; then
        _pc_suite_base=$(git -C "$REPO_ROOT" rev-parse --verify --quiet 'HEAD^{commit}') || _pc_suite_base=""
    fi
    # The tree these suites judge, for the enclosing gate's own record: a push
    # gate freezes it here rather than in gate_freeze (wv-abc855).
    _GATE_JUDGED_TREE="$_pc_suite_tree"
    gate_pool_execution_mode "$_pc_suite_tree"
    hook_progress "execution mode: $WV_GATE_EXECUTION_MODE ($(gate_pool_mode_reason))"
    _pc_snapshot_args=(python3 -I "$_GATE_SUITE_LIB/wv-gate-suite.py" --repo "$REPO_ROOT"
        --tree "$_pc_suite_tree" --mode auto --policy "$_GATE_SUITE_LIB/wv-gate-provision.json"
        --timeout "$(gate_suite_timeout)")
    [ -z "$_pc_suite_base" ] || _pc_snapshot_args+=(--base "$_pc_suite_base")
    [ -z "${_PC_EXEC_TREE:-}" ] || _pc_snapshot_args+=(--authority "$_PC_EXEC_TREE")
    # A lane keys its own file's candidate copy (wv-f098ab).
    [ -z "${_PC_CAND_PATH:-}" ] || _pc_snapshot_args+=(--lane-path "$_PC_CAND_PATH")
    # Sparse indexed arrays keyed by idx, not associative ones: those need bash 4
    # and this hook also runs under macOS /bin/bash 3.2.
    _pc_q_suite=() _pc_q_cost=() _pc_q_mode=() _pc_q_why=() _pc_run_pid=() _pc_run_done=() _pc_run_dur=()
    _pc_run_start=() _pc_run_end=() _pc_run_clock=()
    local order=() cand=() cand_csv states reuse_t0 reuse_k0 reuse_ms reuse_k frozen_names=()
    while IFS=$'\t' read -r idx suite cost; do
        [ -n "$suite" ] || continue
        # No path is reserved: a selected suite runs whatever its name. The
        # builder's meta-runner is kept out by its map, not by this loop, which
        # once skipped a consumer's own tests/run-all.sh and passed (wv-ca2115).
        # A selected suite that is not there is not a passed one (R3,
        # wv-fb861c). The hooks drop absent suggestions and retired suites
        # first (gate_pool_require_present); anything absent here refuses.
        if ! git -C "$REPO_ROOT" cat-file -e "$_pc_suite_tree:$suite" 2>/dev/null; then
            echo "✗ Weave gate: the selected suite $suite does not exist — refusing rather than counting it as passed" >&2
            exit 1
        fi
        _pc_q_suite[idx]="$suite"
        _pc_q_cost[idx]="$cost"
        _pc_q_mode[idx]=$(gate_pool_suite_mode "$suite") || exit 1
        [ "${_pc_q_mode[$idx]}" != frozen ] || frozen_names+=("$suite")
        cand+=("$idx")
    done
    [ "${#cand[@]}" -gt 0 ] || return 0
    # Describe before provisioning, then use that one frozen plan both for
    # reuse and execution. Legacy live-checkout keys cannot match these keys.
    # A missing ledger or an older CLI falls through to actual execution.
    cand_csv=$(printf '%s\n' "${frozen_names[@]}" | paste -sd ',' -)
    _pc_out_dir=$(wv_scratch_create) || {
        echo "✗ Weave gate: cannot create a suite output directory (status $?) — refusing" >&2
        exit 1
    }
    mkdir "$_pc_out_dir/scratch" || {
        echo "✗ Weave gate: cannot create private suite scratch (status $?) — refusing" >&2
        rm -rf "$_pc_out_dir"; exit 1
    }
    for idx in "${cand[@]}"; do names+=("${_pc_q_suite[$idx]}"); done
    if [ "${#frozen_names[@]}" -gt 0 ] && ! _pc_describe --work "$_pc_out_dir/scratch/description" \
        --provenance "$_pc_out_dir/plan.json" "${names[@]}"; then
        echo "✗ Weave gate: cannot establish frozen suite inputs — refusing" >&2
        rm -rf "$_pc_out_dir/scratch"
        exit 1
    fi
    wv_clock_ms reuse_t0 reuse_k0
    states=""
    if [ "${#frozen_names[@]}" -eq 0 ]; then
        hook_progress "checkout inputs are mutable: reuse disabled for ${#cand[@]} suite(s)"
    elif [ "${_pc_pool_reuse:-staged}" = "off" ]; then
        hook_progress "reuse off: ${#cand[@]} suite(s) run as this lane's code runs them"
    else
        states=$("$WV" test-status --inputs --suites="$cand_csv" \
            --snapshot-plan="$_pc_out_dir/plan.json" 2>/dev/null) || states=""
        wv_clock_since reuse_ms reuse_k "$reuse_t0" "$reuse_k0"
        hook_progress "reuse check: ${#cand[@]} suite(s) in ${reuse_ms}ms$([ "$reuse_k" = monotonic ] || printf ' (%s clock)' "$reuse_k")"
    fi
    # Why reuse was not attempted for every candidate, when it was not (L0).
    local no_reuse="" st reused_json="[]"
    if [ "${#frozen_names[@]}" -eq 0 ]; then no_reuse=checkout
    elif [ "${_pc_pool_reuse:-staged}" = "off" ]; then no_reuse=reuse_off; fi
    for idx in "${cand[@]}"; do
        # This suite's state row: state, then input key (wv test-status --inputs).
        st=$(awk -F'\t' -v s="${_pc_q_suite[$idx]}" '$3 == s { print $1 "\t" $2; exit }' <<< "$states")
        if [ "${_pc_q_mode[$idx]}" = frozen ] && [ "${st%%$'\t'*}" = green ]; then
            hook_progress "reusing fresh green result for ${_pc_q_suite[$idx]} (exact frozen execution inputs)"
            _pc_outcome "${_pc_q_suite[$idx]}" reused "${st#*$'\t'}"
            # Kept apart from the queue: the shadow sample's candidates (wv-7edbcb).
            reused_json=$(jq -c --arg s "${_pc_q_suite[$idx]}" --arg c "${_pc_q_cost[$idx]:-0}" \
                '. + [{suite: $s, cost: ($c | tonumber? // 0)}]' <<< "$reused_json") || reused_json="[]"
            unset "_pc_q_suite[$idx]" "_pc_q_cost[$idx]"
            continue
        fi
        if [ "${_pc_q_mode[$idx]}" != frozen ]; then _pc_q_why[idx]=checkout
        elif [ -n "$no_reuse" ]; then _pc_q_why[idx]=$no_reuse
        else _pc_q_why[idx]=${st%%$'\t'*}; _pc_q_why[idx]=${_pc_q_why[$idx]:-no_state}; fi
        order+=("$idx")
    done
    # The shadow sample is chosen now, while the reused greens are known, and
    # run below once the pool owns its children: an all-reused gate still
    # samples, so it does not take the early return (wv-7edbcb).
    _pc_sample_suite="" _pc_sample_pid="" _pc_sample_ran=""
    _pc_shadow_select "$reused_json" || _pc_sample_suite=""
    [ "${#order[@]}" -gt 0 ] || [ -n "$_pc_sample_suite" ] || { rm -rf "$_pc_out_dir"; return 0; }

    jobs=$(hook_gate_jobs)
    _pc_pool_failed=0
    # Preserve per-file readiness only for the frozen blobs actually tested.
    # test-record refuses freshness when the live bytes do not match these.
    : > "$_pc_out_dir/start.fps"
    local file blob
    while IFS= read -r file; do
        [ -n "$file" ] || continue
        blob=$(git -C "$REPO_ROOT" rev-parse --verify "$_pc_suite_tree:$file" 2>/dev/null) || blob=missing
        printf '%s\t%s\n' "$blob" "$file" >> "$_pc_out_dir/start.fps"
    done < <(printf '%s\n' "${_pc_files_csv:-}" | tr ',' '\n')
    # The live zones and the user's call log before any suite runs (wv-e200f6,
    # wv-6b0f57), and the tag this pool's suites stamp on the zones they make
    # (wv-7061a0): its output directory is unique to it.
    _pc_pool_tag="wv-gate.${_pc_out_dir##*/}-$$"
    _pc_zone_entries > "$_pc_out_dir/zones.before"
    _pc_call_log_mark > "$_pc_out_dir/calllog.before"
    # Interrupted: note what already finished, stop the rest, and record the
    # finished results before leaving (ultrareview #4575) -- they are true of
    # this content, and a suite that was stopped is recorded as nothing.
    trap '_pc_reap; _pc_pool_kill; _pc_record_all; _pc_outcomes_flush; rm -rf "$_pc_out_dir/scratch"; exit 130' INT TERM HUP
    [ "$jobs" -gt 1 ] && [ "${#order[@]}" -gt 1 ] && \
        hook_progress "running ${#order[@]} suites, up to $jobs at a time"
    for idx in "${order[@]}"; do
        # After a failure no new suite starts: the gate has its verdict, and the
        # suites already running are left to finish so their results are whole.
        if [ "$_pc_pool_failed" = "1" ]; then
            skipped="${skipped:+$skipped, }${_pc_q_suite[$idx]}"
            continue
        fi
        while [ $(( launched - ${#_pc_run_done[@]} )) -ge "$jobs" ]; do
            wait -n 2>/dev/null
            rc=$?
            _pc_reap
            [ "$rc" = "127" ] && break
        done
        [ "$_pc_pool_failed" = "1" ] && { skipped="${skipped:+$skipped, }${_pc_q_suite[$idx]}"; continue; }
        cost="${_pc_q_cost[$idx]}"
        # A suite with no recorded wall time must not announce "~0s": that reads as
        # a measurement of a fast suite, and an operator who then waits two minutes
        # for a silent gate concludes it hung and interrupts it, losing the commit.
        if [ -n "$cost" ] && [ "$cost" -gt 0 ] 2>/dev/null; then
            hook_progress "running ${_pc_q_suite[$idx]} (~${cost}s)..."
        else
            hook_progress "running ${_pc_q_suite[$idx]} (duration not yet measured)..."
        fi
        launched=$(( launched + 1 ))
        _pc_suite_worker "$idx" "${_pc_q_suite[$idx]}" &
        _pc_run_pid[idx]=$!
        if [ "$jobs" -eq 1 ]; then
            # A child even when serial: cancellation can reach its supervisor.
            # Explicit wait keeps bash < 4.3 support without wait -n.
            wait "${_pc_run_pid[$idx]}" 2>/dev/null || true
            _pc_reap
        fi
    done
    while [ "${#_pc_run_done[@]}" -lt "$launched" ]; do
        wait -n 2>/dev/null
        rc=$?
        _pc_reap
        [ "$rc" = "127" ] && break
    done
    # Alone, after the ordinary suites, under this pool's tag, leak baselines
    # and cancellation trap; its result never enters _pc_reap, _pc_record_all
    # or the failure loop below. A red gate already has its verdict: no sample.
    if [ -n "$_pc_sample_suite" ]; then
        if [ "$_pc_pool_failed" = "1" ]; then
            hook_progress "shadow sample: not run, an ordinary suite failed (${_pc_sample_suite} stays unsampled)"
        else
            _pc_shadow_sample || true
        fi
    fi
    trap - INT TERM HUP

    # A worker that vanished without writing its result (killed from outside)
    # is a failure, never a pass.
    for i in "${!_pc_run_pid[@]}"; do
        if [ -z "${_pc_run_done[$i]:-}" ]; then
            _pc_run_done[i]="lost"
            _pc_run_dur[i]=0
        fi
    done
    # The call log is read before the ledger is written: the test-record calls
    # below are the pool's own, and inside a suite they are tagged test too.
    local rows other_rows
    rows=$(_pc_call_log_leaks "$_pc_out_dir/calllog.before")
    other_rows=$(_pc_call_log_leaks "$_pc_out_dir/calllog.before" other)
    _pc_record_all

    # Replay failures in selection order, with the lines that name the failing
    # assertions. The full output stays on disk; passing suites' output does not.
    for i in $(printf '%s\n' "${!_pc_run_pid[@]}" | sort -n); do
        case "${_pc_run_done[$i]}" in 0|skip) continue ;; esac
        failed_any=1
        # Named for the push outcome record (wv-c5500d).
        _GATE_POOL_FAILED="${_GATE_POOL_FAILED:+$_GATE_POOL_FAILED }${_pc_q_suite[$i]}"
        echo "" >&2
        if [ "${_pc_run_done[$i]}" = "lost" ]; then
            echo "✗ ${_pc_q_suite[$i]} failed — it exited without reporting a result" >&2
        else
            echo "✗ ${_pc_q_suite[$i]} failed (exit ${_pc_run_done[$i]})" >&2
        fi
        if [ "${_pc_q_mode[$i]}" = frozen ]; then
            echo "  it ran frozen, in a snapshot of the commit, not the checkout:" >&2
            echo "  $(gate_pool_frozen_reason "${_pc_q_suite[$i]}")" >&2
            echo "  bash ${_pc_q_suite[$i]} runs the checkout and can pass where this failed; to repeat the frozen run:" >&2
            echo "    $(gate_pool_frozen_rerun "${_pc_q_suite[$i]}")" >&2
        else
            echo "  run manually to see details: bash ${_pc_q_suite[$i]}" >&2
        fi
        if [ -s "$_pc_out_dir/$i.out" ]; then
            # The storage errors themselves (Linux, macOS, SQLite, Node's ENOSPC
            # message); a passed check's name that mentions ENOSPC is not one (wv-9cc226).
            if grep -viE '^[[:space:]]*✓' "$_pc_out_dir/$i.out" | grep -qiE 'No space left on device|database or disk is full'; then
                echo "  RESOURCE: failed suite output reports exhausted storage; scratch=$_pc_out_dir/scratch" >&2
                df -Pk "$_pc_out_dir" >&2 || true
            fi
            _pc_failure_excerpt "$_pc_out_dir/$i.out" >&2
            echo "  full output: $_pc_out_dir/$i.out" >&2
        fi
    done
    local leaks untagged ran=""
    leaks=$(_pc_zone_leaks "$_pc_out_dir/zones.before")
    untagged=$(sed -n 's/^untagged\t//p' <<< "$leaks")
    leaks=$(grep -v '^untagged	' <<< "$leaks")
    for i in $(printf '%s\n' "${!_pc_run_pid[@]}" | sort -n); do
        [ "${_pc_run_done[$i]}" = skip ] && continue
        ran="${ran:+$ran, }${_pc_q_suite[$i]}"
    done
    # The sample runs under the same guards: its contamination is the gate's.
    [ -z "${_pc_sample_ran:-}" ] || ran="${ran:+$ran, }$_pc_sample_ran (shadow sample)"
    if [ -n "$rows" ]; then
        failed_any=1
        echo "" >&2
        echo "✗ suites wrote ${rows%%$'\n'*} row(s) to the user's call log $(cut -f1 "$_pc_out_dir/calllog.before") (wv-6b0f57):" >&2
        printf '%s\n' "$rows" | sed '1d; s/^/    /' >&2
        echo "  One of the suites this gate ran ($ran) ran wv without" >&2
        echo "  WV_TEST_SUITE=1, or with WV_CONFIG_DIR naming the user's own config:" >&2
        echo "  export WV_TEST_SUITE=1 at its top. The rows already written stay." >&2
    fi
    if [ -n "$other_rows" ]; then
        echo "" >&2
        echo "⚠ ${other_rows%%$'\n'*} call-log row(s) from temporary repositories or test runs were written" >&2
        echo "  while these suites ran, without this pool's tag: another session's wv calls" >&2
        echo "  (a scratch clone, its own suites), or a suite that cleared its whole" >&2
        echo "  environment. Not counted against this gate (wv-4cbc3a):" >&2
        printf '%s\n' "$other_rows" | sed '1d; s/^/    /' >&2
    fi
    if [ -n "$leaks" ]; then
        failed_any=1
        echo "" >&2
        echo "✗ a suite left hot-zone directories in the LIVE zone (wv-e200f6):" >&2
        printf '%s\n' "$leaks" | sed 's/^/    /' >&2
        echo "  One of the suites this gate ran ($ran) called wv in a temporary" >&2
        echo "  repository without isolating placement: give it WV_HOT_ZONE, or" >&2
        echo "  WV_TEST_MODE=1 WV_TEST_HOT_ZONE_ROOT=<its temp dir>. Each carries this" >&2
        echo "  pool's tag (wv-7061a0). wv hotzone gc quarantines orphans of deleted repositories." >&2
    fi
    if [ -n "$untagged" ]; then
        echo "" >&2
        echo "⚠ hot-zone directories of temporary repositories appeared in the LIVE zone while" >&2
        echo "  these suites ran, made outside any gate pool (no pool tag): another session's" >&2
        echo "  suites, or a suite that cleared its whole environment. Not counted against this" >&2
        echo "  gate (wv-7061a0):" >&2
        printf '%s\n' "$untagged" | sed 's/^/    /' >&2
    fi
    # Workers have finished: retain failure logs, never bulky fixture scratch.
    rm -rf "$_pc_out_dir/scratch"
    _pc_outcomes_flush
    if [ "$failed_any" = "1" ]; then
        [ -n "$skipped" ] && echo "  not run after the failure: $skipped" >&2
        echo "" >&2
        exit 1
    fi
    rm -rf "$_pc_out_dir"
}
