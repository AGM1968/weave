#!/bin/bash
# wv-attempt-journal.sh — durable attempt journal (append-only JSONL)
#
# Sourced by: wv entry point (after wv-config.sh and the capability projection)
# Contract:   contracts/attempt-journal-v1.schema.json
#
# NOT the ops journal (wv-journal.sh). That one records multi-step intentions in
# the hot zone so an interrupted operation can be resumed; it is about recovery.
# This one records what was attempted, under which contract, against which causal
# state, and how it ended. It is about evidence, and its readers are E1 and the
# adjudication overlay rather than wv recover.
#
# ONE EMITTER. Every event goes through wv_attempt_emit, which builds the common
# envelope from context set once per call and refuses an event missing a field
# its type requires. Call sites pass only what they alone know. The first version
# of this file let each call site assemble its own JSON, and the gate that did so
# emitted a verdict with no envelope at all -- every classification and identity
# field null -- which is precisely the shape a reader cannot use.
#
# FAIL CLOSED IS THE EMITTER'S JOB, NOT THE CALLER'S. Under WV_EVIDENCE_MODE=1 a
# write that cannot be made ends the call from here. A caller cannot opt out by
# discarding the return value, because the first version's gate did exactly that
# (`2>/dev/null || true`) and would have lost the decisive event of the call.
#
# CRASH SEMANTICS. call_started is written before dispatch and says
# disposition=incomplete. A process killed mid-call therefore leaves an explicit
# incomplete attempt rather than no record: absence of call_completed is the
# signal, and it cannot be confused with "no attempt was made".
#
# TWO MODES.
#   analytics (default)  journaling happens when WV_ATTEMPT_JOURNAL names a path;
#                        a write failure is swallowed, exactly like the call log.
#   evidence             WV_EVIDENCE_MODE=1 makes journaling mandatory: the path
#                        must resolve and every write must succeed, or the call
#                        fails closed. Evidence that may silently not be written
#                        is not evidence.

[ -n "${_WV_ATTEMPT_JOURNAL_LOADED:-}" ] && return 0
_WV_ATTEMPT_JOURNAL_LOADED=1

# Journal and marker directories are created through the hot-zone base guard
# (wv-80be32). wv loads the resolver first; a caller sourcing this file alone
# gets it from beside this file (it has no side effects on source).
if ! declare -F hot_zone_ensure >/dev/null; then
    # shellcheck source=/dev/null
    . "${BASH_SOURCE[0]%/*}/wv-resolve-runtime.sh"
fi

WV_ATTEMPT_JOURNAL_FORMAT="weave.attempt-journal.v1"

# Envelope fields, in emission order. Set by wv_attempt_context before dispatch.
_WV_ATTEMPT_CALL_ID=""
_WV_ATTEMPT_WORKFLOW_ID=""
_WV_ATTEMPT_TRACE_ID=""
_WV_ATTEMPT_SOURCE=""
_WV_ATTEMPT_REPO_ROOT=""
_WV_ATTEMPT_OPERATION=""
_WV_ATTEMPT_SUBOPERATION=""
_WV_ATTEMPT_EVIDENCE_CLASS=""
_WV_ATTEMPT_TARGETS="[]"
_WV_ATTEMPT_REGISTRY_IDENTITY=""
_WV_ATTEMPT_REGISTRY_SCHEMA=""
_WV_ATTEMPT_CAUSAL_BEFORE=""
_WV_ATTEMPT_PARENT_CALL_ID=""
_WV_ATTEMPT_POLICY_IDENTITY=""
_WV_ATTEMPT_POLICY_SCHEMA=""

wv_json_escape() {
    local _wje
    wv_json_escape_to _wje "${1:-}"
    printf '%s' "$_wje"
}

# wv_json_escape_to <var> <value> -- wv_json_escape into a variable, with no
# subshell: building one journal line through $(wv_json_escape ...) forked a
# dozen times per event (wv-5b58b5).
wv_json_escape_to() {
    # Locals carry a private prefix: printf -v writes whatever variable the
    # caller names, and a local of that name would capture the result.
    local _wje_var="$1" _wje_v="${2:-}" _wje_r="" _wje_c _wje_e _wje_i _wje_n
    # Nothing to escape: no backslash, no quote, no control character (every
    # code below 32 is [:cntrl:] in every locale). The loop below would copy
    # such a value unchanged one character at a time (wv-2ddb44).
    case "$_wje_v" in
        *[\\\"[:cntrl:]]*) ;;
        *) printf -v "$_wje_var" '%s' "$_wje_v"; return 0 ;;
    esac
    for ((_wje_i = 0; _wje_i < ${#_wje_v}; _wje_i++)); do
        _wje_c="${_wje_v:_wje_i:1}"
        # shellcheck disable=SC1003  # '\\' is two literal backslashes: JSON's escaped backslash
        case "$_wje_c" in
            \\) _wje_r+='\\' ;;
            '"') _wje_r+='\"' ;;
            $'\b') _wje_r+='\b' ;;
            $'\f') _wje_r+='\f' ;;
            $'\n') _wje_r+='\n' ;;
            $'\r') _wje_r+='\r' ;;
            $'\t') _wje_r+='\t' ;;
            *)
                printf -v _wje_n '%d' "'$_wje_c"
                if [ "$_wje_n" -lt 32 ]; then
                    printf -v _wje_e '\\u%04x' "$_wje_n"
                    _wje_r+="$_wje_e"
                else
                    _wje_r+="$_wje_c"
                fi
                ;;
        esac
    done
    printf -v "$_wje_var" '%s' "$_wje_r"
}

# Evidence mode has no default path on purpose: falling back to a shared default
# would let two repositories interleave attempts into one file and call it a
# ledger.
wv_attempt_journal_path() {
    [ -n "${WV_ATTEMPT_JOURNAL:-}" ] || return 1
    printf '%s' "$WV_ATTEMPT_JOURNAL"
}

wv_attempt_journal_enabled() {
    [ -n "${WV_ATTEMPT_JOURNAL:-}" ] || [ "${WV_EVIDENCE_MODE:-0}" = "1" ]
}

wv_attempt_evidence_mode() {
    [ "${WV_EVIDENCE_MODE:-0}" = "1" ]
}

# Marker file, not a shell variable: a gate that runs inside a command
# substitution increments a counter its parent never sees, and "no verdict" is
# the one answer this must never get wrong. One line per verdict, naming its rule.
_wv_attempt_verdict_marker() {
    printf '%s/attempt-verdicts/%s' "${WV_HOT_ZONE:-${TMPDIR:-/tmp}}" "${_WV_ATTEMPT_CALL_ID:-unknown}"
}

wv_attempt_verdict_count() {
    local marker lines=()
    marker=$(_wv_attempt_verdict_marker)
    [ -f "$marker" ] || { printf 0; return 0; }
    # Counted in bash: every marker line is newline-terminated (the emitter
    # writes '%s\n'), so the array length is wc -l's answer without two forks
    # on every journaled call (wv-5b58b5).
    mapfile -t lines < "$marker" || return 1
    printf '%s' "${#lines[@]}"
}

# The rules this call recorded a verdict for, sorted and unique, one per line.
# An empty marker -- most calls -- needs no sort.
wv_attempt_evaluated_rules() {
    local marker
    marker=$(_wv_attempt_verdict_marker)
    [ -s "$marker" ] || return 0
    sort -u "$marker"
}

# _wv_attempt_set_minus <a> <b> -- the lines of sorted list <a> that are not in
# <b>, in <a>'s order: comm -23 over two sorted lists, in bash. Empty lines are
# never members.
_wv_attempt_set_minus() {
    local -A drop=()
    local x
    while IFS= read -r x; do [ -n "$x" ] && drop["$x"]=1; done <<< "$2"
    while IFS= read -r x; do
        [ -n "$x" ] && [ -z "${drop[$x]:-}" ] && printf '%s\n' "$x"
    done <<< "$1"
    return 0
}

# wv_attempt_verdicts_claim — take the marker for this call_id, exclusively.
#
# The marker is keyed only by call_id, so two calls sharing an id -- a harness
# pinning WV_CALL_ID for concurrent calls, or a crashed call's id reused -- would
# otherwise append to one file and each report the other's verdicts as its own.
# Creating it with O_EXCL makes the second claimant fail instead of merging. In
# evidence mode that ends the call; in analytics mode journaling is suppressed
# for this call, since an event under a shared id is worse than no event.
wv_attempt_verdicts_claim() {
    local marker
    wv_attempt_journal_enabled || return 0
    marker=$(_wv_attempt_verdict_marker)
    if { hot_zone_ensure "${marker%/*}" && (set -o noclobber; : > "$marker"); } 2>/dev/null; then
        return 0
    fi
    if [ -e "$marker" ]; then
        _WV_JOURNAL_SUPPRESSED=1
        _wv_attempt_fail "call_id $_WV_ATTEMPT_CALL_ID is already held by another call; refusing to merge its verdict evidence"
    else
        _wv_attempt_fail "attempt verdict marker could not be created at $marker"
    fi
    return 1
}

_wv_attempt_rules_json() {
    local rule first=1
    printf '['
    for rule in $1; do
        [ "$first" -eq 1 ] || printf ','
        first=0
        printf '"%s"' "$(wv_json_escape "$rule")"
    done
    printf ']'
}

# Rules the journal itself holds a policy_verdict for under this call_id.
#
# Read from the journal, but only from the byte offset it had when this call's
# call_started was written (_WV_ATTEMPT_JOURNAL_OFFSET): a verdict of this call
# cannot precede its own start. Scanning the whole file made every journaled
# call cost time in proportion to the journal's size (wv-5b58b5). When the
# journal was rotated since the offset was taken, the window is the rest of the
# previous generation and all of the current file. With no offset recorded the
# whole file is read, as before.
_wv_attempt_journaled_rules() {
    local path off size line rules=""
    path=$(wv_attempt_journal_path) || return 0
    [ -f "$path" ] || return 0
    off="${_WV_ATTEMPT_JOURNAL_OFFSET:-0}"
    [[ "$off" =~ ^[0-9]+$ ]] || off=0
    size=$(wv_stat size "$path") || size=0
    while IFS= read -r line; do
        case "$line" in
            *"\"call_id\":\"$_WV_ATTEMPT_CALL_ID\""*) ;;
            *) continue ;;
        esac
        case "$line" in *'"event":"policy_verdict"'*) ;; *) continue ;; esac
        # Greedy, as the sed it replaces: the last "rule" field of the line.
        [[ "$line" =~ .*\"rule\":\"([a-z0-9_]*)\" ]] && rules+="${BASH_REMATCH[1]}"$'\n'
    done < <(
        if [ "$off" -gt 0 ] && [ "$size" -lt "$off" ] && [ -f "$path.1" ]; then
            tail -c +"$((off + 1))" -- "$path.1" 2>/dev/null
            cat -- "$path" 2>/dev/null
        elif [ "$off" -gt 0 ] && [ "$size" -ge "$off" ]; then
            tail -c +"$((off + 1))" -- "$path" 2>/dev/null
        else
            cat -- "$path" 2>/dev/null
        fi
    )
    [ -n "$rules" ] || return 0
    printf '%s' "$rules" | sort -u
}

# wv_attempt_policy_json — the call's policy provenance, for call_completed.
#
# A call with no verdict is NOT an allow. applicable_rules is what the policy
# contract says can decide inside this operation (the generated
# _wv_policy_applicable); evaluated_rules is what this call recorded a verdict
# for. The call is countable only when the two are equal, the journal itself
# holds a verdict for every evaluated rule -- derived from the journal, not
# taken from the marker's word -- and it ran in evidence mode, where no write
# that failed can have been swallowed.
wv_attempt_policy_json() {
    local verdicts applicable evaluated journaled extra missing state reason countable=false
    verdicts=$(wv_attempt_verdict_count)
    evaluated=$(wv_attempt_evaluated_rules)
    journaled=$(_wv_attempt_journaled_rules)
    if declare -F _wv_policy_applicable >/dev/null; then
        # The set arithmetic is done in bash: the tr/sed/sort and comm/sed
        # pipelines it replaces cost about a dozen forks per journaled call,
        # most of them over empty lists (wv-5b58b5). Same lists, same order.
        local rule_words rule_lines="" w
        rule_words=$(_wv_policy_applicable "$_WV_ATTEMPT_OPERATION" "$_WV_ATTEMPT_SUBOPERATION")
        for w in $rule_words; do rule_lines+="$w"$'\n'; done
        applicable=""
        [ -z "$rule_lines" ] || applicable=$(printf '%s' "$rule_lines" | sort -u)
        extra=$(_wv_attempt_set_minus "$evaluated" "$applicable")
        missing=$(_wv_attempt_set_minus "$applicable" "$evaluated")
    else
        applicable="" extra="" missing=""
        state="inconsistent"
        reason="no policy projection was loaded, so the applicable rule set is unknown"
    fi
    if [ -n "${state:-}" ]; then
        :
    elif [ -n "$extra" ]; then
        state="inconsistent"
        reason="verdicts were recorded for rules the policy contract does not apply to this operation: ${extra//$'\n'/ }"
    elif [ "$journaled" != "$evaluated" ]; then
        state="inconsistent"
        reason="the verdict marker and the journal disagree about which rules this call evaluated"
    elif [ -n "$missing" ] && [ "${verdicts:-0}" -eq 0 ]; then
        state="unavailable"
        reason="no applicable rule recorded a verdict for this call, so silence is not an allow: ${missing//$'\n'/ }"
    elif [ -n "$missing" ]; then
        state="partial"
        reason="applicable rules left no verdict for this call: ${missing//$'\n'/ }"
    else
        state="complete"
        if ! wv_attempt_evidence_mode; then
            reason="every applicable rule recorded a verdict, but outside evidence mode a failed write is swallowed, so the call is not countable"
        elif [ -n "$applicable" ]; then
            countable=true
            reason="every rule the policy contract applies to this operation recorded a durable verdict"
        else
            countable=true
            reason="the policy contract (policy_identity) applies no in-call rule to this operation"
        fi
    fi
    printf '{"state":"%s","countable":%s,"verdicts":%s,"applicable_rules":%s,"evaluated_rules":%s,"reason":"%s"}' \
        "$state" "$countable" "${verdicts:-0}" "$(_wv_attempt_rules_json "$applicable")" \
        "$(_wv_attempt_rules_json "$evaluated")" "$(wv_json_escape "$reason")"
}

# wv_attempt_verdicts_reset — release this call's marker. A marker that cannot be
# removed is reported, not ignored: it would block the id rather than leak into
# the next call (the claim is exclusive), but it is still a write that failed.
wv_attempt_verdicts_reset() {
    local marker
    wv_attempt_journal_enabled || return 0
    [ -n "${_WV_JOURNAL_SUPPRESSED:-}" ] && return 0
    marker=$(_wv_attempt_verdict_marker)
    rm -f "$marker" 2>/dev/null
    if [ -e "$marker" ]; then
        _wv_attempt_fail "attempt verdict marker could not be removed at $marker"
        return 1
    fi
}

wv_attempt_context() {
    _WV_ATTEMPT_CALL_ID="$1"
    _WV_ATTEMPT_WORKFLOW_ID="$2"
    _WV_ATTEMPT_TRACE_ID="$3"
    _WV_ATTEMPT_SOURCE="$4"
    _WV_ATTEMPT_REPO_ROOT="$5"
    _WV_ATTEMPT_OPERATION="$6"
    _WV_ATTEMPT_SUBOPERATION="$7"
    _WV_ATTEMPT_EVIDENCE_CLASS="$8"
    _WV_ATTEMPT_TARGETS="$9"
    _WV_ATTEMPT_REGISTRY_IDENTITY="${10}"
    _WV_ATTEMPT_REGISTRY_SCHEMA="${11}"
    _WV_ATTEMPT_CAUSAL_BEFORE="${12}"
    # Empty for a root call, the enclosing call's id for a nested one. Nullable
    # rather than optional: a reader must be able to tell "this call had no
    # parent" from "this writer did not record parents", which is the difference
    # between a complete tree and an unknown one.
    _WV_ATTEMPT_PARENT_CALL_ID="${13:-}"
    # The policy contract binds separately from the capability registry: one says
    # what an operation touches, the other what may refuse it, and a reader must
    # be able to tell which of the two changed between calls.
    _WV_ATTEMPT_POLICY_IDENTITY="${14:-}"
    _WV_ATTEMPT_POLICY_SCHEMA="${15:-}"
    export _WV_ATTEMPT_CALL_ID
}

# Fields each event type must supply beyond the envelope. Kept here and in
# contracts/attempt-journal-v1.schema.json, and the suite requires the two to
# agree: the schema is what a reader validates against, this is what stops a bad
# event being written in the first place.
_wv_attempt_required_fields() {
    case "$1" in
        call_started) printf 'argv disposition' ;;
        policy_verdict) printf 'decision rule would_violate_invariant' ;;
        non_policy_refusal) printf 'category detail' ;;
        mutation_disposition) printf 'causal_identity_after disposition exit_status' ;;
        call_completed) printf 'causal_identity_after disposition elapsed_ms exit_status policy' ;;
        *) return 1 ;;
    esac
}

_wv_attempt_fail() {
    local message="$1"
    if wv_attempt_evidence_mode; then
        _WV_JOURNAL_BROKEN=1
        echo "wv: $message" >&2
        echo "wv: evidence mode requires every attempt-journal write to succeed; failing the call closed" >&2
        exit 1
    fi
    return 1
}

# wv_attempt_emit <event> [key=string | key:=raw-json]...
#
# The envelope is added here. A caller passing an unknown event, or omitting a
# field that event requires, is a defect in the caller and is treated as one.
wv_attempt_emit() {
    local event="$1"; shift
    local required field pair key value body="" path line rule=""
    wv_attempt_journal_enabled || return 0
    [ -n "${_WV_JOURNAL_SUPPRESSED:-}" ] && return 0
    [ -n "${_WV_JOURNAL_BROKEN:-}" ] && return 1

    if ! required=$(_wv_attempt_required_fields "$event"); then
        _wv_attempt_fail "attempt journal received unknown event '$event'"
        return 1
    fi
    if [ -z "${_WV_ATTEMPT_CALL_ID:-}" ]; then
        _wv_attempt_fail "attempt journal event '$event' emitted before the call context was set"
        return 1
    fi

    for pair in "$@"; do
        case "$pair" in
            *:=*)
                key="${pair%%:=*}"; value="${pair#*:=}"
                body+=",\"$key\":$value"
                ;;
            *=*)
                key="${pair%%=*}"; value="${pair#*=}"
                [ "$key" = "rule" ] && rule="$value"
                wv_json_escape_to value "$value"
                body+=",\"$key\":\"$value\""
                ;;
            *)
                _wv_attempt_fail "attempt journal field '$pair' is neither key=value nor key:=json"
                return 1
                ;;
        esac
    done
    for field in $required; do
        case "$body" in
            *"\"$field\":"*) ;;
            *)
                _wv_attempt_fail "attempt journal event '$event' is missing required field '$field'"
                return 1
                ;;
        esac
    done

    if ! path=$(wv_attempt_journal_path); then
        _wv_attempt_fail "evidence mode requires WV_ATTEMPT_JOURNAL to name a journal path"
        return 1
    fi

    local parent_json="null"
    [ -n "${_WV_ATTEMPT_PARENT_CALL_ID:-}" ] &&
        { wv_json_escape_to parent_json "$_WV_ATTEMPT_PARENT_CALL_ID"; parent_json="\"$parent_json\""; }

    # Every field is escaped into a variable and the line is built with
    # printf -v: the $(wv_json_escape ...) form forked a dozen subshells per
    # event (wv-5b58b5). Same fields, same order, same bytes.
    local ts e_call e_wf e_trace e_src e_repo e_op e_sub e_class e_rid e_rschema e_pid e_pschema
    wv_now us ts || ts=""
    wv_json_escape_to e_call "$_WV_ATTEMPT_CALL_ID"
    wv_json_escape_to e_wf "$_WV_ATTEMPT_WORKFLOW_ID"
    wv_json_escape_to e_trace "$_WV_ATTEMPT_TRACE_ID"
    wv_json_escape_to e_src "$_WV_ATTEMPT_SOURCE"
    wv_json_escape_to e_repo "$_WV_ATTEMPT_REPO_ROOT"
    wv_json_escape_to e_op "$_WV_ATTEMPT_OPERATION"
    wv_json_escape_to e_sub "$_WV_ATTEMPT_SUBOPERATION"
    wv_json_escape_to e_class "$_WV_ATTEMPT_EVIDENCE_CLASS"
    wv_json_escape_to e_rid "$_WV_ATTEMPT_REGISTRY_IDENTITY"
    wv_json_escape_to e_rschema "$_WV_ATTEMPT_REGISTRY_SCHEMA"
    wv_json_escape_to e_pid "$_WV_ATTEMPT_POLICY_IDENTITY"
    wv_json_escape_to e_pschema "$_WV_ATTEMPT_POLICY_SCHEMA"
    printf -v line '{"format":"%s","event":"%s","ts":"%s","call_id":"%s","parent_call_id":%s,"workflow_id":"%s","trace_id":"%s","source":"%s","repo_root":"%s","operation":"%s","suboperation":"%s","evidence_class":"%s","mutation_targets":%s,"registry_identity":"%s","registry_schema":"%s","policy_identity":"%s","policy_schema":"%s","causal_identity_before":%s%s}' \
        "$WV_ATTEMPT_JOURNAL_FORMAT" "$event" "$ts" \
        "$e_call" "$parent_json" "$e_wf" \
        "$e_trace" "$e_src" \
        "$e_repo" "$e_op" \
        "$e_sub" "$e_class" \
        "${_WV_ATTEMPT_TARGETS:-[]}" "$e_rid" \
        "$e_rschema" "$e_pid" \
        "$e_pschema" "${_WV_ATTEMPT_CAUSAL_BEFORE:-null}" "$body"

    # The directory is ensured once per process, not per event (wv-5b58b5); a
    # directory removed later still fails the append below and is reported.
    if [ "${_WV_ATTEMPT_DIR_READY:-}" != "${path%/*}" ]; then
        if ! hot_zone_ensure "${path%/*}" 2>/dev/null; then
            _wv_attempt_fail "attempt journal write failed at $path"
            return 1
        fi
        _WV_ATTEMPT_DIR_READY="${path%/*}"
    fi
    if [ "$event" = "call_started" ]; then
        # Where this call's rows begin: _wv_attempt_journaled_rules reads only
        # from here (a missing journal starts at 0). One stat serves this and
        # the rotation check.
        _WV_ATTEMPT_JOURNAL_OFFSET=$(wv_stat size "$path" 2>/dev/null) || _WV_ATTEMPT_JOURNAL_OFFSET=0
        # A permanent analytics journal is size-bounded like the call log; an
        # evidence journal is a counted ledger and is never rotated.
        if ! wv_attempt_evidence_mode \
            && wv_log_over_bound "$_WV_ATTEMPT_JOURNAL_OFFSET" "${WV_ATTEMPT_JOURNAL_MAX_BYTES:-67108864}"; then
            wv_log_rotate "$path" "${WV_ATTEMPT_JOURNAL_MAX_BYTES:-67108864}"
            [ -f "$path" ] || _WV_ATTEMPT_JOURNAL_OFFSET=0
        fi
    fi
    if ! printf '%s\n' "$line" 2>/dev/null >> "$path"; then
        _wv_attempt_fail "attempt journal write failed at $path"
        return 1
    fi
    # The marker follows the durable journal line, never precedes it, so a rule
    # it names is one the journal already holds. A marker that cannot be written
    # would under-report the evaluated set, so it fails like the journal write.
    if [ "$event" = "policy_verdict" ]; then
        local marker
        marker=$(_wv_attempt_verdict_marker)
        if ! printf '%s\n' "$rule" >> "$marker" 2>/dev/null; then
            _wv_attempt_fail "attempt verdict marker write failed at $marker"
            return 1
        fi
    fi
    return 0
}

# wv_policy_verdict <rule_id> <decision> <would_violate_invariant> [bypass] [detail] [clause-json]
#
# What a gate records when it decides. rule_id is a contracts/policy-rules-v1.json
# rule, never a function name or a message, and scripts/weave_policy.py requires
# every command-gate rule to reach this at its declared site. A bypassed gate
# records the decision it made (allow) with the flag or knob that caused it, so
# an override is evidence rather than silence. clause is the typed values a
# SQLite-owned rule decided on, copied from the close receipt. The result is
# returned, never discarded: in evidence mode the emitter fails the call closed.
wv_policy_verdict() {
    local rule="$1" decision="$2" invariant="$3" bypass="${4:-}" detail="${5:-}" clause="${6:-}"
    local fields=("rule=$rule" "decision=$decision" "would_violate_invariant=$invariant")
    [ -n "$bypass" ] && fields+=("bypass=$bypass")
    [ -n "$detail" ] && fields+=("detail=$detail")
    [ -n "$clause" ] && fields+=("clause:=$clause")
    # A deny is the rule's own decision, so the call's reason is attested here
    # once rather than at every gate that reaches it (wv-9c3fdd).
    [ "$decision" != deny ] || wv_call_reason policy_denied
    wv_attempt_emit policy_verdict "${fields[@]}"
}

# wv_policy_refusal <category> <detail> [reason-code]
#
# A refusal that is not a policy decision: input_validation, expected_conflict
# or infrastructure_failure (contracts/policy-rules-v1.json non_policy_categories).
# Recording it is what keeps a malformed argument or a lost race from being
# counted as a counterweight event, or from vanishing.
#
# reason-code is the contracts/error-catalog-v1.json code for the call log.
# Only expected_conflict implies one (conflict): input_validation covers both a
# malformed request and a missing target, and infrastructure_failure does not
# say which failure, so without a code the call stays unclassified rather than
# carrying a guess, or an earlier reason the refusal superseded.
wv_policy_refusal() {
    local code="${3:-}"
    [ -n "$code" ] || [ "$1" != expected_conflict ] || code=conflict
    if [ -n "$code" ]; then wv_call_reason "$code"; else wv_call_reason_clear; fi
    wv_attempt_emit non_policy_refusal "category=$1" "detail=$2"
}

# wv_call_reason <code> — the catalog reason this call fails for (wv-9c3fdd).
#
# Observation only: it never changes an exit code or output, and a reason a
# call records and then succeeds past is ignored, since exit 0 is success. The
# reason goes to a file, not a variable, so a site inside $(...) or a helper
# process reaches the call's row; scripts/wv gives every call its own file,
# which keeps a nested wv's reason out of its parent's row. The last reason
# recorded wins: a failing site states its own cause over a helper's.
wv_call_reason() {
    [ -n "${WV_CALL_REASON_FILE:-}" ] || return 0
    case "$1" in ''|*[!a-z_]*) return 0 ;; esac
    { printf '%s\n' "${1:0:64}" > "$WV_CALL_REASON_FILE"; } 2>/dev/null || true
    return 0
}

# wv_call_reason_clear — a failure with no catalog reason: the call records
# unclassified, not a reason an earlier step left behind.
wv_call_reason_clear() {
    [ -n "${WV_CALL_REASON_FILE:-}" ] || return 0
    { : > "$WV_CALL_REASON_FILE"; } 2>/dev/null || true
    return 0
}

# BEGIN GENERATED error-catalog classes (python3 scripts/weave_errors.py generate) -- DO NOT EDIT
WV_ERROR_CATALOG_VERSION="weave.ipc.v1"
WV_ERROR_CATALOG_IDENTITY="e4de78594e7289981251b213e9ab4f30c858d2138d2ca364fb6c959ad530db62"
# _wv_error_class <code> prints the catalog exit_class of a reason code;
# an unknown code prints nothing and returns 1.
_wv_error_class() {
    case "$1" in
        conflict) printf %s transient ;;
        deadline_exceeded) printf %s transient ;;
        durability_pending) printf %s transient ;;
        evidence_missing) printf %s policy ;;
        evidence_stale) printf %s policy ;;
        internal) printf %s internal ;;
        invalid_argument) printf %s usage ;;
        not_found) printf %s not_found ;;
        outcome_unknown) printf %s transient ;;
        policy_denied) printf %s policy ;;
        provider_unavailable) printf %s transient ;;
        repository_mismatch) printf %s usage ;;
        stale_revision) printf %s transient ;;
        unsupported_capability) printf %s usage ;;
        *) return 1 ;;
    esac
}
# END GENERATED error-catalog classes
