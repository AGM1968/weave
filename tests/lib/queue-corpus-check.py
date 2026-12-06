#!/usr/bin/env python3
"""Validate the frozen classification corpus for the read-only work-order queue (wv-5099c3).

The corpus under tests/fixtures/queue-corpus/ holds graph snapshots with expected
labels on three separate axes (disposition, work class, leverage), as defined in
the work-order proposal (node wv-c918c4). The labels are owner-reviewed product
decisions: nothing here derives them, and the queue implementation must never be
used to regenerate them. This checker only proves the corpus is complete and
well-formed:

  MISSING LABEL   every open node in a snapshot carries all three axes, and no
                  label names a node the snapshot lacks or one already done.
  VOCABULARY      axis values and reason codes come from the proposal; codes the
                  corpus adds are owner-ruled; a newly proposed code is listed apart
                  as an extension until it has a ruling.
  GRAPH SHAPE     node ids, statuses, kinds and edge types are valid against the
                  contracts (contracts/node-kinds-v1.json, edge-types-v1.json) and
                  the CLI's status list, and every edge names snapshot nodes.
  GRAPH MEANING   a supersedes edge runs old -> new: the contract's
                  target_newer_or_declared invariant must hold (created_at order,
                  or the source's superseded_by naming the target), so a fixture
                  that declares no order, or the reverse one, is refused. A
                  deferral is what wv_deferral_metadata_predicate reads (deferred,
                  blocked_until in the future, blocked_on): a node labelled
                  active_deferral must carry one, and deferral_kind alone is
                  refused. An open finding or memory, which wv ready never
                  lists, is labelled deferred with kind_not_ready_work, and that
                  reason sits on no other kind (Q9 ruling; wv-d92d61).
  AUTHORITY       a label's code agrees with the authority it names, both ways
                  (owner rulings 2026-11-26, wv-acfa1e): claimed_by_self when
                  the claim is the observing session; claimed_by_own_earlier_session
                  only when it is the actor's coarse or legacy id, the two forms
                  wv work --continue adopts (_work_claim_held_by_other);
                  invalid_metadata_shape exactly when metadata breaks
                  contracts/node-field-registry-v1.json, or a declared hint breaks
                  its shape in contracts/work-order-policy.json; missing_semantic_edge
                  exactly when superseded_by names a snapshot node with no
                  supersedes edge to it; suspicious_criteria_cardinality exactly
                  when a node has more than CRITERIA_THRESHOLD criteria;
                  superseded_open exactly when the node is a supersedes source;
                  overlap_candidate exactly when the node is in a provider's
                  overlap pair that no relates_to, supersedes, implements or
                  blocks edge joins (S1c, wv-202a30); competing_open_plans
                  exactly when an open plan or decision implements an open epic
                  whose open plans form two or more groups no blocks or
                  supersedes edge joins (wv-0829fa: membership is the node's own
                  implements edge).
  COVERAGE       every required shape appears in at least one fixture.
  NEUTRAL TEXT    no repository-sensitive text: no paths, URLs, hosts, addresses,
                  or node ids from outside the snapshot (provenance may cite ids).
  REVIEW          with --require-reviewed, a fixture still in state 'proposed'
                  fails; the queue's acceptance tests run in that mode.

Usage: queue-corpus-check.py [--require-reviewed] [--root DIR] [CORPUS_DIR]
Exit 0 when clean, 1 on any finding. Standard library only.
"""
import json
import re
import sys
from dataclasses import dataclass, field
from datetime import date
from pathlib import Path
from typing import Any, Dict, Iterator, List, Set, Tuple

SCHEMA = "weave.queue-corpus.v1"

DISPOSITIONS = {"runnable", "coordinate", "blocked", "reconcile", "container", "deferred"}
WORK_CLASSES = {"decision", "implementation", "verification", "evidence", "publication",
                "closure", "campaign", "unknown"}
LEVERAGE = {"leaf", "unblocker", "root", "container", "orphan"}

# Reason codes the proposal defines (Structural Diagnostics table, the coordinate
# distinctions, and the JSON example).
PROPOSAL_CODES = {
    "missing_done_criteria", "invalid_metadata_shape", "container_has_open_children",
    "formal_blocker", "active_deferral", "claimed_by_other", "text_says_blocked_without_edge",
    "suspicious_criteria_cardinality", "high_risk_orphan", "all_children_done_parent_open",
    "unmapped_test_cost", "missing_semantic_edge", "claimed_by_live_other",
    "claimed_by_other_liveness_unknown", "source_overlap_with_active_work", "directly_unblocks",
}
# Codes added by owner ruling on 2026-11-26, after a judge panel over graph-history
# evidence (wv-5099c3); the proposal's diagnostics table records each one.
RULED_CODES = {
    "claimed_by_self", "claimed_by_own_earlier_session", "path_to_priority_root",
    "source_in_evidence_closure", "reserved_slot", "competing_open_plans",
    "overlap_candidate", "implementation_commits_exist",
    # Q9 re-run, owner ruling 2026-11-26 (wv-d92d61): wv ready excludes these kinds.
    "kind_not_ready_work",
    # S1c, owner ruling 2026-11-27 after a judge panel (wv-202a30): an open source of a
    # supersedes edge is a caveat; the disposition follows the other rules.
    "superseded_open",
    # S3b, owner ruling 2026-11-28 (wv-df53b7): the declared-blocker codes the contract
    # names under declared_hints (the approval and environment blocks).
    "approval_required", "environment_unavailable", "environment_unknown",
}
# Kinds wv ready never lists (wv_ready_pred_kind, scripts/lib/wv-ready-facts.sh).
NOT_READY_KINDS = {"finding", "memory"}
# Codes a fixture proposes before a ruling. The checker accepts them but lists them,
# so a fixture using one cannot pass unnoticed; empty until a new code is proposed.
EXTENSION_CODES: Set[str] = set()

REQUIRED_SHAPES = [
    "active-local-claims", "remote-or-unknown-claims", "p0-epic-unrelated-leaf",
    "high-risk-orphan-zero-impact", "task-without-criteria", "container-with-open-children",
    "blocked-text-without-edge", "large-criteria-cardinality", "implemented-children-open-parent",
    "source-edit-then-recapture", "reserved-slot-nodes", "unknown-vs-zero-suite-cost",
    # 2026-11-26 drift cases (owner)
    "open-plans-ordering-one-epic", "overlapping-measurement-nodes",
    "deferred-with-landed-implementation", "epic-hidden-by-stale-claim",
    "overlap-pass-linked-clusters",
    # 2026-11-26 S1b premise checks (wv-acfa1e)
    "invalid-metadata-shape", "owner-field-without-edge", "criteria-cardinality-threshold",
    # 2026-11-27 S1c (wv-202a30)
    "superseded-open", "overlap-joined-pairs", "ordered-plans-one-epic",
    # 2026-11-28 S3b (wv-df53b7)
    "declared-approval", "declared-environment",
    # 2026-11-28 plan membership (wv-0829fa)
    "epic-blocks-another-epics-plan",
]

# Edge types that already join an overlap pair, so the pair raises no candidate
# (S1c criterion; wv-202a30).
OVERLAP_JOINING_EDGES = {"relates_to", "supersedes", "implements", "blocks"}

# Fixed criteria-count threshold, owner ruling 2026-11-26 (wv-acfa1e; proposal open
# decision 3): more than this many criteria is suspicious. The queue's own copy of
# this policy value must agree, which its corpus run proves.
CRITERIA_THRESHOLD = 50

ID_RE = re.compile(r"^wv-[a-f0-9]{4,6}$")
ANY_ID_RE = re.compile(r"\bwv-[a-f0-9]{4,6}\b")
SENSITIVE = [
    ("filesystem path", re.compile(r"(?:^|[\s'\"(=])(?:/home/|/Users/|/root/|/tmp/|/var/|~/|[A-Za-z]:\\)")),
    ("URL", re.compile(r"\b(?:https?|ssh|file)://|\bgit@")),
    ("email address", re.compile(r"\b[\w.+-]+@[\w-]+\.[\w.-]+\b")),
    ("host:path", re.compile(r"\b[\w.-]+:/[\w~]")),
    ("IP address", re.compile(r"\b\d{1,3}(?:\.\d{1,3}){3}\b")),
]


Json = Any
Vocab = Tuple[Set[str], Set[str], Set[str]]


@dataclass
class Run:
    """Findings and corpus-wide tallies accumulated across fixtures."""

    kinds: Set[str]
    edge_types: Set[str]
    statuses: Set[str]
    require_reviewed: bool
    errors: List[str] = field(default_factory=list)
    used_ext: Set[str] = field(default_factory=set)
    shapes_seen: Set[str] = field(default_factory=set)
    labels: int = 0
    proposed: int = 0
    registry: Dict[str, Json] = field(default_factory=dict)
    policy: Dict[str, Json] = field(default_factory=dict)


def read_vocab(root: Path) -> Vocab:
    """Node kinds and edge types from the contracts, statuses from the CLI's list."""
    kinds = set(json.loads((root / "contracts/node-kinds-v1.json").read_text())["kinds"])
    edges = set(json.loads((root / "contracts/edge-types-v1.json").read_text())["types"])
    m = re.search(r'^VALID_STATUSES="([^"]+)"', (root / "scripts/lib/wv-validate.sh").read_text(), re.M)
    if not m:
        raise SystemExit("queue-corpus-check: VALID_STATUSES not found in scripts/lib/wv-validate.sh")
    return kinds, edges, set(m.group(1).split())


def strings(value: Json) -> Iterator[str]:
    """Every string in a JSON value, keys included, depth first."""
    if isinstance(value, str):
        yield value
    elif isinstance(value, dict):
        for k, v in value.items():
            yield str(k)
            yield from strings(v)
    elif isinstance(value, list):
        for v in value:
            yield from strings(v)


def check_text(run: Run, where: str, value: Json, local_ids: Set[str], allow_foreign_ids: bool) -> None:
    """Refuse repository-sensitive text and, outside provenance, foreign node ids."""
    for s in strings(value):
        for label, rx in SENSITIVE:
            if rx.search(s):
                run.errors.append(f"{where}: repository-sensitive text ({label}): {s[:80]!r}")
        if allow_foreign_ids:
            continue
        for found in ANY_ID_RE.findall(s):
            if found not in local_ids:
                run.errors.append(f"{where}: node id {found} is not in this snapshot")


def check_label(run: Run, where: str, label: Dict[str, Json]) -> None:
    """Refuse a missing axis, a value outside the vocabulary, or an unknown code."""
    for axis, vocab in (("disposition", DISPOSITIONS), ("work_class", WORK_CLASSES), ("leverage", LEVERAGE)):
        if axis not in label:
            run.errors.append(f"{where}: missing label {axis}")
        elif label[axis] not in vocab:
            run.errors.append(f"{where}: {axis} '{label[axis]}' is not in the proposal vocabulary")
    for key in ("reasons", "caveats"):
        for code in label.get(key, []):
            if code in EXTENSION_CODES:
                run.used_ext.add(code)
            elif code not in PROPOSAL_CODES | RULED_CODES:
                run.errors.append(f"{where}: unknown {key[:-1]} code '{code}'")


def check_nodes(run: Run, name: str, nodes: List[Dict[str, Json]]) -> Tuple[Set[str], Set[str]]:
    """Validate node shape against the contracts; return (all ids, open ids)."""
    ids = [n.get("id") for n in nodes]
    local = {i for i in ids if isinstance(i, str)}
    if len(local) != len(ids):
        run.errors.append(f"{name}: duplicate or missing node id")
    open_ids: Set[str] = set()
    for n in nodes:
        nid = n.get("id", "?")
        if not isinstance(nid, str) or not ID_RE.match(nid):
            run.errors.append(f"{name}: invalid node id {nid!r}")
        if n.get("status") not in run.statuses:
            run.errors.append(f"{name}: {nid} status {n.get('status')!r} is not a CLI status")
        meta = n.get("metadata")
        if not isinstance(meta, dict):
            run.errors.append(f"{name}: {nid} metadata is not an object")
        elif meta.get("node_kind") not in run.kinds:
            run.errors.append(f"{name}: {nid} node_kind {meta.get('node_kind')!r} is not a contract kind")
        if n.get("status") != "done":
            open_ids.add(str(nid))
    return local, open_ids


def check_edges(run: Run, name: str, edges: List[Dict[str, Json]], local: Set[str]) -> None:
    """Refuse edge types outside the contract and endpoints outside the snapshot."""
    for e in edges:
        if e.get("type") not in run.edge_types:
            run.errors.append(f"{name}: edge type {e.get('type')!r} is not a contract type")
        for end in ("source", "target"):
            if e.get(end) not in local:
                run.errors.append(f"{name}: edge {end} {e.get(end)!r} is not a snapshot node")


def supersedes_order_holds(source: Dict[str, Json], target: Dict[str, Json]) -> bool:
    """The contract's target_newer_or_declared invariant for one supersedes edge."""
    s_at, t_at = source.get("created_at"), target.get("created_at")
    if isinstance(s_at, str) and isinstance(t_at, str) and t_at >= s_at:
        return True
    meta = source.get("metadata")
    return isinstance(meta, dict) and meta.get("superseded_by") == target.get("id")


def deferral_active(meta: Dict[str, Json], today: str) -> bool:
    """Mirror of wv_deferral_metadata_predicate (scripts/lib/wv-db.sh): the only keys
    that make wv ready treat a node as deferred."""
    if meta.get("deferred") in (True, 1, "true"):
        return True
    until = meta.get("blocked_until")
    if isinstance(until, str) and until[:10] > today:
        return True
    return meta.get("blocked_on") not in (None, "")


def check_meaning(run: Run, name: str, fx: Dict[str, Json], today: str) -> None:
    """Refuse a supersedes edge against the contract's direction and a deferral
    the authority would not read."""
    nodes = {n.get("id"): n for n in fx["graph"].get("nodes", []) if isinstance(n, dict)}
    for e in fx["graph"].get("edges", []):
        src, dst = nodes.get(e.get("source")), nodes.get(e.get("target"))
        if e.get("type") != "supersedes" or src is None or dst is None:
            continue
        if not supersedes_order_holds(src, dst):
            reverse = supersedes_order_holds(dst, src)
            run.errors.append(
                f"{name}: supersedes {e['source']} -> {e['target']} "
                + ("runs new -> old; the contract reads old -> new"
                   if reverse else "declares no order (created_at, or the source's superseded_by)"))
    for nid, node in nodes.items():
        meta = node.get("metadata")
        if not isinstance(meta, dict):
            continue
        active = deferral_active(meta, today)
        if "deferral_kind" in meta and not active:
            run.errors.append(f"{name}: {nid} marks deferral only by deferral_kind, which wv ready "
                              "ignores; set deferred, blocked_until or blocked_on")
        label = fx["expected"].get(nid, {})
        reasons = label.get("reasons", [])
        if "active_deferral" in reasons and not active:
            run.errors.append(f"{name}: {nid} is labelled active_deferral but carries no deferral "
                              "wv ready reads (deferred, blocked_until, blocked_on)")
        if nid not in fx["expected"]:
            continue
        not_ready = meta.get("node_kind") in NOT_READY_KINDS
        if not_ready and (label.get("disposition") != "deferred" or "kind_not_ready_work" not in reasons):
            run.errors.append(f"{name}: {nid} is kind {meta.get('node_kind')}, which wv ready never lists; "
                              "label it deferred with reason kind_not_ready_work")
        if "kind_not_ready_work" in reasons and not not_ready:
            run.errors.append(f"{name}: {nid} carries kind_not_ready_work but is kind "
                              f"{meta.get('node_kind')!r}, which wv ready lists")


def registry_violation(meta: Dict[str, Json], registry: Dict[str, Json]) -> bool:
    """True when a metadata key the node field registry types breaks its type or enum."""
    names = {"string": str, "null": type(None)}
    for key, spec in registry.items():
        if key not in meta:
            continue
        value, rule = meta[key], spec.get("value", {})
        if "enum" in rule and value not in rule["enum"]:
            return True
        types = rule.get("type")
        if types is not None:
            allowed = tuple(names[t] for t in ([types] if isinstance(types, str) else types) if t in names)
            if allowed and not isinstance(value, allowed):
                return True
    return False


def hint_violation(meta: Dict[str, Json], policy: Dict[str, Json]) -> bool:
    """True when a declared scheduling hint breaks its shape in the work-order
    policy contract (declared_hints, wv-58e7e6). An independent reading of the
    contract: the facts judge it in jq (wv_declared_hint_errors), this in Python."""
    for key, spec in policy["declared_hints"]["fields"].items():
        value = meta.get(key)
        if value is None:
            continue
        shape = spec["shape"]
        if shape == "enum":
            allowed = spec.get("values") or policy[spec["values_from"]]
            if not (isinstance(value, str) and value in allowed):
                return True
        elif shape == "name":
            if not (isinstance(value, str) and re.search(spec["pattern"], value)):
                return True
        elif shape == "requirements":
            if not (isinstance(value, list) and len(value) >= spec["min_items"]):
                return True
            if spec["unique_items"] and len(set(map(json.dumps, value))) != len(value):
                return True
            for item in value:
                kind, sep, ref = item.partition(spec["separator"]) if isinstance(item, str) else ("", "", "")
                if not (sep and kind in spec["kinds"] and re.search(spec["ref_pattern"], ref)):
                    return True
        else:
            return True
    return False


def approval_unheld(meta: Dict[str, Json], fx: Dict[str, Json], policy: Dict[str, Json]) -> bool:
    """True when the node declares a valid approval that the observing actor does
    not hold: holding is exact id membership in the repository's approvers
    (declared_hints.approval.blocks, wv-df53b7); no approvers names no holder."""
    role = meta.get("approval")
    if role is None or hint_violation(meta, policy):
        return False
    actor = fx["observations"].get("actor", {}).get("id")
    holders = (fx.get("repository") or {}).get("approvers", {}).get(role, [])
    return bool(actor not in holders)


def environment_states(meta: Dict[str, Json], fx: Dict[str, Json], policy: Dict[str, Json]) -> Set[str]:
    """The states of the node's declared environment requirements, as the
    provider observation reports each: available or absent, else unknown."""
    reqs = meta.get("environment")
    if reqs is None or hint_violation(meta, policy):
        return set()
    observed = (fx["observations"].get("environment") or {}).get("requirements", {})
    return {str(observed.get(item, "unknown")) for item in reqs}


def overlap_unjoined(fx: Dict[str, Json]) -> Set[str]:
    """Nodes in a provider-reported overlap pair that no joining edge connects."""
    joined = {frozenset((e.get("source"), e.get("target"))) for e in fx["graph"].get("edges", [])
              if e.get("type") in OVERLAP_JOINING_EDGES}
    pairs = (fx["observations"].get("overlap_pairs") or {}).get("pairs", [])
    return {nid for pair in pairs if frozenset(pair) not in joined for nid in pair}


def node_kind(node: Dict[str, Json]) -> Json:
    """The node's kind as the contract reads it: node_kind, then the type mirror."""
    meta = node.get("metadata") or {}
    return meta.get("node_kind", meta.get("type")) if isinstance(meta, dict) else None


def implemented_epics(nodes: Dict[Json, Json], edges: List[Dict[str, Json]]) -> Dict[Json, Set[Json]]:
    """Each open node's open epics, through the node's own implements edge only
    (owner ruling 2026-11-28, wv-0829fa: an epic's blocks edge into a node, or a
    looser relation, makes no member)."""
    open_ids = {nid for nid, n in nodes.items() if n.get("status") != "done"}
    epics_of: Dict[Json, Set[Json]] = {}
    for e in edges:
        src, dst = e.get("source"), e.get("target")
        member = e.get("type") == "implements" and src != dst and {src, dst} <= open_ids
        if member and node_kind(nodes[dst]) == "epic":
            epics_of.setdefault(src, set()).add(dst)
    return epics_of


def plan_groups(plans: Set[Json], edges: List[Dict[str, Json]]) -> int:
    """How many groups the plans form when a blocks or supersedes edge joins two."""
    parent = {p: p for p in plans}

    def root(p: Json) -> Json:
        while parent[p] != p:
            p = parent[p]
        return p
    for e in edges:
        a, b = e.get("source"), e.get("target")
        if e.get("type") in ("blocks", "supersedes") and a in parent and b in parent:
            parent[root(a)] = root(b)
    return len({root(p) for p in plans})


def competing_members(fx: Dict[str, Json]) -> Set[str]:
    """Open plans and decisions that implement an open epic whose open plans form two
    or more groups no blocks or supersedes edge joins."""
    nodes: Dict[Json, Json] = {n.get("id"): n for n in fx["graph"].get("nodes", []) if isinstance(n, dict)}
    edges = fx["graph"].get("edges", [])
    epics_of = implemented_epics(nodes, edges)
    plans_of: Dict[Json, Set[Json]] = {}
    for nid, epics in epics_of.items():
        for epic in epics if node_kind(nodes[nid]) == "plan" else ():
            plans_of.setdefault(epic, set()).add(nid)
    competing = {epic for epic, plans in plans_of.items() if len(plans) >= 2 and plan_groups(plans, edges) >= 2}
    return {nid for nid, epics in epics_of.items()
            if node_kind(nodes[nid]) in ("plan", "decision") and epics & competing}


def check_authority(run: Run, name: str, fx: Dict[str, Json]) -> None:
    """Refuse a code that disagrees with the authority it names, in either direction."""
    actor = fx["observations"].get("actor", {})
    own_session = actor.get("session", actor.get("id"))
    adoptable = {actor.get("id"), actor.get("legacy")} - {None, own_session}
    nodes = {n.get("id"): n for n in fx["graph"].get("nodes", []) if isinstance(n, dict)}
    edged = {(e.get("source"), e.get("target")) for e in fx["graph"].get("edges", [])
             if e.get("type") == "supersedes"}
    unjoined = overlap_unjoined(fx)
    competing = competing_members(fx)
    for nid, label in fx["expected"].items():
        meta = nodes.get(nid, {}).get("metadata")
        if not isinstance(meta, dict):
            continue
        codes = set(label.get("reasons", [])) | set(label.get("caveats", []))
        claim = meta.get("claimed_by")
        succ = meta.get("superseded_by")
        criteria = meta.get("done_criteria")
        facts = {
            "superseded_open": any(e.get("source") == nid and e.get("type") == "supersedes"
                                   for e in fx["graph"].get("edges", [])),
            "overlap_candidate": nid in unjoined,
            "competing_open_plans": nid in competing,
            "claimed_by_self": isinstance(claim, str) and claim == own_session,
            "claimed_by_own_earlier_session": isinstance(claim, str) and claim in adoptable,
            "invalid_metadata_shape": (registry_violation(meta, run.registry)
                                       or hint_violation(meta, run.policy)),
            "missing_semantic_edge": succ in nodes and (nid, succ) not in edged,
            "suspicious_criteria_cardinality": isinstance(criteria, list) and len(criteria) > CRITERIA_THRESHOLD,
            "approval_required": approval_unheld(meta, fx, run.policy),
            "environment_unavailable": "absent" in environment_states(meta, fx, run.policy),
            "environment_unknown": "unknown" in environment_states(meta, fx, run.policy),
        }
        for code, holds in facts.items():
            if holds and code not in codes:
                run.errors.append(f"{name}: {nid} meets {code} by its authority but the label omits it")
            elif code in codes and not holds:
                run.errors.append(f"{name}: {nid} is labelled {code}, which its authority does not support")


def check_labels(run: Run, name: str, fx: Dict[str, Json], open_ids: Set[str]) -> None:
    """Refuse a missing label, a label on a non-open node, and a malformed order."""
    expected = fx["expected"]
    for nid in sorted(open_ids - set(expected)):
        run.errors.append(f"{name}: missing label for open node {nid}")
    for nid in sorted(set(expected) - open_ids):
        run.errors.append(f"{name}: label for {nid}, which is not an open snapshot node")
    for nid, label in expected.items():
        check_label(run, f"{name}: {nid}", label)
    order = fx.get("expected_order")
    if order is None:
        return
    runnable = {nid for nid, lab in expected.items() if lab.get("disposition") == "runnable"}
    if len(order) != len(set(order)) or set(order) != runnable:
        run.errors.append(f"{name}: expected_order must list each runnable node exactly once")


def check_review(run: Run, name: str, review: Dict[str, Json]) -> None:
    """Refuse an unknown review state, and with --require-reviewed a proposed one."""
    state = review.get("state")
    if state not in ("proposed", "owner-reviewed"):
        run.errors.append(f"{name}: review state {state!r} is not proposed|owner-reviewed")
    if run.require_reviewed and state != "owner-reviewed":
        run.errors.append(f"{name}: labels not owner-reviewed (state {state!r})")
    run.proposed += state == "proposed"


def check_neutral(run: Run, name: str, fx: Dict[str, Json], local: Set[str]) -> None:
    """Scan every section for sensitive text; provenance may cite node ids."""
    for section in ("id", "shape", "summary", "observations", "repository", "graph", "expected",
                    "expected_order", "open_questions"):
        if section in fx:
            check_text(run, f"{name} [{section}]", fx[section], local, False)
    check_text(run, f"{name} [provenance]", fx["provenance"], local, True)


def check_fixture(run: Run, path: Path) -> None:
    """Run every check over one fixture file."""
    name = path.name
    try:
        fx = json.loads(path.read_text())
    except (OSError, ValueError) as exc:
        run.errors.append(f"{name}: unreadable: {exc}")
        return
    missing = [k for k in ("id", "shape", "summary", "provenance", "review", "observations", "graph", "expected")
               if k not in fx]
    if fx.get("schema") != SCHEMA:
        run.errors.append(f"{name}: schema is not {SCHEMA}")
    for key in missing:
        run.errors.append(f"{name}: missing field '{key}'")
    if missing:
        return
    run.shapes_seen.add(fx["shape"])
    local, open_ids = check_nodes(run, name, fx["graph"].get("nodes", []))
    check_edges(run, name, fx["graph"].get("edges", []), local)
    check_labels(run, name, fx, open_ids)
    check_meaning(run, name, fx, date.today().isoformat())
    check_authority(run, name, fx)
    check_review(run, name, fx["review"])
    check_neutral(run, name, fx, local)
    run.labels += len(fx["expected"])


def main(argv: List[str]) -> int:
    """Check the corpus and print one finding per line; exit 1 on any finding."""
    require_reviewed = "--require-reviewed" in argv
    args = [a for a in argv if a != "--require-reviewed"]
    root = Path(__file__).resolve().parents[2]
    if "--root" in args:
        i = args.index("--root")
        root = Path(args[i + 1]).resolve()
        del args[i:i + 2]
    corpus = Path(args[0]) if args else root / "tests/fixtures/queue-corpus"
    run = Run(*read_vocab(root), require_reviewed=require_reviewed)
    run.registry = json.loads((root / "contracts/node-field-registry-v1.json").read_text())["fields"]
    run.policy = json.loads((root / "contracts/work-order-policy.json").read_text())
    files = sorted(corpus.glob("*.json"))
    if not files:
        run.errors.append(f"{corpus}: no fixtures (an empty corpus is not a clean one)")
    for path in files:
        check_fixture(run, path)
    for shape in REQUIRED_SHAPES:
        if shape not in run.shapes_seen:
            run.errors.append(f"coverage: no fixture for required shape '{shape}'")
    for e in run.errors:
        print(f"ERROR {e}")
    print(f"queue corpus: {len(files)} fixtures, {run.labels} labels, {run.proposed} proposed, "
          f"{len(files) - run.proposed} owner-reviewed; extension codes in use: "
          f"{', '.join(sorted(run.used_ext)) or 'none'}")
    return 1 if run.errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
