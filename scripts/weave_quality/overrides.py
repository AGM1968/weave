"""Record a deliberate local override of a managed quality asset (wv-9857f1).

A project-local rule under .weave/patterns/ outranks the managed rule of the
same id, and a project guide under .weave/guides/ outranks the package guide of
the same file name. Both are reported as shadowing, because a stale local copy
silently outranks an improved managed one. Some local copies are deliberate (a
strict superset of the managed rule, say), and until this module nothing could
say so: the warning repeated on every list and doctor run.

.weave/quality-overrides.json records each deliberate override against the
sha256 of the managed file it was compared with:

    {"patterns": {"<rule id>": "<sha256>"}, "guides": {"<guide file stem>": "<sha256>"}}

While the managed file still has that hash the shadow is "recorded" and stays
quiet. When the managed file changes, the record no longer matches, the state is
"changed", and the warning fires again so a human re-reviews the override. A
human writes the record; Weave only prints the entry to add (wv-2f9abe).

A file that cannot be read or parsed raises OverridesError: an unreadable
record must never read as "no overrides" or as "all recorded" (wv-4d45e6).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import sys
from pathlib import Path

OVERRIDES_PATH = Path(".weave") / "quality-overrides.json"
KINDS = ("patterns", "guides")


class OverridesError(Exception):
    """The overrides record exists but cannot be used."""


def file_sha256(path: Path) -> str:
    """Return the hex sha256 of a file's bytes; an unreadable file raises OSError."""
    return hashlib.sha256(path.read_bytes()).hexdigest()


def load(repo: Path) -> dict[str, dict[str, str]]:
    """Return {kind: {id: sha256}}; an absent file is an empty record."""
    path = repo / OVERRIDES_PATH
    if not path.exists():
        return {kind: {} for kind in KINDS}
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
    except (OSError, UnicodeDecodeError, json.JSONDecodeError) as exc:
        raise OverridesError(f"{OVERRIDES_PATH} cannot be read: {exc}") from exc
    if not isinstance(data, dict):
        raise OverridesError(f"{OVERRIDES_PATH} is not a JSON object")
    unknown = sorted(set(data) - set(KINDS))
    if unknown:
        raise OverridesError(f"{OVERRIDES_PATH} has unknown key(s): {', '.join(unknown)}")
    out: dict[str, dict[str, str]] = {}
    for kind in KINDS:
        entries = data.get(kind, {})
        if not isinstance(entries, dict) or not all(
            isinstance(k, str) and isinstance(v, str) and len(v) == 64 for k, v in entries.items()
        ):
            raise OverridesError(f"{OVERRIDES_PATH}: '{kind}' must map ids to sha256 hex strings")
        out[kind] = dict(entries)
    return out


def shadow_state(record: dict[str, dict[str, str]], kind: str, asset_id: str, managed: Path) -> tuple[str, str]:
    """Return (state, current sha256): unrecorded, recorded or changed."""
    current = file_sha256(managed)
    recorded = record.get(kind, {}).get(asset_id)
    if recorded is None:
        return "unrecorded", current
    return ("recorded" if recorded == current else "changed"), current


def record_hint(kind: str, asset_id: str, sha: str) -> str:
    """Return the advice line naming the exact record entry a human would add."""
    return (
        f"if the local copy is a deliberate override, record it in {OVERRIDES_PATH}: "
        f'"{kind}": {{"{asset_id}": "{sha}"}}'
    )


def _main(argv: list[str]) -> int:
    parser = argparse.ArgumentParser(prog="weave_quality.overrides")
    parser.add_argument("--repo", type=Path, default=Path("."))
    parser.add_argument("--kind", choices=KINDS, required=True)
    parser.add_argument("assets", nargs="*", help="<id>=<path of the managed file>")
    args = parser.parse_args(argv)
    try:
        record = load(args.repo)
    except OverridesError as exc:
        print(json.dumps({"error": "overrides_unreadable", "detail": str(exc)}))
        return 1
    rows = []
    for asset in args.assets:
        asset_id, sep, path = asset.partition("=")
        if not sep or not asset_id or not path:
            print(json.dumps({"error": "bad_asset", "detail": asset}))
            return 2
        try:
            state, sha = shadow_state(record, args.kind, asset_id, Path(path))
        except OSError as exc:
            print(json.dumps({"error": "managed_unreadable", "detail": f"{path}: {exc}"}))
            return 1
        rows.append({"id": asset_id, "state": state, "managed_sha256": sha,
                     "recorded_sha256": record[args.kind].get(asset_id)})
    print(json.dumps(rows))
    return 0


if __name__ == "__main__":
    sys.exit(_main(sys.argv[1:]))
