#!/usr/bin/env bash
# Policy-rules contract (wv-f4a297): what may refuse a Weave operation, where it
# is enforced, and what is not a policy decision. This suite checks the
# contract against the code as it stands; the checker's negative controls,
# planted in a scratch copy of the tree, are tests/test-policy-contract-tools.sh
# (split for speed, wv-529d75).

set -euo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TOOL="$ROOT/scripts/weave_policy.py"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf "$TMP"' EXIT

pass=0
run=0
ok()  { echo "  ✓ $1"; pass=$((pass + 1)); run=$((run + 1)); }
bad() { echo "  ✗ $1"; run=$((run + 1)); }

if python3 "$TOOL" validate --json > "$TMP/report.json"; then
  ok "the contract validates against the code as it stands"
else
  bad "the contract validates against the code as it stands"; jq -r '.errors[]' "$TMP/report.json" >&2
fi
jq -e '.detected.sqlite_trigger > 0 and .detected.host_hook > 0 and .detected.git_hook > 0 and .detected.emitted_verdicts > 0' \
  "$TMP/report.json" >/dev/null \
  && ok "the completeness scan finds sites in every detectable class (it is not vacuously valid)" \
  || bad "the completeness scan finds sites in every detectable class (it is not vacuously valid)"

# The journal schema restates two vocabularies this contract owns. JSON Schema
# cannot reference across files here, so equality is enforced instead.
python3 - "$ROOT" <<'PY' && ok "the journal schema's decision and category enums are the contract's" \
  || bad "the journal schema's decision and category enums are the contract's"
import json, sys
from pathlib import Path
root = Path(sys.argv[1])
contract = json.loads((root / "contracts/policy-rules-v1.json").read_text())
journal = json.loads((root / "contracts/attempt-journal-v1.schema.json").read_text())["properties"]
assert set(journal["decision"]["enum"]) == set(contract["rule_decisions"])
assert set(journal["category"]["enum"]) == {c["category"] for c in contract["non_policy_categories"]}
PY

python3 - "$ROOT" <<'PY' && ok "policy identity is distinct from the capability registry's and ignores formatting" \
  || bad "policy identity is distinct from the capability registry's and ignores formatting"
import json, shutil, sys, tempfile
from pathlib import Path
root = Path(sys.argv[1])
sys.path.append(str(root / "scripts"))
from weave_policy import contract_identity
from weave_registry import contract_identity as registry_identity
base = contract_identity()
assert base["identity_sha256"] != registry_identity()["identity_sha256"]
with tempfile.TemporaryDirectory() as d:
    copy = Path(d) / "c.json"
    copy.write_text(json.dumps(json.loads((root / "contracts/policy-rules-v1.json").read_text()), indent=4))
    assert contract_identity(copy)["identity_sha256"] == base["identity_sha256"]
    doc = json.loads(copy.read_text()); doc["rules"][0]["summary"] += " (edited)"
    copy.write_text(json.dumps(doc))
    assert contract_identity(copy)["identity_sha256"] != base["identity_sha256"]
PY

# APPLICABILITY PROJECTION (wv-f3cb5e). The shell a call uses to resolve its
# applicable rule set is generated from the contract and must not drift from it.
python3 "$TOOL" check >/dev/null 2>&1 && ok "scripts/lib/wv-policy-rules.sh matches the contract" \
  || bad "scripts/lib/wv-policy-rules.sh matches the contract"

applies() { bash -c 'source "$1/scripts/lib/wv-policy-rules.sh"; _wv_policy_applicable "$2" "${3:-}"' _ "$ROOT" "$@"; }
case " $(applies update) " in *" close_complexity_ceiling "*) ok "a transition applies to the operations it names via" ;;
  *) bad "a transition applies to the operations it names via" ;; esac
case " $(applies "done") " in *" edit_requires_active_node "*|*" close_requires_committed_work "*)
  bad "host_event rules stay out of the in-call set" ;; *) ok "host_event rules stay out of the in-call set" ;; esac
case " $(applies repo-class set) " in *" owned_override_requires_acknowledgement "*) ok "a suboperation scope applies to its suboperation" ;;
  *) bad "a suboperation scope applies to its suboperation" ;; esac
[ -z "$(applies repo-class audit)" ] && ok "and not to its siblings" || bad "and not to its siblings"

# DENOMINATOR BOUNDARY (wv-bd3041). Pre-invocation hook denials are outside the
# wv-call denominator by declaration; the declaration may not reach in-call
# decisions, and no hook may write the attempt journal.
python3 - "$ROOT/contracts/policy-rules-v1.json" <<'PY' && ok "the contract declares the hook exclusion and who decided it" \
  || bad "the contract declares the hook exclusion and who decided it"
import json, sys
d = json.load(open(sys.argv[1]))["denominator"]
assert d["unit"] == "wv_call" and d["requires_event"] == "call_started"
assert [(e["kind"], e["decided_by"]) for e in d["excluded_scopes"]] == [("host_event", "wv-bd3041"), ("git_event", "wv-3477f0")]
PY

case " $(bash -c 'source "$1/scripts/lib/wv-policy-rules.sh"; _wv_policy_applicable "$2"' _ "$ROOT" "done") " in
  *" commit_admission "*|*" push_requires_settled_e6_debt "*) bad "git_event rules stay out of the in-call set" ;;
  *) ok "git_event rules stay out of the in-call set" ;; esac

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
