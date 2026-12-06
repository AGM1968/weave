#!/bin/bash
# wv-hook-observe.sh — typed evidence of a host-hook policy decision (wv-664b7f).
#
# A host hook decides before wv is invoked, so its decision has no wv call and
# never enters the attempt journal or the E1 denominator (contracts/
# policy-rules-v1.json denominator, wv-bd3041). Without a record, a hook denial
# names no rule anywhere, and policy totality cannot tell a hook rule that
# fired from one that never ran. _hc_observe writes that record: the contract
# rule_id, the decision, any bypass, and the contract identity, and nothing
# that identifies a wv call (contracts/hook-observation-v1.schema.json).
#
# Opt-in, like the attempt journal: WV_HOOK_OBSERVATIONS names a JSONL path,
# from the environment or, failing that, from config.env under wv-config.sh's
# rule (wv-5b58b5): a host starts hooks without config.env loaded, so a path set
# there with `wv config set` reached no hook. Unset in both, this does nothing.
# It never changes a hook's decision or exit status. No side effects on source,
# so the hottest hook (bash-dedup) can load it; the config is read only when a
# decision is recorded, once per process.

[ -n "${_WV_HOOK_OBSERVE_LOADED:-}" ] && return 0
_WV_HOOK_OBSERVE_LOADED=1
_HO_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# _ho_resolve -- set _HO_PATH to the observations path for this process: the
# environment's, else what wv-config.sh resolves (its suite guard and
# precedence, not a copy of them), read in a subshell so nothing it sets leaks
# into the hook. Called directly, never in $( ), so the answer is cached.
_ho_resolve() {
    if [ -n "${WV_HOOK_OBSERVATIONS:-}" ]; then
        _HO_PATH="$WV_HOOK_OBSERVATIONS"
        return 0
    fi
    if [ -z "${_HO_PATH_RESOLVED:-}" ]; then
        # shellcheck source=scripts/lib/wv-config.sh
        _HO_PATH=$(. "$_HO_LIB_DIR/wv-config.sh" >/dev/null 2>&1; printf '%s' "${WV_HOOK_OBSERVATIONS-}")
        _HO_PATH_RESOLVED=1
    fi
    return 0
}

# _hc_observe <rule_id> <decision> [bypass]
# The hook event defaults to PreToolUse; a Stop hook sets _HC_HOOK_EVENT=Stop.
_hc_observe() {
    local rule="$1" decision="$2" bypass="${3:-}" path
    _ho_resolve
    path="${_HO_PATH:-}"
    [ -n "$path" ] || return 0
    # Size-bounded like the call log, checked once per process (wv_log_rotate
    # is loaded with the hook libraries; without it, no rotation, as before).
    if [ -z "${_HO_ROTATED:-}" ]; then
        _HO_ROTATED=1
        declare -F wv_log_rotate >/dev/null && wv_log_rotate "$path" "${WV_HOOK_OBSERVATIONS_MAX_BYTES:-67108864}"
    fi
    if [ -z "${WV_POLICY_IDENTITY:-}" ]; then
        # shellcheck source=/dev/null
        . "$_HO_LIB_DIR/wv-policy-rules.sh" 2>/dev/null ||
            . "${HOME}/.local/lib/weave/lib/wv-policy-rules.sh" 2>/dev/null || true
    fi
    # harness/model (wv-e83476) identify who ran the hook, never a wv call:
    # wv_telemetry_identity is their one definition (wv-resolve-runtime.sh,
    # loaded by wv-hook-common.sh); unloaded, both read unknown.
    declare -F wv_telemetry_identity >/dev/null && wv_telemetry_identity
    jq -cn \
        --arg hook "$(basename "${0:-hook}")" \
        --arg hook_event "${_HC_HOOK_EVENT:-PreToolUse}" \
        --arg rule "$rule" --arg decision "$decision" --arg bypass "$bypass" \
        --arg identity "${WV_POLICY_IDENTITY:+sha256:$WV_POLICY_IDENTITY}" \
        --arg harness "${_WV_TEL_HARNESS:-unknown}" --arg model "${_WV_TEL_MODEL:-unknown}" \
        --arg ts "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{format: "weave.hook-observation.v1", event: "hook_decision", hook: $hook,
          hook_event: $hook_event, rule: $rule, decision: $decision,
          policy_identity: $identity, harness: $harness, model: $model, ts: $ts}
         + (if $bypass == "" then {} else {bypass: $bypass} end)' \
        >> "$path" 2>/dev/null || true
    return 0
}
