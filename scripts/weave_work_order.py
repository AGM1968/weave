#!/usr/bin/env python3
"""Validate the work-order policy contract and generate its shell projection.

The work-order queue (proposal wv-c918c4, S2b wv-56cb66) reads its precedence,
vocabularies and ordered fields from contracts/work-order-policy.json. The
runtime never parses that file: this tool validates it against
contracts/work-order-policy-v1.schema.json, refuses a contract whose
precedence breaks an invariant, and writes scripts/lib/wv-work-order-policy.sh,
which carries the canonical contract and its identity. ``check`` fails when the
projection differs from the contract, so the two cannot drift.

Identity follows the capability-registry pattern (weave_policy.contract_identity):
sha256 of the schema id, the schema's sha256 and the canonical contract's
sha256, one per line.

Usage: weave_work_order.py validate|identity|generate|check [--contract F] [--schema F] [--artifact F]
Standard library only; imports weave_registry.
"""
from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
from pathlib import Path

sys.path.append(str(Path(__file__).resolve().parent))
from weave_registry import Json, apply_schema, canonical, digest, load  # noqa: E402  # pylint: disable=wrong-import-position

ROOT = Path(__file__).resolve().parent.parent
DEFAULT_CONTRACT = ROOT / "contracts" / "work-order-policy.json"
DEFAULT_SCHEMA = ROOT / "contracts" / "work-order-policy-v1.schema.json"
DEFAULT_ARTIFACT = ROOT / "scripts" / "lib" / "wv-work-order-policy.sh"
GENERATED_HEADER = "# GENERATED FROM contracts/work-order-policy.json -- DO NOT EDIT"
# Regex features outside the subset jq, Python re and the Rust regex crate read
# alike (the declared_hints schema comment): look-around and backreferences.
NON_PORTABLE_REGEX = re.compile(r"\(\?<?[=!]|\\[1-9]")


def hint_errors(doc: Json) -> list[str]:
    """Declared hints a reader could not read: a vocabulary named by values_from
    that the contract lacks, or a pattern that does not compile or is not portable."""
    errors: list[str] = []
    for name, spec in doc["declared_hints"]["fields"].items():
        source = spec.get("values_from")
        if source is not None and not isinstance(doc.get(source), list):
            errors.append(f"declared_hints: {name} reads values from {source}, which is not a list in the contract")
        for key in ("pattern", "ref_pattern"):
            if key in spec:
                try:
                    re.compile(spec[key])
                except re.error as exc:
                    errors.append(f"declared_hints: {name} {key} does not compile: {exc}")
                if NON_PORTABLE_REGEX.search(spec[key]):
                    errors.append(f"declared_hints: {name} {key} uses look-around or a backreference, "
                                  "which the Rust regex crate does not read")
    return errors


def invariant_errors(doc: Json) -> list[str]:
    """Precedence rules the invariants forbid: a changed invariant disposition,
    an advisory code used as a rule, a repeated rule, or an invariant with no rule."""
    errors: list[str] = []
    advisory = set(doc["advisory_codes"])
    seen: set[tuple[str, str]] = set()
    for rule in doc["precedence"]:
        code, kind = rule["code"], rule.get("kind", "")
        if code in advisory:
            errors.append(f"precedence: advisory code {code} may not decide a disposition")
        want = doc["invariant_dispositions"].get(code)
        if want is not None and rule["disposition"] != want:
            errors.append(f"precedence: {code} must decide {want}, not {rule['disposition']}")
        if (code, kind) in seen:
            errors.append(f"precedence: {code} is listed twice")
        seen.add((code, kind))
    for code in doc["invariant_dispositions"]:
        if not any(r["code"] == code for r in doc["precedence"]):
            errors.append(f"precedence: invariant {code} has no rule")
    fields = [f["field"] for f in doc["order"]["fields"]]
    if len(set(fields)) != len(fields):
        errors.append("order: a field is listed twice")
    if fields[-1:] != ["tie_break"]:
        errors.append("order: tie_break must be the last field, so the order is total")
    errors.extend(hint_errors(doc))
    if "'" in canonical(doc):
        errors.append("contract: an apostrophe cannot travel in the shell projection's single quotes")
    return errors


def validate(contract_path: Path = DEFAULT_CONTRACT, schema_path: Path = DEFAULT_SCHEMA) -> list[str]:
    """Schema errors, then invariant errors, for one contract."""
    doc, schema = load(contract_path), load(schema_path)
    errors: list[str] = []
    apply_schema(doc, schema, schema, "", errors)
    return errors or invariant_errors(doc)


def contract_identity(contract_path: Path = DEFAULT_CONTRACT,
                      schema_path: Path = DEFAULT_SCHEMA) -> dict[str, str]:
    """The contract's identity, by the capability-registry construction."""
    doc = load(contract_path)
    schema_sha = hashlib.sha256(schema_path.read_bytes()).hexdigest()
    contract_sha = digest(canonical(doc))
    schema_id = str(doc["schema"])
    return {
        "schema": schema_id,
        "contract_version": str(doc["contract_version"]),
        "schema_sha256": schema_sha,
        "contract_sha256": contract_sha,
        "identity_sha256": digest(f"{schema_id}\n{schema_sha}\n{contract_sha}\n"),
    }


def shell(contract_path: Path = DEFAULT_CONTRACT, schema_path: Path = DEFAULT_SCHEMA) -> str:
    """The generated projection: identity and the compact canonical contract."""
    identity = contract_identity(contract_path, schema_path)
    compact = json.dumps(load(contract_path), sort_keys=True, separators=(",", ":"), ensure_ascii=False)
    return "\n".join([
        "#!/bin/bash",
        GENERATED_HEADER,
        "#",
        "# Regenerate: python3 scripts/weave_work_order.py generate",
        "# Verify:     python3 scripts/weave_work_order.py check",
        "#",
        "# WV_WORK_ORDER_POLICY_JSON is the contract with sorted keys; the queue",
        "# (scripts/lib/wv-ready-facts.sh) reads its precedence and ordered fields",
        "# from it and binds WV_WORK_ORDER_POLICY_IDENTITY into every queue identity.",
        "# Its declared_hints are judged by wv_declared_hint_errors (wv-validate.sh)",
        "# on every metadata write and in the queue facts.",
        "",
        f'WV_WORK_ORDER_POLICY_SCHEMA="{identity["schema"]}"',
        f'WV_WORK_ORDER_POLICY_VERSION="{identity["contract_version"]}"',
        f'WV_WORK_ORDER_POLICY_IDENTITY="{identity["identity_sha256"]}"',
        f"WV_WORK_ORDER_POLICY_JSON='{compact}'",
        "",
    ])


def main() -> int:
    """Command-line entry."""
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("command", choices=["validate", "identity", "generate", "check"])
    ap.add_argument("--contract", type=Path, default=DEFAULT_CONTRACT)
    ap.add_argument("--schema", type=Path, default=DEFAULT_SCHEMA)
    ap.add_argument("--artifact", type=Path, default=DEFAULT_ARTIFACT)
    args = ap.parse_args()
    errors = validate(args.contract, args.schema)
    if errors:
        for error in errors:
            print(f"error: {error}", file=sys.stderr)
        print("work-order policy contract invalid", file=sys.stderr)
        return 1
    if args.command == "validate":
        print("work-order policy contract valid")
        return 0
    if args.command == "identity":
        print(json.dumps(contract_identity(args.contract, args.schema), indent=2))
        return 0
    text = shell(args.contract, args.schema)
    if args.command == "generate":
        args.artifact.write_text(text, encoding="utf-8")
        print(f"wrote {args.artifact}")
        return 0
    current = args.artifact.read_text(encoding="utf-8") if args.artifact.is_file() else None
    if current != text:
        print(f"x {args.artifact} differs from the work-order policy contract -- regenerate with: "
              "python3 scripts/weave_work_order.py generate", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
