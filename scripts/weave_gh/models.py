"""Data models for Weave ↔ GitHub sync."""

from __future__ import annotations

import re
from dataclasses import dataclass, field
from enum import Enum
from typing import Any

# The node kinds a command may write: contracts/node-kinds-v1.json
# command_writable (ontology S1, wv-f7dfd3); tests/test-node-kind.sh pins it.
# A GitHub type label or form value outside it (bug, audit ...) names a change
# type, not a kind, and wv refuses it as metadata.type.
NODE_KINDS = frozenset(
    {"epic", "feature", "task", "finding", "decision", "plan", "memory", "session_history"}
)


class Mode(str, Enum):
    """Sync execution mode.

    - ``FAST``: scoped reconciliation for routine close paths (wv ship,
      session-end hooks). Phase A treats this as an alias of ``FULL``; the
      semantic split lands in Phase B.
    - ``FULL``: exhaustive Phase 1 reconciliation across the whole graph
      (current default, release-safe).
    - ``REPAIR``: operator-facing recovery surface. Phase A aliases ``FULL``;
      Phase D adds resume checkpoints.
    """

    FAST = "fast"
    FULL = "full"
    REPAIR = "repair"

    @classmethod
    def parse(cls, value: str | None) -> "Mode":
        """Return the Mode for ``value``, defaulting to FULL."""
        if value is None:
            return cls.FULL
        try:
            return cls(value)
        except ValueError as exc:
            valid = ", ".join(m.value for m in cls)
            raise ValueError(
                f"invalid sync mode {value!r}; expected one of: {valid}"
            ) from exc


# Node statuses the CLI accepts. Keep equal to VALID_STATUSES in
# scripts/lib/wv-validate.sh; tests/test_weave_gh_models.py checks the two.
NODE_STATUSES = ("todo", "active", "done", "blocked", "blocked-external")

# Node id shape the CLI generates and validate_id accepts. Ids are interpolated
# into SQL by _backfill_gh_issue, so nothing else may reach it (wv-e869e3).
NODE_ID_RE = re.compile(r"wv-[a-f0-9]{4,6}")

_GH_ISSUE_STR_RE = re.compile(r"[1-9][0-9]*")


def parse_gh_issue(value: Any) -> int | None:
    """Return a ``metadata.gh_issue`` value as an issue number.

    None is no mapping. A positive int, or its canonical decimal string, is an
    issue number. Anything else raises ValueError: ``int(True)`` is issue #1,
    so coercing would update or close the wrong issue (wv-e869e3).
    """
    if value is None:
        return None
    if isinstance(value, bool):
        raise ValueError(f"gh_issue is {value!r}, expected a positive int")
    if isinstance(value, int):
        if value < 1:
            raise ValueError(f"gh_issue is {value}, expected a positive int")
        return value
    if isinstance(value, str) and _GH_ISSUE_STR_RE.fullmatch(value):
        return int(value)
    raise ValueError(f"gh_issue is {value!r}, expected a positive int")


_PRIORITY_STR_RE = re.compile(r"P[0-4]")


def parse_priority(value: Any) -> int:
    """Return a ``metadata.priority`` value as an integer 0-4.

    None (absent) is the default 2. An int 0-4 is itself and "P0".."P4" is its
    integer, the two forms wv add and wv update accept. Anything else raises
    ValueError: a silent 2 hid malformed priorities from sync (wv-edfa89).
    """
    if value is None:
        return 2
    if isinstance(value, int) and not isinstance(value, bool) and 0 <= value <= 4:
        return value
    if isinstance(value, str) and _PRIORITY_STR_RE.fullmatch(value):
        return int(value[1])
    raise ValueError(f"priority is {value!r}, expected an int 0-4 or P0-P4")


@dataclass
class WeaveNode:
    """A node in the Weave graph."""

    id: str
    text: str
    status: str
    metadata: dict[str, Any] = field(default_factory=dict)
    alias: str | None = None

    @property
    def gh_issue(self) -> int | None:
        """Linked GitHub issue number, or None; ValueError if malformed."""
        return parse_gh_issue(self.metadata.get("gh_issue"))

    @property
    def priority(self) -> int:
        """Node priority (0-4, default 2); ValueError if malformed."""
        return parse_priority(self.metadata.get("priority"))

    @property
    def node_type(self) -> str:
        """Node type: the node kind (node_kind, then its type mirror), else the text."""
        explicit = self.metadata.get("node_kind") or self.metadata.get("type")
        if explicit:
            return str(explicit)
        if self.text.startswith("Epic:"):
            return "epic"
        if self.text.startswith("Feature:"):
            return "feature"
        return "task"

    @property
    def description(self) -> str:
        """Node description from metadata."""
        return str(self.metadata.get("description", ""))

    @property
    def no_sync(self) -> bool:
        """Whether this node is excluded from GH sync."""
        value: object = self.metadata.get("no_sync", False)
        return value is True

    @property
    def claimed_by(self) -> str | None:
        """Agent/user that claimed this node (WV_AGENT_ID or GH login)."""
        v = self.metadata.get("claimed_by")
        return str(v) if v is not None else None

    @property
    def is_test(self) -> bool:
        """Whether this is a test artifact node."""
        return self.node_type == "test"

    def learning_parts(self) -> dict[str, str]:
        """Extract decision/pattern/pitfall/learning from metadata."""
        parts: dict[str, str] = {}
        for key in ("decision", "pattern", "pitfall", "learning"):
            val = self.metadata.get(key)
            if val:
                parts[key] = str(val)
        return parts


@dataclass
class GitHubIssue:
    """A GitHub issue with its metadata."""

    number: int
    title: str
    state: str  # "OPEN" or "CLOSED"
    body: str = ""
    labels: list[str] = field(default_factory=list)
    assignees: list[str] = field(default_factory=list)  # GH login names


@dataclass
class Edge:
    """A directed edge between two Weave nodes."""

    source: str
    target: str
    edge_type: str
    weight: float = 1.0


@dataclass
class SyncStats:  # pylint: disable=too-many-instance-attributes
    """Counters for sync operations."""

    created_gh: int = 0
    closed_gh: int = 0
    reopened_gh: int = 0
    updated_gh: int = 0
    created_wv: int = 0
    closed_wv: int = 0
    already_synced: int = 0
    skipped: int = 0
    # Phase C: count of nodes whose body render was skipped due to a
    # structural-digest cache hit (the rendered body would be identical).
    digest_skipped: int = 0
    # Phase D: count of nodes skipped on resume because a prior repair-mode
    # run already processed them (checkpoint hit).
    resumed_from: int = 0

    # Phase A progress counters — populated by the sync entrypoint so users
    # can see scope and progress even when no writes happen.
    mode: Mode = Mode.FULL
    total_nodes: int = 0
    candidates: int = 0
    processed: int = 0
    current_phase: str = ""

    def progress(self) -> str:
        """Return a compact progress line: mode, scope, processed counts."""
        return (
            f"mode={self.mode.value} "
            f"total={self.total_nodes} "
            f"candidates={self.candidates} "
            f"processed={self.processed} "
            f"updated={self.updated_gh} "
            f"skipped={self.skipped} "
            f"digest_hits={self.digest_skipped}"
            + (f" resumed_from={self.resumed_from}" if self.resumed_from else "")
            + (f" phase={self.current_phase}" if self.current_phase else "")
        )

    def summary(self) -> str:
        """Return a compact summary of all sync operations."""
        parts = []
        if self.created_gh:
            parts.append(f"GH created: {self.created_gh}")
        if self.closed_gh:
            parts.append(f"GH closed: {self.closed_gh}")
        if self.reopened_gh:
            parts.append(f"GH reopened: {self.reopened_gh}")
        if self.updated_gh:
            parts.append(f"GH updated: {self.updated_gh}")
        if self.created_wv:
            parts.append(f"Weave created: {self.created_wv}")
        if self.closed_wv:
            parts.append(f"Weave closed: {self.closed_wv}")
        if self.already_synced:
            parts.append(f"already synced: {self.already_synced}")
        if self.digest_skipped:
            parts.append(f"digest cache hits: {self.digest_skipped}")
        if self.resumed_from:
            parts.append(f"resumed from checkpoint: {self.resumed_from}")
        if self.skipped:
            parts.append(f"skipped: {self.skipped}")
        body = " | ".join(parts) if parts else "no changes"
        return f"[{self.mode.value}] {body}"
