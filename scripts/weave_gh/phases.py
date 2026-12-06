"""Sync phases: Weave→GitHub, GitHub→Weave, and closed sync."""

from __future__ import annotations

import getpass
import json
import os
import re
import socket
import subprocess
from functools import lru_cache
from typing import Any

from weave_gh import log
from weave_gh.body import (
    compose_issue_body,
    extract_human_content,
    extract_weave_block,
    should_update_body,
)
from weave_gh.cli import _run, gh_cli, wv_cli
from weave_gh.data import (
    _resolve_db_path,
    compute_impacted_node_ids,
    get_edges_for_node,
    get_parent,
    get_repo,
)
from weave_gh.digest_cache import (
    compute_structural_digest,
    extract_weave_hash,
    is_cache_hit,
    update_cache,
)
from weave_gh.repair_checkpoint import (
    mark_processed,
    processed_ids,
    save_checkpoint,
)
from weave_gh.labels import (
    get_labels_for_node,
    parse_gh_labels_to_metadata,
    sync_issue_labels,
)
from weave_gh.models import (
    NODE_ID_RE,
    NODE_KINDS,
    NODE_STATUSES,
    GitHubIssue,
    Mode,
    SyncStats,
    WeaveNode,
)
from weave_gh.rendering import build_close_comment, render_issue_body

from weave_gh.body import parse_gh_body_description, parse_issue_template_fields

# Marker left by both `wv done` and sync Phase 1 when closing a GH issue.
# Used to detect Weave-closed issues and prevent phantom reopens.
_WEAVE_CLOSE_MARKER = "Completed. Weave node"

# Issue creation policy (owner ruling 2026-11-10 on wv-cb8268). The first full
# sync of 2026-11-01 created 178 issues, 149 closed at once, for memory nodes
# and long-done nodes that had never had one. A memory node never gets an
# issue: memories graduate project-locally. A done node with no gh_issue never
# gets one: an issue tracks open work, and a node created with --gh carries its
# issue from birth. Before Phase 1 writes anything, a sync counts the issues it
# may create and refuses above WV_GH_CREATE_LIMIT (default 25) unless --yes.
DEFAULT_CREATE_LIMIT = 25


class CreationLimitExceeded(Exception):
    """A sync would create more issues than the limit allows without --yes."""

    def __init__(self, planned: list[WeaveNode], limit: int) -> None:
        self.planned = planned
        self.limit = limit
        super().__init__(f"{len(planned)} issue(s) to create, limit {limit}")


def creation_skip_reason(node: WeaveNode) -> str | None:
    """Why ``node`` must not get a new GitHub issue, or None when it may."""
    if node.node_type == "memory":
        return "memory node"
    if node.status == "done" and not node.gh_issue:
        return "done node with no issue"
    return None


def create_limit_from_env() -> int:
    """WV_GH_CREATE_LIMIT as a non-negative int; the default when unset or invalid."""
    raw = os.getenv("WV_GH_CREATE_LIMIT", "")
    if raw.isdigit():
        return int(raw)
    if raw:
        log.warning("⚠️  WV_GH_CREATE_LIMIT=%r is not a whole number; using %d", raw, DEFAULT_CREATE_LIMIT)
    return DEFAULT_CREATE_LIMIT


def planned_creations(candidates: list[WeaveNode], issues: list[GitHubIssue]) -> list[WeaveNode]:
    """The candidates Phase 1 may create an issue for: an upper bound, since a
    weave-synced title match found later backfills instead of creating."""
    issue_numbers = {i.number for i in issues}
    planned: list[WeaveNode] = []
    for node in candidates:
        if node.is_test or node.no_sync or node.node_type == "finding":
            continue
        if node.status not in NODE_STATUSES or creation_skip_reason(node):
            continue
        if node.gh_issue and node.gh_issue in issue_numbers:
            continue
        if _find_gh_match_by_body(node.id, issues) is not None:
            continue
        planned.append(node)
    return planned


# Cache of known-invalid assignee logins to avoid repeated failed API calls.
_invalid_assignees: set[str] = set()
_REIMPORTED_PRESERVE_MARKERS = ("## Tasks", "## Dependency Graph", "```mermaid")


def _reimported_body_has_structured_sections(issue_body: str) -> bool:
    """Return True when a body contains Weave task/graph sections to preserve."""
    _, weave_content = extract_weave_block(issue_body)
    if not weave_content:
        return False
    return any(marker in weave_content for marker in _REIMPORTED_PRESERVE_MARKERS)


@lru_cache(maxsize=1)
def _current_gh_login() -> str | None:
    """Return the authenticated GH login for this sync process, if available."""
    result = _run(["gh", "api", "user", "--jq", ".login"], check=False)
    if result.returncode != 0:
        return None
    login = result.stdout.strip()
    return login or None


# Harnesses resolve_agent_id() (scripts/lib/wv-resolve-runtime.sh) prefixes onto
# claimed_by as <harness>-<host>-<user>, plus -h<digest16> for a harness session
# (wv-99978b, wv-24d57b, _is_local_session_claim). Kept in sync manually; there is no single
# source both languages import from. See docs/AGENT-IDENTITY-CONTRACT.md for the
# full contract this module is obligated to recognize (wv-5fbc6c).
# The harness label is open (wv-08d7f9): AI_AGENT names it, reduced to
# [a-z0-9] and at most 24 characters (_wv_ai_agent_label), so pi, amp or a
# future harness prefixes claimed_by without a change here.
_AGENT_HARNESS_LABEL = r"[a-z0-9]{1,24}"


def _desired_assignee_for_node(node: WeaveNode) -> str | None:
    """Resolve the GH assignee login to sync for a node.

    `claimed_by` is primarily a local lock identity -- either the bare
    `hostname-user` fallback or a harness-prefixed `<harness>-hostname-user`
    written by resolve_agent_id() (bash) -- not necessarily a GitHub login. For
    active local claims (bare or harness-prefixed), map back to the
    authenticated GH user; for done nodes, skip assignee sync entirely.
    """
    if node.status == "done" or not node.claimed_by:
        return None

    host_user = f"{socket.gethostname()}-{getpass.getuser()}"
    local_agent_ids = {
        value for value in (os.getenv("WV_AGENT_ID"), host_user) if value
    }
    harness_claim = re.fullmatch(
        rf"{_AGENT_HARNESS_LABEL}-{re.escape(host_user)}", node.claimed_by
    )
    if (
        node.claimed_by in local_agent_ids
        or harness_claim is not None
        or _is_local_session_claim(node.claimed_by, host_user)
    ):
        return _current_gh_login()
    return node.claimed_by


def _is_local_session_claim(claimed_by: str, host_user: str) -> bool:
    """True for a session-qualified local claim (wv-99978b, wv-24d57b).

    resolve_agent_id() appends ``-h<digest16>`` -- the first 16 hex of sha256
    over the whole session id -- to ``<harness>-<host>-<user>`` when the
    harness carries a session id, so any session of this host and user maps to
    the GH login. Claims written before wv-24d57b carry the legacy
    ``-s<sid12>`` (1 to 12 characters of [A-Za-z0-9]) and still map.
    """
    pattern = (
        rf"{_AGENT_HARNESS_LABEL}-{re.escape(host_user)}"
        r"-(?:h[0-9a-f]{16}|s[A-Za-z0-9]{1,12})"
    )
    return re.fullmatch(pattern, claimed_by) is not None


def _is_valid_assignee(login: str, repo: str) -> bool:
    """Return True if login is a valid assignee for repo (cached)."""
    if login in _invalid_assignees:
        return False
    result = _run(["gh", "api", f"repos/{repo}/assignees/{login}"], check=False)
    if result.returncode == 0:
        return True
    _invalid_assignees.add(login)
    log.warning(
        "  ⚠ %r is not a valid assignee for %s — skipping assignment", login, repo
    )
    return False


def _sync_assignee(
    gh_num: int,
    desired: str | None,
    current_assignees: list[str],
    repo: str,
    *,
    dry_run: bool = False,
) -> bool:
    """Sync a single assignee to a GH issue. Returns True if changed."""
    current = current_assignees[0] if current_assignees else None
    if desired == current:
        return False
    if dry_run:
        log.info(
            "  [dry-run] Would set assignee of #%d to %s", gh_num, desired or "(none)"
        )
        return True
    if desired:
        if not _is_valid_assignee(desired, repo):
            return False
        result = _run(
            [
                "gh",
                "issue",
                "edit",
                str(gh_num),
                "--repo",
                repo,
                "--add-assignee",
                desired,
            ],
            check=False,
        )
        if result.returncode != 0:
            log.warning(
                "  ⚠ Failed to assign #%d to %r: %s",
                gh_num,
                desired,
                result.stderr.strip(),
            )
            return False
        log.info("  👤 Assigned #%d to %s", gh_num, desired)
    elif current:
        result = _run(
            [
                "gh",
                "issue",
                "edit",
                str(gh_num),
                "--repo",
                repo,
                "--remove-assignee",
                current,
            ],
            check=False,
        )
        if result.returncode != 0:
            log.warning(
                "  ⚠ Failed to remove assignee %r from #%d: %s",
                current,
                gh_num,
                result.stderr.strip(),
            )
            return False
        log.info("  👤 Removed assignee %s from #%d", current, gh_num)
    return True


# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------


def _existing_gh_issue_claimants(
    node: WeaveNode,
    gh_num: int,
    *,
    all_nodes: list[WeaveNode] | None = None,
) -> list[WeaveNode]:
    """Return other nodes that already claim a GH issue number."""
    if all_nodes is None:
        return []
    return [n for n in all_nodes if n.gh_issue == gh_num and n.id != node.id]


def _backfill_gh_issue(
    node: WeaveNode,
    gh_num: int,
    *,
    dry_run: bool = False,
    all_nodes: list[WeaveNode] | None = None,
) -> None:
    """Update node metadata with gh_issue reference (atomic key-set + in-memory).

    Includes dedup guard: if another node already claims this gh_issue number,
    skip the backfill to prevent duplicate mappings.
    """
    if dry_run:
        return

    # Dedup guard: check if another node already has this gh_issue
    if all_nodes is not None:
        existing = _existing_gh_issue_claimants(node, gh_num, all_nodes=all_nodes)
        if existing:
            if node.status == "done" and all(n.status == "done" for n in existing):
                return
            log.warning(
                "  ⚠️  Skipping backfill of gh_issue=%d to %s — already claimed by %s",
                gh_num,
                node.id,
                existing[0].id,
            )
            return

    # The id is interpolated into SQL below; get_weave_nodes admits only
    # validated ids, and nothing else may reach here (wv-e869e3).
    if not NODE_ID_RE.fullmatch(node.id):
        raise ValueError(f"refusing to backfill gh_issue for malformed node id {node.id!r}")

    # Atomic: json_set only touches the gh_issue key, no read-modify-write race
    db = _resolve_db_path()
    _run(
        [
            "sqlite3",
            db,
            f"UPDATE nodes SET metadata = json_set(metadata, '$.gh_issue', {int(gh_num)}) "
            f"WHERE id = '{node.id}';",
        ],
        check=False,
    )
    # Also update in-memory so later nodes see correct cross-references
    node.metadata["gh_issue"] = gh_num


def _was_closed_by_weave(issue_number: int, repo: str) -> bool:
    """Check if a GH issue was closed by Weave (not by a human).

    Looks at the last comment on the issue for the Weave close marker.
    Both ``wv done`` and sync Phase 1 leave a comment starting with
    "Completed. Weave node" when closing an issue.

    Returns True if the last comment contains the marker, False otherwise
    (including on API errors — fail-open means we allow the reopen).
    """
    try:
        output = gh_cli(
            "issue",
            "view",
            str(issue_number),
            "--repo",
            repo,
            "--json",
            "comments",
            "--jq",
            '.comments[-1].body // ""',
            check=False,
        )
        return _WEAVE_CLOSE_MARKER in output
    except (subprocess.SubprocessError, OSError):
        # Fail-open: if we can't check, allow the reopen
        return False


# ---------------------------------------------------------------------------
# Phase 1: Weave → GitHub
# ---------------------------------------------------------------------------


def select_candidates(
    nodes: list[WeaveNode],
    *,
    mode: Mode = Mode.FULL,
    focus_node_id: str | None = None,
    issues: list[GitHubIssue] | None = None,
) -> list[WeaveNode]:
    """Pick the subset of nodes Phase 1 should walk for ``mode``.

    - ``FULL`` and ``REPAIR`` return every node (current exhaustive behaviour).
    - ``FAST`` returns the impacted set around ``focus_node_id``:
      the focus itself, its parent, children, and direct blockers.
    - ``FAST`` without ``focus_node_id`` degrades to the union of impacted
      sets for every currently ``active`` node, so the session-end hook still
      converges body state for in-flight work without scanning the whole graph.
    - ``FAST`` also adds every ``done`` node whose mapped issue is still OPEN
      in ``issues`` (wv-e9f8f0). The issue list is the durable record of what
      the last sync pushed; without this, a node closed without a GitHub sync
      left its issue open whenever no node was active, because neither branch
      above reached it. The check is an in-memory set lookup, so Phase 1 only
      walks the drifted nodes, never every done node.
    - ``FAST`` also adds every open (not ``done``) node that Phase 1 would
      create an issue for (wv-b61cf6): a node added without ``--gh`` and
      linked to no focus or active node otherwise got its issue only from a
      full sync. :func:`planned_creations` is the same predicate the creation
      limit counts, so fast and full mode agree on which nodes need an issue.
    - Order from the input list is preserved so downstream duplicate detection
      keeps deterministic behaviour.
    """
    if mode is not Mode.FAST:
        return nodes

    nodes_by_id = {n.id: n for n in nodes}
    impacted: set[str] = set()
    if focus_node_id and focus_node_id in nodes_by_id:
        impacted |= compute_impacted_node_ids(focus_node_id)
    else:
        for n in nodes:
            if n.status == "active":
                impacted |= compute_impacted_node_ids(n.id)

    if issues:
        open_issues = {i.number for i in issues if i.state == "OPEN"}
        impacted |= {
            n.id for n in nodes if n.status == "done" and n.gh_issue in open_issues
        }

    unsynced_open = [n for n in nodes if n.status != "done" and n.id not in impacted]
    impacted |= {n.id for n in planned_creations(unsynced_open, issues or [])}

    return [n for n in nodes if n.id in impacted]


def sync_weave_to_github(
    nodes: list[WeaveNode],
    issues: list[GitHubIssue],
    repo: str,
    repo_url: str,
    nodes_by_id: dict[str, WeaveNode],
    stats: SyncStats,
    *,
    dry_run: bool = False,
    mode: Mode = Mode.FULL,
    focus_node_id: str | None = None,
    cache: dict[str, Any] | None = None,
    checkpoint: dict[str, Any] | None = None,
    assume_yes: bool = False,
) -> list[GitHubIssue]:
    """Create/update/close GitHub issues from Weave nodes.

    Dispatches between :func:`_full_traversal` and :func:`_fast_traversal`
    based on ``mode``; both share :func:`_traverse_candidates` for the loop
    body so behaviour stays identical per-node.

    ``cache`` is the structural-digest cache (Phase C). When provided, body
    rendering is skipped for nodes whose digest matches the cached entry.

    Before any write, the issues this pass may create are counted and printed;
    above WV_GH_CREATE_LIMIT (default 25) the pass raises
    :class:`CreationLimitExceeded` unless ``assume_yes`` (wv-cb8268).

    Returns the updated issues list (including newly created).
    """
    candidates = select_candidates(
        nodes, mode=mode, focus_node_id=focus_node_id, issues=issues
    )
    stats.candidates = len(candidates)
    planned = planned_creations(candidates, issues)
    if planned:
        limit = create_limit_from_env()
        log.info("   This pass may create up to %d GitHub issue(s).", len(planned))
        if len(planned) > limit and not assume_yes and not dry_run:
            raise CreationLimitExceeded(planned, limit)
    if mode is Mode.FAST:
        return _fast_traversal(
            nodes,
            candidates,
            issues,
            repo,
            repo_url,
            nodes_by_id,
            stats,
            dry_run=dry_run,
            cache=cache,
        )
    return _full_traversal(
        nodes,
        issues,
        repo,
        repo_url,
        nodes_by_id,
        stats,
        dry_run=dry_run,
        cache=cache,
        checkpoint=checkpoint,
    )


def _full_traversal(
    nodes: list[WeaveNode],
    issues: list[GitHubIssue],
    repo: str,
    repo_url: str,
    nodes_by_id: dict[str, WeaveNode],
    stats: SyncStats,
    *,
    dry_run: bool = False,
    cache: dict[str, Any] | None = None,
    checkpoint: dict[str, Any] | None = None,
) -> list[GitHubIssue]:
    """Walk every node (legacy exhaustive traversal)."""
    return _traverse_candidates(
        nodes,
        nodes,
        issues,
        repo,
        repo_url,
        nodes_by_id,
        stats,
        dry_run=dry_run,
        cache=cache,
        checkpoint=checkpoint,
    )


def _fast_traversal(
    all_nodes: list[WeaveNode],
    candidates: list[WeaveNode],
    issues: list[GitHubIssue],
    repo: str,
    repo_url: str,
    nodes_by_id: dict[str, WeaveNode],
    stats: SyncStats,
    *,
    dry_run: bool = False,
    cache: dict[str, Any] | None = None,
) -> list[GitHubIssue]:
    """Walk only the bounded ``candidates`` list, but use ``all_nodes`` for cross-reference lookups."""
    return _traverse_candidates(
        all_nodes,
        candidates,
        issues,
        repo,
        repo_url,
        nodes_by_id,
        stats,
        dry_run=dry_run,
        cache=cache,
    )


def _build_candidate_dedup_context(
    all_nodes: list[WeaveNode],
) -> tuple[
    dict[int, list[WeaveNode]],
    dict[int, list[WeaveNode]],
    set[int],
]:
    """Build duplicate-detection maps and done-issue guard set from the full node list.

    Returns (duplicate_groups, warn_dupes, done_gh_issues).
    """
    gh_to_nodes: dict[int, list[WeaveNode]] = {}
    for node in all_nodes:
        if node.gh_issue:
            gh_to_nodes.setdefault(node.gh_issue, []).append(node)
    duplicate_groups = {
        gh: dup_nodes for gh, dup_nodes in gh_to_nodes.items() if len(dup_nodes) > 1
    }
    warn_dupes = {
        gh: dup_nodes
        for gh, dup_nodes in duplicate_groups.items()
        if any(node.status != "done" for node in dup_nodes)
    }
    done_gh_issues: set[int] = {
        n.gh_issue for n in all_nodes if n.gh_issue is not None and n.status == "done"
    }
    return duplicate_groups, warn_dupes, done_gh_issues


_WEAVE_ID_MARKER_RE = re.compile(r"\*\*Weave ID(?::\*\*|\*\*:) `(wv-[0-9a-f]+)`")


def _gh_title(text: str) -> str:
    """The title GitHub holds for a node: max 256 chars, full text goes in body."""
    return text if len(text) <= 256 else text[:253] + "..."


def _issue_names_other_node(issue: GitHubIssue, node_id: str) -> bool:
    """True when the issue body carries a Weave ID marker for a different node.

    Such an issue belongs to that node, whatever its title. Nodes that share a
    text each own an issue; treating one's issue as the other's made a full
    sync create one issue per shared-text group per run, so it needed as many
    runs as the largest group to converge, moving HEAD every time (wv-48d204).
    """
    match = _WEAVE_ID_MARKER_RE.search(issue.body)
    return match is not None and match.group(1) != node_id


def _find_gh_match_by_body(node_id: str, issues: list[GitHubIssue]) -> int | None:
    """Search issues for one whose body contains the Weave ID marker for node_id."""
    marker_bold = f"**Weave ID:** `{node_id}`"
    marker_plain = f"**Weave ID**: `{node_id}`"
    for issue in issues:
        if marker_bold in issue.body or marker_plain in issue.body:
            return issue.number
    return None


def _traverse_candidates(  # pylint: disable=too-many-arguments,too-many-locals
    all_nodes: list[WeaveNode],
    candidates: list[WeaveNode],
    issues: list[GitHubIssue],
    repo: str,
    repo_url: str,
    nodes_by_id: dict[str, WeaveNode],
    stats: SyncStats,
    *,
    dry_run: bool = False,
    cache: dict[str, Any] | None = None,
    checkpoint: dict[str, Any] | None = None,
) -> list[GitHubIssue]:
    """Shared Phase 1 loop body. ``candidates`` is the bounded set we walk;
    ``all_nodes`` is the full graph used for duplicate detection, reopen
    guards, and gh_issue dedup cross-references.
    """
    issues_by_num: dict[int, GitHubIssue] = {i.number: i for i in issues}
    issues_by_title: dict[str, GitHubIssue] = {i.title: i for i in issues}

    duplicate_groups, warn_dupes, done_gh_issues = _build_candidate_dedup_context(all_nodes)

    if warn_dupes:
        log.warning("⚠️  Duplicate gh_issue mappings detected (last writer wins):")
        for gh_num, dup_nodes in warn_dupes.items():
            log.warning("   #%d ← %s", gh_num, ", ".join(node.id for node in dup_nodes))
        log.warning(
            '   Fix with: sqlite3 $WV_DB "UPDATE nodes SET metadata'
            " = json_set(metadata, '$.gh_issue', CORRECT_NUM)"
            " WHERE id = 'NODE_ID'\"",
        )
        log.warning("")

    processed_gh: set[int] = set()
    already_processed_ids: set[str] = (
        processed_ids(checkpoint) if checkpoint is not None else set()
    )

    for node in candidates:
        if node.is_test or node.no_sync or node.node_type == "finding":
            stats.skipped += 1
            continue

        if checkpoint is not None and node.id in already_processed_ids:
            stats.skipped += 1
            stats.resumed_from += 1
            continue

        gh_match: int | None = None
        if node.gh_issue and node.gh_issue in issues_by_num:
            gh_match = node.gh_issue
        if gh_match is None:
            gh_match = _find_gh_match_by_body(node.id, issues)

        if gh_match is None:
            _handle_new_issue(
                node,
                nodes_by_id,
                issues,
                issues_by_num,
                issues_by_title,
                repo,
                repo_url,
                stats,
                all_nodes=all_nodes,
                dry_run=dry_run,
            )
        else:
            # Skip duplicate gh_issue mappings — only process first node per GH issue
            if gh_match in processed_gh and gh_match in duplicate_groups:
                log.info(
                    "  ⏭ Skipping %s — GH #%d already processed by another node",
                    node.id,
                    gh_match,
                )
                stats.skipped += 1
                continue
            processed_gh.add(gh_match)
            _handle_existing_issue(
                node,
                gh_match,
                issues_by_num,
                nodes_by_id,
                repo,
                repo_url,
                stats,
                all_nodes=all_nodes,
                done_gh_issues=done_gh_issues,
                dry_run=dry_run,
                cache=cache,
            )
        stats.processed += 1
        if checkpoint is not None:
            mark_processed(checkpoint, node.id)
            # Persist incrementally so a crash mid-loop loses ≤1 node of progress.
            save_checkpoint(checkpoint)

    return issues


def _handle_new_issue(
    node: WeaveNode,
    nodes_by_id: dict[str, WeaveNode],
    issues: list[GitHubIssue],
    issues_by_num: dict[int, GitHubIssue],
    issues_by_title: dict[str, GitHubIssue],
    repo: str,
    repo_url: str,
    stats: SyncStats,
    *,
    all_nodes: list[WeaveNode] | None = None,
    dry_run: bool = False,
) -> None:
    """Handle a Weave node that has no matching GH issue."""
    if node.status not in NODE_STATUSES:
        stats.skipped += 1
        return

    # GitHub titles max 256 chars — truncate with ellipsis, full text goes in body
    gh_title = _gh_title(node.text)

    # Dedup guard: only backfill from title match if the GH issue has
    # the weave-synced label (prevents false matches on coincidental titles)
    # and does not name another node in its body.
    existing = issues_by_title.get(gh_title)
    if existing is not None and _issue_names_other_node(existing, node.id):
        existing = None
    if existing is not None:
        if "weave-synced" in existing.labels:
            claimants = _existing_gh_issue_claimants(
                node, existing.number, all_nodes=all_nodes
            )
            if node.status == "done" and claimants and all(
                n.status == "done" for n in claimants
            ):
                stats.skipped += 1
                return
            log.info(
                "  ⏭ Skipping %s — GH #%d already has same title (weave-synced)",
                node.id,
                existing.number,
            )
            _backfill_gh_issue(
                node, existing.number, dry_run=dry_run, all_nodes=all_nodes
            )
            stats.already_synced += 1
            if node.status == "done" and existing.state == "OPEN":
                close_comment = build_close_comment(node, repo_url)
                if dry_run:
                    log.info("  [dry-run] Would close #%d", existing.number)
                else:
                    gh_cli(
                        "issue",
                        "close",
                        str(existing.number),
                        "--repo",
                        repo,
                        "--comment",
                        close_comment,
                        check=False,
                    )
                    existing.state = "CLOSED"
                    log.info(
                        "     🔒 Closed existing title-matched issue #%d (node already done)",
                        existing.number,
                    )
                stats.closed_gh += 1
            return
        log.info(
            "  ℹ️  %s matches GH #%d by title but issue lacks weave-synced label — creating new",
            node.id,
            existing.number,
        )

    # Create new GH issue -- unless the creation policy rules it out (wv-cb8268).
    # Checked here, after the title-match backfill above, so a done or memory
    # node still adopts an existing weave-synced issue; it only never gets a
    # new one.
    skip_reason = creation_skip_reason(node)
    if skip_reason:
        log.debug("  ⏭ No issue for %s (%s)", node.id, skip_reason)
        stats.skipped += 1
        return
    edges = get_edges_for_node(node.id)
    weave_body = render_issue_body(node, nodes_by_id, edges)
    labels = get_labels_for_node(node)

    if dry_run:
        log.info("  [dry-run] Would create GH issue: %s — %s", node.id, node.text)
        stats.created_gh += 1
        return

    log.info("  ➕ Creating GH issue: %s — %s", node.id, gh_title)

    label_args: list[str] = []
    for lb in labels:
        label_args.extend(["--label", lb])

    try:
        result = gh_cli(
            "issue",
            "create",
            "--repo",
            repo,
            "--title",
            gh_title,
            "--body",
            weave_body,
            *label_args,
        )
        # Extract issue number from URL
        num_match = re.search(r"/(\d+)$", result)
        if num_match:
            new_num = int(num_match.group(1))
            log.info("     ✓ Created: #%d", new_num)

            # Add to tracking
            new_issue = GitHubIssue(new_num, gh_title, "OPEN", weave_body, labels)
            issues.append(new_issue)
            issues_by_num[new_num] = new_issue
            issues_by_title[gh_title] = new_issue

            # Backfill metadata
            _backfill_gh_issue(node, new_num, all_nodes=all_nodes)
            stats.created_gh += 1

            desired_assignee = _desired_assignee_for_node(node)
            if desired_assignee:
                _sync_assignee(new_num, desired_assignee, [], repo)

            # If node already done, immediately close
            if node.status == "done":
                close_comment = build_close_comment(node, repo_url)
                gh_cli(
                    "issue",
                    "close",
                    str(new_num),
                    "--repo",
                    repo,
                    "--comment",
                    close_comment,
                    check=False,
                )
                # Update in-memory state to prevent stale data in later phases
                new_issue.state = "CLOSED"
                log.info("     🔒 Immediately closed (node already done)")
                stats.closed_gh += 1
        else:
            log.error("     ✗ Failed to parse issue number from: %s", result)
    except subprocess.CalledProcessError as e:
        log.error("     ✗ Failed to create issue: %s", e.stderr)


def _handle_existing_issue(  # pylint: disable=too-many-arguments,too-many-locals
    node: WeaveNode,
    gh_match: int,
    issues_by_num: dict[int, GitHubIssue],
    nodes_by_id: dict[str, WeaveNode],
    repo: str,
    repo_url: str,
    stats: SyncStats,
    *,
    all_nodes: list[WeaveNode] | None = None,
    done_gh_issues: set[int] | None = None,
    dry_run: bool = False,
    cache: dict[str, Any] | None = None,
) -> None:
    """Handle a Weave node that already has a matching GH issue."""
    issue = issues_by_num[gh_match]

    about_to_close = node.status == "done" and issue.state == "OPEN"

    # Update the body if content changed. wv done closes GH issues directly but
    # doesn't refresh the parent epic body, so an OPEN epic's checkboxes and
    # Mermaid graph go stale; a sync catches them up here.
    #
    # A CLOSED issue of a done node is history and is never rewritten (owner
    # decision 2026-11-10, wv-092ea6): after the 2026-11-09 prune a full sync
    # would have rewritten 698 issue bodies, 632 of them closed, only to drop
    # links to pruned relatives whose issues still exist. A node closing in this
    # pass still gets its final body, since its issue is OPEN until the close
    # below, and a node that is not done (a reopen) still updates.
    edges = get_edges_for_node(node.id)

    # Guard: nodes re-imported from GitHub (source=github) can lack child/edge
    # structure locally. In that case, only skip body updates when the current
    # issue body still contains structured Tasks/Dependency Graph sections that
    # would be lost by a minimal re-render. If the body is already minimal (or
    # stale/misaligned), allow updates so Weave ID/context can be repaired.
    _is_reimported = node.metadata.get("source") == "github"
    _has_children = any(
        e.target == node.id and e.edge_type == "implements" for e in edges
    )
    _preserve_structured_body = _reimported_body_has_structured_sections(issue.body)
    if issue.state == "CLOSED" and node.status == "done":
        log.debug("  ⏭ #%d is closed history (%s); body kept", gh_match, node.id)
    elif _is_reimported and not _has_children and _preserve_structured_body:
        log.info(
            "  ⏭ Skipping body update for re-imported node %s"
            " (no children; preserving structured sections)",
            node.id,
        )
    else:
        # Phase C: structural-digest cache. The rendered body is a pure
        # function of (node, parent, blockers, children); if none of those
        # changed since the last sync, skip the (expensive) render — which
        # includes a `wv tree` subprocess for the Mermaid graph.
        digest = compute_structural_digest(node, nodes_by_id, edges)
        if cache is not None and is_cache_hit(
            cache, gh_match, node.id, digest, issue_body=issue.body
        ):
            log.info(
                "  ⏭ Cache hit for #%d (%s) — skipping body render",
                gh_match,
                node.id,
            )
            stats.digest_skipped += 1
        else:
            new_weave_block = render_issue_body(node, nodes_by_id, edges)

            if should_update_body(issue.body, new_weave_block):
                human_content = extract_human_content(issue.body)
                new_body = compose_issue_body(human_content, new_weave_block)

                if dry_run:
                    log.info("  [dry-run] Would update body of #%d", gh_match)
                else:
                    gh_cli(
                        "issue",
                        "edit",
                        str(gh_match),
                        "--repo",
                        repo,
                        "--body",
                        new_body,
                        check=False,
                    )
                    log.info("  📝 Updated body of #%d (%s)", gh_match, node.id)
                stats.updated_gh += 1
            if cache is not None and not dry_run:
                update_cache(
                    cache,
                    gh_match,
                    node.id,
                    digest,
                    body_hash=extract_weave_hash(new_weave_block),
                )

    # Sync labels
    desired_labels = get_labels_for_node(node)
    sync_issue_labels(
        gh_match,
        desired_labels,
        issue.labels,
        repo,
        dry_run=dry_run,
    )

    # Sync assignee: local claims map to the authenticated GH user.
    desired_assignee = _desired_assignee_for_node(node)
    if desired_assignee:
        _sync_assignee(
            gh_match, desired_assignee, issue.assignees, repo, dry_run=dry_run
        )

    # Status sync
    if about_to_close:
        close_comment = build_close_comment(node, repo_url)
        if dry_run:
            log.info("  [dry-run] Would close #%d", gh_match)
        else:
            gh_cli(
                "issue",
                "close",
                str(gh_match),
                "--repo",
                repo,
                "--comment",
                close_comment,
                check=False,
            )
            # Update in-memory state to prevent stale data in later phases
            issue.state = "CLOSED"
            log.info(
                "  🔒 Closing GH #%d (node %s is done)",
                gh_match,
                node.id,
            )
        stats.closed_gh += 1

    elif node.status != "done" and issue.state == "CLOSED":
        # Guard 1: don't reopen if ANY node with this gh_issue is done
        # (prevents phantom/duplicate todo nodes from reopening closed issues)
        if done_gh_issues and gh_match in done_gh_issues:
            log.info(
                "  ⏭ Skipping reopen of #%d — another node with this gh_issue is done"
                " (phantom node %s)",
                gh_match,
                node.id,
            )
            stats.skipped += 1
        # Guard 2: don't reopen if Weave itself closed the issue
        # (prevents phantom reopens when node is active but work was already done)
        elif _was_closed_by_weave(gh_match, repo):
            log.info(
                "  ⏭ Skipping reopen of #%d — closed by Weave"
                " (node %s still active; use `wv done %s` to close it)",
                gh_match,
                node.id,
                node.id,
            )
            stats.skipped += 1
        elif dry_run:
            log.info("  [dry-run] Would reopen #%d", gh_match)
            stats.reopened_gh += 1
        else:
            gh_cli(
                "issue",
                "reopen",
                str(gh_match),
                "--repo",
                repo,
                "--comment",
                f"Reopening — Weave node `{node.id}` is still open.",
                check=False,
            )
            # Update in-memory state so Phase 3 doesn't re-close
            issue.state = "OPEN"
            log.info(
                "  🔓 Reopening GH #%d (node %s is still open)",
                gh_match,
                node.id,
            )
            stats.reopened_gh += 1

    else:
        stats.already_synced += 1

    # Backfill gh_issue if matched by body search
    if node.gh_issue is None:
        _backfill_gh_issue(node, gh_match, dry_run=dry_run, all_nodes=all_nodes)


# ---------------------------------------------------------------------------
# Phase 2: GitHub → Weave
# ---------------------------------------------------------------------------


def sync_github_to_weave(
    nodes: list[WeaveNode],
    issues: list[GitHubIssue],
    _repo: str,
    stats: SyncStats,
    *,
    dry_run: bool = False,
) -> list[WeaveNode]:
    """Create Weave nodes from untracked GitHub issues.

    Args:
        _repo: Repository name (unused but kept for phase API consistency).

    Returns updated nodes list.
    """
    tracked_gh_nums = {n.gh_issue for n in nodes if n.gh_issue is not None}
    node_ids = {n.id for n in nodes}

    for issue in issues:
        # Skip test issues (labeled weave:test)
        if "weave:test" in issue.labels:
            stats.skipped += 1
            continue

        # Skip if already tracked by metadata.gh_issue
        if issue.number in tracked_gh_nums:
            continue

        # Skip if issue body contains a known Weave ID marker
        # Handle both format variants: **Weave ID:** `id` and **Weave ID**: `id`
        if any(
            f"**Weave ID:** `{nid}`" in issue.body
            or f"**Weave ID**: `{nid}`" in issue.body
            for nid in node_ids
        ):
            continue

        # New GH issue not in Weave
        if issue.state == "OPEN":
            # Parse GH labels into metadata
            meta = parse_gh_labels_to_metadata(issue.labels)
            meta["gh_issue"] = issue.number
            meta["source"] = "github"

            # Parse issue template form fields (### Type, ### Priority, etc.)
            form = parse_issue_template_fields(issue.body)
            # Only a node kind becomes metadata.type (wv-f7dfd3); a change
            # type such as bug stays on the issue as its label.
            form_type = str(form.get("type", "")).strip().lower()
            if form_type in NODE_KINDS:
                meta["type"] = form_type
            if "priority" in form:
                # Extract P-number: "P1 (high)" → 1
                # P0-P4 only: wv add refuses any other priority (wv-edfa89).
                p_match = re.match(r"P([0-4])", form["priority"])
                if p_match:
                    meta["priority"] = int(p_match.group(1))

            # Parse description from body (template field or freeform)
            desc = form.get("description") or parse_gh_body_description(issue.body)
            if desc:
                meta["description"] = desc

            # Set claimed_by from first GH assignee
            if issue.assignees:
                meta["claimed_by"] = issue.assignees[0]

            if dry_run:
                log.info(
                    "  [dry-run] Would create Weave node for GH #%d — %s",
                    issue.number,
                    issue.title,
                )
                stats.created_wv += 1
                continue

            log.info(
                "  ➕ Creating Weave node for GH #%d — %s",
                issue.number,
                issue.title,
            )
            try:
                result = wv_cli(
                    "add",
                    issue.title,
                    f"--metadata={json.dumps(meta)}",
                    "--standalone",
                )
                new_id = result.strip().split("\n")[-1].strip()
                if new_id:
                    log.info("     ✓ Created: %s", new_id)
                    nodes.append(WeaveNode(new_id, issue.title, "todo", meta))
                    stats.created_wv += 1
            except subprocess.CalledProcessError as e:
                log.error("     ✗ Failed: %s", e.stderr)
        else:
            # Closed GH issue with no Weave node — skip
            stats.skipped += 1

    return nodes


# ---------------------------------------------------------------------------
# Phase 3: Closed GH issues → mark Weave nodes done
# ---------------------------------------------------------------------------


def sync_closed_to_weave(
    nodes: list[WeaveNode],
    issues: list[GitHubIssue],
    stats: SyncStats,
    *,
    dry_run: bool = False,
) -> None:
    """Close Weave nodes whose corresponding GH issues are closed."""
    issues_by_num = {i.number: i for i in issues}

    for node in nodes:
        if node.gh_issue and node.status != "done":
            issue = issues_by_num.get(node.gh_issue)
            if issue and issue.state == "CLOSED":
                if dry_run:
                    log.info(
                        "  [dry-run] Would close Weave %s (GH #%d is closed)",
                        node.id,
                        node.gh_issue,
                    )
                else:
                    log.info(
                        "  ✓ Closing Weave %s (GH #%d is closed)",
                        node.id,
                        node.gh_issue,
                    )
                    wv_cli(
                        "done",
                        node.id,
                        "--skip-verification",
                        "--acknowledge-overlap",
                        # The issue closed outside this checkout; staged files
                        # here are not this node's unfinished commit (wv-b026bb).
                        "--force",
                        "--learning=closed via GH issue sync (Phase 3)",
                        check=False,
                    )
                stats.closed_wv += 1


# ---------------------------------------------------------------------------
# Targeted parent body refresh (called from wv done)
# ---------------------------------------------------------------------------


def refresh_parent_body(child_id: str, *, dry_run: bool = False) -> bool:
    """Refresh the parent epic's GH issue body after a child status change.

    Finds the parent of child_id, re-renders its body (checkboxes + Mermaid),
    and updates the GH issue if the content hash changed. Returns True if
    the parent was updated.
    """
    from weave_gh.data import (  # pylint: disable=import-outside-toplevel  # noqa: PLC0415
        NodeFetchError,
        get_weave_nodes,
    )

    # Find parent via implements edge
    parent_id = get_parent(child_id)
    if not parent_id:
        return False

    # The body renders the parent and the nodes on its edges (its own parent,
    # blockers, children), so only those are read: every node took 2.6 s of a
    # 7 s refresh on this graph (wv-26fd0b).
    edges = get_edges_for_node(parent_id)
    needed = sorted({parent_id} | {e.source for e in edges} | {e.target for e in edges})
    try:
        nodes = get_weave_nodes(ids=needed)
    except NodeFetchError as e:
        log.warning("  ⚠ Parent refresh skipped: %s", e)
        return False
    nodes_by_id = {n.id: n for n in nodes}

    parent = nodes_by_id.get(parent_id)
    if not parent or not parent.gh_issue:
        return False

    try:
        repo = get_repo()
    except (OSError, subprocess.CalledProcessError):
        return False

    # Fetch just the parent's current GH issue body
    raw = gh_cli(
        "issue",
        "view",
        str(parent.gh_issue),
        "--repo",
        repo,
        "--json",
        "body",
        "-q",
        ".body",
        check=False,
    )
    if not raw:
        return False

    # Re-render and compare (edges were read above)
    new_weave_block = render_issue_body(parent, nodes_by_id, edges)

    if not should_update_body(raw, new_weave_block):
        return False

    human_content = extract_human_content(raw)
    new_body = compose_issue_body(human_content, new_weave_block)

    if dry_run:
        log.info("  [dry-run] Would refresh parent epic #%d", parent.gh_issue)
        return True

    gh_cli(
        "issue",
        "edit",
        str(parent.gh_issue),
        "--repo",
        repo,
        "--body",
        new_body,
        check=False,
    )
    log.info("  📝 Refreshed parent epic #%d (%s)", parent.gh_issue, parent_id)
    return True
