#!/usr/bin/env python3
"""Execute a suite against frozen Git content with private declared build inputs.

The caller supplies protected policy, not policy from the candidate. Git's
immutable object store supplies history; no checkout environment or generated
output is copied. Each invocation owns its worktree, index, dependencies and
caches. The caller's supervisor owns cancellation and scratch cleanup.
"""

from __future__ import annotations

import argparse
from collections.abc import Mapping
import configparser
import fcntl
from fnmatch import fnmatchcase
import hashlib
import json
import os
from pathlib import Path
import platform
import re
import shlex
import shutil
import stat
import subprocess
import sys
import tempfile
from typing import Any

# The committed gate source pair: the paths whose presence at the base makes
# the pre-commit gate run from the protected committed tree (pre-push names its
# own hook). The loader follows pre-commit because it provisions that gate's
# suites; tests/test-self-host-markers.sh pins every copy (wv-225efc).
SELF_HOST_MARKERS = frozenset({"scripts/hooks/pre-commit-weave.sh", "scripts/wv"})


class SuiteError(Exception):
    """Required snapshot or provisioning input could not be established."""


def digest(path: Path) -> str:
    """Hash actual bytes rather than accepting a declared digest.

    Read in chunks, not hashlib.file_digest: that is 3.11+, and a hook on macOS
    can run /usr/bin/python3, which is 3.9 (wv-1d6c1e).
    """
    sha = hashlib.sha256()
    with path.open("rb") as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b""):
            sha.update(chunk)
    return sha.hexdigest()


_MODERN_BASH: dict[tuple[str, str], str] = {}


def modern_bash(env: dict[str, str] | None = None) -> str:
    """The one bash>=4 every shell this backend starts runs under (wv-f7fe9f).

    A hook re-execs into bash>=4 (scripts/lib/wv-bash-guard.sh), but a bare
    'bash' here resolves on PATH, and on macOS /bin/bash is 3.2. Same search
    order as the guard, PATH's bash first; refuse by name when none is found.
    """
    source: Mapping[str, str] = os.environ if env is None else env
    path = source.get("PATH", "")
    key = (path, source.get("WV_BASH", ""))
    too_old = source.get("WV_TEST_MODE") == "1" and source.get("WV_TEST_BASH_TOO_OLD") == "1"
    if not too_old and key in _MODERN_BASH:
        return _MODERN_BASH[key]
    candidates = [source.get("WV_BASH", ""), shutil.which("bash", path=path) or "",
                  "/opt/homebrew/bin/bash", "/usr/local/bin/bash", "/usr/bin/bash", "/bin/bash"]
    for candidate in dict.fromkeys(filter(None, candidates)):
        if too_old or not os.access(candidate, os.X_OK):
            continue
        major = subprocess.run([candidate, "-c", 'echo "${BASH_VERSINFO[0]}"'], check=False,
                               stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True).stdout.strip()
        if major.isdigit() and int(major) >= 4:
            _MODERN_BASH[key] = candidate
            return candidate
    raise SuiteError("no bash 4 or newer (WV_BASH, PATH, /opt/homebrew/bin, /usr/local/bin, /usr/bin, /bin); "
                     "on macOS /bin/bash is 3.2: install a newer one (brew install bash) or set WV_BASH to it")


def with_bash(argv: list[str], env: dict[str, str] | None = None) -> list[str]:
    """Bind a leading bare 'bash' in protected argv to the modern bash."""
    return [modern_bash(env), *argv[1:]] if argv and argv[0] == "bash" else list(argv)


def run(command: list[str], cwd: Path, env: dict[str, str], *, capture: bool = False) -> str:
    """Run a prerequisite, preserving its failure as a gate refusal."""
    result = subprocess.run(command, cwd=cwd, env=env, check=False, text=True,
                            stdout=subprocess.PIPE if capture else None)
    if result.returncode:
        raise SuiteError(f"{command[0]} exited {result.returncode}: {' '.join(command[1:])}")
    return result.stdout.strip() if capture else ""


def private_values(paths: list[str], work: Path) -> dict[str, str]:
    """The variables the backend itself gives every frozen suite."""
    return {
        "PATH": os.pathsep.join(paths), "HOME": str(work / "home"),
        "XDG_CONFIG_HOME": str(work / "config"), "XDG_CACHE_HOME": str(work / "cache"),
        "TMPDIR": str(work / "tmp"),
        "GIT_CONFIG_COUNT": "1", "GIT_CONFIG_KEY_0": "core.hooksPath",
        "GIT_CONFIG_VALUE_0": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1",
        "GIT_CONFIG_GLOBAL": "/dev/null",
        "GIT_CEILING_DIRECTORIES": str(work),
        "WV_TEST_MODE": "1",
        "WV_TEST_HOT_ZONE_ROOT": str(work / "hotzones"),
        "WV_CONFIG_DIR": str(work / "weave-config"),
        "WV_TEST_SUITE": "1", "WV_CALL_SOURCE": "test",
    }


# Passed to a suite but never hashed: each changes between a plan and its run
# without changing a result. MANPATH: macOS rewrites it between the hook's plan
# and the suite's re-description (Mac run 44910307265; Apple's /usr/bin shims
# inject variables into children), and it reaches only man(1) (wv-fec472).
VOLATILE_ENV = frozenset({"_", "PWD", "OLDPWD", "SHLVL", "MANPATH", "WV_GATE_ID", "WV_GATE_PHASE",
                          "WV_GATE_EXECUTION_MODE", "WV_GATE_TREE", "WV_GATE_BASE", "WV_GATE_POOL_TAG"})
# What a strict environment (an environment `keep` list) keeps without a
# declaration: the backend's own variables, the volatile ones, and the two the
# gate worker sets for every suite (wv-gate-pool.sh _pc_suite_worker).
ENGINE_ENV = frozenset(private_values([], Path())) | VOLATILE_ENV | {"WV_GATE_CONTEXT", "PYTHONDONTWRITEBYTECODE"}


def private_environment(repo: Path, work: Path) -> dict[str, str]:
    """Own Git, graph and filesystem state; toolchain settings belong to policy."""
    env = dict(os.environ)
    for key in list(env):
        if key.startswith("GIT_"):
            env.pop(key)
    for key in ("WV_DB", "WV_HOT_ZONE", "WV_PROJECT_DIR", "WEAVE_DIR",
                "WV_CONFIG_DIR", "WV_CALL_LOG", "WV_LIB_DIR", "WV_CLI"):
        env.pop(key, None)
    paths = []
    for entry in os.get_exec_path():
        path = Path(entry).resolve()
        if not path.is_relative_to(repo):
            paths.append(str(path))
    env.update(private_values(paths, work))
    for name in ("home", "config", "cache", "tmp", "weave-config"):
        (work / name).mkdir()
    return env


def compatibility(path: Path | None) -> tuple[dict[str, Any], str]:
    """Interpret old tokens using trusted data, never candidate defaults."""
    source = path or Path(__file__).with_name("wv-gate-provision.json")
    raw = source.read_bytes()
    document = json.loads(raw, object_pairs_hook=declaration_object)
    if "compatibility" not in document and path is not None:
        source = Path(__file__).with_name("wv-gate-provision.json")
        raw = source.read_bytes()
        document = json.loads(raw, object_pairs_hook=declaration_object)
    catalog = declaration_fields(document["compatibility"],
                                 {"tools", "environment", "commands", "recipes", "executors"}, "compatibility catalog")
    declaration_list(catalog["tools"], "compatibility tools")
    if not isinstance(catalog["recipes"], dict) or not isinstance(catalog["executors"], dict):
        raise SuiteError("compatibility recipes and executors must be objects")
    for recipe in catalog["recipes"].values():
        generic_recipe(recipe)
    for spec in catalog["executors"].values():
        declaration_fields(spec, {"requires", "run"}, "compatibility executor")
        declaration_list(spec["requires"], "compatibility executor prerequisites")
        declaration_list(spec["run"], "compatibility executor argv")
    command_policy(catalog["commands"])
    environment_policy(catalog["environment"])
    return catalog, hashlib.sha256(raw).hexdigest()


def policy_for(path: Path | None, suite: str, document: dict[str, Any] | None = None) -> dict[str, Any]:
    """Normalize installed legacy policy or select an already normalized suite."""
    if document is not None:
        return dict(document["suites"][suite])
    policy: dict[str, Any] = {"version": 1, "default": {}}
    if path:
        policy = json.loads(path.read_text(), object_pairs_hook=declaration_object)
    if policy.get("version") != 1:
        raise SuiteError("unsupported suite provisioning policy version")
    catalog, catalog_hash = compatibility(path)
    merged: dict[str, Any] = {"tools": catalog["tools"], "dependencies": [], "artifacts": []}
    for entry in (policy["default"], policy.get("suites", {}).get(suite, {})):
        for key in ("tools", "dependencies", "artifacts"):
            merged[key] = sorted(set(merged[key] + declaration_list(entry.get(key, []), key)))
        for key in ("executor", "history"):
            if key in entry:
                merged[key] = entry[key]
    result = legacy_suite(merged, suite, catalog, catalog_hash)
    # Declared on the suite itself, not inherited from the default (key v2).
    result["history_declared"] = "history" in policy.get("suites", {}).get(suite, {})
    return result


def legacy_suite(entry: dict[str, Any], suite: str, catalog: dict[str, Any], catalog_hash: str) -> dict[str, Any]:
    """Old declarations select opaque catalog records, not engine branches."""
    tools = sorted(set(catalog["tools"] + entry.get("tools", [])))
    names = sorted(set(entry.get("dependencies", []))) + sorted(set(entry.get("artifacts", [])))
    recipes = []
    for name in names:
        if name not in catalog["recipes"]:
            raise SuiteError(f"unsupported dependency declaration: {name}")
        recipe = catalog["recipes"][name]
        if not set(recipe.get("tools", [])).issubset(tools):
            raise SuiteError(f"dependency {name} has undeclared toolchain inputs")
        if not set(recipe.get("requires", [])).issubset(names[:names.index(name)]):
            raise SuiteError(f"unsupported artifact declaration: {name}; missing prerequisite")
        recipes.append(dict(recipe))
    executor = entry.get("executor", "bash")
    if executor not in catalog["executors"]:
        raise SuiteError(f"unsupported suite executor {executor}")
    spec = catalog["executors"][executor]
    if not set(spec["requires"]).issubset(names):
        raise SuiteError(f"{executor} executor requires declared private dependencies")
    history = entry.get("history", "base")
    if history not in ("base", "none"):
        raise SuiteError(f"unsupported history declaration for {suite}")
    return {"tools": tools, "recipes": recipes, "executor": spec["run"], "history": history,
            "environment": catalog["environment"], "commands": catalog["commands"], "catalog_sha256": catalog_hash}


def tool_identity(name: str, env: dict[str, str], cwd: Path) -> dict[str, str]:
    """Host toolchains are explicit residual inputs: resolved bytes and version."""
    # bash is the binary the suite runs under, not whichever is first on PATH.
    executable = modern_bash(env) if name == "bash" else shutil.which(name, path=env["PATH"])
    if executable is None:
        raise SuiteError(f"required toolchain {name} is missing")
    path = Path(executable).resolve()
    version = subprocess.run([executable, "--version"], cwd=cwd, env=env, check=False,
                             stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    return {"path": str(path), "sha256": digest(path),
            "version": version.stdout.strip(), "version_exit": str(version.returncode)}


def tree_entries(repo: Path, tree: str, env: dict[str, str]) -> dict[str, str]:
    """Acquire modes and objects from immutable trees, including graph inputs."""
    result = subprocess.run(["git", "ls-tree", "-rz", tree], cwd=repo, env=env,
                            check=True, stdout=subprocess.PIPE)
    entries = {}
    for entry in result.stdout.split(b"\0"):
        if entry:
            metadata, path = entry.split(b"\t", 1)
            entries[os.fsdecode(path)] = metadata.decode()
    return entries


def declaration_fields(value: Any, allowed: set[str], label: str) -> dict[str, Any]:
    """Reject unsupported schema fields rather than pretending to execute them."""
    if not isinstance(value, dict) or set(value) - allowed:
        raise SuiteError(f"invalid {label}: expected only {sorted(allowed)}")
    return value


def declaration_list(value: Any, label: str) -> list[str]:
    """Declarations contain names, not shell strings or implicit conversions."""
    if not isinstance(value, list) or not all(isinstance(item, str) and item for item in value):
        raise SuiteError(f"invalid {label}: expected a list of nonempty strings")
    return value


def declaration_object(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    """Duplicate JSON keys cannot ambiguously establish policy or adoption."""
    result: dict[str, Any] = {}
    for key, value in pairs:
        if key in result:
            raise SuiteError(f"duplicate declaration key: {key}")
        result[key] = value
    return result


def string_map(value: Any, label: str) -> dict[str, str]:
    """Environment and command declarations do not coerce JSON values."""
    if not isinstance(value, dict) or not all(isinstance(k, str) and k and isinstance(v, str)
                                              for k, v in value.items()):
        raise SuiteError(f"invalid {label}: expected string mappings")
    return value


def environment_policy(value: Any) -> dict[str, Any]:
    """Toolchain isolation settings are explicit protected data."""
    value = declaration_fields(value, {"unset", "keep", "set", "inherit", "path_markers"}, "environment")
    for field in ("unset", "keep", "path_markers"):
        declaration_list(value.get(field, []), f"environment {field}")
    for field in ("set", "inherit"):
        string_map(value.get(field, {}), f"environment {field}")
    return value


def relative_path(value: Any, label: str, *, dot: bool = False) -> str:
    """Declared source paths cannot escape or alias the frozen root."""
    if not isinstance(value, str) or not value:
        raise SuiteError(f"{label} must be a repository-relative path")
    if value == "." and dot:
        return value
    if (Path(value).is_absolute() or "\\" in value
            or any(part in ("", ".", "..") for part in value.split("/"))
            or any(ord(char) < 32 for char in value)):
        raise SuiteError(f"{label} must be a repository-relative path")
    return value


def command_policy(value: Any) -> dict[str, str]:
    """Only named, relative source commands may be exposed on PATH."""
    aliases = string_map(value, "commands")
    for name, path in aliases.items():
        relative_path(name, "command name")
        if "/" in name:
            raise SuiteError("command name must not contain a directory")
        relative_path(path, "command source")
    return aliases


def generic_recipe(value: Any) -> dict[str, Any]:
    """Validate generic commands without choosing a language or build system."""
    value = declaration_fields(value,
                               {"tools", "inputs", "run", "cwd", "env", "outputs", "provides", "requires",
                                "resolution", "fetch"}, "recipe")
    for field in ("tools", "inputs", "outputs", "requires"):
        declaration_list(value.get(field, []), f"recipe {field}")
    for path in value.get("inputs", []):
        relative_path(path, "recipe input")
    for field in ("env", "provides"):
        string_map(value.get(field, {}), f"recipe {field}")
    commands = value.get("run")
    if not isinstance(commands, list) or not commands:
        raise SuiteError("recipe run requires nonempty argv")
    for argv in [commands] if isinstance(commands[0], str) else commands:
        if not declaration_list(argv, "recipe argv"):
            raise SuiteError("recipe run requires nonempty argv")
    for path in [value.get("cwd", "."), *value.get("outputs", [])]:
        relative_path(path, "recipe cwd/output", dot=True)
    if "resolution" in value:
        relative_path(value["resolution"], "captured resolution")
        if not value.get("outputs"):
            raise SuiteError("a captured resolution requires installed outputs")
    if "fetch" in value:
        argv = declaration_list(value["fetch"], "artifact fetch argv")
        if "resolution" not in value or not any("{artifact}" in arg for arg in argv):
            raise SuiteError("artifact fetch requires a resolution and an {artifact} destination")
    return value


def declaration_policy(document: Any, catalog_path: Path | None = None) -> dict[str, Any]:
    """Old and generic protected declarations converge on the same executor."""
    document = declaration_fields(document,
                                  {"version", "recipes", "suites", "default", "environment", "commands", "tools"},
                                  "declaration")
    if (not isinstance(document.get("version"), int) or document["version"] not in (2, 3)
            or document.get("default", {"mode": "checkout"}) != {"mode": "checkout"}):
        raise SuiteError("unsupported declaration version or default mode")
    legacy = document["version"] == 2
    if legacy and set(document) & {"environment", "commands", "tools"}:
        raise SuiteError("unsupported legacy declaration fields")
    catalog: dict[str, Any] = {}
    catalog_hash = ""
    if legacy:
        catalog, catalog_hash = compatibility(catalog_path)
    settings = environment_policy(document.get("environment", {}))
    shared_tools = declaration_list(document.get("tools", []), "declaration tools")
    aliases = command_policy(document.get("commands", {}))
    recipes = document.get("recipes")
    suites = document.get("suites")
    if not isinstance(recipes, dict) or not isinstance(suites, dict):
        raise SuiteError("declaration requires recipe and suite objects")
    for name, recipe in recipes.items():
        if legacy:
            declaration_fields(recipe, {"tools", "dependencies", "artifacts"}, f"recipe {name}")
            for field, values in recipe.items():
                declaration_list(values, f"recipe {name} {field}")
            legacy_suite(dict(recipe, artifacts=[]), "", catalog, catalog_hash)
            if any(label not in catalog["recipes"] for label in recipe.get("artifacts", [])):
                raise SuiteError(f"unsupported artifact declaration in recipe {name}")
        else:
            generic_recipe(recipe)
    policy: dict[str, Any] = {"suites": {}}
    for suite, raw in suites.items():
        relative_path(suite, "suite")
        entry = declaration_fields(raw, {"tools", "recipes", "executor", "history"}, f"suite {suite}")
        expanded: dict[str, Any] = {"tools": declaration_list(entry.get("tools", []), f"suite {suite} tools"),
                                    "dependencies": [], "artifacts": []}
        for name in declaration_list(entry.get("recipes", []), f"suite {suite} recipes"):
            if name not in recipes:
                raise SuiteError(f"suite {suite} names missing recipe {name}")
            if legacy:
                for field in ("tools", "dependencies", "artifacts"):
                    expanded[field] += recipes[name].get(field, [])
            else:
                expanded["tools"] += recipes[name].get("tools", [])
        expanded["executor"] = entry.get("executor", "bash" if legacy else [])
        expanded["history"] = entry.get("history", "base")
        if expanded["history"] not in ("base", "none"):
            raise SuiteError(f"unsupported history declaration for {suite}")
        if legacy:
            policy["suites"][suite] = legacy_suite(expanded, suite, catalog, catalog_hash)
            policy["suites"][suite]["history_declared"] = "history" in entry
        else:
            declaration_list(expanded["executor"], "suite executor")
            selected = entry.get("recipes", [])
            for index, name in enumerate(selected):
                if not set(recipes[name].get("requires", [])).issubset(selected[:index]):
                    raise SuiteError(f"recipe {name} requires an earlier selected recipe")
            policy["suites"][suite] = {"tools": sorted(set(["bash", "git"] + shared_tools + expanded["tools"])),
                "recipes": [recipes[name] for name in selected], "executor": expanded["executor"],
                "history": expanded["history"], "history_declared": "history" in entry,
                "environment": settings, "commands": aliases}
    return policy


def read_declaration(repo: Path, revision: str, env: dict[str, str],
                     catalog_path: Path | None = None) -> tuple[str | None, dict[str, Any] | None]:
    """Only immutable regular blobs can declare adoption; broken is not absent."""
    entry = run(["git", "ls-tree", revision, "--", ".weave/gate-provision.json"],
                repo, env, capture=True)
    if not entry:
        return None, None
    entry = entry.split("\t", 1)[0]
    if not entry.startswith(("100644 blob ", "100755 blob ")):
        raise SuiteError("provisioning declaration is not a regular file")
    document = json.loads(run(["git", "cat-file", "blob", entry.split()[-1]], repo, env, capture=True),
                          object_pairs_hook=declaration_object)
    return entry, declaration_policy(document, catalog_path)


def retirement_refusal(code: int, removed: list[str], template: str) -> str:
    """Say what an unadmitted removal of adopted suites needs (wv-cc36c7).

    The refusal used to print the internal check's shell script. A consumer
    could not tell that a record admits the removal, where it goes, or what it
    must say; the record is printed here with the exact bytes it must name.
    """
    what = ("stops declaring " + ", ".join(removed)) if removed else "removes .weave/gate-provision.json"
    if code == 3:
        return (f"this commit {what}; a retirement record matches, but its one use cannot be "
                "established in a shallow or partial clone: fetch complete history and commit again")
    if code != 1:
        return f"this commit {what}, and the gate could not establish whether a retirement record admits it"
    return (f"this commit {what}, which adopted suites cannot do silently (transition rule 4). "
            "Commit a retirement record under .weave/gate-repairs/ first, on its own, then commit this "
            "change; the record admits these exact bytes once. Fill in reason and verification:\n" + template)


def declaration_plan(repo: Path, tree: str, base: str | None, env: dict[str, str],
                     catalog_path: Path | None = None) -> dict[str, Any]:
    """Validate both sides before selecting per-suite mode from the base alone."""
    env = dict(env, GIT_NO_REPLACE_OBJECTS="1")
    baseline = base or run(["git", "hash-object", "-t", "tree", "/dev/null"], repo, env, capture=True)
    old_entry, old = read_declaration(repo, baseline, env, catalog_path)
    _, candidate = read_declaration(repo, tree, env, catalog_path)
    removed: set[str] = set()
    if old is not None:
        removed.update(old["suites"])
    if candidate is not None:
        removed.difference_update(candidate["suites"])
    if old and (candidate is None or removed):
        # Use the existing exact-byte, mode-bound, one-use history check;
        # staged records, shallow history and replay cannot admit removal.
        library = Path(__file__).resolve().parent
        checked = subprocess.run([modern_bash(env), "-c", '''
source "$1/wv-gate-snapshot.sh" || exit 2
source "$1/wv-gate-lanes.sh" || exit 2
WV_GATE_TREE=$2 WV_GATE_BASE=$3
gate_repair_record .weave/gate-provision.json retirement >/dev/null; rc=$?
[ "$rc" -ne 1 ] || _gate_repair_template .weave/gate-provision.json retirement
exit "$rc"
''', "provision-retirement", str(library), tree, baseline], cwd=repo, env=env, check=False, text=True,
            stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        if checked.returncode:
            raise SuiteError(retirement_refusal(checked.returncode, sorted(removed) if candidate else [],
                                                checked.stdout.strip()))
    # Committed gate source, by the hooks' K1 test (wv-9da519): the hook AND
    # scripts/wv. A consumer that vendors the hook sources has no scripts/wv
    # and runs its suites in checkout mode (wv-981f92).
    legacy = old is None and SELF_HOST_MARKERS <= tree_entries(repo, baseline, env).keys()
    if legacy and run(["git", "log", "-1", "--format=%H", baseline, "--", ".weave/gate-provision.json"],
                      repo, env, capture=True):
        legacy = False  # A retired declaration must not resurrect installed defaults.
    if legacy and run(["git", "rev-parse", "--is-shallow-repository"], repo, env, capture=True) == "true":
        raise SuiteError("shallow history cannot establish legacy bootstrap eligibility; fetch complete history")
    return {"default_mode": "frozen" if legacy else "checkout", "policy": old,
            "declaration": old_entry}


def selected_policy(args: argparse.Namespace, suite: str) -> tuple[str, dict[str, Any]]:
    """Installed defaults apply only to the legacy self-host bootstrap."""
    if args.mode != "auto":
        return args.mode, policy_for(args.policy, suite)
    document = args.declaration["policy"]
    if document is not None:
        if suite in document["suites"]:
            return "frozen", policy_for(None, suite, document)
        return "checkout", {}
    mode = args.declaration["default_mode"]
    return mode, policy_for(args.policy, suite) if mode == "frozen" else {}


def frozen_maps(repo: Path, revisions: list[str],
                env: dict[str, str]) -> list[tuple[str | None, configparser.ConfigParser]]:
    """Read and validate the candidate and baseline routing declarations."""
    maps = []
    for revision in dict.fromkeys(revisions):
        listing = tree_entries(repo, revision, env)
        entry = listing.get(".weave/test-map.conf")
        conf = configparser.ConfigParser(interpolation=None, strict=False, allow_no_value=True, delimiters=("=",))
        conf.optionxform = lambda optionstr: optionstr
        if entry:
            if not entry.startswith(("100644 blob ", "100755 blob ")):
                raise SuiteError("frozen test map is not a regular file")
            conf.read_string(run(["git", "cat-file", "blob", entry.split()[-1]], repo, env, capture=True))
        maps.append((entry, conf))
    return maps


def routed_inputs(repo: Path, tree: str, base: str, changed: set[str],
                  env: dict[str, str], work: Path) -> dict[str, set[str]]:
    """Route frozen paths with the gate's existing suite router: {suite: paths}.

    Key v2 asks it about every path of the tree outside graph state, to test
    whether a declared scope covers every route to its suite.
    """
    routed: dict[str, set[str]] = {}
    if changed:
        if any("\n" in path for path in changed):
            raise SuiteError("the reuse route table cannot represent a newline in an input path")
        # Use the gate's existing router, including scanners, defaults and
        # naming rules. Do not implement a second, narrower routing algorithm.
        scripts = Path(__file__).resolve().parents[1]
        route_text = run([modern_bash(env), "-c", '''
source "$1/cmd/wv-cmd-graph.sh" || exit
REPO_ROOT=$2 WEAVE_DIR=$5
_IMPACT_MAP_REVS=("$3" "$4")
shift 5
_impact_suites_for_files --routes "$@"
''', "snapshot-routes", str(scripts), str(repo), tree, base, str(work / "routing"), *sorted(changed)],
                         repo, env, capture=True)
        for line in route_text.splitlines():
            path, suite = line.rsplit("\t", 1)
            if path not in changed:
                raise SuiteError("router returned an input outside the frozen change set")
            routed.setdefault(suite, set()).add(path)
    return routed


# The graph's operational state (wv-checkpoint-ci.sh WV_GRAPH_STATE_PATHS):
# a sync commit changes only these. A suite's key holds them only when the
# suite reads them; configuration under .weave/ (the map, provisioning) stays.
GRAPH_STATE_PATHS = (".weave/state.sql", ".weave/nodes.jsonl", ".weave/edges.jsonl", ".weave/deltas",
                     ".weave/trails.md", ".weave/breadcrumbs.md", ".weave/runtime.md",
                     ".weave/quality-adjudications.jsonl")
# Conservative readers, matched in the suite and every tests/ file it names.
# Each fails wide: a match keeps the base commit, or graph state, in the key.
HISTORY_READ = re.compile(
    r'gate-base\.sh|WV_GATE_BASE|\bgit\b[^\n]*\b(log|rev-list|merge-base|blame|describe|reflog|show-branch'
    r'|cherry)\b|HEAD[~^]|HEAD:|@\{u\}|\bgit\b[^\n]*\bdiff\b[^\n]*HEAD|git -C "?\$\{?(ROOT|REPO_ROOT|REPO)\b')
GRAPH_READ = re.compile(
    r'\.weave/(state\.sql|nodes\.jsonl|edges\.jsonl|deltas|trails\.md|breadcrumbs\.md|runtime\.md'
    r'|quality-adjudications\.jsonl)|(\bcd|WV_PROJECT_DIR=|-C) *"?\$\{?(ROOT|REPO_ROOT)\}?"?(\s|;|\)|$)')
# A frozen suite runs inside the snapshot with no WV_HOT_ZONE, WV_DB or
# WV_PROJECT_DIR (private_environment), so a bare wv call there resolves the
# snapshot as its project and may load its graph state without naming it. A
# suite that invokes wv reads graph state unless it isolates its own graph.
WV_CALL = re.compile(r'(^|[\s;|&(`$])("?\$\{?WV\}?"?|wv|"?\$\{?ROOT\}?/scripts/wv"?|\./scripts/wv)\s+[a-z]',
                     re.MULTILINE)
WV_ISOLATED = re.compile(r'WV_HOT_ZONE=|WV_DB=|export WV_HOT_ZONE|fixtures/|lib/wv-test-env|setup\.sh')
NAMED_TESTS_FILE = re.compile(r'tests/[A-Za-z0-9_./-]+\.(?:sh|py|bash)')


def is_graph_state(path: str) -> bool:
    """Whether a path is the graph's operational state, not configuration."""
    return any(path == prefix or path.startswith(prefix + "/") for prefix in GRAPH_STATE_PATHS)


def tree_digest(entries: dict[str, str], graph_state: bool) -> str:
    """One digest of every tree entry, with or without graph state."""
    hasher = hashlib.sha256()
    for path in sorted(entries):
        if graph_state or not is_graph_state(path):
            hasher.update(f"{path}\0{entries[path]}\n".encode())
    return hasher.hexdigest()


def suite_reads(repo: Path, suite: str, entries: dict[str, str], env: dict[str, str]) -> tuple[bool, bool]:
    """Whether the suite, or a tests/ file it names, reads history or graph state.

    Read from the frozen tree's blobs. A suite the tree lacks or cannot be read
    counts as reading both.
    """
    entry = entries.get(suite)
    if not entry:
        return True, True
    texts = [run(["git", "cat-file", "blob", entry.split()[-1]], repo, env, capture=True)]
    for named in sorted(set(NAMED_TESTS_FILE.findall(texts[0])) - {suite}):
        if named in entries:
            texts.append(run(["git", "cat-file", "blob", entries[named].split()[-1]], repo, env, capture=True))
    text = "\n".join(texts)
    graph = bool(GRAPH_READ.search(text)) or (bool(WV_CALL.search(text)) and not WV_ISOLATED.search(text))
    return bool(HISTORY_READ.search(text)), graph


def _covered(path: str, scopes: list[list[str]]) -> bool:
    return any(fnmatchcase(path, glob) or (glob.endswith("/") and path.startswith(glob)) or path == glob
               for scope in scopes for glob in scope)


def declared_scope(suite: str, maps: list[tuple[str | None, configparser.ConfigParser]]) -> list[list[str]]:
    """The suite's [inputs] globs in each frozen map; empty when it declares none."""
    return [(conf.get("inputs", suite) or "").split() for _, conf in maps
            if conf.has_option("inputs", suite) and conf.get("inputs", suite) is not None]


def input_scope(suite: str, entries: dict[str, str], maps: list[tuple[str | None, configparser.ConfigParser]],
                routed: dict[str, set[str]]) -> set[str] | None:
    """The tree paths a complete declared [inputs] scope covers, or None for the whole tree.

    A scope is complete only when it covers every path the gate's router
    routes to the suite, scanners and defaults included; the router is asked,
    not re-implemented. A route outside the scope would enter the key only
    while it changed, which is unsound once that change is committed.
    """
    scopes = declared_scope(suite, maps)
    # The suite's own file routes to it and is always an input; it needs no cover.
    if not scopes or not all(_covered(path, scopes) for path in routed.get(suite, set()) - {suite}):
        return None
    return {path for path in entries if _covered(path, scopes)}

def recipe_inputs(policy: dict[str, Any], entries: dict[str, str]) -> set[str]:
    """Every declared pattern must acquire regular blobs from the frozen tree."""
    paths: set[str] = set()
    for recipe in policy["recipes"]:
        patterns = recipe.get("inputs", []) + ([recipe["resolution"]] if "resolution" in recipe else [])
        for pattern in patterns:
            matched = {path for path in entries if fnmatchcase(path, pattern)}
            if not matched:
                raise SuiteError(f"missing frozen recipe input: {pattern}")
            if any(not entries[path].startswith(("100644 blob ", "100755 blob ")) for path in matched):
                raise SuiteError(f"recipe input is not a regular frozen blob: {pattern}")
            paths.update(matched)
    return paths


def substitute(value: str, root: Path, work: Path) -> str:
    """Replace only owned path tokens; ordinary command syntax stays literal."""
    for name, path in {"work": root, "env": work / "env", "cache": work / "cache"}.items():
        value = value.replace("{" + name + "}", str(path))
    return value


def configured_environment(policy: dict[str, Any], env: dict[str, str], root: Path, work: Path) -> dict[str, str]:
    """Apply protected environment data identically during planning and execution.

    With a `keep` list the environment is strict (L1, owner ruling 3 on
    wv-4a6d5e): a suite sees only the kept patterns, the engine's own
    variables and the declared set/inherit ones, so no undeclared variable
    can change a result without changing the key. Without one, every
    inherited variable passes and is hashed, as before.
    """
    result = dict(env)
    config = policy["environment"]
    keep = config.get("keep")
    for key in list(result):
        if any(fnmatchcase(key, pattern) for pattern in config.get("unset", [])):
            del result[key]
        elif keep is not None and key not in ENGINE_ENV and not any(
                fnmatchcase(key, pattern) for pattern in keep):
            del result[key]
    markers = config.get("path_markers", [])
    result["PATH"] = os.pathsep.join(path for path in result["PATH"].split(os.pathsep)
                                    if not any((Path(path).parent / marker).exists() for marker in markers))
    for key, fallback in config.get("inherit", {}).items():
        result[key] = os.environ.get(key, os.path.expanduser(fallback))
    result.update({key: substitute(value, root, work) for key, value in config.get("set", {}).items()})
    return result


def invoking_digests(paths: list[str], scripts: Path, entries: dict[str, str],
                     authority_entries: dict[str, str], lane_path: str | None,
                     authority: str) -> dict[str, Any]:
    """Key each invoking file as the code this pass runs has it.

    A scripts/ file is hashed from the running copy. A file outside scripts/
    is never in that copy: it is read from the tree whose copy this pass uses,
    the candidate's for the lane judging that file and the authority's
    otherwise, and a declared file that tree lacks refuses the plan rather
    than keying as absent in both passes (wv-f098ab).
    """
    invoking: dict[str, Any] = {}
    for path in paths:
        if path.startswith("scripts/"):
            actual = scripts / path.removeprefix("scripts/")
            invoking[path] = digest(actual) if actual.is_file() else None
        elif path == lane_path:
            entry = entries.get(path)
            invoking[path] = {"tree_entry": entry} if entry else {"deleted_in": "candidate"}
        elif path in authority_entries:
            invoking[path] = {"tree_entry": authority_entries[path]}
        else:
            raise SuiteError(f"invoking file {path} is declared by the gate role contract but absent "
                             f"from the authority tree {authority}")
    return invoking


def describe(args: argparse.Namespace, env: dict[str, str], work: Path) -> dict[str, Any]:
    """Freeze a reuse plan before installing anything; legacy keys cannot match.

    Key v2 (L1, decision wv-bc53ce): a suite is keyed by the content of its
    whole input set in the frozen tree, by blob id, never by the base commit
    or by which paths changed, so the same inputs give the same key at any
    base. The input set is a declared [inputs] scope that covers every route
    to the suite, else the whole tree; graph state only for a suite that
    reads it. History (the base commit) is in the key only for a suite that
    reads it, declares it, or runs under an executor whose reads cannot be
    scanned. How suites run is keyed by the invoking files, the backend, the
    policy, the tools and the environment.
    """
    repo = args.repo.resolve()
    tree = run(["git", "rev-parse", f"{args.tree}^{{tree}}"], repo, env, capture=True)
    authority = args.authority or args.base or tree
    base = args.base or run(["git", "hash-object", "-t", "tree", "/dev/null"], repo, env, capture=True)
    entries = tree_entries(repo, tree, env)
    maps = frozen_maps(repo, [tree, base], env)
    authority_entries = tree_entries(repo, authority, env)
    roles_entry = authority_entries.get("scripts/hooks/gate-roles.json")
    roles: dict[str, list[str]] = {"enforcement": ["scripts/"], "invoking": []}
    if roles_entry:
        roles = json.loads(run(["git", "cat-file", "blob", roles_entry.split()[-1]], repo, env, capture=True))
    scripts = Path(__file__).resolve().parents[1]
    whole = {graph: tree_digest(entries, graph) for graph in (False, True)}
    # The router runs only when a selected suite declares a scope to test.
    routed: dict[str, set[str]] = {}
    if any(declared_scope(suite, maps) for suite in args.command):
        routed = routed_inputs(repo, tree, base, {path for path in entries if not is_graph_state(path)}, env, work)
    invoking = invoking_digests(roles["invoking"], scripts, entries, authority_entries,
                                args.lane_path, authority)
    common = {"execution_mode": "frozen", "maps": [entry for entry, _ in maps], "invoking": invoking,
              "router_sha256": digest(scripts / "cmd/wv-cmd-graph.sh"),
              "backend": digest(Path(__file__)), "platform": [platform.system(), platform.machine()],
              "context": os.environ.get("WV_GATE_CONTEXT", "precommit")}
    plans: dict[str, Any] = {}
    for suite in args.command:
        mode, policy = selected_policy(args, suite)
        if mode == "checkout":
            plans[suite] = {"key": None, "identity": {"execution_mode": "checkout"}}
            continue
        execution_env = configured_environment(policy, env, work / "tree", work)
        environment = {key: value.replace(str(work), "<private>")
                       for key, value in execution_env.items() if key not in VOLATILE_ENV}
        tools = {name: tool_identity(name, execution_env, work) for name in policy["tools"]}
        reads_history, reads_graph = suite_reads(repo, suite, entries, env)
        scope = input_scope(suite, entries, maps, routed)
        if scope is None:
            # The whole tree is one digest, not a listing: 25k entries per suite.
            inputs: dict[str, Any] = {"tree_sha256": whole[reads_graph], "graph_state": reads_graph}
            extra = {suite} | recipe_inputs(policy, entries)
            inputs["also"] = {path: entries.get(path) for path in sorted(extra)}
        else:
            paths = scope | {suite} | recipe_inputs(policy, entries)
            inputs = {path: entries.get(path) for path in sorted(paths)}
        keeps_history = policy["history"] == "base" and (
            policy.get("history_declared", False) or reads_history or bool(policy["executor"]))
        identity = dict(common, key_version=2, policy=policy, tools=tools,
                        environment_sha256=hashlib.sha256(json.dumps(environment, sort_keys=True).encode()).hexdigest(),
                        inputs=inputs, history=args.base if keeps_history else None,
                        timeout=args.timeout)
        if args.mode == "auto":
            identity["declaration"] = args.declaration["declaration"]
        key = "snapshot-v2:" + hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()
        # Per-variable digests sit beside the key, not in it: a plan-mismatch
        # refusal can name the variable without writing its value (wv-fec472).
        plans[suite] = {"key": key, "identity": identity, "environment": {
            name: hashlib.sha256(value.encode()).hexdigest()[:16] for name, value in sorted(environment.items())},
            "declaration": declaration_digest(suite, policy, maps)}
    return {"tree": tree, "base": args.base, "authority": authority, "suites": plans}


DECLARATION_DIGEST_VERSION = 1


def declaration_digest(suite: str, policy: dict[str, Any],
                       maps: list[tuple[str | None, configparser.ConfigParser]]) -> str:
    """The suite's own declaration, the namespace P3 revocations live under (wv-d16d45).

    Covers the suite's effective provisioning policy and its declared [inputs]
    patterns as written, or an explicit whole-tree default when it declares
    none. Never the provisioning file as a whole (another suite's edit must not
    release this suite's revocation), never the catalog digest every policy
    carries, and never the files the patterns currently match (a new file
    inside a declared directory is not a declaration change). Beside the key,
    not in it: adding it changes no key.
    """
    scopes = declared_scope(suite, maps)
    body = {"version": DECLARATION_DIGEST_VERSION, "suite": suite,
            "policy": {name: value for name, value in policy.items() if name != "catalog_sha256"},
            "inputs": sorted(sorted(scope) for scope in scopes) if scopes else "whole-tree"}
    digest_hex = hashlib.sha256(json.dumps(body, sort_keys=True).encode()).hexdigest()
    return f"declaration-v{DECLARATION_DIGEST_VERSION}:{digest_hex}"


def snapshot(repo: Path, tree: str, base: str | None, root: Path, env: dict[str, str]) -> None:
    """Use private Git metadata and a synthetic candidate with the original parent.

    Alternates read immutable Git history, not build outputs. All new objects,
    refs, index writes and checkout writes belong to this invocation. Remove
    the clone's remote so a suite cannot accidentally push to the source repo.
    """
    run(["git", "clone", "--quiet", "--shared", "--no-checkout", "--", str(repo), str(root)],
        root.parent, env)
    run(["git", "remote", "remove", "origin"], root, env)
    tree = run(["git", "rev-parse", "--verify", f"{tree}^{{tree}}"], root, env, capture=True)
    # Do not materialise an outbound tracked symlink, including one whose
    # intermediate components could redirect writes outside the snapshot.
    entries = subprocess.run(["git", "ls-tree", "-rz", tree], cwd=root, env=env,
                             check=True, stdout=subprocess.PIPE).stdout
    for entry in entries.split(b"\0"):
        if not entry:
            continue
        metadata, raw_path = entry.split(b"\t", 1)
        mode, _, blob = metadata.split()
        if mode == b"120000":
            target = run(["git", "cat-file", "blob", blob.decode()], root, env, capture=True)
            path = root / os.fsdecode(raw_path)
            if Path(target).is_absolute() or not (path.parent / target).resolve().is_relative_to(root):
                raise SuiteError(f"outbound source symlink: {os.fsdecode(raw_path)}")
    parent: list[str] = []
    if base:
        base = run(["git", "rev-parse", "--verify", f"{base}^{{commit}}"], root, env, capture=True)
        parent = ["-p", base]
    commit_env = dict(env, GIT_AUTHOR_NAME="Weave gate", GIT_COMMITTER_NAME="Weave gate",
                      GIT_AUTHOR_EMAIL="gate@example.invalid", GIT_COMMITTER_EMAIL="gate@example.invalid")
    commit = run(["git", "-c", "commit.gpgsign=false", "commit-tree", tree, *parent,
                  "-m", "Frozen gate candidate"], root, commit_env, capture=True)
    run(["git", "checkout", "--quiet", "--detach", commit], root, env)


def private_path(value: str, root: Path, work: Path) -> Path:
    """Cwd and output paths stay within the snapshot, private prefix or cache."""
    path = root / substitute(value, root, work)
    resolved = path.resolve()
    if not any(resolved.is_relative_to(boundary) for boundary in (root, work / "env", work / "cache")):
        raise SuiteError(f"recipe path escapes private roots: {value}")
    return path


def captured_artifacts(root: Path, recipe: dict[str, Any]) -> list[dict[str, str]]:
    """A frozen resolution names exact distribution bytes, not version ranges."""
    if "resolution" not in recipe:
        return []
    document = declaration_fields(json.loads((root / recipe["resolution"]).read_bytes(),
                                             object_pairs_hook=declaration_object),
                                  {"version", "artifacts"}, "captured resolution")
    if (not isinstance(document.get("version"), int) or isinstance(document["version"], bool)
            or document["version"] != 1
            or not isinstance(document.get("artifacts"), list) or not document["artifacts"]):
        raise SuiteError("captured resolution requires version 1 and nonempty artifacts")
    seen = set()
    artifacts = []
    for value in document["artifacts"]:
        entry = string_map(declaration_fields(value, {"path", "sha256", "source"}, "artifact"), "artifact")
        name = relative_path(entry.get("path"), "artifact filename")
        sha = entry.get("sha256", "")
        if "/" in name or name in seen or len(sha) != 64 or any(char not in "0123456789abcdef" for char in sha):
            raise SuiteError("artifact requires a unique filename and lowercase SHA-256")
        seen.add(name)
        artifacts.append(entry)
    return artifacts


def verify_artifact(path: Path, sha: str) -> None:
    """Never accept a link, missing bytes or a declared hash without reading."""
    if path.is_symlink() or not path.is_file() or digest(path) != sha:
        raise SuiteError(f"artifact hash mismatch: {path.name}")


def publish_artifact(cache: Path, artifact: dict[str, str], recipe: dict[str, Any],
                     cwd: Path, work: Path, env: dict[str, str]) -> None:
    """Populate a single locked digest, publishing only complete verified bytes."""
    sha = artifact["sha256"]
    target = cache / sha
    if target.exists() or target.is_symlink():
        verify_artifact(target, sha)
        return
    if not recipe.get("fetch") or not artifact.get("source"):
        raise SuiteError(f"artifact cache miss without acquisition: {sha}")
    with tempfile.TemporaryDirectory(prefix="acquire-", dir=work) as temporary:
        acquired = Path(temporary) / "artifact"
        argv = [substitute(arg, cwd, work).replace("{artifact}", str(acquired))
                .replace("{source}", artifact["source"]) for arg in recipe["fetch"]]
        run(argv, cwd, env)
        verify_artifact(acquired, sha)
        with tempfile.NamedTemporaryFile(prefix=".incoming-", dir=cache, delete=False) as stream:
            pending = Path(stream.name)
            try:
                with acquired.open("rb") as source:
                    shutil.copyfileobj(source, stream)
                stream.flush()
                os.fsync(stream.fileno())
                verify_artifact(pending, sha)
                pending.chmod(0o444)
                os.replace(pending, target)
            finally:
                pending.unlink(missing_ok=True)


def stage_artifacts(cache: Path, artifacts: list[dict[str, str]], recipe: dict[str, Any],
                    root: Path, work: Path, env: dict[str, str]) -> dict[str, str]:
    """Share immutable artifacts under a per-digest lock, never writable prefixes."""
    if not artifacts:
        return {}
    cache.mkdir(parents=True, mode=0o700, exist_ok=True)
    metadata = cache.lstat()
    if not stat.S_ISDIR(metadata.st_mode) or metadata.st_uid != os.geteuid() or metadata.st_mode & 0o022:
        raise SuiteError("artifact cache must be an owned directory without group/other writers")
    hashes = {}
    for artifact in artifacts:
        sha = artifact["sha256"]
        descriptor = os.open(cache / f".{sha}.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        with os.fdopen(descriptor, "rb+") as lock:
            metadata = os.fstat(lock.fileno())
            if not stat.S_ISREG(metadata.st_mode) or metadata.st_uid != os.geteuid() or metadata.st_mode & 0o022:
                raise SuiteError("artifact cache lock must be an owned regular file without other writers")
            fcntl.flock(lock, fcntl.LOCK_EX)
            publish_artifact(cache, artifact, recipe, root, work, env)
            private = private_path("{cache}/" + artifact["path"], root, work)
            if not private.exists() and not private.is_symlink():
                shutil.copyfile(cache / sha, private)
                private.chmod(0o400)
            verify_artifact(private, sha)
        hashes[artifact["path"]] = sha
    return hashes


def _output_entries(path: Path) -> list[Path]:
    """Every entry under PATH, sorted, as rglob("*") yields them.

    rglob walked past a directory it could not list, so the fingerprint left
    out whatever that directory held and a change there went unseen
    (wv-c6c7cf); this raises SuiteError instead. Symlinked directories are
    yielded, not entered.
    """
    def unlisted(exc: OSError) -> None:
        raise SuiteError(f"cannot list installed output {exc.filename}: {exc.strerror or exc}") from exc
    found: list[Path] = []
    for dirpath, dirnames, filenames in os.walk(path, onerror=unlisted):
        found.extend(Path(dirpath) / name for name in dirnames + filenames)
    return sorted(found)


def output_digest(path: Path) -> str:
    """Fingerprint installed bytes, link targets and permissions before the suite."""
    entries = []
    paths = [path, *_output_entries(path)] if path.is_dir() else [path]
    for item in paths:
        mode = item.lstat().st_mode
        if stat.S_ISLNK(mode):
            value = os.readlink(item)
        elif stat.S_ISREG(mode):
            value = digest(item)
        elif stat.S_ISDIR(mode):
            value = ""
        else:
            raise SuiteError(f"installed output is not a regular file, directory or link: {item}")
        entries.append([str(item.relative_to(path)), mode, value])
    return hashlib.sha256(json.dumps(sorted(entries), separators=(",", ":")).encode()).hexdigest()


def provision(root: Path, work: Path, policy: dict[str, Any], env: dict[str, str],
              cache: Path) -> tuple[dict[str, str], list[dict[str, Any]]]:
    """Run protected argv and verify all frozen recipe inputs after each step."""
    entries = tree_entries(root, "HEAD", env)
    inputs = {name: digest(root / name) for name in sorted(recipe_inputs(policy, entries))}
    receipts = []
    all_artifacts: dict[str, str] = {}
    for recipe in policy["recipes"]:
        cwd = private_path(recipe.get("cwd", "."), root, work)
        outputs = recipe.get("outputs", [])
        for output in outputs:
            if private_path(output, root, work).exists():
                raise SuiteError(f"recipe output already exists before provisioning: {output}")
        recipe_env = dict(env, **{key: substitute(value, root, work) for key, value in recipe.get("env", {}).items()})
        artifacts = stage_artifacts(cache, captured_artifacts(root, recipe), recipe, root, work, recipe_env)
        all_artifacts.update(artifacts)
        commands = recipe["run"]
        for argv in [commands] if isinstance(commands[0], str) else commands:
            verify_provision_inputs(root, work, inputs, all_artifacts)
            run(with_bash([substitute(value, root, work) for value in argv], recipe_env), cwd, recipe_env)
            verify_provision_inputs(root, work, inputs, all_artifacts)
        for output in outputs:
            if not private_path(output, root, work).exists():
                raise SuiteError(f"missing recipe output: {output}")
        if "resolution" in recipe:
            receipts.append({"resolution": {"path": recipe["resolution"], "sha256": inputs[recipe["resolution"]]},
                             "artifacts": artifacts, "outputs": outputs})
        for key, value in recipe.get("provides", {}).items():
            value = substitute(value, root, work)
            env[key] = value + os.pathsep + env["PATH"] if key == "PATH" else value
    for receipt in receipts:
        receipt["outputs"] = {value: output_digest(private_path(value, root, work)) for value in receipt["outputs"]}
    return inputs, receipts


def verify_provision_inputs(root: Path, work: Path, inputs: dict[str, str], artifacts: dict[str, str]) -> None:
    """Acquisition and installation cannot rewrite frozen inputs or private artifacts."""
    for name, original in inputs.items():
        if (not (root / name).is_file() or not (root / name).resolve().is_relative_to(root)
                or digest(root / name) != original):
            raise SuiteError(f"provisioning changed staged recipe input: {name}")
    for name, sha in artifacts.items():
        verify_artifact(work / "cache" / name, sha)


def execute(args: argparse.Namespace) -> int:
    """Prepare one execution boundary and return the suite's observable status."""
    repo = args.repo.resolve()
    if args.mode == "auto" or args.declarations:
        args.declaration = declaration_plan(repo, args.tree, args.base, dict(os.environ), args.policy)
    if args.declarations:
        print(json.dumps(args.declaration, sort_keys=True))
        return 0
    if args.work is None or args.provenance is None or not args.command:
        raise SuiteError("execution requires work, provenance and a suite")
    work = args.work.resolve()
    work.mkdir(exist_ok=False)
    mode, policy = selected_policy(args, args.command[0])
    if mode == "checkout" and not args.describe:
        if args.plan or (args.policy and args.mode != "auto"):
            raise SuiteError("checkout execution cannot use a frozen plan or provisioning policy")
        suite, *suite_args = args.command
        if Path(suite).is_absolute() or ".." in Path(suite).parts:
            raise SuiteError("suite must be a repository-relative path")
        identity = {"execution_mode": "checkout", "context": os.environ.get("WV_GATE_CONTEXT", "precommit"),
                    "tree": args.tree, "base": args.base, "suite": suite, "key": None}
        args.provenance.write_text(json.dumps(identity, sort_keys=True, indent=2) + "\n")
        print(f"Weave checkout: {suite}; mutable checkout inputs; reuse disabled", flush=True)
        return subprocess.run([modern_bash(), str(repo / suite), *suite_args], cwd=repo, check=False).returncode
    env = private_environment(repo, work)
    if args.describe:
        args.provenance.write_text(json.dumps(describe(args, env, work), sort_keys=True, indent=2) + "\n")
        return 0
    return execute_frozen(args, policy, env, work)


def plan_differences(expected: Any, actual: Any, prefix: str = "") -> list[str]:
    """Name each differing leaf of two plans, with short values (wv-fec472)."""
    if isinstance(expected, dict) and isinstance(actual, dict):
        found: list[str] = []
        for name in sorted(expected.keys() | actual.keys(), key=str):
            if name not in expected or name not in actual:
                found.append(f"{prefix}{name} {'added' if name in actual else 'missing'}")
            else:
                found += plan_differences(expected[name], actual[name], f"{prefix}{name}.")
        return found
    if expected == actual:
        return []
    def short(value: Any) -> str:
        text = json.dumps(value, sort_keys=True)
        return text if len(text) <= 80 else text[:77] + "..."
    return [f"{prefix.rstrip('.')}: planned {short(expected)}, now {short(actual)}"]


def execute_frozen(args: argparse.Namespace, policy: dict[str, Any], env: dict[str, str], work: Path) -> int:
    """Verify the reuse plan, provision the snapshot and run its selected suite."""
    repo = args.repo.resolve()
    root = work / "tree"
    suite, *suite_args = args.command
    if Path(suite).is_absolute() or ".." in Path(suite).parts:
        raise SuiteError("suite must be a repository-relative path")
    key = None
    if args.plan:
        if suite_args:
            raise SuiteError("planned suite execution cannot change its arguments")
        expected = json.loads(args.plan.read_text())
        actual = describe(args, env, work)
        compared = ("tree", "base", "authority")
        changed = plan_differences({name: expected.get(name) for name in compared},
                                   {name: actual[name] for name in compared})
        changed += plan_differences(expected["suites"].get(suite), actual["suites"][suite], f"suites.{suite}.")
        causes = [line for line in changed if not line.startswith(f"suites.{suite}.key:")]
        changed = causes or changed  # the key follows from its inputs; name those
        if changed:
            shown = "; ".join(changed[:6]) + (f"; and {len(changed) - 6} more" if len(changed) > 6 else "")
            raise SuiteError(f"suite execution inputs differ from the frozen reuse plan: {shown}")
        key = actual["suites"][suite]["key"]
    env = configured_environment(policy, env, root, work)
    tools = {name: tool_identity(name, env, work) for name in policy["tools"]}
    snapshot(repo, args.tree, args.base, root, env)
    if not policy["executor"] and not (root / suite).is_file():
        raise SuiteError(f"frozen tree does not contain selected suite {suite}")
    locks, receipts = provision(root, work, policy, env, args.artifact_cache)
    # Expose only protected command aliases, never an arbitrary source directory.
    commands = work / "bin"
    commands.mkdir()
    for name, source in policy["commands"].items():
        if (root / source).is_file():
            cli = commands / name
            cli.write_text(f'#!/bin/sh\nexec {shlex.quote(str(root / source))} "$@"\n')
            cli.chmod(0o755)
    env["PATH"] = str(commands) + os.pathsep + env["PATH"]
    env["WV_GATE_TREE"] = args.tree
    if args.base:
        env["WV_GATE_BASE"] = args.base
    else:
        env.pop("WV_GATE_BASE", None)
    identity = {"execution_mode": "frozen", "context": os.environ.get("WV_GATE_CONTEXT", "precommit"),
                "tree": args.tree, "base": args.base, "suite": suite,
                "arguments": suite_args, "policy": policy, "tools": tools,
                "lockfiles": locks, "provisioning": receipts, "backend_sha256": digest(Path(__file__)), "key": key}
    if args.mode == "auto":
        identity["declaration"] = args.declaration["declaration"]
    args.provenance.write_text(json.dumps(identity, sort_keys=True, indent=2) + "\n")
    print(f"Weave snapshot: {suite}; tree={args.tree}; base={args.base or 'unborn'}", flush=True)
    command = with_bash([substitute(value, root, work) for value in policy["executor"]] or ["bash", str(root / suite)],
                        env)
    command += suite_args
    # Popen then wait, as subprocess.run does, so launched is set only once
    # the process exists: a spawn failure raises here and is a setup failure.
    process = subprocess.Popen(command, cwd=root, env=env)  # pylint: disable=consider-using-with
    args.launched = True
    try:
        returncode = process.wait()
    except BaseException:  # as subprocess.run does: never leave the suite running
        process.kill()
        process.wait()
        raise
    write_completion(args, {"phase": "completed", "launched": True, "returncode": returncode, "key": key,
                            "context": identity["context"]})
    return returncode


def write_completion(args: argparse.Namespace, record: dict[str, Any]) -> None:
    """The runner's half of P3 completion evidence (wv-7a1ec8), written by rename.

    Written only after the observation it reports: a suite's actual return, or
    a refusal before launch. The pre-run provenance file is not this record and
    is never read as one. returncode is the suite's own status (negative: the
    signal that ended it), never a supervisor's. Best effort: a failed write
    leaves no record, which the classifier reads as unknown, not as a pass, and
    never changes the status the runner returns.
    """
    if args.completion is None:
        return
    # The identity the frozen plan names (describe, above): the tree resolved
    # to its tree id, and the effective authority, which defaults to the base
    # and then the tree. A tree that does not resolve is recorded as given.
    tree = args.tree
    try:
        resolved = subprocess.run(["git", "rev-parse", "--verify", "--quiet", f"{args.tree}^{{tree}}"],
                                  cwd=args.repo.resolve(), check=False, text=True,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        tree = resolved.stdout.strip() if resolved.returncode == 0 and resolved.stdout.strip() else args.tree
    except OSError:
        pass
    body = {"version": COMPLETION_VERSION, "suite": (args.command or [None])[0], "tree": tree,
            "base": args.base, "authority": args.authority or args.base or tree, "key": None, **record}
    body.setdefault("context", os.environ.get("WV_GATE_CONTEXT", "precommit"))
    tmp = args.completion.with_name(args.completion.name + ".tmp")
    try:
        tmp.write_text(json.dumps(body, sort_keys=True) + "\n")
        tmp.replace(args.completion)
    except OSError as error:
        print(f"Weave snapshot: cannot write completion evidence: {error}", file=sys.stderr)


COMPLETION_VERSION = 1
OUTCOME_VERSION = 1
INTERRUPTED = ("timeout", "cancelled", "not_started", "refused", "launch_failed")
IDENTITY = ("suite", "tree", "base", "authority", "context", "key")
NULLABLE = {"base", "key"}  # an unborn base and a run without a frozen plan are real nulls


def read_record(path: Path | None) -> tuple[dict[str, Any] | None, str]:
    """A completion or outcome record: (record, "") or (None, why it is absent)."""
    if path is None or not path.exists():
        return None, "absent"
    try:
        record = json.loads(path.read_text())
    except (OSError, ValueError) as error:
        return None, f"unreadable: {error}"
    return (record, "") if isinstance(record, dict) else (None, "unreadable: not an object")


def integer(value: Any) -> bool:
    """A JSON integer: bool is an int in Python, and false must not stand for 0."""
    return isinstance(value, int) and not isinstance(value, bool)


def outcome_problem(outcome: dict[str, Any]) -> str:
    """Why a supervisor record cannot be trusted, or "" when it can."""
    if not integer(outcome.get("version")) or outcome["version"] != OUTCOME_VERSION:
        return f"unsupported supervisor record version {outcome.get('version')!r}"
    if outcome.get("observed") not in ("exited", *INTERRUPTED):
        return f"unknown supervisor observation {outcome.get('observed')!r}"
    if not integer(outcome.get("status")):
        return f"supervisor status {outcome.get('status')!r} is not an integer"
    return ""


def completion_problem(completion: dict[str, Any]) -> str:
    """Why a runner record cannot be trusted, or "" when it can."""
    if not integer(completion.get("version")) or completion["version"] != COMPLETION_VERSION:
        return f"unsupported completion version {completion.get('version')!r}"
    for name in IDENTITY:
        if name not in completion:
            return f"completion has no {name}"
        value = completion[name]
        if not (isinstance(value, str) and value) and not (value is None and name in NULLABLE):
            return f"completion {name} {value!r} is not a valid identity value"
    if completion.get("phase") not in ("completed", "setup") or not isinstance(completion.get("launched"), bool):
        return "completion has no valid phase and launched flag"
    if completion["phase"] == "completed" and (completion["launched"] is not True
                                               or not integer(completion.get("returncode"))):
        return "a completed record needs launched true and an integer returncode"
    return ""


def classify_completion(outcome: dict[str, Any] | None, completion: dict[str, Any] | None,
                        expect: dict[str, Any], why: str = "") -> dict[str, Any]:
    """pass, fail, inconclusive or pending, from evidence and never from a status number.

    outcome is the supervisor's record of what ended the command; completion is
    the runner's record of the suite's own return, or of a refusal before
    launch. expect is the full execution identity the caller authorizes
    (IDENTITY; base and key may be null, and a null is compared, never assumed):
    leaving any of it out is a caller error, not a match. Only a supported,
    well-formed pair for a suite that launched, returned normally and matches
    expect, with the supervisor's status equal to the suite's return, is pass
    or fail. Anything the supervisor ended (deadline, cancellation, a stop
    before launch, a refused or failed launch) and any missing, unreadable,
    unsupported, malformed or contradicting evidence is inconclusive; no
    supervisor record at all is pending: the observer cannot tell a run in
    progress from one killed before it wrote (wv-7a1ec8, repaired wv-2b5481).
    """
    missing = [name for name in IDENTITY if name not in expect]
    if missing:
        raise ValueError(f"classification needs the full expected identity; missing {', '.join(missing)}")
    if outcome is None:
        return {"outcome": "pending", "reason": f"no supervisor record ({why or 'absent'})"}
    problem = outcome_problem(outcome)
    if problem:
        return {"outcome": "inconclusive", "reason": problem}
    observed = outcome["observed"]
    if observed in INTERRUPTED:
        detail = {"timeout": f"deadline {outcome.get('deadline_s')}s",
                  "cancelled": f"signal {outcome.get('signal')}"}.get(observed, "")
        return {"outcome": "inconclusive", "reason": observed + (f" ({detail})" if detail else "")}
    if completion is None:
        return {"outcome": "inconclusive", "reason": "no runner completion: the runner ended before publishing"}
    problem = completion_problem(completion)
    if problem:
        return {"outcome": "inconclusive", "reason": problem}
    for name in IDENTITY:
        if completion[name] != expect[name]:
            return {"outcome": "inconclusive",
                    "reason": f"completion names {name}={completion[name]!r}, expected {expect[name]!r}"}
    if completion["phase"] == "setup":
        return {"outcome": "inconclusive", "reason": f"setup failed before launch: {completion.get('reason', '')}"}
    returncode = completion["returncode"]
    if returncode < 0:
        return {"outcome": "inconclusive", "reason": f"suite ended by signal {-returncode}"}
    if outcome["status"] != returncode:
        return {"outcome": "inconclusive",
                "reason": f"supervisor status {outcome['status']} disagrees with suite return {returncode}"}
    return {"outcome": "pass" if returncode == 0 else "fail", "reason": f"suite returned {returncode}"}


def classify_main(argv: list[str]) -> int:
    """wv-gate-suite.py classify --outcome P --completion P --expect-NAME V (all of IDENTITY): one JSON line.

    Every expected identity field is required; the value "null" stands for a
    JSON null, accepted only where IDENTITY allows one (base, key). An
    unauthorised omission exits 2 and classifies nothing.
    """
    parser = argparse.ArgumentParser(prog="wv-gate-suite.py classify")
    parser.add_argument("--outcome", type=Path, required=True)
    parser.add_argument("--completion", type=Path, required=True)
    for name in IDENTITY:
        parser.add_argument(f"--expect-{name}", required=True)
    args = parser.parse_args(argv)
    expect: dict[str, Any] = {}
    for name in IDENTITY:
        value = getattr(args, f"expect_{name}")
        if value == "null" and name not in NULLABLE:
            parser.error(f"--expect-{name} cannot be null")
        expect[name] = None if value == "null" else value
    outcome, why = read_record(args.outcome)
    completion, _ = read_record(args.completion)
    print(json.dumps(classify_completion(outcome, completion, expect, why), sort_keys=True))
    return 0


def main() -> int:
    """CLI used by protected gate workers and isolated regression controls."""
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--repo", required=True, type=Path)
    parser.add_argument("--tree", required=True)
    parser.add_argument("--base")
    parser.add_argument("--authority")
    parser.add_argument("--lane-path", help="the gate file the calling candidate lane judges as staged")
    parser.add_argument("--mode", choices=("frozen", "checkout", "auto"), default="frozen")
    parser.add_argument("--declarations", action="store_true")
    parser.add_argument("--describe", action="store_true")
    parser.add_argument("--plan", type=Path)
    parser.add_argument("--policy", type=Path)
    parser.add_argument("--work", type=Path)
    parser.add_argument("--provenance", type=Path)
    # The bound the gate runs the suite under, in seconds: part of the key, so
    # a green under one bound never stands for a run under another.
    parser.add_argument("--timeout", type=int)
    parser.add_argument("--artifact-cache", type=Path,
                        default=Path(os.environ.get("XDG_CACHE_HOME", str(Path.home() / ".cache"))) / "weave/artifacts")
    # P3 completion evidence (wv-7a1ec8): where to record the suite's actual
    # return, or a refusal before launch. Absent, nothing is written.
    parser.add_argument("--completion", type=Path)
    parser.add_argument("command", nargs="*")
    if sys.argv[1:2] == ["classify"]:
        return classify_main(sys.argv[2:])
    args = parser.parse_args()
    args.launched = False
    try:
        return execute(args)
    except (SuiteError, OSError, ValueError, KeyError, configparser.Error, subprocess.CalledProcessError) as error:
        print(f"Weave snapshot refused: {error}", file=sys.stderr)
        if not args.launched:
            # Same status 1 as a red suite, so only this record tells them apart.
            write_completion(args, {"phase": "setup", "launched": False, "reason": str(error)[:500]})
        return 1


if __name__ == "__main__":
    sys.exit(main())
