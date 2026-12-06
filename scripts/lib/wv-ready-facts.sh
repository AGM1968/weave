#!/bin/bash
# wv-ready-facts.sh -- ready eligibility as named predicates and structured facts
# (wv-2927bb, queue step S1a of the work-order proposal wv-c918c4).
#
# 'wv ready' asks one question of every node: is it todo, ready work, unblocked,
# unreserved, and not claimed by another session? The predicates below are the
# single source for that question. cmd_ready composes its WHERE clause from them,
# and wv_ready_facts_json reports, for every open node, whether it is ready and
# which predicate excluded it. Because both read the same fragments, the facts
# cannot drift from what ready shows.
#
# Blocking reuses the existing single source, wv_blocking_reason (wv-db.sh): its
# precedence (status > deferral > edge) is reported as one fact, never restated.
# Every function here only reads. Requires wv-db.sh (db_query_json, wv_kind_sql,
# wv_blocking_reason). Each predicate takes the node table alias (default n).

# Status: only todo nodes are ready.
wv_ready_pred_todo() {
    local n="${1:-n}"
    printf "%s.status = 'todo'" "$n"
}

# Kind: findings and memories are surfaced separately, never as ready work.
wv_ready_pred_work_kind() {
    local n="${1:-n}"
    printf "COALESCE(%s, '') NOT IN ('finding', 'memory')" "$(wv_kind_sql "$n")"
}

# Blocking: the unified signal (status, deferral, edge) yields no reason.
wv_ready_pred_unblocked() {
    local n="${1:-n}"
    printf "(%s) IS NULL" "$(wv_blocking_reason "$n")"
}

# Reservation: true when the node is held for a counted capture (wv-0060db).
wv_ready_pred_reserved() {
    local n="${1:-n}"
    printf "COALESCE(json_extract(%s.metadata, '\$.e5_reserved'), json_extract(%s.metadata, '\$.reserved'), 0) IN (1, 'true')" "$n" "$n"
}

# Claim: true when another session holds the claim. agent_id is SQL-escaped.
wv_ready_pred_claimed_by_other() {
    local n="${1:-n}" agent_id="$2"
    printf "(json_extract(%s.metadata, '\$.claimed_by') IS NOT NULL AND json_extract(%s.metadata, '\$.claimed_by') != '%s')" \
        "$n" "$n" "$agent_id"
}

# The WHERE clause of wv ready. show_all=true keeps reserved nodes and nodes
# claimed by another session, as 'wv ready --all' does.
wv_ready_where() {
    local n="${1:-n}" agent_id="$2" show_all="${3:-false}"
    local where
    where="$(wv_ready_pred_todo "$n") AND $(wv_ready_pred_work_kind "$n") AND $(wv_ready_pred_unblocked "$n")"
    if [ "$show_all" != true ]; then
        where="$where AND NOT ($(wv_ready_pred_reserved "$n")) AND NOT $(wv_ready_pred_claimed_by_other "$n" "$agent_id")"
    fi
    printf '%s' "$where"
}

# A JSON array of the facts that keep a node out of wv ready, in a fixed order;
# an empty array means the node is ready. Fact names follow the predicates:
# not_todo, not_ready_kind, blocking:<status|deferral|edge>, reserved,
# claimed_by_other.
wv_ready_exclusions_sql() {
    local n="${1:-n}" agent_id="$2"
    cat <<SQL
(SELECT json_group_array(f) FROM (
    SELECT 1 AS o, 'not_todo' AS f WHERE NOT ($(wv_ready_pred_todo "$n"))
    UNION ALL SELECT 2, 'not_ready_kind' WHERE NOT ($(wv_ready_pred_work_kind "$n"))
    UNION ALL SELECT 3, 'blocking:' || ($(wv_blocking_reason "$n")) WHERE NOT ($(wv_ready_pred_unblocked "$n"))
    UNION ALL SELECT 4, 'reserved' WHERE $(wv_ready_pred_reserved "$n")
    UNION ALL SELECT 5, 'claimed_by_other' WHERE $(wv_ready_pred_claimed_by_other "$n" "$agent_id")
    ORDER BY o))
SQL
}

# Facts for every open (non-done) node: [{id, ready, exclusions}], ordered by id,
# with ready a JSON boolean and exclusions a JSON array (sqlite3 -json returns
# both as scalars, so they are normalized here, once, for every caller).
# agent_id is the session id the claim fact is judged against, SQL-escaped.
wv_ready_facts_json() {
    local agent_id="$1" rows
    rows=$(db_query_json "SELECT n.id AS id,
            $(wv_ready_exclusions_sql n "$agent_id") AS exclusions
        FROM nodes n WHERE n.status != 'done' ORDER BY n.id;") || return 1
    [ -n "$rows" ] || rows='[]'
    printf '%s' "$rows" | jq -M -c 'map(.exclusions |= (if type == "string" then fromjson else . end)
                                    | {id, ready: (.exclusions | length == 0), exclusions})'
}

# ---------------------------------------------------------------------------
# Queue facts (wv-a40b5a, queue step S1b of the work-order proposal wv-c918c4).
#
# wv_queue_facts_json emits one host-neutral document (schema
# weave.queue-facts.v1, contracts/queue-facts-v1.schema.json) with the
# normalized facts of every open node and a reason code for every diagnostic
# of the proposal's tables, with the S1c three (wv-202a30): superseded_open
# from supersedes edges, competing_open_plans from the plans that implement an
# epic (an epic's blocks edge into a plan orders it, never makes it one of the
# epic's plans; wv-0829fa), and overlap_candidate from a provider's overlap pairs, less the pairs
# an edge already joins. It reports facts and codes only: the
# disposition, work class, leverage and order are the queue's (S2), so no
# axis is folded into another here.
#
# Every fact names its authority: the predicates above, wv_blocking_reason,
# graph edges, the generated priority column, the criteria count wv add
# reports, the claim policy of wv work --continue (_work_claim_held_by_other),
# the node field registry, and the node_files table. Node text feeds one
# advisory heuristic only (text_says_blocked_without_edge, confidence low).
# Facts outside the graph arrive in an observations document (actor, live
# local actors, test cost, commit trailers, evidence closures, overlap pairs);
# one that was not observed is reported unknown, never zero. An overlap
# provider produces evidence; the graph decides which pairs it already joins.
# Everything here only reads.

# Fixed policy values. Criteria: more than 50 is suspicious (owner ruling
# 2026-11-26, wv-acfa1e). Priority root: explicit priority 0 or 1.
WV_QUEUE_CRITERIA_THRESHOLD=50
WV_QUEUE_PRIORITY_ROOT_MAX=1

# The raw per-node rows: graph facts as SQL reads them, one row per open node.
wv_queue_raw_sql() {
    local agent_id="$1"
    cat <<SQL
WITH RECURSIVE up(start, node, depth) AS (
    SELECT id, id, 0 FROM nodes WHERE status != 'done'
    UNION
    SELECT up.start, e.target, up.depth + 1 FROM up
    JOIN edges e ON e.source = up.node AND e.type IN ('implements', 'blocks')
    WHERE up.depth < 64
), roots AS (
    SELECT up.start AS id, json_group_array(DISTINCT up.node) AS ids FROM up
    JOIN nodes r ON r.id = up.node
    WHERE up.node != up.start AND r.status != 'done'
      AND typeof(r.priority) = 'integer' AND r.priority BETWEEN 0 AND $WV_QUEUE_PRIORITY_ROOT_MAX
    GROUP BY up.start
)
SELECT n.id AS id, n.text AS text, n.status AS status, n.created_at AS created_at,
    CASE WHEN json_valid(n.metadata) AND json_type(n.metadata) = 'object' THEN n.metadata ELSE 'null' END AS metadata,
    $(wv_kind_sql n) AS kind,
    $(wv_ready_exclusions_sql n "$agent_id") AS exclusions,
    ($(wv_blocking_reason n)) AS blocking,
    CASE WHEN $(wv_ready_pred_reserved n) THEN 1 ELSE 0 END AS reserved,
    (SELECT json_group_array(e.source) FROM edges e JOIN nodes b ON b.id = e.source
        WHERE e.target = n.id AND e.type = 'blocks' AND b.status != 'done') AS open_blockers,
    (SELECT json_group_array(e.target) FROM edges e JOIN nodes t ON t.id = e.target
        WHERE e.source = n.id AND e.type = 'blocks' AND t.status != 'done') AS unblocks,
    (SELECT COUNT(*) FROM edges e JOIN nodes c ON c.id = e.source
        WHERE e.target = n.id AND e.type = 'implements' AND c.status != 'done') AS children_open,
    (SELECT COUNT(*) FROM edges e JOIN nodes c ON c.id = e.source
        WHERE e.target = n.id AND e.type = 'implements' AND c.status = 'done') AS children_done,
    (SELECT COUNT(*) FROM edges e WHERE (e.source = n.id OR e.target = n.id) AND e.source != e.target) AS edge_count,
    CASE json_type(n.metadata, '\$.done_criteria')
        WHEN 'array' THEN json_array_length(n.metadata, '\$.done_criteria')
        WHEN 'text' THEN CASE WHEN trim(json_extract(n.metadata, '\$.done_criteria')) != '' THEN 1 ELSE 0 END
        ELSE 0 END AS criteria_count,
    CASE WHEN typeof(n.priority) = 'integer' AND n.priority BETWEEN 0 AND 4 THEN n.priority END AS priority,
    (SELECT COUNT(*) FROM nodes s WHERE s.id = json_extract(n.metadata, '\$.superseded_by')) AS successor_exists,
    (SELECT COUNT(*) FROM edges e WHERE e.source = n.id AND e.type = 'supersedes'
        AND e.target = json_extract(n.metadata, '\$.superseded_by')) AS successor_edge,
    (SELECT json_group_array(f.path) FROM (SELECT path FROM node_files WHERE node_id = n.id ORDER BY path) f) AS files,
    COALESCE((SELECT ids FROM roots WHERE roots.id = n.id), '[]') AS priority_roots,
    (SELECT json_group_array(e.target) FROM edges e WHERE e.source = n.id AND e.type = 'supersedes') AS supersedes,
    (SELECT json_group_array(DISTINCT x.id) FROM edges e
        JOIN nodes x ON x.id = e.target
        WHERE e.source = n.id AND e.type = 'implements' AND x.id != n.id AND x.status != 'done'
          AND $(wv_kind_sql x) = 'epic') AS epics,
    (SELECT json_group_array(DISTINCT CASE WHEN e.source = n.id THEN e.target ELSE e.source END) FROM edges e
        WHERE (e.source = n.id OR e.target = n.id) AND e.source != e.target
          AND e.type IN ('blocks', 'supersedes')) AS order_links,
    (SELECT json_group_array(DISTINCT CASE WHEN e.source = n.id THEN e.target ELSE e.source END) FROM edges e
        WHERE (e.source = n.id OR e.target = n.id) AND e.source != e.target
          AND e.type IN ('relates_to', 'supersedes', 'implements', 'blocks')) AS joined
FROM nodes n WHERE n.status != 'done' ORDER BY n.id;
SQL
}

# The jq program that turns raw rows and observations into the facts document.
# Each reason carries the code catalog's confidence and source, so a reason
# cannot name an authority the catalog does not.
WV_QUEUE_FACTS_JQ='
def catalog: {
  kind_not_ready_work: ["high", "wv_ready_pred_work_kind"],
  formal_blocker: ["high", "wv_blocking_reason"],
  active_deferral: ["high", "wv_blocking_reason"],
  reserved_slot: ["high", "wv_ready_pred_reserved"],
  claimed_by_self: ["high", "claim_policy"],
  claimed_by_own_earlier_session: ["high", "claim_policy"],
  claimed_by_other: ["high", "claim_policy"],
  claimed_by_live_other: ["high", "observation.live_local_actors"],
  claimed_by_other_liveness_unknown: ["high", "observation.live_local_actors"],
  container_has_open_children: ["high", "edges.implements"],
  all_children_done_parent_open: ["high", "edges.implements"],
  directly_unblocks: ["high", "edges.blocks"],
  path_to_priority_root: ["high", "edges.implements_blocks+priority"],
  missing_done_criteria: ["high", "metadata.done_criteria"],
  suspicious_criteria_cardinality: ["medium", "metadata.done_criteria"],
  invalid_metadata_shape: ["high", "node_field_registry+work_order_policy.declared_hints"],
  high_risk_orphan: ["high", "edges+metadata.risk_level"],
  missing_semantic_edge: ["medium", "metadata.superseded_by+edges.supersedes"],
  text_says_blocked_without_edge: ["low", "node_text"],
  unmapped_test_cost: ["high", "observation.test_cost"],
  source_in_evidence_closure: ["high", "node_files+observation.evidence_closure"],
  implementation_commits_exist: ["high", "observation.commit_trailers"],
  superseded_open: ["high", "edges.supersedes"],
  competing_open_plans: ["high", "edges.implements+blocks_supersedes"],
  overlap_candidate: ["low", "observation.overlap_pairs-edges"]
}
# The blocking codes of declared hints (S3b, wv-df53b7) and their source are
# read from the contract (declared_hints), never restated here.
+ ([ $policy.declared_hints.fields[] | (.blocks? // empty) | .source as $s | .codes[] | {key: ., value: ["high", $s]} ]
   | from_entries);
# The number of groups the plans $L form when $nb (id -> linked ids) joins them:
# each plan takes the least label among itself and its linked plans, |L| times.
def groups($L; $nb):
  reduce range(0; $L | length) as $i (($L | map({key: ., value: .}) | from_entries);
    . as $lab | reduce $L[] as $p (.; .[$p] = ([$lab[$p]] + [($nb[$p] // [])[] | $lab[.] // empty] | min)))
  | [.[]] | unique | length;
def reason($code; $ev): {code: $code, confidence: catalog[$code][0], source: catalog[$code][1], evidence: $ev};
def arr: if type == "string" then fromjson else . end;
($obs.actor // {}) as $actor
| ($actor.session // $actor.id) as $session
| ([$actor.id, $actor.legacy] | map(select(. != null and . != $session))) as $adoptable
| ($obs | has("live_local_actors")) as $live_known
| ($obs.live_local_actors // []) as $live
| ($obs.evidence_closure // {}) as $closures
| (map({key: .id, value: .}) | from_entries) as $open
| (map({key: .id, value: (.order_links | arr)}) | from_entries) as $links
| ([ .[] | select(.kind == "plan") | {id, epic: (.epics | arr)[]} ] | group_by(.epic)
   | map({key: .[0].epic, value: (map(.id) | unique)}) | from_entries) as $plans_by_epic
| ($plans_by_epic | with_entries(select((.value | length) >= 2 and groups(.value; $links) >= 2))) as $competing
| (($obs.overlap_pairs // {}).pairs // []) as $pairs
| (($obs.overlap_pairs // {}).provider // null) as $provider
| $policy.declared_hints.fields.approval.blocks as $approval_rule
| $policy.declared_hints.fields.environment.blocks as $envreq_rule
| ($repo.approvers // {}) as $approvers
| ([ $approvers | to_entries[] | select((.value | index($actor.id)) != null) | .key ]) as $roles
| ($obs | has("environment")) as $envreq_known
| (($obs.environment // {}).requirements // {}) as $envreq_states
| (($obs.environment // {}).provider // null) as $envreq_provider
| (map({key: .id, value: (.joined | arr)}) | from_entries) as $joined
| ([ $pairs[] | select(length == 2 and $open[.[0]] != null and $open[.[1]] != null)
     | . as $pr | select(($joined[$pr[0]] | index($pr[1])) == null)
     | {(.[0]): [.[1]]}, {(.[1]): [.[0]]} ]
   | reduce .[] as $o ({}; reduce ($o | to_entries[]) as $e (.; .[$e.key] += $e.value))) as $overlap
| {
  schema: "weave.queue-facts.v1",
  actor: {id: ($actor.id // null), session: $session, legacy: ($actor.legacy // null), roles: $roles},
  observed: {liveness: $live_known, test_cost: ($obs | has("test_cost")),
             commit_trailers: ($obs | has("commit_trailers")), evidence_closure: ($obs | has("evidence_closure")),
             overlap: ($obs | has("overlap_pairs")), environment: $envreq_known},
  policy: {criteria_threshold: $threshold, priority_root_max: $rootmax},
  nodes: [ .[] | . as $r
    | ($r.metadata | arr) as $m
    | ($r.exclusions | arr) as $ex
    | ($r.open_blockers | arr) as $blockers
    | ($r.unblocks | arr) as $unblocks
    | ($r.files | arr) as $files
    | ($r.priority_roots | arr) as $roots
    | (($m // {}) | .claimed_by) as $holder
    | (($m // {}) | .risk_level) as $risk
    | ([ if $m == null then "metadata" else empty end,
         if $m != null and ($m | has("risk_level")) and ($risk != null) and (($registry_risk | index($risk)) == null)
           then "risk_level" else empty end,
         if $holder != null and ($holder | type) != "string" then "claimed_by" else empty end ]) as $bad_core
    | (if ($m | type) == "object" then ($m | wv_declared_hint_errors($policy)) else [] end) as $hint_errors
    | ([ $hint_errors[].field ]) as $bad_hints
    | ($bad_core + $bad_hints) as $bad_fields
    | (if $holder == null then "none"
       elif ($holder | type) != "string" then "invalid"
       elif $holder == $session then "self"
       elif ($adoptable | index($holder)) != null then "own_earlier_session"
       else "other" end) as $relation
    | (if $relation != "other" then null elif ($live | index($holder)) != null then "live" else "unknown" end) as $liveness
    | ($r.edge_count == 0) as $orphan
    | (($obs.test_cost // {})[$r.id]) as $tc
    | (if $tc != null and $tc.state == "measured" and (($tc.seconds | type) == "number")
         then {state: "measured", seconds: $tc.seconds} else {state: "unknown"} end) as $test_cost
    | ([ $closures | to_entries[] | select(any(.value[]; ($files | index(.)) != null)) | .key ]) as $domains
    | (($obs.commit_trailers // {})[$r.id]) as $trailers
    | ([ $policy.declared_hints.fields | keys[] | . as $k
         | {key: $k, value: (if ($bad_hints | index($k)) != null or ($m | type) != "object" then null
                             else $m[$k] end)} ] | from_entries) as $declared
    | (if $declared.approval == null then null
       else {role: $declared.approval, holders: ($approvers[$declared.approval] // []),
             actor_holds: (($roles | index($declared.approval)) != null)} end) as $approval
    # Each requirement is available or absent as the provider reports it, else
    # unknown; unique sorts, so neither order nor repetition changes the facts.
    | (if $declared.environment == null then null
       else ($declared.environment | unique) as $req
         | {provider: $envreq_provider, observed: $envreq_known,
            available: [ $req[] | select($envreq_states[.] == "available") ],
            absent: [ $req[] | select($envreq_states[.] == "absent") ],
            unknown: [ $req[] | select($envreq_states[.] == null) ]} end) as $environment
    | {
      id: $r.id, kind: $r.kind, status: $r.status, created_at: $r.created_at,
      ready: ($ex | length == 0), exclusions: $ex,
      facts: {
        blocking: {reason: $r.blocking, open_blockers: $blockers, unblocks: $unblocks},
        claim: {holder: (if ($holder | type) == "string" then $holder else null end), relation: $relation, liveness: $liveness},
        children: {open: $r.children_open, done: $r.children_done},
        relations: {edges: $r.edge_count, orphan: $orphan, supersedes: ($r.supersedes | arr)},
        criteria: {count: $r.criteria_count},
        declared: $declared,
        approval: $approval,
        environment: $environment,
        impact: {risk_level: (if ($risk | type) == "string" then $risk else null end),
                 priority: $r.priority, effective_priority: ($r.priority // 2), priority_roots: $roots},
        test_cost: $test_cost,
        evidence: {closures: $domains, files: $files},
        commit_trailers: (if ($obs | has("commit_trailers")) then ($trailers // 0) else null end)
      },
      reasons: [
        (if ($r.kind == "finding" or $r.kind == "memory") then reason("kind_not_ready_work"; {kind: $r.kind}) else empty end),
        (if $r.blocking == "edge" or $r.blocking == "status" then reason("formal_blocker"; {via: $r.blocking, blockers: $blockers}) else empty end),
        (if $r.blocking == "deferral" then reason("active_deferral"; {}) else empty end),
        (if $r.reserved == 1 then reason("reserved_slot"; {}) else empty end),
        (if $approval != null and ($approval.actor_holds | not)
           then reason($approval_rule.codes.not_holder; {role: $approval.role, actor: ($actor.id // null), holders: $approval.holders}) else empty end),
        (if $environment != null and ($environment.absent | length) > 0
           then reason($envreq_rule.codes.absent; {absent: $environment.absent, provider: $envreq_provider}) else empty end),
        (if $environment != null and ($environment.unknown | length) > 0
           then reason($envreq_rule.codes.unknown; {unknown: $environment.unknown, provider: $envreq_provider, observed: $envreq_known}) else empty end),
        (if $relation == "self" then reason("claimed_by_self"; {holder: $holder}) else empty end),
        (if $relation == "own_earlier_session" then reason("claimed_by_own_earlier_session"; {holder: $holder}) else empty end),
        (if $relation == "other" then reason("claimed_by_other"; {holder: $holder}) else empty end),
        (if $liveness == "live" then reason("claimed_by_live_other"; {holder: $holder}) else empty end),
        (if $liveness == "unknown" then reason("claimed_by_other_liveness_unknown"; {holder: $holder, observed: $live_known}) else empty end),
        (if $r.children_open > 0 then reason("container_has_open_children"; {open: $r.children_open}) else empty end),
        (if $r.children_done > 0 and $r.children_open == 0 then reason("all_children_done_parent_open"; {done: $r.children_done}) else empty end),
        (if ($unblocks | length) > 0 then reason("directly_unblocks"; {nodes: $unblocks}) else empty end),
        (if ($roots | length) > 0 then reason("path_to_priority_root"; {roots: $roots}) else empty end),
        (if $r.criteria_count == 0 and ($r.kind != "finding" and $r.kind != "memory") then reason("missing_done_criteria"; {}) else empty end),
        (if $r.criteria_count > $threshold then reason("suspicious_criteria_cardinality"; {count: $r.criteria_count, threshold: $threshold}) else empty end),
        (if ($bad_fields | length) > 0 then reason("invalid_metadata_shape"; {fields: $bad_fields}
           + (if ($hint_errors | length) > 0 then {hints: $hint_errors} else {} end)) else empty end),
        (if $orphan and $risk == "high" then reason("high_risk_orphan"; {risk_level: $risk}) else empty end),
        (if $r.successor_exists > 0 and $r.successor_edge == 0 then reason("missing_semantic_edge"; {field: "superseded_by", names: $m.superseded_by}) else empty end),
        (if (($r.text // "") | test("^[A-Za-z]+\\(blocked[^)]*\\)"; "i")) and ($blockers | length) == 0
           then reason("text_says_blocked_without_edge"; {probe: "wv show \($r.id)"}) else empty end),
        (if $tc != null and $tc.state == "unmapped" then reason("unmapped_test_cost"; {}) else empty end),
        (if ($domains | length) > 0 then reason("source_in_evidence_closure"; {domains: $domains}) else empty end),
        (if $r.blocking == "deferral" and (($trailers // 0) > 0) then reason("implementation_commits_exist"; {commits: $trailers}) else empty end),
        (if ($r.supersedes | arr | length) > 0 then reason("superseded_open"; {by: ($r.supersedes | arr)}) else empty end),
        (if ($r.kind == "plan" or $r.kind == "decision")
           then ([ ($r.epics | arr)[] | select($competing[.] != null) | {epic: ., plans: $competing[.]} ]) as $c
             | if ($c | length) > 0 then reason("competing_open_plans"; {epics: $c}) else empty end
           else empty end),
        (if $overlap[$r.id] != null then reason("overlap_candidate"; {with: ($overlap[$r.id] | unique), provider: $provider}) else empty end)
      ]
    } ]
}'

# wv_queue_facts_json <session-id> [observations-json] [repository-json]: the
# facts document for every open node. The session id is what claim facts are
# judged against; the observations default to the actor alone, so every
# observed fact is unknown. The repository configuration (from
# wv_work_order_repository_json, default {}) names the holders of each approval
# role, so with none every declared approval is required of every actor.
wv_queue_facts_json() {
    local session="$1" obs="${2:-}" repo="${3:-}" rows risk_levels states
    [ -n "$obs" ] || obs=$(jq -nc --arg s "$session" '{actor: {id: $s, session: $s}}')
    [ -n "$repo" ] || repo='{}'
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$obs" || { echo "wv_queue_facts_json: observations are not a JSON object" >&2; return 1; }
    jq -e 'type == "object"' >/dev/null 2>&1 <<<"$repo" || { echo "wv_queue_facts_json: the repository configuration is not a JSON object" >&2; return 1; }
    # An environment observation names its provider and reports requirements
    # only in the contract's states. A malformed one is refused, never read as
    # no observation: that would turn a provider's absent into unknown.
    states=$(jq -c '.declared_hints.fields.environment.blocks.states' <<<"${WV_WORK_ORDER_POLICY_JSON:-null}") || return 1
    jq -e --arg st "$states" '($st | fromjson) as $s
           | (has("environment") | not)
             or (.environment | type == "object" and (.provider | type == "string" and length > 0)
                 and (.requirements | type == "object" and all(.[]; . as $v | $s | index($v) != null)))' \
        >/dev/null 2>&1 <<<"$obs" || {
        echo "wv_queue_facts_json: the environment observation must be {provider, requirements} with each requirement one of $states" >&2; return 1; }
    rows=$(db_query_json "$(wv_queue_raw_sql "$(sql_escape "$session")")") || return 1
    [ -n "$rows" ] || rows='[]'
    # The registry's risk_level enum (contracts/node-field-registry-v1.json),
    # as wv-validate.sh carries it.
    risk_levels=$(printf '%s\n' ${VALID_RISK_LEVELS:-none low medium high} | jq -R . | jq -sc .)
    # The observations grow with the repository (commit trailers, files), so
    # they travel through a file, never argv (MAX_ARG_STRLEN; wv-200d36).
    # The declared hints are judged by the contract (work-order policy) and the
    # one judge the write path uses (WV_DECLARED_HINTS_JQ, wv-validate.sh).
    if [ -z "${WV_WORK_ORDER_POLICY_JSON:-}" ] || [ -z "${WV_DECLARED_HINTS_JQ:-}" ]; then
        echo "wv_queue_facts_json: the work-order policy and wv-validate.sh must be loaded to judge declared hints" >&2
        return 1
    fi
    printf '%s' "$rows" | jq -M -c --slurpfile obs_in <(printf '%s' "$obs") --argjson registry_risk "$risk_levels" \
        --slurpfile repo_in <(printf '%s' "$repo") \
        --argjson threshold "$WV_QUEUE_CRITERIA_THRESHOLD" --argjson rootmax "$WV_QUEUE_PRIORITY_ROOT_MAX" \
        --argjson policy "$WV_WORK_ORDER_POLICY_JSON" \
        "$WV_DECLARED_HINTS_JQ \$obs_in[0] as \$obs | \$repo_in[0] as \$repo | $WV_QUEUE_FACTS_JQ"
}

# wv_queue_observations_json: the observations this checkout can prove. Actor
# ids come from identity resolution (AGENT-IDENTITY-CONTRACT); commit trailers
# from every commit body's Weave-ID lines (a commit may carry several, so the
# %(trailers) format is not used); overlap pairs from the one IDF scorer,
# wv-overlap.py (wv-46f300), which names itself as their provider. No provider
# maps a live process to an identity, and none is wired for test cost or
# evidence closures yet, so those keys are left out and read as unknown. A git
# or scorer failure is an error, never an empty observation.
wv_queue_observations_json() {
    local session coarse legacy trailers overlap
    session=$(resolve_agent_id) || return 1
    coarse=$(resolve_agent_coarse_id) || return 1
    legacy=$(resolve_agent_legacy_session_id 2>/dev/null) || legacy=""
    local bodies=""
    # A repository with no commit has no trailers to read; any other git
    # failure leaves them unread and is an error.
    if git rev-parse --verify -q HEAD >/dev/null 2>&1; then
        bodies=$(git log --format='%B' 2>/dev/null) || {
            echo "wv_queue_observations_json: git log failed; commit trailers unread" >&2; return 1; }
    fi
    # No Weave-ID line is an empty count, not a failure (grep exits 1 on no match).
    trailers=$(printf '%s\n' "$bodies" | { grep -iE '^Weave-ID:' || true; } |
        { grep -oE 'wv-[0-9a-f]{4,6}' || true; } | sort | uniq -c |
        jq -Rn '[inputs | capture("^\\s*(?<n>[0-9]+) (?<id>wv-[0-9a-f]+)$") | {(.id): (.n | tonumber)}] | add // {}') || return 1
    overlap=$(python3 -I "$(dirname "${BASH_SOURCE[0]}")/wv-overlap.py" pairs "$WV_DB") || {
        echo "wv_queue_observations_json: the overlap scorer failed; overlap pairs unread" >&2; return 1; }
    jq -M -nc --arg s "$session" --arg c "$coarse" --arg l "$legacy" --slurpfile t <(printf '%s' "$trailers") \
        --slurpfile o <(printf '%s' "$overlap") \
        '{actor: {id: $c, session: $s, legacy: (if $l == "" then null else $l end)}, commit_trailers: $t[0],
          overlap_pairs: $o[0]}'
}

# ---------------------------------------------------------------------------
# Queue classification (wv-eae56f, queue step S2a of the work-order proposal
# wv-c918c4).
#
# wv_queue_classify_json reads one facts document (weave.queue-facts.v1) on
# stdin and gives every node in it three separate axes: a disposition, a work
# class and a leverage (schema weave.queue-classification.v1,
# contracts/queue-classification-v1.schema.json). It orders nothing (S2b) and
# has no CLI surface (S2c). It reads only the document, so it cannot change
# the graph.
#
# The precedence, the vocabularies and the classification codes are not
# written here: they are read from the work-order policy contract
# (contracts/work-order-policy.json, wv-56cb66) through its generated
# projection, scripts/lib/wv-work-order-policy.sh. The first precedence rule
# whose code the facts carry decides the disposition (structural checks, then
# eligibility and claims, then role); a node no rule holds for is runnable. A
# rule decides only through a reason of the confidence the contract names
# (decides_with_confidence, high), and never through an advisory code, so no
# heuristic can outrank a formal blocker, a deferral, a container or a claim.
# Work class comes from explicit metadata (facts.declared) or the node kind
# only, else unknown. Leverage comes from edge facts only. Node text reaches
# none of the three.
#
# Every facts reason is kept and gains applies_to, the axes and order fields it
# supplies. A reason that decides the disposition, or supplies another axis
# without being a disposition rule, is listed under reasons; a disposition
# rule outranked by an earlier one, and every advisory code, is a caveat (the
# corpus labels, owner-reviewed 2026-11-26). An axis value no facts code
# supplies carries a classification code naming the fact it was read from.
WV_QUEUE_CLASSIFY_JQ='
def work_classes: $policy.work_classes;
def rules: [ $policy.precedence[] | . as $x | select(($policy.advisory_codes | index($x.code)) == null) ];
def companions: $policy.companions;
def rule_codes: [$policy.precedence[].code] + [companions[][]];
def own($code; $to; $ev): {code: $code, confidence: $policy.classification_codes[$code].confidence,
  source: $policy.classification_codes[$code].source, applies_to: $to, evidence: $ev};
if .schema != "weave.queue-facts.v1" then error("input is not a weave.queue-facts.v1 document") else . end
| {
  schema: "weave.queue-classification.v1",
  actor: .actor,
  items: [ .nodes[] | . as $n | $n.facts as $f
    | [$n.reasons[].code] as $codes
    | ([ rules[] | . as $x
         | select(any($n.reasons[]; .code == $x.code and .confidence == $policy.decides_with_confidence)
                  and ($x.kind == null or $x.kind == $n.kind)) ][0]) as $rule
    | (if $rule == null then [] else [$rule.code] + (companions[$rule.code] // []) end) as $deciders
    | (if $rule == null then "runnable" else $rule.disposition end) as $disposition
    | (if $f.children.open > 0 then "container"
       elif ($f.impact.priority_roots | length) > 0 then "root"
       elif ($f.blocking.unblocks | length) > 0 then "unblocker"
       elif $f.relations.orphan then "orphan"
       else "leaf" end) as $leverage
    | $f.declared.work_class as $declared
    | (if $declared != null and (work_classes | index($declared)) != null then $declared
       elif $n.kind == "decision" then "decision"
       elif ($codes | index("all_children_done_parent_open")) != null then "closure"
       else "unknown" end) as $work_class
    | [ $n.reasons[] | . as $r
        | [ (if ($deciders | index($r.code)) != null then "disposition" else empty end),
            (if $r.code == "container_has_open_children" and $leverage == "container" then "leverage" else empty end),
            (if $r.code == "path_to_priority_root" and $leverage == "root" then "leverage" else empty end),
            (if $r.code == "directly_unblocks" and $leverage == "unblocker" then "leverage" else empty end),
            (if $r.code == "directly_unblocks" then "order.direct_unblocks" else empty end),
            (if $r.code == "all_children_done_parent_open" and $work_class == "closure" then "work_class" else empty end),
            (if $r.code == "source_in_evidence_closure" then "order.evidence_stage" else empty end) ] as $to
        | {reason: ($r + {applies_to: $to}),
           listed: (if ($to | index("disposition")) != null then "reasons"
                    elif (rule_codes | index($r.code)) != null then "caveats"
                    elif ($to | length) > 0 then "reasons"
                    else "caveats" end)} ] as $tagged
    | [ (if $rule == null then own("no_precedence_rule"; ["disposition"]; {exclusions: $n.exclusions}) else empty end),
        (if $declared != null and $work_class == $declared then own("declared_work_class"; ["work_class"]; {declared: $declared})
         elif $work_class == "decision" then own("kind_decision"; ["work_class"]; {kind: $n.kind})
         elif $work_class == "unknown" then own("work_class_unknown"; ["work_class"]; {kind: $n.kind, declared: $declared})
         else empty end),
        (if $leverage == "orphan" then own("no_semantic_edge"; ["leverage"]; {edges: $f.relations.edges})
         elif $leverage == "leaf" then own("no_open_children_or_unblocks"; ["leverage"];
           {children_open: $f.children.open, unblocks: $f.blocking.unblocks, priority_roots: $f.impact.priority_roots})
         else empty end) ] as $own
    | {node_id: $n.id, disposition: $disposition, work_class: $work_class, leverage: $leverage,
       reasons: ([ $tagged[] | select(.listed == "reasons") | .reason ] + $own),
       caveats: [ $tagged[] | select(.listed == "caveats") | .reason ]} ]
}'

# _wv_work_order_policy: the policy contract's canonical JSON, from the
# generated projection; refused when the projection was not sourced.
_wv_work_order_policy() {
    if [ -z "${WV_WORK_ORDER_POLICY_JSON:-}" ] || [ -z "${WV_WORK_ORDER_POLICY_IDENTITY:-}" ]; then
        echo "work-order policy: scripts/lib/wv-work-order-policy.sh is not loaded" >&2
        return 1
    fi
    printf '%s' "$WV_WORK_ORDER_POLICY_JSON"
}

# wv_queue_classify_json: the classification of the facts document on stdin
# (weave.queue-facts.v1, as wv_queue_facts_json emits it). A document of any
# other schema is refused.
wv_queue_classify_json() {
    local policy
    policy=$(_wv_work_order_policy) || return 1
    jq -M -c --argjson policy "$policy" "$WV_QUEUE_CLASSIFY_JQ" || {
        echo "wv_queue_classify_json: the facts document could not be classified" >&2; return 1; }
}

# ---------------------------------------------------------------------------
# Queue order and identity (wv-56cb66, queue step S2b of the work-order
# proposal wv-c918c4).
#
# wv_queue_order_json orders a classification: runnable items by the fields
# the policy contract lists under order.fields, each kept apart in the item's
# order object, compared lexicographically in the declared direction, with no
# composite score; every other disposition follows in the contract's
# disposition order, each by node id. A nontrivial order field gains a reason
# naming its authority: the priority always (explicit, or the default band 2
# for an unset or unreadable value), and the fact behind a decision
# prerequisite, a downstream root, an evidence stage or a session affinity.
#
# wv_work_queue_json composes facts, classification and order into one
# weave.work-queue.v1 document (contracts/work-queue-v1.schema.json) whose
# queue_identity binds the graph (wv_graph_identity), the policy
# (WV_WORK_ORDER_POLICY_IDENTITY) and the options (actor, observations,
# repository configuration). Generated time is in none of them, so the same
# inputs give the same identity on any host or harness, and any change to the
# graph makes a saved identity stale. Everything here only reads.
WV_QUEUE_ORDER_JQ='
def own($code; $to; $ev): {code: $code, confidence: $policy.classification_codes[$code].confidence,
  source: $policy.classification_codes[$code].source, applies_to: $to, evidence: $ev};
def addto($code; $field): map(if .code == $code then .applies_to += [$field] else . end);
def keyof($ord): [ $policy.order.fields[] | . as $fd | ($ord[$fd.field] // $fd.default) as $v
  | (if $fd.ranks != null then $fd.ranks[$v] else $v end) as $r
  | if $fd.direction != "desc" then $r
    elif ($r | type) == "number" then 0 - $r
    elif ($r | type) == "string" then ($r | explode | map(0 - .)) + [1]
    else error("order field \($fd.field) cannot be ordered descending") end ];
($facts[0].nodes | map({key: .id, value: .}) | from_entries) as $byid
| ($obs[0] // {}) as $o
| ($o | has("session_files")) as $aff_known
| ($o.session_files // []) as $sess
| ($policy.dispositions) as $disp
| [ .items[] | . as $it
    | if $it.disposition != "runnable" then $it + {order: null}
      else $byid[$it.node_id] as $n | $n.facts as $f | $f.impact.priority as $p
        | (if $it.work_class == "evidence" then "recapture"
           elif ($f.evidence.closures | length) > 0 then "source_edit" else "none" end) as $stage
        | (if $aff_known then (if any($f.evidence.files[]; ($sess | index(.)) != null) then 1 else 0 end) else null end) as $aff
        | {explicit_priority: ($p // 2), stream_rank: 0,
           prerequisite_rank: (if $it.work_class == "decision" then 0 else 1 end),
           direct_unblocks: ($f.blocking.unblocks | length),
           downstream_criticality: ($f.impact.priority_roots | length),
           evidence_stage: $stage, session_file_affinity: $aff,
           created_at: ($n.created_at // ""), tie_break: $it.node_id} as $ord
        | def mark: (if $ord.prerequisite_rank == 0 then addto("declared_work_class"; "order.prerequisite_rank")
                       | addto("kind_decision"; "order.prerequisite_rank") else . end)
                    | (if $ord.downstream_criticality > 0 then addto("path_to_priority_root"; "order.downstream_criticality") else . end)
                    | (if $stage == "recapture" then addto("declared_work_class"; "order.evidence_stage") else . end);
          $it + {order: $ord,
                 reasons: (($it.reasons | mark)
                   + [ (if $p != null then own("explicit_priority"; ["order.explicit_priority"]; {priority: $p})
                        else own("priority_default_band"; ["order.explicit_priority"]; {priority: null, band: 2}) end),
                       (if $aff == 1 then own("observed_session_affinity"; ["order.session_file_affinity"]; {files: $f.evidence.files}) else empty end) ]),
                 caveats: ($it.caveats | mark)}
      end
    | . + {probes: ([ (.reasons[], .caveats[]) | .evidence.probe? | strings ] | unique)} ] as $all
| ($sel[0] // {}) as $s
| ($s.subtree_ids // null) as $sub
| (if $sub == null then $all else ($sub | map({key: ., value: true}) | from_entries) as $in
     | [ $all[] | select($in[.node_id] == true) ] end) as $scoped
| ($s.stream // null) as $stream
| (if $stream == null then $scoped
   else [ $scoped[] | select($byid[.node_id].facts.declared.work_stream == $stream) ] end) as $items
| {
  schema: "weave.work-queue.v1",
  queue_identity: $identity,
  actor: (.actor + {liveness_scope: "local"}),
  policy: {schema: $policy.schema, contract_version: $policy.contract_version},
  repository: $repo[0],
  selection: {subtree: ($s.subtree // null), stream: $stream,
              open_nodes: ($all | length), selected: ($items | length),
              stream_undeclared: (if $stream == null then null
                else [ $scoped[] | select($byid[.node_id].facts.declared.work_stream == null) ] | length end)},
  bounds: ($policy.output.bounds + ($repo[0].display_bounds // {})),
  summary: (reduce $disp[] as $d ({}; .[$d] = ([ $items[] | select(.disposition == $d) ] | length))),
  items: (([ $items[] | select(.disposition == "runnable") ] | sort_by(keyof(.order)))
       + ([ $items[] | select(.disposition != "runnable") ] | sort_by(. as $x | [($disp | index($x.disposition)), $x.node_id])))
}'

# wv_work_order_repository_json [file]: the repository configuration of the
# queue (default .weave/work-order.json under the policy contract), or {} when
# the file is absent. Only the keys the contract lists under
# repository.overridable are admitted, so a repository can choose its stream
# order and display bounds and cannot redefine a disposition, a precedence rule
# or a code's confidence: any other key is refused, never ignored.
wv_work_order_repository_json() {
    local file="${1:-}" policy allowed bad stream_pattern roles
    policy=$(_wv_work_order_policy) || return 1
    [ -n "$file" ] && [ -f "$file" ] || { printf '{}'; return 0; }
    jq -e 'type == "object"' "$file" >/dev/null 2>&1 || {
        echo "work-order configuration $file: not one JSON object" >&2; return 1; }
    allowed=$(jq -c '.repository.overridable' <<<"$policy")
    bad=$(jq -r --argjson a "$allowed" 'keys - $a | join(", ")' "$file") || return 1
    if [ -n "$bad" ]; then
        echo "work-order configuration $file: $bad cannot be set by a repository (allowed: $(jq -r 'join(", ")' <<<"$allowed"))" >&2
        return 1
    fi
    # A stream name has one shape: the work_stream hint's in the policy contract
    # (declared_hints), so every name stream_order ranks is one a node can declare.
    stream_pattern=$(jq -r '.declared_hints.fields.work_stream.pattern' <<<"$policy") || return 1
    jq -e --arg pat "$stream_pattern" '(.stream_order // [] | type == "array" and all(.[]; type == "string" and test($pat)))
           and (.display_bounds // {} | type == "object" and (keys - ["runnable", "other"] | length == 0)
                and all(.[]; type == "number" and . >= 1 and . == floor))' "$file" >/dev/null 2>&1 || {
        echo "work-order configuration $file: stream_order must be a list of stream names matching $stream_pattern (the work_stream hint) and display_bounds integers >= 1 for runnable and other" >&2
        return 1; }
    # Approvers name, per approval role the contract declares, the exact actor
    # ids that hold it (S3b, wv-df53b7). No pattern and no harness rule: an
    # actor holds a role only when its id is listed.
    roles=$(jq -c '.declared_hints.fields.approval.values' <<<"$policy") || return 1
    jq -e --arg roles "$roles" '($roles | fromjson) as $r
           | (.approvers // {} | type == "object" and (keys - $r | length == 0)
              and all(.[]; type == "array" and length >= 1 and (unique | length) == length
                           and all(.[]; type == "string" and test("^\\S+$"))))' "$file" >/dev/null 2>&1 || {
        echo "work-order configuration $file: approvers must map each approval role ($(jq -r 'join(", ")' <<<"$roles")) to a list of distinct actor ids" >&2
        return 1; }
    jq -M -cS . "$file"
}

# _wv_sha256 <text>: "sha256:<hex>" of the text.
_wv_sha256() {
    local out
    out=$(printf '%s' "$1" | sha256sum) || return 1
    printf 'sha256:%s' "${out%% *}"
}

# wv_queue_order_json <facts-file> <observations-json> <repository-json> <identity-json> [selection-json]:
# the ordered weave.work-queue.v1 document for the classification on stdin.
# The selection ({subtree, subtree_ids, stream}, from wv_queue_selection_json)
# keeps a subset of the ordered items; it never reorders or reclassifies one,
# so a selected item reads exactly as it does in the whole queue.
wv_queue_order_json() {
    local facts="$1" obs="${2:-}" repo="${3:-}" identity="${4:-null}" sel="${5:-}" policy
    [ -n "$obs" ] || obs='{}'
    [ -n "$repo" ] || repo='{}'
    [ -n "$sel" ] || sel='{}'
    policy=$(_wv_work_order_policy) || return 1
    jq -M -c --argjson policy "$policy" --slurpfile facts "$facts" \
        --slurpfile obs <(printf '%s' "$obs") --slurpfile repo <(printf '%s' "$repo") \
        --slurpfile sel <(printf '%s' "$sel") \
        --argjson identity "$identity" "$WV_QUEUE_ORDER_JQ" || {
        echo "wv_queue_order_json: the classification could not be ordered" >&2; return 1; }
}

# wv_subtree_cte <node-id>: the recursive CTE "_subtree(id)" of a node and
# every node that implements it, transitively (implements edges walked
# downward). The one definition wv ready --subtree and the queue selection
# read. The caller escapes nothing: the id is escaped here.
wv_subtree_cte() {
    local id
    id=$(sql_escape "$1")
    printf "WITH RECURSIVE _subtree(id) AS (
            SELECT '%s'
            UNION
            SELECT e.source FROM edges e
            JOIN _subtree s ON e.target = s.id
            WHERE e.type = 'implements'
        )" "$id"
}

# wv_queue_selection_json [subtree-id] [stream]: the selection a queue keeps,
# as {subtree, subtree_ids, stream}. An unknown subtree node is refused and a
# failed read is an error: neither may become an empty selection, which would
# read as a subtree with no work in it.
wv_queue_selection_json() {
    local subtree="${1:-}" stream="${2:-}" n ids='null'
    if [ -n "$subtree" ]; then
        n=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$(sql_escape "$subtree")';") || {
            echo "wv queue: the graph could not be read; subtree $subtree unresolved" >&2; return 1; }
        [ "$n" = "1" ] || { echo "wv queue: node $subtree not found" >&2; return 2; }
        ids=$(db_query_json "$(wv_subtree_cte "$subtree") SELECT id FROM _subtree ORDER BY id;") || {
            echo "wv queue: the graph could not be read; subtree $subtree unresolved" >&2; return 1; }
        ids=$(jq -c '[.[].id]' <<<"${ids:-[]}") || return 1
    fi
    jq -M -cS -n --arg t "$subtree" --arg s "$stream" --slurpfile ids_in <(printf '%s' "$ids") \
        '{subtree: (if $t == "" then null else $t end), subtree_ids: $ids_in[0],
          stream: (if $s == "" then null else $s end)}'
}

# wv_work_queue_json <session-id> [observations-json] [repository-config-file] [selection-json] [facts-out]:
# the work-order queue of the graph at WV_DB for this session. The options
# identity is sha256 of {actor, observations, repository, selection} with
# sorted keys and no whitespace; the queue identity is sha256 of the policy,
# graph and options identities, one per line. With facts-out, the facts
# document the queue was computed from is written there too, so one snapshot
# serves both the queue and an explanation of it.
wv_work_queue_json() {
    local session="$1" obs="${2:-}" config="${3:-}" sel="${4:-}" facts_out="${5:-}" tmp facts repo graph options opt_id queue_id rc=0
    [ -n "$obs" ] || obs=$(jq -nc --arg s "$session" '{actor: {id: $s, session: $s}}')
    [ -n "$sel" ] || sel='{"stream":null,"subtree":null,"subtree_ids":null}'
    repo=$(wv_work_order_repository_json "$config") || return 1
    graph=$(wv_graph_identity "$WV_DB") || return 1
    tmp=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || return 1
    if ! wv_queue_facts_json "$session" "$obs" "$repo" > "$tmp"; then rm -f "$tmp"; return 1; fi
    if [ -n "$facts_out" ] && ! cp "$tmp" "$facts_out"; then rm -f "$tmp"; return 1; fi
    facts=$(jq -c '.actor' "$tmp") || { rm -f "$tmp"; return 1; }
    # The selection's identity is its subtree root and stream, not the id list
    # the root expands to: that list is a function of the graph, which the
    # graph identity already binds.
    options=$(jq -M -cS -n --argjson a "$facts" --slurpfile o <(printf '%s' "$obs") --slurpfile r <(printf '%s' "$repo") \
        --slurpfile s <(printf '%s' "$sel") \
        '{actor: $a, observations: $o[0], repository: $r[0], selection: ($s[0] | {subtree, stream})}') || { rm -f "$tmp"; return 1; }
    opt_id=$(_wv_sha256 "$options") || { rm -f "$tmp"; return 1; }
    queue_id=$(_wv_sha256 "sha256:$WV_WORK_ORDER_POLICY_IDENTITY"$'\n'"$graph"$'\n'"$opt_id"$'\n') || { rm -f "$tmp"; return 1; }
    local cls ids
    ids=$(jq -nc --arg p "sha256:$WV_WORK_ORDER_POLICY_IDENTITY" --arg g "$graph" --arg o "$opt_id" --arg q "$queue_id" \
        '{policy_identity: $p, graph_identity: $g, options_identity: $o, identity_sha256: $q}') || rc=1
    if [ "$rc" = 0 ] && cls=$(wv_queue_classify_json < "$tmp"); then
        printf '%s' "$cls" | wv_queue_order_json "$tmp" "$obs" "$repo" "$ids" "$sel" || rc=1
    else
        rc=1
    fi
    rm -f "$tmp"
    return "$rc"
}
