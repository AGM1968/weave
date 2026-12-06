#!/usr/bin/env python3
"""Project contracts/error-catalog-v1.json into the call-log outcome classes.

The call log records a catalog reason code for a failed wv call and derives its
outcome class from that code in one place: the block this script writes into
scripts/lib/wv-attempt-journal.sh between the GENERATED markers. A call site
names a code, never a class (wv-9c3fdd), so a catalog change reclassifies every
site at once and a site cannot invent a class.

  python3 scripts/weave_errors.py generate   rewrite the block from the catalog
  python3 scripts/weave_errors.py check      exit 1 when the block is stale
"""
from __future__ import annotations

import hashlib
import json
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
CATALOG = ROOT / "contracts" / "error-catalog-v1.json"
TARGET = ROOT / "scripts" / "lib" / "wv-attempt-journal.sh"
BEGIN = "# BEGIN GENERATED error-catalog classes (python3 scripts/weave_errors.py generate) -- DO NOT EDIT"
END = "# END GENERATED error-catalog classes"
CLASSES = ("usage", "not_found", "policy", "transient", "internal")


def render(catalog_bytes: bytes) -> str:
    """The generated shell block for one catalog document."""
    catalog = json.loads(catalog_bytes)
    identity = hashlib.sha256(catalog_bytes).hexdigest()
    rows = []
    for entry in sorted(catalog["errors"], key=lambda e: e["code"]):
        code, cls = entry["code"], entry["cli"]["exit_class"]
        if cls not in CLASSES:
            raise SystemExit(f"error catalog: {code} has exit_class {cls!r}, not one of {CLASSES}")
        rows.append(f"        {code}) printf %s {cls} ;;")
    return "\n".join([
        BEGIN,
        f'WV_ERROR_CATALOG_VERSION="{catalog["version"]}"',
        f'WV_ERROR_CATALOG_IDENTITY="{identity}"',
        "# _wv_error_class <code> prints the catalog exit_class of a reason code;",
        "# an unknown code prints nothing and returns 1.",
        "_wv_error_class() {",
        '    case "$1" in',
        *rows,
        "        *) return 1 ;;",
        "    esac",
        "}",
        END,
    ])


def splice(text: str, block: str) -> str:
    """text with the region between the generated markers replaced by block."""
    start, stop = text.find(BEGIN), text.find(END)
    if start < 0 or stop < start:
        raise SystemExit(f"{TARGET}: generated markers missing or out of order")
    return text[:start] + block + text[stop + len(END):]


def main() -> int:
    """generate or check, as the module docstring says."""
    if len(sys.argv) != 2 or sys.argv[1] not in ("generate", "check"):
        print(__doc__.strip(), file=sys.stderr)
        return 2
    current = TARGET.read_text()
    wanted = splice(current, render(CATALOG.read_bytes()))
    if sys.argv[1] == "generate":
        if wanted != current:
            TARGET.write_text(wanted)
        return 0
    if wanted != current:
        print(f"{TARGET.relative_to(ROOT)}: error-catalog block is stale; run python3 scripts/weave_errors.py generate",
              file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
