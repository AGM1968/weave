#!/usr/bin/env python3
"""Durable P3 audit state: revocations, holds and resets for reused suite results (wv-d16d45).

One host-local, append-only JSONL log, separate from the hot zone and from the
best-effort test_results ledger, so no ordinary run, row eviction or hot-zone
reset changes it. Every event names a namespace: an opaque repository identity
(minted once into the git common directory, so linked worktrees share it and
two repositories never do), the suite, and the suite's own declaration digest
(wv-gate-suite.py declaration_digest). A revocation therefore outlives later
greens, other suites' edits and the hot zone; it is released only by an
explicit reset, or by the suite's own declaration changing, which is a new
namespace. Returning to a revoked declaration returns to its revocation.

This store fails closed, unlike the operation journal (archive
PROPOSAL-wv-durability.md, "graceful degradation"): it decides whether a green
may be reused, so missing, truncated, torn or unreadable state reads as
unknown, never as an empty store. Events are hash-chained and a head file
records the count and the last hash, so a truncation that leaves only valid
lines is still caught (archive EPIC-stress-testing.md). An attempt with no
outcome is pending (the journal's pending/done pairing), so a restart cannot
forget an unresolved check. A damaged log is replaced only by an explicit
recover, which carries every revocation and hold it can still read forward.

Observation and decision are separate events: attempt and outcome record what
a check saw; revoke and hold are decisions, written only by enforcing callers.
"""
from __future__ import annotations

import argparse
import datetime
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import secrets
import subprocess
import sys
from typing import Any

VERSION = 1
REPO_ID = re.compile(r"^git:[0-9a-f]{40}$")
DECLARATION = re.compile(r"^declaration-v[0-9]+:[0-9a-f]{64}$")
REQUIRED = {
    "attempt": ("key", "attempt"),
    "outcome": ("key", "attempt", "outcome", "reason"),
    "revoke": ("key", "reason", "evidence"),
    "hold": ("key", "reason"),
    "resolve": ("key", "evidence"),
    "reset": ("actor", "reason", "evidence"),
    "recover": ("actor", "reason", "evidence", "damaged_sha256"),
}
OUTCOMES = ("pass", "fail", "inconclusive")
# Who made an observation (wv-7edbcb). A shadow attempt observes and gates
# nothing, so its unresolved attempt is reported apart and never makes a key
# pending for an enforcing reader; an attempt with no mode predates P3c and
# stays pending, the conservative reading. RECORDING is the version of the
# sampler that wrote an attempt or outcome, so a later reader can tell which
# rules produced it.
MODES = ("shadow", "enforcing")
RECORDING = 1
OUTPUT_LIMIT = 64 * 1024
SHA256 = re.compile(r"^[0-9a-f]{64}$")
ID_FILE = "weave-repository-id"
MARKER_FILE = "weave-gate-audit.json"


class AuditError(Exception):
    """State that cannot be established; callers read it as unknown."""


# ── identity ─────────────────────────────────────────────────────────────────
def common_dir(repo: Path) -> Path:
    """The git common directory: one per repository, shared by its linked worktrees."""
    result = subprocess.run(["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
                            cwd=repo, check=False, text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if result.returncode or not result.stdout.strip():
        raise AuditError(f"not a git repository: {repo}")
    return Path(result.stdout.strip())


def marker_identity(repo: Path) -> str | None:
    """The repository id the audit marker bound at first use, or None when there is no marker.

    The marker is written beside the id once this repository has audit state,
    and binds that id: a later id that is missing or different is identity
    loss, never first use (wv-90bc36).
    """
    marker = common_dir(repo) / MARKER_FILE
    if not marker.exists():
        return None
    try:
        bound = json.loads(marker.read_text()).get("repo")
    except (OSError, ValueError, AttributeError) as error:
        raise AuditError(f"unreadable audit marker {marker}: {error}") from error
    if not isinstance(bound, str) or not REPO_ID.match(bound):
        raise AuditError(f"the audit marker {marker} binds no valid repository id")
    return bound


def known_identity(repo: Path) -> str | None:
    """The id of a repository that has audit state; None only for one that never had any.

    A marker with no id file, or with a different one, is identity loss and
    raises: reading it as first use would hide every earlier revocation.
    """
    bound = marker_identity(repo)
    path = common_dir(repo) / ID_FILE
    if not path.exists():
        if bound is not None:
            raise AuditError(f"repository identity lost: {path} is gone but the audit marker binds {bound}; "
                             "run identity --restore")
        return None
    current = repository_identity(repo, mint=False)
    if bound is not None and current != bound:
        raise AuditError(f"repository identity {current} differs from the {bound} the audit marker binds")
    return current


def restore_identity(repo: Path) -> str:
    """Rewrite a lost id file from the marker: the explicit reassociation, keeping the original id."""
    bound = marker_identity(repo)
    path = common_dir(repo) / ID_FILE
    if bound is None:
        raise AuditError("nothing to restore: this repository has no audit marker")
    if path.exists():
        current = repository_identity(repo, mint=False)
        if current == bound:
            return bound
        raise AuditError(f"{path} holds {current}, not the bound {bound}; refusing to overwrite it")
    fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
    with os.fdopen(fd, "w") as handle:
        handle.write(bound + "\n")
    return bound


def repository_identity(repo: Path, *, mint: bool) -> str:
    """The repository's opaque git:<40 hex> id (docs/DURABLE-GRAPH-AUTHORITY.md repository_id).

    Never derived from a path, URL or tree: minted once at random and kept in
    the common directory. mint=False never creates one, so a read cannot
    invent an identity that hides earlier state; mint=True refuses while an
    audit marker binds an id the file no longer holds (wv-90bc36).
    """
    path = common_dir(repo) / ID_FILE
    if not path.exists() and mint:
        bound = marker_identity(repo)
        if bound is not None:
            raise AuditError(f"repository identity lost: the audit marker binds {bound}; run identity --restore")
        try:
            fd = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o644)
            with os.fdopen(fd, "w") as handle:
                handle.write(f"git:{secrets.token_hex(20)}\n")
        except FileExistsError:
            pass  # another process minted it first; read theirs
    try:
        value = path.read_text().strip()
    except OSError as error:
        raise AuditError(f"no repository identity at {path}: {error}") from error
    if not REPO_ID.match(value):
        raise AuditError(f"malformed repository identity in {path}")
    return value


# ── the log ──────────────────────────────────────────────────────────────────
def log_path(override: str | None) -> Path:
    """The store: --log, else WV_GATE_AUDIT_LOG, else the durable-data default."""
    chosen = override or os.environ.get("WV_GATE_AUDIT_LOG")
    return Path(chosen) if chosen else Path.home() / ".local/share/weave/gate_audit.jsonl"


def head_path(log: Path) -> Path:
    """The head file: event count and last hash, written by rename after each append."""
    return log.with_name(log.name + ".head")


def line_hash(raw: bytes) -> str:
    """The chain link of one stored line, newline excluded."""
    return hashlib.sha256(raw).hexdigest()


def event_problem(event: Any) -> str:
    """Why a decoded line is not a valid event, or ""."""
    if not isinstance(event, dict):
        return "not an object"
    version = event.get("v")
    if not isinstance(version, int) or isinstance(version, bool) or version != VERSION:
        return f"unsupported version {version!r}"
    kind = event.get("kind")
    if kind not in REQUIRED:
        return f"unknown kind {kind!r}"
    for name in REQUIRED[kind]:
        if not isinstance(event.get(name), str) or not event[name]:
            return f"{kind} needs a non-empty {name}"
    if kind != "recover":
        if not isinstance(event.get("repo"), str) or not REPO_ID.match(event["repo"]):
            return "invalid repo"
        if not isinstance(event.get("suite"), str) or not event["suite"]:
            return "invalid suite"
        if not isinstance(event.get("declaration"), str) or not DECLARATION.match(event["declaration"]):
            return "invalid declaration"
    if kind == "outcome" and event["outcome"] not in OUTCOMES:
        return f"unknown outcome {event['outcome']!r}"
    return observation_problem(event, kind)


def observation_problem(event: dict[str, Any], kind: str) -> str:
    """Why the P3c fields of an event (mode, recording, detail, output) are invalid, or "" (wv-7edbcb)."""
    if "mode" in event:
        if kind not in ("attempt", "outcome") or event["mode"] not in MODES:
            return f"invalid mode {event['mode']!r} on {kind}"
        recording = event.get("recording")
        if not isinstance(recording, int) or isinstance(recording, bool) or recording < 1:
            return f"a {kind} with a mode needs a recording version"
    if "detail" in event and not isinstance(event["detail"], dict):
        return "detail is not an object"
    if "output_sha256" in event and not (isinstance(event["output_sha256"], str)
                                         and SHA256.match(event["output_sha256"])):
        return "invalid output_sha256"
    return ""


def read_log(log: Path) -> tuple[list[dict[str, Any]], str]:
    """Every event, verified against the chain and the head; raises AuditError when it cannot be trusted.

    The head may lag by events a writer appended before it crashed (they still
    verify by chain); a log shorter than its head, a broken chain, a torn or
    invalid line, or a head without its log is damage.
    """
    head = head_path(log)
    if not log.exists():
        if head.exists():
            raise AuditError(f"{head} exists but its log {log} does not")
        return [], ""
    try:
        raw_lines = log.read_bytes().split(b"\n")
        head_doc = json.loads(head.read_text()) if head.exists() else None
    except (OSError, ValueError) as error:
        raise AuditError(f"cannot read the audit store: {error}") from error
    if raw_lines and raw_lines[-1] == b"":
        raw_lines.pop()
    elif raw_lines:
        raise AuditError("the last line of the audit log is torn (no newline)")
    events: list[dict[str, Any]] = []
    previous = ""
    for number, raw in enumerate(raw_lines, 1):
        try:
            event = json.loads(raw)
        except ValueError as error:
            raise AuditError(f"line {number} is not JSON: {error}") from error
        problem = event_problem(event)
        if problem:
            raise AuditError(f"line {number}: {problem}")
        if event.get("seq") != number or event.get("prev") != previous:
            raise AuditError(f"line {number} breaks the hash chain")
        events.append(event)
        previous = line_hash(raw)
    if events and not isinstance(head_doc, dict):
        raise AuditError("the audit log has events but no head")
    if isinstance(head_doc, dict):
        count, last = head_doc.get("events"), head_doc.get("last")
        if not isinstance(count, int) or isinstance(count, bool) or count > len(events):
            raise AuditError(f"the head records {count!r} events, the log holds {len(events)}: truncated")
        if count and line_hash(raw_lines[count - 1]) != last:
            raise AuditError("the head's last hash does not match the log: rewritten")
    return events, previous


def write_head(log: Path, count: int, last: str) -> None:
    """Rename a new head into place and make the rename durable."""
    head = head_path(log)
    tmp = head.with_name(head.name + ".tmp")
    with open(tmp, "w", encoding="utf-8") as handle:
        handle.write(json.dumps({"v": VERSION, "events": count, "last": last}) + "\n")
        handle.flush()
        os.fsync(handle.fileno())
    tmp.replace(head)
    directory = os.open(head.parent, os.O_RDONLY)
    try:
        os.fsync(directory)
    finally:
        os.close(directory)


class Locked:
    """An flock on <log>.lock: exclusive for appends, shared for reads."""

    def __init__(self, log: Path, exclusive: bool) -> None:
        self.path = log.with_name(log.name + ".lock")
        self.mode = fcntl.LOCK_EX if exclusive else fcntl.LOCK_SH
        self.fd = -1

    def __enter__(self) -> Locked:
        self.path.parent.mkdir(parents=True, exist_ok=True)
        self.fd = os.open(self.path, os.O_RDWR | os.O_CREAT, 0o644)
        fcntl.flock(self.fd, self.mode)
        return self

    def __exit__(self, *_exc: object) -> None:
        os.close(self.fd)


def append(log: Path, event: dict[str, Any]) -> dict[str, Any]:
    """Append one validated event under the lock; raises AuditError and writes nothing on damage."""
    with Locked(log, exclusive=True):
        events, previous = read_log(log)
        stored = {**event, "v": VERSION, "seq": len(events) + 1, "prev": previous,
                  "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")}
        problem = event_problem(stored)
        if problem:
            raise AuditError(f"refusing to record an invalid event: {problem}")
        raw = json.dumps(stored, sort_keys=True).encode()
        fd = os.open(log, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o644)
        try:
            os.write(fd, raw + b"\n")
            os.fsync(fd)
        finally:
            os.close(fd)
        write_head(log, len(events) + 1, line_hash(raw))
        return stored


def mark_repository(repo: Path, log: Path, repo_id: str) -> None:
    """Record that this repository has audit state, and bind its id, so loss of either reads as unknown."""
    marker = common_dir(repo) / MARKER_FILE
    if not marker.exists():
        tmp = marker.with_name(marker.name + ".tmp")
        tmp.write_text(json.dumps({"v": VERSION, "log": str(log.resolve()), "repo": repo_id}) + "\n")
        tmp.replace(marker)


def check_marker(repo: Path, log: Path) -> None:
    """A repository marked as having audit state, whose store is now missing, is unknown."""
    marker = common_dir(repo) / MARKER_FILE
    if not marker.exists():
        return
    try:
        recorded = json.loads(marker.read_text()).get("log")
    except (OSError, ValueError, AttributeError) as error:
        raise AuditError(f"unreadable audit marker {marker}: {error}") from error
    if recorded == str(log.resolve()) and not log.exists():
        raise AuditError(f"this repository recorded audit state in {log}, which is gone")


# ── state ────────────────────────────────────────────────────────────────────
def namespace_state(events: list[dict[str, Any]], repo: str, suite: str, declaration: str) -> dict[str, Any]:
    """Revocations, holds and pending attempts for one namespace, in log order.

    Only reset releases a revocation. resolve releases one key's hold and its
    pending attempts, never a revocation. An outcome closes its attempt; a
    later attempt without an outcome is pending again. A shadow attempt left
    without an outcome (a sampler killed or cancelled, wv-7edbcb) is listed
    under shadow_pending_attempts and never makes its key pending: shadow
    gates nothing, so an enforcing reader does not inherit its interruptions.
    """
    revocations: list[int] = []
    holds: dict[str, int] = {}
    pending: dict[str, set[str]] = {}
    shadow: dict[str, set[str]] = {}
    for event in events:
        if (event.get("repo"), event.get("suite"), event.get("declaration")) != (repo, suite, declaration):
            continue
        kind, key = event["kind"], event.get("key", "")
        if kind == "reset":
            revocations.clear()
            holds.clear()
            pending.clear()
            shadow.clear()
        elif kind == "revoke":
            revocations.append(event["seq"])
        elif kind == "hold":
            holds[key] = event["seq"]
        elif kind == "resolve":
            holds.pop(key, None)
            pending.pop(key, None)
            shadow.pop(key, None)
        elif kind == "attempt":
            (shadow if event.get("mode") == "shadow" else pending).setdefault(key, set()).add(event["attempt"])
        elif kind == "outcome":
            pending.get(key, set()).discard(event["attempt"])
            shadow.get(key, set()).discard(event["attempt"])
    return {"revoked_by": revocations, "held_keys": sorted(holds),
            "pending_keys": sorted(k for k, ids in pending.items() if ids),
            "pending_attempts": {k: sorted(ids) for k, ids in sorted(pending.items()) if ids},
            "shadow_pending_attempts": {k: sorted(ids) for k, ids in sorted(shadow.items()) if ids}}


def status(log: Path, repo: Path, suite: str, declaration: str, key: str | None) -> dict[str, Any]:
    """unknown, revoked, held, pending or clear; never clear when anything is in doubt."""
    try:
        check_marker(repo, log)
        repo_id = known_identity(repo)
        with Locked(log, exclusive=False):
            events, _ = read_log(log)
    except (AuditError, OSError) as error:
        return {"state": "unknown", "reason": str(error)}
    if repo_id is None:
        return {"state": "clear", "reason": "this repository has never recorded audit state", "repo": None}
    found = namespace_state(events, repo_id, suite, declaration)
    if found["revoked_by"]:
        state = "revoked"
    elif key is not None and key in found["held_keys"]:
        state = "held"
    elif key is not None and key in found["pending_keys"]:
        state = "pending"
    else:
        state = "clear"
    return {"state": state, "repo": repo_id, **found}


def carried_events(legible: list[dict[str, Any]], damaged_sha: str) -> list[dict[str, Any]]:
    """Every revocation, hold and unresolved attempt still legible in a damaged log, as new events.

    Namespaces with any of the three are carried, attempts by their original
    ids so a late outcome still closes them; a completed attempt, and state a
    legible reset already released, are not (wv-90bc36).
    """
    spaces = {(e["repo"], e["suite"], e["declaration"]) for e in legible if e["kind"] in ("revoke", "hold", "attempt")}
    out: list[dict[str, Any]] = []
    for repo_id, suite, declaration in sorted(spaces):
        found = namespace_state(legible, repo_id, suite, declaration)
        base = {"repo": repo_id, "suite": suite, "declaration": declaration}
        evidence = f"carried from damaged audit log sha256:{damaged_sha}"
        if found["revoked_by"]:
            out.append({**base, "kind": "revoke", "key": "carried", "reason": "carried forward by recover",
                        "evidence": evidence})
        out.extend({**base, "kind": "hold", "key": key, "reason": "carried forward by recover"}
                   for key in found["held_keys"])
        out.extend({**base, "kind": "attempt", "key": key, "attempt": attempt}
                   for key, attempts in sorted(found["pending_attempts"].items()) for attempt in attempts)
        # Shadow interruptions stay shadow: carried, they must not turn into enforcing pending state.
        out.extend({**base, "kind": "attempt", "key": key, "attempt": attempt, "mode": "shadow",
                    "recording": RECORDING}
                   for key, attempts in sorted(found["shadow_pending_attempts"].items()) for attempt in attempts)
    return out


def chained(events: list[dict[str, Any]]) -> list[bytes]:
    """Stored lines for a fresh log: sequence numbers, the hash chain and timestamps, each validated."""
    lines: list[bytes] = []
    previous = ""
    for seq, event in enumerate(events, 1):
        stored = {**event, "v": VERSION, "seq": seq, "prev": previous,
                  "ts": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%S.%fZ")}
        problem = event_problem(stored)
        if problem:
            raise AuditError(f"refusing to write an invalid recovered event: {problem}")
        raw = json.dumps(stored, sort_keys=True).encode()
        lines.append(raw)
        previous = line_hash(raw)
    return lines


def recover(log: Path, actor: str, reason: str, evidence: str, repo: Path | None = None) -> dict[str, Any]:
    """Replace a damaged log with one complete recovered log, published so no reader sees a partial one.

    Explicit only. Under one exclusive lock: the damaged bytes are kept beside
    the store, the whole replacement (a recover event naming their sha256,
    then every revocation, hold and unresolved attempt still legible) is
    written to a temporary file, the old head is removed, the replacement is
    renamed into place and its head published last. Interrupted at any step,
    a reader sees the damaged log, a log without a head, or the complete
    result: unknown or complete, never a partial clear (wv-90bc36). With repo,
    it also accepts the loss of a store that repository wrote and that is gone:
    nothing can be carried, and the recover event says so.
    """
    if repo is not None and not log.exists():
        try:
            check_marker(repo, log)
        except AuditError:
            repo_id = known_identity(repo)
            if repo_id is None:
                raise
            recovered = append(log, {"kind": "recover", "actor": actor, "reason": reason, "evidence": evidence,
                                     "damaged_sha256": "missing"})
            mark_repository(repo, log, repo_id)
            return {"recovered": recovered["seq"], "damaged_sha256": "missing", "carried": 0}
    with Locked(log, exclusive=True):
        try:
            read_log(log)
            raise AuditError("the audit log verifies; there is nothing to recover")
        except AuditError as error:
            if "nothing to recover" in str(error):
                raise
        data = log.read_bytes() if log.exists() else b""
        damaged_sha = hashlib.sha256(data).hexdigest()
        legible = []
        for raw in data.split(b"\n"):
            try:
                event = json.loads(raw)
            except ValueError:
                continue
            if isinstance(event, dict) and not event_problem(event):
                legible.append(event)
        carried = carried_events(legible, damaged_sha)
        lines = chained([{"kind": "recover", "actor": actor, "reason": reason, "evidence": evidence,
                          "damaged_sha256": damaged_sha}, *carried])
        durable_write(log.with_name(f"{log.name}.damaged-{damaged_sha[:16]}"), data)
        replacement = log.with_name(log.name + ".recovering")
        durable_write(replacement, b"".join(raw + b"\n" for raw in lines))
        head_path(log).unlink(missing_ok=True)  # from here a reader sees unknown until the new head lands
        replacement.replace(log)
        sync_directory(log.parent)
        write_head(log, len(lines), line_hash(lines[-1]))
    return {"recovered": 1, "damaged_sha256": damaged_sha, "carried": len(carried)}


def durable_write(path: Path, data: bytes) -> None:
    """Write and fsync one file."""
    with open(path, "wb") as handle:
        handle.write(data)
        handle.flush()
        os.fsync(handle.fileno())


def sync_directory(directory: Path) -> None:
    """Make renames in a directory durable."""
    fd = os.open(directory, os.O_RDONLY)
    try:
        os.fsync(fd)
    finally:
        os.close(fd)


def checked(log: Path, repo: Path) -> dict[str, Any]:
    """Each suite's most recent attempt time in this repository, for least-recently-checked sampling."""
    try:
        check_marker(repo, log)
        repo_id = known_identity(repo)
        with Locked(log, exclusive=False):
            events, _ = read_log(log)
    except (AuditError, OSError) as error:
        return {"state": "unknown", "reason": str(error)}
    last: dict[str, str] = {}
    for event in events:
        if event["kind"] == "attempt" and event.get("repo") == repo_id:
            last[event["suite"]] = event["ts"]
    return {"state": "known", "last_attempt": last}


def pick(log: Path, repo: Path, candidates: list[dict[str, Any]]) -> dict[str, Any]:
    """The one candidate to sample: never checked, then least recently attempted, then cheaper, then name.

    candidates are the gate's reused greens, each {"suite", "cost"} with cost in
    seconds (0 or missing: unmeasured, ordered after measured ones). Least
    recently attempted comes before cost, so an expensive suite cannot starve.
    Reads only; an unreadable store is unknown and picks nothing (wv-7edbcb).
    """
    seen = checked(log, repo)
    if seen["state"] != "known":
        return seen
    valid = [c for c in candidates if isinstance(c, dict) and isinstance(c.get("suite"), str) and c["suite"]]
    if not valid:
        return {"state": "known", "suite": None, "reason": "no candidates"}

    def cost(candidate: dict[str, Any]) -> float:
        value = candidate.get("cost")
        ok = isinstance(value, (int, float)) and not isinstance(value, bool) and value > 0
        return float(value) if ok else float("inf")

    last = seen["last_attempt"]
    chosen = min(valid, key=lambda c: (c["suite"] in last, last.get(c["suite"], ""), cost(c), c["suite"]))
    return {"state": "known", "suite": chosen["suite"], "last_attempt": last.get(chosen["suite"])}


def retain_output(log: Path, source: Path) -> str:
    """Keep the tail of a sample's output beside the store, content-addressed; returns its sha256.

    The gate deletes its output directory when it passes, so a reference into
    it is not evidence (wv-7edbcb). At most OUTPUT_LIMIT bytes, the end kept.
    """
    data = source.read_bytes()[-OUTPUT_LIMIT:]
    sha = hashlib.sha256(data).hexdigest()
    directory = log.with_name(log.name + ".d")
    directory.mkdir(parents=True, exist_ok=True)
    target = directory / f"{sha}.log"
    if not target.exists():
        tmp = directory / f".{sha}.{os.getpid()}.tmp"
        durable_write(tmp, data)
        tmp.replace(target)
    return sha


# ── CLI ──────────────────────────────────────────────────────────────────────
def main(argv: list[str] | None = None) -> int:
    """identity | record | reset | status | checked | pick | recover; one JSON line on stdout."""
    parser = argparse.ArgumentParser(description=__doc__.split("\n", 1)[0])
    parser.add_argument("--log")
    sub = parser.add_subparsers(dest="command", required=True)
    spaced = argparse.ArgumentParser(add_help=False)
    spaced.add_argument("--repo", type=Path, required=True)
    spaced.add_argument("--suite", required=True)
    spaced.add_argument("--declaration", required=True)
    ident = sub.add_parser("identity")
    ident.add_argument("--repo", type=Path, required=True)
    # Explicit reassociation after the id file is lost: rewrites the id the marker binds.
    ident.add_argument("--restore", action="store_true")
    record = sub.add_parser("record", parents=[spaced])
    record.add_argument("--kind", required=True, choices=("attempt", "outcome", "revoke", "hold", "resolve"))
    for name in ("key", "attempt", "outcome", "reason", "evidence"):
        record.add_argument(f"--{name}")
    # P3c (wv-7edbcb): who observed, a JSON object of the evidence consumed, and
    # a sample's output to keep after the gate deletes its own copy.
    record.add_argument("--mode", choices=MODES)
    record.add_argument("--detail-file", type=Path)
    record.add_argument("--output-file", type=Path)
    reset = sub.add_parser("reset", parents=[spaced])
    for name in ("actor", "reason", "evidence"):
        reset.add_argument(f"--{name}", required=True)
    query = sub.add_parser("status", parents=[spaced])
    query.add_argument("--key")
    sub.add_parser("checked").add_argument("--repo", type=Path, required=True)
    chooser = sub.add_parser("pick")
    chooser.add_argument("--repo", type=Path, required=True)
    chooser.add_argument("--candidates", required=True, help='JSON list of {"suite": ..., "cost": seconds}')
    rescue = sub.add_parser("recover")
    for name in ("actor", "reason", "evidence"):
        rescue.add_argument(f"--{name}", required=True)
    rescue.add_argument("--repo", type=Path)
    args = parser.parse_args(argv)
    log = log_path(args.log)
    try:
        result = dispatch(args, log)
    except (AuditError, OSError) as error:
        print(json.dumps({"error": str(error)}), file=sys.stderr)
        return 1
    print(json.dumps(result, sort_keys=True))
    return 0


def dispatch(args: argparse.Namespace, log: Path) -> dict[str, Any]:
    """Run one CLI command; raises AuditError for a write that cannot be made."""
    if args.command == "identity":
        if args.restore:
            return {"repo": restore_identity(args.repo), "restored": True}
        repository_identity(args.repo, mint=True)
        # The marker-bound check status and checked use: a replaced id is refused, not returned (wv-822c11).
        return {"repo": known_identity(args.repo)}
    if args.command == "status":
        return status(log, args.repo, args.suite, args.declaration, args.key)
    if args.command == "checked":
        return checked(log, args.repo)
    if args.command == "pick":
        try:
            candidates = json.loads(args.candidates)
        except ValueError as error:
            raise AuditError(f"--candidates is not JSON: {error}") from error
        if not isinstance(candidates, list):
            raise AuditError("--candidates is not a list")
        return pick(log, args.repo, candidates)
    if args.command == "recover":
        return recover(log, args.actor, args.reason, args.evidence, args.repo)
    if os.environ.get("WV_GATE_AUDIT_RECORD", "1") == "0":
        # A candidate lane, or any caller told not to record, leaves authoritative state alone.
        return {"recorded": False, "reason": "recording disabled (WV_GATE_AUDIT_RECORD=0)"}
    repository_identity(args.repo, mint=True)
    repo_id = known_identity(args.repo)
    if repo_id is None:
        raise AuditError("no repository identity after minting one")
    event: dict[str, Any] = {"repo": repo_id, "suite": args.suite,
                             "declaration": args.declaration}
    if args.command == "reset":
        event.update(kind="reset", actor=args.actor, reason=args.reason, evidence=args.evidence)
    else:
        event["kind"] = args.kind
        event.update({name: getattr(args, name) for name in ("key", "attempt", "outcome", "reason", "evidence")
                      if getattr(args, name) is not None})
        if args.mode is not None:
            event.update(mode=args.mode, recording=RECORDING)
        if args.detail_file is not None:
            try:
                event["detail"] = json.loads(args.detail_file.read_text())
            except ValueError as error:
                raise AuditError(f"--detail-file is not JSON: {error}") from error
        if args.output_file is not None and args.output_file.is_file():
            event["output_sha256"] = retain_output(log, args.output_file)
    # A store this repository wrote and that is now gone stays unknown: an
    # ordinary write must not recreate it empty and so release every
    # revocation. Only an explicit recover --repo accepts the loss.
    check_marker(args.repo, log)
    stored = append(log, event)
    mark_repository(args.repo, log, repo_id)
    return {"recorded": True, "seq": stored["seq"]}


if __name__ == "__main__":
    sys.exit(main())
