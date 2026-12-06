#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# test-gate-input-key-contract.sh — the snapshot-v2 suite reuse key as a
# contract (wv-64aabf): contracts/gate-input-key-v2.json states it,
# contracts/gate-input-key-v2.schema.json pins the identity it hashes, and the
# goldens under tests/fixtures/gate-input-key/v2 fix the keys.
#
# Two implementations compute every key: the Python reference (the formula
# describe() in scripts/lib/wv-gate-suite.py uses) and an independent
# JavaScript one written from the contract's canonical-form rules. Both must
# reproduce the golden keys and the keys production describe() writes for a
# golden git tree. Forged identities are the half that matters: a schema that
# accepts one has stopped enforcing the contract.
#
# Exit codes: 0 all checks pass, 1 otherwise.

set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
FX="$ROOT/tests/fixtures/gate-input-key/v2"

RED='\033[0;31m'; GREEN='\033[0;32m'; NC='\033[0m'
TESTS_RUN=0; TESTS_PASSED=0; TESTS_FAILED=0
pass() { TESTS_RUN=$((TESTS_RUN+1)); TESTS_PASSED=$((TESTS_PASSED+1)); echo -e "  ${GREEN}✓${NC} $1"; }
fail() { TESTS_RUN=$((TESTS_RUN+1)); TESTS_FAILED=$((TESTS_FAILED+1)); echo -e "  ${RED}✗${NC} $1"; [ -n "${2:-}" ] && echo "$2"; }
# One interpreter run reports every case as "ok <name>" or "bad <name>"; the
# shell counts them, so one break does not hide the others.
tally() {
    local line seen=0
    while IFS= read -r line; do
        case "$line" in
            "ok "*) pass "${line#ok }"; seen=1 ;;
            "bad "*) fail "${line#bad }"; seen=1 ;;
            *) [ -z "$line" ] || echo "    $line" ;;
        esac
    done
    [ "$seen" = 1 ] || fail "$1 reported no cases"
}

echo "=== snapshot-v2 input key contract ==="
echo ""

if [ ! -d "$ROOT/mcp/node_modules/ajv" ]; then
    fail "Ajv validator is installed" "    missing: $ROOT/mcp/node_modules/ajv"
    echo "Results: $TESTS_PASSED/$TESTS_RUN passed"; exit 1
fi

TMP=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX") || { echo "cannot create a temporary directory" >&2; exit 1; }
trap 'rm -rf "$TMP"' EXIT
# A fixture repository must not inherit a caller's repository (git bisect run
# exports GIT_DIR, wv-8f1da6) or the user's git configuration.
while IFS= read -r name; do unset "$name"; done < <(env | sed -n 's/^\(GIT_[A-Z_]*\)=.*/\1/p')

echo "=== Python reference and production describe() ==="
tally "python" < <(python3 -I - "$ROOT" "$FX" "$TMP" 2>&1 <<'PY'
import hashlib, json, os, subprocess, sys
root, fx, tmp = sys.argv[1:4]

def key(identity):
    return "snapshot-v2:" + hashlib.sha256(json.dumps(identity, sort_keys=True).encode()).hexdigest()

def check(ok, name, detail=""):
    print(("ok " if ok else "bad ") + name)
    if not ok and detail:
        print(detail)

golden = json.load(open(f"{fx}/identities.json"))
for case in golden["cases"]:
    check(key(case["identity"]) == case["key"], f"reference reproduces golden key {case['name']}")

spec = json.load(open(f"{fx}/tree.json"))
repo = f"{tmp}/repo"
env = {k: v for k, v in os.environ.items() if not k.startswith("GIT_")}
env |= spec["commit_env"] | {"GIT_CONFIG_GLOBAL": "/dev/null", "GIT_CONFIG_NOSYSTEM": "1"}
def git(*args):
    return subprocess.run(["git", *args], cwd=repo, env=env, check=True, capture_output=True, text=True).stdout.strip()
def put(files):
    for path, entry in files.items():
        target = os.path.join(repo, path)
        os.makedirs(os.path.dirname(target), exist_ok=True)
        with open(target, "w") as stream:
            stream.write(entry["text"])
        os.chmod(target, 0o755 if entry["mode"] == "100755" else 0o644)
os.makedirs(repo)
git("init", "-q", "-b", "main"); put(spec["base"]); git("add", "-A"); git("commit", "-q", "-m", "base")
put(spec["judged_changes"]); git("add", "-A")
base, tree = git("rev-parse", "HEAD"), git("write-tree")
expected = spec["expected"]
check(base == expected["base"], "the golden base commit is reproducible", f"    {base} != {expected['base']}")
check(tree == expected["tree"], "the golden judged tree is reproducible", f"    {tree} != {expected['tree']}")

lib = f"{root}/scripts/lib"
plans = {}
for context in ("precommit", "prepush"):
    work = f"{tmp}/describe-{context}"
    os.makedirs(work)
    run = subprocess.run(
        ["python3", "-I", f"{lib}/wv-gate-suite.py", "--repo", repo, "--tree", tree, "--base", base,
         "--mode", "frozen", "--policy", f"{lib}/wv-gate-provision.json", "--timeout", "1800",
         "--describe", "--work", f"{work}/w", "--provenance", f"{work}/plan.json", *spec["suites"]],
        env=env | {"WV_GATE_CONTEXT": context, "PYTHONDONTWRITEBYTECODE": "1"},
        capture_output=True, text=True)
    check(run.returncode == 0, f"describe() runs on the golden tree ({context})", run.stderr[-400:])
    if run.returncode:
        continue
    plans[context] = json.load(open(f"{work}/plan.json"))
    for suite in spec["suites"]:
        entry = plans[context]["suites"][suite]
        identity = entry["identity"]
        want = expected["suites"][suite]
        got = {field: identity[field] for field in want}
        check(got == want, f"{suite} {context}: inputs, maps and history are the golden ones",
              f"    got {json.dumps(got)}")
        check(identity["context"] == context, f"{suite} {context}: the identity names its context")
        check(entry["key"] == key(identity), f"{suite} {context}: production key is the reference formula")
json.dump(plans, open(f"{tmp}/plans.json", "w"))
if len(plans) == 2:
    for suite in spec["suites"]:
        pre, push = (plans[c]["suites"][suite] for c in ("precommit", "prepush"))
        rest = lambda i: {k: v for k, v in i.items() if k not in ("context", "environment_sha256")}
        variables = sorted(name for name in pre["environment"].keys() | push["environment"].keys()
                           if pre["environment"].get(name) != push["environment"].get(name))
        check(rest(pre["identity"]) == rest(push["identity"]) and variables == ["WV_GATE_CONTEXT"]
              and pre["key"] != push["key"],
              f"{suite}: only the context separates the precommit and prepush keys, as the field and as "
              f"WV_GATE_CONTEXT in the environment (context rule)", f"    environment differs in {variables}")
PY
)

echo ""
echo "=== JavaScript implementation, schema and contract ==="
tally "node" < <(node --input-type=module - "$ROOT" "$FX" "$TMP" 2>&1 <<'JS'
import fs from "node:fs";
import crypto from "node:crypto";
import {execFileSync} from "node:child_process";
import {createRequire} from "node:module";

const [root, fx, tmp] = process.argv.slice(2);
const Ajv2020 = createRequire(`${root}/mcp/package.json`)("ajv/dist/2020").default;
const read = (p) => JSON.parse(fs.readFileSync(p, "utf8"));
const check = (ok, name, detail = "") => { console.log(`${ok ? "ok" : "bad"} ${name}`); if (!ok && detail) console.log(detail); };

// The contract's canonical form, written from its rules, not from Python.
const codePoints = (s) => Array.from(s, (c) => c.codePointAt(0));
const byCodePoint = (a, b) => {
  const x = codePoints(a), y = codePoints(b);
  for (let i = 0; i < Math.min(x.length, y.length); i++) if (x[i] !== y[i]) return x[i] - y[i];
  return x.length - y.length;
};
const named = {0x22: '\\"', 0x5c: "\\\\", 0x0a: "\\n", 0x0d: "\\r", 0x09: "\\t", 0x08: "\\b", 0x0c: "\\f"};
const quote = (s) => {
  let out = '"';
  for (let i = 0; i < s.length; i++) {
    const unit = s.charCodeAt(i);
    if (unit in named) out += named[unit];
    else if (unit < 0x20 || unit > 0x7f) out += "\\u" + unit.toString(16).padStart(4, "0");
    else out += s[i];
  }
  return out + '"';
};
const canonical = (value) => {
  if (value === null) return "null";
  if (typeof value === "boolean") return value ? "true" : "false";
  if (typeof value === "number") {
    if (!Number.isSafeInteger(value)) throw new Error(`non-integer number ${value}`);
    return String(value);
  }
  if (typeof value === "string") return quote(value);
  if (Array.isArray(value)) return "[" + value.map(canonical).join(", ") + "]";
  return "{" + Object.keys(value).sort(byCodePoint).map((k) => quote(k) + ": " + canonical(value[k])).join(", ") + "}";
};
const key = (identity) => "snapshot-v2:" + crypto.createHash("sha256").update(canonical(identity), "utf8").digest("hex");

const contract = read(`${root}/contracts/gate-input-key-v2.json`);
const schema = read(`${root}/contracts/gate-input-key-v2.schema.json`);
const ajv = new Ajv2020({strict: true, allErrors: true});
let validate;
try { validate = ajv.compile(schema); check(true, "the identity schema compiles in strict Draft 2020-12"); }
catch (error) { check(false, "the identity schema compiles in strict Draft 2020-12", String(error)); process.exit(0); }

const golden = read(`${fx}/identities.json`);
const pattern = new RegExp(contract.key.pattern);
for (const c of golden.cases) {
  check(validate(c.identity), `golden identity ${c.name} is valid`, JSON.stringify(validate.errors));
  check(key(c.identity) === c.key, `JavaScript reproduces golden key ${c.name}`, `    ${key(c.identity)}`);
  check(pattern.test(c.key) && c.key.startsWith(contract.key.prefix), `golden key ${c.name} has the contract's form`);
}
const tricky = golden.cases.find((c) => c.name === "non-ascii-and-control");
const naive = (v) => Array.isArray(v) ? v.map(naive) : v && typeof v === "object"
  ? Object.fromEntries(Object.keys(v).sort().map((k) => [k, naive(v[k])])) : v;
const naiveKey = "snapshot-v2:" + crypto.createHash("sha256").update(JSON.stringify(naive(tricky.identity))).digest("hex");
check(naiveKey !== tricky.key, "the escaping and code-point case rejects a JSON.stringify implementation");
check(!pattern.test("snapshot-v1:" + "0".repeat(64)), "a snapshot-v1 key does not have the v2 form (supersession)");

const base = golden.cases.find((c) => c.name === "whole-tree-precommit").identity;
const forge = (name, edit) => { const i = structuredClone(base); edit(i); check(!validate(i), `the schema refuses ${name}`); };
forge("an undeclared field", (i) => { i.extra = 1; });
forge("key_version 1", (i) => { i.key_version = 1; });
forge("checkout execution mode", (i) => { i.execution_mode = "checkout"; });
forge("an unknown context", (i) => { i.context = "release"; });
forge("a missing context", (i) => { delete i.context; });
forge("a non-integer timeout", (i) => { i.timeout = 1.5; });
forge("a three-part platform", (i) => { i.platform.push("x"); });
forge("whole-tree inputs mixed with a path", (i) => { i.inputs["tests/x.sh"] = null; });
forge("empty scoped inputs", (i) => { i.inputs = {}; });
forge("a tree entry that is not ls-tree metadata", (i) => { i.maps = ["blob abc"]; });
forge("an undeclared policy field", (i) => { i.policy.mode = "fast"; });
forge("an unknown history declaration", (i) => { i.policy.history = "full"; });

const plans = fs.existsSync(`${tmp}/plans.json`) ? read(`${tmp}/plans.json`) : {};
check(Object.keys(plans).length === 2, "production plans exist for both contexts");
const tree = read(`${fx}/tree.json`);
const lsTree = execFileSync("git", ["ls-tree", "-rz", tree.expected.tree], {cwd: `${tmp}/repo`}).toString("utf8")
  .split("\0").filter(Boolean).map((line) => line.split("\t"));
const graphState = (p) => contract.graph_state_paths.some((g) => p === g || p.startsWith(g + "/"));
const treeDigest = (withGraph) => {
  const h = crypto.createHash("sha256");
  for (const [meta, p] of lsTree.sort((a, b) => byCodePoint(a[1], b[1])))
    if (withGraph || !graphState(p)) h.update(`${p}\0${meta}\n`, "utf8");
  return h.digest("hex");
};
for (const [context, plan] of Object.entries(plans)) {
  for (const [suite, entry] of Object.entries(plan.suites)) {
    check(validate(entry.identity), `${suite} ${context}: production identity is valid`, JSON.stringify(validate.errors));
    check(key(entry.identity) === entry.key, `${suite} ${context}: JavaScript reproduces the production key`);
    const inputs = entry.identity.inputs;
    check(inputs.tree_sha256 === treeDigest(inputs.graph_state),
          `${suite} ${context}: JavaScript reproduces the tree digest (graph state ${inputs.graph_state ? "in" : "out"})`);
  }
}

const statements = ["supersession", "failure_semantics"];
for (const s of statements) check(Array.isArray(contract[s]) && contract[s].length > 0, `the contract states ${s.replace("_", " ")}`);
check(typeof contract.latency_budget?.budget === "string" && typeof contract.latency_budget?.measured === "string",
      "the contract states a measured latency budget");
check(/every suite/.test(contract.context_rule?.rule ?? "") && Boolean(contract.context_rule?.revisit_when),
      "the contract states the context rule and when to revisit it");
check(schema.properties.context.enum.length === 2, "the schema admits exactly the two gate contexts");
JS
)

echo ""
echo "=== the engine and the contract agree on graph state ==="
tally "graph state" < <(python3 -I - "$ROOT" 2>&1 <<'PY'
import ast, json, sys
root = sys.argv[1]
source = open(f"{root}/scripts/lib/wv-gate-suite.py").read()
engine = next(ast.literal_eval(node.value) for node in ast.walk(ast.parse(source))
              if isinstance(node, ast.Assign) and any(getattr(t, "id", "") == "GRAPH_STATE_PATHS" for t in node.targets))
contract = json.load(open(f"{root}/contracts/gate-input-key-v2.json"))["graph_state_paths"]
print(("ok " if list(engine) == contract else "bad ") + "graph_state_paths in the contract equal GRAPH_STATE_PATHS in the engine")
PY
)

echo ""
echo "Results: $TESTS_PASSED/$TESTS_RUN passed"
[ "$TESTS_FAILED" -eq 0 ]
