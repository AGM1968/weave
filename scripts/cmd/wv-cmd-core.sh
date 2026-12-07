#!/bin/bash
# wv-cmd-core.sh — Core workflow commands
#
# Commands: init, add, done, ready, list, show, status, update
# Sourced by: wv entry point (after lib modules)
# Dependencies: wv-config.sh, wv-db.sh, wv-validate.sh, wv-cache.sh

# ═══════════════════════════════════════════════════════════════════════════
# cmd_init — Initialize Weave directory
# ═══════════════════════════════════════════════════════════════════════════

# _init_database — create the database and its change tracking, or say why not.
# init reported '✓ Initialized' after sqlite could not open the file (wv-b98794).
_init_database() {
    if db_init && wv_delta_init "$WV_DB"; then
        local owner
        owner=$(_init_zone_owner)
        [ -z "$owner" ] || db_stamp_repo_owner "$owner"
        return 0
    fi
    echo -e "${RED}Error: could not initialise the Weave database at $WV_DB${NC}" >&2
    return 1
}

# _init_zone_owner — the repository a zone fresh from wv init belongs to
# (wv-29e416), printed only when init can name it without guessing: the
# working directory's git toplevel, unless WV_PROJECT_DIR names somewhere
# else. Otherwise nothing, and the zone stays unstamped until the first later
# command's db_ensure stamps the repository that actually uses it. An
# unstamped zone reads as an orphan to wv hotzone gc and is not judged by the
# gate's live-zone leak guard, but a wrong stamp is worse: the owner check
# (wv-5e804e) refuses every later call from the real owner. That is why the
# first attempt, 0bbc6c7e6, was backed out (wv-db641c): it stamped REPO_ROOT,
# which outside a repository is the bare working directory, and the MCP suite
# inits from a scratch directory and uses the zone from elsewhere. Callers
# disagree in both directions when WV_PROJECT_DIR differs from the toplevel:
# test-core inits from one repository and uses the zone from WV_PROJECT_DIR,
# test-commit-refs and test-data set WV_PROJECT_DIR to a parent and use the
# zone from the toplevel. Neither can be preferred, so neither is stamped.
_init_zone_owner() {
    local top
    top=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
    top=$(canonicalize_runtime_path "$top")
    case "$top" in "" | "$HOME" | /root) return 0 ;; esac
    if [ -n "${WV_PROJECT_DIR:-}" ] &&
        [ "$(canonicalize_runtime_path "$WV_PROJECT_DIR")" != "$top" ]; then
        return 0
    fi
    printf '%s\n' "$top"
}

cmd_init() {
    local force=false
    while [ $# -gt 0 ]; do
        case "$1" in
            --force) force=true ;;
        esac
        shift
    done

    local repo_root
    repo_root=$(dirname "$WEAVE_DIR")
    if [ -L "$WEAVE_DIR" ]; then
        wv_policy_verdict init_refuses_symlinked_weave_dir deny yes "" \
            "initialising through a symlink writes graph state outside the repository"
        echo "wv: refusing symlinked Weave directory: $WEAVE_DIR" >&2
        return 1
    fi
    wv_policy_verdict init_refuses_symlinked_weave_dir allow no "" "the Weave directory is not a symlink"
    wv_repository_require_owned "$repo_root" "wv init" || return 1

    # Force reset: wipe everything and start fresh
    if [ "$force" = true ]; then
        local count=0
        if [ -f "$WV_DB" ]; then
            count=$(sqlite3 -cmd ".timeout 5000" "$WV_DB" "SELECT COUNT(*) FROM nodes;" 2>/dev/null || echo "0")
        fi
        if [ "$count" -gt 0 ]; then
            wv_policy_verdict init_preserves_existing_graph allow yes --force \
                "reinitialised over a graph holding nodes"
            echo -e "${YELLOW}Destroying existing graph ($count nodes)...${NC}" >&2
        else
            wv_policy_verdict init_preserves_existing_graph allow no "" "no graph with nodes to destroy"
        fi
        # Remove hot zone DB. The replacement may reuse the inode, so the
        # db_ensure memo is cleared rather than trusted to notice. The WAL and
        # shared-memory files go with it: a WAL left behind is replayed over
        # the fresh database the next connection opens (wv-f241fa).
        rm -f "$WV_DB" "$WV_DB-wal" "$WV_DB-shm" 2>/dev/null || true
        _WV_DB_READY=""
        # Remove .weave/ state files (preserve archive/)
        rm -f "$WEAVE_DIR/state.sql" 2>/dev/null || true
        rm -f "$WEAVE_DIR/nodes.jsonl" 2>/dev/null || true
        rm -f "$WEAVE_DIR/edges.jsonl" 2>/dev/null || true
        rm -f "$WEAVE_DIR/health.log" 2>/dev/null || true
        rm -rf "$WEAVE_DIR/cache" 2>/dev/null || true
        mkdir -p "$WEAVE_DIR"
        _init_database || return 1
        echo -e "${GREEN}✓ Initialized Weave at $WEAVE_DIR (clean slate)${NC}"
        echo "  Hot zone: $WV_HOT_ZONE"
        return
    fi

    # Reboot recovery: hot zone DB is gone but state.sql exists on disk
    if [ ! -f "$WV_DB" ] && [ -f "$WEAVE_DIR/state.sql" ]; then
        echo -e "${YELLOW}Hot zone database missing (likely reboot) — recovering from state.sql${NC}" >&2
        wv_policy_verdict init_preserves_existing_graph allow no "" "rehydrates the committed graph rather than replacing it"
        cmd_load
        local count
        count=$(sqlite3 -cmd ".timeout 5000" "$WV_DB" "SELECT COUNT(*) FROM nodes;" 2>/dev/null || echo "0")
        echo -e "${GREEN}✓ Recovered $count nodes at $WEAVE_DIR${NC}"
        echo "  Hot zone: $WV_HOT_ZONE"
        # Check for interrupted operations after reboot (ship_pending fallback)
        cmd_recover --auto 2>/dev/null || true
        return
    fi

    # Guard against reinitializing over existing data
    if [ -f "$WV_DB" ]; then
        local count
        # Unreadable is not empty (wv-4ccc98): a busy or damaged database
        # read as 0 nodes and was initialised over.
        if ! count=$(sqlite3 -cmd ".timeout 5000" "$WV_DB" "SELECT COUNT(*) FROM nodes;" 2>/dev/null) \
            || ! [[ "$count" =~ ^[0-9]+$ ]]; then
            if [ -s "$WV_DB" ]; then
                wv_policy_verdict init_preserves_existing_graph deny yes "" \
                    "the existing database could not be read, so it may hold a graph"
                echo -e "${RED}Error: cannot read the existing database $WV_DB to check it is empty.${NC}" >&2
                echo "Use 'wv load' to rebuild it from .weave/, or move it aside and retry; 'wv init --force' destroys it." >&2
                return 1
            fi
            count=0
        fi
        if [ "$count" -gt 0 ]; then
            wv_policy_verdict init_preserves_existing_graph deny yes "" \
                "initialising over a graph holding nodes destroys it"
            echo -e "${RED}Error: Database already exists with $count nodes.${NC}" >&2
            echo "Use 'wv init --force' to reinitialize (destroys existing data)." >&2
            echo "Use 'wv load' to reload from .weave/state.sql." >&2
            return 1
        fi
    fi
    wv_policy_verdict init_preserves_existing_graph allow no "" "no graph with nodes to overwrite"

    mkdir -p "$WEAVE_DIR"
    _init_database || return 1
    echo -e "${GREEN}✓ Initialized Weave at $WEAVE_DIR${NC}"
    echo "  Hot zone: $WV_HOT_ZONE"
}

# ═══════════════════════════════════════════════════════════════════════════
# _do_unblock_cascade — Unblock nodes whose blockers are all done
# Shared by cmd_done, cmd_add, cmd_update, cmd_quick, and wv plan.
# Args: $1 = node ID that was just set to done (optional — if empty, sweeps all)
# ═══════════════════════════════════════════════════════════════════════════

_do_unblock_cascade() {
    local id="${1:-}"
    if [ -n "$id" ]; then
        # Targeted: unblock nodes blocked only by this specific node
        db_query "
            UPDATE nodes SET status='todo', updated_at=CURRENT_TIMESTAMP
            WHERE status='blocked'
            AND id IN (
                SELECT target FROM edges WHERE source='$(sql_escape "$id")' AND type='blocks'
            )
            AND NOT EXISTS (
                SELECT 1 FROM edges e
                JOIN nodes blocker ON e.source = blocker.id
                WHERE e.target = nodes.id
                AND e.type = 'blocks'
                AND blocker.status != 'done'
            );
        "
    else
        # Sweep: unblock ALL blocked nodes whose blockers are all done
        # Used after bulk imports (wv plan) where multiple done nodes were created at once
        db_query "
            UPDATE nodes SET status='todo', updated_at=CURRENT_TIMESTAMP
            WHERE status='blocked'
            AND NOT EXISTS (
                SELECT 1 FROM edges e
                JOIN nodes blocker ON e.source = blocker.id
                WHERE e.target = nodes.id
                AND e.type = 'blocks'
                AND blocker.status != 'done'
            );
        "
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# _blocks_targets_of — Targets of the blocks edges leaving the given nodes
# Args: node IDs. Prints one target ID per line. Call it BEFORE the edges go:
# _recompute_blocked_targets needs these IDs and the edges no longer name them.
# ═══════════════════════════════════════════════════════════════════════════

_blocks_targets_of() {
    [ $# -gt 0 ] || return 0
    local in_list="" one
    for one in "$@"; do
        [ -n "$one" ] || continue
        in_list+="${in_list:+,}'$(sql_escape "$one")'"
    done
    [ -n "$in_list" ] || return 0
    db_query "SELECT DISTINCT target FROM edges WHERE type='blocks' AND source IN ($in_list);"
}

# ═══════════════════════════════════════════════════════════════════════════
# _recompute_blocked_targets — Unblock the given nodes once no open blocker is left
# The target-keyed counterpart of _do_unblock_cascade, for every path that
# removes a blocks edge or a blocker node (wv unlink, wv delete, wv prune,
# wv clean-ghosts; wv-81338c). _do_unblock_cascade's targeted mode finds its
# targets through the blocker's edges, which these paths have already deleted.
# Only nodes that held a blocks edge are passed in, so a status the user set
# by hand on an edgeless node is never touched.
# Args: node IDs (the former targets). Prints the IDs it moved to todo.
# ═══════════════════════════════════════════════════════════════════════════

_recompute_blocked_targets() {
    [ $# -gt 0 ] || return 0
    local in_list="" one
    for one in "$@"; do
        [ -n "$one" ] || continue
        in_list+="${in_list:+,}'$(sql_escape "$one")'"
    done
    [ -n "$in_list" ] || return 0
    db_query "
        UPDATE nodes SET status='todo', updated_at=CURRENT_TIMESTAMP
        WHERE status='blocked'
        AND id IN ($in_list)
        AND NOT EXISTS (
            SELECT 1 FROM edges e
            JOIN nodes blocker ON e.source = blocker.id
            WHERE e.target = nodes.id
            AND e.type = 'blocks'
            AND blocker.status != 'done'
        )
        RETURNING id;
    "
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_add helpers
# ═══════════════════════════════════════════════════════════════════════════

# _add_dedup_check — Warn if similar non-done nodes or exact recent done nodes exist.
# Returns 1 if a likely duplicate is found. With a third argument (the bypass
# flag in effect) it still evaluates, records the override, and returns 0.
_add_dedup_check() {
    local text="$1"
    local duplicate_hint="${2:-Use --force to create anyway}"
    local bypass="${3:-}"
    wv_require_graph || return 1
    # Similar open nodes by IDF-weighted word overlap (wv-c2d02a): the share of
    # the new text's rare-word weight that an open node also contains, flagged
    # at 0.45 with two shared long words. The scorer is scripts/lib/wv-overlap.py
    # (wv-46f300), which the queue's overlap provider also calls, so the rule has
    # one copy. On the graph's own history (11 real duplicate pairs, 80 distinct
    # open nodes) it catches 6/11 where the earlier FTS5 rule caught 5/11, and
    # wrongly flags 8/80 where that flagged 19/80. Prints id|text|status, best
    # first. A scorer that fails is reported, never read as "no duplicate".
    local similar="" overlap_rc=0
    similar=$(python3 -I "$WV_LIB_DIR/lib/wv-overlap.py" similar "$WV_DB" "$text") || overlap_rc=$?
    if [ "$overlap_rc" != 0 ]; then
        if [ -n "$bypass" ]; then
            wv_policy_verdict add_duplicate_check allow unknown "$bypass" "duplicate check could not run"
            return 0
        fi
        wv_policy_verdict add_duplicate_check deny unknown "" "duplicate check could not run"
        echo -e "${RED}✗ The duplicate check could not run (wv-overlap.py exited $overlap_rc); nothing was created.${NC}" >&2
        echo -e "${YELLOW}  ${duplicate_hint}${NC}" >&2
        return 1
    fi
    if [ -n "$similar" ] && [ -n "$bypass" ]; then
        wv_policy_verdict add_duplicate_check allow unknown "$bypass" "similar open node exists"
        return 0
    fi
    if [ -n "$similar" ]; then
        wv_policy_verdict add_duplicate_check deny unknown "" "similar open node exists"
        echo -e "${YELLOW}⚠ Similar active nodes exist:${NC}" >&2
        echo "$similar" | while IFS='|' read -r sid stext sstatus; do
            echo -e "  ${CYAN}$sid${NC} [$sstatus]: $stext" >&2
        done
        echo -e "${YELLOW}  ${duplicate_hint}${NC}" >&2
        return 1
    fi

    local exact_done=""
    local escaped_text
    escaped_text=$(sql_escape "$text")
    exact_done=$(db_query "
        SELECT id, text, status
        FROM nodes
        WHERE status = 'done'
        AND lower(trim(text)) = lower(trim('$escaped_text'))
        AND created_at >= datetime('now', '-30 days')
        ORDER BY updated_at DESC, created_at DESC
        LIMIT 3;
    " 2>/dev/null || echo "")
    if [ -n "$exact_done" ] && [ -n "$bypass" ]; then
        wv_policy_verdict add_duplicate_check allow unknown "$bypass" "matching node closed within 30 days"
        return 0
    fi
    if [ -n "$exact_done" ]; then
        wv_policy_verdict add_duplicate_check deny unknown "" "matching node closed within 30 days"
        echo -e "${YELLOW}⚠ Matching completed nodes exist:${NC}" >&2
        echo "$exact_done" | while IFS='|' read -r sid stext sstatus; do
            echo -e "  ${CYAN}$sid${NC} [$sstatus]: $stext" >&2
        done
        echo -e "${YELLOW}  ${duplicate_hint}${NC}" >&2
        return 1
    fi
    # A gate that examined the call and let it through says so: silence is not
    # an allow, and a call is countable only when every applicable rule spoke
    # (wv-15422b).
    wv_policy_verdict add_duplicate_check allow no "" "no similar open or recently closed node"

    return 0
}

# _add_link_parent <id> <parent> — link a node wv add just created to its parent.
# A failed link fails the add, naming the node and the repair (wv-0ad534); the
# old caller printed "Linked to parent" whether or not cmd_link succeeded.
_add_link_parent() {
    local id="$1" parent="$2" link_err link_rc=0
    link_err=$(cmd_link "$id" "$parent" --type=implements 2>&1 >/dev/null) || link_rc=$?
    [ "$link_rc" -eq 0 ] && return 0
    echo -e "${RED}Error: created $id but could not link it to parent $parent${NC}" >&2
    [ -n "$link_err" ] && printf '  %s\n' "$link_err" >&2
    echo "  Repair: wv link $id $parent --type=implements" >&2
    return 1
}

# _add_create_gh_issue — Create a GitHub issue linked to a Weave node
_add_create_gh_issue() {
    local id="$1" text="$2" metadata="$3" alias="$4"
    local repo
    repo=$(gh repo view --json nameWithOwner -q '.nameWithOwner' 2>/dev/null || echo "")
    if [ -z "$repo" ]; then
        return 0
    fi
    local priority type_label priority_label
    priority=$(echo "$metadata" | jq -r '.priority // 2' 2>/dev/null || echo "2")
    case "$(echo "$metadata" | jq -r '.node_kind // .type // "task"' 2>/dev/null)" in
        bug) type_label="bug" ;; feature) type_label="enhancement" ;; *) type_label="task" ;;
    esac
    case "$priority" in
        0|1) priority_label="P1" ;; 3) priority_label="P3" ;; 4) priority_label="P4" ;; *) priority_label="P2" ;;
    esac
    local alias_part=""
    if [ -n "$alias" ]; then
        alias_part=" | **Alias:** \`$alias\`"
    fi
    local gh_body="**Weave ID**: \`$id\`${alias_part}

---
*Synced from Weave*"
    gh label create "$type_label" --repo "$repo" --color "1d76db" --description "Weave task type" 2>/dev/null || true
    gh label create "$priority_label" --repo "$repo" --color "e4e669" --description "Weave priority" 2>/dev/null || true
    gh label create "weave-synced" --repo "$repo" --color "bfdadc" --description "Synced from/to Weave" 2>/dev/null || true
    local gh_url
    # GitHub titles max 256 chars — truncate with ellipsis
    local gh_title="$text"
    if [ "${#gh_title}" -gt 256 ]; then
        gh_title="${gh_title:0:253}..."
    fi
    gh_url=$(gh issue create --repo "$repo" \
        --title "$gh_title" --body "$gh_body" \
        --label "$type_label" --label "$priority_label" --label "weave-synced" 2>&1) || true
    if [[ "$gh_url" == http* ]]; then
        local gh_num
        gh_num=$(echo "$gh_url" | grep -oE '[0-9]+$')
        local updated_meta
        updated_meta=$(echo "$metadata" | jq --arg gh "$gh_num" '. + {gh_issue: ($gh | tonumber)}' 2>/dev/null || echo "$metadata")
        updated_meta="${updated_meta//\'/\'\'}"
        db_query "UPDATE nodes SET metadata='$updated_meta' WHERE id='$id';"
        echo -e "${GREEN}✓${NC} GitHub issue #$gh_num created" >&2
    else
        echo -e "${YELLOW}Warning: GitHub issue creation failed${NC}" >&2
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_add — Add a new node
# ═══════════════════════════════════════════════════════════════════════════

_add_prepare_metadata() {
    # cmd_add owns the option locals; merge their projections into metadata
    # before parent/JSON validation, preserving validation and warning order.
    # The caller has validated the supplied --metadata as one object. A merge
    # that fails is an error: it used to keep the metadata without the flag,
    # so --criteria or --risks vanished from a node created with exit 0
    # (wv-9034a6).
    if [ -n "$criteria" ]; then
        local criteria_json
        criteria_json=$(printf '%s' "$criteria" | python3 -c "
import sys, json
raw = sys.stdin.read()
items = [s.strip() for s in raw.split('|') if s.strip()]
print(json.dumps(items))
" 2>/dev/null) || { echo -e "${RED}Error: could not parse --criteria${NC}" >&2; return 1; }
        metadata=$(echo "$metadata" | jq --argjson c "$criteria_json" '. + {done_criteria: $c}' 2>/dev/null) \
            || { echo -e "${RED}Error: could not merge --criteria into --metadata${NC}" >&2; return 1; }
    fi
    if [ -n "$risks_flag" ]; then
        # wv-cccf70 / wv-c0c51e: use the contract enum, including under --force.
        validate_risk_level "$risks_flag" "--risks" || return 1
        metadata=$(echo "$metadata" | jq --arg r "$risks_flag" '. + {risks: [], risk_level: $r}' 2>/dev/null) \
            || { echo -e "${RED}Error: could not merge --risks into --metadata${NC}" >&2; return 1; }
    fi
    if [ "$standalone" = true ]; then
        metadata=$(echo "$metadata" | jq '. + {standalone: true}' 2>/dev/null) \
            || { echo -e "${RED}Error: could not merge --standalone into --metadata${NC}" >&2; return 1; }
    fi
    # wv-734186: upfront verification intent is separate from close evidence.
    if [ -n "$verification_plan" ]; then
        metadata=$(echo "$metadata" | jq --arg vp "$verification_plan" '. + {verification_plan: $vp}' 2>/dev/null) \
            || { echo -e "${RED}Error: could not merge --verification-plan into --metadata${NC}" >&2; return 1; }
    fi
    return 0
}

# _add_claim_identity <status> — the claimant of an active add (require_agent_id,
# which fails closed on an unverifiable session); prints nothing otherwise.
_add_claim_identity() {
    [ "$1" = "active" ] || return 0
    require_agent_id
}

# _claim_shared_checkout_peer <agent-id> [node-id] — refuse a new claim while
# another LIVE agent session in this checkout holds one (wv-1da341, owner ruling
# 2026-11-11 on wv-24ab9d). Two sessions that each hold a claim in one checkout
# can overwrite each other's uncommitted edits: the edit guard checks the claim,
# not whose change a file holds. Both conditions must hold, so neither alone
# refuses: an active node claimed by another session of this host and user (a
# crashed peer leaves the claim and no process), and a live agent process with
# its working directory in this checkout (a claimless peer cannot edit anyway).
# Claims synced from another host never count, nor this session's coarse or
# pre-digest ids, nor a node it already holds. A linked worktree has its own hot
# zone, so its sessions' claims are not in this graph. Cost: one query, and the
# /proc scan only when a peer claim exists. The caller records the verdict under
# its own rule (claim_ownership for wv work, active_add_requires_claim_readiness
# for an active add), so a plain add gains no rule that never speaks.
_claim_shared_checkout_peer() {
    local agent="$1" node="${2:-}" root hu coarse legacy peers live
    root=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
    if [ -n "$node" ] && [ "$(db_query "SELECT COALESCE(json_extract(metadata,'$.claimed_by'),'')
            FROM nodes WHERE id='$node';" 2>/dev/null)" = "$agent" ]; then
        return 0
    fi
    hu="$(hostname 2>/dev/null || echo host)-$(whoami 2>/dev/null || echo user)"
    coarse=$(resolve_agent_coarse_id 2>/dev/null) || coarse=""
    legacy=$(resolve_agent_legacy_session_id 2>/dev/null) || legacy=""
    peers=$(db_query "SELECT id || ' (' || c || ')' FROM (
            SELECT id, json_extract(metadata,'$.claimed_by') AS c FROM nodes WHERE status='active')
        WHERE c IS NOT NULL AND c NOT IN ('$(sql_escape "$agent")','$(sql_escape "$coarse")','$(sql_escape "$legacy")')
          AND (substr(c, -length('-$(sql_escape "$hu")')) = '-$(sql_escape "$hu")'
               OR instr(c, '-$(sql_escape "$hu")-h') > 0)
        ORDER BY id LIMIT 3;" 2>/dev/null) || return 0
    [ -n "$peers" ] || return 0
    live=$(_wv_concurrent_session "$root" 2>/dev/null) || return 0
    {
        echo -e "${RED}✗ Not claiming: another live agent session works in this checkout and holds a claim.${NC}"
        printf '%s\n' "$peers" | sed 's/^/  claimed: /'
        echo "  live: $live"
        echo "  Two claimed sessions in one checkout overwrite each other's uncommitted edits (wv-24ab9d)."
        echo "  Work in a linked worktree instead, which has its own graph zone and index:"
        echo "    git worktree add -b <branch> ../$(basename "$root")-<name> HEAD   # then start the session there"
        echo "  Or end the other session's claim there (wv done, or wv update <id> --status=todo) or stop that session."
    } >&2
    return 1
}

# _add_parse_args <args...> — cmd_add's option parser, apart so cmd_add stays
# under the close limit (wv-481b9c). It sets cmd_add's locals (text, status,
# metadata, ...) through bash's dynamic scope; an unknown --flag is rejected.
_add_parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --status=*) status="${1#*=}" ;;
            --metadata=*) metadata="${1#*=}" ;;
            --alias=*) alias="${1#*=}" ;;
            --parent=*) parent="${1#*=}" ;;
            --gh) create_gh=true ;;
            --force) force=true ;;
            --standalone) force=true; standalone=true ;;
            --json) format="json" ;;
            # A repeated --criteria accumulates: the flag used to overwrite, so
            # every occurrence but the last was dropped silently (wv-776e45).
            --criteria=*) criteria="${criteria:+$criteria|}${1#*=}" ;;
            --risks=*) risks_flag="${1#*=}" ;;
            --verification-plan=*) verification_plan="${1#*=}" ;;
            --kind=*) kind_flag="${1#*=}" ;;
            --id=*) reconstruct_id="${1#*=}" ;;
            --*) _wv_reject_arg add "$1"; return 1 ;;
            *) text="$text $1" ;;
        esac
        shift
    done
}

cmd_add() {
    local text="${1:-}"  # bare 'wv add' prints usage, not an unbound-variable crash
    local status="todo"
    local metadata="{}"
    local create_gh=false
    local alias=""
    local force=false
    local standalone=false
    local parent=""
    local format="text"
    local criteria=""
    local risks_flag=""
    local verification_plan=""
    local kind_flag=""
    # --id reconstructs a node under an id the graph has lost, so a pushed
    # Weave-ID trailer stops pointing at nothing (wv-0f1092). Empty for every
    # ordinary add, which keeps generating a fresh id.
    local reconstruct_id=""

    shift || true
    _add_parse_args "$@" || return 1

    if [ -z "$text" ]; then
        echo -e "${RED}Error: text required${NC}" >&2
        echo "Usage: wv add \"task description\" [--status=${VALID_STATUSES// /|}] [--parent=<id>] [--gh] [--force] [--standalone] [--criteria=\"c1|c2\"] [--risks=${VALID_RISK_LEVELS// /|}] [--kind=<kind>] [--verification-plan=\"...\"]" >&2
        return 1
    fi

    validate_status "$status" || return 1

    # An active add is a claim: refuse before creating anything when the session
    # identity cannot be verified (wv-99978b), rather than leave an unclaimed node.
    local add_agent_id
    add_agent_id=$(_add_claim_identity "$status") || return 1
    if [ "$status" = "active" ] && ! _claim_shared_checkout_peer "$add_agent_id"; then
        wv_policy_verdict active_add_requires_claim_readiness deny yes "" \
            "another live session in this checkout holds a claim"
        return 1
    fi

    # The supplied --metadata is validated before the flags merge into it:
    # null + {done_criteria: ...} is an object, so validating only the merged
    # result admitted --metadata=null with --criteria (wv-9034a6).
    validate_metadata_object "$metadata" "--metadata" || return 1

    # Merge --criteria and --risks into metadata before JSON validation.
    # --criteria="c1|c2|c3"  → done_criteria: ["c1","c2","c3"]
    # --risks=<level>         → risk_level + risks: [] (all levels seed empty list so pre-claim hook's has("risks") check passes)
    _add_prepare_metadata || return 1

    # Validate parent if provided
    if [ -n "$parent" ]; then
        validate_id "$parent" || return 1
        wv_require_graph || return 1
        local parent_exists
        parent_exists=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$(sql_escape "$parent")';" 2>/dev/null)
        if [ "$parent_exists" = "0" ]; then
            echo -e "${RED}Error: parent node $parent not found${NC}" >&2
            return 1
        fi
    fi

    # Validate metadata JSON before storing
    if ! echo "$metadata" | jq '.' >/dev/null 2>&1; then
        echo -e "${RED}Error: invalid JSON in --metadata${NC}" >&2
        return 1
    fi
    validate_metadata_object "$metadata" "--metadata" || return 1
    validate_metadata_risk_level "$metadata" "--metadata" || return 1
    validate_metadata_hints "$metadata" "--metadata" || return 1
    validate_metadata_canonical_numbers "$metadata" "--metadata" || return 1
    metadata=$(wv_priority_patch_metadata "$metadata" "--metadata") || return 1
    # Every node is created with a kind (wv-f7dfd3), stored as node_kind and
    # mirrored to type; the orphan check below reads it.
    metadata=$(wv_kind_create_metadata "$metadata" "$text" "$kind_flag" "--metadata") || return 1

    # Guard the direct create-and-claim path. `wv work` and the pre-claim hook
    # already require claim-ready metadata; direct `wv add --status=active`
    # should not bypass that gate unless the caller explicitly forces it.
    if [ "$status" = "active" ]; then
        local has_done_criteria has_risks
        has_done_criteria=$(echo "$metadata" | jq -r '
            if has("done_criteria") | not then "false"
            elif (.done_criteria | type) == "array" then (if (.done_criteria | length) > 0 then "true" else "false" end)
            elif (.done_criteria | type) == "string" then (if ((.done_criteria | gsub("^\\s+|\\s+$"; "")) | length) > 0 then "true" else "false" end)
            else "false"
            end
        ' 2>/dev/null || echo "false")
        has_risks=$(echo "$metadata" | jq -r 'has("risks")' 2>/dev/null || echo "false")

        # Evaluated under --force too, so an override is recorded rather than silent.
        if { [ "$has_done_criteria" != "true" ] || [ "$has_risks" != "true" ]; } && [ "$force" = "true" ]; then
            wv_policy_verdict active_add_requires_claim_readiness allow yes --force \
                "created active without claim-ready metadata"
        elif [ "$has_done_criteria" != "true" ] || [ "$has_risks" != "true" ]; then
            wv_policy_verdict active_add_requires_claim_readiness deny yes "" \
                "an active node without done criteria and risks cannot be claimed honestly"
            echo -e "${RED}Error: direct active add requires claim-ready metadata${NC}" >&2
            if [ "$has_done_criteria" != "true" ]; then
                echo -e "${CYAN}  Missing: done_criteria${NC}" >&2
            fi
            if [ "$has_risks" != "true" ]; then
                echo -e "${CYAN}  Missing: risks${NC}" >&2
            fi
            echo -e "${CYAN}  Use: wv add \"...\" --status=active --criteria=\"c1|c2\" --risks=low${NC}" >&2
            echo -e "${CYAN}  Or:  wv add \"...\" && wv work <id>${NC}" >&2
            echo -e "${CYAN}  Use --force only for intentional low-level setup or tests${NC}" >&2
            return 1
        else
            wv_policy_verdict active_add_requires_claim_readiness allow no "" "created active with done criteria and risks"
        fi
    else
        wv_policy_verdict active_add_requires_claim_readiness allow no "" "not created active"
    fi

    # Orphan prevention: require --parent when active epics exist (skip with --force).
    # Runs before the node is created so a rejected `wv add` never prints a
    # confirmation for an id that gets rolled back (an agent parsing stdout would
    # otherwise record an id that no longer exists).
    # Evaluated under --force/--standalone too: an override is recorded as a
    # bypassed allow, so a counted campaign sees it rather than silence.
    if [ -z "$parent" ]; then
        local node_type
        node_type=$(echo "$metadata" | jq -r '.node_kind // "task"' 2>/dev/null || echo "task")
        if [ "$node_type" != "epic" ]; then
            local active_epics
            active_epics=$(db_query "
                SELECT id FROM nodes
                WHERE status IN ('todo','active')
                AND $(wv_kind_sql) = 'epic'
                ORDER BY created_at DESC LIMIT 3;
            " 2>/dev/null || true)
            if [ -n "$active_epics" ] && [ "$force" = "true" ]; then
                local orphan_bypass="--force"
                [ "$standalone" = "true" ] && orphan_bypass="--standalone"
                wv_policy_verdict orphan_prevention allow yes "$orphan_bypass" \
                    "created without a parent while an epic is open"
            elif [ -n "$active_epics" ]; then
                local epic_list
                epic_list=$(echo "$active_epics" | tr '\n' ' ' | sed 's/ $//')
                echo -e "${RED}Error: --parent required when active epics exist (use --force or --standalone to override)${NC}" >&2
                echo -e "${CYAN}  Active epic(s): $epic_list${NC}" >&2
                # A gate that leaves no trace cannot be measured. The emitter adds
                # the envelope and owns evidence-mode failure, so this call site
                # supplies only what it alone knows -- and does NOT discard the
                # result: a verdict that could not be written is the one event a
                # counted campaign cannot do without.
                wv_policy_verdict orphan_prevention deny yes "" \
                    "a non-epic node created with no parent while an epic is open orphans it"
                echo -e "${CYAN}  Usage: wv add \"...\" --parent=<epic-id>${NC}" >&2
                # Combined preflight: report every other unmet gate now, not on retry
                if [ -z "$alias" ]; then
                    echo -e "${CYAN}  Also missing: --alias=<short-name> (required at claim time)${NC}" >&2
                fi
                return 1
            fi
            [ -n "$active_epics" ] || wv_policy_verdict orphan_prevention allow no "" "no open epic to orphan it from"
            # No active epics — just warn about missing alias
            if [ -z "$alias" ] && [ "$force" != "true" ]; then
                echo -e "${YELLOW}⚠ No alias — use --alias=<name>${NC}" >&2
            fi
        else
            wv_policy_verdict orphan_prevention allow no "" "an epic needs no parent"
        fi
    else
        wv_policy_verdict orphan_prevention allow no "" "created under a parent"
    fi

    # Dedup check: refuse if similar non-done nodes exist (overridden by --force,
    # which is recorded; not applied with --parent). Child nodes naturally share
    # vocabulary with their parent — skip for decomposition.
    if [ -z "$parent" ]; then
        local dedup_bypass=""
        [ "$force" = "true" ] && dedup_bypass="--force"
        [ "$standalone" = "true" ] && dedup_bypass="--standalone"
        if ! _add_dedup_check "$text" "" "$dedup_bypass"; then
            return 1
        fi
    else
        wv_policy_verdict add_duplicate_check allow no "" "not applied to a decomposition child"
    fi

    local id
    if [ -n "$reconstruct_id" ]; then
        # Reconstruction, not creation. The id comes from a commit trailer whose
        # node the graph no longer has, so the checks are the inverse of the
        # usual ones: the format must be a real node id (an ALIAS is not
        # reconstructible and validate_id would resolve one against a live row),
        # and the id must NOT already exist. Overwriting a live node here would
        # turn a recovery into the second loss.
        if [[ ! "$reconstruct_id" =~ ^wv-[a-f0-9]{4,6}$ ]]; then
            wv_policy_refusal input_validation "--id is not a node id"
            echo -e "${RED}Error: --id must be a node id of the form wv-XXXXXX, not an alias ('$reconstruct_id')${NC}" >&2
            return 1
        fi
        local existing
        existing=$(db_query "SELECT status FROM nodes WHERE id='$(sql_escape "$reconstruct_id")';" 2>/dev/null || echo "")
        if [ -n "$existing" ]; then
            wv_policy_verdict reconstruct_never_overwrites deny yes "" \
                "reconstructing an id that still exists would overwrite a live node"
            echo -e "${RED}Error: $reconstruct_id already exists (status: $existing) — refusing to overwrite${NC}" >&2
            echo -e "${YELLOW}  --id reconstructs a node the graph has LOST. A live id is not lost.${NC}" >&2
            echo -e "${YELLOW}  Inspect it with: wv show $reconstruct_id${NC}" >&2
            return 1
        fi
        wv_policy_verdict reconstruct_never_overwrites allow no "" "the id is lost, not live"
        id="$reconstruct_id"
    else
        wv_policy_verdict reconstruct_never_overwrites allow no "" "a new id, nothing to overwrite"
        id=$(generate_id) || return 1
    fi
    local original_text="$text"
    local original_metadata="$metadata"

    # Escape single quotes in text and metadata. wv-360528: $text and $metadata
    # are SQL-escaped IN PLACE for the INSERT below, so every later reader must
    # use the original_* copies. Anything echoed to the user or handed to gh
    # that reads the mutated variable prints doubled apostrophes.
    text="${text//\'/\'\'}"
    metadata="${metadata//\'/\'\'}"

    local alias_sql="NULL"
    if [ -n "$alias" ]; then
        alias_sql="'$(sql_escape "$alias")'"
    fi
    if ! db_query "INSERT INTO nodes (id, text, status, metadata, alias) VALUES ('$id', '$text', '$status', '$metadata', $alias_sql);"; then
        echo -e "${RED}Error: could not create node $id${NC}" >&2
        return 1
    fi

    # Stamp promoted_at on finding nodes (cannot use SQL trigger — virtual column +
    # warp session trigger interaction crashes SQLite 3.46)
    db_query "UPDATE nodes SET metadata = json_patch(COALESCE(metadata,'{}'), json_object('promoted_at', strftime('%Y-%m-%dT%H:%M:%SZ', 'now')))
              WHERE id = '$id'
                AND $(wv_kind_sql) = 'finding'
                AND json_extract(metadata, '$.promoted_at') IS NULL;" 2>/dev/null || true

    # The creation line moved below the durability gate (wv-18841c) so it cannot
    # announce a node that failed to persist. It stays ahead of the id on stdout.

    # Link to parent if --parent provided. The report waits for the creation
    # line (wv-0ad534): printed first, "Linked to parent <parent>" made the
    # parent's id the first one in a merged capture.
    if [ -n "$parent" ]; then
        _add_link_parent "$id" "$parent" || return 1
    fi

    # Creating a node directly in active status IS a claim (Pattern B: WorkClaimed
    # event) — mirror cmd_work so the first edit is not hard-blocked in discover phase.
    if [ "$status" = "active" ]; then
        add_agent_id="$(sql_escape "$add_agent_id")"
        db_query "UPDATE nodes
            SET metadata = json_set(COALESCE(metadata,'{}'), '\$.claimed_by', '$add_agent_id')
            WHERE id = '$id';" 2>/dev/null || true
        set_primary_node "$id"
        wv_set_phase "execute"
    fi

    # Auto-unblock cascade when created with --status=done
    if [ "$status" = "done" ]; then
        _do_unblock_cascade "$id"
    fi

    # Create matching GitHub issue if --gh flag is set
    if [ "$create_gh" = true ] && command -v gh >/dev/null 2>&1; then
        # wv-360528: the unescaped copies — the escaped $text became the GitHub
        # issue title verbatim, and the escaped $metadata was re-escaped inside
        # the helper before its UPDATE, doubling apostrophes in stored metadata.
        _add_create_gh_issue "$id" "$original_text" "$original_metadata" "$alias"
    fi

    # Durability gate (wv-18841c), after the parent link, the claim and the
    # GitHub issue so it covers every mutation rather than only the INSERT.
    # Unforced on purpose: within the throttle window auto_sync legitimately
    # skips and reports success, and a skip is not a failure to announce.
    persist_or_refuse "node $id" || return 1

    if [ -n "$alias" ]; then
        echo -e "${GREEN}✓${NC} $id ($alias): $original_text" >&2
    else
        echo -e "${GREEN}✓${NC} $id: $original_text" >&2
    fi
    [ -n "$parent" ] && echo -e "${GREEN}✓${NC} $id implements parent $parent" >&2
    # Report the criteria count read back from the stored node, so a criterion
    # lost between the flags and the row shows where it happens (wv-776e45).
    local stored_criteria
    stored_criteria=$(db_query "SELECT CASE json_type(metadata, '\$.done_criteria')
        WHEN 'array' THEN json_array_length(metadata, '\$.done_criteria')
        WHEN 'text' THEN 1 ELSE 0 END FROM nodes WHERE id='$(sql_escape "$id")';" 2>/dev/null)
    if [ -n "$criteria" ] || [ "${stored_criteria:-0}" != 0 ]; then
        echo -e "${GREEN}✓${NC} $id: ${stored_criteria:-0} done criteria stored" >&2
    fi

    if [ "$format" = "json" ]; then
        jq -n --arg id "$id" --arg text "$original_text" --arg status "$status" \
            '{"id": $id, "text": $text, "status": $status}'
    else
        echo "$id"
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# Graph-native memory commands
# ═══════════════════════════════════════════════════════════════════════════

_memory_usage() {
    cat >&2 <<'EOF'
Usage:
  wv remember <text> [--kind=project] [--scope=repo] [--source-agent=name] [--supersedes=<id>] [--exposure=rendered|graph-only] [--json]
  wv memory recall [--agent=current|all|name] [--json]
      # --agent is caller provenance only; recall is agent-agnostic and never filters.
      # The resolved caller is echoed on stderr; stdout is the same memory set for every agent.
  wv memory render [--agent=all|current|claude|claude-memory|copilot|codex|codex-memory|agents|workflow] [--base-dir=DIR] [--path=PATH] [--json]
  wv memory scan --source=claude|codex|copilot|all [--repo-root=DIR] [--json]
  wv memory import --source=claude --path=DIR [--repo-root=DIR] [--json]
  wv memory import --source=codex [--path=DB] [--repo-root=DIR] [--json]
  wv memory crystallize [--dry-run|--apply-reviewed] [--repo-root=DIR] [--json]
  wv memory review <id> --verdict=promote|merge|reject|verify --reason=TEXT [--target=<active id>] [--json]
  wv memory review <active id> --verdict=graduate --reason=TEXT --target=<repo path> [--json]
      # target: .weave/procedures/<id>.md, .weave/guides/<id>.md, .weave/patterns/<id>.yaml or a tracked .md
  wv memory review --apply [--dry-run] [--json]
  wv memory review <active id> --verdict=exposure --exposure=rendered|graph-only --reason=TEXT [--json]
      # graph-only: left out of every projection and bootstrap's index; recall still returns it
  wv memory exposure <id> [--json]
EOF
}

# The harness comes from resolve_agent_harness, the one marker ladder claimed_by
# also uses, so memory provenance and claims agree when markers collide; this
# function kept its own codex>copilot>claude copy until wv-50640a.
# CLAUDE_PROJECT_DIR is set only in Claude Code hook processes and still counts
# as claude when the resolver finds no marker.
_memory_operating_agent() {
    local harness=""
    command -v resolve_agent_harness >/dev/null 2>&1 \
        && harness=$(resolve_agent_harness 2>/dev/null)
    if [ -n "${WV_OPERATING_AGENT:-}" ]; then
        echo "$WV_OPERATING_AGENT"
    elif [ -n "${WV_AGENT_NAME:-}" ]; then
        echo "$WV_AGENT_NAME"
    elif [ -n "$harness" ] && [ "$harness" != "human" ]; then
        echo "$harness"
    elif [ -n "${CLAUDE_PROJECT_DIR:-}" ]; then
        echo "claude"
    elif command -v resolve_runtime_label >/dev/null 2>&1; then
        resolve_runtime_label 2>/dev/null || echo "native"
    else
        echo "native"
    fi
}

_memory_resolve_agent() {
    local agent="${1:-current}"
    if [ "$agent" = "current" ]; then
        _memory_operating_agent
    else
        echo "$agent"
    fi
}

# _memory_recall_json [graduated] — the active memories, which every projection
# and bootstrap render. With "graduated", recall also returns the memories a
# repository surface now carries (wv-a8f91e): out of the projections, but their
# text and graduated_to stay one recall away.
_memory_recall_json() {
    local statuses="'active'"
    [ "${1:-}" = graduated ] && statuses="'active','graduated'"
    db_query_json_v2 "
        SELECT id, text, status, metadata
        FROM nodes
        WHERE $(wv_kind_sql) = 'memory'
          AND COALESCE(json_extract(metadata, '\$.mem_status'), 'active') IN ($statuses)
        ORDER BY created_at ASC, id ASC;
    "
}

# The projections carry an index, not the memories' full text (wv-91f0ca).
# Every harness that loads more than one projection paid for each full copy:
# Copilot loads copilot-instructions.md, AGENTS.md and CLAUDE.md, three copies
# of ~25 KB, and AGENTS.md sat 116 bytes under Codex's 32 KiB read limit with
# the block at its tail. One line per memory: metadata.hook when set, else the
# first sentence, cut at a word boundary near 160 characters. A memory with
# metadata.resident = "full" keeps its whole text in every projection. The
# full text is one command away: wv memory recall --agent=all --json.
# Each entry keeps the {id, text, metadata.verified_at} shape every renderer
# and the parity suite read; text is what the projection shows.
#
# metadata.exposure (wv-287b39) says whether a memory is rendered at all:
# "rendered" (also when absent, so no existing memory leaves a projection
# unasked) or "graph-only", which every renderer leaves out: the projection
# files, bootstrap's index and the doctor's block budget all read this list.
# Graph recall is not narrowed: wv memory recall, wv show, wv search and the
# duplicate checks read the graph, not this index. A graph-only memory with
# resident=full is still graph-only; resident only shapes a rendered entry.
_memory_index_entries() {
    jq -c '
        def first_sentence: (capture("^(?<s>.*?(?<!e\\.g)(?<!i\\.e)(?<!etc)(?<!vs)(?<!cf)(?<!\\$)[.!?])(\\s|$)").s // .);
        def clip: if length > 160 then (.[0:160] | sub("\\s+\\S*$"; "")) + " …" else . end;
        [ .[] | (.metadata // {}) as $m
          | select(($m.exposure // "rendered") != "graph-only")
          | ($m.resident == "full") as $full
          | {
              id,
              text: (if $full then .text else ($m.hook // (.text | first_sentence) | clip) end),
              index: ($full | not),
              metadata: {verified_at: $m.verified_at, mem_status: ($m.mem_status // "active")}
            } ]'
}

_memory_markdown_block() {
    local entries="$1"
    printf '%s\n' "$entries" | jq -r '
        [
            "<!-- ── BEGIN WEAVE:MEMORY ── managed by wv memory render, do not edit manually -->",
            "## WEAVE:MEMORY",
            "",
            "Authority: weave graph. Capture records dynamic agent provenance, but recall is agent-agnostic. Lifecycle field: metadata.mem_status. Recall: `wv memory recall --agent=all --json`. Capture: `wv remember <text>`.",
            "",
            "Each line is an index entry. Read a memory in full with `wv memory recall --agent=all --json` or `wv show <id>` before relying on it. Recall also returns the graph-only memories this index leaves out.",
            "",
            (if length == 0 then "_No active graph memory._" else (.[] | "- [`\(.id)`] \(.text) (verified: \(.metadata.verified_at // "unknown"))") end),
            "<!-- ── END WEAVE:MEMORY ── -->"
        ] | .[]
    '
}

_memory_render_markdown_file() {
    local entries="$1" path="$2"
    local target_dir tmp block
    target_dir=$(dirname "$path")
    mkdir -p "$target_dir"
    block=$(_memory_markdown_block "$entries") || return 1
    tmp=$(mktemp "$target_dir/.weave-memory.XXXXXX")
    if [ -f "$path" ]; then
        python3 - "$path" "$tmp" "$block" <<'PY'
import pathlib
import sys

path = pathlib.Path(sys.argv[1])
tmp = pathlib.Path(sys.argv[2])
block = sys.argv[3]
start = "<!-- ── BEGIN WEAVE:MEMORY ──"
end = "<!-- ── END WEAVE:MEMORY ── -->"
text = path.read_text()
if start in text and end in text:
    prefix = text.split(start, 1)[0]
    suffix = text.split(end, 1)[1]
    tmp.write_text(prefix + block + suffix)
else:
    sep = "" if text.endswith("\n") else "\n"
    tmp.write_text(text + sep + "\n" + block + "\n")
PY
    else
        printf '%s\n' "$block" > "$tmp"
    fi
    mv "$tmp" "$path"
}

# AGENTS.md is the universal instructions file and, in a consumer repository,
# the user's own (wv-6ef83b; never written by the projector since 04feaa432).
# So the agents projection opts in by marker: it refreshes an existing
# WEAVE:MEMORY block and otherwise leaves the file alone, never creating or
# appending one. Returns 3 when skipped so the caller does not report a render.
_memory_render_marked_only() {
    local entries="$1" path="$2"
    if [ -f "$path" ] && grep -qF -- "<!-- ── BEGIN WEAVE:MEMORY ──" "$path" \
        && grep -qF -- "<!-- ── END WEAVE:MEMORY ── -->" "$path"; then
        _memory_render_markdown_file "$entries" "$path"
        return
    fi
    return 3
}

_memory_render_codex_json() {
    local entries="$1" path="$2"
    local target_dir tmp
    target_dir=$(dirname "$path")
    mkdir -p "$target_dir"
    if [ ! -f "$path" ]; then
        printf '%s\n' '{"schema":"weave.codex.v1"}' > "$path"
    fi
    tmp=$(mktemp "$target_dir/.weave-memory.XXXXXX")
    # The wv a command names follows the repository (wv-dce969), as install.sh
    # writes it: the source checkout's own scripts/wv, or a consumer's installed
    # binary. Rendering ./scripts/wv into a consumer reverted init-repo's
    # choice on every sync.
    local repo_root codex_wv
    # shellcheck disable=SC2016  # $HOME is written literally, expanded by the reader
    codex_wv='$HOME/.local/bin/wv'
    repo_root=$(cd "$target_dir/.." 2>/dev/null && pwd) || repo_root=""
    if [ -n "$repo_root" ] && [ -x "$repo_root/scripts/wv" ] && [ -f "$repo_root/scripts/lib/wv-config.sh" ]; then
        codex_wv='./scripts/wv'
    fi
    # Entries grow with the graph's memories: --slurpfile, not argv (wv-200d36).
    if ! jq --arg wv "$codex_wv" --slurpfile entries <(printf '%s' "$entries") '
        $entries[0] as $entries
        | . + {
            memory: {
                authority: "weave-graph",
                lifecycle_field: "metadata.mem_status",
                policy: "codex-local memory is evidence; weave graph is authority",
                recall: {
                    command: ($wv + " memory recall --agent=all --json"),
                    fallback: "$HOME/.local/bin/wv memory recall --agent=all --json"
                },
                capture: {
                    command: ($wv + " remember --json"),
                    fallback: "$HOME/.local/bin/wv remember --json"
                },
                scan: {
                    command: ($wv + " memory scan --source=codex --json"),
                    fallback: "$HOME/.local/bin/wv memory scan --source=codex --json"
                },
                import: {
                    command: ($wv + " memory import --source=codex --json"),
                    fallback: "$HOME/.local/bin/wv memory import --source=codex --json"
                },
                crystallize: {
                    command: ($wv + " memory crystallize --json"),
                    fallback: "$HOME/.local/bin/wv memory crystallize --json"
                },
                entries: $entries
            }
        }
    ' "$path" > "$tmp"; then
        rm -f "$tmp"
        echo -e "${RED}Error: failed to render memory into $path${NC}" >&2
        return 1
    fi
    mv "$tmp" "$path"
}

# The projections --agent=all writes: the files a harness loads. .claude/MEMORY.md
# and .codex/MEMORY.md are no harness's instruction file (Claude Code reads its
# own ~/.claude/projects/<slug>/memory/MEMORY.md, Codex its ~/.codex/memories),
# so they left the set (wv-91f0ca); --agent=claude-memory|codex-memory still
# renders one on request.
_MEMORY_AGNOSTIC_PROJECTIONS=(claude codex copilot agents)

_memory_projection_path() {
    local projection="$1" base_dir="$2"
    case "$projection" in
        claude) echo "$base_dir/CLAUDE.md" ;;
        claude-memory) echo "$base_dir/.claude/MEMORY.md" ;;
        codex) echo "$base_dir/.codex/weave.json" ;;
        codex-memory) echo "$base_dir/.codex/MEMORY.md" ;;
        copilot) echo "$base_dir/.github/copilot-instructions.md" ;;
        agents) echo "$base_dir/AGENTS.md" ;;
        workflow) echo "$base_dir/WORKFLOW.md" ;;
        *) return 1 ;;
    esac
}

_memory_render_projection() {
    local projection="$1" entries="$2" path="$3"
    case "$projection" in
        codex) _memory_render_codex_json "$entries" "$path" ;;
        claude|claude-memory|codex-memory|copilot|workflow) _memory_render_markdown_file "$entries" "$path" ;;
        agents) _memory_render_marked_only "$entries" "$path" ;;
        *)
            echo -e "${RED}Error: unsupported memory projection '$projection'${NC}" >&2
            return 1
            ;;
    esac
}

_memory_repo_slug() {
    local repo_root="$1"
    printf '%s' "$repo_root" | tr '/' '-'
}

_memory_file_hash() {
    sha256sum "$1" 2>/dev/null | awk '{print $1}'
}

_memory_scan_claude() {
    local repo_root="$1"
    local slug project_dir
    slug=$(_memory_repo_slug "$repo_root")
    project_dir="$HOME/.claude/projects/$slug"
    if [ ! -d "$project_dir" ]; then
        echo '[]'
        return 0
    fi
    find "$project_dir" -type f \( -path "*/memory/*.md" -o -name "MEMORY.md" -o -name "*.jsonl" \) -print 2>/dev/null \
        | sort \
        | jq -Rn --arg repo_root "$repo_root" '
            [inputs | {
                source_agent: "claude",
                source_kind: (if test("/MEMORY\\.md$") then "memory_index" elif test("\\.md$") then "memory_file" else "session" end),
                source_path: .,
                repo_root: $repo_root
            }]
        '
}

_memory_scan_codex() {
    local repo_root="$1"
    local codex_dir="$HOME/.codex"
    if [ ! -d "$codex_dir" ]; then
        echo '[]'
        return 0
    fi
    local observations='[]' repo_thread_ids='[]' db table cols rows row rollout memrows

    # state_*.sqlite is the repo-scoped index: thread rows carry cwd and
    # rollout_path. Only rows whose cwd matches this repo are evidence for this
    # graph; unrelated Codex threads stay out of the observation stream.
    while IFS= read -r db; do
        [ -s "$db" ] || continue
        while IFS= read -r table; do
            [ -n "$table" ] || continue
            cols=$(sqlite3 "$db" "PRAGMA table_info('$table');" 2>/dev/null | awk -F'|' '{print $2}' | tr '\n' ' ')
            case " $cols " in
                *" cwd "*)
                    rows=$(sqlite3 -json "$db" "
                        SELECT rowid, *
                        FROM '$table'
                        WHERE cwd = '$(sql_escape "$repo_root")';
                    " 2>/dev/null || echo '[]')
                    # Observations and thread rows grow with the Codex stores:
                    # files, not argv, past which execve fails E2BIG (wv-200d36).
                    observations=$(jq -nc \
                        --slurpfile obs <(printf '%s' "$observations") \
                        --slurpfile rows <(printf '%s' "${rows:-[]}") \
                        --arg source_path "$db" \
                        --arg repo_root "$repo_root" \
                        '$obs[0] as $obs | $rows[0] as $rows
                        | $obs + ($rows | map({
                            source_agent: "codex",
                            source_kind: "thread_db",
                            source_path: $source_path,
                            source_session: ((.id // .thread_id // .conversation_id // .rowid // "") | tostring),
                            title: (.title // null),
                            memory_mode: (.memory_mode // null),
                            rollout_path: (.rollout_path // null),
                            repo_root: $repo_root
                        }))')
                    repo_thread_ids=$(jq -nc \
                        --slurpfile ids <(printf '%s' "$repo_thread_ids") \
                        --slurpfile rows <(printf '%s' "${rows:-[]}") \
                        '$ids[0] as $ids | $rows[0] as $rows
                        | ($ids + ($rows | map((.id // .thread_id // .conversation_id // "") | tostring) | map(select(length > 0)))) | unique')
                    while IFS= read -r row; do
                        rollout=$(printf '%s' "$row" | jq -r '.rollout_path // empty')
                        [ -n "$rollout" ] && [ -f "$rollout" ] || continue
                        observations=$(jq -nc \
                            --slurpfile obs <(printf '%s' "$observations") \
                            --arg source_path "$rollout" \
                            --arg repo_root "$repo_root" \
                            '$obs[0] as $obs | $obs + [{
                                source_agent: "codex",
                                source_kind: "rollout",
                                source_path: $source_path,
                                repo_root: $repo_root
                            }]')
                    done < <(printf '%s\n' "$rows" | jq -c '.[]?')
                    ;;
            esac
        done < <(sqlite3 "$db" "SELECT name FROM sqlite_master WHERE type='table';" 2>/dev/null | sort)
    done < <(find "$codex_dir" -maxdepth 1 -type f -name "state_*.sqlite" -print 2>/dev/null | sort)

    # memories_*.sqlite stores Codex's own memory pipeline artifacts. Import only
    # rows from stage1_outputs when present and keep them as evidence, not active
    # graph memory.
    while IFS= read -r db; do
        [ -s "$db" ] || continue
        if sqlite3 "$db" "SELECT name FROM sqlite_master WHERE type='table' AND name='stage1_outputs';" 2>/dev/null | grep -qx stage1_outputs; then
            cols=$(sqlite3 "$db" "PRAGMA table_info('stage1_outputs');" 2>/dev/null | awk -F'|' '{print $2}' | tr '\n' ' ')
            case " $cols " in
                *" cwd "*)
                    memrows=$(sqlite3 -json "$db" "
                        SELECT rowid, *
                        FROM stage1_outputs
                        WHERE cwd = '$(sql_escape "$repo_root")';
                    " 2>/dev/null || echo '[]')
                    ;;
                *" thread_id "*)
                    memrows=$(sqlite3 -json "$db" "SELECT rowid, * FROM stage1_outputs;" 2>/dev/null \
                        | jq -c --slurpfile ids <(printf '%s' "$repo_thread_ids") '$ids[0] as $ids | [.[] | select((.thread_id // "" | tostring) as $t | $ids | index($t))]' 2>/dev/null || echo '[]')
                    ;;
                *)
                    # No repo identity in this table shape. Skip rather than
                    # importing cross-repo Codex memory as evidence for this graph.
                    memrows='[]'
                    ;;
            esac
            observations=$(jq -nc \
                --slurpfile obs <(printf '%s' "$observations") \
                --slurpfile rows <(printf '%s' "${memrows:-[]}") \
                --arg source_path "$db" \
                --arg repo_root "$repo_root" \
                '$obs[0] as $obs | $rows[0] as $rows
                | $obs + ($rows | map({
                    source_agent: "codex",
                    source_kind: "memory_db",
                    source_path: $source_path,
                    source_session: ((.job_id // .thread_id // .rowid // "") | tostring),
                    excerpt: ((.output // .text // .content // .summary // .memory // null) | if . == null then null else tostring end),
                    repo_root: $repo_root
                }))')
        fi
    done < <(find "$codex_dir" -maxdepth 1 -type f -name "memories_*.sqlite" -print 2>/dev/null | sort)

    printf '%s\n' "$observations"
}

_memory_scan_copilot() {
    local repo_root="$1"
    local storage_dir="$HOME/.config/Code/User/workspaceStorage"
    if [ ! -d "$storage_dir" ]; then
        echo '[]'
        return 0
    fi
    local observations='[]' wsdir wsjson files
    while IFS= read -r wsjson; do
        [ -f "$wsjson" ] || continue
        if ! jq -r '.. | strings' "$wsjson" 2>/dev/null | sed 's#^file://##' | grep -Fxq -- "$repo_root"; then
            continue
        fi
        wsdir=$(dirname "$wsjson")
        observations=$(jq -nc \
            --slurpfile obs <(printf '%s' "$observations") \
            --arg source_path "$wsjson" \
            --arg repo_root "$repo_root" \
            '$obs[0] as $obs | $obs + [{
                source_agent: "copilot",
                source_kind: "workspace",
                source_path: $source_path,
                repo_root: $repo_root
            }]')
        files=$(find "$wsdir" -type f \( -path "*/chatSessions/*.jsonl" -o -path "*/chatEditingSessions/*/state.json" \) -print 2>/dev/null | sort)
        if [ -n "$files" ]; then
            observations=$(printf '%s\n' "$files" | jq -Rn \
                --slurpfile obs <(printf '%s' "$observations") \
                --arg repo_root "$repo_root" \
                '$obs[0] as $obs | $obs + [inputs | {
                    source_agent: "copilot",
                    source_kind: (if test("chatSessions/.*\\.jsonl$") then "chat" else "editing_state" end),
                    source_path: .,
                    repo_root: $repo_root
                }]')
        fi
    done < <(find "$storage_dir" -mindepth 2 -maxdepth 2 -type f -name "workspace.json" -print 2>/dev/null | sort)
    printf '%s\n' "$observations"
}

_memory_scan_sources() {
    local source="$1" repo_root="$2"
    case "$source" in
        claude) _memory_scan_claude "$repo_root" ;;
        codex) _memory_scan_codex "$repo_root" ;;
        copilot) _memory_scan_copilot "$repo_root" ;;
        all)
            jq -s 'add' \
                <(_memory_scan_claude "$repo_root") \
                <(_memory_scan_codex "$repo_root") \
                <(_memory_scan_copilot "$repo_root")
            ;;
        *)
            echo -e "${RED}Error: unsupported memory scan source '$source'${NC}" >&2
            return 1
            ;;
    esac
}

# A source imported before with other content (wv-99990b). Prints one
# "id|mem_status" row per live import (candidate or active) of the same source:
# the file for Claude, the DB row's path and thread for Codex. A second argument,
# even an empty one, keys on the thread as well.
_memory_earlier_imports() {
    local path_sql session_clause=""
    path_sql=$(sql_escape "$1")
    if [ "$#" -ge 2 ]; then
        session_clause="AND COALESCE(json_extract(metadata,'\$.source_session'),'')='$(sql_escape "$2")'"
    fi
    db_query "SELECT id || '|' || COALESCE(json_extract(metadata,'\$.mem_status'),'active') FROM nodes
        WHERE $(wv_kind_sql) = 'memory' AND json_extract(metadata,'\$.source_path')='$path_sql' $session_clause
          AND COALESCE(json_extract(metadata,'\$.mem_status'),'active') IN ('candidate','active')
        ORDER BY created_at, id;" 2>/dev/null
}

# _memory_revised_ids <rows> -- the active memories among earlier imports, one
# id per line: a new candidate names them so review revises the memory rather
# than promoting a second copy beside it.
_memory_revised_ids() {
    printf '%s\n' "$1" | awk -F'|' '$2 == "active" && $1 != "" {print $1}'
}

# _memory_supersede_earlier <new-id> <rows> -- supersedes the earlier candidates
# so one source has one live candidate; prints one JSON line per superseded id.
_memory_supersede_earlier() {
    local new_id="$1" rows="$2" old_id old_status now
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    while IFS='|' read -r old_id old_status; do
        [ "$old_status" = candidate ] || continue
        _memory_patch_metadata "$old_id" "$(jq -nc --arg new "$new_id" --arg now "$now" \
            '{mem_status: "superseded", superseded_by: $new, superseded_at: $now, superseded_reason: "source changed"}')"
        jq -nc --arg old "$old_id" --arg new "$new_id" '{id: $old, superseded_by: $new}'
    done <<< "$rows"
}

# The import results grow with the source: one entry per memory file or Codex
# row. They are kept as JSON lines in files and read back with --slurpfile,
# never passed as an --argjson payload, which fails with E2BIG past 128 KiB
# (tests/test-argjson-payload.sh).
# Returns 1 when any source was refused for holding a credential (wv-320587).
_memory_import_report() {
    local acc="$1" format="$2" unit="$3"
    [ -f "$acc/refused" ] || : > "$acc/refused"
    if [ "$format" = "json" ]; then
        jq -n --slurpfile imported "$acc/imported" --slurpfile skipped "$acc/skipped" --slurpfile superseded "$acc/superseded" \
            --slurpfile refused "$acc/refused" \
            '{imported: $imported, count: ($imported | length),
              skipped: ([$skipped[] | select(.reason != "index")] | length),
              skipped_index: ([$skipped[] | select(.reason == "index")] | length),
              reshaped: [$skipped[] | .reshaped // empty],
              superseded: $superseded, refused: $refused}'
    else
        jq -r '"✗ Refused \(.source_path): holds a credential-shaped string"' "$acc/refused"
        jq -r '"✓ Imported \(.source_path) -> \(.id)"' "$acc/imported"
        jq -r '"↻ Superseded earlier import \(.id) -> \(.superseded_by) (source changed)"' "$acc/superseded"
        jq -r 'select(.reshaped) | "↻ Reshaped legacy import \(.reshaped) (frontmatter moved to the hook)"' "$acc/skipped"
        local n_skipped; n_skipped=$(jq -s '[.[] | select(.reason != "index")] | length' "$acc/skipped")
        [ "$n_skipped" -gt 0 ] && echo "⏭  Skipped $n_skipped already-imported $unit (source_hash match)"
    fi
    [ ! -s "$acc/refused" ]
}

# A Claude memory file is YAML frontmatter (name, description, metadata) and a
# body. The body is the memory and the description is its one-line hook. The
# import used to keep the frontmatter in the text and cut the body at 20 lines:
# index lines read '--- name: …', crystallize's overlap check matched on
# frontmatter words, and promoted memories lost their tails (wv-b3d2b6).
# Prints {name, hook, text}; text is the whole body on one line.
_memory_claude_file_parts() {
    awk '
        NR == 1 && $0 == "---" { fm = 1; next }
        fm && $0 == "---" { fm = 0; next }
        fm && /^name:/ { sub(/^name:[ \t]*/, ""); name = $0; next }
        fm && /^description:/ { sub(/^description:[ \t]*/, ""); desc = $0; next }
        fm || /^#/ || /^[ \t]*$/ || $0 == "---" { next }
        { body = body " " $0 }
        END { print name; print desc; print body }' "$1" \
    | jq -Rsc 'def unquote: if test("^\".*\"$") then .[1:-1] | gsub("\\\\\""; "\"")
                            elif test("^'"'"'.*'"'"'$") then .[1:-1] else . end;
               def squash: gsub("\\s+"; " ") | sub("^ "; "") | sub(" $"; "");
               split("\n") | {name: (.[0] | unquote), hook: (.[1] | unquote | squash), text: (.[2] | squash)}'
}

# An import made before wv-b3d2b6 still carries its frontmatter. When its file
# is unchanged (same source_hash) and its text was not edited since, rewrite
# the text and hook in place; prints the id it reshaped.
_memory_reshape_legacy_import() {
    local hash="$1" parts="$2" id text_sql
    id=$(db_query "SELECT id FROM nodes WHERE json_extract(metadata,'\$.source_hash')='$hash'
                     AND substr(text, 1, 4) = '--- ' LIMIT 1;" 2>/dev/null)
    [ -n "$id" ] || return 0
    text_sql=$(sql_escape "$(jq -r '.text' <<< "$parts")")
    [ -n "$text_sql" ] || return 0
    db_query "UPDATE nodes SET text='$text_sql', updated_at=CURRENT_TIMESTAMP WHERE id='$id';"
    _memory_patch_metadata "$id" "$(jq -c '{source_name: .name} + (if .hook != "" then {hook: .hook} else {} end)' <<< "$parts")"
    echo "$id"
}

_memory_import_claude_dir() {
    local path="$1" repo_root="$2" format="$3"
    if [ ! -d "$path" ]; then
        echo -e "${RED}Error: Claude memory import path not found: $path${NC}" >&2
        return 1
    fi
    wv_require_graph || return 1
    db_migrate_fts5 2>/dev/null || true

    local acc file parts text id hash metadata text_sql metadata_sql earlier reshaped
    acc=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || return 1
    : > "$acc/imported"; : > "$acc/skipped"; : > "$acc/superseded"; : > "$acc/refused"
    while IFS= read -r file; do
        [ -f "$file" ] || continue
        # MEMORY.md is Claude's index of the memory files, one line per file,
        # not a memory of its own; importing it made a candidate of the index
        # (wv-99990b).
        if [ "$(basename "$file")" = MEMORY.md ]; then
            jq -nc --arg path "$file" '{source_path: $path, reason: "index"}' >> "$acc/skipped"
            continue
        fi
        # A file holding a credential is refused, not imported (wv-320587);
        # the others still import and the command exits non-zero.
        if ! wv_credential_refuse_file "memory file $file" "$file"; then
            jq -nc --arg path "$file" '{source_path: $path}' >> "$acc/refused"
            continue
        fi
        parts=$(_memory_claude_file_parts "$file")
        text=$(jq -r '.text' <<< "$parts")
        [ -n "$text" ] || text=$(basename "$file")
        hash=$(_memory_file_hash "$file")
        # Idempotency: skip if a memory node with this source_hash already exists.
        if [ -n "$(db_query "SELECT 1 FROM nodes WHERE json_extract(metadata,'\$.source_hash')='$hash' LIMIT 1;" 2>/dev/null)" ]; then
            reshaped=$(_memory_reshape_legacy_import "$hash" "$parts")
            jq -nc --arg path "$file" --arg id "$reshaped" \
                '{source_path: $path, reason: "source_hash match"} + (if $id != "" then {reshaped: $id} else {} end)' >> "$acc/skipped"
            continue
        fi
        earlier=$(_memory_earlier_imports "$file")
        id=$(generate_id) || return 1
        metadata=$(jq -nc \
            --arg repo_root "$repo_root" \
            --arg source_path "$file" \
            --arg source_hash "$hash" \
            --arg revises "$(_memory_revised_ids "$earlier")" \
            --arg name "$(jq -r '.name' <<< "$parts")" \
            --arg hook "$(jq -r '.hook' <<< "$parts")" \
            '{
                type: "memory",
                node_kind: "memory",
                kind: "project",
                scope: "repo",
                mem_status: "candidate",
                source_agent: "claude",
                source_kind: "memory_file",
                source_path: $source_path,
                source_hash: $source_hash,
                repo_root: $repo_root,
                observed_at: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))
            } + ($revises | split("\n") | map(select(length > 0))
                 | if length > 0 then {revises: .} else {} end)
              + (if $name != "" then {source_name: $name} else {} end)
              + (if $hook != "" then {hook: $hook} else {} end)')
        text_sql=$(sql_escape "$text")
        metadata_sql=$(sql_escape "$metadata")
        db_query "INSERT INTO nodes (id, text, status, metadata) VALUES ('$id', '$text_sql', 'done', '$metadata_sql');"
        jq -nc --arg id "$id" --arg path "$file" '{id: $id, source_path: $path}' >> "$acc/imported"
        _memory_supersede_earlier "$id" "$earlier" >> "$acc/superseded"
    done < <(find "$path" -maxdepth 1 -type f -name "*.md" -print 2>/dev/null | sort)

    _memory_import_report "$acc" "$format" "file(s)"
    local rc=$?
    rm -rf "$acc"
    auto_sync_or_warn
    return "$rc"
}

_memory_import_codex() {
    local path="$1" repo_root="$2" format="$3"
    wv_require_graph || return 1
    db_migrate_fts5 2>/dev/null || true

    local observations
    observations=$(_memory_scan_codex "$repo_root") || return 1
    if [ -n "$path" ]; then
        observations=$(printf '%s\n' "$observations" | jq --arg path "$path" '[.[] | select(.source_path == $path)]')
    fi

    local acc obs text source_path source_session hash id metadata text_sql metadata_sql earlier
    acc=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || return 1
    : > "$acc/imported"; : > "$acc/skipped"; : > "$acc/superseded"; : > "$acc/refused"
    while IFS= read -r obs; do
        [ -n "$obs" ] || continue
        text=$(printf '%s\n' "$obs" | jq -r '.excerpt // empty' | head -20 | tr '\n' ' ' | sed 's/[[:space:]][[:space:]]*/ /g; s/^ //; s/ $//')
        [ -n "$text" ] || continue
        source_path=$(printf '%s\n' "$obs" | jq -r '.source_path // ""')
        if ! wv_credential_refuse "codex memory row $source_path" "$obs"; then  # wv-320587
            jq -nc --arg path "$source_path" '{source_path: $path}' >> "$acc/refused"
            continue
        fi
        source_session=$(printf '%s\n' "$obs" | jq -r '.source_session // ""')
        hash=$(printf '%s' "$repo_root|$source_path|$source_session|$text" | sha256sum | awk '{print $1}')
        # Idempotency: skip if a memory node with this source_hash already exists.
        if [ -n "$(db_query "SELECT 1 FROM nodes WHERE json_extract(metadata,'\$.source_hash')='$hash' LIMIT 1;" 2>/dev/null)" ]; then
            jq -nc --arg path "$source_path" '{source_path: $path, reason: "source_hash match"}' >> "$acc/skipped"
            continue
        fi
        # A thread whose output Codex rewrote: same row path and thread.
        earlier=$(_memory_earlier_imports "$source_path" "$source_session")
        id=$(generate_id) || return 1
        metadata=$(jq -nc \
            --arg repo_root "$repo_root" \
            --arg source_path "$source_path" \
            --arg source_session "$source_session" \
            --arg source_hash "$hash" \
            --arg revises "$(_memory_revised_ids "$earlier")" \
            '{
                type: "memory",
                node_kind: "memory",
                kind: "project",
                scope: "repo",
                mem_status: "candidate",
                source_agent: "codex",
                source_kind: "memory_db",
                source_path: $source_path,
                source_session: $source_session,
                source_hash: $source_hash,
                repo_root: $repo_root,
                observed_at: (now | strftime("%Y-%m-%dT%H:%M:%SZ"))
            } + ($revises | split("\n") | map(select(length > 0))
                 | if length > 0 then {revises: .} else {} end)')
        text_sql=$(sql_escape "$text")
        metadata_sql=$(sql_escape "$metadata")
        db_query "INSERT INTO nodes (id, text, status, metadata) VALUES ('$id', '$text_sql', 'done', '$metadata_sql');"
        jq -nc --arg id "$id" --arg path "$source_path" --arg session "$source_session" \
            '{id: $id, source_path: $path, source_session: $session}' >> "$acc/imported"
        _memory_supersede_earlier "$id" "$earlier" >> "$acc/superseded"
    done < <(printf '%s\n' "$observations" | jq -c '.[] | select(.source_agent == "codex" and .source_kind == "memory_db")')

    _memory_import_report "$acc" "$format" "row(s)"
    local rc=$?
    rm -rf "$acc"
    auto_sync_or_warn
    return "$rc"
}

# ── S4 crystallization ───────────────────────────────────────────────────────
# Group candidate memory, deduplicate, verify references, mark stale/superseded/
# contradicted, and promote reviewed candidates. Conservative + deterministic:
# fuzzy (FTS) overlap is reported only; status changes come from deterministic
# signals (exact source_hash, missing path/flag, explicit reviewed flag).

_memory_candidates_json() {
    db_query_json_v2 "
        SELECT id, text, metadata
        FROM nodes
        WHERE $(wv_kind_sql) = 'memory'
          AND json_extract(metadata, '\$.mem_status') = 'candidate'
        ORDER BY created_at ASC, id ASC;
    "
}

# Up to 3 FTS terms (>4 chars), sanitized for fts5 MATCH. Reuses the wv-done
# learning-overlap extraction so dedup behaves consistently across surfaces.
# Terms are taken positionally (first three words over four characters) and
# AND-ed by FTS5. Selecting the LONGEST words instead was tried and reverted:
# it optimises for distinctiveness within one memory, but dedup needs terms
# likely to appear in BOTH records, and the change silently stopped detecting a
# genuine opposite-polarity contradiction whose shared vocabulary sat early in
# each text. The false-positive guards live in the caller instead.
_memory_fts_terms() {
    echo "$1" | tr -cs '[:alnum:]' ' ' \
        | awk '{for(i=1;i<=NF;i++) if(length($i)>4){print $i;c++;if(c>=3)exit}}' \
        | sed 's/[(){}*:^~"]//g' | tr '\n' ' '
}

# Sets _cr_dup_id, _cr_dup_kind, _cr_contradicts for one candidate.
# Tier 1 (deterministic): exact source_hash collision with another memory node.
# Tier 2 (fuzzy): FTS overlap vs learnings/findings/active memory; opposite
# polarity flags a contradiction.
_memory_crystallize_dedup_one() {
    local id="$1" text="$2" hash="$3"
    _cr_dup_id=""; _cr_dup_kind=""; _cr_contradicts=""
    if [ -n "$hash" ] && [ "$hash" != "null" ]; then
        # Only an EARLIER-INSERTED same-hash node supersedes this one (rowid is
        # monotonic with insertion; created_at ties at second granularity and id
        # is random) so identical re-imports collapse onto the first, never mutually.
        local hmatch
        hmatch=$(db_query "
            SELECT n2.id FROM nodes n2, nodes self
            WHERE self.id = '$id' AND n2.id != self.id
              AND $(wv_kind_sql n2)='memory'
              AND json_extract(n2.metadata,'\$.source_hash')='$hash'
              AND n2.rowid < self.rowid
            LIMIT 1;" 2>/dev/null || true)
        if [ -n "$hmatch" ]; then
            _cr_dup_id="$hmatch"; _cr_dup_kind="source_hash"
            return 0
        fi
    fi
    local terms term_count
    terms=$(_memory_fts_terms "$text")
    term_count=$(printf '%s\n' "$terms" | tr ' ' '\n' | grep -c '[^[:space:]]' || true)
    # Terms are AND-ed by FTS5, so three of them is a real conjunction while one
    # or two is close to a single shared noun -- exactly the "shares only the
    # site name" false merge the finding recorded. Below three, propose nothing.
    if [ -z "$terms" ] || [ "${term_count:-0}" -lt 3 ]; then
        return 0
    fi
    # Carry the candidate's own memory kind into the comparison: a feedback note
    # and a project note that happen to share vocabulary are not the same entry,
    # and proposing a merge across them misfiles the one a reader goes looking
    # for. Kind is only compared against other MEMORY nodes; a learning or
    # finding is a different class of record and is matched on terms alone.
    local cand_kind
    cand_kind=$(db_query "SELECT COALESCE(json_extract(metadata,'\$.kind'),'') FROM nodes WHERE id='$id';" 2>/dev/null || true)
    local cand_kind_esc
    cand_kind_esc=$(printf '%s' "$cand_kind" | sed "s/'/''/g")
    local fmatch
    # ORDER BY rank (bm25) so the proposal is the BEST match and is stable --
    # a bare LIMIT 1 returned whichever row SQLite produced first, so the same
    # candidate could name a different target between runs.
    fmatch=$(db_query "
        SELECT f.id FROM nodes_fts f
        JOIN nodes n ON n.id = f.id
        WHERE nodes_fts MATCH '$terms'
          AND f.id != '$id'
          AND ( json_extract(n.metadata,'\$.learning') IS NOT NULL
                OR $(wv_kind_sql n)='finding'
                OR ( $(wv_kind_sql n)='memory'
                     AND COALESCE(json_extract(n.metadata,'\$.mem_status'),'active')='active'
                     AND COALESCE(json_extract(n.metadata,'\$.kind'),'') = '$cand_kind_esc' ) )
        ORDER BY rank
        LIMIT 1;" 2>/dev/null || true)
    if [ -n "$fmatch" ]; then
        _cr_dup_id="$fmatch"; _cr_dup_kind="fts_overlap"
        local other npol opol
        # The opposing claim lives in metadata.learning (learnings/findings) or in
        # the node text column (remember/import memory). Prefer learning, fall back.
        other=$(db_query_json "SELECT text, metadata FROM nodes WHERE id='$fmatch';" 2>/dev/null \
            | jq -r '.[0] | (try (.metadata | fromjson | .learning) catch null) as $l
                     | (if $l and ($l | length) > 0 then $l else (.text // "") end)' 2>/dev/null || echo "")
        npol=$(_done_polarity "$text")
        opol=$(_done_polarity "$other")
        # A closed finding for the pair is a resolved review: the claims were
        # read side by side and found compatible, so it no longer holds the
        # candidate back (wv-b3d2b6).
        if [ "$npol" != "0" ] && [ "$opol" != "0" ] && [ "$npol" != "$opol" ] \
            && [ "$(_memory_contradiction_finding "$id" "$fmatch" closed)" = "" ]; then
            _cr_contradicts="$fmatch"
        fi
    fi
    return 0
}

# Sets _cr_stale_reason for one candidate (mark-only, never deletes). Verifies
# file-path tokens exist under the repo and that referenced --flags appear in the
# live command surface. Static lookup only — no command execution.
#
# Conservative path detection: a token only counts as a repo-path reference if it
# has BOTH a path separator AND a known source extension. This skips prose slash-
# phrases ("offset/limit", "commit/sync/push", "read/write") and bare basename
# mentions ("wv-config.sh") that real memory text is full of. Existence is checked
# repo-wide by basename so a moved/relocated file is not falsely marked stale —
# only flag when confident it is a path AND confident it is absent.
_memory_crystallize_verify_one() {
    local text="$1" repo_root="$2"
    _cr_stale_reason=""
    local tok base
    for tok in $(echo "$text" | grep -oE '[A-Za-z0-9_.-]+/[A-Za-z0-9_./-]*\.(sh|md|py|json|sql|ya?ml|toml|cfg|txt|db)' 2>/dev/null || true); do
        tok="${tok%[.,;:]}"
        base="${tok##*/}"
        [ -n "$base" ] || continue
        if [ ! -e "$repo_root/$tok" ] && [ ! -e "$tok" ] \
           && [ -z "$(find "$repo_root" -name "$base" -not -path '*/.git/*' -print -quit 2>/dev/null)" ]; then
            _cr_stale_reason="missing path: $tok"
            return 0
        fi
    done
    # Flags are only checked when they sit on a line that also invokes `wv`.
    # A memory quoting `uv sync --all-extras` or the gcloud installer's
    # --path-update is describing ANOTHER tool, and marking it stale because wv
    # has no such flag is a false positive that demotes a correct memory
    # (Finding E mechanism 1).
    #
    # Resolution is against WV_LIB_DIR -- wv's own code, wherever it is
    # installed -- not $repo_root/scripts. That directory only holds wv's
    # source when the repository being crystallized IS memory-system; in any
    # consumer repo it holds that project's scripts, so EVERY wv flag read as
    # unknown and every memory quoting a wv command was marked stale.
    local _cr_flag_surface="${WV_LIB_DIR:-}"
    if [ ! -d "$_cr_flag_surface" ]; then
        _cr_flag_surface="$repo_root/scripts"
    fi
    local flag wv_lines
    wv_lines=$(printf '%s\n' "$text" | grep -E '(^|[^a-zA-Z0-9_-])wv[ 	]' || true)
    if [ -n "$wv_lines" ]; then
        for flag in $(printf '%s\n' "$wv_lines" | grep -oE '\-\-[a-z][a-z-]+' | sort -u || true); do
            if ! grep -rqF -- "$flag" "$_cr_flag_surface" 2>/dev/null; then
                _cr_stale_reason="unknown flag: $flag"
                return 0
            fi
        done
    fi
    return 0
}

# Write a metadata patch onto a node (merges keys, re-escapes once).
_memory_patch_metadata() {
    local id="$1" patch="$2" merged msql
    merged=$(db_query_json "SELECT metadata FROM nodes WHERE id='$id';" 2>/dev/null \
        | jq -c --argjson patch "$patch" '(.[0].metadata // "{}" | fromjson) * $patch')
    msql=$(sql_escape "$merged")
    db_query "UPDATE nodes SET metadata='$msql', updated_at=CURRENT_TIMESTAMP WHERE id='$id';"
}

# Record a semantic edge between two memory/finding nodes (registered types only).
# edges.context is JSON for every writer: readers apply json() to it, and a
# plain string made the E5 causal identity query fail (wv-031d08).
_memory_crystallize_edge() {
    local source="$1" target="$2" type="$3" context_sql
    # A supersedes edge runs old -> new, so its sentence reads target-first
    # ("<new> supersedes <old>"), as wv remember --supersedes words it.
    context_sql=$(sql_escape "$(jq -nc --arg s "$source" --arg t "$target" --arg ty "$type" \
        '{summary: (if $ty == "supersedes" then ($t + " supersedes " + $s) else ($s + " " + $ty + " " + $t) end),
          source: "wv memory crystallize"}')")
    db_query "INSERT OR IGNORE INTO edges (source, target, type, weight, context, created_at)
        VALUES ('$source', '$target', '$type', 1.0, '$context_sql', CURRENT_TIMESTAMP);" 2>/dev/null || true
}

# _memory_contradiction_finding <cand> <other> open|closed -- prints the id of the
# contradiction finding filed for the pair in that state, if any.
_memory_contradiction_finding() {
    local state_sql="status != 'done'"
    [ "$3" = closed ] && state_sql="status = 'done'"
    db_query "SELECT id FROM nodes WHERE $state_sql
                AND json_extract(metadata,'\$.finding.violation_type') = 'memory_contradiction'
                AND json_extract(metadata,'\$.finding.root_cause') = 'candidate memory $1 contradicts $2'
              LIMIT 1;" 2>/dev/null || true
}

# Create a finding node for an unresolved contradiction between a candidate and
# an existing memory/learning/finding.
_memory_crystallize_finding() {
    local cand="$1" other="$2" id metadata text_sql metadata_sql
    # One finding per pair: every --apply-reviewed run used to file another
    # (wv-b3d2b6).
    id=$(_memory_contradiction_finding "$cand" "$other" open)
    if [ -n "$id" ]; then echo "$id"; return 0; fi
    id=$(generate_id) || return 1
    metadata=$(jq -nc --arg cand "$cand" --arg other "$other" \
        '{
            type: "finding",
            node_kind: "finding",
            finding: {
                violation_type: "memory_contradiction",
                root_cause: ("candidate memory " + $cand + " contradicts " + $other),
                proposed_fix: "review both claims; supersede or correct the stale one before promotion",
                confidence: "low",
                fixable: false
            }
        }')
    text_sql=$(sql_escape "Finding: candidate memory $cand contradicts $other (opposite polarity)")
    metadata_sql=$(sql_escape "$metadata")
    db_query "INSERT INTO nodes (id, text, status, metadata) VALUES ('$id', '$text_sql', 'todo', '$metadata_sql');"
    _memory_crystallize_edge "$cand" "$other" "contradicts"
    echo "$id"
}

# ── Exposure (wv-287b39) ─────────────────────────────────────────────────────
# metadata.exposure: "rendered" (the default, also when absent) or "graph-only".
# A graph-only memory is left out of every rendered surface (_memory_index_entries)
# and stays in graph recall. Nothing sets it implicitly: an existing memory leaves
# the projections only through an applied review verdict (--verdict=exposure),
# which records who chose it, when and why; a new one may be captured graph-only.
_memory_exposure_valid() {
    case "$1" in
        rendered|graph-only) return 0 ;;
    esac
    echo -e "${RED}Error: exposure must be rendered or graph-only, got '$1'${NC}" >&2
    return 1
}

# wv memory exposure <id> [--json]: show one memory's exposure and, when a
# review verdict set it, who chose it, when and why. Changing it is a review
# verdict (wv memory review <id> --verdict=exposure), never a direct write:
# what the projections deliver changes only through a recorded decision.
_memory_exposure_command() {
    local id="" format="text" arg
    for arg in "$@"; do
        case "$arg" in
            --json) format="json" ;;
            --help|-h) _memory_usage; return 0 ;;
            --*)
                echo -e "${RED}Error: unknown option $arg${NC}" >&2
                _memory_usage
                return 1
                ;;
            *)
                if [ -z "$id" ]; then id="$arg"
                else
                    echo -e "${RED}Error: wv memory exposure only shows; change it with: wv memory review $id --verdict=exposure --exposure=$arg --reason=TEXT${NC}" >&2
                    return 1
                fi
                ;;
        esac
    done
    if [ -z "$id" ] || ! validate_id "$id" 2>/dev/null; then
        echo -e "${RED}Error: wv memory exposure needs a memory id${NC}" >&2
        _memory_usage
        return 1
    fi
    wv_require_graph || return 1
    local meta
    meta=$(db_query_json "SELECT metadata FROM nodes WHERE id='$id';" 2>/dev/null \
        | jq -c '.[0].metadata // empty | fromjson' 2>/dev/null || true)
    if [ -z "$meta" ] || [ "$(jq -r '.node_kind // .type // ""' <<< "$meta")" != "memory" ]; then
        echo -e "${RED}Error: $id is not a memory node${NC}" >&2
        return 1
    fi
    if [ "$format" = "json" ]; then
        jq -c --arg id "$id" '{id: $id, exposure: (.exposure // "rendered"),
            by: (.exposure_by // null), at: (.exposure_at // null), reason: (.exposure_reason // null)}' <<< "$meta"
    else
        jq -r --arg id "$id" '"\($id) exposure: \(.exposure // "rendered")"
            + (if .exposure_at then " (set \(.exposure_at) by \(.exposure_by // "unknown"): \(.exposure_reason // "")"  + ")" else "" end)' <<< "$meta"
    fi
}

cmd_remember() {
    local text=""
    local kind="project"
    local scope="repo"
    local source_agent=""
    local format="text"
    local supersedes=""
    local exposure=""

    while [ $# -gt 0 ]; do
        case "$1" in
            --kind=*) kind="${1#*=}" ;;
            --exposure=*) exposure="${1#*=}" ;;
            --supersedes=*) supersedes="${1#*=}" ;;
            --scope=*) scope="${1#*=}" ;;
            --source-agent=*) source_agent="${1#*=}" ;;
            --json) format="json" ;;
            --help|-h)
                _memory_usage
                return 0
                ;;
            --*)
                echo -e "${RED}Error: unknown option $1${NC}" >&2
                _memory_usage
                return 1
                ;;
            *)
                if [ -z "$text" ]; then
                    text="$1"
                else
                    text="$text $1"
                fi
                ;;
        esac
        shift
    done

    if [ -z "$text" ]; then
        echo -e "${RED}Error: memory text required${NC}" >&2
        _memory_usage
        return 1
    fi

    if [ -n "$exposure" ] && ! _memory_exposure_valid "$exposure"; then
        return 1
    fi

    if [ -z "$source_agent" ]; then
        source_agent=$(_memory_operating_agent)
    fi

    wv_require_graph || return 1
    db_migrate_fts5 2>/dev/null || true

    # --supersedes=<id> (wv-ffaf3e): a changed claim is a new memory, never an
    # edit. The old one is kept as mem_status=superseded with superseded_by, a
    # tombstone pointing at its successor; render shows only active memory.
    # Only an active memory can be superseded, so a chain has one live head.
    local old_meta=""
    if [ -n "$supersedes" ]; then
        if ! validate_id "$supersedes" 2>/dev/null; then
            echo -e "${RED}Error: --supersedes needs a node id, got '$supersedes'${NC}" >&2
            return 1
        fi
        old_meta=$(db_query_json "SELECT metadata FROM nodes WHERE id='$supersedes';" 2>/dev/null \
            | jq -c '.[0].metadata // empty | fromjson' 2>/dev/null || true)
        if [ -z "$old_meta" ] || [ "$(jq -r '.node_kind // .type // ""' <<< "$old_meta")" != "memory" ]; then
            echo -e "${RED}Error: $supersedes is not a memory node${NC}" >&2
            return 1
        fi
        if [ "$(jq -r '.mem_status // "active"' <<< "$old_meta")" != "active" ]; then
            echo -e "${RED}Error: $supersedes is $(jq -r '.mem_status' <<< "$old_meta"), not active; supersede the live memory in its chain${NC}" >&2
            return 1
        fi
        # A changed claim keeps where its predecessor was shown unless the
        # caller says otherwise: superseding must not move a memory into or
        # out of the projections as a side effect (wv-287b39).
        [ -n "$exposure" ] || exposure=$(jq -r '.exposure // ""' <<< "$old_meta")
    fi

    local id metadata text_sql metadata_sql now
    id=$(generate_id) || return 1
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    metadata=$(jq -nc \
        --arg kind "$kind" \
        --arg scope "$scope" \
        --arg source_agent "$source_agent" \
        --arg now "$now" \
        --arg supersedes "$supersedes" \
        --arg exposure "$exposure" \
        '{
            type: "memory",
            node_kind: "memory",
            kind: $kind,
            scope: $scope,
            mem_status: "active",
            source_agent: $source_agent,
            source_kind: "remember",
            verified_at: $now
        } + (if $supersedes != "" then {supersedes: $supersedes} else {} end)
          + (if $exposure != "" then {exposure: $exposure} else {} end)')
    text_sql=$(sql_escape "$text")
    metadata_sql=$(sql_escape "$metadata")

    if [ -z "$supersedes" ]; then
        db_query "INSERT INTO nodes (id, text, status, metadata) VALUES ('$id', '$text_sql', 'done', '$metadata_sql');" || return 1
    else
        # One transaction: successor, edge and tombstone land together or not
        # at all. Edge direction follows the registry: target supersedes source.
        local old_sql edge_context_sql
        old_sql=$(sql_escape "$(jq -c --arg new "$id" --arg now "$now" \
            '. + {mem_status: "superseded", superseded_by: $new, superseded_at: $now}' <<< "$old_meta")")
        # JSON like every other edge writer (wv-031d08).
        edge_context_sql=$(sql_escape "$(jq -nc --arg old "$supersedes" --arg new "$id" \
            '{summary: ($new + " supersedes " + $old), source: "wv remember --supersedes"}')")
        db_query "BEGIN IMMEDIATE;
            INSERT INTO nodes (id, text, status, metadata) VALUES ('$id', '$text_sql', 'done', '$metadata_sql');
            INSERT OR IGNORE INTO edges (source, target, type, weight, context, created_at)
                VALUES ('$supersedes', '$id', 'supersedes', 1.0, '$edge_context_sql', CURRENT_TIMESTAMP);
            UPDATE nodes SET metadata='$old_sql', updated_at=CURRENT_TIMESTAMP WHERE id='$supersedes';
            COMMIT;" || return 1
    fi

    if [ "$format" = "json" ]; then
        db_query_json_v2 "SELECT id, text, status, metadata FROM nodes WHERE id='$id';" | jq '.[0]'
    else
        echo -e "${GREEN}✓${NC} Remembered $id${supersedes:+ (supersedes $supersedes)}"
    fi

    auto_sync_or_warn
}

# ── Review (wv-de2e83) ───────────────────────────────────────────────────────
# A reviewer's verdict on a candidate memory, and its application. Promotion
# reads metadata.reviewed, which no command set, so none of 106 imported
# candidates ever became active (wv-5408a3). Recording a verdict sets only
# metadata.review: crystallize --apply-reviewed promotes any reviewed keep
# candidate, so reviewed is written by --apply, never by the verdict itself.
#   promote  apply sets reviewed; crystallize's own checks still run before
#            the candidate turns active
#   merge    the substance belongs in an existing active memory: apply
#            supersedes the candidate onto it and lists it in the target's
#            merge_from, which marks the target's text for amendment
#   reject   apply retires the candidate (mem_status=rejected) with the reason
#   verify   a claim to check first: apply leaves it a candidate
#   graduate the one verdict on an ACTIVE memory (wv-a8f91e): --target names
#            the repository surface that now carries the lesson; apply checks
#            the target again and sets mem_status=graduated with graduated_to,
#            which drops the memory from every projection but not from recall
#   exposure the other verdict on an ACTIVE memory (wv-287b39): --exposure=
#            graph-only|rendered; apply sets metadata.exposure and records
#            who chose it, when and why (exposure_by/_at/_reason), so a memory
#            leaves or rejoins the projections only through a recorded verdict
_MEMORY_REVIEW_VERDICTS="promote merge reject verify graduate exposure"

_memory_review_command() {
    local id="" verdict="" reason="" target="" exposure="" apply=false dry=false format="text"
    while [ $# -gt 0 ]; do
        case "$1" in
            --verdict=*) verdict="${1#*=}" ;;
            --exposure=*) exposure="${1#*=}" ;;
            --reason=*) reason="${1#*=}" ;;
            --target=*) target="${1#*=}" ;;
            --apply) apply=true ;;
            --dry-run) dry=true ;;
            --json) format="json" ;;
            --help|-h) _memory_usage; return 0 ;;
            -*) echo -e "${RED}Error: unknown option $1${NC}" >&2; _memory_usage; return 1 ;;
            *)
                if [ -n "$id" ]; then
                    echo -e "${RED}Error: one memory id per review${NC}" >&2
                    return 1
                fi
                id="$1"
                ;;
        esac
        shift
    done
    wv_require_graph || return 1

    if [ "$apply" = true ]; then
        if [ -n "$id$verdict$reason$target$exposure" ]; then
            echo -e "${RED}Error: --apply applies the recorded verdicts; it takes no id, verdict, reason, target or exposure${NC}" >&2
            return 1
        fi
        _memory_review_apply "$dry" "$format"
        return
    fi
    if [ "$dry" = true ]; then
        echo -e "${RED}Error: --dry-run goes with --apply${NC}" >&2
        return 1
    fi

    validate_id "$id" || return 1
    case " $_MEMORY_REVIEW_VERDICTS " in
        *" $verdict "*) ;;
        *) echo -e "${RED}Error: --verdict must be one of: ${_MEMORY_REVIEW_VERDICTS// /, }${NC}" >&2; return 1 ;;
    esac
    if [ -z "${reason//[[:space:]]/}" ]; then
        echo -e "${RED}Error: --reason is required: a verdict without its reason cannot be checked later${NC}" >&2
        return 1
    fi
    local meta
    meta=$(db_query_json "SELECT metadata FROM nodes WHERE id='$id' AND $(wv_kind_sql) = 'memory';" 2>/dev/null \
        | jq -c '.[0].metadata // empty | fromjson? // empty')
    if [ -z "$meta" ]; then
        echo -e "${RED}Error: $id is not a memory node${NC}" >&2
        return 1
    fi
    local mem_status reviewable=candidate
    mem_status=$(jq -r '.mem_status // "active"' <<< "$meta")
    case "$verdict" in graduate|exposure) reviewable=active ;; esac
    if [ "$mem_status" != "$reviewable" ]; then
        echo -e "${RED}Error: $id is $mem_status, not $reviewable; --verdict=$verdict applies to $reviewable memories${NC}" >&2
        return 1
    fi
    # A memory promoted by review turns active with its verdict applied, and may
    # graduate later: that earlier review does not block this one.
    if [ "$reviewable" != active ] && [ "$(jq -r '.review.applied // false' <<< "$meta")" = true ]; then
        echo -e "${RED}Error: $id's verdict was already applied${NC}" >&2
        return 1
    fi
    if [ "$verdict" = merge ]; then
        validate_id "$target" || return 1
        if [ "$target" = "$id" ] || [ -z "$(db_query "SELECT 1 FROM nodes WHERE id='$target' AND $(wv_kind_sql) = 'memory'
                AND COALESCE(json_extract(metadata,'\$.mem_status'),'active') = 'active';" 2>/dev/null)" ]; then
            echo -e "${RED}Error: --target must be another active memory; $target is not${NC}" >&2
            return 1
        fi
    elif [ "$verdict" = graduate ]; then
        target=$(_memory_graduate_target "$target") || return 1
    elif [ -n "$target" ]; then
        echo -e "${RED}Error: --target goes with --verdict=merge or --verdict=graduate${NC}" >&2
        return 1
    fi
    if [ "$verdict" = exposure ]; then
        _memory_exposure_valid "$exposure" || return 1
        if [ "$exposure" = "$(jq -r '.exposure // "rendered"' <<< "$meta")" ]; then
            echo -e "${RED}Error: $id is already $exposure${NC}" >&2
            return 1
        fi
    elif [ -n "$exposure" ]; then
        echo -e "${RED}Error: --exposure goes with --verdict=exposure${NC}" >&2
        return 1
    fi

    local patch
    patch=$(jq -nc --arg v "$verdict" --arg r "$reason" --arg t "$target" --arg e "$exposure" \
        --arg by "$(resolve_agent_id 2>/dev/null || echo unknown)" --arg at "$(date -u +%Y-%m-%dT%H:%M:%SZ)" \
        '{review: ({verdict: $v, reason: $r, by: $by, at: $at, applied: false}
            + (if $t == "" then {} else {target: $t} end)
            + (if $e == "" then {} else {exposure: $e} end))}')
    # Replace the review object whole: a merge into the old one would keep a
    # stale target after a change of verdict.
    _memory_patch_metadata "$id" '{"review": null}'
    _memory_patch_metadata "$id" "$patch"
    if [ "$format" = json ]; then
        jq -c --arg id "$id" '{id: $id} + .' <<< "$patch"
    else
        echo "✓ Recorded $verdict for $id${target:+ -> $target}${exposure:+ -> $exposure}; apply with: wv memory review --apply"
    fi
    auto_sync_or_warn
}

# _memory_review_apply <dry-run true|false> <format>
_memory_review_apply() {
    local dry="$1" format="$2" acc row cid verdict reason target now status merge_from why
    acc=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || return 1
    : > "$acc/results"
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)
    local rows=()
    mapfile -t rows < <(db_query_json "SELECT id, metadata FROM nodes
            WHERE $(wv_kind_sql) = 'memory'
              AND (json_extract(metadata,'\$.mem_status') = 'candidate'
                   OR (COALESCE(json_extract(metadata,'\$.mem_status'),'active') = 'active'
                       AND json_extract(metadata,'\$.review.verdict') IN ('graduate', 'exposure')))
              AND json_extract(metadata,'\$.review.verdict') IS NOT NULL
              AND COALESCE(json_extract(metadata,'\$.review.applied'), 0) = 0
            ORDER BY id;" 2>/dev/null \
        | jq -r '.[] | (.metadata | fromjson? // {}) as $m | [.id, $m.review.verdict, ($m.review.reason // "" | gsub("\t";" ")), ($m.review.target // $m.review.exposure // "")] | @tsv')
    for row in "${rows[@]}"; do
        IFS=$'\t' read -r cid verdict reason target <<< "$row"
        [ -n "$cid" ] || continue
        status="applied"
        case "$verdict" in
            promote)
                [ "$dry" = true ] || _memory_patch_metadata "$cid" "$(jq -nc --arg t "$now" \
                    '{reviewed: true, review: {applied: true, applied_at: $t}}')"
                ;;
            merge)
                if [ -z "$(db_query "SELECT 1 FROM nodes WHERE id='$target' AND $(wv_kind_sql) = 'memory'
                        AND COALESCE(json_extract(metadata,'\$.mem_status'),'active') = 'active';" 2>/dev/null)" ]; then
                    status="refused: target $target is no longer an active memory; review again"
                elif [ "$dry" != true ]; then
                    _memory_patch_metadata "$cid" "$(jq -nc --arg s "$target" --arg t "$now" \
                        '{mem_status: "superseded", superseded_by: $s, superseded_at: $t, superseded_reason: "merged by review", review: {applied: true, applied_at: $t}}')"
                    _memory_crystallize_edge "$cid" "$target" "supersedes"
                    merge_from=$(db_query_json "SELECT metadata FROM nodes WHERE id='$target';" 2>/dev/null \
                        | jq -c --arg c "$cid" '{merge_from: ((.[0].metadata | fromjson? // {}) | (.merge_from // []) + [$c] | unique)}')
                    _memory_patch_metadata "$target" "$merge_from"
                fi
                ;;
            reject)
                [ "$dry" = true ] || _memory_patch_metadata "$cid" "$(jq -nc --arg r "$reason" --arg t "$now" \
                    '{mem_status: "rejected", rejected_reason: $r, rejected_at: $t, review: {applied: true, applied_at: $t}}')"
                ;;
            graduate)
                # The target was checked when recorded; it may have moved or
                # stopped parsing since.
                if ! why=$(_memory_graduate_target "$target" 2>&1 >/dev/null); then
                    status="refused: ${why#Error: }; review again"
                elif [ "$dry" != true ]; then
                    _memory_patch_metadata "$cid" "$(jq -nc --arg g "$target" --arg r "$reason" --arg t "$now" \
                        '{mem_status: "graduated", graduated_to: $g, graduated_reason: $r, graduated_at: $t, review: {applied: true, applied_at: $t}}')"
                fi
                ;;
            exposure)
                # target carries the exposure value (see the row query). The
                # receipt fields outlive the review object a later verdict replaces.
                if ! _memory_exposure_valid "$target" 2>/dev/null; then
                    status="refused: unknown exposure '$target'; review again"
                elif [ "$dry" != true ]; then
                    _memory_patch_metadata "$cid" "$(db_query_json "SELECT metadata FROM nodes WHERE id='$cid';" 2>/dev/null \
                        | jq -c --arg e "$target" --arg r "$reason" --arg t "$now" \
                            '(.[0].metadata | fromjson? // {}) as $m
                            | {exposure: $e, exposure_reason: $r, exposure_at: $t, exposure_by: ($m.review.by // "unknown"),
                               review: {applied: true, applied_at: $t}}')"
                fi
                ;;
            verify)
                status="pending: verify the claim, then record promote, merge or reject"
                ;;
            *)
                status="refused: unknown verdict $verdict"
                ;;
        esac
        jq -nc --arg id "$cid" --arg v "$verdict" --arg t "$target" --arg s "$status" \
            '{id: $id, verdict: $v, status: $s} + (if $t == "" then {} else {target: $t} end)' >> "$acc/results"
    done

    if [ "$format" = json ]; then
        jq -s --arg mode "$([ "$dry" = true ] && echo dry-run || echo apply)" \
            '{mode: $mode, results: ., applied: ([.[] | select(.status == "applied")] | length),
              pending: ([.[] | select(.status | startswith("pending"))] | length),
              refused: ([.[] | select(.status | startswith("refused"))] | length)}' "$acc/results"
    else
        jq -r '"\(.verdict)\t\(.id)\(if .target then " -> " + .target else "" end)\t\(.status)"' "$acc/results"
        jq -rs --arg dry "$dry" '"\(length) verdict(s)\(if $dry == "true" then " (dry run, nothing written)" else "" end); merge targets to amend: \([.[] | select(.verdict == "merge" and .status == "applied") | .target] | unique | join(", ") | if . == "" then "none" else . end)"' "$acc/results"
    fi
    rm -rf "$acc"
    [ "$dry" = true ] || auto_sync_or_warn
}

# wv memory crystallize, moved out of cmd_memory unchanged (wv-de2e83 kept
# cmd_memory under the shell complexity limit).
_memory_crystallize_command() {
    local mode="dry-run"
    local format="text"
    local repo_root
    repo_root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) mode="dry-run" ;;
            --apply-reviewed) mode="apply-reviewed" ;;
            --repo-root=*) repo_root="${1#*=}" ;;
            --json) format="json" ;;
            --help|-h)
                _memory_usage
                return 0
                ;;
            *)
                echo -e "${RED}Error: unknown option $1${NC}" >&2
                _memory_usage
                return 1
                ;;
        esac
        shift
    done
    wv_require_graph || return 1
    db_migrate_fts5 2>/dev/null || true

    local candidates report='[]'
    local cid ctext chash creviewed action now
    candidates=$(_memory_candidates_json)
    now=$(date -u +%Y-%m-%dT%H:%M:%SZ)

    # Read candidate rows into an array first so the db_query/sqlite3 calls
    # inside the loop body cannot consume the feeding fd (1-iteration bug).
    local cand_rows=() line
    mapfile -t cand_rows < <(printf '%s' "$candidates" | jq -r '.[] | [.id, (.text // "" | gsub("\t";" ")), (.metadata.source_hash // ""), ((.metadata.reviewed // false) | tostring)] | @tsv')
    for line in "${cand_rows[@]}"; do
        IFS=$'\t' read -r cid ctext chash creviewed <<<"$line"
        [ -n "$cid" ] || continue
        _memory_crystallize_dedup_one "$cid" "$ctext" "$chash"
        _memory_crystallize_verify_one "$ctext" "$repo_root"

        # Deterministic signals win; fuzzy overlap is advisory only.
        action="keep"
        if [ -n "$_cr_stale_reason" ]; then
            action="stale"
        elif [ "$_cr_dup_kind" = "source_hash" ]; then
            action="superseded"
        elif [ -n "$_cr_contradicts" ]; then
            action="contradicts"
        elif [ "$creviewed" = "true" ]; then
            action="promote"
        elif [ -n "$_cr_dup_id" ]; then
            action="overlap"
        fi

        local finding_id=""
        if [ "$mode" = "apply-reviewed" ]; then
            case "$action" in
                stale)
                    _memory_patch_metadata "$cid" "$(jq -nc --arg r "$_cr_stale_reason" '{mem_status:"stale", stale_reason:$r}')"
                    ;;
                superseded)
                    _memory_patch_metadata "$cid" "$(jq -nc --arg s "$_cr_dup_id" '{mem_status:"superseded", superseded_by:$s}')"
                    # Registry: supersedes means the TARGET replaces the source,
                    # so the superseded candidate is the source. This read the
                    # other way round (wv-fc6fc2). The candidate is newer than
                    # the memory that replaces it; its superseded_by, set above,
                    # is what declares that direction (contracts/edge-types-v1.json).
                    _memory_crystallize_edge "$cid" "$_cr_dup_id" "supersedes"
                    ;;
                contradicts)
                    finding_id=$(_memory_crystallize_finding "$cid" "$_cr_contradicts")
                    ;;
                promote)
                    _memory_patch_metadata "$cid" "$(jq -nc --arg t "$now" '{mem_status:"active", verified_at:$t}')"
                    ;;
            esac
        fi

        # The report grows by one row per candidate memory (wv-200d36).
        report=$(jq -nc --slurpfile r <(printf '%s' "$report") \
            --arg id "$cid" --arg action "$action" \
            --arg dup "$_cr_dup_id" --arg dupk "$_cr_dup_kind" \
            --arg contra "$_cr_contradicts" --arg stale "$_cr_stale_reason" \
            --arg reviewed "$creviewed" --arg finding "$finding_id" \
            '$r[0] as $r | $r + [{
                id: $id,
                action: $action,
                reviewed: ($reviewed == "true"),
                duplicate_of: (if $dup == "" then null else $dup end),
                dup_kind: (if $dupk == "" then null else $dupk end),
                contradicts: (if $contra == "" then null else $contra end),
                stale_reason: (if $stale == "" then null else $stale end),
                finding: (if $finding == "" then null else $finding end)
            } | with_entries(select(.value != null))]')
    done

    if [ "$mode" = "apply-reviewed" ]; then
        auto_sync_or_warn
    fi

    if [ "$format" = "json" ]; then
        jq -n --arg mode "$mode" --slurpfile report <(printf '%s' "$report") \
            '$report[0] as $report | {mode: $mode, candidates: ($report | length), results: $report}'
    else
        printf '%s\n' "$report" | jq -r '.[] | "\(.action)\t\(.id)\(if .stale_reason then "  ("+.stale_reason+")" elif .duplicate_of then "  (->"+.duplicate_of+")" else "" end)"'
        printf '%s candidate(s), mode=%s\n' "$(printf '%s' "$report" | jq 'length')" "$mode"
    fi
}

_memory_import_command() {
    local source="" path="" repo_root
    repo_root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
    local format="text"
    while [ $# -gt 0 ]; do
        case "$1" in
            --source=*) source="${1#*=}" ;;
            --path=*) path="${1#*=}" ;;
            --repo-root=*) repo_root="${1#*=}" ;;
            --json) format="json" ;;
            --help|-h)
                _memory_usage
                return 0
                ;;
            *)
                echo -e "${RED}Error: unknown option $1${NC}" >&2
                _memory_usage
                return 1
                ;;
        esac
        shift
    done
    case "$source" in
        claude)
            if [ -z "$path" ]; then
                echo -e "${RED}Error: --path required for Claude memory import${NC}" >&2
                return 1
            fi
            _memory_import_claude_dir "$path" "$repo_root" "$format"
            ;;
        codex)
            _memory_import_codex "$path" "$repo_root" "$format"
            ;;
        *)
            echo -e "${RED}Error: memory import supports --source=claude|codex${NC}" >&2
            return 1
            ;;
    esac
}

cmd_memory() {
    local subcmd="${1:-}"
    shift || true

    case "$subcmd" in
        recall)
            local format="text"
            local agent="current"
            while [ $# -gt 0 ]; do
                case "$1" in
                    --agent=*) agent="${1#*=}" ;;
                    --json) format="json" ;;
                    --help|-h)
                        _memory_usage
                        return 0
                        ;;
                    *)
                        echo -e "${RED}Error: unknown option $1${NC}" >&2
                        _memory_usage
                        return 1
                        ;;
                esac
                shift
            done
            agent=$(_memory_resolve_agent "$agent")
            wv_require_graph || return 1
            local memories
            memories=$(_memory_recall_json graduated)
            # --agent is caller/provenance context, never a filter: recall is
            # agent-agnostic and returns the same active graph memory set for
            # every agent value. Report the resolved caller on stderr so the flag
            # is observable, without changing the machine-readable stdout contract
            # (the rendered .codex/weave.json recall command and the recall tests
            # parse the bare JSON array). See wv-55ba1d (F2).
            printf 'recall caller=%s (agent-agnostic; --agent never filters)\n' "$agent" >&2
            if [ "$format" = "json" ]; then
                printf '%s\n' "$memories"
            else
                printf '%s\n' "$memories" | jq -r '.[] | (.metadata | if type == "string" then (fromjson? // {}) else (. // {}) end) as $m
                    | "\(.id): \(.text)\(if $m.mem_status == "graduated" then " [graduated to \($m.graduated_to)]" else "" end)"'
            fi
            ;;
        render)
            local agent="all"
            local path=""
            local path_supplied=false
            local base_dir="."
            local format="text"
            while [ $# -gt 0 ]; do
                case "$1" in
                    --agent=*) agent="${1#*=}" ;;
                    --base-dir=*) base_dir="${1#*=}" ;;
                    --path=*) path="${1#*=}"; path_supplied=true ;;
                    --json) format="json" ;;
                    --help|-h)
                        _memory_usage
                        return 0
                        ;;
                    *)
                        echo -e "${RED}Error: unknown option $1${NC}" >&2
                        _memory_usage
                        return 1
                        ;;
                esac
                shift
            done
            local raw_agent="$agent"
            agent=$(_memory_resolve_agent "$agent")

            local projections=()
            case "$agent" in
                all|native|container) projections=("${_MEMORY_AGNOSTIC_PROJECTIONS[@]}") ;;
                claude) projections=(claude) ;;
                claude-memory) projections=(claude-memory) ;;
                codex) projections=(codex) ;;
                codex-memory) projections=(codex-memory) ;;
                copilot) projections=(copilot) ;;
                agents) projections=(agents) ;;
                workflow) projections=(workflow) ;;
                *)
                    # When --agent=current resolves to a label with no dedicated
                    # projection (custom WV_OPERATING_AGENT/WV_AGENT_NAME, a subagent
                    # name, or a future harness), render the full agnostic set rather
                    # than failing — recall already tolerates unknown agents, so render
                    # must not be stricter. An explicit unknown --agent=<name> is still
                    # a hard error (typo guard). See wv-872543 (F3).
                    if [ "$raw_agent" = "current" ]; then
                        projections=("${_MEMORY_AGNOSTIC_PROJECTIONS[@]}")
                    else
                        echo -e "${RED}Error: unsupported memory projection '$agent'${NC}" >&2
                        echo "Supported projections: all, current, claude, claude-memory, copilot, codex, codex-memory, agents, workflow" >&2
                        return 1
                    fi
                    ;;
            esac
            if [ "$path_supplied" = true ] && [ "${#projections[@]}" -ne 1 ]; then
                echo -e "${RED}Error: --path can only be used with a single projection${NC}" >&2
                return 1
            fi

            local entries rendered_paths='[]' projection target_path
            entries=$(_memory_recall_json | _memory_index_entries) || return 1
            for projection in "${projections[@]}"; do
                if [ "$path_supplied" = true ]; then
                    target_path="$path"
                else
                    target_path=$(_memory_projection_path "$projection" "$base_dir") || return 1
                fi
                local _render_rc=0
                _memory_render_projection "$projection" "$entries" "$target_path" || _render_rc=$?
                # 3 = marker-gated projection skipped (AGENTS.md without its block)
                [ "$_render_rc" -eq 3 ] && continue
                [ "$_render_rc" -eq 0 ] || return 1
                rendered_paths=$(printf '%s\n' "$rendered_paths" | jq --arg projection "$projection" --arg path "$target_path" '. + [{projection: $projection, path: $path}]')
            done

            if [ "$format" = "json" ]; then
                jq -n --arg agent "$agent" --slurpfile paths <(printf '%s' "$rendered_paths") \
                    --slurpfile entries <(printf '%s' "$entries") \
                    '$paths[0] as $paths | $entries[0] as $entries
                    | {projection: $agent, paths: $paths, path: ($paths[0].path // null), entries: ($entries | length)}'
            else
                printf '%s\n' "$rendered_paths" | jq -r '.[] | "✓ Rendered graph memory to \(.path)"'
            fi
            ;;
        scan)
            local source="all"
            local repo_root
            repo_root=$(git rev-parse --show-toplevel 2>/dev/null || pwd)
            local format="text"
            while [ $# -gt 0 ]; do
                case "$1" in
                    --source=*) source="${1#*=}" ;;
                    --repo-root=*) repo_root="${1#*=}" ;;
                    --json) format="json" ;;
                    --help|-h)
                        _memory_usage
                        return 0
                        ;;
                    *)
                        echo -e "${RED}Error: unknown option $1${NC}" >&2
                        _memory_usage
                        return 1
                        ;;
                esac
                shift
            done
            local observations
            observations=$(_memory_scan_sources "$source" "$repo_root") || return 1
            if [ "$format" = "json" ]; then
                printf '%s\n' "$observations"
            else
                printf '%s\n' "$observations" | jq -r '.[] | "\(.source_agent): \(.source_path)"'
            fi
            ;;
        import)
            _memory_import_command "$@"
            ;;
        review)
            _memory_review_command "$@"
            ;;
        exposure)
            _memory_exposure_command "$@"
            ;;
        crystallize)
            _memory_crystallize_command "$@"
            ;;
        --help|-h|"")
            _memory_usage
            [ -n "$subcmd" ] || return 1
            ;;
        *)
            echo -e "${RED}Error: unknown memory subcommand $subcmd${NC}" >&2
            _memory_usage
            return 1
            ;;
    esac
}

# ═══════════════════════════════════════════════════════════════════════════
# _node_commit_shas — Find recent commits attributed to a node ID
# _store_node_commits — Persist attributed commits onto node metadata
# _aggregate_epic_commits — Collect child commits onto an epic node
# ═══════════════════════════════════════════════════════════════════════════

_node_commit_shas() {
    local id="$1"
    local raw_shas
    raw_shas=$(git log --format="%H" --grep="Weave-ID: $id" --since="90 days ago" 2>/dev/null | head -20)
    if [ -z "$raw_shas" ]; then
        raw_shas=$(git log --format="%H" --grep="$id" --since="90 days ago" 2>/dev/null | head -20)
    fi
    [ -z "$raw_shas" ] && return 0

    local sha subject regular_shas="" checkpoint_shas=""
    while IFS= read -r sha; do
        [ -z "$sha" ] && continue
        subject=$(git log -1 --format="%s" "$sha" 2>/dev/null || echo "")
        case "$subject" in
            chore\(weave\):\ auto-checkpoint*|chore\(weave\):\ sync\ state*|chore\(weave\):\ session-start\ state*)
                checkpoint_shas="${checkpoint_shas}${sha}\n"
                ;;
            *)
                regular_shas="${regular_shas}${sha}\n"
                ;;
        esac
    done <<< "$raw_shas"

    printf '%b%b' "$regular_shas" "$checkpoint_shas" | sed '/^$/d'
}

# _commits_merge_live <refs_json> <metadata_json> — <refs_json> followed by the
# refs <metadata_json> already records under .commits that it lacks, with the
# whole list passed through the liveness filter (wv-3c1663). Recorded refs come
# from metadata, not from git log over HEAD, which is the one way a stale SHA
# enters a node's list: a child ref amended, reset or gc'd since its close was
# re-acquired by its epic on every sync (wv-fc4ac2; wv-99893f kept re-acquiring
# 61b9fcab from wv-f1aec5). Fails open when git cannot answer; `wv commit-refs`
# reports what survives.
_commits_merge_live() {
    local refs_json="$1" meta_json="$2" merged
    merged=$(jq -c --slurpfile r <(printf '%s' "$refs_json") \
        '$r[0] + (((.commits // []) | if type == "array" then . else [] end) - $r[0])' \
        <<< "$meta_json" 2>/dev/null || printf '%s' "$refs_json")
    declare -f _commit_refs_keep_live >/dev/null 2>&1 || { printf '%s' "$merged"; return 0; }
    _commit_refs_keep_live "$merged"
}

_store_node_commits() {
    local id="$1"
    local shas shas_json primary_sha
    shas=$(_node_commit_shas "$id")
    [ -z "$shas" ] && return 0
    local cur_meta
    cur_meta=$(_done_read_metadata "$id")

    local existing_primary
    existing_primary=$(echo "$cur_meta" | jq -r '.commit // empty' 2>/dev/null || echo "")
    if [ -n "$existing_primary" ] && grep -qx -- "$existing_primary" <<< "$shas"; then
        primary_sha="$existing_primary"
    else
        primary_sha=$(printf '%s\n' "$shas" | head -1)
    fi
    shas=$(printf '%s\n%s\n' "$primary_sha" "$shas" | awk 'NF && !seen[$0]++')
    shas_json=$(printf '%s\n' "$shas" | jq -R . | jq -s . 2>/dev/null || echo "[]")
    [ "$shas_json" = "[]" ] && return 0
    # Refs already recorded (an epic's child union, refs older than git log's
    # 90-day window) are kept, not replaced (wv-3c1663).
    shas_json=$(_commits_merge_live "$shas_json" "$cur_meta")

    local patch_json
    patch_json=$(jq -cn --arg primary "$primary_sha" --slurpfile s <(printf '%s' "$shas_json") '{commit: $primary, commits: $s[0]}' 2>/dev/null || echo "")
    [ -z "$patch_json" ] && return 0
    patch_json="${patch_json//\'/\'\'}"
    db_query "UPDATE nodes SET metadata=json_patch(COALESCE(metadata, '{}'), '$patch_json') WHERE id='$(sql_escape "$id")';"
}

# _aggregate_restore_rewritten_children <epic_id> — re-store, from their
# Weave-ID trailers, the children whose recorded commits no ref reaches any
# more (wv-d4a6a6). A close records SHAs before the push protocol's rebase
# rewrites them; the liveness filter then dropped the old SHAs from the epic's
# union and nothing derived the rewritten ones, so the epic lost those children
# (wv-794d53 lacked wv-1aed7f and wv-4aad72). wv-6c1baf repointed such refs by
# trailer by hand; _store_node_commits does it here, keeping what is reachable.
# One rev-list for all children; a no-op when git cannot answer (the filter
# fails open, so nothing reads as dead).
_aggregate_restore_rewritten_children() {
    local epic_id="$1" pairs union live child
    declare -f _commit_refs_keep_live >/dev/null 2>&1 || return 0
    pairs=$(db_query_json "
        SELECT id, metadata FROM nodes
        WHERE id IN (SELECT source FROM edges WHERE target='$(sql_escape "$epic_id")' AND type='implements');
    " 2>/dev/null | jq -r '.[] | .id as $id | (.metadata // "" | try fromjson catch {})
        | (.commits // []) | if type == "array" then .[] else empty end | "\($id)\t\(.)"' 2>/dev/null) || return 0
    [ -n "$pairs" ] || return 0
    union=$(cut -f2 <<< "$pairs" | jq -R . | jq -sc 'unique') || return 0
    live=$(_commit_refs_keep_live "$union") || return 0
    while IFS= read -r child; do
        [ -n "$child" ] && _store_node_commits "$child"
    done < <(jq -rn --slurpfile u <(printf '%s' "$union") --slurpfile l <(printf '%s' "$live") '$u[0] - $l[0] | .[]' \
                | awk -F'\t' 'NR == FNR { dead[$0] = 1; next } ($2 in dead) && !seen[$1]++ { print $1 }' - <(printf '%s\n' "$pairs"))
    return 0
}

_aggregate_epic_commits() {
    local epic_id="$1"
    local child_metas all_shas
    _aggregate_restore_rewritten_children "$epic_id"
    child_metas=$(db_query_json "
        SELECT metadata FROM nodes
        WHERE id IN (SELECT source FROM edges WHERE target='$(sql_escape "$epic_id")' AND type='implements');
    " 2>/dev/null || echo "[]")
    all_shas=$(echo "$child_metas" | jq '[
        .[] | .metadata |
        if . and . != "" then (. | fromjson | .commits // []) else [] end | .[]
    ] | unique | sort' 2>/dev/null || echo "[]")
    [ "$all_shas" = "[]" ] && return 0
    local epic_meta_raw epic_meta updated
    epic_meta_raw=$(db_query_json "SELECT metadata FROM nodes WHERE id='$(sql_escape "$epic_id")';" 2>/dev/null || echo "[]")
    epic_meta=$(echo "$epic_meta_raw" | jq -r '.[0].metadata // "{}"' 2>/dev/null || echo "{}")
    [[ "$epic_meta" != "{"* ]] && epic_meta="{}"
    # The epic's own direct commits join the union; replacing them with the
    # children's alone dropped them (wv-ece542 lost 13 refs, wv-3c1663).
    all_shas=$(_commits_merge_live "$all_shas" "$epic_meta")
    { [ -z "$all_shas" ] || [ "$all_shas" = "[]" ]; } && return 0
    # An epic's union of child commits grows with the epic (wv-200d36).
    updated=$(echo "$epic_meta" | jq --slurpfile s <(printf '%s' "$all_shas") '. + {commits: $s[0]}' 2>/dev/null || echo "$epic_meta")
    updated="${updated//\'/\'\'}"
    db_query "UPDATE nodes SET metadata='$updated' WHERE id='$(sql_escape "$epic_id")';"
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_done — Mark node as done (decomposed into helpers)
# ═══════════════════════════════════════════════════════════════════════════

# _done_refresh_file_metrics — Sync brain.db file_metrics from quality.db for
# paths already tracked in node_files before the status UPDATE.
#
# node_files is populated via explicit 'wv touch <path>' calls (or direct
# sqlite3 inserts in tests). The proposal's auto-population-via-git-diff is
# deferred — diff attribution proved noisy in mixed hot-zone environments.
#
# Skipped when WV_REQUIRE_QUALITY=0 (test/legacy bypass).
# Fails loudly if node_files is non-empty and quality.db is unavailable.
# _is_quality_exempt — returns 0 (true) if path matches any quality_exempt pattern.
# Patterns with trailing '/' match directory prefix; others match exactly (LIKE without wildcards).
_is_quality_exempt() {
    local path="$1"
    local result
    result=$(db_query "SELECT 1 FROM quality_exempt WHERE
        ('$( echo "$path" | sed "s/'/''/g" )' LIKE
            CASE WHEN path_pattern LIKE '%/'
                 THEN path_pattern || '%'
                 ELSE path_pattern
            END
        ) LIMIT 1;" 2>/dev/null || echo "")
    [ -n "$result" ]
}

# Return the auditable completion scope when one was explicitly set, otherwise
# preserve the legacy behavior of checking every historically attributed file.
_done_quality_paths() {
    local id="$1"
    local scope_json="${2:-}"
    local scope_clause=""
    if [ -n "$scope_json" ]; then
        scope_clause="AND path IN (SELECT value FROM json_each('$(sql_escape "$scope_json")'))"
    fi
    db_query "SELECT path FROM node_files WHERE node_id='$(sql_escape "$id")' $scope_clause;" 2>/dev/null || echo ""
}

# _done_quality_stale_paths — print the node's non-exempt paths whose content
# differs from what the latest scan read (one per line). Nonzero when freshness
# cannot be judged. Paths the scanner never reads (docs, ignored, [exclude]d)
# are never stale: weave_quality freshness judges the scanner's own file set.
_done_quality_stale_paths() {
    local -a judged=()
    local path out
    while IFS= read -r path; do
        [ -z "$path" ] && continue
        _is_quality_exempt "$path" && continue
        judged+=("$path")
    done <<< "$1"
    [ ${#judged[@]} -eq 0 ] && return 0
    local -a py_args=(--hot-zone "$WV_HOT_ZONE" freshness)
    [ -n "${REPO_ROOT:-}" ] && py_args+=(--repo "$REPO_ROOT")
    out=$(_wv_quality_python "${py_args[@]}" -- "${judged[@]}" 2>/dev/null) || return 1
    # A missing list cannot be iterated and fails jq: no answer, not "fresh".
    jq -r '(.changed + .unscanned + .deleted)[]' <<< "$out" 2>/dev/null
}

# _done_quality_ensure_fresh — the gate must judge the files as they are now.
#
# wv-fe9a6a: the gate read MAX(fn_cc) from the latest scan without asking whether
# that scan had read the file as it now is. Nothing rescans before wv done, so an
# edit after the last scan was judged by its old complexity in both directions,
# and a file created after the scan had no rows and read as CC 0. Same class as
# wv-7fbfe1 and wv-785ba1: a gate reading a projection that can lag its source.
# A stale node file triggers one incremental scan (~2s); still stale after it,
# or unable to tell, the close is refused rather than judged on old data.
_done_quality_ensure_fresh() {
    local paths_raw="$1" stale
    if ! stale=$(_done_quality_stale_paths "$paths_raw"); then
        wv_policy_verdict close_requires_quality_evidence deny yes "" "quality scan freshness could not be judged"
        echo -e "${RED}Error: could not tell whether the quality scan is current for this node's files${NC}" >&2
        echo -e "  Run 'wv quality scan' and retry; WV_REQUIRE_QUALITY=0 bypasses (test/legacy only)." >&2
        return 1
    fi
    [ -z "$stale" ] && return 0
    echo -e "${YELLOW}quality: $(wc -l <<< "$stale" | tr -d ' ') node file(s) changed since the last scan; rescanning${NC}" >&2
    _done_quality_scan
    if ! stale=$(_done_quality_stale_paths "$paths_raw") || [ -n "$stale" ]; then
        wv_policy_verdict close_requires_quality_evidence deny yes "" "the quality scan does not describe this node's files"
        echo -e "${RED}Error: the quality scan is not current for:${NC}" >&2
        sed 's/^/  /' <<< "$stale" >&2
        echo -e "  Run 'wv quality scan' and retry; WV_REQUIRE_QUALITY=0 bypasses (test/legacy only)." >&2
        return 1
    fi
}

# _done_quality_scan -- the one scan a close runs for itself: a rescan of stale
# node files, or the first scan of a hot zone a reboot emptied. Its own failure
# is not judged here; the caller re-reads quality.db and refuses on what it finds.
_done_quality_scan() {
    local -a scan_args=(--hot-zone "$WV_HOT_ZONE" scan)
    [ -n "${REPO_ROOT:-}" ] && scan_args+=("$REPO_ROOT")
    _wv_quality_python "${scan_args[@]}" --json >/dev/null 2>&1 || true
}

_done_refresh_file_metrics() {
    local id="$1"
    local scope_json="${2:-}"

    # Read paths tracked for this node
    local paths_raw
    paths_raw=$(_done_quality_paths "$id" "$scope_json")
    if [ -z "$paths_raw" ]; then
        wv_policy_verdict close_requires_quality_evidence allow no "" "the node tracks no files to judge"
        return 0
    fi

    # The bypass is recorded once there is something it skips. Whether the
    # evidence was actually missing is not evaluated, so the invariant is unknown.
    if [ "${WV_REQUIRE_QUALITY:-1}" = "0" ]; then
        wv_policy_verdict close_requires_quality_evidence allow unknown WV_REQUIRE_QUALITY=0 \
            "quality evidence not required for this close"
        return 0
    fi

    # quality.db lives in the tmpfs hot zone, so a reboot leaves it missing or
    # empty. The close scans in place rather than refusing (owner ruling on
    # wv-f4f431, 2026-11-08: scan data stays an ephemeral cache until the Rust
    # port is in scope), and refuses only when that scan produced nothing.
    local quality_db="$WV_HOT_ZONE/quality.db" latest_scan=""
    local latest_sql="SELECT id FROM scan_meta ORDER BY id DESC LIMIT 1;"
    [ -f "$quality_db" ] && latest_scan=$(sqlite3 -batch -cmd ".timeout 3000" "$quality_db" "$latest_sql" 2>/dev/null || echo "")
    if [ -z "$latest_scan" ]; then
        echo -e "${YELLOW}quality: no scan data in this hot zone (a reboot clears it); scanning now${NC}" >&2
        _done_quality_scan
        [ -f "$quality_db" ] && latest_scan=$(sqlite3 -batch -cmd ".timeout 3000" "$quality_db" "$latest_sql" 2>/dev/null || echo "")
    fi
    if [ -z "$latest_scan" ]; then
        wv_policy_verdict close_requires_quality_evidence deny yes "" "no quality scan to judge the close"
        echo -e "${RED}Error: the quality scan produced no data at $quality_db${NC}" >&2
        echo -e "  Run 'wv quality scan' to see why; WV_REQUIRE_QUALITY=0 bypasses (test/legacy only)." >&2
        return 1
    fi

    _done_quality_ensure_fresh "$paths_raw" || return 1
    # A rescan above records a new scan; judge that one.
    latest_scan=$(sqlite3 -batch -cmd ".timeout 3000" "$quality_db" \
        "SELECT id FROM scan_meta ORDER BY id DESC LIMIT 1;" 2>/dev/null || echo "")

    # Upsert mccabe_max + language from quality.db into brain.db for each tracked path.
    # Source: MAX(fn_cc:*) per-function CC from file_metrics (Python AST / bash heuristic).
    # language derived from extension: py/sh/ts → per-language threshold; '' → fallback.
    local path
    while IFS= read -r path; do
        [ -z "$path" ] && continue
        _is_quality_exempt "$path" && continue
        local path_esc mccabe_val lang upsert_err upsert_rc
        path_esc=$(echo "$path" | sed "s/'/''/g")
        case "$path" in
            *.py)       lang="py" ;;
            *.sh)       lang="sh" ;;
            *.ts|*.tsx) lang="ts" ;;
            *)          lang=""   ;;
        esac
        mccabe_val=$(sqlite3 -batch -cmd ".timeout 3000" "$quality_db" \
            "SELECT COALESCE(CAST(MAX(value) AS INTEGER), 0) FROM file_metrics WHERE path='$path_esc' AND scan_id=$latest_scan AND metric LIKE 'fn_cc:%';" 2>/dev/null || echo "")
        [ -z "$mccabe_val" ] && mccabe_val=0
        upsert_err=$(db_query "INSERT INTO file_metrics(path, mccabe_max, language) VALUES('$path_esc', $mccabe_val, '$lang')
            ON CONFLICT(path) DO UPDATE SET mccabe_max = excluded.mccabe_max, language = excluded.language;" 2>&1)
        upsert_rc=$?
        if [ $upsert_rc -ne 0 ]; then
            echo -e "${RED}Error: failed to refresh file_metrics for '$path': $upsert_err${NC}" >&2
            return 1
        fi
    done <<< "$paths_raw"
    wv_policy_verdict close_requires_quality_evidence allow no "" "a quality scan covers the tracked files"
}

# _done_refresh_trend_signals — Sync brain.db file_trend from quality.db for
# paths tracked in node_files. Reads complexity_trend history and writes
# 'deteriorating'/'stable'/'refactored' direction per path.
#
# Called after _done_refresh_file_metrics (quality.db existence already verified).
# Skipped when WV_REQUIRE_QUALITY=0 or node_files is empty.
# Non-blocking: missing trend data defaults to 'stable' rather than failing.
_done_refresh_trend_signals() {
    local id="$1"
    local scope_json="${2:-}"

    [ "${WV_REQUIRE_QUALITY:-1}" = "0" ] && return 0

    local paths_raw
    paths_raw=$(_done_quality_paths "$id" "$scope_json")
    [ -z "$paths_raw" ] && return 0

    local quality_db="$WV_HOT_ZONE/quality.db"
    [ ! -f "$quality_db" ] && return 0

    local path
    while IFS= read -r path; do
        [ -z "$path" ] && continue
        local path_esc direction upsert_err upsert_rc
        path_esc=$(echo "$path" | sed "s/'/''/g")
        direction=$(sqlite3 -batch -cmd ".timeout 3000" "$quality_db" \
            "SELECT complexity FROM complexity_trend WHERE path='$path_esc' ORDER BY scan_id ASC;" \
            2>/dev/null | python3 -c "
import sys
vals=[float(l.strip()) for l in sys.stdin if l.strip()]
if len(vals)<2: print('stable'); exit()
n=len(vals); xm=(n-1)/2.0; ym=sum(vals)/n
num=sum((i-xm)*(v-ym) for i,v in enumerate(vals))
den=sum((i-xm)**2 for i in range(n))
if den==0 or ym==0: print('stable'); exit()
s=(num/den)/ym
print('deteriorating' if s>0.03 else ('refactored' if s<-0.03 else 'stable'))
" 2>/dev/null || echo "stable")
        upsert_err=$(db_query "INSERT INTO file_trend(path, direction) VALUES('$path_esc', '$direction')
            ON CONFLICT(path) DO UPDATE SET direction = excluded.direction;" 2>&1)
        upsert_rc=$?
        if [ $upsert_rc -ne 0 ]; then
            echo -e "${RED}Error: failed to refresh file_trend for '$path': $upsert_err${NC}" >&2
            return 1
        fi
    done <<< "$paths_raw"
}

# _done_refresh_test_status — Populate file_test_status from the test_results
# ledger for each path tracked in node_files, before the status flip (P6b).
#
# Per path P: resolve its suites via _impact_suites_for_files (the ONE shared
# path->suite resolver, also used by pre-commit — never a second copy), then for
# each suite look up the ledger row keyed (suite, P). Compare the row's stored
# fingerprint to P's CURRENT fingerprint (_test_file_fingerprint, the same pure
# function the producer used):
#   match + exit 0  -> green   (fresh pass)
#   match + exit !=0 -> red     (fresh fail)
#   no match         -> stale   (file changed since the recorded run)
#   mapped + no row  -> stale   (required evidence is absent)
#   no map           -> unknown (non-blocking — no suite is required)
#   resolver failed  -> stale   (required evidence cannot be established)
# Aggregate across suites with precedence red > stale > green > unknown.
#
# Best-effort by design: ALWAYS returns 0. The test gate is inert by default
# (test_gate=0); when block mode is enabled, mapped paths without complete
# evidence are written as stale and rejected by the policy trigger. Quality.db
# is NOT required — this reads brain.db only.
_done_refresh_test_status() {
    local id="$1"
    local scope_json="${2:-}"

    # Honors the shared done-refresh bypass. This reads brain.db (not quality.db),
    # but reusing WV_REQUIRE_QUALITY=0 keeps one test/legacy escape hatch for the
    # whole refresh chain and lets trigger tests seed file_test_status directly
    # without this recompute clobbering it.
    [ "${WV_REQUIRE_QUALITY:-1}" = "0" ] && return 0

    local paths_raw
    paths_raw=$(_done_quality_paths "$id" "$scope_json")
    [ -z "$paths_raw" ] && return 0

    # Asked once: does git run a Weave pre-push gate here (heavy suites deferred)?
    local deferral_on=0
    command -v wv_prepush_gate_installed >/dev/null 2>&1 && wv_prepush_gate_installed && deferral_on=1

    local path
    while IFS= read -r path; do
        [ -z "$path" ] && continue
        # A path outside the repository (older attributions recorded memory and
        # scratch files absolute) has no test map entry that could ever be run,
        # so it gets no verdict rather than a permanent "stale" (wv-67c7b6).
        case "$path" in /*) continue ;; esac
        local path_esc cur_fp state
        path_esc=$(sql_escape "$path")
        cur_fp=$(_test_file_fingerprint "$path")

        # Resolve suites for this path via the shared resolver (JSON -> names),
        # keeping which are push-tier ([heavy], wv-862ac0). tests/run-all.sh is
        # the meta-runner the gates skip and never record (wv-gate-pool.sh), so
        # requiring its row made every file routed to it stale forever.
        local suites suites_json heavy_suites
        # A resolver failure is not "no suite maps here": read that way the
        # path was unknown, which no gate blocks on (wv-cf48a9, wv-3e6d45).
        # It is stale -- required evidence that cannot be established -- and
        # the resolver's own stderr says why.
        if ! suites_json=$(_impact_suites_for_files "$path") \
            || ! suites=$(jq -r '.[].name | select(. != "tests/run-all.sh")' <<< "$suites_json" 2>/dev/null); then
            echo "wv done: could not resolve the test suites for $path; recording it stale" >&2
            db_query "INSERT INTO file_test_status(path, state) VALUES('$path_esc', 'stale')
                ON CONFLICT(path) DO UPDATE SET state = excluded.state;" >/dev/null 2>&1 || true
            continue
        fi
        heavy_suites=" $(jq -r '[.[] | select(.tier == "heavy") | .name] | join(" ")' <<< "$suites_json" 2>/dev/null) "

        if [ -n "$suites" ]; then
            # A mapped path starts stale and becomes green only if every required
            # suite has a fresh passing row. This makes an absent/wiped ledger or
            # a partial multi-suite result fail closed when test_gate=block.
            state="green"
        else
            state="unknown"
        fi
        local suite row_fp row_exit suite_state
        for suite in $suites; do
            row_fp=$(db_query "SELECT fingerprint FROM test_results WHERE suite='$(sql_escape "$suite")' AND path='$path_esc' LIMIT 1;" 2>/dev/null || echo "")
            if [ -z "$row_fp" ]; then
                suite_state="stale"
            else
                row_exit=$(db_query "SELECT exit_code FROM test_results WHERE suite='$(sql_escape "$suite")' AND path='$path_esc' LIMIT 1;" 2>/dev/null || echo "")
            fi
            if [ -n "$row_fp" ] && [ "$row_fp" = "$cur_fp" ]; then
                if [ "$row_exit" = "0" ]; then suite_state="green"; else suite_state="red"; fi
            elif [ -n "$row_fp" ]; then
                suite_state="stale"
            fi
            # A push-tier suite runs at git push, not at commit (wv-862ac0), so
            # when that gate is installed its missing or outdated row means
            # "owed at push", not "stale": the push is refused until it is green
            # for this content. Without the gate it is required here as before.
            # A red row for the current content stays red (ultrareview #4575).
            if [ "$suite_state" = "stale" ] && [ "$deferral_on" = "1" ] \
                && [[ "$heavy_suites" == *" $suite "* ]]; then
                suite_state="deferred"
            fi
            # Precedence: red > stale > deferred > green > unknown.
            case "$suite_state" in
                red)      state="red" ;;
                stale)    [ "$state" != "red" ] && state="stale" ;;
                deferred) { [ "$state" = "green" ] || [ "$state" = "unknown" ]; } && state="deferred" ;;
                green)    { [ "$state" = "unknown" ]; } && state="green" ;;
            esac
        done

        db_query "INSERT INTO file_test_status(path, state) VALUES('$path_esc', '$state')
            ON CONFLICT(path) DO UPDATE SET state = excluded.state;" >/dev/null 2>&1 || true
    done <<< "$paths_raw"
    return 0
}

# Shared state for cmd_done helpers (avoids stdout capture in subshells)
_done_skip_learning=false

# Store learning in node metadata with FTS5 dedup check and format suggestion.
# Sets _done_skip_learning=true if user chose to skip/dedup (interactive only).
# Non-interactive: records learning_overlap_noted in metadata as advisory; does NOT block.
# Args: $1=id, $2=learning text (already ANSI-stripped), $3=acknowledge overlap (0/1)
_done_read_metadata() {
    local id="$1"
    local cur_meta cur_meta_raw
    cur_meta_raw=$(db_query_json "SELECT metadata FROM nodes WHERE id='$id';" 2>/dev/null || echo "[]")
    cur_meta=$(echo "$cur_meta_raw" | jq -r '.[0].metadata // "{}"' 2>/dev/null || echo "{}")
    if [[ "$cur_meta" != "{"* ]]; then
        cur_meta=$(echo "$cur_meta" | jq -r '.' 2>/dev/null || echo "{}")
    fi
    echo "$cur_meta"
}

# Enum sourced from wv-validate.sh (FINDING_VIOLATION_TYPES) — do not duplicate here.
_FINDING_VIOLATION_TYPES="$FINDING_VIOLATION_TYPES"

_finding_missing_fields() {
    local meta_json="${1:-{}}"
    echo "$meta_json" | jq -r --arg valid_types "$_FINDING_VIOLATION_TYPES" '
        (.finding // {}) as $finding |
        ($valid_types | split(" ")) as $enum |
        [
            # violation_type: required + enum-validated
            (if (($finding.violation_type // null) | type) == "string"
                and (($finding.violation_type | gsub("^\\s+|\\s+$"; "")) | length) > 0
                and ($enum | index($finding.violation_type)) != null
             then empty
             elif (($finding.violation_type // null) | type) == "string"
                and (($finding.violation_type | gsub("^\\s+|\\s+$"; "")) | length) > 0
             then "finding.violation_type (invalid enum: \($finding.violation_type))"
             else "finding.violation_type"
             end),
            # root_cause, proposed_fix, confidence, fixable: optional — validate only if present
            (if ($finding | has("root_cause")) and
                ((($finding.root_cause // null) | type) != "string" or (($finding.root_cause | gsub("^\\s+|\\s+$"; "")) | length) == 0)
             then "finding.root_cause (present but empty/invalid)" else empty end),
            (if ($finding | has("proposed_fix")) and
                ((($finding.proposed_fix // null) | type) != "string" or (($finding.proposed_fix | gsub("^\\s+|\\s+$"; "")) | length) == 0)
             then "finding.proposed_fix (present but empty/invalid)" else empty end),
            (if ($finding | has("confidence")) and
                (["high", "medium", "low"] | index(($finding.confidence // "") | tostring)) == null
             then "finding.confidence (must be high|medium|low)" else empty end),
            (if ($finding | has("fixable")) and ($finding.fixable | type) != "boolean"
             then "finding.fixable (must be boolean)" else empty end)
        ] | .[]?
    ' 2>/dev/null
}

_done_require_finding_metadata() {
    local id="$1" meta_json="$2"
    local node_type
    node_type=$(echo "$meta_json" | jq -r '.node_kind // .type // "task"' 2>/dev/null || echo "task")
    if [ "$node_type" != "finding" ]; then
        wv_policy_verdict finding_close_requires_violation_type allow no "" "not a finding"
        return 0
    fi

    local missing_fields
    missing_fields=$(_finding_missing_fields "$meta_json" | paste -sd ', ' - || true)
    if [ -z "$missing_fields" ]; then
        wv_policy_verdict finding_close_requires_violation_type allow no "" "the finding carries a catalogued violation type"
        return 0
    fi

    wv_policy_verdict finding_close_requires_violation_type deny yes "" \
        "a finding without a catalogued violation_type cannot be promoted or coached"
    echo -e "${RED}Error: finding node requires violation_type before close${NC}" >&2
    echo -e "  Missing or invalid: $missing_fields" >&2
    echo -e "  Enum values: $_FINDING_VIOLATION_TYPES" >&2
    echo -e "  An observation with no defect class: wv update $id --metadata='{\"finding\":{\"violation_type\":\"historical:finding\"}}'" >&2
    echo -e "  Full:    wv update $id --metadata='{\"finding\":{\"violation_type\":\"repo:hygiene\",\"root_cause\":\"...\",\"proposed_fix\":\"...\",\"confidence\":\"high\",\"fixable\":true}}'" >&2
    return 1
}

# _done_release_own_claim — after a refused finding close, hand the node back:
# a consumer whose observation had no catalogued category was left holding an
# active claim, which blocks the session end (wv-61e8ca, ruling D2 on
# wv-80fa17). Only this agent's claim is released; anyone else's is untouched.
_done_release_own_claim() {
    local id="$1" agent_id
    agent_id="$(sql_escape "$(resolve_agent_id)")"
    local released
    released=$(db_query "
        UPDATE nodes
        SET metadata = json_remove(COALESCE(metadata,'{}'), '$.claimed_by'),
            status = 'todo',
            updated_at = CURRENT_TIMESTAMP
        WHERE id = '$id' AND status = 'active'
          AND json_extract(metadata, '$.claimed_by') = '$agent_id';
        SELECT changes();" 2>/dev/null || echo "")
    if [ "$released" = "1" ]; then
        echo -e "  Claim released: $id is back to todo. Set the category and close it again." >&2
    elif [ "$released" != "0" ]; then
        echo -e "${YELLOW}⚠ Could not release the claim on $id; it is still active${NC}" >&2
    fi
}

_done_read_option_file() {
    local flag_name="$1"
    local file_path="$2"

    if [ -z "$file_path" ]; then
        echo -e "${RED}Error: $flag_name requires a file path${NC}" >&2
        wv_call_reason invalid_argument
        return 1
    fi
    if [ ! -r "$file_path" ]; then
        echo -e "${RED}Error: cannot read $flag_name file: $file_path${NC}" >&2
        wv_call_reason invalid_argument
        return 1
    fi

    cat -- "$file_path"
}

_done_can_prompt_overlap() { # predicate
    [ "${WV_NONINTERACTIVE:-0}" != "1" ] && [ -z "${CI:-}" ] && [ -t 0 ] && [ -t 2 ]
}

# Polarity = sign(positive_verbs - negative_verbs).
# Returns: 1 (mostly positive recommendation), -1 (mostly negative/avoidance), 0 (mixed/neutral).
# Used to detect contradictions between an FTS5-matched pair of learnings: same topic
# (FTS5 already validated overlap) but opposite polarity = candidate contradiction.
_done_polarity() {
    local text="$1"
    local pos neg
    pos=$(( $(echo "$text" | grep -oiE '\b(use|prefer|enable|require|always|must|should|adopt|keep|do)\b' | wc -l) ))
    neg=$(( $(echo "$text" | grep -oiE '\b(avoid|never|disable|forbid|don.?t|do not|must not|should not|cannot|stop|drop|remove|deprecate)\b' | wc -l) ))
    if [ "$pos" -gt "$neg" ]; then echo 1
    elif [ "$neg" -gt "$pos" ]; then echo -1
    else echo 0
    fi
}

# Reserved for future genuinely-blocking close conditions (not learning overlap).
# Currently only called by --acknowledge-overlap recovery path in cmd_done.
_done_mark_pending_close() {
    local id="$1" learning="$2" overlap_id="$3"
    local cur_meta new_meta created_at resume_cmd
    cur_meta=$(_done_read_metadata "$id")
    created_at=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    resume_cmd="wv done $id --acknowledge-overlap"
    new_meta=$(echo "$cur_meta" | jq \
        --arg learning "$learning" \
        --arg overlap_id "$overlap_id" \
        --arg created_at "$created_at" \
        --arg resume_cmd "$resume_cmd" \
        '. + {
            needs_human_verification: true,
            pending_close: {
                reason: "learning_overlap",
                overlap_with: $overlap_id,
                learning: $learning,
                created_at: $created_at,
                resume_command: $resume_cmd
            }
        }' 2>/dev/null || echo "$cur_meta")
    new_meta="${new_meta//\'/\'\'}"
    db_query "UPDATE nodes SET metadata='$new_meta', updated_at=CURRENT_TIMESTAMP WHERE id='$id';"
}

_done_store_learning() {
    local id="$1" learning="$2" acknowledge_overlap="${3:-0}" no_overlap_check="${4:-0}"
    local _overlap_spoke=false
    local explicit_decision="${5:-}" explicit_pattern="${6:-}" explicit_pitfall="${7:-}"
    _done_skip_learning=false
    _done_pending_close=false

    # FTS5 dedup check: prompt if a similar learning already exists.
    # Skip entirely for explicit opt-out and non-interactive agent/script flows.
    local search_terms
    search_terms=$(echo "$learning" | tr -cs '[:alnum:]' ' ' | \
        awk '{for(i=1;i<=NF;i++) if(length($i)>4) {print $i; c++; if(c>=3) exit}}')
    if [ "$no_overlap_check" = "0" ] && [ "${WV_NONINTERACTIVE:-0}" != "1" ] && [ -n "$search_terms" ]; then
        # Sanitize FTS5 operators to prevent query syntax injection
        search_terms=$(echo "$search_terms" | sed 's/[(){}*:^~"]//g' | tr '\n' ' ')
        local fts_match
        fts_match=$(db_query "
            SELECT id FROM nodes_fts
            WHERE nodes_fts MATCH '${search_terms}'
            AND id != '$id'
            LIMIT 1;
        " 2>/dev/null || true)
        if [ -n "$fts_match" ]; then
            # Contradiction check: pull matched learning, compare polarity.
            local matched_learning new_pol old_pol contradiction
            matched_learning=$(db_query_json "SELECT metadata FROM nodes WHERE id='$fts_match';" 2>/dev/null \
                | jq -r '.[0].metadata | if . and . != "" then (. | fromjson | .learning // "") else "" end' 2>/dev/null || echo "")
            new_pol=$(_done_polarity "$learning")
            old_pol=$(_done_polarity "$matched_learning")
            contradiction=false
            if [ "$new_pol" != "0" ] && [ "$old_pol" != "0" ] && [ "$new_pol" != "$old_pol" ]; then
                contradiction=true
            fi

            # Advisory whatever the caller does next: overlap is a quality
            # heuristic that never blocks a close, so it is recorded, not denied.
            _overlap_spoke=true
            wv_policy_verdict learning_overlap_advisory advisory unknown "" \
                "learning overlaps $fts_match$([ "$contradiction" = true ] && printf ' with opposite polarity')"
            if [ "$contradiction" = true ]; then
                echo -e "${RED}⚠ Learning may CONTRADICT $fts_match (opposite polarity)${NC}" >&2
            else
                echo -e "${YELLOW}⚠ Learning may overlap with $fts_match${NC}" >&2
            fi
            if [ "$acknowledge_overlap" = "1" ]; then
                echo -e "  → Acknowledged via --acknowledge-overlap, proceeding." >&2
            elif _done_can_prompt_overlap; then
                # Interactive terminal: show overlapping learning and prompt for action
                local overlap_learning
                overlap_learning=$(db_query_json "SELECT metadata FROM nodes WHERE id='$fts_match';" 2>/dev/null \
                    | jq -r '.[0].metadata | if . and . != "" then (. | fromjson | .learning // "(no learning)") else "(no learning)" end' 2>/dev/null || echo "(no learning)")
                echo -e "${CYAN}  Overlapping (${fts_match}):${NC} ${overlap_learning}" >&2
                echo -e "${YELLOW}  [d]edup  [a]cknowledge  [s]kip learning${NC}" >&2
                printf "  > " >&2
                local overlap_action
                read -r overlap_action </dev/tty
                case "$overlap_action" in
                    d|D|dedup)
                        echo -e "  → Dedup: revise your --learning to reduce overlap, then re-run wv done." >&2
                        _done_skip_learning=true
                        ;;
                    s|S|skip)
                        echo -e "  → Learning skipped." >&2
                        _done_skip_learning=true
                        ;;
                    *)
                        echo -e "  → Acknowledged, proceeding with intentional overlap." >&2
                        ;;
                esac
            else
                # Non-interactive: record overlap as advisory audit trail and proceed.
                # Overlap is a quality heuristic, not a data integrity constraint —
                # blocking automated callers (agents, CI, sync) causes stuck nodes.
                # Note: _done_read_metadata is called again below to store the learning
                # key; it does a fresh SELECT so learning_overlap_noted is preserved.
                local cur_meta new_meta jq_filter
                cur_meta=$(_done_read_metadata "$id")
                if [ "$contradiction" = true ]; then
                    # shellcheck disable=SC2016  # $overlap_id is a jq variable bound by --arg
                    jq_filter='. + {learning_overlap_noted: $overlap_id, learning_contradiction_noted: $overlap_id}'
                else
                    # shellcheck disable=SC2016  # $overlap_id is a jq variable bound by --arg
                    jq_filter='. + {learning_overlap_noted: $overlap_id}'
                fi
                new_meta=$(echo "$cur_meta" | jq \
                    --arg overlap_id "$fts_match" \
                    "$jq_filter" 2>/dev/null || echo "$cur_meta")
                new_meta="${new_meta//\'/\'\'}"
                db_query "UPDATE nodes SET metadata='$new_meta', updated_at=CURRENT_TIMESTAMP WHERE id='$id';"
                if [ "$contradiction" = true ]; then
                    echo -e "${RED}  → Contradiction noted in metadata (learning_contradiction_noted: $fts_match), proceeding.${NC}" >&2
                else
                    echo -e "${YELLOW}  → Overlap noted in metadata (learning_overlap_noted: $fts_match), proceeding.${NC}" >&2
                fi
            fi
        fi
    fi

    [ "${_overlap_spoke:-false}" = true ] ||
        wv_policy_verdict learning_overlap_advisory allow no "" "no overlapping learning found"

    if [ "$_done_skip_learning" = true ] || [ "$_done_pending_close" = true ]; then
        return 0
    fi

    # Merge learning into node metadata, parsing inline markers into top-level keys
    local cur_meta
    cur_meta=$(_done_read_metadata "$id")
    # Pre-normalize: lowercase structured markers and convert ; separators → | for jq 1.5 compat
    # (jq 1.6 named captures and case-insensitive flags not available on all platforms)
    local norm_learning
    norm_learning=$(printf '%s\n' "$learning" \
        | sed -e 's/;[[:space:]]*[Dd][Ee][Cc][Ii][Ss][Ii][Oo][Nn]:/| decision:/g' \
              -e 's/;[[:space:]]*[Pp][Aa][Tt][Tt][Ee][Rr][Nn]:/| pattern:/g' \
              -e 's/;[[:space:]]*[Pp][Ii][Tt][Ff][Aa][Ll][Ll]:/| pitfall:/g' \
              -e 's/[Dd][Ee][Cc][Ii][Ss][Ii][Oo][Nn]:/decision:/g' \
              -e 's/[Pp][Aa][Tt][Tt][Ee][Rr][Nn]:/pattern:/g' \
              -e 's/[Pp][Ii][Tt][Ff][Aa][Ll][Ll]:/pitfall:/g' 2>/dev/null) || norm_learning="$learning"
    local new_meta
    new_meta=$(echo "$cur_meta" | jq \
        --arg l "$norm_learning" \
        --arg raw "$learning" \
        --arg decision "$explicit_decision" \
        --arg pattern "$explicit_pattern" \
        --arg pitfall "$explicit_pitfall" '
        ($l | until(test("\\|\\s*\\|") | not; gsub("\\|\\s*\\|"; "|"))) as $norm |
        (if ($norm | test("^(decision|pattern|pitfall):")) then
          # wv-95f922: a repeated marker appends (joined with " | ") instead of
          # replacing the earlier segment, and an unmarked segment continues
          # the marker that precedes it, not whichever field happens to be set.
          ($norm | split(" | ") | map(select(length > 0) | gsub("^\\s+|\\s+$"; "")) | map(select(length > 0)) | reduce .[] as $seg (
            {};
            if ($seg | test("^(decision|pattern|pitfall):")) then
              ($seg | split(":") | .[0]) as $k |
              ($seg | sub("^[a-z]+:\\s*"; "")) as $v |
              .[$k] = (if .[$k] then .[$k] + " | " + $v else $v end) | .__last = $k
            elif .__last then
              .__last as $k | .[$k] = .[$k] + " | " + $seg
            else .
            end
          ) | del(.__last)) as $parsed |
          . + ($parsed | to_entries | map(select(.value != null and .value != "")) | from_entries)
        else
          . + {learning: $raw}
        end) |
        . + ({decision: $decision, pattern: $pattern, pitfall: $pitfall}
            | with_entries(select(.value != "")))
    ') || new_meta=$(echo "$cur_meta" | jq --arg l "$learning" '. + {learning: $l}' 2>/dev/null) || new_meta="$cur_meta"
    new_meta="${new_meta//\'/\'\'}"
    db_query "UPDATE nodes SET metadata='$new_meta', updated_at=CURRENT_TIMESTAMP WHERE id='$id';"
    score_learning "$id" 2>/dev/null || true

    # wv-18b8f5 (external code review round 3 re-audit): the parse above
    # only splits on a LITERAL ' | ' -- a learning that mentions two or more
    # of decision:/pattern:/pitfall: without ever using '|' to separate them
    # silently collapses everything into whichever marker appeared first
    # (see the jq filter above: split(" | ") on a string with no '|' yields
    # one segment, so only the FIRST marker's branch of the reduce ever
    # fires). The dropped markers become invisible prose with no error --
    # in particular, an embedded pitfall: that never became its own
    # metadata key is invisible to 'wv audit-pitfalls', which only indexes
    # the top-level key. Detected independently of the parse above (2+
    # distinct markers present, but no '|' anywhere to separate them) so
    # this warns even if the jq parse itself is later rewritten.
    local _marker_count=0
    [[ "$learning" == *[Dd][Ee][Cc][Ii][Ss][Ii][Oo][Nn]:* ]] && _marker_count=$((_marker_count + 1))
    [[ "$learning" == *[Pp][Aa][Tt][Tt][Ee][Rr][Nn]:* ]] && _marker_count=$((_marker_count + 1))
    [[ "$learning" == *[Pp][Ii][Tt][Ff][Aa][Ll][Ll]:* ]] && _marker_count=$((_marker_count + 1))
    if [ "$_marker_count" -ge 2 ] && [[ "$learning" != *"|"* ]]; then
        echo -e "${YELLOW}Warning: this learning mentions $_marker_count of decision:/pattern:/pitfall: with no '|' between them.${NC}" >&2
        echo -e "${YELLOW}  Only the FIRST marker was captured as a structured field -- the rest is embedded prose that audit-pitfalls and other category-based reads will never see.${NC}" >&2
        echo -e "${YELLOW}  Fix now: wv update $id --metadata='{\"pattern\":\"...\",\"pitfall\":\"...\"}' to split them out explicitly.${NC}" >&2
    fi

    # Soft format suggestion: nudge toward structured learning format
    local has_structured=false
    if [[ "$learning" == *"decision:"* ]] || [[ "$learning" == *"pattern:"* ]] || [[ "$learning" == *"pitfall:"* ]]; then
        has_structured=true
    fi
    if [ "$has_structured" = false ]; then
        echo -e "${YELLOW}Tip: structured learnings are more useful for future sessions${NC}" >&2
        echo -e "${YELLOW}  Format: --learning=\"decision: ... | pattern: ... | pitfall: ...\"${NC}" >&2
    fi
}

# Close linked GitHub issue with learnings + commit comment.
# Args: $1=id
_done_close_gh_issue() {
    local id="$1"

    if ! command -v gh >/dev/null 2>&1; then
        return 0
    fi

    # Read metadata for GH issue number
    # Note: pipefail is set globally — use intermediate variables to avoid
    # SIGPIPE (141) when jq closes stdin before sqlite3/gh finish writing.
    local meta meta_raw
    meta_raw=$(db_query_json "SELECT metadata FROM nodes WHERE id='$id';" 2>/dev/null || echo "[]")
    meta=$(echo "$meta_raw" | jq -r '.[0].metadata // "{}"' 2>/dev/null || echo "{}")
    if [[ "$meta" != "{"* ]]; then
        meta=$(echo "$meta" | jq -r '.' 2>/dev/null || echo "{}")
    fi
    local gh_num
    gh_num=$(echo "$meta" | jq -r '.gh_issue // empty' 2>/dev/null)
    if [ -z "$gh_num" ] || [ "$gh_num" = "null" ]; then
        return 0
    fi

    # One gh call per question (wv-481b9c): each costs 0.6-1.7 s, and this
    # path made six before the parent refresh. Repo name and URL in one view.
    local repo repo_url repo_json
    repo_json=$(gh repo view --json nameWithOwner,url 2>/dev/null || echo "")
    repo=$(jq -r '.nameWithOwner // empty' <<< "$repo_json" 2>/dev/null)
    repo_url=$(jq -r '.url // empty' <<< "$repo_json" 2>/dev/null)
    if [ -z "$repo" ]; then
        return 0
    fi

    # Build close comment with learnings from metadata
    local comment="Completed. Weave node \`$id\` closed."
    local l_decision l_pattern l_pitfall l_learning
    l_decision=$(echo "$meta" | jq -r '.decision // empty' 2>/dev/null)
    l_pattern=$(echo "$meta" | jq -r '.pattern // empty' 2>/dev/null)
    l_pitfall=$(echo "$meta" | jq -r '.pitfall // empty' 2>/dev/null)
    l_learning=$(echo "$meta" | jq -r '.learning // empty' 2>/dev/null)

    if [ -n "$l_decision" ] || [ -n "$l_pattern" ] || [ -n "$l_pitfall" ] || [ -n "$l_learning" ]; then
        comment="$comment

**Learnings:**"
        if [ -n "$l_decision" ]; then comment="$comment
- **Decision:** $l_decision"; fi
        if [ -n "$l_pattern" ]; then comment="$comment
- **Pattern:** $l_pattern"; fi
        if [ -n "$l_pitfall" ]; then comment="$comment
- **Pitfall:** $l_pitfall"; fi
        if [ -n "$l_learning" ]; then comment="$comment
- **Notes:** $l_learning"; fi
    fi

    # Find related commits via Weave-ID trailer
    local shas
    shas=$(git log --format="%H" --grep="Weave-ID: $id" --since="90 days ago" 2>/dev/null | head -10)
    if [ -z "$shas" ]; then
        shas=$(git log --format="%H" --grep="$id" --since="90 days ago" 2>/dev/null | head -10)
    fi
    if [ -n "$shas" ]; then
        comment="$comment

**Commits:**"
        for sha in $shas; do
            local short_sha subj
            short_sha=$(echo "$sha" | cut -c1-7)
            subj=$(git log --format="%s" -1 "$sha" 2>/dev/null)
            if [ -n "$repo_url" ]; then
                comment="$comment
- [\`$short_sha\`]($repo_url/commit/$sha) $subj"
            else
                comment="$comment
- \`$short_sha\` $subj"
            fi
        done
    fi

    # State and labels in one view; remove only the stale status labels the
    # issue carries, in one edit (none when it carries neither).
    local issue_json gh_state stale_labels
    issue_json=$(gh issue view "$gh_num" --repo "$repo" --json state,labels 2>/dev/null || echo "")
    gh_state=$(jq -r '.state // empty' <<< "$issue_json" 2>/dev/null)
    stale_labels=$(jq -r '[.labels[]?.name | select(. == "weave:active" or . == "weave:blocked")] | join(",")' \
        <<< "$issue_json" 2>/dev/null)
    if [ -n "$stale_labels" ]; then
        gh issue edit "$gh_num" --repo "$repo" --remove-label "$stale_labels" >/dev/null 2>&1 || true
    fi
    if [ "$gh_state" = "OPEN" ]; then
        if gh issue close "$gh_num" --repo "$repo" --comment "$comment" >/dev/null 2>&1; then
            echo -e "${GREEN}✓${NC} Closed GitHub issue #$gh_num" >&2
        else
            echo -e "${YELLOW}Warning: could not close GitHub issue #$gh_num${NC}" >&2
        fi
    fi

    # Refresh parent epic body (checkboxes + Mermaid) after child close
    _refresh_parent_gh "$id"
}

# Append completion record to trails.md (legacy breadcrumbs.md if not yet migrated).
# Args: $1=id
_done_write_trail() {
    local id="$1"

    if [ -z "${WEAVE_DIR:-}" ]; then
        return 0
    fi

    # Skip for custom DB paths (test isolation) — same guard as auto_sync.
    # A caller-supplied WV_DB means the active graph is not this repo's graph;
    # closing a scratch node must not append to the repo's trails.md
    # (codex finding 2026-06-12: temp-graph wv done dirtied repo trail state).
    [ -n "${WV_DB_CUSTOM:-}" ] && return 0

    # Prefer trails.md; only append to the legacy file if it still exists and
    # trails.md does not (cmd_load migrates it on the next load).
    local breadcrumb_file="$WEAVE_DIR/trails.md"
    if [ ! -f "$breadcrumb_file" ] && [ -f "$WEAVE_DIR/breadcrumbs.md" ]; then
        breadcrumb_file="$WEAVE_DIR/breadcrumbs.md"
    fi
    local node_alias
    node_alias=$(db_query "SELECT COALESCE(alias, '') FROM nodes WHERE id='$id';" 2>/dev/null || true)
    local label="$id"
    if [ -n "$node_alias" ]; then
        label="$id ($node_alias)"
    fi
    local unblocked
    # Unblocked means ready now, by the shared signal: a target a deferral or
    # another open blocker still holds is not reported (wv-31d8c2).
    unblocked=$(db_query "SELECT n.id FROM nodes n WHERE n.status='todo' AND ($(wv_blocking_reason n)) IS NULL AND n.id IN (SELECT target FROM edges WHERE source='$id' AND type='blocks');" 2>/dev/null | tr '\n' ', ' | sed 's/,$//')
    local next_ready
    next_ready=$(cmd_ready --json 2>/dev/null | jq -r '.[0].id // empty' 2>/dev/null || true)
    {
        echo ""
        echo "## $(date '+%Y-%m-%d %H:%M') — Completed $label"
        if [ -n "$unblocked" ]; then echo "- Unblocked: $unblocked"; fi
        if [ -n "$next_ready" ]; then echo "- Next ready: $next_ready"; fi
    } >> "$breadcrumb_file" 2>/dev/null || true
}

# _done_close_txn <id> <status-guard> <proposed-metadata-expr> [set-clause]
#
# The close as one write transaction: evaluate the close receipt
# (_policy_close_receipt_sql), then apply the UPDATE only when the receipt allows.
# BEGIN IMMEDIATE holds the write lock from the evaluation to the commit, so no
# threshold, exemption or metric can move between the decision and the close it
# governs. Prints "receipt:<json>" when a clause denied, else one
# "bypass:<json>" per clause the close passed only through quality_exempt
# (_policy_close_bypass_sql), then "changes:<n>". The nodes_policy_check trigger
# still guards the UPDATE, as a backstop only.
#
# Every path that sets status='done' closes through here (wv done, update,
# quick, resolve), so none reaches the trigger without a receipt (wv-957fc8).
# set-clause is the caller's full SET list and must set status='done' and, when
# it changes metadata, the same expression passed as proposed-metadata-expr.
_done_close_txn() {
    local id="$1" guard="$2" proposed="$3" set="${4:-}" id_esc
    id_esc=$(sql_escape "$id")
    [ -n "$set" ] || set="status='done', metadata = $proposed, updated_at = CURRENT_TIMESTAMP"
    db_query "BEGIN IMMEDIATE;
        SELECT 'from:' || status FROM nodes WHERE id='$id_esc';
        CREATE TEMP TABLE close_receipt AS $(_policy_close_receipt_sql "$id_esc" "$proposed");
        SELECT 'receipt:' || receipt FROM temp.close_receipt WHERE receipt IS NOT NULL;
        SELECT 'bypass:' || bypass FROM ($(_policy_close_bypass_sql "$id_esc" "$proposed"))
        WHERE NOT EXISTS (SELECT 1 FROM temp.close_receipt WHERE receipt IS NOT NULL);
        UPDATE nodes
        SET $set
        WHERE id='$id_esc' $guard
          AND NOT EXISTS (SELECT 1 FROM temp.close_receipt WHERE receipt IS NOT NULL);
        SELECT 'changes:' || changes();
        COMMIT;" 2>&1
}

# _done_policy_race_seam check|apply — test-only (WV_TEST_MODE=1 +
# WV_TEST_POLICY_RACE=1, tests/wv-test-hooks.registry): loosen every
# close-policy input after the close transaction has decided and before the
# decision is reported. A report that re-derived the verdict from live policy
# state would now name a different clause, or none. "check" validates the value
# before the close runs, so an unrecognised one fails every close rather than
# only the ones that reach the report.
_done_policy_race_seam() {
    [ -n "${WV_TEST_POLICY_RACE:-}" ] || return 0
    if [ "${WV_TEST_MODE:-}" != "1" ]; then
        [ "$1" = "check" ] && echo "wv done: WV_TEST_POLICY_RACE is set but WV_TEST_MODE=1 is not — ignoring it" >&2
        return 0
    fi
    if [ "$WV_TEST_POLICY_RACE" != "1" ]; then
        echo -e "${RED}Error: WV_TEST_POLICY_RACE='${WV_TEST_POLICY_RACE}' is not a recognised value (1)${NC}" >&2
        wv_call_reason invalid_argument
        return 1
    fi
    [ "$1" = "apply" ] || return 0
    db_query "UPDATE policy_thresholds SET value = 1e9 WHERE key LIKE 'mccabe_max%';
        UPDATE policy_thresholds SET value = 0 WHERE key IN ('trend_deteriorating', 'test_gate');
        INSERT OR IGNORE INTO quality_exempt(path_pattern, reason) VALUES ('%', 'WV_TEST_POLICY_RACE');" >/dev/null
}

# _done_record_policy_receipt <id> <receipt-json>
#
# Record a denying close receipt as the call's verdict, then print the
# human-facing GraphPolicyViolation payload from the same receipt. Nothing here
# queries policy state: the receipt already names the clause and the values it
# was decided on, and a malformed completion scope is input validation rather
# than a policy decision. Returns nonzero when the evidence could not be written.
_done_record_policy_receipt() {
    local id="$1" receipt="$2" rule clause reason rc=0
    rule=$(jq -r '.rule' <<< "$receipt")
    clause=$(jq -c '.clause' <<< "$receipt")
    reason=$(jq -r '.clause.reason // ""' <<< "$receipt")
    case "$rule" in
        completion_scope_integrity)
            if [ "$reason" = "malformed_scope" ]; then
                wv_policy_refusal input_validation "the completion scope has no usable shape" || rc=1
            else
                wv_policy_verdict completion_scope_integrity deny yes "" "$reason" "$clause" || rc=1
            fi ;;
        close_complexity_ceiling)
            wv_policy_verdict close_complexity_ceiling deny no "" "" "$clause" || rc=1 ;;
        close_trend_not_deteriorating)
            wv_policy_verdict close_trend_not_deteriorating deny no "" "" "$clause" || rc=1 ;;
        close_tests_not_red)
            wv_policy_verdict close_tests_not_red deny no "" "" "$clause" || rc=1 ;;
        *)
            wv_policy_refusal infrastructure_failure "the close receipt names no declared rule" || rc=1 ;;
    esac
    echo "GraphPolicyViolation: $(jq -c --arg id "$id" \
        '{error: "GraphPolicyViolation", node_id: $id} + (.clause | del(.reason))
         + (if .clause.reason then {detail: .clause.reason} else {} end)' <<< "$receipt")" >&2
    # wv-6657dd: cmd_done resyncs the policy tables before the close, so a block
    # on a config-exempt path should be impossible; if one slips through anyway,
    # name the drift instead of reporting stale policy as real debt.
    local path
    path=$(jq -r '.clause.path // ""' <<< "$receipt")
    if [ -n "$path" ] && _quality_conf_declares_exempt "$path"; then
        echo -e "${YELLOW}  advisory: $path is exempt in ${WEAVE_DIR}/quality.conf but the enforced quality_exempt table is stale — run 'wv load' to resync${NC}" >&2
    fi
    return "$rc"
}


# _done_children_gate <id> — refuse to close a node over an open implements
# child that nothing accounts for (ontology S2, wv-76b361; 2.0 plan ordering
# rule 4). A child is accounted for when it is closed, parked (metadata.deferred
# with a deferred_reason), linked by a resolves edge, or has another implements
# parent still open (wv_unaccounted_child_sql). Every close path reaches it.
_done_children_gate() {
    local id="$1" id_esc open
    id_esc=$(sql_escape "$id")
    if ! open=$(db_query "SELECT c.id || ' [' || c.status || '] ' || substr(c.text, 1, 60)
            FROM edges e JOIN nodes c ON c.id = e.source
            WHERE e.type = 'implements' AND e.target = '$id_esc' AND $(wv_unaccounted_child_sql c "'$id_esc'")
            ORDER BY c.id;"); then
        wv_policy_refusal infrastructure_failure "could not read the node's open children"
        echo -e "${RED}Error: could not read $id's open children${NC}" >&2
        return 1
    fi
    if [ -z "$open" ]; then
        wv_policy_verdict close_children_accounted allow no "" "no open child is unaccounted for"
        return 0
    fi
    wv_policy_verdict close_children_accounted deny yes "" "open children: $(cut -d' ' -f1 <<< "$open" | tr '\n' ' ' | sed 's/ $//')"
    echo -e "${RED}Error: $id has open children that nothing accounts for:${NC}" >&2
    sed 's/^/  /' <<< "$open" >&2
    echo "  For each: close it; park it (wv update <child> --metadata='{\"deferred\":true,\"deferred_reason\":\"...\"}');" >&2
    echo "  move it under an open parent (wv link <child> <parent> --type=implements, then wv unlink <child> $id --type=implements);" >&2
    echo "  or link it to its finding (wv link <child> <finding> --type=resolves)." >&2
    return 1
}

# _close_children_not_engaged <why> — a call whose operation can close a node
# but closed none; the children rule examined it and had nothing to refuse.
_close_children_not_engaged() {
    wv_policy_verdict close_children_accounted allow no "" "$1"
}

# _done_close <id> <status-guard> <proposed-metadata-expr> [set-clause]
# Run the close transaction and classify its outcome: a denying receipt, the
# trigger backstop firing (the receipt and trigger disagreed), any other
# database failure, or a node that changed state first.
_done_close() {
    local id="$1" guard="$2" proposed="$3" set="${4:-}" out rc receipt
    _done_policy_race_seam check || return 1
    _done_children_gate "$id" || return 1
    # The same condition guards the UPDATE, so a child reopened after the gate
    # stops the close instead of slipping under it.
    local id_esc
    id_esc=$(sql_escape "$id")
    guard="$guard AND NOT EXISTS (SELECT 1 FROM edges ce JOIN nodes c ON c.id = ce.source
        WHERE ce.type = 'implements' AND ce.target = '$id_esc' AND $(wv_unaccounted_child_sql c "'$id_esc'"))"
    out=$(_done_close_txn "$id" "$guard" "$proposed" "$set")
    rc=$?
    _done_policy_race_seam apply
    receipt=$(sed -n 's/^receipt://p' <<< "$out")
    if [ -n "$receipt" ]; then
        _done_record_policy_receipt "$id" "$receipt"
        return 1
    fi
    if [ "$rc" -ne 0 ]; then
        if grep -q "GraphPolicyViolation" <<< "$out"; then
            wv_policy_refusal infrastructure_failure "the policy trigger refused a close its receipt allowed"
        fi
        echo "$out" >&2
        return 1
    fi
    if [ "$(sed -n 's/^changes://p' <<< "$out")" != "1" ]; then
        wv_policy_refusal expected_conflict "node changed state between the checks and the close"
        echo -e "${RED}Error: node $id changed state before completion; audit was not written${NC}" >&2
        return 1
    fi
    # The close has committed, so a failed bypass write cannot undo it: evidence
    # mode fails the call closed inside the emitter, and outside it the caller
    # must still finish the close it made.
    local bypass bypassed=""
    while IFS= read -r bypass; do
        [ -n "$bypass" ] || continue
        _done_record_policy_bypass "$bypass"
        bypassed+=" $(jq -r '.rule' <<< "$bypass")"
    done < <(sed -n 's/^bypass://p' <<< "$out")
    # Every clause the receipt judged, and did not see bypassed, let the close
    # through; say so, or the close is never countable (wv-15422b). The
    # receipt only judges active -> done, so any other close did not engage it.
    if [ "$(sed -n 's/^from://p' <<< "$out")" = "active" ]; then
        _close_rules_passed "$bypassed"
    else
        _close_rules_not_engaged "not an active-to-done transition"
    fi
    return 0
}

# _close_rules_passed <bypassed-rules> — the receipt judged the close and no
# clause denied it; a clause already recorded as bypassed is not repeated.
_close_rules_passed() {
    [[ " $1 " == *" close_complexity_ceiling "* ]] ||
        wv_policy_verdict close_complexity_ceiling allow no "" "no touched file over its complexity ceiling"
    [[ " $1 " == *" close_trend_not_deteriorating "* ]] ||
        wv_policy_verdict close_trend_not_deteriorating allow no "" "no touched file on a gated deteriorating trend"
    [[ " $1 " == *" close_tests_not_red "* ]] ||
        wv_policy_verdict close_tests_not_red allow no "" "no touched file with a gated red or stale test"
    wv_policy_verdict completion_scope_integrity allow no "" "the completion scope, if any, is valid"
}

# _close_rules_not_engaged <why> — a call whose operation can close a node
# (update, bulk-update, quick, resolve, ...) but did not perform an
# active-to-done close in this call. The close rules examined it and had
# nothing to refuse; recorded so the call can be countable (wv-15422b).
_close_rules_not_engaged() {
    wv_policy_verdict close_complexity_ceiling allow no "" "$1"
    wv_policy_verdict close_trend_not_deteriorating allow no "" "$1"
    wv_policy_verdict close_tests_not_red allow no "" "$1"
    wv_policy_verdict completion_scope_integrity allow no "" "$1"
}

# _done_record_policy_bypass <bypass-json>
#
# Record a close that a clause would have denied but for quality_exempt as that
# rule's allow, with the exempt pattern as its bypass (wv-ef00f7), the way a
# command gate records its override flag. Only called once the close committed,
# so the allow names a close that happened.
_done_record_policy_bypass() {
    local rule bypass clause
    rule=$(jq -r '.rule' <<< "$1")
    bypass=$(jq -r '.bypass' <<< "$1")
    clause=$(jq -c '.clause' <<< "$1")
    case "$rule" in
        close_complexity_ceiling)
            wv_policy_verdict close_complexity_ceiling allow no "$bypass" "" "$clause" ;;
        close_trend_not_deteriorating)
            wv_policy_verdict close_trend_not_deteriorating allow no "$bypass" "" "$clause" ;;
        close_tests_not_red)
            wv_policy_verdict close_tests_not_red allow no "$bypass" "" "$clause" ;;
        *)
            wv_policy_refusal infrastructure_failure "the close bypass names no declared rule" ;;
    esac
}

# _done_parse_args <args...> — cmd_done's flags into its locals (dynamic scope).
_done_parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --reason=*) reason="${1#*=}" ;;
            --learning=*) learning="${1#*=}" ;;
            --decision=*) decision="${1#*=}" ;;
            --pattern=*) pattern="${1#*=}" ;;
            --pitfall=*) pitfall="${1#*=}" ;;
            --learning-file=*) learning_file="${1#*=}" ;;
            --no-warn) no_warn=1 ;;
            --skip-verification) skip_verification=1 ;;
            --acknowledge-overlap) acknowledge_overlap=1 ;;
            --no-overlap-check) no_overlap_check=1 ;;
            --json) format="json" ;;
            --verification-method=*) verification_method="${1#*=}" ;;
            --verification-evidence=*) verification_evidence="${1#*=}" ;;
            --verification-evidence-file=*) verification_evidence_file="${1#*=}" ;;
            --no-gh) no_gh=1 ;;
            --force) force=1 ;;
            --allowed-tools=*) allowed_tools_raw="${1#--allowed-tools=}" ;;
            --completion-files=*) completion_files_raw="${1#*=}"; completion_files_set=1 ;;
            *) _wv_reject_arg "done" "$1"; return 1 ;;
        esac
        shift
    done
}

# _done_refuse_staged_work — no close over staged, uncommitted work (wv-b026bb).
# A refused commit leaves its files staged. Closing then left the next commit
# with no active claim, and wv update --status=active could not undo it. The
# node stays active here, claim kept, so the retried commit passes. --force
# closes anyway, as GitHub sync does for an issue closed outside this checkout.
_done_refuse_staged_work() {
    local root staged
    [ "$force" = 1 ] && return 0
    root=$(git rev-parse --show-toplevel 2>/dev/null) || return 0
    staged=$(wv_staged_non_graph_state "$root") || staged="(the staged files could not be listed)"
    [ -n "$staged" ] || return 0
    {
        echo -e "${RED}Error: not closing $id: files outside graph state are staged but not committed:${NC}"
        printf '%s\n' "$staged" | sed 's/^/  /'
        echo "  Commit them first (a refused commit leaves its files staged); $id stays active, so the commit's claim check passes."
        echo "  To close anyway: wv done $id --force"
        echo "  A node already closed over staged work is restored with: wv work <id> --reopen"
    } >&2
    wv_call_reason policy_denied
    return 1
}

# _done_resolve_learning — read the option files and compose the structured
# learning from --decision/--pattern/--pitfall, into cmd_done's locals.
_done_resolve_learning() {
    if [ -n "$learning_file" ]; then
        local _raw_learning
        _raw_learning=$(_done_read_option_file "--learning-file" "$learning_file") || return 1
        # Newline-delimited structured form → pipe-delimited for existing parser
        if grep -qE '^(decision|pattern|pitfall):' <<< "$_raw_learning"; then
            local _ld _lp _lf
            _ld=$(echo "$_raw_learning" | grep '^decision:' | head -1 | sed 's/^decision:[[:space:]]*//')
            _lp=$(echo "$_raw_learning" | grep '^pattern:'  | head -1 | sed 's/^pattern:[[:space:]]*//')
            _lf=$(echo "$_raw_learning" | grep '^pitfall:'  | head -1 | sed 's/^pitfall:[[:space:]]*//')
            learning=""
            [ -n "$_ld" ] && learning="decision: $_ld"
            [ -n "$_lp" ] && learning="${learning:+$learning | }pattern: $_lp"
            [ -n "$_lf" ] && learning="${learning:+$learning | }pitfall: $_lf"
        else
            learning="$_raw_learning"
        fi
    fi
    if [ -n "$verification_evidence_file" ]; then
        verification_evidence=$(_done_read_option_file "--verification-evidence-file" "$verification_evidence_file") || return 1
    fi

    # Explicit learning fields are first-class inputs. Build the structured
    # form for flags-only closes so the existing overlap and hygiene checks run,
    # then let the explicit values override any same-named inline marker.
    if [ -z "$learning" ] && { [ -n "$decision" ] || [ -n "$pattern" ] || [ -n "$pitfall" ]; }; then
        [ -n "$decision" ] && learning="decision: $decision"
        [ -n "$pattern" ] && learning="${learning:+$learning | }pattern: $pattern"
        [ -n "$pitfall" ] && learning="${learning:+$learning | }pitfall: $pitfall"
    fi
    return 0
}

# _done_check_node — the node exists, is not already done, and is active when a
# completion scope is given; sets cmd_done's node_status.
_done_check_node() {
    # Verify node exists
    local exists
    exists=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$id';")
    if [ "$exists" = "0" ]; then
        wv_policy_refusal input_validation "close names a node that does not exist" not_found
        echo -e "${RED}Error: node $id not found${NC}" >&2
        return 1
    fi
    node_status=$(db_query "SELECT status FROM nodes WHERE id='$id';")
    if [ "$node_status" = "done" ]; then
        wv_policy_refusal expected_conflict "node already closed"
        echo -e "${RED}Error: node $id is already done; completion audit was not changed${NC}" >&2
        return 1
    fi
    if [ "$completion_files_set" = "1" ] && [ "$node_status" != "active" ]; then
        wv_policy_refusal input_validation "--completion-files on a node that is not active" invalid_argument
        echo -e "${RED}Error: --completion-files requires an active node (current: $node_status)${NC}" >&2
        return 1
    fi
    return 0
}

# _done_build_scope — validate --completion-files and build cmd_done's
# scope_json/scope_object/scope_esc.
_done_build_scope() {
    # A completion scope narrows quality policy only; node_files remains an
    # append-only impact history. Require canonical repo-relative paths and
    # existing attribution before durably recording the audited scope.
    if [ "$completion_files_set" = "1" ]; then
        scope_json='[]'
        local scope_path scope_count
        IFS=',' read -ra _done_scope_parts <<< "$completion_files_raw"
        for scope_path in "${_done_scope_parts[@]}"; do
            if [ -z "$scope_path" ] || [[ "$scope_path" = /* ]] || [[ "$scope_path" = ./* ]] ||
               [[ "$scope_path" = */ ]] || [[ "$scope_path" = *//* ]] ||
               [[ "/$scope_path/" = */./* ]] || [[ "/$scope_path/" = */../* ]]; then
                wv_policy_refusal input_validation "--completion-files path is not normalized and repo-relative" invalid_argument
                echo -e "${RED}Error: --completion-files requires nonempty normalized repo-relative paths (invalid: '$scope_path')${NC}" >&2
                return 1
            fi
            scope_count=$(db_query "SELECT COUNT(*) FROM node_files WHERE node_id='$id' AND path='$(sql_escape "$scope_path")';" 2>/dev/null || echo 0)
            if [ "$scope_count" = "0" ]; then
                wv_policy_verdict completion_scope_integrity deny yes "" \
                    "completion scoped to a file the node never touched"
                echo -e "${RED}Error: completion file '$scope_path' is not attributed to node $id${NC}" >&2
                return 1
            fi
            scope_json=$(jq -c --arg p "$scope_path" '. + [$p] | unique' <<< "$scope_json")
        done
        [ "$(jq 'length' <<< "$scope_json")" -gt 0 ] || { echo -e "${RED}Error: --completion-files cannot be empty${NC}" >&2; wv_call_reason invalid_argument; return 1; }
        scope_object=$(jq -cn --slurpfile files <(printf '%s' "$scope_json") --arg set_at "$(date -u '+%Y-%m-%dT%H:%M:%SZ')" --arg attempt_id "$(wv_now ns)-$$-$RANDOM" '{files:$files[0],set_at:$set_at,attempt_id:$attempt_id}')
        scope_esc=$(sql_escape "$scope_object")
    fi
    return 0
}

# _done_write_verification — persist inline --verification-* metadata before
# the close, so the pre-close hook sees it on any re-check.
_done_write_verification() {
    # Write inline verification metadata immediately so the pre-close hook
    # sees it on any subsequent re-check (and for auditability).
    if [ -n "$verification_method" ] || [ -n "$verification_evidence" ]; then
        local ver_json ver_json_esc
        ver_json=$(jq -n \
            --arg m "$verification_method" \
            --arg e "$verification_evidence" \
            '{verification_method: $m, verification_evidence: $e} | with_entries(select(.value != ""))')
        ver_json_esc="${ver_json//\'/\'\'}"
        if ! db_query "UPDATE nodes
            SET metadata = json_patch(COALESCE(metadata,'{}'), json('$ver_json_esc'))
            WHERE id='$id';"; then
            echo -e "${RED}Error: failed to write verification metadata for $id — node not closed${NC}" >&2
            return 1
        fi
    fi
    return 0
}

# _done_gate_pending — close_awaits_human_verification: returns 2 while the node
# waits for human verification, unless --acknowledge-overlap; may restore the
# pending learning into cmd_done's learning.
_done_gate_pending() {
    local pending_reason pending_resume_cmd
    pending_reason=$(echo "$node_meta" | jq -r '.pending_close.reason // empty' 2>/dev/null || echo "")
    pending_resume_cmd=$(echo "$node_meta" | jq -r '.pending_close.resume_command // empty' 2>/dev/null || echo "")
    if [ -n "$pending_reason" ] && [ "$acknowledge_overlap" = "1" ]; then
        wv_policy_verdict close_awaits_human_verification allow yes --acknowledge-overlap \
            "closed while waiting for human verification"
    elif [ -n "$pending_reason" ]; then
        wv_policy_verdict close_awaits_human_verification deny yes "" \
            "the node is waiting for human verification"
        echo -e "${YELLOW}⚠ Node $id is waiting for human verification before close${NC}" >&2
        if [ -n "$pending_resume_cmd" ]; then
            echo -e "${YELLOW}  Resume with: $pending_resume_cmd${NC}" >&2
        fi
        return 2
    fi
    [ -n "$pending_reason" ] ||
        wv_policy_verdict close_awaits_human_verification allow no "" "not waiting for human verification"
    if [ "$acknowledge_overlap" = "1" ] && [ -z "$learning" ]; then
        learning=$(echo "$node_meta" | jq -r '.pending_close.learning // empty' 2>/dev/null || echo "")
    fi
    return 0
}

# _done_gate_learning — close_requires_learning, recording which bypass (if any)
# let a learning-less close through.
_done_gate_learning() {
    # Require --learning or --skip-verification for closure quality
    # Bypass: WV_REQUIRE_LEARNING=0 (for tests), --no-warn (for recovery/internal)
    # A close with no learning records which bypass let it through.
    if [ -z "$learning" ]; then
        local learning_bypass=""
        if [ "$skip_verification" != "0" ]; then learning_bypass="--skip-verification"
        elif [ "$no_warn" != "0" ]; then learning_bypass="--no-warn"
        elif [ "${WV_REQUIRE_LEARNING:-1}" != "1" ]; then learning_bypass="WV_REQUIRE_LEARNING=0"
        fi
        [ -n "$learning_bypass" ] && wv_policy_verdict close_requires_learning allow no "$learning_bypass" \
            "closed without a learning"
    else
        wv_policy_verdict close_requires_learning allow no "" "the close records a learning"
    fi
    if [ "${WV_REQUIRE_LEARNING:-1}" = "1" ] && [ -z "$learning" ] && [ "$skip_verification" = "0" ] && [ "$no_warn" = "0" ]; then
        wv_policy_verdict close_requires_learning deny no "" "a close records what the next session would get wrong"
        echo -e "${RED}Error: --learning=\"...\" or --skip-verification required${NC}" >&2
        echo -e "  Capture what future sessions would get wrong without this:" >&2
        echo -e "  wv done $id --learning=\"...\" --verification-method=\"make check\" --verification-evidence=\"N passed\"" >&2
        echo -e "  wv done $id --skip-verification  # for trivial work" >&2
        return 1
    fi
    return 0
}

# _done_warn_childless_epic — advisory for an epic closed with no implements children.
_done_warn_childless_epic() {
    # Warn if closing an epic with no tracked children (implements edges)
    local node_type
    node_type=$(db_query "SELECT $(wv_kind_sql) FROM nodes WHERE id='$id';" 2>/dev/null || true)
    if [ "$node_type" = "epic" ]; then
        local child_count
        child_count=$(db_query "SELECT COUNT(*) FROM edges WHERE target='$id' AND type='implements';" 2>/dev/null || echo "0")
        if [ "$child_count" = "0" ]; then
            echo -e "${YELLOW}⚠ Epic closed with no tracked children — sub-tasks were never linked via --parent or wv link${NC}" >&2
            echo -e "${YELLOW}  Future sessions cannot use wv context or wv path to navigate this epic's work${NC}" >&2
        fi
    fi
    return 0
}

# _done_apply_learning_and_tools — store the learning (returns 2 when overlap
# parks the close as pending) and any --allowed-tools.
_done_apply_learning_and_tools() {
    # Store learning in metadata if provided
    if [ -n "$learning" ]; then
        # Strip ANSI escape codes (color sequences leak from terminal output)
        learning=$(printf '%s' "$learning" | LC_ALL=C sed $'s/\e\\[[0-9;]*[a-zA-Z]//g')
        _done_store_learning "$id" "$learning" "$acknowledge_overlap" "$no_overlap_check" \
            "$decision" "$pattern" "$pitfall"
        if [ "$_done_pending_close" = true ]; then
            return 2
        fi
    else
        wv_policy_verdict learning_overlap_advisory allow no "" "no learning to compare"
    fi

    # Write allowed_tools to metadata if supplied at close time
    if [ -n "$allowed_tools_raw" ]; then
        local tools_json
        tools_json=$(_parse_allowed_tools "$allowed_tools_raw")
        if [ -n "$tools_json" ]; then
            local tools_esc="${tools_json//\'/\'\'}"
            db_query "UPDATE nodes SET metadata=json_set(COALESCE(metadata,'{}'), '\$.allowed_tools', json('$tools_esc')), updated_at=CURRENT_TIMESTAMP WHERE id='$(sql_escape "$id")';" 2>/dev/null || true
        fi
    fi
    return 0
}

# _done_report — the close's JSON or text report, including the stored learning keys.
_done_report() {
    local historical_files policy_files scope_mode
    historical_files=$(db_query "SELECT COUNT(*) FROM node_files WHERE node_id='$(sql_escape "$id")';" 2>/dev/null || echo 0)
    policy_files="$historical_files"
    scope_mode="legacy"
    if [ "$completion_files_set" = "1" ]; then
        policy_files=$(jq 'length' <<< "$scope_json")
        scope_mode="explicit"
    fi

    if [ "$format" = "json" ]; then
        local text
        text=$(db_query "SELECT text FROM nodes WHERE id='$id';")
        jq -n --arg id "$id" --arg text "$text" --arg status "done" \
            --arg scope_mode "$scope_mode" --argjson historical_files "$historical_files" --argjson policy_files "$policy_files" \
            '{"id": $id, "text": $text, "status": $status, "completion_scope": {"mode": $scope_mode, "historical_files": $historical_files, "policy_files": $policy_files}}'
    else
        echo -e "${GREEN}✓${NC} Closed: $id"
        echo "  Completion scope: $scope_mode ($policy_files policy / $historical_files historical files)"
        # Show what learning was actually stored — makes silent loss immediately visible
        if [ -n "$learning" ]; then
            local _l_meta _l_keys _l_hygiene
            _l_meta=$(db_query "SELECT metadata FROM nodes WHERE id='$id';" 2>/dev/null || echo "{}")
            _l_keys=$(echo "$_l_meta" | jq -r '
                [ (if .decision then "decision" else empty end),
                  (if .pattern  then "pattern"  else empty end),
                  (if .pitfall  then "pitfall"  else empty end),
                  (if .learning then "learning" else empty end)
                ] | join(", ")
            ' 2>/dev/null || echo "")
            _l_hygiene=$(echo "$_l_meta" | jq -r '.learning_hygiene // empty' 2>/dev/null || echo "")
            if [ -n "$_l_keys" ]; then
                if [ -n "$_l_hygiene" ]; then
                    echo "  Learning saved: $_l_keys (hygiene: $_l_hygiene)"
                else
                    echo "  Learning saved: $_l_keys"
                fi
            else
                echo -e "${YELLOW}  ⚠ Learning was not saved${NC}" >&2
            fi
        fi
    fi
}

# _done_post_close_advisories — write-time validation, the test_gate=warn
# advisory and open findings; sets the closing phase between them.
_done_post_close_advisories() {
    # Write-time validation warnings (stderr; suppress for --skip-verification / --json / --no-warn)
    if [ "$no_warn" != "1" ] && [ "${WV_NO_WARN:-0}" != "1" ] && [ "$skip_verification" != "1" ] && [ "$format" != "json" ]; then
        validate_on_done "$id"
    fi

    # Test-correctness advisory (P6c, test_gate=warn). At test_gate=1 the trigger
    # does NOT abort (it only fires at >=2); surface red/stale touched files as a
    # non-blocking warning so the soft level still has teeth. The query honors
    # quality_exempt and node-type exemptions (mirroring the trigger's block clause);
    # the standard suppression flags silence it. block (>=2) already hard-blocked
    # above, so this only adds signal at the warn level.
    if [ "$no_warn" != "1" ] && [ "${WV_NO_WARN:-0}" != "1" ] && [ "$skip_verification" != "1" ] && [ "$format" != "json" ]; then
        local _tg_level
        _tg_level=$(db_query "SELECT CAST(value AS INTEGER) FROM policy_thresholds WHERE key='test_gate';" 2>/dev/null || echo "0")
        if [ "${_tg_level:-0}" = "1" ]; then
            local _tg_bad
            _tg_bad=$(db_query "
                SELECT nf.path || ' (' || fts.state || ')'
                FROM node_files nf
                JOIN nodes n ON n.id=nf.node_id
                JOIN file_test_status fts ON fts.path = nf.path
                WHERE nf.node_id='$(sql_escape "$id")'
                  AND (json_type(n.metadata, '\$.completion_scope.files') IS NULL
                       OR nf.path IN (SELECT value FROM json_each(n.metadata, '\$.completion_scope.files')))
                  AND fts.state IN ('red','stale')
                  AND COALESCE((SELECT $(wv_kind_sql) FROM nodes WHERE id='$(sql_escape "$id")'), '') NOT IN ('finding','epic','session_history')
                  AND NOT EXISTS (
                      SELECT 1 FROM quality_exempt qe
                      WHERE nf.path LIKE CASE WHEN qe.path_pattern LIKE '%/' THEN qe.path_pattern || '%' ELSE qe.path_pattern END
                  );
            " 2>/dev/null || true)
            if [ -n "$_tg_bad" ]; then
                echo -e "${YELLOW}  ⚠ Test correctness (test_gate=warn) — touched files without a fresh green result:${NC}" >&2
                while IFS= read -r _p; do
                    [ -n "$_p" ] && echo -e "    ${YELLOW}·${NC} $_p" >&2
                done <<< "$_tg_bad"
                echo -e "    ${YELLOW}Re-run the mapped suite(s), or set test_gate=block to enforce.${NC}" >&2
            fi
        fi
    fi

    wv_set_phase "closing"

    # Advisory: open finding nodes that reference this node as source_node.
    # Emitted on close so the author can triage while context is fresh.
    if [ "$format" != "json" ] && [ "${WV_NO_WARN:-0}" != "1" ]; then
        local _open_findings
        _open_findings=$(db_query "
            SELECT id || ' — ' || substr(text, 1, 60)
            FROM nodes
            WHERE json_extract(metadata, '\$.source_node') = '$id'
              AND $(wv_kind_sql) = 'finding'
              AND status != 'done';
        " 2>/dev/null || true)
        if [ -n "$_open_findings" ]; then
            echo -e "${YELLOW}  ⚠ Open findings referencing this node — review or close:${NC}" >&2
            while IFS= read -r _f; do
                echo -e "    ${YELLOW}·${NC} $_f" >&2
            done <<< "$_open_findings"
        fi
    fi
}

# _done_commit_close — the close itself: status, released claim, completion
# scope, primary, commit aggregation and the unblock cascade.
_done_commit_close() {
    # === Close: update status, release claim, clear primary, aggregate commits ===
    local completion_metadata_expr="json_remove(COALESCE(metadata,'{}'), '$.claimed_by', '$.pending_close', '$.needs_human_verification', '$.completion_scope')"
    if [ "$completion_files_set" = "1" ]; then
        completion_metadata_expr="json_set(json_remove(COALESCE(metadata,'{}'), '$.claimed_by', '$.pending_close', '$.needs_human_verification'), '$.completion_scope', json('$scope_esc'))"
    fi
    if [ "${_WV_SHIP_DURABLE_CLOSE:-0}" = "1" ]; then
        completion_metadata_expr="json_set($completion_metadata_expr, '$.ship_pending', json('true'), '$.ship_pending_mode', 'post_close')"
    fi
    local done_status_guard="AND status='$(sql_escape "$node_status")'"
    _done_close "$id" "$done_status_guard" "$completion_metadata_expr" || return 1

    local primary
    primary=$(get_primary_node 2>/dev/null || echo "")
    if [ "$primary" = "$id" ]; then
        clear_primary_node
    fi

    _store_node_commits "$id" 2>/dev/null || true
    local parent_epic
    parent_epic=$(db_query "SELECT target FROM edges WHERE source='$(sql_escape "$id")' AND type='implements' LIMIT 1;" 2>/dev/null || true)
    if [ -n "$parent_epic" ]; then
        _aggregate_epic_commits "$parent_epic" 2>/dev/null || true
    fi

    # Auto-unblock nodes that were only blocked by this one
    _do_unblock_cascade "$id"
    return 0
}

# _done_post_close_notify — GitHub issue close, context cache and progress notification.
_done_post_close_notify() {
    # === Post-close: GH issue, cache, notifications, trails ===
    [ "$no_gh" = "0" ] && _done_close_gh_issue "$id"

    # Invalidate context cache for completed node and any nodes it was blocking
    local affected_nodes
    affected_nodes=$(db_query "SELECT target FROM edges WHERE source='$id' AND type='blocks';" | tr '\n' ' ')
    # shellcheck disable=SC2086  # word-split intentional — affected_nodes is space-delimited ID list
    invalidate_context_cache "$id" $affected_nodes

    # Live progress notification to GitHub
    if [ -n "$learning" ]; then
        gh_notify "$id" "done" --learning="$learning"
    else
        gh_notify "$id" "done"
    fi
}

cmd_done() {
    local id="${1:-}"
    local reason=""
    local learning=""
    local decision=""
    local pattern=""
    local pitfall=""
    local learning_file=""
    local no_warn=0
    local skip_verification=0
    local acknowledge_overlap=0
    local no_overlap_check=0
    local format="text"
    local verification_method=""
    local verification_evidence=""
    local verification_evidence_file=""
    local no_gh=0
    local allowed_tools_raw=""
    local completion_files_raw=""
    local completion_files_set=0
    local force=0

    shift || true
    _done_parse_args "$@" || return 1

    _done_resolve_learning || return 1

    if [ -z "$id" ]; then
        echo -e "${RED}Error: node ID required${NC}" >&2
        wv_call_reason invalid_argument
        return 1
    fi

    # Validate ID format (SQL injection prevention)
    validate_id "$id" || return 1

    # wv-6657dd: the quality gate is a SQL trigger reading the quality_exempt
    # and policy_thresholds TABLES, which only _load_quality_config writes. Sync
    # them from .weave/quality.conf before the close can fire that trigger, so
    # the gate enforces the committed policy rather than whatever was loaded
    # last. Cheap: two file hashes, and a reload only when they changed.
    _ensure_quality_config_fresh 2>/dev/null || true

    local node_status
    _done_check_node || return 1
    _done_refuse_staged_work || return 1

    # Before anything below writes to the node: a refused finding close leaves
    # it as it was, less this agent's claim (wv-61e8ca). This ran after
    # _done_write_verification, so a refusal still persisted the
    # --verification-* metadata of a close that never happened.
    if ! _done_require_finding_metadata "$id" "$(_done_read_metadata "$id")"; then
        _done_release_own_claim "$id"
        return 1
    fi

    local scope_json="" scope_object="" scope_esc=""
    _done_build_scope || return 1

    _done_write_verification || return 1

    local node_meta
    node_meta=$(_done_read_metadata "$id")
    _done_gate_pending || return $?

    _done_gate_learning || return 1

    _done_warn_childless_epic

    _done_apply_learning_and_tools || return $?

    # Refresh file_metrics and trend signals from quality.db before the gate UPDATE.
    _done_refresh_file_metrics "$id" "$scope_json" || return 1
    _done_refresh_trend_signals "$id" "$scope_json" || return 1
    # Refresh test-correctness status from the ledger (best-effort; never blocks).
    _done_refresh_test_status "$id" "$scope_json" || true

    _done_commit_close || return 1

    # Durability gate (wv-18841c). Every mutation this closure makes to the graph
    # is above this line; everything below reports it or acts on it. Refusing
    # here is what keeps the GitHub issue open, the trail unwritten and the
    # "✓ Closed" line unprinted when the closure did not reach state.sql — a
    # closed issue over a vanished closure is worse than no closure at all.
    persist_or_refuse "$id" --force || return 1

    _done_report

    _done_post_close_advisories

    _done_post_close_notify

    _done_write_trail "$id"
    # Second persist, for the post-close writes only (cache invalidation, the
    # unblock cascade's own rows). The closure itself was already gated above,
    # so a failure here cannot make a reported closure a lie — it warns.
    auto_sync_or_warn --force
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_batch_done — Close multiple nodes at once
# ═══════════════════════════════════════════════════════════════════════════

cmd_batch_done() {
    local learning=""
    local no_warn=0
    local no_gh=0
    local ids=()

    while [ $# -gt 0 ]; do
        case "$1" in
            --learning=*) learning="${1#*=}" ;;
            --no-warn) no_warn=1 ;;
            --no-gh) no_gh=1 ;;
            wv-*) ids+=("$1") ;;
        esac
        shift
    done

    if [ ${#ids[@]} -eq 0 ]; then
        echo -e "${RED}Error: at least one node ID required${NC}" >&2
        echo "Usage: wv batch-done <id1> <id2> ... [--learning=\"...\"] [--no-warn] [--no-gh]" >&2
        return 1
    fi

    local closed=0 failed=0
    for id in "${ids[@]}"; do
        local args=("$id")
        [ -n "$learning" ] && args+=("--learning=$learning")
        [ "$no_warn" = "1" ] && args+=("--no-warn")
        [ "$no_gh" = "1" ] && args+=("--no-gh")

        if cmd_done "${args[@]}"; then
            ((closed++))
        else
            ((failed++))
        fi
    done

    echo ""
    echo -e "${GREEN}Batch complete:${NC} $closed closed, $failed failed (of ${#ids[@]} total)"
    [ "$failed" -eq 0 ]
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_bulk_update — Update multiple nodes from JSON on stdin
# ═══════════════════════════════════════════════════════════════════════════

cmd_bulk_update() {
    local dry_run=false

    # Check for --help before stdin check
    for arg in "$@"; do
        case "$arg" in
            --help|-h)
                cat <<'USAGE'
Usage: echo '<json>' | wv bulk-update [--dry-run]

Reads a JSON array from stdin. Each object specifies a node ID and fields to update.

Fields: id (required), alias, status, text, metadata (merged), remove-keys (array)

Example:
  echo '[
    {"id": "wv-a1b2", "alias": "my-task", "status": "active"},
    {"id": "wv-c3d4", "metadata": {"priority": 1}},
    {"id": "wv-e5f6", "remove-keys": ["old_field"]}
  ]' | wv bulk-update

Use --dry-run to validate without applying changes.
USAGE
                return 0
                ;;
        esac
    done

    while [ $# -gt 0 ]; do
        case "$1" in
            --dry-run) dry_run=true ;;
        esac
        shift
    done

    # Read JSON from stdin. The terminal check alone let an inherited idle pipe
    # through to a `cat` that never returns (wv-f541e1).
    #
    # stdin_has_input answers "a read will not block", and EOF satisfies that,
    # so an empty or whitespace-only stream still arrives here. Emptiness is the
    # caller's question, not the probe's: jq emits no value for empty input and
    # exits 0, so the array check below passed, `count` came back empty, and
    # `[ "" -eq 0 ]` raised an integer error while the command still reported
    # success (wv-2c5615).
    local input=""
    if stdin_has_input; then
        input=$(cat)
    fi
    if [[ -z "${input//[[:space:]]/}" ]]; then
        echo -e "${RED}Error: no input on stdin${NC}" >&2
        echo "Usage: echo '[{\"id\":\"wv-xxxxxx\",\"alias\":\"test\"}]' | wv bulk-update" >&2
        return 1
    fi
    wv_credential_refuse "wv bulk-update stdin" "$input" || return 1  # wv-320587

    # Validate JSON array
    if ! echo "$input" | jq 'if type == "array" then . else error("not an array") end' >/dev/null 2>&1; then
        echo -e "${RED}Error: stdin must be a JSON array${NC}" >&2
        return 1
    fi

    local count
    count=$(echo "$input" | jq 'length' 2>/dev/null)
    # A non-numeric length is not a countable array, whatever jq exited with —
    # comparing it arithmetically is what produced the bogus integer error.
    if [[ ! "$count" =~ ^[0-9]+$ ]]; then
        echo -e "${RED}Error: stdin must be a JSON array${NC}" >&2
        return 1
    fi
    if [ "$count" -eq 0 ]; then
        echo -e "${YELLOW}No items in array${NC}" >&2
        return 0
    fi

    # Phase 1: Validate all IDs exist before applying any changes
    local missing=0
    for i in $(seq 0 $((count - 1))); do
        local item_id
        item_id=$(echo "$input" | jq -r ".[$i].id // empty")
        if [ -z "$item_id" ]; then
            echo -e "${RED}Error: item [$i] missing 'id' field${NC}" >&2
            return 1
        fi

        # Resolve alias to ID if needed
        if [[ "$item_id" != wv-* ]]; then
            local resolved
            resolved=$(db_query "SELECT id FROM nodes WHERE alias='$(sql_escape "$item_id")' ORDER BY CASE WHEN status='done' THEN 1 ELSE 0 END LIMIT 1;")
            if [ -n "$resolved" ]; then
                item_id="$resolved"
            fi
        fi
        validate_id "$item_id" 2>/dev/null || true
        local exists
        exists=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$item_id';")
        if [ "$exists" = "0" ]; then
            echo -e "${RED}Error: node $item_id not found (item [$i])${NC}" >&2
            ((missing++)) || true
        fi
    done

    if [ "$missing" -gt 0 ]; then
        echo -e "${RED}Aborting: $missing node(s) not found. No changes applied.${NC}" >&2
        return 1
    fi

    if [ "$dry_run" = true ]; then
        echo -e "${YELLOW}Dry run:${NC} would update $count node(s):"
        for i in $(seq 0 $((count - 1))); do
            local item_id fields
            item_id=$(echo "$input" | jq -r ".[$i].id")
            fields=$(echo "$input" | jq -c ".[$i] | del(.id)" | sed 's/[{}]//g')
            echo "  $item_id: $fields"
        done
        return 0
    fi

    # Phase 2: Apply updates
    local updated=0 failed=0
    for i in $(seq 0 $((count - 1))); do
        local item
        item=$(echo "$input" | jq -c ".[$i]")

        local item_id
        item_id=$(echo "$item" | jq -r '.id')

        # Resolve alias to ID
        if [[ "$item_id" != wv-* ]]; then
            local resolved
            resolved=$(db_query "SELECT id FROM nodes WHERE alias='$(sql_escape "$item_id")' ORDER BY CASE WHEN status='done' THEN 1 ELSE 0 END LIMIT 1;")
            [ -n "$resolved" ] && item_id="$resolved"
        fi

        # Build update args for cmd_update
        local args=("$item_id")

        local val
        val=$(echo "$item" | jq -r '.status // empty')
        [ -n "$val" ] && args+=("--status=$val")

        val=$(echo "$item" | jq -r '.alias // empty')
        [ -n "$val" ] && args+=("--alias=$val")

        val=$(echo "$item" | jq -r '.text // empty')
        [ -n "$val" ] && args+=("--text=$val")

        val=$(echo "$item" | jq -c '.metadata // empty')
        if [ -n "$val" ] && [ "$val" != '""' ]; then
            args+=("--metadata=$val")
        fi

        # remove-keys go through cmd_update with the other fields, so one item
        # is one validated UPDATE (wv-bc5b55). A direct SQL removal here ran
        # before the other fields, leaving it written when they then failed.
        local remove_keys
        remove_keys=$(echo "$item" | jq -r '.["remove-keys"]? // empty | .[]?' 2>/dev/null)
        if [ -n "$remove_keys" ]; then
            while IFS= read -r key; do
                args+=("--remove-key=$key")
            done <<< "$remove_keys"
        fi

        local field_count
        field_count=$(echo "$item" | jq 'del(.id) | length')
        if [ "$field_count" -gt 0 ]; then
            if cmd_update "${args[@]}" 2>/dev/null; then
                ((updated++)) || true
            else
                echo -e "${RED}Failed to update $item_id${NC}" >&2
                ((failed++)) || true
            fi
        fi
    done

    echo ""
    echo -e "${GREEN}Bulk update:${NC} $updated updated, $failed failed (of $count total)"

    auto_sync_or_warn
    [ "$failed" -eq 0 ]
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_work — Claim a node and set up subagent context inheritance
# ═══════════════════════════════════════════════════════════════════════════

# _work_claim_failed <id> <format> <detail> — a claim that did not persist is an
# infrastructure failure, not a policy decision or a lost race: record it as such
# and say so, with no success banner and a nonzero exit (wv-03d775).
_work_claim_failed() {
    local id="$1" format="$2" detail="$3"
    wv_policy_refusal infrastructure_failure "claim did not persist: $detail"
    if [ "$format" = "json" ]; then
        jq -n --arg id "$id" --arg detail "$detail" \
            '{"ok": false, "error": "claim_not_persisted", "detail": $detail, "id": $id}' >&2
    else
        echo -e "${RED}✗ $id was not claimed: $detail${NC}" >&2
    fi
}

# _work_claim_held_by_other <id> <format> <agent_id-escaped> <force> <continue>
# The claim CAS lost: another identity holds the node. --force takes it over and
# --continue adopts this actor's own pre-session coarse claim; both are policy
# events appended to metadata.claim_history. Otherwise the loss is a conflict.
_work_claim_held_by_other() {
    local id="$1" format="$2" agent_id="$3" force="$4" continue_claim="$5"
    # Claim lost — another agent holds it
    local holder coarse_id legacy_id
    holder=$(db_query "SELECT json_extract(metadata, '$.claimed_by') FROM nodes WHERE id='$id';")
    coarse_id=$(resolve_agent_coarse_id)
    legacy_id=$(resolve_agent_legacy_session_id)
    if [ "$continue_claim" = true ] && [ "$holder" != "$coarse_id" ] \
        && { [ -z "$legacy_id" ] || [ "$holder" != "$legacy_id" ]; }; then
        # --continue adopts only this actor's own pre-session claim (wv-99978b)
        # or this session's own pre-digest -s<sid12> claim (wv-24d57b); anyone
        # else's needs --force, recorded as a takeover.
        wv_policy_verdict claim_ownership deny yes --continue "holder is not this actor's coarse identity or this session's legacy identity"
        echo -e "${RED}✗ $id is claimed by $holder, not by $coarse_id${legacy_id:+ or $legacy_id}: --continue cannot adopt it${NC}" >&2
        echo "  Take it over explicitly (recorded): wv work $id --force" >&2
        return 1
    fi
    if [ "$force" = true ] || [ "$continue_claim" = true ]; then
        local claim_kind="takeover" bypass="--force"
        [ "$continue_claim" = true ] && { claim_kind="continuation"; bypass="--continue"; }
        wv_policy_verdict claim_ownership allow yes "$bypass" "$claim_kind of a claim held by $holder"
        [ "$format" != "json" ] && echo -e "${YELLOW}⚠ Claim ${claim_kind}: was held by $holder${NC}" >&2
        # The history entry keeps provenance: who held it, who took it, how.
        # The UPDATE is a CAS on the holder read above, so a claim that moved
        # in between is not overwritten.
        local claim_changes2
        if ! claim_changes2=$(db_query "UPDATE nodes
            SET metadata = json_set(
                    json_set(COALESCE(metadata,'{}'), '$.claimed_by', '$agent_id'),
                    '$.claim_history[#]',
                    json_object('from', '$(sql_escape "$holder")', 'to', '$agent_id',
                                'kind', '$claim_kind', 'at', strftime('%Y-%m-%dT%H:%M:%SZ','now'))),
                status = 'active',
                updated_at = CURRENT_TIMESTAMP
            WHERE id = '$id'
              AND COALESCE(json_extract(metadata, '$.claimed_by'), '') = '$(sql_escape "$holder")';
            SELECT changes();") || [ "$claim_changes2" != "1" ]; then
            _work_claim_failed "$id" "$format" "the $claim_kind write failed or the claim moved"
            return 1
        fi
    else
        # The CAS cannot tell a live holder from a race this call just lost,
        # so the refusal is a conflict, not a counterweight decision.
        wv_policy_refusal expected_conflict "claim lost: another agent holds the node"
        if [ "$format" = "json" ]; then
            jq -n --arg id "$id" --arg holder "$holder" \
                '{"ok": false, "error": "claimed_by_other", "holder": $holder, "id": $id}' >&2
        else
            echo -e "${RED}✗ $id is claimed by $holder${NC}" >&2
            echo "  Use --force to override a stale claim." >&2
        fi
        return 1
    fi
}

# ─── _work_retires_sweep ─────────────────────────────────────────────────────
# A node that retires or moves an entity declares it in metadata.retires
# ("skill:<name>", or an array of them). Claiming it lists every tracked
# reference to the bare name, word-bounded, across the surfaces that pin
# shipped names, before any edit (wv-dfdc21). Origin wv-d231af: a sweep on
# skills/trails missed a test pinning the bare name 'trails', found only at
# the gate. Output goes to stderr so --json and --quiet stdout are unchanged.
_work_retires_sweep() {
    local id="$1" entry name hits
    local -a entries=()
    mapfile -t entries < <(db_query "SELECT value FROM nodes, json_each(nodes.metadata, '\$.retires')
        WHERE nodes.id='$(sql_escape "$id")' AND json_valid(nodes.metadata);" 2>/dev/null)
    [ "${#entries[@]}" -gt 0 ] || return 0
    git rev-parse --is-inside-work-tree >/dev/null 2>&1 || {
        echo -e "${YELLOW}⚠ $id declares retires but this is not a git work tree; no reference sweep${NC}" >&2
        return 0
    }
    for entry in "${entries[@]}"; do
        name="${entry#*:}"
        if ! [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]]; then
            echo -e "${YELLOW}⚠ retires entry '$entry' names no sweepable entity; expected kind:<name>${NC}" >&2
            continue
        fi
        hits=$(git grep -n -w -F -e "$name" -- tests install.sh templates scripts 2>/dev/null || true)
        if [ -z "$hits" ]; then
            echo -e "${CYAN}Retires $entry: no references to '$name' in tests/ install.sh templates/ scripts/${NC}" >&2
        else
            echo -e "${CYAN}Retires $entry: $(( $(printf '%s\n' "$hits" | wc -l) )) reference(s) to '$name' - review each before editing:${NC}" >&2
            printf '%s\n' "$hits" >&2
        fi
    done
}

cmd_work() {
    # Check for incomplete operations before claiming new work
    # Auto-clear if the stale operation is >30 minutes old (likely a failed sync from a prior session)
    if journal_has_incomplete 2>/dev/null; then
        if journal_clear_stale 2>/dev/null; then
            echo -e "${YELLOW}⚠ Cleared an unfinished operation older than 30 min: ${_WV_CLEARED_OP:-unknown}. It did not complete; rerun it if its result matters (wv doctor counts these).${NC}" >&2
        else
            echo -e "${YELLOW}⚠ Incomplete operation detected — run 'wv recover' first${NC}" >&2
        fi
    fi

    local id="${1:-}"
    local quiet=false
    local force=false
    local continue_claim=false
    local reopen=false
    local format="text"
    local allowed_tools_raw=""

    shift || true
    while [ $# -gt 0 ]; do
        case "$1" in
            --quiet|-q) quiet=true ;;
            --force|-f) force=true ;;
            --continue) continue_claim=true ;;
            --reopen)   reopen=true ;;
            --json)     format="json" ;;
            --allowed-tools=*) allowed_tools_raw="${1#--allowed-tools=}" ;;
            *) _wv_reject_arg work "$1"; return 1 ;;
        esac
        shift
    done

    if [ -z "$id" ]; then
        wv_policy_refusal input_validation "claim names no node"
        echo -e "${RED}Error: node ID required${NC}" >&2
        echo "Usage: wv work <id> [--quiet] [--force] [--continue] [--reopen] [--json] [--allowed-tools=t1,t2,...]" >&2
        echo "" >&2
        echo "Claims a node and sets WV_ACTIVE for subagent context inheritance." >&2
        echo "Use --force to take over another agent's claim, --continue to resume your own pre-session claim (both recorded)." >&2
        echo "Use --reopen to explicitly move a done node back to active tracked work." >&2
        echo "Run the export command to enable subagent context:" >&2
        echo "  eval \"\$(wv work <id> --quiet)\"" >&2
        return 1
    fi

    # Validate ID format
    validate_id "$id" || return 1

    # Verify node exists
    local exists
    exists=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$id';")
    if [ "$exists" = "0" ]; then
        wv_policy_refusal input_validation "claim names a node that does not exist"
        echo -e "${RED}Error: node $id not found${NC}" >&2
        return 1
    fi

    # Reservation guard (wv-0060db). A reserved node is the measured task for a
    # counted capture: fixing it as ordinary work consumes the slot and cannot
    # be undone, which is what happened to wv-5850d4 on 2026-08-17. The node
    # already carried that warning in metadata and nothing read it.
    #
    # Deliberately NOT bypassed by --force. --force is the routine way to take a
    # node another agent has claimed, so if it also cleared reservations the
    # guard would be off in exactly the situation it is written for. The
    # override is separate and explicit, and it names the capture in the log.
    local _reserved _reserved_slot _reserved_note
    _reserved=$(db_query "SELECT COALESCE(json_extract(metadata, '\$.e5_reserved'), json_extract(metadata, '\$.reserved'), '') FROM nodes WHERE id='$id';" 2>/dev/null | tr -d '[:space:]')
    if [ "$_reserved" = "1" ] || [ "$_reserved" = "true" ]; then
        if [ "${WV_ALLOW_RESERVED:-0}" != "1" ]; then
            _reserved_slot=$(db_query "SELECT COALESCE(json_extract(metadata, '\$.e5_slot'), 'unnamed') FROM nodes WHERE id='$id';" 2>/dev/null)
            _reserved_note=$(db_query "SELECT COALESCE(json_extract(metadata, '\$.reservation_note'), json_extract(metadata, '\$.RESERVED_DO_NOT_FIX'), '') FROM nodes WHERE id='$id';" 2>/dev/null)
            wv_policy_verdict reserved_slot_claim deny yes "" \
                "claiming a reserved node as ordinary work consumes its capture slot"
            echo -e "${RED}Error: $id is RESERVED for counted capture slot ${_reserved_slot} — refusing to claim${NC}" >&2
            [ -n "$_reserved_note" ] && echo -e "${YELLOW}  $_reserved_note${NC}" >&2
            echo -e "${YELLOW}  Fixing it as ordinary work consumes the slot and cannot be undone.${NC}" >&2
            echo -e "${YELLOW}  If this IS the counted capture: WV_ALLOW_RESERVED=1 wv work $id${NC}" >&2
            echo -e "${YELLOW}  --force does not bypass a reservation.${NC}" >&2
            return 1
        fi
        wv_policy_verdict reserved_slot_claim allow yes WV_ALLOW_RESERVED=1 \
            "reserved node claimed for its counted capture"
        echo -e "${YELLOW}⚠ Claiming RESERVED node $id under WV_ALLOW_RESERVED=1 — this consumes its capture slot${NC}" >&2
    else
        wv_policy_verdict reserved_slot_claim allow no "" "not a reserved node"
    fi

    local current_status
    current_status=$(db_query "SELECT status FROM nodes WHERE id='$id';" 2>/dev/null | tr -d '[:space:]')
    if [ "$current_status" = "done" ] && [ "$reopen" = true ]; then
        wv_policy_verdict reopen_requires_explicit_intent allow yes --reopen "done node reopened explicitly"
    elif [ "$current_status" = "done" ]; then
        wv_policy_verdict reopen_requires_explicit_intent deny yes "" "a claim would silently reopen a done node"
        echo -e "${RED}Error: node $id is done; use 'wv work $id --reopen' to explicitly reopen it${NC}" >&2
        return 1
    else
        wv_policy_verdict reopen_requires_explicit_intent allow no "" "not a done node"
    fi

    # A claimed node becomes the primary, and the edit guard refuses every
    # command under a blocked primary, including the wv done that would clear
    # its blocker (wv-627ba0). Refuse the claim instead and name the blockers.
    local _open_blockers
    _open_blockers=$(db_query "SELECT e.source || ': ' || substr(n.text, 1, 100) FROM edges e
        JOIN nodes n ON n.id = e.source
        WHERE e.target='$id' AND e.type='blocks' AND n.status != 'done' ORDER BY e.source;") || {
        _work_claim_failed "$id" "$format" "its blockers could not be read"
        return 1
    }
    if [ -n "$_open_blockers" ]; then
        wv_policy_verdict active_node_not_blocked deny yes "" "the node has an open blocker"
        echo -e "${RED}Error: $id is blocked; refusing to claim it${NC}" >&2
        echo "Open blockers:" >&2
        printf '%s\n' "$_open_blockers" | sed 's/^/  - /' >&2
        echo -e "${YELLOW}  Claim a blocker instead (wv work <blocker-id>), or remove the edge if it no longer applies: wv unlink <blocker-id> $id --type=blocks${NC}" >&2
        return 1
    fi
    wv_policy_verdict active_node_not_blocked allow no "" "no open blocker"

    # Resolve agent identity (strip quotes for SQL safety). A claim is an
    # ownership change: an unverifiable session identity is refused here rather
    # than claiming under an id the session may not keep (wv-99978b).
    local agent_raw agent_id
    if ! agent_raw=$(require_agent_id); then
        wv_policy_verdict claim_ownership deny yes "" "session identity cannot be verified"
        return 1
    fi
    agent_id="$(sql_escape "$agent_raw")"
    # A takeover (--force) names its node and is recorded; the peer check
    # still applies, since the takeover does not end the peer's other claims.
    if ! _claim_shared_checkout_peer "$agent_raw" "$id"; then
        wv_policy_verdict claim_ownership deny yes "" "another live session in this checkout holds a claim"
        return 1
    fi

    # Atomic CAS claim: succeeds only if unclaimed or already claimed by this agent.
    # A write that fails or rolls back (an FTS trigger error, a locked database)
    # must not be reported as a claim (wv-03d775): only a numeric changes() from
    # a query that succeeded is a result, and success is re-read from the row.
    local claim_changes
    if ! claim_changes=$(db_query "
        UPDATE nodes
        SET metadata = json_set(COALESCE(metadata,'{}'), '$.claimed_by', '$agent_id'),
            status = 'active',
            updated_at = CURRENT_TIMESTAMP
        WHERE id = '$id'
          AND (json_extract(metadata, '$.claimed_by') IS NULL
               OR json_extract(metadata, '$.claimed_by') = '$agent_id');
        SELECT changes();
    ") || [[ ! "$claim_changes" =~ ^[0-9]+$ ]]; then
        _work_claim_failed "$id" "$format" "the claim write failed"
        return 1
    fi

    if [ "$claim_changes" != "0" ]; then
        wv_policy_verdict claim_ownership allow no "" "unclaimed, or already this agent's"
    else
        _work_claim_held_by_other "$id" "$format" "$agent_id" "$force" "$continue_claim" || return 1
    fi

    # Report a claim only once the row says so.
    local persisted
    persisted=$(db_query "SELECT status || '|' || COALESCE(json_extract(metadata, '$.claimed_by'), '')
        FROM nodes WHERE id='$id';" 2>/dev/null) || persisted=""
    if [ "$persisted" != "active|$agent_id" ]; then
        _work_claim_failed "$id" "$format" "the node did not persist as active and claimed (found: ${persisted:-nothing})"
        return 1
    fi

    set_primary_node "$id"
    wv_set_phase "execute"

    if [ "$current_status" = "done" ]; then
        db_query "UPDATE nodes
            SET metadata = json_set(COALESCE(metadata,'{}'),
                    '\$.reopened_at', strftime('%Y-%m-%dT%H:%M:%SZ', 'now'),
                    '\$.reopened_by_work', json('true')),
                updated_at = CURRENT_TIMESTAMP
            WHERE id = '$id';" 2>/dev/null || true
        if [ -n "${WV_CALL_LOG:-}" ]; then
            printf '{"ts":%s,"cmd":"wv work","event":"reopen_done_node","node_id":"%s","source":"shell"}\n' \
                "$(wv_now us)" "$id" >> "$WV_CALL_LOG" 2>/dev/null || true
        fi
    fi

    # Write allowed_tools to metadata if supplied
    if [ -n "$allowed_tools_raw" ]; then
        local tools_json
        tools_json=$(_parse_allowed_tools "$allowed_tools_raw")
        if [ -n "$tools_json" ]; then
            local tools_esc="${tools_json//\'/\'\'}"
            db_query "UPDATE nodes SET metadata=json_set(COALESCE(metadata,'{}'), '\$.allowed_tools', json('$tools_esc')), updated_at=CURRENT_TIMESTAMP WHERE id='$(sql_escape "$id")';" 2>/dev/null || true
        fi
    fi

    # Publish the claim, as every other mutating command publishes its change.
    # Lineage is stamped only when a change is published, so an unpublished
    # claim left the live row behind its own reload until some later command,
    # or a hook's reload, published it (wv-61e13b; owner ruling 2026-11-05,
    # about +2 s per claim). --force: a claim usually follows another write
    # within WV_SYNC_INTERVAL, and the throttle would skip it. Its output goes
    # to stderr: --json and --quiet print machine-read stdout below.
    auto_sync_or_warn --force >&2
    _work_retires_sweep "$id"

    if [ "$format" = "json" ]; then
        # Structured output for runtime consumption
        local text
        text=$(db_query "SELECT text FROM nodes WHERE id='$id';")
        local reopened_json=false
        [ "$current_status" = "done" ] && reopened_json=true
        jq -n --arg id "$id" --arg text "$text" --arg status "active" --argjson reopened "$reopened_json" \
            --arg owner "$(resolve_agent_id)" --arg ownership "$(agent_ownership_mode)" \
            '{"id": $id, "text": $text, "status": $status, "reopened": $reopened,
              "claimed_by": $owner, "ownership": $ownership}'
        return 0
    fi

    if [ "$quiet" = true ]; then
        # Machine-readable output for eval
        echo "export WV_ACTIVE=$id"
    else
        # Human-readable output
        local text
        text=$(db_query "SELECT text FROM nodes WHERE id='$id';")
        if [ "$current_status" = "done" ]; then
            echo -e "${GREEN}✓${NC} Reopened: $id"
        else
            echo -e "${GREEN}✓${NC} Claimed: $id"
        fi
        echo "  $text"
        # An actor-owned claim is shared by every session of this actor: say
        # so, instead of implying the isolation session identity gives (wv-b2996f).
        if [ "$(agent_ownership_mode)" = actor ]; then
            echo -e "  ${YELLOW}Owner: $(resolve_agent_id) (actor-owned, not session-isolated: every session of this actor shares this claim)${NC}"
        fi

        # Show last commit touching node's files for context
        if command -v git >/dev/null 2>&1 && git rev-parse --is-inside-work-tree &>/dev/null; then
            local last_commit
            last_commit=$(git log -1 --oneline 2>/dev/null || true)
            if [ -n "$last_commit" ]; then
                echo -e "  ${DIM}Last commit: $last_commit${NC}"
            fi
        fi
        echo ""
        echo -e "${CYAN}To enable subagent context inheritance:${NC}"
        echo "  export WV_ACTIVE=$id"
        echo ""
        echo -e "${CYAN}Or use eval for one command:${NC}"
        echo "  eval \"\$(wv work $id --quiet)\""

        # Nudge: check for done_criteria in metadata
        # Suppressed when node text already contains actionable verbs — well-specified tasks
        # don't need this hint because the description IS the acceptance criteria.
        local has_criteria
        has_criteria=$(db_query "
            SELECT COUNT(*) FROM nodes WHERE id='$id'
            AND json_extract(metadata, '\$.done_criteria') IS NOT NULL;
        " 2>/dev/null || echo "0")
        if [ "$has_criteria" = "0" ]; then
            local node_text node_text_lower has_verb verb
            node_text=$(db_query "SELECT text FROM nodes WHERE id='$id';" 2>/dev/null || echo "")
            node_text_lower=$(echo "$node_text" | tr '[:upper:]' '[:lower:]')
            has_verb=false
            for verb in add implement test wire extend fix update create build remove delete refactor extract migrate resolve write setup; do
                if [[ "$node_text_lower" == *"$verb"* ]]; then
                    has_verb=true
                    break
                fi
            done
            if [ "$has_verb" = false ]; then
                echo ""
                echo -e "${YELLOW}  Hint: No done_criteria set. Define acceptance criteria:${NC}" >&2
                echo -e "${YELLOW}    wv update $id --metadata='{\"done_criteria\":\"tests pass, docs updated\"}'${NC}" >&2
            fi
        fi
    fi

    # Live progress notification to GitHub
    gh_notify "$id" "work"
}

# ─── _ready_enrich_impact ────────────────────────────────────────────────────
# Enriches a JSON array of ready nodes with a per-node "impact" key.
# Calls `wv impact --json <id>` once per node; failures produce a null stub.
_ready_enrich_impact() {
    local nodes_json="$1"
    local -a ids
    mapfile -t ids < <(printf '%s' "$nodes_json" | jq -r '.[].id' 2>/dev/null)
    if [ ${#ids[@]} -eq 0 ]; then
        echo "$nodes_json"
        return
    fi
    local impact_arr='[]'
    for nid in "${ids[@]}"; do
        local imp
        imp=$("$WV_CLI" impact --json "$nid" 2>/dev/null || echo 'null')
        # One impact walk can itself pass the argv limit; through a file, and
        # an empty reply appends null so the indices stay aligned (wv-200d36).
        impact_arr=$(printf '%s' "$impact_arr" | jq --slurpfile x <(printf '%s' "$imp") '. + [$x[0]]' 2>/dev/null || echo "$impact_arr")
    done
    printf '%s' "$nodes_json" | jq --slurpfile impacts <(printf '%s' "$impact_arr") \
        '$impacts[0] as $impacts | [range(length) as $i | .[$i] + {impact: $impacts[$i]}]' 2>/dev/null || echo "$nodes_json"
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_ready — Show nodes ready to work on
# ═══════════════════════════════════════════════════════════════════════════

cmd_ready() {
    local format="text"
    local count_only=false
    local show_all=false
    local subtree_id=""
    local show_findings=false
    local mode_arg=""
    local with_impact=false

    while [ $# -gt 0 ]; do
        case "$1" in
            --json)        format="json" ;;
            --json-v2)     format="json-v2" ;;
            --count)       count_only=true ;;
            --all)         show_all=true ;;
            --subtree=*)   subtree_id="${1#--subtree=}" ;;
            --subtree)     shift; subtree_id="${1:-}" ;;
            --findings)    show_findings=true ;;
            --mode=*)      mode_arg="${1#--mode=}" ;;
            --with-impact) with_impact=true ;;
            # An option no arm reads is refused: 'wv ready --impact' printed
            # ready work with no impact and exit 0 (wv-d1e926, wv-016983).
            -*)            _wv_reject_arg ready "$1"; return 1 ;;
        esac
        shift
    done
    local mode
    mode=$(wv_resolve_mode "$mode_arg")

    # Auto-suppress findings digest in agent/non-tty contexts unless explicitly requested
    if [ "$format" = "json" ] || { [ ! -t 1 ] && [ "$show_findings" = false ]; } || { [ "${WV_AGENT:-0}" = "1" ] && [ "$show_findings" = false ]; }; then
        show_findings=false
    fi

    # Agent identity for claim filtering (same default as cmd_work)
    local agent_id
    agent_id="$(sql_escape "$(resolve_agent_id)")"

    # Validate subtree epic and build recursive CTE (walks implements edges
    # downward; wv_subtree_cte is the one definition wv queue reads too)
    local subtree_cte="" subtree_join=""
    if [ -n "$subtree_id" ]; then
        local epic_exists
        # A failed read is not a missing node: say which one happened.
        epic_exists=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$(sql_escape "$subtree_id")';") || {
            echo -e "${RED}Error: the graph could not be read; subtree $subtree_id unresolved${NC}" >&2
            return 1
        }
        if [ "$epic_exists" != "1" ]; then
            echo -e "${RED}Error: node $subtree_id not found${NC}" >&2
            return 1
        fi
        subtree_cte=$(wv_subtree_cte "$subtree_id")
        subtree_join="JOIN _subtree st ON n.id = st.id"
    fi

    # Ready = todo, ready work (findings and memories are surfaced separately),
    # unblocked under the unified signal (wv_blocking_reason, wv-f752a5), and,
    # without --all, neither reserved for a counted capture (wv-0060db: wv-5850d4
    # was consumed as ordinary work on 2026-08-17) nor claimed by another session.
    # The predicates live in wv-ready-facts.sh (wv-2927bb), the single source that
    # wv_ready_facts_json also reads, so the facts cannot drift from this list.
    local ready_where
    ready_where=$(wv_ready_where n "$agent_id" "$show_all")

    if [ "$count_only" = true ]; then
        db_query "$subtree_cte SELECT COUNT(*) FROM nodes n $subtree_join WHERE $ready_where;"
        return
    fi

    # Relevance boost (B1): re-rank ready nodes whose metadata.touched_files
    # overlaps the per-session recent-edits ring. Boosted nodes float to top.
    # Falls back to default ordering when ring is empty or unreadable.
    local _rel_expr="0"
    local _rel_order="n.created_at ASC, n.id ASC"
    local _ring_file="" _ring_dir="${WV_TOUCHED_DIR:-${WV_HOT_ZONE:-}}"
    # The writer (wv-post-tool-use.sh) uses the resolved hot zone; a fixed
    # /dev/shm path missed it whenever placement chose the /tmp zone (wv-b831e3),
    # and names no zone at all on macOS. No resolved zone, no ring (wv-f0666b).
    [ -n "$_ring_dir" ] && _ring_file="$_ring_dir/recent-edits.txt"
    if [ -f "$_ring_file" ]; then
        local _items=() _line _esc
        while IFS= read -r _line; do
            [ -z "$_line" ] && continue
            _esc="${_line//\'/\'\'}"
            _items+=("'${_esc}'")
        done < "$_ring_file"
        if [ ${#_items[@]} -gt 0 ]; then
            local _in_clause
            _in_clause=$(IFS=,; echo "${_items[*]}")
            _rel_expr="(SELECT COUNT(*) FROM json_each(COALESCE(json_extract(n.metadata, '\$.touched_files'), '[]')) WHERE value IN ($_in_clause))"
            _rel_order="$_rel_expr DESC, n.created_at ASC, n.id ASC"
        fi
    fi

    # Mode-based row limit for text output (json always returns full set)
    local _mode_limit=""
    case "$mode" in
        bootstrap) _mode_limit="LIMIT 5" ;;
        discover)  _mode_limit="LIMIT 5" ;;
        execute)   _mode_limit="" ;;
        full)      _mode_limit="" ;;
    esac

    if [ "$format" = "json-v2" ]; then
        local results
        results=$(db_query_json_v2 "$subtree_cte SELECT n.id, n.text, n.status, n.metadata FROM nodes n $subtree_join WHERE $ready_where ORDER BY $_rel_order;")
        [ -z "$results" ] && results="[]"
        if [ "$with_impact" = true ]; then
            results=$(_ready_enrich_impact "$results")
        fi
        echo "$results"
    elif [ "$format" = "json" ]; then
        local results
        results=$(db_query_json "$subtree_cte SELECT n.id, n.text, n.status, n.metadata FROM nodes n $subtree_join WHERE $ready_where ORDER BY $_rel_order;")
        [ -z "$results" ] && results="[]"
        if [ "$with_impact" = true ]; then
            results=$(_ready_enrich_impact "$results")
        fi
        echo "$results"
    else
        # Total ready (unlimited) so a truncated text view can announce "showing N of M"
        # instead of silently capping at LIMIT 5 (bootstrap/discover mode) — keeps the
        # printed rows honest against bootstrap/--count, which always report the full set.
        local _ready_total
        _ready_total=$(db_query "$subtree_cte SELECT COUNT(*) FROM nodes n $subtree_join WHERE $ready_where;" 2>/dev/null || echo "0")
        db_query "$subtree_cte SELECT n.id, n.text, json_extract(n.metadata, '$.claimed_by'), $_rel_expr AS rel FROM nodes n $subtree_join WHERE $ready_where ORDER BY $_rel_order $_mode_limit;" \
        | while IFS='|' read -r id text claimed_by rel; do
            local rel_marker=""
            if [ -n "$rel" ] && [ "$rel" -gt 0 ] 2>/dev/null; then
                rel_marker=" ${GREEN}[touched ${rel}]${NC}"
            fi
            if [ -n "$claimed_by" ]; then
                echo -e "${CYAN}$id${NC}: $text${rel_marker} ${YELLOW}(claimed: $claimed_by)${NC}"
            else
                echo -e "${CYAN}$id${NC}: $text${rel_marker}"
            fi
            if [ "$with_impact" = true ]; then
                local _imp_json _imp_summary
                _imp_json=$("$WV_CLI" impact --json "$id" 2>/dev/null || echo '{}')
                _imp_summary=$(printf '%s' "$_imp_json" | jq -r '.summary // empty' 2>/dev/null)
                if [ -n "$_imp_summary" ]; then
                    echo -e "  ${DIM}impact: $_imp_summary${NC}"
                fi
            fi
        done

        # Truncation notice: when a mode limit hid ready rows, say so explicitly.
        if [ -n "$_mode_limit" ]; then
            local _limit_n="${_mode_limit##*LIMIT }"
            if [ "$_ready_total" -gt "$_limit_n" ] 2>/dev/null; then
                echo -e "${DIM}  … showing ${_limit_n} of ${_ready_total} ready (use 'wv ready --json' or execute mode for all)${NC}"
            fi
        fi

        # Reservation notice. Hiding reserved work SILENTLY would trade one
        # invisible hazard for another: the operator running a counted capture
        # needs to know the slot is there, and everyone else needs to know why
        # the count does not match --all.
        if [ "$show_all" = false ]; then
            local _reserved_n
            _reserved_n=$(db_query "$subtree_cte SELECT COUNT(*) FROM nodes n $subtree_join WHERE n.status='todo' AND ($(wv_ready_pred_reserved n));" 2>/dev/null || echo "0")
            if [ "${_reserved_n:-0}" -gt 0 ] 2>/dev/null; then
                echo -e "${DIM}  ${_reserved_n} reserved node(s) hidden (counted-capture slots; 'wv ready --all' to see them)${NC}"
            fi
        fi

        # Findings to implement: opt-in via --findings flag (or tty default)
        if [ "$show_findings" = true ]; then
            local finding_rows
            finding_rows=$(db_query "
                SELECT n.id,
                       json_extract(n.metadata, '$.finding.confidence') AS confidence,
                       json_extract(n.metadata, '$.finding.violation_type') AS violation_type,
                       n.text,
                       n.status
                FROM nodes n
                WHERE $(wv_kind_sql n) = 'finding'
                  AND json_extract(n.metadata, '$.finding.fixable') = 1
                  AND n.status != 'done'
                  AND NOT EXISTS (
                      SELECT 1 FROM edges e
                      JOIN nodes t ON e.source = t.id
                      WHERE e.target = n.id AND e.type = 'resolves' AND t.status != 'done'
                  )
                ORDER BY n.created_at ASC;
            ")
            if [ -n "$finding_rows" ]; then
                echo ""
                echo -e "${YELLOW}── Findings to implement ──────────────────────────────────────${NC}"
                while IFS='|' read -r fid confidence violation_type ftext fstatus; do
                    local conf_label="${confidence:-?}"
                    local vtype="${violation_type:-unknown}"
                    local display _tw
                    _tw=$(tput cols 2>/dev/null || echo 120)
                    display=$(echo "$ftext" | sed 's/^Finding: //' | cut -c1-$((_tw - 6)))
                    echo -e "  ${CYAN}$fid${NC} [${fstatus}] conf=${conf_label}  ${vtype}"
                    echo -e "    $display"
                done <<< "$finding_rows"
                echo -e "${YELLOW}───────────────────────────────────────────────────────────────${NC}"
                echo -e "  Use ${CYAN}wv findings list --detail${NC} for the coaching projection."
                # The bounded coaching projection, from the one renderer every
                # surface shares. Only findings carrying promoted occurrences
                # produce a block, so this is silent until canonical promotion
                # has actually run -- the digest above is unchanged either way.
                local _ready_ids
                _ready_ids=$(printf '%s\n' "$finding_rows" | cut -d'|' -f1 | paste -sd, -)
                if [ -n "$_ready_ids" ]; then
                    _wv_findings_python coaching --embed --node-ids="$_ready_ids" --limit=2 2>/dev/null || true
                fi
            fi
        fi

        # Stale active marker: nodes claimed >24h ago and never closed.
        # Suppressed in bootstrap mode (counts only); shown in discover/execute/full.
        if [ "$mode" != "bootstrap" ]; then
            local stale_rows
            stale_rows=$(db_query "
                SELECT n.id,
                       n.text,
                       CAST((julianday('now') - julianday(n.updated_at)) AS INTEGER) AS days_old
                FROM nodes n
                WHERE n.status = 'active'
                  AND datetime(n.updated_at) < datetime('now', '-24 hours')
                ORDER BY n.updated_at ASC;
            " 2>/dev/null)
            if [ -n "$stale_rows" ]; then
                echo ""
                echo -e "${YELLOW}── Stale active (>24h) ────────────────────────────────────────${NC}"
                while IFS='|' read -r sid stext sdays; do
                    [ -z "$sid" ] && continue
                    echo -e "  ${CYAN}$sid${NC} ${YELLOW}[stale ${sdays}d]${NC} $stext"
                done <<< "$stale_rows"
            fi
        fi
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_list — List nodes with filtering
# ═══════════════════════════════════════════════════════════════════════════

# _list_parse_args <args...> — cmd_list's option parser, apart so cmd_list stays
# under the close limit (wv-26fd0b). It sets cmd_list's locals through bash's
# dynamic scope; an unknown flag is rejected (wv-016983).
_list_parse_args() {
    while [ $# -gt 0 ]; do
        case "$1" in
            --status=*) status_filter="${1#*=}" ;;
            --priority=*) priority_filter="${1#*=}" ;;
            --type=*) type_filter="${1#*=}" ;;
            --claimed-by=*) claimed_by_filter="${1#*=}"; claimed_by_set=true ;;
            --ids=*) ids_filter="${1#*=}"; ids_set=true ;;
            --limit=*) limit_val="${1#*=}" ;;
            --json)    format="json" ;;
            --json-v2) format="json-v2" ;;
            --all) all=true ;;
            --mode=*) mode_arg="${1#*=}" ;;
            -*) _wv_reject_arg list "$1"; return 1 ;;
        esac
        shift
    done
}

# _list_ids_sql <id,...> — the quoted SQL list for --ids, or an error for an
# empty list or any entry that is not a node id (aliases are not resolved here:
# a caller with an alias has `wv show`).
_list_ids_sql() {
    local raw="$1" id out=""
    local -a ids=()
    IFS=',' read -r -a ids <<< "$raw"
    [ "${#ids[@]}" -gt 0 ] || { echo -e "${RED}Error: --ids needs at least one node id${NC}" >&2; return 1; }
    for id in "${ids[@]}"; do
        if ! [[ "$id" =~ ^wv-[a-f0-9]{4,6}$ ]]; then
            echo -e "${RED}Error: --ids takes node ids (wv-xxxxxx), not '$id'${NC}" >&2
            return 1
        fi
        out="${out:+$out,}'$id'"
    done
    printf '%s' "$out"
}

cmd_list() {
    local status_filter=""
    local priority_filter=""
    local type_filter=""
    local claimed_by_filter=""
    local claimed_by_set=false
    local ids_filter=""
    local ids_set=false
    local format="text"
    local all=false
    local limit_val=""
    local mode_arg=""

    _list_parse_args "$@" || return 1
    local mode
    mode=$(wv_resolve_mode "$mode_arg")

    # --ids (wv-26fd0b): exactly the named nodes, whatever their status, uncapped.
    local ids_sql=""
    if [ "$ids_set" = true ]; then
        ids_sql=$(_list_ids_sql "$ids_filter") || return 1
    fi

    # Validate limit (must be a positive integer)
    if [ -n "$limit_val" ]; then
        if ! [[ "$limit_val" =~ ^[0-9]+$ ]] || [ "$limit_val" -lt 1 ]; then
            echo -e "${RED}Error: --limit must be a positive integer${NC}" >&2
            return 1
        fi
    fi

    # Validate status filter (prevent SQL injection)
    if [ -n "$status_filter" ]; then
        case "$status_filter" in
            todo|active|blocked|blocked-external|done|pending) ;; # valid
            *)
                echo -e "${RED}Error: invalid status '$status_filter'${NC}" >&2
                echo "Valid statuses: todo, active, blocked, blocked-external, done, pending" >&2
                return 1
                ;;
        esac
    fi

    # Validate priority filter (must be numeric)
    if [ -n "$priority_filter" ]; then
        if ! [[ "$priority_filter" =~ ^[0-9]+$ ]]; then
            echo -e "${RED}Error: priority must be a number${NC}" >&2
            return 1
        fi
    fi

    # Validate type filter (alphanumeric only, prevent injection)
    if [ -n "$type_filter" ]; then
        if ! [[ "$type_filter" =~ ^[a-zA-Z0-9_-]+$ ]]; then
            echo -e "${RED}Error: invalid type filter${NC}" >&2
            return 1
        fi
    fi

    if [ "$claimed_by_filter" = "current" ]; then
        # Commit admission reads this listing: an unverifiable session identity
        # fails it, and admission reads a failed listing as no claim (wv-99978b).
        claimed_by_filter=$(require_agent_id) || return 1
    elif [ "$claimed_by_set" = true ] && [ -z "$claimed_by_filter" ]; then
        echo -e "${RED}Error: --claimed-by requires an agent ID or 'current'${NC}" >&2
        return 1
    fi

    # Build WHERE clause with multiple filters
    local where_clause=""
    local filters=""

    if [ -n "$ids_sql" ]; then
        filters="id IN ($ids_sql)"
        [ -z "$status_filter" ] || filters="$filters AND status = '$status_filter'"
    elif [ "$all" != true ] && [ -z "$status_filter" ]; then
        filters="status != 'done'"
    elif [ -n "$status_filter" ]; then
        filters="status = '$status_filter'"
    fi

    if [ -n "$priority_filter" ]; then
        if [ -n "$filters" ]; then
            filters="$filters AND priority = $priority_filter"
        else
            filters="priority = $priority_filter"
        fi
    fi

    if [ -n "$type_filter" ]; then
        if [ -n "$filters" ]; then
            filters="$filters AND $(wv_kind_sql) = '$type_filter'"
        else
            filters="$(wv_kind_sql) = '$type_filter'"
        fi
    fi

    if [ -n "$claimed_by_filter" ]; then
        local claimed_by_escaped
        claimed_by_escaped=$(sql_escape "$claimed_by_filter")
        if [ -n "$filters" ]; then
            filters="$filters AND json_extract(metadata, '$.claimed_by') = '$claimed_by_escaped'"
        else
            filters="json_extract(metadata, '$.claimed_by') = '$claimed_by_escaped'"
        fi
    fi

    if [ -n "$filters" ]; then
        where_clause="WHERE $filters"
    fi

    # Default cap: prevents unbounded dumps regardless of mode.
    # Claude Code bash tool allocates a pseudo-tty, so mode=execute without an explicit
    # Cap: active/todo/etc → 50; done → 100; explicit --limit or --all bypass.
    # --status=done previously had no cap; agents calling wv list --status=done dumped
    # all 500+ done nodes. Cap it too; --all still bypasses for intentional full dumps.
    local _LIST_DEFAULT_LIMIT=50
    local _LIST_DONE_LIMIT=100
    local limit_clause=""
    local capped=false
    if [ -n "$limit_val" ]; then
        limit_clause="LIMIT $limit_val"
    elif [ "$all" = true ] || [ -n "$ids_sql" ]; then
        limit_clause=""
    elif [ "$status_filter" = "done" ]; then
        limit_clause="LIMIT $_LIST_DONE_LIMIT"
        capped=true
    else
        limit_clause="LIMIT $_LIST_DEFAULT_LIMIT"
        capped=true
    fi

    # Always-on alternatives footer (stderr): every wv list call reminds the agent
    # of cheaper targeted readers. Previously only fired when hitting the cap —
    # that meant low-node repos never saw the hint even though call frequency was high.
    # The cap bounds output, not knowledge (wv-e174eb): an agent enumerating
    # before wv add has to learn that rows are hidden and how many, or it files
    # a duplicate of a node it never saw. The total counts matching rows, not
    # returned ones, and the remedy keeps the same filters -- --all would also
    # pull in every done node.
    _list_footer() {
        local count="$1" hit_cap="$2" total=""
        if [ "$hit_cap" = true ]; then
            total=$(db_query "SELECT COUNT(*) FROM nodes $where_clause;" 2>/dev/null || echo "")
            if ! [[ "$total" =~ ^[0-9]+$ ]]; then
                echo "(showing $count — more may be hidden; rerun with a larger --limit=N)" >&2
            elif [ "$total" -gt "$count" ]; then
                echo "(showing $count of $total matching — $((total - count)) hidden; rerun with --limit=$total to see them)" >&2
            fi
            if ! [[ "$total" =~ ^[0-9]+$ ]] || [ "$total" -gt "$count" ]; then
                echo "(a capped list is not evidence a node is absent — before wv add, run wv search \"<topic>\")" >&2
            fi
        fi
        echo "(targeted reads: wv ready | wv query <preds> | wv search <topic>)" >&2
    }

    if [ "$format" = "json-v2" ]; then
        local results
        results=$(db_query_json_v2 "SELECT id, text, status, metadata, alias FROM nodes $where_clause ORDER BY COALESCE(priority, 2) ASC, created_at DESC, id ASC $limit_clause;") || return 1
        [ -z "$results" ] && echo "[]" || echo "$results"
        local json_count cap_n="$_LIST_DEFAULT_LIMIT"
        [ "$status_filter" = "done" ] && cap_n="$_LIST_DONE_LIMIT"
        json_count=$(printf '%s' "${results:-[]}" | jq 'length' 2>/dev/null || echo 0)
        local hit_cap=false
        [ "$capped" = true ] && [ "$json_count" -ge "$cap_n" ] 2>/dev/null && hit_cap=true
        _list_footer "$json_count" "$hit_cap" "$cap_n"
    elif [ "$format" = "json" ]; then
        local results
        results=$(db_query_json "SELECT id, text, status, metadata, alias, created_at, updated_at FROM nodes $where_clause ORDER BY COALESCE(priority, 2) ASC, created_at DESC, id ASC $limit_clause;") || return 1
        [ -z "$results" ] && echo "[]" || echo "$results"
        local json_count cap_n="$_LIST_DEFAULT_LIMIT"
        [ "$status_filter" = "done" ] && cap_n="$_LIST_DONE_LIMIT"
        json_count=$(printf '%s' "${results:-[]}" | jq 'length' 2>/dev/null || echo 0)
        local hit_cap=false
        [ "$capped" = true ] && [ "$json_count" -ge "$cap_n" ] 2>/dev/null && hit_cap=true
        _list_footer "$json_count" "$hit_cap" "$cap_n"
    else
        # Text mode: exclude metadata to avoid multiline JSON breaking pipe-delimited parsing
        local row_count=0 results
        results=$(db_query "SELECT id, text, status FROM nodes $where_clause ORDER BY COALESCE(priority, 2) ASC, created_at DESC, id ASC $limit_clause;") || return 1
        while IFS='|' read -r id text status; do
            [ -n "$id" ] || continue
            local color="$NC"
            case "$status" in
                active) color="$GREEN" ;;
                blocked) color="$RED" ;;
                todo) color="$CYAN" ;;
                done) color="$YELLOW" ;;
            esac
            echo -e "${color}[$status]${NC} $id: $text"
            row_count=$((row_count + 1))
        done <<< "$results"
        local cap_n="$_LIST_DEFAULT_LIMIT"
        [ "$status_filter" = "done" ] && cap_n="$_LIST_DONE_LIMIT"
        local hit_cap=false
        [ "$capped" = true ] && [ "$row_count" -ge "$cap_n" ] && hit_cap=true
        _list_footer "$row_count" "$hit_cap" "$cap_n"
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_show — Show node details
# ═══════════════════════════════════════════════════════════════════════════

# _render_trails — render metadata.trails[] for `wv show` (S2). Shows the latest
# entry as the headline capsule, flags it "stale — verify" when it predates the
# current session start (epoch in .session_snapshot), and collapses older entries
# into a one-line newest-first path summary. No-op when there are no trails.
_render_trails() {
    local metadata="$1"
    local n
    n=$(echo "$metadata" | jq -r '(.trails // []) | length' 2>/dev/null || echo 0)
    [[ "$n" =~ ^[0-9]+$ ]] || n=0
    [ "$n" -gt 0 ] || return 0

    local latest goal state next_step blocking at
    latest=$(echo "$metadata" | jq -c '.trails[-1]' 2>/dev/null)
    goal=$(echo "$latest" | jq -r '.goal // empty' 2>/dev/null)
    state=$(echo "$latest" | jq -r '.state // empty' 2>/dev/null)
    next_step=$(echo "$latest" | jq -r '.next // empty' 2>/dev/null)
    blocking=$(echo "$latest" | jq -r '.blocking // empty' 2>/dev/null)
    at=$(echo "$latest" | jq -r '.at // empty' 2>/dev/null)

    # Staleness: flag when the latest entry predates the current session start.
    local stale="" snapshot
    snapshot=$(wv_session_file "$WV_HOT_ZONE" snapshot)
    if [ -n "$at" ] && [ -f "$snapshot" ]; then
        local start_ts entry_ts
        IFS=$'\t' read -r start_ts _ < "$snapshot"
        entry_ts=$(wv_date_epoch "$at" || echo "")
        if [ -n "$entry_ts" ] && [[ "$start_ts" =~ ^[0-9]+$ ]] && [ "$entry_ts" -lt "$start_ts" ]; then
            stale="  ${YELLOW}⚠ stale — verify${NC}"
        fi
    fi

    echo -e "${CYAN}Trail:${NC}    ${goal}${stale}"
    [ -n "$state" ]     && echo -e "          state: $state"
    [ -n "$next_step" ] && echo -e "          next:  $next_step"
    [ -n "$blocking" ]  && echo -e "          blocking: $blocking"
    if [ "$n" -gt 1 ]; then
        local older
        older=$(echo "$metadata" | jq -r '.trails[:-1] | reverse | map(.goal // "(no goal)") | join("; ")' 2>/dev/null)
        echo -e "          ${CYAN}path ($((n - 1)) earlier):${NC} $older"
    fi
}

# _node_snapshot_line <root> <rev> <path> <id> — the node's {status, updated_at}
# in a committed .weave/nodes.jsonl, or nothing when the revision lacks it.
_node_snapshot_line() {
    local snap line
    snap=$(git -C "$1" show "$2:$3" 2>/dev/null) || return 0
    line=$(grep -F "\"id\":\"$4\"" <<< "$snap") || return 0
    jq -c --arg id "$4" 'select(.id == $id) | {status, updated_at}' <<< "$line" 2>/dev/null
}

# _node_close_time <id> <created_at> — when the node last closed, derived from
# the committed graph rather than stored a second time (wv-90036a). No row
# records a close: updated_at moves on any later edit, and the delta log is
# netted per sync and retired by wv compact --pre-cutover. Git keeps every committed
# .weave/nodes.jsonl, so the newest commit whose snapshot shows the node done
# while its parent's does not is the close; the node's updated_at in that
# snapshot is the close transaction's own timestamp unless an edit followed it
# before the snapshot, and the two commit times bound it either way. Prints one
# JSON object. Opt-in from wv show: the walk costs up to seconds per node.
_node_close_time() {
    local id="$1" created="$2" root rel commit cur prev
    root=$(git rev-parse --show-toplevel 2>/dev/null) || {
        jq -nc '{closed_at: null, reason: "not a git repository: no committed graph history to derive it from"}'
        return 0
    }
    rel=$(wv_relpath "$root" "$WEAVE_DIR/nodes.jsonl") || rel=".weave/nodes.jsonl"
    local last="" first_seen=""
    while IFS= read -r commit; do
        [ -n "$commit" ] || continue
        last="$commit"
        cur=$(_node_snapshot_line "$root" "$commit" "$rel" "$id")
        [ "$(jq -r '.status // ""' <<< "${cur:-{\}}")" = "done" ] || continue
        prev=$(_node_snapshot_line "$root" "$commit^" "$rel" "$id")
        if [ -z "$prev" ]; then
            # Absent from the parent is the node's first appearance (created
            # and closed between two snapshots) only in the oldest commit of
            # its history. Later, it is a prune or a clobber it came back
            # from: wv prune archives done nodes out of the graph and a restore
            # brings them back, which would read as a close at the restore.
            first_seen="$commit"
            continue
        fi
        [ "$(jq -r '.status // ""' <<< "$prev")" != "done" ] || continue
        _node_close_result "$root" "$commit" "$cur" \
            "first committed snapshot showing the node done after one showing it open; exact unless an edit followed the close before that snapshot" "$rel"
        return 0
    # --since takes the full UTC created_at: a bare date reads as that date at
    # the current time of day and drops the morning's commits. --text because
    # Weave's attributes mark nodes.jsonl -diff, which -G would skip. Merge
    # commits stay undiffed: the branch commit that closed the node is walked
    # anyway, and a merge diffed against main would read as the close.
    done < <(git -C "$root" log -s --text --format=%H \
        --since="$created +0000" -G"\"id\":\"$id\"" -- "$rel" 2>/dev/null)
    if [ -n "$first_seen" ] && [ "$first_seen" = "$last" ]; then
        _node_close_result "$root" "$first_seen" "$(_node_snapshot_line "$root" "$first_seen" "$rel" "$id")" \
            "the node first appears in a committed snapshot already done: created and closed between two snapshots" "$rel"
        return 0
    fi
    jq -nc '{closed_at: null, reason: "no committed snapshot shows this node turning done (not yet committed, or the history is shallow)"}'
}

# _node_close_result <root> <commit> <snapshot-line> <source> <path> — the
# close-time object: the node's updated_at in that snapshot, and the window it
# fell in. The window opens at the newest updated_at in the parent's snapshot,
# the last write that snapshot captured, not at the parent's commit time: a
# commit is dated after its pre-commit gate, minutes after its snapshot was
# taken, and a close in those minutes would fall outside a commit-time window.
_node_close_result() {
    local after
    after=$(git -C "$1" show "$2^:$5" 2>/dev/null | jq -rs 'map(.updated_at // empty) | max // ""' 2>/dev/null)
    jq -nc --argjson cur "$3" --arg commit "$(git -C "$1" rev-parse --short "$2")" \
        --arg after "$after" \
        --arg before "$(TZ=UTC git -C "$1" log -1 --format=%cd --date=format-local:'%Y-%m-%d %H:%M:%S' "$2")" --arg source "$4" \
        '{closed_at: $cur.updated_at, commit: $commit, after: $after, before: $before,
          within_window: ($cur.updated_at > $after and $cur.updated_at <= $before), source: $source}'
}

# _show_close_json <id> — the close-time object for wv show --close-time.
_show_close_json() {
    local row
    row=$(db_query "SELECT status || '|' || created_at FROM nodes WHERE id='$(sql_escape "$1")';")
    if [ "${row%%|*}" = "done" ]; then
        _node_close_time "$1" "${row#*|}"
    else
        jq -nc '{closed_at: null, reason: "not closed"}'
    fi
}

# _show_actors_json <id> — who acted on a node, for wv show --actors (wv-8c24e6).
# Graph state cannot answer it: nodes.lineage_actor is the LAST writer (CAS
# ordering, not authorship; bulk stamps overwrote most of it) and a closed node
# keeps no claimed_by. The append-only Delta v2 log keeps one actor_id per
# operation, bound into its operation_sha256, so this reads that log. Coverage
# is the v2 log present in .weave/deltas; earlier history reports nothing.
# A claim is a transition into active, a close a transition into done; a full
# row re-emitted for an already-closed node is not a second close.
_show_actors_json() {
    local id="$1" dir="${WEAVE_DIR:-.weave}/deltas" files
    files=$(grep -rlF --include='*.json' -- "\"$id\"" "$dir" 2>/dev/null || true)
    files=$(grep -F -- '/v2/' <<< "$files" || true)
    if [ -z "$files" ]; then
        jq -nc '{source: "delta-v2-log", events: [], created_by: null, claimed_by: [],
                 closed_by: null, reason: "no Delta v2 operation names this node"}'
        return 0
    fi
    # shellcheck disable=SC2086  # paths come from grep -l over WEAVE_DIR; no spaces
    printf '%s\n' "$files" | xargs jq -c --arg id "$id" '
        ((input_filename | capture("deltas/(?<d>[0-9]{4}-[0-9]{2}-[0-9]{2})/") | .d) // null) as $day
        | (.payload | if type == "string" then fromjson else . end) as $p
        | select($p.entity.id == $id and $p.entity.kind == "node")
        | $p.mutation as $m
        | {seq: .actor_sequence, actor: .actor_id, day: $day, op: $m.kind,
           status: (if $m.kind == "node_patch" then ($m.fields.status.value // null)
                    elif $m.kind == "node_create" then ($m.row.status // null)
                    else null end)}' 2>/dev/null \
    | jq -sc '
        (sort_by(.seq, .actor)) as $e
        | (reduce $e[] as $x ({prev: null, claims: [], closes: []};
              (if $x.status == "active" and .prev != "active" then .claims += [$x] else . end)
              | (if $x.status == "done" and .prev != "done" then .closes += [$x] else . end)
              | (if $x.status != null then .prev = $x.status else . end))) as $t
        | {source: "delta-v2-log",
           events: $e,
           created_by: ([$e[] | select(.op == "node_create")][0] | if . == null then null else {actor, seq, day} end),
           claimed_by: [$t.claims[] | {actor, seq, day}],
           closed_by: ($t.closes | if length == 0 then null else (.[-1] | {actor, seq, day}) end),
           since: ([$e[].day | select(. != null)] | min)}'
}

cmd_show() {
    local id="${1:-}"
    local format="text"
    local mode_arg=""
    local close_time=false
    local actors=false

    shift || true
    while [ $# -gt 0 ]; do
        case "$1" in
            --json)    format="json" ;;
            --json-v2) format="json-v2" ;;
            --mode=*)  mode_arg="${1#--mode=}" ;;
            --close-time) close_time=true ;;
            --actors) actors=true ;;
            -*) _wv_reject_arg show "$1"; return 1 ;;  # wv-016983
        esac
        shift
    done
    local mode
    mode=$(wv_resolve_mode "$mode_arg")
    
    if [ -z "$id" ]; then
        echo -e "${RED}Error: node ID required${NC}" >&2
        wv_call_reason invalid_argument
        return 1
    fi

    # Validate ID format (SQL injection prevention)
    validate_id "$id" || return 1
    
    local query="SELECT id, text, status, json(metadata) AS metadata, created_at, updated_at, alias FROM nodes WHERE id='$id';"

    # Check if node exists
    local exists=$(db_query "SELECT 1 FROM nodes WHERE id='$id';")
    if [ -z "$exists" ]; then
        # A tombstoned id was pruned or deleted (wv-9aba8b). Pruned means evicted
        # to the cold tier, .weave/archive/, which travels with the graph: name
        # it and how to restore it. With no archive row the content is not in
        # this graph: name the replica that removed it. Still exit 1, as for any
        # id the live graph does not hold.
        local _tomb_by _arch_row
        _tomb_by=$(db_query "SELECT lineage_actor FROM tombstones WHERE kind='node' AND id='$id';" 2>/dev/null)
        if [ -n "$(db_query "SELECT 1 FROM tombstones WHERE kind='node' AND id='$id';" 2>/dev/null)" ]; then
            # Read file by file; an archive row that does not parse names
            # file:line here and the id reads as not in the archive (wv-63bc5f).
            _arch_row=$(_wv_archive_latest "${WEAVE_DIR:-.weave}/archive" "$id") || _arch_row=""
            if [ -n "$_arch_row" ]; then
                echo -e "${YELLOW}Node '$id' is not in the live graph: removed by ${_tomb_by:-an unknown replica} (pruned or deleted), held in the archive (.weave/archive/).${NC}" >&2
                jq -r '"  \(.text // "")\n  status: \(.status // "?")   edges archived: \(.edges // [] | length)"' <<< "$_arch_row" >&2
                echo "  Restore it with: wv unarchive $id --with-edges" >&2
            else
                echo -e "${RED}Error: node '$id' was removed by ${_tomb_by:-an unknown replica} and its content is not in this graph's archive: deleted, or pruned on a clone whose archive has not arrived here.${NC}" >&2
            fi
            wv_call_reason not_found
            return 1
        fi
        echo -e "${RED}Error: node '$id' not found${NC}" >&2
        wv_call_reason not_found
        return 1
    fi

    if [ "$format" = "json-v2" ]; then
        local _result
        _result=$(db_query_json_v2 "$query")
        if [ "$close_time" = true ]; then
            _result=$(jq -c --argjson c "$(_show_close_json "$id")" 'map(. + {close_time: $c})' <<< "$_result")
        fi
        if [ "$actors" = true ]; then
            # The actors object grows with every operation on the node, so it
            # travels by file, not argv (MAX_ARG_STRLEN; test-argjson-payload).
            local _af
            _af=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || return 1
            _show_actors_json "$id" > "$_af"
            _result=$(jq -c --slurpfile a "$_af" 'map(. + {actors: $a[0]})' <<< "$_result")
            rm -f "$_af"
        fi
        if [ "$mode" = "bootstrap" ] || [ "$mode" = "discover" ]; then
            echo "$_result" | jq '[.[] | del(.metadata.current_intent)]'
        else
            echo "$_result"
        fi
    elif [ "$format" = "json" ]; then
        if [ "$actors" = true ]; then
            # Unbounded (one event per operation): by file, not argv.
            local _af
            _af=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || return 1
            _show_actors_json "$id" > "$_af"
            if [ "$close_time" = true ]; then
                db_query_json "$query" | jq -c --argjson c "$(_show_close_json "$id")" --slurpfile a "$_af" \
                    'if .[0] then .[0] + {close_time: $c, actors: $a[0]} else empty end'
            else
                db_query_json "$query" | jq -c --slurpfile a "$_af" 'if .[0] then .[0] + {actors: $a[0]} else empty end'
            fi
            rm -f "$_af"
        elif [ "$close_time" = true ]; then
            db_query_json "$query" | jq -c --argjson c "$(_show_close_json "$id")" '(.[0] // empty) + {close_time: $c}'
        else
            db_query_json "$query" | jq -c '.[0] // empty'
        fi
    else
        # Use unit separator — node text can contain '|'
        wv_require_graph || return 1
        sqlite3 -batch -cmd ".timeout 5000" -separator $'\x1f' "$WV_DB" "$query" | while IFS=$'\x1f' read -r id text status metadata created updated node_alias; do
            echo -e "${CYAN}ID:${NC}       $id"
            [ -n "$node_alias" ] && echo -e "${CYAN}Alias:${NC}    $node_alias"
            echo -e "${CYAN}Text:${NC}     $text"
            echo -e "${CYAN}Status:${NC}   $status"

            if [ "$mode" = "bootstrap" ]; then
                # bootstrap: id + text + status only (already printed above)
                true
            elif [ "$mode" = "discover" ]; then
                # discover: + intent (if set) + learning if present
                local _intent _learning
                _intent=$(echo "$metadata" | jq -r '.current_intent // empty' 2>/dev/null)
                [ -n "$_intent" ] && echo -e "${CYAN}Intent:${NC}   $_intent"
                _learning=$(echo "$metadata" | jq -r '.learning // empty' 2>/dev/null)
                if [ -n "$_learning" ]; then
                    echo -e "${CYAN}Learning:${NC} $_learning"
                fi
                _render_trails "$metadata"
            else
                # execute / full: full metadata + timestamps
                local _intent
                _intent=$(echo "$metadata" | jq -r '.current_intent // empty' 2>/dev/null)
                [ -n "$_intent" ] && echo -e "${CYAN}Intent:${NC}   $_intent"
                echo -e "${CYAN}Metadata:${NC} $metadata"
                echo -e "${CYAN}Created:${NC}  $created"
                echo -e "${CYAN}Updated:${NC}  $updated"
                _render_trails "$metadata"
            fi
            if [ "$close_time" = true ]; then
                local _close
                if [ "$status" = "done" ]; then
                    _close=$(_node_close_time "$id" "$created")
                    if [ "$(jq -r '.closed_at // ""' <<< "$_close")" != "" ]; then
                        echo -e "${CYAN}Closed:${NC}   $(jq -r '"\(.closed_at) UTC (snapshot \(.commit), committed between \(.after // "the first commit") and \(.before))"' <<< "$_close")"
                    else
                        echo -e "${CYAN}Closed:${NC}   unknown — $(jq -r '.reason' <<< "$_close")"
                    fi
                else
                    echo -e "${CYAN}Closed:${NC}   not closed"
                fi
            fi
            if [ "$actors" = true ]; then
                echo -e "${CYAN}Actors:${NC}   $(_show_actors_json "$id" | jq -r '
                    if (.events | length) == 0 then "none recorded (\(.reason))"
                    else ("created by \(.created_by.actor // "unknown")"
                          + "; claimed by " + ([.claimed_by[].actor] | unique | if length == 0 then "nobody" else join(", ") end)
                          + "; closed by " + (.closed_by.actor // "not closed")
                          + " [Delta v2 log since \(.since // "?")]") end')"
            fi
        done
        
        # Show blocking relationships, split by whether they still block.
        # This listed every blocks edge regardless of status, so a node whose
        # blockers had all closed still rendered a full "Blocked by:" list while
        # `wv context` reported blocked=false with an empty blocker array. Two
        # surfaces disagreeing about the same node is how stale release
        # bookkeeping gets read as current. The satisfied edges are history
        # worth keeping, so they are shown under their own heading rather than
        # hidden.
        local open_blockers satisfied_blockers
        open_blockers=$(db_query "SELECT source FROM edges e WHERE e.target='$id' AND e.type='blocks' AND EXISTS (SELECT 1 FROM nodes n WHERE n.id=e.source AND n.status != 'done');")
        satisfied_blockers=$(db_query "SELECT source FROM edges e WHERE e.target='$id' AND e.type='blocks' AND EXISTS (SELECT 1 FROM nodes n WHERE n.id=e.source AND n.status = 'done');")
        if [ -n "$open_blockers" ]; then
            echo -e "${CYAN}Blocked by:${NC}"
            echo "$open_blockers" | while read -r blocker_id; do
                local blocker_text=$(db_query "SELECT text FROM nodes WHERE id='$blocker_id';")
                echo "  - $blocker_id: $blocker_text"
            done
        fi
        if [ -n "$satisfied_blockers" ]; then
            echo -e "${CYAN}Blockers cleared:${NC}"
            echo "$satisfied_blockers" | while read -r blocker_id; do
                local blocker_text=$(db_query "SELECT text FROM nodes WHERE id='$blocker_id';")
                echo "  - $blocker_id: $blocker_text"
            done
        fi
        return 0
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_status — Compact status for context injection
# ═══════════════════════════════════════════════════════════════════════════

cmd_status() {
    local format="text"
    local mode_arg=""
    while [ $# -gt 0 ]; do
        case "$1" in
            --json)    format="json" ;;
            --mode=*)  mode_arg="${1#--mode=}" ;;
            -*) _wv_reject_arg status "$1"; return 1 ;;  # wv-016983
        esac
        shift
    done
    local mode
    mode=$(wv_resolve_mode "$mode_arg")

    # Compact status for context injection (~50 tokens). Declared apart from
    # the reads (wv-90083c): `local x=$(...)` reported the local's status, so a
    # graph that could not be read printed blank counts, or zeros as JSON, and
    # exited 0.
    wv_require_graph || return 1
    # The four plain counts come from one read (wv-3125a9), joined into one
    # column so the shell's own separator settings cannot change the split.
    local counts active ready blocked pending_close stale
    if ! { counts=$(db_query "SELECT
            (SELECT COUNT(*) FROM nodes WHERE status='active') || ' ' ||
            (SELECT COUNT(*) FROM nodes WHERE status='blocked') || ' ' ||
            (SELECT COUNT(*) FROM nodes WHERE json_extract(metadata, '$.needs_human_verification') = 1) || ' ' ||
            (SELECT COUNT(*) FROM nodes WHERE status='active' AND datetime(updated_at) < datetime('now', '-24 hours'));") \
        && read -r active blocked pending_close stale <<< "$counts" \
        && [[ "$active $blocked $pending_close $stale" =~ ^[0-9]+\ [0-9]+\ [0-9]+\ [0-9]+$ ]] \
        && ready=$(cmd_ready --count); }; then
        echo -e "${RED}Error: could not read the graph's counts from $WV_DB${NC}" >&2
        return 1
    fi

    # Sync-state: compare DB mtime vs last successful `wv sync --gh` timestamp
    local needs_sync="false"
    local last_sync_at=0
    local stamp_file="$WV_HOT_ZONE/.last_gh_sync"
    if [ -f "$stamp_file" ]; then
        last_sync_at=$(cat "$stamp_file" 2>/dev/null || echo "0")
        # Compare MUTATION COUNTERS, not timestamps and not the file mtime.
        # mtime measures access (SQLite journals on reads), and a timestamp
        # clock cannot see a DELETE -- unlinking the newest edge moved
        # MAX(updated_at) backwards, so an unsynced deletion read as synced.
        local seq_file="$WV_HOT_ZONE/.last_gh_sync_seq"
        local synced_seq now_seq
        synced_seq=$(cat "$seq_file" 2>/dev/null || echo "")
        now_seq=$(wv_mutation_seq "$WV_DB" 2>/dev/null || echo "")
        case "$synced_seq" in ''|*[!0-9]*) synced_seq="" ;; esac
        case "$now_seq" in ''|*[!0-9]*) now_seq="" ;; esac
        if [ -n "$synced_seq" ] && [ -n "$now_seq" ]; then
            [ "$now_seq" -gt "$synced_seq" ] && needs_sync="true"
        else
            # No counter recorded yet (a sync predating this, or an unreadable
            # graph): report needs_sync rather than claiming synced on no
            # evidence. The next sync records one and this self-heals.
            needs_sync="true"
        fi
    else
        needs_sync="true"
    fi

    local git_pending_json git_fields git_sync_pending git_sync_state git_sync_action git_sync_reason git_sync_hint
    git_pending_json=$(_detect_git_pending 2>/dev/null || echo '{}')
    # One jq for all five fields (wv-3125a9); the unit separator is not
    # whitespace to read, so an empty field keeps its place.
    git_fields=$(jq -r '[(.pending // false), (.state // "clean"), (.action // "none"),
                         (.reason // "clean"), (.hint // "no action required")]
                        | map(tostring) | join("\u001f")' <<< "$git_pending_json" 2>/dev/null) \
        || git_fields=$'false\x1fclean\x1fnone\x1fclean\x1fno action required'
    IFS=$'\x1f' read -r git_sync_pending git_sync_state git_sync_action git_sync_reason git_sync_hint <<< "$git_fields"

    if [ "$format" = "json" ]; then
        local primary_id="" primary_text=""
        if [ "${active:-0}" -gt 0 ]; then
            # This owner's claim only (wv-43d6be, wv-1caf6c).
            primary_id=$(resolve_active_primary "$WV_DB" "$WV_HOT_ZONE")
            [ -z "$primary_id" ] || primary_text=$(db_query "SELECT text FROM nodes WHERE id='$primary_id';")
        fi
        jq -n \
            --argjson active "${active:-0}" \
            --argjson ready "${ready:-0}" \
            --argjson blocked "${blocked:-0}" \
            --argjson pending_close "${pending_close:-0}" \
            --argjson stale "${stale:-0}" \
            --argjson needs_sync "$needs_sync" \
            --argjson last_sync_at "$last_sync_at" \
                        --argjson git_sync_pending "$git_sync_pending" \
                        --arg git_sync_state "$git_sync_state" \
                        --arg git_sync_action "$git_sync_action" \
                        --arg git_sync_reason "$git_sync_reason" \
                        --arg git_sync_hint "$git_sync_hint" \
            --arg primary_id "$primary_id" \
            --arg primary_text "$primary_text" \
            '{active:$active, ready:$ready, blocked:$blocked,
              pending_close:$pending_close, stale:$stale,
              needs_sync:$needs_sync,
              last_sync_at:$last_sync_at,
                            git_sync_pending:$git_sync_pending,
                            git_sync_state:$git_sync_state,
                            git_sync_action:$git_sync_action,
                            git_sync_reason:$git_sync_reason,
                            git_sync_hint:$git_sync_hint,
              current: (if $primary_id != "" then {id:$primary_id, text:$primary_text} else null end)}'
        return 0
    fi

    local active_label="$active active"
    if [ "${stale:-0}" -gt 0 ] 2>/dev/null; then
        active_label="$active active ($stale stale)"
    fi

    # bootstrap: counts only — no current node
    if [ "$mode" = "bootstrap" ]; then
        echo "Work: $active_label, $ready ready, $blocked blocked."
        return 0
    fi

    if [ "${pending_close:-0}" -gt 0 ] 2>/dev/null; then
        echo "Work: $active_label, $ready ready, $blocked blocked. $pending_close pending-close."
    else
        echo "Work: $active_label, $ready ready, $blocked blocked."
    fi

    if [ "$active" -gt 0 ]; then
        # This owner's primary, else its newest claim; never another session's
        # active node (wv-43d6be, wv-1caf6c). resolve_active_primary clears a
        # primary that is no longer this owner's active claim.
        local primary current ptext
        primary=$(get_primary_node)
        current=$(resolve_active_primary "$WV_DB" "$WV_HOT_ZONE")
        if [ -n "$current" ]; then
            ptext=$(db_query "SELECT text FROM nodes WHERE id='$current';")
            if [ "$current" = "$primary" ]; then
                echo "Primary: $current: $ptext"
            else
                echo "Current: $current: $ptext"
            fi
        else
            echo "Current: none claimed by this session ($active active, held by other sessions)"
        fi
    fi

    # full: append sync state
    if [ "$mode" = "full" ]; then
        echo "needs_sync: $needs_sync | last_sync_at: $last_sync_at"
        if [ "$git_sync_pending" = "true" ]; then
            echo "git_sync: $git_sync_state | action: $git_sync_action | reason: $git_sync_reason"
            echo "git_hint: $git_sync_hint"
        fi
    elif [ "$git_sync_pending" = "true" ]; then
        echo "git_sync: $git_sync_state | action: $git_sync_action | reason: $git_sync_reason"
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_pending_close — List nodes awaiting human verification before close
# ═══════════════════════════════════════════════════════════════════════════

cmd_pending_close() {
    local json_mode=false count_only=false
    while [ $# -gt 0 ]; do
        case "$1" in
            --json)  json_mode=true ;;
            --count) count_only=true ;;
            *) echo -e "${RED}Unknown option: $1${NC}" >&2; return 1 ;;
        esac
        shift
    done
    wv_require_graph || return 1

    if [ "$count_only" = true ]; then
        db_query "SELECT COUNT(*) FROM nodes WHERE json_extract(metadata, '$.needs_human_verification') = 1;"
        return 0
    fi

    local nodes
    nodes=$(db_query "
        SELECT id || '|' ||
               COALESCE(text,'') || '|' ||
               COALESCE(json_extract(metadata, '$.pending_close.reason'), '') || '|' ||
               COALESCE(json_extract(metadata, '$.pending_close.resume_command'), '')
        FROM nodes
        WHERE json_extract(metadata, '$.needs_human_verification') = 1
        ORDER BY updated_at DESC;")

    if [ -z "$nodes" ]; then
        if [ "$json_mode" = true ]; then
            echo "[]"
        else
            echo "No pending-close nodes."
        fi
        return 0
    fi

    if [ "$json_mode" = true ]; then
        echo "$nodes" | jq -R -s '
            split("\n") | map(select(. != "")) |
            map(split("|") | {id: .[0], text: .[1], reason: .[2], resume_command: .[3]})
        '
        return 0
    fi

    local count
    count=$(echo "$nodes" | grep -c .)
    echo "Pending-close: $count node(s) awaiting human verification."
    while IFS='|' read -r nid ntext reason resume_cmd; do
        [ -z "$nid" ] && continue
        echo "  $nid: $ntext"
        [ -n "$reason" ]     && echo "    Reason:  $reason"
        if [ -n "$resume_cmd" ]; then
            echo "    Resume:  $resume_cmd"
        else
            echo "    Resume:  wv update $nid --metadata='{\"verification\":{\"method\":\"...\",\"result\":\"pass\"}}' && wv done $nid"
        fi
    done <<< "$nodes"
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_update — Update node fields
# ═══════════════════════════════════════════════════════════════════════════

cmd_update_help() {
    cat <<EOF
Usage: wv update <id> [options]

Update fields on an existing node.
Done nodes cannot be reopened with update; use 'wv work <id> --reopen'.

Options (a value starting with -- needs the = form; an unknown argument is
an error, and nothing is written):
  --status=<status>, --status <status>      Set status
  --text=<text>, --text <text>              Replace node text
  --alias=<alias>, --alias <alias>          Set alias (empty string clears it)
  --kind=<kind>, --kind <kind>              Set the node kind (epic|feature|task|finding|
                                            decision|plan|memory|session_history)
  --metadata=<json>, --metadata <json>      Merge JSON into metadata
  --metadata-file=<path>, --metadata-file <path>
                                            Read metadata JSON from file ('-' reads stdin)
  --remove-key=<key>, --remove-key <key>    Remove a metadata key (repeatable; applies with the other flags)
  --echo                                    Print the updated node as JSON

Examples:
  wv update wv-a1b2 --status=active
  wv update wv-a1b2 --metadata '{"priority":1}'
  wv update wv-a1b2 --metadata-file /tmp/node-meta.json
  cat /tmp/node-meta.json | wv update wv-a1b2 --metadata-file -
EOF
}

read_update_metadata_source() {
    local source_path="$1" content

    if [ "$source_path" = "-" ]; then
        content=$(cat) || return 1
    elif [ ! -f "$source_path" ]; then
        echo -e "${RED}Error: metadata file not found: $source_path${NC}" >&2
        echo "Hint: use --metadata '{\"key\":\"value\"}' for inline JSON or point --metadata-file at an existing file." >&2
        return 1
    else
        content=$(cat -- "$source_path") || return 1
    fi
    # A payload read from a file or stdin never passed the dispatcher's argv
    # scan (wv-320587).
    wv_credential_refuse "--metadata-file $source_path" "$content" || return 1
    printf '%s\n' "$content"
}

# validate_metadata_object <json> <source> — metadata is exactly one JSON
# object. jq '.' alone accepted [1], "x", null, an empty value and several
# values: json_patch then REPLACED the node's metadata with a non-object (RFC
# 7396), stored null or '', or failed in SQL after the command had exited 0
# (wv-2c1be6). Slurping counts the values, so every one of those is refused.
validate_metadata_object() {
    local metadata_payload="$1"
    local metadata_source="$2"
    if ! printf '%s' "$metadata_payload" | jq -s -e 'length == 1 and (.[0] | type == "object")' >/dev/null 2>&1; then
        echo -e "${RED}Error: ${metadata_source} must be one JSON object${NC}" >&2
        echo "Hint: use ${metadata_source} '{\"key\":\"value\"}'." >&2
        return 1
    fi
}

validate_update_metadata_json() {
    local metadata_payload="$1"
    local metadata_source="$2"
    local jq_error=""

    if ! jq_error=$(printf '%s' "$metadata_payload" | jq -se 'length == 1 and (.[0] | .)' 2>&1 >/dev/null); then
        echo -e "${RED}Error: invalid JSON in ${metadata_source}${NC}" >&2
        if [ -n "$jq_error" ]; then
            echo "$jq_error" >&2
        fi
        echo "Hint: use --metadata '{\"key\":\"value\"}' for inline JSON or --metadata-file <path> to avoid shell quoting issues." >&2
        return 1
    fi
    validate_metadata_object "$metadata_payload" "$metadata_source" || return 1

    validate_metadata_risk_level "$metadata_payload" "$metadata_source" || return 1
    validate_metadata_hints "$metadata_payload" "$metadata_source" || return 1
    validate_metadata_canonical_numbers "$metadata_payload" "$metadata_source" || return 1

    # Write-time enum guard: reject an explicitly-set off-enum finding.violation_type.
    # Close-time validation alone let invalid findings persist in the graph
    # (wv-43f077 historical:tooling, wv-f51319 measurement-gap — wv-01c378). Only fires
    # when violation_type is being set, so incremental updates are unaffected.
    local _wt_vt
    _wt_vt=$(printf '%s' "$metadata_payload" | jq -r '.finding.violation_type // empty' 2>/dev/null || echo "")
    if [ -n "$_wt_vt" ]; then
        case " $FINDING_VIOLATION_TYPES " in
            *" $_wt_vt "*) ;;
            *)
                echo -e "${RED}Error: invalid finding.violation_type '$_wt_vt' in ${metadata_source}${NC}" >&2
                echo "  Valid: $FINDING_VIOLATION_TYPES" >&2
                return 1
                ;;
        esac
    fi
}

# _wv_require_live_node <id> <command> -- refuse (return 1) unless the live
# graph holds <id>. An UPDATE ... WHERE id matching no row is not an error to
# SQLite, so update and touch printed success and stored nothing; after a load
# that missed a node, that was a silently lost write (wv-1aed7f, wv-bb8255).
# A failed count refuses too: an unanswered question is not a yes.
_wv_require_live_node() {
    local id="$1" command="$2" count
    if ! count=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$(sql_escape "$id")';" 2>/dev/null); then
        echo -e "${RED}Error: could not check that node $id exists; nothing was written${NC}" >&2
        return 1
    fi
    count=$(printf '%s' "$count" | tr -d '[:space:]')
    if [ "$count" != "1" ]; then
        echo -e "${RED}Error: node $id not found; wv $command wrote nothing${NC}" >&2
        echo "Run 'wv show $id' to see whether it was removed or archived, or 'wv load' if it should be here." >&2
        return 1
    fi
}

cmd_update() {
    local id="${1:-}"
    shift || true
    
    if [ -z "$id" ]; then
        echo -e "${RED}Error: node ID required${NC}" >&2
        echo "Run 'wv update --help' for usage." >&2
        return 1
    fi

    if [ "$id" = "--help" ] || [ "$id" = "-h" ]; then
        cmd_update_help
        return 0
    fi

    # Validate ID format (SQL injection prevention)
    validate_id "$id" || return 1
    
    local updates=""
    local proposed_metadata="metadata"
    local echo_mode=false
    local metadata_supplied=false
    local metadata_patch="" kind_flag=""
    local -a remove_keys=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --help|-h)
                cmd_update_help
                return 0
                ;;
            --echo) echo_mode=true ;;
            # Space-separated forms (wv-51605f): rewrite to the =-form and
            # re-dispatch, so both forms share one validation path. A value that
            # itself starts with -- is taken only in the =-form, so a missing
            # value cannot swallow the next option.
            --status|--text|--alias|--remove-key|--kind)
                if [ $# -lt 2 ] || [[ "$2" == --* ]]; then
                    echo -e "${RED}Error: $1 requires a value${NC}" >&2
                    echo "Use $1 <value> or $1=<value>." >&2
                    return 1
                fi
                local _opt="$1"
                shift
                set -- "$_opt=$1" "${@:2}"
                continue
                ;;
            --status=*)
                local status="${1#*=}"
                validate_status "$status" || return 1
                updates="${updates}status='$status',"
                ;;
            --text=*)
                local text="${1#*=}"
                text="${text//\'/\'\'}"
                updates="${updates}text='$text',"
                ;;
            --metadata=*)
                local metadata="${1#*=}"
                if [ "$metadata_supplied" = true ]; then
                    echo -e "${RED}Error: metadata specified more than once${NC}" >&2
                    echo "Use exactly one of --metadata or --metadata-file." >&2
                    return 1
                fi
                validate_update_metadata_json "$metadata" "--metadata" || return 1
                metadata_patch="$metadata"
                metadata_supplied=true
                ;;
            --metadata)
                if [ "$metadata_supplied" = true ]; then
                    echo -e "${RED}Error: metadata specified more than once${NC}" >&2
                    echo "Use exactly one of --metadata or --metadata-file." >&2
                    return 1
                fi
                shift
                if [ $# -eq 0 ]; then
                    echo -e "${RED}Error: --metadata requires a JSON argument${NC}" >&2
                    echo "Hint: use --metadata '{\"key\":\"value\"}' or --metadata-file <path>." >&2
                    return 1
                fi
                local metadata="$1"
                validate_update_metadata_json "$metadata" "--metadata" || return 1
                metadata_patch="$metadata"
                metadata_supplied=true
                ;;
            --metadata-file=*)
                if [ "$metadata_supplied" = true ]; then
                    echo -e "${RED}Error: metadata specified more than once${NC}" >&2
                    echo "Use exactly one of --metadata or --metadata-file." >&2
                    return 1
                fi
                local metadata_file="${1#*=}"
                local metadata=""
                metadata=$(read_update_metadata_source "$metadata_file") || return 1
                validate_update_metadata_json "$metadata" "--metadata-file" || return 1
                metadata_patch="$metadata"
                metadata_supplied=true
                ;;
            --metadata-file)
                if [ "$metadata_supplied" = true ]; then
                    echo -e "${RED}Error: metadata specified more than once${NC}" >&2
                    echo "Use exactly one of --metadata or --metadata-file." >&2
                    return 1
                fi
                shift
                if [ $# -eq 0 ]; then
                    echo -e "${RED}Error: --metadata-file requires a path${NC}" >&2
                    echo "Hint: use --metadata-file /path/to/metadata.json or --metadata-file - for stdin." >&2
                    return 1
                fi
                local metadata_file="$1"
                local metadata=""
                metadata=$(read_update_metadata_source "$metadata_file") || return 1
                validate_update_metadata_json "$metadata" "--metadata-file" || return 1
                metadata_patch="$metadata"
                metadata_supplied=true
                ;;
            --kind=*)
                kind_flag="${1#*=}"
                validate_node_kind "$kind_flag" "--kind" || return 1
                ;;
            --alias=*)
                local alias="${1#*=}"
                if [ "$alias" = "" ]; then
                    updates="${updates}alias=NULL,"
                else
                    updates="${updates}alias='$(sql_escape "$alias")',"
                fi
                ;;
            --remove-key=*)
                local remove_key="${1#*=}"
                if [ -z "$remove_key" ]; then
                    echo -e "${RED}Error: key name required for --remove-key${NC}" >&2
                    return 1
                fi
                validate_metadata_key "$remove_key" || return 1
                case "$remove_key" in
                    node_kind|type)
                        echo -e "${RED}Error: the node kind cannot be removed; use --kind=<kind> to change it${NC}" >&2
                        return 1 ;;
                esac
                # Staged, not written here (wv-bc5b55): an early write-and-return
                # dropped every other flag (--status, a second --remove-key) and
                # left later arguments unparsed, all with exit 0. Removals join
                # the one UPDATE below, after every argument is validated.
                remove_keys+=("$remove_key")
                ;;
            *)
                # No silent drops (wv-51605f): an argument the parser does not
                # consume fails the command before anything is written.
                echo -e "${RED}Error: unknown argument '$1' for wv update${NC}" >&2
                echo "Run 'wv update --help' for usage." >&2
                return 1
                ;;
        esac
        shift
    done

    # Every argument is parsed and validated first, so --help and argument
    # errors keep their own messages; nothing is written before this check.
    _wv_require_live_node "$id" update || return 1

    # The metadata patch is staged so --kind can join it (wv-f7dfd3): a patch
    # touching node_kind or type is mirrored and validated before it is merged.
    # The merge is one SQL json_patch (RFC 7396) on the row's current metadata,
    # COALESCE handling NULL, in parity with --remove-key's json_remove. (An
    # earlier jq merge with a silent "|| echo $metadata" fallback overwrote the
    # stored metadata whenever jq failed.)
    if [ -n "$kind_flag" ]; then
        [ "$metadata_supplied" = true ] || metadata_patch='{}'
        if ! printf '%s' "$metadata_patch" | jq -se --arg k "$kind_flag" \
            'length == 1 and (.[0] | [.node_kind, .type] | map(select(. != null)) | all(. == $k))' >/dev/null 2>&1; then
            echo -e "${RED}Error: --kind=$kind_flag disagrees with the kind in --metadata${NC}" >&2
            return 1
        fi
        metadata_patch=$(printf '%s' "$metadata_patch" | jq -c --arg k "$kind_flag" '. + {node_kind: $k, type: $k}') || return 1
        metadata_supplied=true
    fi
    if [ "$metadata_supplied" = true ]; then
        metadata_patch=$(wv_kind_patch_metadata "$metadata_patch" "--metadata") || return 1
        metadata_patch=$(wv_priority_patch_metadata "$metadata_patch" "--metadata") || return 1
        local metadata_esc="${metadata_patch//\'/\'\'}"
        proposed_metadata="json_patch(COALESCE(metadata, '{}'), '$metadata_esc')"
    fi
    # --remove-key composes with the patch in the same expression (wv-bc5b55).
    # A key both set by the patch and removed has no single meaning: refuse.
    if [ "${#remove_keys[@]}" -gt 0 ]; then
        local _rk _rk_paths=""
        for _rk in "${remove_keys[@]}"; do
            if [ "$metadata_supplied" = true ] && \
               printf '%s' "$metadata_patch" | jq -e --arg k "$_rk" 'has($k)' >/dev/null 2>&1; then
                echo -e "${RED}Error: metadata key '$_rk' is both set by --metadata and removed by --remove-key${NC}" >&2
                return 1
            fi
            _rk_paths="${_rk_paths}, '\$.${_rk}'"
        done
        if [ "$metadata_supplied" = true ]; then
            proposed_metadata="json_remove(${proposed_metadata}${_rk_paths})"
        else
            proposed_metadata="json_remove(COALESCE(metadata, '{}')${_rk_paths})"
        fi
    fi
    if [ "$metadata_supplied" = true ] || [ "${#remove_keys[@]}" -gt 0 ]; then
        updates="${updates}metadata=${proposed_metadata},"
    fi

    if [ -z "$updates" ]; then
        echo -e "${RED}Error: no updates specified${NC}" >&2
        return 1
    fi
    
    # Remove trailing comma, add updated_at
    updates="${updates%,},updated_at=CURRENT_TIMESTAMP"

    # Pattern E: done-node reopen is an explicit work claim, not a generic update.
    if [[ "$updates" == *"status='active'"* ]]; then
        local _cur_status
        _cur_status=$(db_query "SELECT status FROM nodes WHERE id='$id';" 2>/dev/null | tr -d '[:space:]') || true
        if [[ "$_cur_status" == "done" ]]; then
            wv_policy_verdict reopen_requires_explicit_intent deny yes "" "an update would silently reopen a done node"
            echo -e "${RED}Error: cannot reopen a done node with update; use 'wv work $id --reopen'${NC}" >&2
            return 1
        fi
        wv_policy_verdict reopen_requires_explicit_intent allow no "" "not a done node"
    else
        wv_policy_verdict reopen_requires_explicit_intent allow no "" "the update does not set active"
    fi

    # A close through update is still a close: it is judged by the same receipt
    # as wv done, in the same transaction as the write (wv-957fc8).
    if [[ "$updates" == *"status='done'"* ]]; then
        _done_close "$id" "" "$proposed_metadata" "$updates" || return 1
    else
        _close_rules_not_engaged "the update does not close the node"
        _close_children_not_engaged "the update does not close the node"
        if ! db_query "UPDATE nodes SET $updates WHERE id='$id';"; then
            echo -e "${RED}Error: could not update node $id${NC}" >&2
            return 1
        fi
    fi

    # Every update can change the context payload (status, text, alias, or
    # metadata). Do not leave a same-session runtime consumer with stale state.
    invalidate_context_cache "$id"

    # Auto-unblock cascade when status changed to done
    if [[ "$updates" == *"status='done'"* ]]; then
        _do_unblock_cascade "$id"
    fi

    # Stamp promoted_at on finding nodes that lack it (cannot use a SQL trigger —
    # virtual column + warp session trigger interaction crashes SQLite 3.46)
    if [ "$metadata_supplied" = true ]; then
        db_query "UPDATE nodes SET metadata = json_patch(COALESCE(metadata,'{}'), json_object('promoted_at', strftime('%Y-%m-%dT%H:%M:%SZ', 'now')))
                  WHERE id = '$id'
                    AND $(wv_kind_sql) = 'finding'
                    AND json_extract(metadata, '$.promoted_at') IS NULL;" 2>/dev/null || true
    fi

    # Metadata carries criteria, learnings, and handoff state. Persist explicit
    # metadata updates immediately so a commit made inside the normal sync
    # throttle window cannot omit them from the portable graph artifacts.
    if [ "$metadata_supplied" = true ] || [ "${#remove_keys[@]}" -gt 0 ]; then
        if ! auto_sync --force; then
            echo -e "${RED}Error: metadata was updated locally, but portable sync failed; resolve the error and run 'wv sync'${NC}" >&2
            return 1
        fi
    else
        auto_sync_or_warn
    fi

    # Report success only after durability-critical metadata persistence passes.
    # --echo returns the updated node as JSON (avoids a follow-up show call).
    if [ "$echo_mode" = true ]; then
        db_query_json_v2 "SELECT id, text, status, metadata FROM nodes WHERE id='$id';"
    else
        if [ "${#remove_keys[@]}" -gt 0 ]; then
            local _rk_done
            for _rk_done in "${remove_keys[@]}"; do
                echo -e "${GREEN}✓${NC} Removed metadata key '${_rk_done}' from $id"
            done
        fi
        echo -e "${GREEN}✓${NC} Updated: $id"
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_touch — Fire-and-forget metadata write (silent on success)
# Like cmd_update but produces NO stdout. Designed for per-turn intent-setting.
# ═══════════════════════════════════════════════════════════════════════════

cmd_touch() {
    local id="${1:-}"
    shift || true
    
    if [ -z "$id" ]; then
        echo "Error: node ID required" >&2
        return 1
    fi

    validate_id "$id" || return 1
    
    local metadata="" metadata_given=false
    local intent="" intent_given=false
    local -a files_list=()
    while [ $# -gt 0 ]; do
        case "$1" in
            --metadata=*) metadata="${1#--metadata=}"; metadata_given=true ;;
            --intent=*)   intent="${1#--intent=}"; intent_given=true ;;
            --files=*)
                # Comma-separated list of repo-relative file paths to attribute
                IFS=',' read -ra _tf_arr <<< "${1#--files=}"
                for _tf in "${_tf_arr[@]}"; do
                    [ -n "$_tf" ] && files_list+=("$_tf")
                done
                ;;
            *) _wv_reject_arg touch "$1"; return 1 ;;
        esac
        shift
    done

    # A supplied option is validated whatever its value: an empty --metadata=
    # read as absent, so --intent then wrote over input that was never JSON
    # (wv-2c1be6). {} stands in only when --metadata was not given.
    if [ "$metadata_given" = true ]; then
        validate_metadata_object "$metadata" "--metadata" || return 1
    fi
    if [ "$intent_given" = true ] && [ -z "$intent" ]; then
        echo "Error: --intent needs text" >&2
        return 1
    fi

    # --intent is sugar for --metadata='{"current_intent":"..."}'
    # jq takes the raw intent: escaping it first stored the backslashes.
    if [ -n "$intent" ]; then
        [ "$metadata_given" = true ] || metadata='{}'
        if ! metadata=$(printf '%s' "$metadata" | jq -c --arg i "$intent" '. + {current_intent: $i}' 2>/dev/null); then
            echo "Error: invalid JSON in --metadata" >&2
            return 1
        fi
    fi

    if [ -z "$metadata" ] && [ "${#files_list[@]}" -eq 0 ]; then
        echo "Error: --metadata=JSON, --intent=TEXT, or --files=PATH required" >&2
        return 1
    fi

    # Silent on success only: an absent node is an error on stderr (wv-1aed7f).
    _wv_require_live_node "$id" touch || return 1

    if [ -n "$metadata" ]; then
        validate_metadata_risk_level "$metadata" "--metadata" || return 1
        validate_metadata_hints "$metadata" "--metadata" || return 1
        validate_metadata_canonical_numbers "$metadata" "--metadata" || return 1
        metadata=$(wv_kind_patch_metadata "$metadata" "--metadata") || return 1
        metadata=$(wv_priority_patch_metadata "$metadata" "--metadata") || return 1

        local metadata_esc="${metadata//\'/\'\'}"
        # A failed write is a failed touch, not exit 0 with nothing stored.
        if ! db_query "UPDATE nodes SET metadata=json_patch(COALESCE(metadata, '{}'), '$metadata_esc'), updated_at=CURRENT_TIMESTAMP WHERE id='$id';"; then
            echo "Error: could not update metadata for $id" >&2
            return 1
        fi
        invalidate_context_cache "$id"
    fi

    # --files: insert repo-relative paths into node_files for impact attribution
    if [ "${#files_list[@]}" -gt 0 ]; then
        local id_esc="${id//\'/\'\'}"
        for _fpath in "${files_list[@]}"; do
            local _fesc="${_fpath//\'/\'\'}"
            db_query "INSERT OR IGNORE INTO node_files(node_id, path) VALUES ('$id_esc', '$_fesc');" 2>/dev/null || true
        done
    fi
    # No stdout — fire-and-forget. Zero token cost.
}


# ═══════════════════════════════════════════════════════════════════════════
# cmd_allowed_tools — Read metadata.allowed_tools for a node
# ═══════════════════════════════════════════════════════════════════════════

cmd_allowed_tools() {
    local id="${1:-}"
    local format="text"

    shift || true
    while [ $# -gt 0 ]; do
        case "$1" in
            --json) format="json" ;;
        esac
        shift
    done

    if [ -z "$id" ]; then
        echo "Error: node ID required" >&2
        echo "Usage: wv allowed-tools <node_id> [--json]" >&2
        return 1
    fi

    validate_id "$id" || return 1

    local exists
    exists=$(db_query "SELECT COUNT(*) FROM nodes WHERE id='$(sql_escape "$id")';" 2>/dev/null || echo "0")
    if [ "$exists" = "0" ]; then
        echo -e "${RED}Error: node $id not found${NC}" >&2
        return 1
    fi

    local tools_raw
    tools_raw=$(db_query "SELECT json_extract(metadata, '\$.allowed_tools') FROM nodes WHERE id='$(sql_escape "$id")';" 2>/dev/null || echo "")

    if [ "$format" = "json" ]; then
        if [ -z "$tools_raw" ] || [ "$tools_raw" = "null" ]; then
            echo "null"
        else
            echo "$tools_raw"
        fi
    else
        if [ -z "$tools_raw" ] || [ "$tools_raw" = "null" ]; then
            echo "(no allowed_tools set — all gated tools permitted)"
        else
            echo "$tools_raw" | jq -r '.[]?' 2>/dev/null || echo "$tools_raw"
        fi
    fi
}

# _parse_allowed_tools — Convert comma-separated tool list to JSON array string.
# Returns "" if input is empty, so callers can skip the update.
_parse_allowed_tools() {
    local raw="${1:-}"
    [ -z "$raw" ] && return 0
    echo "$raw" | tr ',' '\n' | jq -Rc . | jq -sc .
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_quick — One-shot create + commit + close for trivial tasks
# Creates node as active, commits staged changes, then closes the node.
# This ensures the pre-commit hook (which requires an active node) passes.
# ═══════════════════════════════════════════════════════════════════════════

cmd_quick() {
    local text="${1:-}"  # bare 'wv quick' prints usage, not an unbound-variable crash
    local learning="trivial fix"
    local metadata="{}"

    shift || true
    while [ $# -gt 0 ]; do
        case "$1" in
            --learning=*) learning="${1#*=}" ;;
            --metadata=*) metadata="${1#*=}" ;;
            --*) _wv_reject_arg quick "$1"; return 1 ;;
            *) text="$text $1" ;;
        esac
        shift
    done

    if [ -z "$text" ]; then
        echo -e "${RED}Error: text required${NC}" >&2
        echo "Usage: wv quick \"task description\" [--learning=\"...\"]" >&2
        return 1
    fi

    # Validate metadata JSON
    if ! echo "$metadata" | jq '.' >/dev/null 2>&1; then
        echo -e "${RED}Error: invalid JSON in --metadata${NC}" >&2
        return 1
    fi
    validate_metadata_object "$metadata" "--metadata" || return 1
    validate_metadata_risk_level "$metadata" "--metadata" || return 1
    validate_metadata_hints "$metadata" "--metadata" || return 1
    validate_metadata_canonical_numbers "$metadata" "--metadata" || return 1
    metadata=$(wv_priority_patch_metadata "$metadata" "--metadata") || return 1
    metadata=$(wv_kind_create_metadata "$metadata" "$text" "" "--metadata") || return 1

    if ! _add_dedup_check "$text" "Use 'wv add \"...\" --force' for intentional repeat work"; then
        return 1
    fi

    local id; id=$(generate_id) || return 1

    # Step 1: Create node as ACTIVE and CLAIMED by this actor, so the
    # pre-commit hook admits the commit: since 7eff88740 it admits a commit
    # only under a claim held by the committer, and an unclaimed active node
    # refused every quick commit (wv-bb7589). The JSON is built from the raw
    # values and SQL-escaped once, at the INSERT: escaping before jq stored
    # every apostrophe doubled ("don''t"), in the commit message as well as the
    # node, because text was escaped in place.
    local now_meta
    if ! now_meta=$(printf '%s' "$metadata" | jq -c --arg l "$learning" --arg a "$(resolve_agent_id)" \
            '. + {learning: $l, claimed_by: $a}'); then
        echo -e "${RED}Error: could not merge --learning into --metadata${NC}" >&2
        return 1
    fi

    if ! db_query "INSERT INTO nodes (id, text, status, metadata) VALUES ('$id', '${text//\'/\'\'}', 'active', '${now_meta//\'/\'\'}');"; then
        echo -e "${RED}Error: could not create node $id — no commit attempted${NC}" >&2
        return 1
    fi
    echo -e "${GREEN}✓${NC} $id: $text (active)" >&2

    # Step 2: Commit staged changes if any exist
    local committed=false
    if command -v git >/dev/null 2>&1; then
        local git_root
        git_root=$(git rev-parse --show-toplevel 2>/dev/null || echo "")
        if [ -n "$git_root" ]; then
            # Commit only what the caller staged. `git add -u` used to stage
            # every tracked modification, so running `wv quick` mid-edit swept
            # unrelated in-progress work into a commit whose message described
            # this node's defect (wv-1aca2c). Unstaged work is left alone.
            local has_staged has_unstaged
            has_staged=$(git -C "$git_root" diff --cached --quiet 2>/dev/null; echo $?)
            has_unstaged=$(git -C "$git_root" diff --quiet 2>/dev/null; echo $?)

            if [ "$has_staged" != "0" ]; then
                if git -C "$git_root" commit -m "$text"; then
                    committed=true
                    echo -e "${GREEN}✓${NC} Committed staged changes" >&2
                    if [ "$has_unstaged" != "0" ]; then
                        echo -e "${YELLOW}⚠${NC} Unstaged changes were left uncommitted" >&2
                    fi
                else
                    # A failed commit must not close the node: the work is not
                    # recorded, and a closed node hides that from the next session.
                    echo -e "${RED}Error: commit failed — $id is left ACTIVE${NC}" >&2
                    echo -e "${YELLOW}  Resolve the commit, then close it: wv done $id${NC}" >&2
                    cmd_sync 2>/dev/null || true
                    echo "$id"
                    return 1
                fi
            elif [ "$has_unstaged" != "0" ]; then
                echo -e "${YELLOW}⊘${NC} Nothing staged — unstaged changes left untouched; stage them first to commit" >&2
            else
                echo -e "${YELLOW}⊘${NC} No changes to commit" >&2
            fi
        fi
    fi

    # Step 3: Close the node + unblock cascade. The close is judged by the same
    # receipt as wv done (wv-957fc8); a denied close leaves the node active,
    # like a failed commit, rather than closing past the gate. The claim ends
    # with the close, as in wv done.
    local unclaimed="json_remove(COALESCE(metadata, '{}'), '\$.claimed_by')"
    if ! _done_close "$id" "" "$unclaimed" "status = 'done', metadata = $unclaimed"; then
        echo -e "${RED}Error: close was refused — $id is left ACTIVE${NC}" >&2
        cmd_sync 2>/dev/null || true
        echo "$id"
        return 1
    fi
    _do_unblock_cascade "$id"
    echo -e "${GREEN}✓${NC} $id (quick-closed)" >&2
    echo "$id"

    # Step 4: Sync .weave/ state
    cmd_sync 2>/dev/null || true
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_ship — Done + sync in one command (local completion)
# ═══════════════════════════════════════════════════════════════════════════

_ship_needs_gh() {
    local id="$1"
    local gh_flag="$2"

    if [ "$gh_flag" = true ]; then
        return 0
    fi

    local gh_found
    gh_found=$(db_query "
        WITH RECURSIVE ancestry(id) AS (
            SELECT '$id'
            UNION ALL
            SELECT e.target FROM edges e JOIN ancestry a ON e.source = a.id WHERE e.type = 'implements'
        )
        SELECT 1 FROM nodes n JOIN ancestry a ON n.id = a.id
        WHERE json_extract(n.metadata, '$.gh_issue') IS NOT NULL
        LIMIT 1;
    " 2>/dev/null || true)
    [ -n "$gh_found" ]
}

_ship_sync_without_commit() {
    local previous_skip="${_WV_SKIP_SYNC_COMMIT:-}"
    local previous_skip_set="${_WV_SKIP_SYNC_COMMIT+x}"
    local rc=0
    export _WV_SKIP_SYNC_COMMIT=1
    cmd_sync "$@" || rc=$?
    if [ -n "$previous_skip_set" ]; then
        export _WV_SKIP_SYNC_COMMIT="$previous_skip"
    else
        unset _WV_SKIP_SYNC_COMMIT
    fi
    return "$rc"
}

_ship_mark_pending() {
    local id="$1"
    local mode="$2"
    local changed
    changed=$(db_query "UPDATE nodes
        SET metadata = json_set(COALESCE(metadata,'{}'),
            '$.ship_pending', json('true'),
            '$.ship_pending_mode', '$(sql_escape "$mode")')
        WHERE id = '$(sql_escape "$id")' AND status != 'done';
        SELECT changes();") || return $?
    [ "$changed" = "1" ]
}

_ship_clear_pending_durable() {
    local id="$1"
    local previous_mode mode_present marker_present rc=0
    previous_mode=$(db_query "SELECT COALESCE(json_extract(metadata, '$.ship_pending_mode'), '')
        FROM nodes WHERE id = '$(sql_escape "$id")';" 2>/dev/null || echo "legacy")
    mode_present=$(db_query "SELECT CASE WHEN json_type(metadata, '$.ship_pending_mode') IS NULL THEN 0 ELSE 1 END
        FROM nodes WHERE id = '$(sql_escape "$id")';" 2>/dev/null || echo "0")
    marker_present=$(db_query "SELECT CASE WHEN json_type(metadata, '$.ship_pending') IS NULL THEN 0 ELSE 1 END
        FROM nodes WHERE id = '$(sql_escape "$id")';" 2>/dev/null || echo "0")
    db_query "UPDATE nodes
        SET metadata = json_remove(COALESCE(metadata,'{}'), '$.ship_pending', '$.ship_pending_mode')
        WHERE id = '$(sql_escape "$id")';" >/dev/null || return 1
    _ship_sync_without_commit || rc=$?
    if [ "$rc" -ne 0 ]; then
        if [ "$marker_present" = "1" ] && [ "$mode_present" = "1" ]; then
            db_query "UPDATE nodes
                SET metadata = json_set(COALESCE(metadata,'{}'),
                    '$.ship_pending', json('true'),
                    '$.ship_pending_mode', '$(sql_escape "$previous_mode")')
                WHERE id = '$(sql_escape "$id")';" >/dev/null 2>&1 || true
        elif [ "$marker_present" = "1" ]; then
            db_query "UPDATE nodes
                SET metadata = json_set(COALESCE(metadata,'{}'), '$.ship_pending', json('true'))
                WHERE id = '$(sql_escape "$id")';" >/dev/null 2>&1 || true
        elif [ "$mode_present" = "1" ]; then
            db_query "UPDATE nodes
                SET metadata = json_set(COALESCE(metadata,'{}'), '$.ship_pending_mode', '$(sql_escape "$previous_mode")')
                WHERE id = '$(sql_escape "$id")';" >/dev/null 2>&1 || true
        fi
        return "$rc"
    fi
}

_ship_run() {
    local id="$1"
    local learning="$2"
    local learning_file="$3"
    local gh_flag="$4"
    local skip_verification="$5"
    local no_overlap_check="$6"
    local verification_method="$7"
    local verification_evidence="$8"
    local verification_evidence_file="$9"
    local no_gh="${10:-false}"
    local decision="${11:-}"
    local pattern="${12:-}"
    local pitfall="${13:-}"

    # Validate ID format
    validate_id "$id" || return 1

    # Reject incomplete input before creating any durable protocol state.
    if [ -z "$learning" ] && [ -z "$learning_file" ] && [ -z "$decision" ] &&
       [ -z "$pattern" ] && [ -z "$pitfall" ] && [ "$skip_verification" != true ]; then
        # The bypass path is recorded by cmd_done, which ship delegates to.
        wv_policy_verdict close_requires_learning deny no "" "a close records what the next session would get wrong"
        echo -e "${RED}Error: --learning=\"...\", --learning-file=PATH, or --skip-verification required${NC}" >&2
        echo "Usage: wv ship <id> --learning=\"decision: ... | pattern: ... | pitfall: ...\"" >&2
        return 1
    fi
    local ship_status
    ship_status=$(db_query "SELECT status FROM nodes WHERE id='$(sql_escape "$id")';" 2>/dev/null)
    if [ -z "$ship_status" ] || [ "$ship_status" = "done" ]; then
        if [ -z "$ship_status" ]; then
            wv_policy_refusal input_validation "ship names a node that does not exist"
        else
            wv_policy_refusal expected_conflict "node already closed"
        fi
        echo -e "${RED}Error: ship requires an existing non-done node${NC}" >&2
        return 1
    fi

    # Auto-detect GH sync need before journaling
    local needs_gh=false
    if [ "$no_gh" != true ] && _ship_needs_gh "$id" "$gh_flag"; then
        needs_gh=true
    fi

    # Begin journaled operation
    if ! journal_begin "ship" "{\"id\":\"$id\",\"gh\":$needs_gh}" "persist_intent"; then
        unset _WV_IN_JOURNAL _WV_CURRENT_OP_ID _WV_CURRENT_OP_TYPE
        return 1
    fi

    # Persist intent before close can change node state. The explicit journal
    # phase avoids an unrecoverable begin-with-no-pending-step crash window.
    journal_step 1 "persist_intent" "{\"id\":\"$id\"}" || return $?
    if ! _ship_mark_pending "$id" "pre_close" || ! _ship_sync_without_commit; then
        return 1
    fi
    journal_complete 1 || return $?

    # Step 2: Close the node
    journal_step 2 "done" "{\"id\":\"$id\"}" || return $?
    local done_rc=0
    local done_args=("$id")
    if [ -n "$learning" ]; then
        done_args+=("--learning=$learning")
    fi
    if [ -n "$learning_file" ]; then
        done_args+=("--learning-file=$learning_file")
    fi
    [ -n "$decision" ] && done_args+=("--decision=$decision")
    [ -n "$pattern" ] && done_args+=("--pattern=$pattern")
    [ -n "$pitfall" ] && done_args+=("--pitfall=$pitfall")
    if [ -n "$verification_method" ]; then
        done_args+=("--verification-method=$verification_method")
    fi
    if [ -n "$verification_evidence" ]; then
        done_args+=("--verification-evidence=$verification_evidence")
    fi
    if [ -n "$verification_evidence_file" ]; then
        done_args+=("--verification-evidence-file=$verification_evidence_file")
    fi
    if [ "$no_overlap_check" = true ]; then
        done_args+=("--no-overlap-check")
    fi
    if [ "$no_gh" = true ]; then
        done_args+=("--no-gh")
    fi

    local previous_ship_close="${_WV_SHIP_DURABLE_CLOSE:-}"
    local previous_ship_close_set="${_WV_SHIP_DURABLE_CLOSE+x}"
    export _WV_SHIP_DURABLE_CLOSE=1
    if [ -n "$learning" ] || [ -n "$learning_file" ] || [ -n "$decision" ] ||
       [ -n "$pattern" ] || [ -n "$pitfall" ]; then
        cmd_done "${done_args[@]}" || done_rc=$?
    elif [ "$skip_verification" = true ]; then
        done_args+=("--skip-verification")
        cmd_done "${done_args[@]}" || done_rc=$?
    fi
    if [ -n "$previous_ship_close_set" ]; then
        export _WV_SHIP_DURABLE_CLOSE="$previous_ship_close"
    else
        unset _WV_SHIP_DURABLE_CLOSE
    fi
    if [ "$done_rc" -eq 2 ]; then
        _ship_clear_pending_durable || return $?
        journal_end
        journal_clean
        return 2
    elif [ "$done_rc" -ne 0 ]; then
        return "$done_rc"
    fi
    journal_complete 2 || return $?

    # Step 3: Sync to disk (with GH if needed)
    journal_step 3 "sync" "{\"gh\":$needs_gh}" || return $?
    local sync_rc=0
    if [ "$needs_gh" = true ]; then
        echo -e "${CYAN}ℹ${NC} GitHub-linked node detected — syncing with --gh --mode=fast"
        _ship_sync_without_commit --gh --mode=fast --node="$id" || sync_rc=$?
    else
        _ship_sync_without_commit || sync_rc=$?
    fi
    [ "$sync_rc" -eq 0 ] || return "$sync_rc"
    journal_complete 3 || return $?

    # Marker clearance is itself durable before the journal can complete.
    # Remote sync may still be pending — surfaced via status/doctor/recover.
    journal_step 4 "clear_pending" "{\"id\":\"$id\"}" || return $?
    _ship_clear_pending_durable "$id" || return $?
    journal_complete 4 || return $?
    journal_end || return $?
    journal_clean || return $?
}

cmd_ship() {
    # Check for incomplete operations before starting a new ship
    if journal_has_incomplete 2>/dev/null; then
        echo -e "${YELLOW}⚠ Recovering incomplete operation before shipping...${NC}" >&2
        cmd_recover --auto || return $?
    fi

    local id="${1:-}"
    local learning=""
    local learning_file=""
    local decision=""
    local pattern=""
    local pitfall=""
    local gh_flag=false
    local skip_verification=false
    local no_overlap_check=false
    local verification_method=""
    local verification_evidence=""
    local verification_evidence_file=""

    shift || true
    while [ $# -gt 0 ]; do
        case "$1" in
            --learning=*) learning="${1#*=}" ;;
            --learning-file=*) learning_file="${1#*=}" ;;
            --decision=*) decision="${1#*=}" ;;
            --pattern=*) pattern="${1#*=}" ;;
            --pitfall=*) pitfall="${1#*=}" ;;
            --gh) gh_flag=true ;;
            --skip-verification) skip_verification=true ;;
            --no-overlap-check) no_overlap_check=true ;;
            --verification-method=*) verification_method="${1#*=}" ;;
            --verification-evidence=*) verification_evidence="${1#*=}" ;;
            --verification-evidence-file=*) verification_evidence_file="${1#*=}" ;;
            # GitHub sync is opt-in (--gh), so --no-gh restates the default;
            # callers pass it, and refusing it would break them (wv-86a96a).
            --no-gh) gh_flag=false ;;
            *) _wv_reject_arg ship "$1"; return 1 ;;
        esac
        shift
    done

    if [ -z "$id" ]; then
        echo -e "${RED}Error: node ID required${NC}" >&2
        echo "Usage: wv ship <id> [--learning=\"...\"] [--gh] [--no-overlap-check]" >&2
        return 1
    fi

    _ship_run "$id" "$learning" "$learning_file" "$gh_flag" "$skip_verification" "$no_overlap_check" \
        "$verification_method" "$verification_evidence" "$verification_evidence_file" false \
        "$decision" "$pattern" "$pitfall"
}

cmd_ship_agent() {
    local id="${1:-}"
    local learning=""
    local learning_file=""
    local gh_flag=false
    local skip_verification=false
    local no_overlap_check=false
    local verification_method=""
    local verification_evidence=""
    local verification_evidence_file=""
    local no_gh=false
    local format="json"

    shift || true
    while [ $# -gt 0 ]; do
        case "$1" in
            --learning=*) learning="${1#*=}" ;;
            --learning-file=*) learning_file="${1#*=}" ;;
            --gh) gh_flag=true ;;
            --no-gh) no_gh=true ;;
            --skip-verification) skip_verification=true ;;
            --no-overlap-check) no_overlap_check=true ;;
            --verification-method=*|--verify-method=*) verification_method="${1#*=}" ;;
            --verification-evidence=*|--verify-evidence=*) verification_evidence="${1#*=}" ;;
            --verification-evidence-file=*|--verify-evidence-file=*) verification_evidence_file="${1#*=}" ;;
            --json) format="json" ;;
            --help|-h)
                echo "Usage: wv ship-agent <id> [--learning=\"...\"|--learning-file=PATH] [--verification-method=\"...\"|--verify-method=\"...\"] [--verification-evidence=\"...\"|--verify-evidence=\"...\"|--verification-evidence-file=PATH] [--gh] [--no-gh] [--skip-verification] [--no-overlap-check] [--json]" >&2
                return 0
                ;;
        esac
        shift
    done

    if [ -z "$id" ]; then
        echo -e "${RED}Error: node ID required${NC}" >&2
        echo "Usage: wv ship-agent <id> [--learning=\"...\"|--learning-file=PATH] [--json]" >&2
        return 1
    fi

    local doctor_json doctor_rc=0
    doctor_json=$(cmd_doctor --agent --json 2>/dev/null) || doctor_rc=$?

    local prev_noninteractive="${WV_NONINTERACTIVE:-}"
    local prev_agent_mode="${WV_AGENT_MODE:-}"
    export WV_NONINTERACTIVE=1
    export WV_AGENT_MODE=1

    # Backfill node_files from git history (for surfaces without PostToolUse hooks,
    # e.g. Codex CLI and VS Code Copilot). No-op when node_files already populated.
    local _sa_created_at
    _sa_created_at=$(db_query "SELECT created_at FROM nodes WHERE id='$(sql_escape "$id")';" 2>/dev/null || echo "")
    if [ -n "$_sa_created_at" ] && command -v git >/dev/null 2>&1; then
        local _sa_git_root
        _sa_git_root=$(git rev-parse --show-toplevel 2>/dev/null || echo "")
        if [ -n "$_sa_git_root" ]; then
            # -z: line mode stored a path with a non-ASCII byte in git's quoted
            # form, a name no file has (wv-b2293f). INSERT OR IGNORE dedupes.
            local _sa_path _sa_pe _sa_id_esc="${id//\'/\'\'}"
            while IFS= read -r -d '' _sa_path; do
                [ -n "$_sa_path" ] || continue
                _sa_pe="${_sa_path//\'/\'\'}"
                db_query "INSERT OR IGNORE INTO node_files(node_id, path) VALUES ('$_sa_id_esc', '$_sa_pe');" 2>/dev/null || true
            done < <(git log -z --name-only --format="" --diff-filter=AMR \
                --since="$_sa_created_at" HEAD 2>/dev/null || true)
        fi
    fi

    local ship_output ship_rc=0
    ship_output=$(_ship_run "$id" "$learning" "$learning_file" "$gh_flag" "$skip_verification" \
        "$no_overlap_check" "$verification_method" "$verification_evidence" \
        "$verification_evidence_file" "$no_gh" "" "" "" 2>&1) || ship_rc=$?

    if [ -n "$prev_noninteractive" ]; then
        export WV_NONINTERACTIVE="$prev_noninteractive"
    else
        unset WV_NONINTERACTIVE
    fi
    if [ -n "$prev_agent_mode" ]; then
        export WV_AGENT_MODE="$prev_agent_mode"
    else
        unset WV_AGENT_MODE
    fi

    local node_json="null"
    node_json=$(db_query_json_v2 "SELECT id, text, status, metadata FROM nodes WHERE id='$id';" 2>/dev/null | jq '.[0] // null' 2>/dev/null || echo 'null')

    if [ "$format" = "json" ]; then
        local result_status="shipped"
        if [ "$doctor_rc" -ne 0 ]; then
            result_status="doctor_failed"
        elif [ "$ship_rc" -eq 2 ]; then
            result_status="pending_close"
        elif [ "$ship_rc" -ne 0 ]; then
            result_status="ship_failed"
        fi

        jq -n \
            --arg status "$result_status" \
            --arg node_id "$id" \
            --rawfile ship_output <(printf '%s' "$ship_output") \
            --slurpfile doctor <(printf '%s' "$doctor_json") \
            --argjson ship_rc "$ship_rc" \
            --argjson doctor_rc "$doctor_rc" \
            --slurpfile node <(printf '%s' "$node_json") \
            '{
                status: $status,
                node_id: $node_id,
                noninteractive: true,
                agent_mode: true,
                doctor: $doctor[0],
                ship_exit_code: $ship_rc,
                doctor_exit_code: $doctor_rc,
                node: $node[0],
                ship_output: $ship_output
            }'
        if [ "$doctor_rc" -ne 0 ]; then
            return "$doctor_rc"
        fi
        return "$ship_rc"
    fi

    if [ "$doctor_rc" -ne 0 ]; then
        echo "$doctor_json"
        return "$doctor_rc"
    fi
    printf '%s\n' "$ship_output"
    return "$ship_rc"
}

# ═══════════════════════════════════════════════════════════════════════════
# cmd_delete — Permanently delete a node and its edges
# ═══════════════════════════════════════════════════════════════════════════

cmd_delete() {
    local id="${1:-}"
    local force=false
    local dry_run=false
    local close_gh=true

    shift || true
    while [ $# -gt 0 ]; do
        case "$1" in
            --force) force=true ;;
            --dry-run) dry_run=true ;;
            --no-gh) close_gh=false ;;
        esac
        shift
    done

    if [ -z "$id" ]; then
        echo -e "${RED}Error: node ID required${NC}" >&2
        echo "Usage: wv delete <id> [--force] [--dry-run] [--no-gh]" >&2
        return 1
    fi

    validate_id "$id" || return 1

    # Verify node exists
    local node_text node_status
    node_text=$(db_query "SELECT text FROM nodes WHERE id='$id';")
    node_status=$(db_query "SELECT status FROM nodes WHERE id='$id';")
    if [ -z "$node_text" ]; then
        wv_policy_refusal input_validation "delete names a node that does not exist"
        echo -e "${RED}Error: node $id not found${NC}" >&2
        return 1
    fi

    # Check for children (nodes that implement this one)
    local children
    children=$(db_query "SELECT source FROM edges WHERE target='$id' AND type='implements';")
    if [ -n "$children" ] && [ "$force" = "true" ]; then
        wv_policy_verdict delete_preserves_children allow yes --force "deleted a node with children, orphaning them"
    elif [ -n "$children" ]; then
        local child_count
        child_count=$(( $(echo "$children" | wc -l) ))
        wv_policy_verdict delete_preserves_children deny yes "" "deleting a node with children orphans them"
        echo -e "${RED}Error: node $id has $child_count child node(s):${NC}" >&2
        echo "$children" | while read -r child_id; do
            local child_text
            child_text=$(db_query "SELECT COALESCE(alias, substr(text,1,50)) FROM nodes WHERE id='$child_id';")
            echo -e "  ${CYAN}$child_id${NC}: $child_text" >&2
        done
        echo -e "${YELLOW}Use --force to delete anyway (children will be orphaned)${NC}" >&2
        return 1
    else
        wv_policy_verdict delete_preserves_children allow no "" "the node has no children"
    fi

    # Collect edge info for display
    local edge_count
    edge_count=$(db_query "SELECT COUNT(*) FROM edges WHERE source='$id' OR target='$id';")

    # Get GH issue number for closing
    local gh_num=""
    local meta_raw meta
    meta_raw=$(db_query_json "SELECT metadata FROM nodes WHERE id='$id';" 2>/dev/null || echo "[]")
    meta=$(echo "$meta_raw" | jq -r '.[0].metadata // "{}"' 2>/dev/null || echo "{}")
    if [[ "$meta" != "{"* ]]; then
        meta=$(echo "$meta" | jq -r '.' 2>/dev/null || echo "{}")
    fi
    gh_num=$(echo "$meta" | jq -r '.gh_issue // empty' 2>/dev/null)

    if [ "$dry_run" = "true" ]; then
        echo -e "${YELLOW}Would delete:${NC}"
        echo "  Node: $id [$node_status]"
        echo "  Text: $node_text"
        echo "  Edges: $edge_count"
        if [ -n "$gh_num" ] && [ "$gh_num" != "null" ]; then
            local _dry_owner_count
            # CAST: gh_issue is stored as a JSON number; a bare INTEGER never
            # equals a TEXT literal in SQLite, so compare as TEXT on both sides.
            _dry_owner_count=$(db_query "SELECT COUNT(*) FROM nodes WHERE id<>'$id' AND CAST(json_extract(metadata,'$.gh_issue') AS TEXT)='$gh_num';" 2>/dev/null || echo "0")
            if [ "${_dry_owner_count:-0}" -gt 0 ]; then
                echo "  GitHub issue: #$gh_num (would NOT be closed — $((${_dry_owner_count:-0})) other node(s) still map this issue)"
            else
                echo "  GitHub issue: #$gh_num (would be closed)"
            fi
        fi
        return 0
    fi

    # Begin journaled operation
    journal_begin "delete" "{\"id\":\"$id\",\"gh_issue\":\"${gh_num:-}\"}"

    # Step 1: SQLite delete (archive + edges + node)
    journal_step 1 "sqlite_delete" "{\"id\":\"$id\"}"

    # Archive node to JSONL before deletion, but not from a DB foreign to
    # WEAVE_DIR (a WV_DB override with WEAVE_DIR from the working directory):
    # that DB is not this repository's graph, and its rows do not belong in the
    # repository's recovery archive (wv-5d5ef2, wv-7ab3cd).
    if ! _wv_db_foreign_to_weave_dir; then
        local archive_dir="$WEAVE_DIR/archive"
        local archive_file="$archive_dir/$(date +%Y-%m-%d).jsonl"
        # The row is written whole after a newline (wv-63bc5f): appended onto a
        # torn row it fused with it. A failed write refuses the delete: the
        # archive is its only recovery copy.
        local _del_row
        if ! mkdir -p "$archive_dir" \
            || ! _del_row=$(db_query_json "SELECT * FROM nodes WHERE id='$id'" | jq -c '.[]') \
            || ! printf '%s\n' "$_del_row" | _wv_archive_append "$archive_file"; then
            echo -e "${RED}Error: could not archive $id to $archive_file; nothing deleted${NC}" >&2
            return 1
        fi
    fi

    # Collect connected nodes for cache invalidation
    local affected_nodes="$id"
    local connected
    connected=$(db_query "SELECT DISTINCT source FROM edges WHERE target='$id' UNION SELECT DISTINCT target FROM edges WHERE source='$id';" | tr '\n' ' ')
    affected_nodes="$affected_nodes $connected"
    # Nodes this one blocks: their status is recomputed once it is gone (wv-81338c).
    local _del_blocked
    _del_blocked=$(_blocks_targets_of "$id") || return 1

    # Capture lineage BEFORE the DELETEs so the deletion tombstones carry the
    # highest lineage each row held (wv-0d5e07).
    local _del_agent _del_tombs _del_tomb_sql
    _del_agent="$(resolve_agent_id 2>/dev/null || echo unknown)"
    _del_tombs=$(db_capture_tombstones "$id") || return 1
    _del_tomb_sql=$(db_tombstones_sql "$_del_agent" <<< "$_del_tombs") || return 1

    # The deletion and its cross-machine tombstones must land together. A
    # refused tombstone must not leave an unrecorded deletion, and a refused
    # DELETE must not leave a tombstone that will later remove the kept node.
    if ! db_query "BEGIN IMMEDIATE;
        $_del_tomb_sql
        DELETE FROM edges WHERE source='$id' OR target='$id';
        DELETE FROM node_files WHERE node_id='$id';
        DELETE FROM nodes WHERE id='$id';
        COMMIT;"; then
        echo -e "${RED}Error: could not delete node $id${NC}" >&2
        return 1
    fi
    if [ -n "$_del_blocked" ]; then
        # shellcheck disable=SC2086  # one ID per word
        _recompute_blocked_targets $_del_blocked >/dev/null || {
            echo -e "${RED}Error: deleted $id but could not recompute the status of: $_del_blocked${NC}" >&2
            return 1
        }
    fi

    # Re-dump state.sql with the tombstones immediately
    # (D-3/D-4 fix, wv-0d5e07). auto_sync is throttled and may not fire, leaving
    # state.sql stale with the deleted node; wv load would then resurrect it. The
    # tombstone rows (node + every incident edge) travel in state.sql and let each
    # clone's _reconcile_tombstones drop the row again if the delta back-catalog
    # replays its creation. tombstones has no _warp trigger so this stays local
    # (delete is non-propagating), like the .prune_epoch it replaces.
    if ! _redump_state_after_removal 1; then
        echo -e "${RED}Error: deletion remains in the hot-zone database; state.sql was not persisted — run 'wv sync'${NC}" >&2
        return 1
    fi
    journal_complete 1

    echo -e "${GREEN}✓${NC} Deleted: $id ($node_text)"
    [ "$edge_count" -gt 0 ] && echo "  Removed $edge_count edge(s)"

    # Step 2: Close matching GitHub issue if linked and no other node still owns it
    if [ "$close_gh" = "true" ] && [ -n "$gh_num" ] && [ "$gh_num" != "null" ]; then
        journal_step 2 "gh_close" "{\"issue\":$gh_num}"
        local _gh_owner_count
        # CAST: see dry-run survivor query above — integer-stored gh_issue
        # never matches a TEXT literal without the cast.
        _gh_owner_count=$(db_query "SELECT COUNT(*) FROM nodes WHERE id<>'$id' AND CAST(json_extract(metadata,'$.gh_issue') AS TEXT)='$gh_num';" 2>/dev/null || echo "0")
        if [ "${_gh_owner_count:-0}" -gt 0 ]; then
            echo -e "${YELLOW}ℹ${NC} Skipped closing GitHub issue #$gh_num — ${_gh_owner_count} other node(s) still map this issue" >&2
        elif command -v gh >/dev/null 2>&1; then
            local repo
            repo=$(gh repo view --json nameWithOwner -q '.nameWithOwner' 2>/dev/null || echo "")
            if [ -n "$repo" ]; then
                local _del_gh_state
                _del_gh_state=$(gh issue view "$gh_num" --repo "$repo" --json state -q '.state' 2>/dev/null || echo "")
                if [ "$_del_gh_state" = "OPEN" ]; then
                    gh issue close "$gh_num" --repo "$repo" --comment "Deleted from Weave graph (node \`$id\`)" 2>/dev/null && \
                        echo -e "${GREEN}✓${NC} Closed GitHub issue #$gh_num" >&2 || \
                        echo -e "${YELLOW}Warning: Could not close GitHub issue #$gh_num${NC}" >&2
                fi
            fi
        fi
        journal_complete 2
    fi

    journal_end
    journal_clean

    # Invalidate caches for affected nodes
    for affected_id in $affected_nodes; do
        invalidate_context_cache "$affected_id" 2>/dev/null || true
    done

    auto_sync_or_warn
}

# Moved unchanged from wv-cmd-ops.sh (wv-c153c4), so wv done no longer loads that module.

# ═══════════════════════════════════════════════════════════════════════════
# validate_on_done — Write-time validation warnings when closing a node
# ═══════════════════════════════════════════════════════════════════════════

validate_on_done() {
    local id="${1:-}"
    local suppress_warn="${WV_NO_WARN:-0}"

    # Suppressed by env or --no-warn
    [ "$suppress_warn" = "1" ] && return 0

    local warnings=""

    # Check: no learning captured
    local has_learning
    has_learning=$(db_query "
        SELECT COUNT(*) FROM nodes WHERE id='$id'
        AND (json_extract(metadata, '\$.decision') IS NOT NULL
          OR json_extract(metadata, '\$.pattern') IS NOT NULL
          OR json_extract(metadata, '\$.pitfall') IS NOT NULL
          OR json_extract(metadata, '\$.learning') IS NOT NULL);
    " 2>/dev/null || echo "0")
    if [ "$has_learning" = "0" ]; then
        warnings="${warnings}\n  ⚠ No learning captured — consider: --learning=\"...\""
    fi

    # Check: no verification evidence
    # Suppressed when: (a) verification_method metadata is set, or (b) learning string
    # contains implicit verification keywords (test, passed, verified, lint, etc.)
    local has_verification
    has_verification=$(db_query "
        SELECT COUNT(*) FROM nodes WHERE id='$id'
        AND json_extract(metadata, '\$.verification_method') IS NOT NULL;
    " 2>/dev/null || echo "0")
    if [ "$has_verification" = "0" ]; then
        local learning_text has_implicit kw
        learning_text=$(db_query "
            SELECT LOWER(
                COALESCE(json_extract(metadata, '\$.learning'), '') || ' ' ||
                COALESCE(json_extract(metadata, '\$.decision'), '') || ' ' ||
                COALESCE(json_extract(metadata, '\$.pattern'),  '') || ' ' ||
                COALESCE(json_extract(metadata, '\$.pitfall'),  '')
            )
            FROM nodes WHERE id='$id';
        " 2>/dev/null || echo "")
        has_implicit=false
        for kw in "test" "passed" "verified" "lint" "clean" "make check" "pytest" "ruff" "mypy" "shellcheck"; do
            if [[ "$learning_text" == *"$kw"* ]]; then
                has_implicit=true
                break
            fi
        done
        if [ "$has_implicit" = false ]; then
            warnings="${warnings}\n  ⚠ No verification evidence — consider: wv update $id --metadata='{\"verification_method\":\"tests passed\"}'"
        fi
    fi

    local node_meta node_type finding_missing
    node_meta=$(_done_read_metadata "$id")
    node_type=$(echo "$node_meta" | jq -r '.node_kind // .type // "task"' 2>/dev/null || echo "task")
    if [ "$node_type" = "finding" ]; then
        finding_missing=$(_finding_missing_fields "$node_meta" | paste -sd ', ' - || true)
        if [ -n "$finding_missing" ]; then
            warnings="${warnings}\n  ⚠ Incomplete finding schema — missing or invalid ${finding_missing}"
        fi
    fi

    # Check: orphan node (no edges)
    # Findings are capture-and-park by design — orphan warning is noise for
    # them. wv-cccf70: same reasoning extends to a node explicitly created
    # with --standalone (metadata.standalone=true) -- that flag IS the
    # declaration that no edges are expected; warning about the exact state
    # it creates trains the reader to ignore validation hints.
    if [ "$node_type" != "finding" ]; then
        local edge_count is_standalone
        edge_count=$(db_query "
            SELECT COUNT(*) FROM edges
            WHERE source='$id' OR target='$id';
        " 2>/dev/null || echo "0")
        is_standalone=$(echo "$node_meta" | jq -r '.standalone // false' 2>/dev/null || echo "false")
        if [ "$edge_count" = "0" ] && [ "$is_standalone" != "true" ]; then
            warnings="${warnings}\n  ⚠ Orphan node — no edges. Consider: wv link $id <parent> --type=implements"
        fi
    fi

    # Check: touched files with deteriorating complexity trend
    local trend_rows trend_path trend_direction
    trend_rows=$(db_query "
        SELECT nf.path || '|' || ft.direction
        FROM node_files nf
        JOIN nodes n ON n.id=nf.node_id
        JOIN file_trend ft ON ft.path = nf.path
        WHERE nf.node_id='$id'
          AND (json_type(n.metadata, '\$.completion_scope.files') IS NULL
               OR nf.path IN (SELECT value FROM json_each(n.metadata, '\$.completion_scope.files')))
          AND ft.direction='deteriorating'
        ORDER BY nf.path;
    " 2>/dev/null || true)
    if [ -n "$trend_rows" ]; then
        while IFS='|' read -r trend_path trend_direction; do
            [ -z "$trend_path" ] && continue
            warnings="${warnings}\n  ⚠ Complexity trend ${trend_direction}: ${trend_path}"
        done <<< "$trend_rows"
    fi

    # Check: metadata size guard — large metadata (>50KB) causes sqlite3 -json to hang during sync
    local meta_size
    meta_size=$(db_query "
        SELECT LENGTH(COALESCE(metadata, '{}')) FROM nodes WHERE id='$id';
    " 2>/dev/null || echo "0")
    if [ "$meta_size" -gt 51200 ] 2>/dev/null; then
        warnings="${warnings}\n  ⚠ Metadata is ${meta_size} bytes (>50KB) — may cause wv sync to hang. Check for escape accumulation in learning strings."
    fi

    # Print warnings if any
    if [ -n "$warnings" ]; then
        echo -e "${YELLOW}Validation hints:${NC}${warnings}" >&2
    fi
}

# ═══════════════════════════════════════════════════════════════════════════
# score_learning — Heuristic quality score for learning metadata
# ═══════════════════════════════════════════════════════════════════════════

score_learning() {
    local id="${1:-}"
    local score=0

    local meta
    meta=$(db_query "SELECT json(metadata) FROM nodes WHERE id='$id';" 2>/dev/null)
    [ -z "$meta" ] && return

    # Collect all learning text (decision + pattern + pitfall + learning)
    local all_text
    all_text=$(echo "$meta" | jq -r '[.decision, .pattern, .pitfall, .learning] | map(select(. != null)) | join(" ")' 2>/dev/null)
    [ -z "$all_text" ] && return

    # +1: Length > 20 chars (not a stub)
    if [ ${#all_text} -gt 20 ]; then
        score=$((score + 1))
    fi

    # +2: Has categorized structure — either typed fields present or prefix in raw learning
    local has_typed
    has_typed=$(echo "$meta" | jq -r 'if (.decision != null or .pattern != null or .pitfall != null) then "yes" else "no" end' 2>/dev/null)
    if [ "$has_typed" = "yes" ] || grep -qiE '(pattern:|pitfall:|decision:|technique:)' <<< "$all_text"; then
        score=$((score + 2))
    fi

    # +1: References a specific file or function (contains . or / or ())
    if grep -qE '(\.[a-z]{1,4}\b|/[a-z]|[a-z_]+\(\))' <<< "$all_text"; then
        score=$((score + 1))
    fi

    # Store score in metadata
    local new_meta
    new_meta=$(echo "$meta" | jq --argjson s "$score" '. + {learning_hygiene: $s}' 2>/dev/null)
    if [ -n "$new_meta" ]; then
        new_meta="${new_meta//\'/\'\'}"
        db_query "UPDATE nodes SET metadata='$new_meta' WHERE id='$id';" 2>/dev/null
    fi
}
