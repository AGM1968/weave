#!/bin/bash
# wv-cmd-queue.sh -- the work-order queue read command
#
# Commands: queue
# Sourced by: wv entry point (after lib modules)
# Dependencies: wv-ready-facts.sh (facts, classification, order, selection),
#               wv-work-order-policy.sh, wv-graph-diff.sh, wv-validate.sh
#
# wv queue is an observation: it reads the graph, the commits and the
# repository configuration, and writes nothing. Its order is advisory; wv ready
# keeps the exact eligibility set, and no gate or hook reads the queue.
#
# The text view renders the weave.work-queue.v1 document --json-v2 prints. It
# never recomputes a disposition, a class or an order, so every harness that
# renders the JSON shows the same queue (cross-harness contract).
#
# Options come in two kinds:
#   selection  --subtree, --stream, --actor: which open nodes the queue holds
#              and whose claims it judges; bound into the options identity and
#              applied to the JSON and the text alike;
#   display    --include, --all: which buckets and how many rows the text view
#              shows; the JSON always carries every selected item, so these
#              are refused with --json-v2 rather than ignored.

# The dispositions the text view shows unless --include or --all names more.
WV_QUEUE_DEFAULT_SHOWN="runnable coordinate reconcile"

cmd_queue() {
    local format="text" explain="" subtree="" stream="" actor="" include="" show_all=false
    while [ $# -gt 0 ]; do
        # An option given an empty value is a mistake, never "no filter".
        case "$1" in
            --explain=|--subtree=|--stream=|--actor=|--include=)
                echo "wv queue: ${1%=} needs a value" >&2; return 1 ;;
        esac
        case "$1" in
            --json-v2)     format="json-v2" ;;
            --explain=*)   explain="${1#--explain=}" ;;
            --subtree=*)   subtree="${1#--subtree=}" ;;
            --stream=*)    stream="${1#--stream=}" ;;
            --actor=*)     actor="${1#--actor=}" ;;
            --include=*)   include="${1#--include=}" ;;
            --all)         show_all=true ;;
            -h|--help)     cmd_help queue; return 0 ;;
            *)             _wv_reject_arg queue "$1"; return 1 ;;
        esac
        shift
    done
    if [ "$format" = "json-v2" ] && { [ -n "$include" ] || [ "$show_all" = true ]; }; then
        echo "wv queue: --include and --all shape the text view; --json-v2 always carries every selected item" >&2
        return 1
    fi
    if [ "$format" = "json-v2" ] && [ -n "$explain" ]; then
        echo "wv queue: --explain is a text view; --json-v2 carries every item's reasons, and the facts are in the same snapshot" >&2
        return 1
    fi

    local policy disps shown d
    policy=$(_wv_work_order_policy) || return 1
    disps=$(jq -r '.dispositions | join(" ")' <<<"$policy") || return 1
    shown="$WV_QUEUE_DEFAULT_SHOWN"
    if [ -n "$include" ]; then
        local IFS_save="$IFS" name
        IFS=','
        for name in $include; do
            case " $disps " in
                *" $name "*) shown="$shown $name" ;;
                *) IFS="$IFS_save"
                   echo "wv queue: unknown disposition '$name' in --include (one of: ${disps// /, })" >&2
                   return 1 ;;
            esac
        done
        IFS="$IFS_save"
    fi
    [ "$show_all" = true ] && shown="$disps"

    local session obs sel doc facts_file rc
    if [ -n "$actor" ]; then
        session="$actor"
    else
        session=$(resolve_agent_id) || return 1
    fi
    obs=$(wv_queue_observations_json) || return 1
    # An explicit actor is judged as itself: this checkout's own identity and
    # its earlier sessions are not that actor's.
    if [ -n "$actor" ]; then
        obs=$(jq -M -c --arg a "$actor" '.actor = {id: $a, session: $a}' <<<"$obs") || return 1
    fi
    sel=$(wv_queue_selection_json "$subtree" "$stream"); rc=$?
    [ "$rc" = 0 ] || return "$rc"
    local config=""
    [ -n "${WEAVE_DIR:-}" ] && [ -f "$WEAVE_DIR/work-order.json" ] && config="$WEAVE_DIR/work-order.json"
    facts_file=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || return 1
    doc=$(wv_work_queue_json "$session" "$obs" "$config" "$sel" "$facts_file") || { rm -f "$facts_file"; return 1; }

    if [ "$format" = "json-v2" ]; then
        rm -f "$facts_file"
        printf '%s\n' "$doc"
        return 0
    fi
    if [ -n "$explain" ]; then
        _wv_queue_explain "$doc" "$facts_file" "$explain"; rc=$?
        rm -f "$facts_file"
        return "$rc"
    fi
    rm -f "$facts_file"
    _wv_queue_render "$doc" "$shown" "$show_all"
}

# _wv_queue_texts <doc>: {id: first line of text} for the doc's items, read in
# one query. A failed read is an error: a row without its text would still
# render, and the reader could not tell a lost read from an empty node.
_wv_queue_texts() {
    local rows
    rows=$(db_query_json "SELECT id, text FROM nodes WHERE status != 'done';") || {
        echo "wv queue: node text could not be read" >&2; return 1; }
    jq -M -c '[.[] | {key: .id, value: ((.text // "") | split("\n")[0])}] | from_entries' <<<"${rows:-[]}"
}

# _wv_queue_render <doc> <shown dispositions> <all>: the bounded text view.
# Every bucket prints its exact total, and a bucket the view hides or
# truncates prints the command that shows the rest.
_wv_queue_render() {
    local doc="$1" shown="$2" all="$3" texts
    texts=$(_wv_queue_texts) || return 1
    # The texts grow with the graph, so they travel through a file, never argv
    # (MAX_ARG_STRLEN; wv-200d36).
    jq -M -r --slurpfile texts_in <(printf '%s' "$texts") --arg shown "$shown" --arg all_in "$all" '
      $texts_in[0] as $texts | ($all_in == "true") as $all
      | def titled: (.[0:1] | ascii_upcase) + .[1:];
      def cut($n): if length > $n then .[0:($n - 1)] + "~" else . end;
      def pad($n): . + (" " * ([$n - length, 0] | max));
      def decider: [ .reasons[] | select(.applies_to | index("disposition")) | .code ][0] // "-";
      ($shown | split(" ")) as $show
      | .selection as $s
      | .queue_identity.identity_sha256 as $qid
      | (["runnable", "coordinate", "reconcile", "blocked", "container", "deferred"]) as $pref
      | ($pref + ([.summary | keys[]] - $pref)) as $buckets
      | "Queue: advisory order over open work (wv ready lists eligibility). Identity \($qid[0:19])",
        (if $s.subtree != null then "Subtree: \($s.subtree)" else empty end),
        (if $s.stream != null then
           "Stream: \($s.stream), \($s.selected) selected; \($s.stream_undeclared) open node(s) declare no work_stream and are not shown"
         else empty end),
        ( $buckets[] as $d
          | (.summary[$d] // 0) as $total
          | (if $d == "runnable" then .bounds.runnable else .bounds.other end) as $bound
          | [ .items[] | select(.disposition == $d) ] as $rows
          | if ($show | index($d)) == null then
              "\($d | titled) \($total): wv queue --include=\($d)"
            else
              "",
              "\($d | titled) \($total)",
              ( ($rows | if $all then . else .[0:$bound] end) | to_entries[]
                | .key as $i | .value as $it
                | "  " + (if $d == "runnable" then "\($i + 1)" else "-" end | pad(3))
                  + " " + ($it.node_id | pad(10))
                  + " " + ($it.work_class | pad(15))
                  + " " + (if $d == "runnable" then $it.leverage else ($it | decider) end | pad(30))
                  + " " + (($texts[$it.node_id] // "") | cut(60)) ),
              (if ($all | not) and $total > $bound then "  \($total - $bound) more: wv queue --all" else empty end)
            end ),
        "",
        "Explain one: wv queue --explain=<id>   Machine-readable: wv queue --json-v2"
    ' <<<"$doc"
}

# _wv_queue_explain <doc> <facts-file> <id>: every fact and every derivation
# behind one node's place in the queue, from the snapshot the queue was
# computed from.
_wv_queue_explain() {
    local doc="$1" facts="$2" id="$3" n
    n=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$(sql_escape "$id")';") || {
        echo "wv queue: the graph could not be read; $id unresolved" >&2; return 1; }
    [ "$n" = "1" ] || { echo "wv queue: node $id not found" >&2; return 2; }
    local fact
    fact=$(jq -M -c --arg id "$id" '[.nodes[] | select(.id == $id)][0] // empty' "$facts") || return 1
    if [ -z "$fact" ]; then
        echo "wv queue: $id is not open work; the queue holds open nodes only (wv show $id)" >&2
        return 1
    fi
    jq -M -r --arg id "$id" --slurpfile f_in <(printf '%s' "$fact") '
      $f_in[0] as $f
      | def ev: if . == null or . == {} then "" else " " + (tojson) end;
      # A facts diagnostic names no field it applies to; a queue reason does.
      def line: "  \(.code) [\(.confidence), \(.source)]"
        + (if (.applies_to // []) == [] then "" else " -> " + (.applies_to | join(", ")) end)
        + (.evidence | ev);
      ([ .items[] | select(.node_id == $id) ][0]) as $it
      | ([ .items[] | select(.disposition == "runnable") | .node_id ] | index($id)) as $rank
      | "\($id)  kind=\($f.kind)  status=\($f.status)  created=\($f.created_at)",
        "",
        "Facts",
        "  ready: \($f.ready)  exclusions: \($f.exclusions | tojson)",
        ( $f.facts | to_entries[] | "  \(.key): \(.value | tojson)" ),
        ( if ($f.reasons | length) > 0 then "", "Diagnostics", ($f.reasons[] | line) else empty end ),
        "",
        ( if $it == null then
            "Not in this selection (wv queue --explain=\($id) without --subtree or --stream)"
          else
            "Queue",
            "  disposition: \($it.disposition)  work_class: \($it.work_class)  leverage: \($it.leverage)",
            ( if $rank != null then "  runnable rank: \($rank + 1) of \(.summary.runnable)" else empty end ),
            ( if $it.order != null then ($it.order | to_entries[] | "  order.\(.key): \(.value | tojson)") else empty end ),
            "",
            "Derivations",
            ( $it.reasons[] | line ),
            ( if ($it.caveats | length) > 0 then "", "Caveats", ($it.caveats[] | line) else empty end ),
            ( if ($it.probes | length) > 0 then "", "Probes", ($it.probes[] | "  \(.)") else empty end )
          end )
    ' <<<"$doc"
}
