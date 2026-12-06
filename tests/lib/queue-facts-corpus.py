#!/usr/bin/env python3
"""Judge the queue facts (wv-a40b5a, queue S1b) against the owner-reviewed S0 corpus.

For every fixture under tests/fixtures/queue-corpus/, the graph is written into a
copy of an initialized, empty Weave database (node_files observations go to the
node_files table, the graph authority for attributed files), the library's
wv_queue_facts_json emits the facts document with the fixture's observations, and
the document is compared with the fixture's labels:

  SCHEMA    the document validates against contracts/queue-facts-v1.schema.json,
            executed by weave_registry.apply_schema with its keyword guard.
  CODES     for each labelled node, the emitted reason codes equal the label's
            reasons and caveats, both ways.
            Liveness is reported apart from the claim (proposal table), so a
            label that names neither liveness code does not judge liveness.
  FIELDS    test_cost, criteria_count and explicit_priority, where a label sets
            them, equal the facts (unknown test cost is {"state": "unknown"}).
  COVERAGE  every code in the schema's vocabulary is expected by some fixture,
            so no diagnostic ships without a reviewed case.

With --classify the facts document also goes through wv_queue_classify_json
(queue S2a, wv-eae56f) and the classification is judged too:

  AXES      every labelled node gets exactly its disposition, work_class and
            leverage, and no unlabelled node is classified.
  SPLIT     the facts codes listed under reasons and under caveats equal the
            label's reasons and caveats (liveness as above).
  ORIGIN    every axis value is named by the applies_to of a reason, the
            disposition's by one listed under reasons (an outranked rule that
            still supplies another axis is a caveat, as the labels list it).
  SCHEMA    the document validates against
            contracts/queue-classification-v1.schema.json.

With --order the fixture's graph also goes through wv_work_queue_json (queue
S2b, wv-56cb66), end to end against the fixture database, and the queue is
judged:

  ORDER     the runnable items appear in the fixture's expected_order, where
            the fixture has one; only runnable items carry an order.
  FIELDS    every nontrivial order field is named by a reason's applies_to
            (the priority always), so no field is left unexplained.
  SUMMARY   the summary counts the items by disposition.
  SCHEMA    the document validates against contracts/work-queue-v1.schema.json.

With --cli WV (and --cli-repo, --cli-hot, --cli-config: an initialized scratch
checkout, its hot zone and config dir) the corpus goes through the wv queue
command itself (S2c, wv-d8e957); run_cli states what that judges.
The labels are product decisions: nothing here writes them, and neither the
facts, the classification nor the queue is ever used to refresh them.

With --fixture NAME only that fixture is judged and COVERAGE is skipped; the
suite's mutation checks use it to run one case per code.

--emit FILE prints the facts document for one fixture file (any path), and
--validate FILE validates a facts document against the schema; the suite uses
both to probe the library and the schema directly.

Usage: queue-facts-corpus.py --template DB --lib-dir DIR [--root DIR] [--fixture NAME] [CORPUS_DIR]
       queue-facts-corpus.py --template DB --lib-dir DIR --emit FIXTURE_FILE
       queue-facts-corpus.py --template DB --lib-dir DIR --classify [--fixture NAME] [CORPUS_DIR]
       queue-facts-corpus.py --template DB --lib-dir DIR --emit-classification FIXTURE_FILE
       queue-facts-corpus.py --template DB --lib-dir DIR --cli WV --cli-repo DIR --cli-hot DIR
                             --cli-config DIR [--fixture NAME]
       queue-facts-corpus.py --validate FACTS_FILE
Exit 0 when every check holds, 1 otherwise.
"""
from __future__ import annotations

import json
import shutil
import sqlite3
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Set

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / "scripts"))
sys.path.insert(0, str(Path(__file__).resolve().parent))

from weave_registry import (  # noqa: E402  # pylint: disable=wrong-import-position
    SCHEMA_KEYWORDS,
    apply_schema,
    schema_keywords,
)
# The libraries need bash 4: start them with a resolved one, never a bare
# "bash" under the fixed PATH, which is /bin/bash 3.2 on macOS (wv-586cc3, wv-d1b24a).
from wv_bash import modern_bash, system_path  # noqa: E402  # pylint: disable=wrong-import-position

# Codes the corpus labels but the facts do not judge yet; empty since S1c (wv-202a30)
# emits competing_open_plans, superseded_open and overlap_candidate.
S1C_CODES: Set[str] = set()
LIVENESS = {"claimed_by_live_other", "claimed_by_other_liveness_unknown"}
AXES = ("disposition", "work_class", "leverage")
# Advisory codes whose provider the CLI always runs over its own graph (the
# overlap scorer, wv-46f300) where a fixture leaves the observation unknown;
# run_cli sets them aside when it judges labels, and only then.
CLI_PROVIDER_CODES = {"overlap_candidate"}
LIBS = ["wv-config.sh", "wv-resolve-runtime.sh", "wv-db-lineage.sh", "wv-db.sh", "wv-validate.sh"]
QUEUE_LIBS = ["wv-graph-diff.sh"]
# The order fields that must be named by a reason when they hold a nontrivial value.
ORDER_FIELDS = ("explicit_priority", "prerequisite_rank", "direct_unblocks", "downstream_criticality",
                "evidence_stage", "session_file_affinity")


def nontrivial(field: str, value: Json) -> bool:
    """Whether an order field's value needs a reason naming it (the priority always does)."""
    if value is None:
        return False
    if field == "explicit_priority":
        return True
    if field == "prerequisite_rank":
        return bool(value == 0)
    if field == "evidence_stage":
        return bool(value != "none")
    if field == "session_file_affinity":
        return bool(value == 1)
    return bool(value > 0)

Json = Any


def load_graph(db: Path, fx: Dict[str, Json]) -> None:
    """Write the fixture's nodes, edges and attributed files into an empty graph."""
    con = sqlite3.connect(db)
    try:
        # A fixed created_at (the fixture's own when it has one) keeps the
        # facts and the queue's age field independent of when the run started.
        for n in fx["graph"]["nodes"]:
            con.execute("INSERT INTO nodes(id, text, status, metadata, created_at) VALUES (?, ?, ?, ?, ?)",
                        (n["id"], n["text"], n["status"], json.dumps(n["metadata"]),
                         n.get("created_at", "2026-11-01 00:00:00")))
        for e in fx["graph"]["edges"]:
            con.execute("INSERT INTO edges(source, target, type) VALUES (?, ?, ?)",
                        (e["source"], e["target"], e["type"]))
        for nid, paths in fx["observations"].get("node_files", {}).items():
            for p in paths:
                con.execute("INSERT INTO node_files(node_id, path) VALUES (?, ?)", (nid, p))
        con.commit()
    finally:
        con.close()


def isolated_env(base: Path, **extra: str) -> Dict[str, str]:
    """An environment whose placement cannot reach the live hot zone (wv-6dadd7).

    The library resolves a hot zone for its working directory unless one is
    named, and stamps that zone's owner record: run from a gate's snapshot tree
    with only WV_DB set, it made an owner-only zone in the LIVE base. Every
    library call names its own temporary directory (which holds the fixture
    database and exists, as the schema lock needs) as its zone, and runs there.
    """
    env = {"PATH": system_path(), "HOME": str(base),
           "WV_HOT_ZONE": str(base), "WV_TEST_SUITE": "1"}
    env.update(extra)
    return env


def emit(db: Path, lib_dir: Path, root: Path, obs: Dict[str, Json], repo: Optional[Json] = None) -> Json:
    """Run wv_queue_facts_json over db with the fixture's observations and
    repository configuration (approvers; S3b, wv-df53b7)."""
    actor = obs.get("actor", {})
    session = actor.get("session", actor.get("id", ""))
    obs = {k: v for k, v in obs.items() if k != "node_files"}
    script = "".join(f"source '{root}/scripts/lib/{lib}' 2>/dev/null\n" for lib in LIBS)
    # The facts judge declared hints against the policy contract (wv-58e7e6).
    script += (f"source '{policy_file(lib_dir)}'\nsource '{lib_dir}/wv-ready-facts.sh'\n"
               'wv_queue_facts_json "$1" "$2" "$3"\n')
    out = subprocess.run([modern_bash(), "-c", script, "facts", session, json.dumps(obs), json.dumps(repo or {})],
                         env=isolated_env(db.parent, WV_DB=str(db)), cwd=db.parent,
                         capture_output=True, text=True, check=False)
    if out.returncode != 0:
        raise RuntimeError(f"wv_queue_facts_json exited {out.returncode}: {out.stderr.strip()[:300]}")
    return json.loads(out.stdout)


def policy_file(lib_dir: Path) -> Path:
    """The work-order policy projection: the library copy's own, else the checkout's."""
    own = lib_dir / "wv-work-order-policy.sh"
    return own if own.is_file() else Path(__file__).resolve().parents[2] / "scripts/lib/wv-work-order-policy.sh"


def classify(doc: Json, lib_dir: Path) -> Json:
    """Run wv_queue_classify_json over one facts document."""
    script = (f"source '{policy_file(lib_dir)}'\nsource '{lib_dir}/wv-ready-facts.sh'\n"
              "wv_queue_classify_json\n")
    with tempfile.TemporaryDirectory() as tmp:
        out = subprocess.run([modern_bash(), "-c", script], input=json.dumps(doc),
                             env=isolated_env(Path(tmp)), cwd=tmp,
                             capture_output=True, text=True, check=False)
    if out.returncode != 0:
        raise RuntimeError(f"wv_queue_classify_json exited {out.returncode}: {out.stderr.strip()[:300]}")
    return json.loads(out.stdout)


def codes_in(entries: List[Json], facts_codes: Set[str], keep_liveness: bool) -> Set[str]:
    """The facts codes among entries; liveness only when the label judges it."""
    got = {e["code"] for e in entries} & facts_codes
    return got if keep_liveness else got - LIVENESS


def judge_axes(name: str, fx: Dict[str, Json], cls: Json, facts_codes: Set[str], errors: List[str]) -> None:
    """Compare one classification with the fixture's labels (AXES, SPLIT, ORIGIN)."""
    by_id = {i["node_id"]: i for i in cls["items"]}
    for nid, label in fx["expected"].items():
        item = by_id.get(nid)
        if item is None:
            errors.append(f"{name}: {nid} is labelled but not classified")
            continue
        for axis in AXES:
            if item[axis] != label[axis]:
                errors.append(f"{name}: {nid} {axis} is {item[axis]}, the label says {label[axis]}")
        want_r, want_c = set(label.get("reasons", [])), set(label.get("caveats", []))
        live = bool((want_r | want_c) & LIVENESS)
        for listed, want in (("reasons", want_r), ("caveats", want_c)):
            got = codes_in(item[listed], facts_codes, live)
            for code in sorted(want - got):
                errors.append(f"{name}: {nid} does not list {code} under {listed}")
            for code in sorted(got - want):
                errors.append(f"{name}: {nid} lists {code} under {listed}, which its label does not")
        for axis in AXES:
            pool = item["reasons"] if axis == "disposition" else item["reasons"] + item["caveats"]
            if not any(axis in e["applies_to"] for e in pool):
                errors.append(f"{name}: {nid} {axis} has no reason naming it")
    extra = set(by_id) - set(fx["expected"])
    if extra:
        errors.append(f"{name}: classified nodes no label names: {sorted(extra)}")


def emit_queue(db: Path, lib_dir: Path, root: Path, obs: Dict[str, Json], repo: Optional[Json] = None) -> Json:
    """Run wv_work_queue_json over db with the fixture's observations and
    repository configuration, which travels as the file a checkout keeps."""
    actor = obs.get("actor", {})
    session = actor.get("session", actor.get("id", ""))
    obs = {k: v for k, v in obs.items() if k != "node_files"}
    script = "".join(f"source '{root}/scripts/lib/{lib}' 2>/dev/null\n" for lib in LIBS + QUEUE_LIBS)
    script += (f"source '{policy_file(lib_dir)}'\nsource '{lib_dir}/wv-ready-facts.sh'\n"
               'wv_work_queue_json "$1" "$2" "$3"\n')
    config = ""
    if repo:
        config = str(db.parent / f"{db.stem}-work-order.json")
        Path(config).write_text(json.dumps(repo), encoding="utf-8")
    out = subprocess.run([modern_bash(), "-c", script, "queue", session, json.dumps(obs), config],
                         env=isolated_env(db.parent, WV_DB=str(db)), cwd=db.parent,
                         capture_output=True, text=True, check=False)
    if out.returncode != 0:
        raise RuntimeError(f"wv_work_queue_json exited {out.returncode}: {out.stderr.strip()[:300]}")
    return json.loads(out.stdout)


def cli_queue(db: Path, opts: Dict[str, Any], session: str) -> Json:
    """Run `wv queue --json-v2 --actor=<session>` over db as the CLI's hot-zone graph.

    The CLI reads its observations from the scratch checkout (--cli-repo), never
    from the fixture: no option or variable lets a caller hand the command facts.
    """
    hot = Path(opts["cli-hot"])
    for suffix in ("", "-wal", "-shm"):
        (hot / f"brain.db{suffix}").unlink(missing_ok=True)
    shutil.copyfile(db, hot / "brain.db")
    repo = Path(opts["cli-repo"])
    env = {"PATH": system_path(), "HOME": str(hot.parent), "WEAVE_DIR": str(repo / ".weave"),
           "WV_HOT_ZONE": str(hot), "WV_CONFIG_DIR": opts["cli-config"], "WV_TEST_SUITE": "1",
           "WV_CALL_SOURCE": "test", "WV_TOUCHED_DIR": str(hot.parent / "touched")}
    out = subprocess.run([opts["cli"], "queue", "--json-v2", f"--actor={session}"], cwd=repo, env=env,
                         capture_output=True, text=True, check=False)
    if out.returncode != 0:
        raise RuntimeError(f"wv queue exited {out.returncode}: {out.stderr.strip()[:300]}")
    return json.loads(out.stdout)


def shape(queue: Json) -> List[Json]:
    """What a renderer may not recompute: each item's place, axes and order."""
    return [[i["node_id"], i["disposition"], i["work_class"], i["leverage"], i["order"]] for i in queue["items"]]


def run_cli(opts: Dict[str, Any], vocabulary: Set[str], queue_schema: Json) -> List[str]:
    """Judge the corpus end to end through the CLI (PARITY, LABELS, SCHEMA).

    PARITY  for every fixture, the CLI's document places, classifies and orders
            every item as the library does for the fixture's actor alone, so
            the command renders the library and recomputes nothing.
    LABELS  a fixture whose observations are the actor alone is judged against
            its labels through the CLI (axes, reasons, order). A fixture whose
            labels need an observation no checkout provider supplies (liveness,
            test cost, evidence closures, pinned overlap pairs, commit trailers,
            environment) or a repository configuration (approvers)
            is named as not label-judged, so a pass never claims it.
    """
    only = opts.get("fixture")
    files = sorted(p for p in opts["corpus"].glob("*.json") if only is None or p.name == only)
    errors: List[str] = [] if files else [f"{opts['corpus']}: no fixtures (an empty corpus is not a clean one)"]
    label_judged = 0
    parity_only: List[str] = []
    with tempfile.TemporaryDirectory() as tmp:
        for path in files:
            fx = json.loads(path.read_text(encoding="utf-8"))
            actor = fx["observations"].get("actor", {})
            session = actor.get("session", actor.get("id", ""))
            try:
                db = fixture_db(path, opts, Path(tmp))
                alone = {"actor": {"id": session, "session": session}}
                lib = emit_queue(db, Path(opts["lib-dir"]), opts["root"], alone)
                cli = cli_queue(db, opts, session)
            except (RuntimeError, ValueError) as exc:
                errors.append(f"{path.name}: {exc}")
                continue
            errors.extend(f"{path.name}: cli queue schema: {e}" for e in validate(cli, queue_schema))
            # Every fixture holds open nodes, so two empty item lists would be
            # a load failure that parity reads as agreement (wv-314c07).
            if not shape(lib):
                errors.append(f"{path.name}: the library placed no items; an empty queue cannot show parity")
            if shape(cli) != shape(lib):
                errors.append(f"{path.name}: the CLI document differs from the library's: {shape(cli)} != {shape(lib)}")
            if set(fx["observations"]) - {"actor"} or fx.get("repository"):
                parity_only.append(path.name)
                continue
            label_judged += 1
            # The checkout's overlap scorer runs over the fixture graph, which
            # the fixture leaves unobserved; its advisory code decides no axis,
            # so it is set aside here and every other code is judged.
            judged = dict(cli, items=[dict(i, reasons=[e for e in i["reasons"] if e["code"] not in CLI_PROVIDER_CODES],
                                           caveats=[e for e in i["caveats"] if e["code"] not in CLI_PROVIDER_CODES])
                                      for i in cli["items"]])
            judge_axes(path.name, fx, judged, vocabulary, errors)
            judge_order(path.name, fx, cli, errors)
    print(f"queue through the CLI: {len(files)} fixtures at parity, {label_judged} label-judged; "
          f"not label-judged (observations no checkout supplies): {', '.join(parity_only) or 'none'}; "
          f"{len(errors)} problem(s)", file=sys.stderr)
    return errors


def judge_order(name: str, fx: Dict[str, Json], queue: Json, errors: List[str]) -> None:
    """Compare one queue with the fixture's expected order (ORDER, FIELDS, SUMMARY)."""
    runnable = [i for i in queue["items"] if i["disposition"] == "runnable"]
    want = fx.get("expected_order")
    if want is not None and [i["node_id"] for i in runnable] != want:
        errors.append(f"{name}: runnable order is {[i['node_id'] for i in runnable]}, expected {want}")
    for item in queue["items"]:
        nid, order = item["node_id"], item["order"]
        if (order is None) == (item["disposition"] == "runnable"):
            errors.append(f"{name}: {nid} is {item['disposition']} and has order {order!r}")
            continue
        if order is None:
            continue
        named = {t for e in item["reasons"] + item["caveats"] for t in e["applies_to"]}
        for field in ORDER_FIELDS:
            if nontrivial(field, order[field]) and f"order.{field}" not in named:
                errors.append(f"{name}: {nid} order.{field} = {order[field]!r} has no reason naming it")
    counts: Dict[str, int] = {}
    for item in queue["items"]:
        counts[item["disposition"]] = counts.get(item["disposition"], 0) + 1
    if any(queue["summary"][d] != counts.get(d, 0) for d in queue["summary"]):
        errors.append(f"{name}: summary {queue['summary']} does not count the items {counts}")


def judge(name: str, fx: Dict[str, Json], doc: Json, errors: List[str]) -> Set[str]:
    """Compare one facts document with the fixture's labels; return the expected codes."""
    by_id = {n["id"]: n for n in doc["nodes"]}
    seen: Set[str] = set()
    for nid, label in fx["expected"].items():
        node = by_id.get(nid)
        if node is None:
            errors.append(f"{name}: {nid} is labelled but has no facts")
            continue
        want = (set(label.get("reasons", [])) | set(label.get("caveats", []))) - S1C_CODES
        seen |= want
        got = {r["code"] for r in node["reasons"]} - S1C_CODES
        if not want & LIVENESS:
            got -= LIVENESS
        for code in sorted(want - got):
            errors.append(f"{name}: {nid} misses {code}")
        for code in sorted(got - want):
            errors.append(f"{name}: {nid} emits {code}, which its label does not carry")
        facts = node["facts"]
        checks = {"test_cost": facts["test_cost"], "criteria_count": facts["criteria"]["count"],
                  "explicit_priority": facts["impact"]["effective_priority"]}
        for key, have in checks.items():
            if key in label and label[key] != have:
                errors.append(f"{name}: {nid} {key} is {have!r}, the label says {label[key]!r}")
    extra = set(by_id) - set(fx["expected"])
    if extra:
        errors.append(f"{name}: facts for nodes no label names: {sorted(extra)}")
    return seen


def parse(argv: List[str]) -> Dict[str, Any]:
    """Options as a dict; the remaining positional argument is the corpus."""
    args: List[str] = list(argv)
    opts: Dict[str, Any] = {}
    for flag in ("--classify", "--order"):
        opts[flag[2:]] = flag in args
        if opts[flag[2:]]:
            args.remove(flag)
    for flag in ("--template", "--lib-dir", "--fixture", "--root", "--emit-classification", "--emit-queue",
                 "--emit", "--validate", "--cli", "--cli-repo", "--cli-hot", "--cli-config"):
        if flag in args:
            i = args.index(flag)
            opts[flag[2:]] = args[i + 1]
            del args[i:i + 2]
    root = Path(opts.get("root") or Path(__file__).resolve().parents[2]).resolve()
    opts["root"] = root
    opts["corpus"] = Path(args[0]) if args else root / "tests/fixtures/queue-corpus"
    return opts


def load_schema(root: Path, name: str = "queue-facts-v1") -> Json:
    """A contract schema, refused when it uses a keyword the executor cannot apply."""
    schema = json.loads((root / f"contracts/{name}.schema.json").read_text(encoding="utf-8"))
    unexecuted = sorted(schema_keywords(schema) - SCHEMA_KEYWORDS)
    if unexecuted:
        raise SystemExit(f"schema uses keywords the validator does not execute: {unexecuted}")
    return schema


def validate(doc: Json, schema: Json) -> List[str]:
    """Schema errors for one facts document."""
    errors: List[str] = []
    apply_schema(doc, schema, schema, "", errors)
    return errors


def fixture_db(path: Path, opts: Dict[str, Any], tmp: Path) -> Path:
    """A fresh copy of the template holding one fixture's graph."""
    fx = json.loads(path.read_text(encoding="utf-8"))
    db = tmp / f"{path.stem}.db"
    shutil.copyfile(opts["template"], db)
    load_graph(db, fx)
    return db


def facts_for(path: Path, opts: Dict[str, Any], tmp: Path) -> Json:
    """Load one fixture into a fresh copy of the template and emit its facts."""
    fx = json.loads(path.read_text(encoding="utf-8"))
    return emit(fixture_db(path, opts, tmp), Path(opts["lib-dir"]), opts["root"], fx["observations"],
                fx.get("repository"))


def queue_for(path: Path, opts: Dict[str, Any], tmp: Path) -> Json:
    """Load one fixture into a fresh copy of the template and emit its queue."""
    fx = json.loads(path.read_text(encoding="utf-8"))
    db = fixture_db(path, opts, tmp / "q")
    return emit_queue(db, Path(opts["lib-dir"]), opts["root"], fx["observations"], fx.get("repository"))


def run_corpus(opts: Dict[str, Any], schema: Json) -> List[str]:
    """Judge every selected fixture; add coverage unless one fixture was chosen."""
    only = opts.get("fixture")
    files = sorted(p for p in opts["corpus"].glob("*.json") if only is None or p.name == only)
    errors: List[str] = [] if files else [f"{opts['corpus']}: no fixtures (an empty corpus is not a clean one)"]
    expected: Set[str] = set()
    vocabulary = set(schema["$defs"]["reason"]["properties"]["code"]["enum"])
    cls_schema = load_schema(opts["root"], "queue-classification-v1") if opts["classify"] else None
    queue_schema = load_schema(opts["root"], "work-queue-v1") if opts["order"] else None
    with tempfile.TemporaryDirectory() as tmp:
        for path in files:
            fx = json.loads(path.read_text(encoding="utf-8"))
            try:
                doc = facts_for(path, opts, Path(tmp))
                cls = classify(doc, Path(opts["lib-dir"])) if cls_schema is not None else None
            except (RuntimeError, ValueError) as exc:
                errors.append(f"{path.name}: {exc}")
                continue
            errors.extend(f"{path.name}: schema: {e}" for e in validate(doc, schema))
            expected |= judge(path.name, fx, doc, errors)
            if cls_schema is not None:
                errors.extend(f"{path.name}: classification schema: {e}" for e in validate(cls, cls_schema))
                judge_axes(path.name, fx, cls, vocabulary, errors)
            if queue_schema is not None:
                try:
                    (Path(tmp) / "q").mkdir(exist_ok=True)
                    queue = queue_for(path, opts, Path(tmp))
                except (RuntimeError, ValueError) as exc:
                    errors.append(f"{path.name}: {exc}")
                    continue
                errors.extend(f"{path.name}: queue schema: {e}" for e in validate(queue, queue_schema))
                judge_order(path.name, fx, queue, errors)
    if only is None:
        errors.extend(f"coverage: no fixture expects {c}" for c in sorted(vocabulary - expected))
        errors.extend(f"coverage: fixtures expect {c}, which the facts vocabulary lacks"
                      for c in sorted(expected - vocabulary))
    judged = "facts" + (" and classification" if opts["classify"] else "") + (" and order" if opts["order"] else "")
    print(f"queue {judged}: {len(files)} fixtures judged, {len(vocabulary)} codes, {len(errors)} problem(s)",
          file=sys.stderr)
    return errors


def main(argv: List[str]) -> int:
    """Dispatch on the mode; print one finding per line; exit 1 on any finding."""
    opts = parse(argv)
    schema = load_schema(opts["root"])
    if "validate" in opts:
        errors = validate(json.loads(Path(opts["validate"]).read_text(encoding="utf-8")), schema)
    elif not (Path(opts.get("template", "")).is_file()
              and (Path(opts.get("lib-dir", "")) / "wv-ready-facts.sh").is_file()):
        print(__doc__, file=sys.stderr)
        return 2
    elif "emit" in opts:
        with tempfile.TemporaryDirectory() as tmp:
            print(json.dumps(facts_for(Path(opts["emit"]), opts, Path(tmp))))
        return 0
    elif "emit-queue" in opts:
        with tempfile.TemporaryDirectory() as tmp:
            (Path(tmp) / "q").mkdir()
            print(json.dumps(queue_for(Path(opts["emit-queue"]), opts, Path(tmp))))
        return 0
    elif "emit-classification" in opts:
        with tempfile.TemporaryDirectory() as tmp:
            doc = facts_for(Path(opts["emit-classification"]), opts, Path(tmp))
        print(json.dumps(classify(doc, Path(opts["lib-dir"]))))
        return 0
    elif "cli" in opts:
        if not all(k in opts for k in ("cli-repo", "cli-hot", "cli-config")):
            print(__doc__, file=sys.stderr)
            return 2
        errors = run_cli(opts, set(schema["$defs"]["reason"]["properties"]["code"]["enum"]),
                         load_schema(opts["root"], "work-queue-v1"))
    else:
        errors = run_corpus(opts, schema)
    for e in errors:
        print(f"ERROR {e}")
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
