#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# The one IDF overlap scorer (wv-46f300): scripts/lib/wv-overlap.py.
#
# wv add's duplicate check and the queue's overlap provider both call it. This
# suite proves, on scratch graphs only:
#   - the wv-c2d02a rule: two shared long words reaching 0.45 of the new text's
#     weight flag a node; one shared word, a text with fewer than two long
#     words and a done node do not; at most three lines, best first;
#   - 'pairs' lists each overlapping open pair once and names its provider;
#   - a failed read exits nonzero, and wv add refuses (or, with --force,
#     records the bypass) rather than reading a failed scorer as no duplicate;
#   - the queue collector carries the provider's pairs, and a scorer failure
#     there is an error, not an empty observation;
#   - no second copy of the scorer survives in the shipped code.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SCORER="$ROOT/scripts/lib/wv-overlap.py"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
TMP=$(mktemp -d /tmp/wv-overlap-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

R="$TMP/repo"; mkdir -p "$R" "$TMP/cfg" "$TMP/touched"
git -C "$R" init -q . && git -C "$R" config user.email t@t && git -C "$R" config user.name t
w() { local wv="$1"; shift; (cd "$R" && WEAVE_DIR="$R/.weave" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" \
       WV_TOUCHED_DIR="$TMP/touched" WV_AGENT_ID=agent-o "$wv" "$@"); }
w "$ROOT/scripts/wv" init >/dev/null 2>&1
DB="$TMP/hot/brain.db"
# Twenty filler nodes make "filler" and "topic" common words, so the rare words
# the targets share carry the weight, as they do in a real graph.
fill=$(for i in $(seq 10 29); do printf "('wv-b000%s','task: filler topic %s','todo','{}')," "$i" "$i"; done)
sqlite3 "$DB" "
INSERT INTO nodes(id,text,status,metadata) VALUES $fill
 ('wv-a00001','task: quarantine flaky benchmark harness','todo','{}'),
 ('wv-a00002','task: quarantine flaky benchmark reporter','todo','{}'),
 ('wv-a00003','task: quarantine policy','todo','{}'),
 ('wv-a00004','task: quarantine flaky benchmark retired','done','{}'),
 ('wv-a00005','task: gateway latency budget','todo','{}'),
 ('wv-a00006','task: quarantine flaky benchmark alpha','todo','{}'),
 ('wv-a00007','task: quarantine flaky benchmark bravo','todo','{}'),
 ('wv-a00008','task: quarantine flaky benchmark charlie','todo','{}');"

echo "=== the wv-c2d02a rule ==="
out=$(python3 -I "$SCORER" similar "$DB" "quarantine flaky benchmark" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(printf '%s\n' "$out" | grep -c '^wv-')" = 3 ] && ok "five matches are capped at three lines" ||
  bad "five matches are capped at three lines" "$out"
[[ "$out" != *wv-a00004* ]] && ok "a done node is never similar" || bad "a done node is never similar" "$out"
[[ "$out" != *wv-a00003* ]] && ok "one shared long word is not enough" || bad "one shared long word is not enough" "$out"
[[ "$(head -1 <<<"$out")" =~ ^wv-[0-9a-f]+\|[^|]+\|todo$ ]] && ok "each line is id|text|status" || bad "each line is id|text|status" "$out"
out=$(python3 -I "$SCORER" similar "$DB" "quarantine flaky harness" 2>&1)
[ "${out%%|*}" = wv-a00001 ] && ok "the best match comes first" || bad "the best match comes first" "$out"
out=$(python3 -I "$SCORER" similar "$DB" "quarantine" 2>&1); rc=$?
[ "$rc" = 0 ] && [ -z "$out" ] && ok "a text with fewer than two long words is not compared" || bad "a text with fewer than two long words is not compared" "$out"

echo "=== pairs ==="
out=$(python3 -I "$SCORER" pairs "$DB" 2>&1); rc=$?
[ "$rc" = 0 ] && [[ "$(jq -r .provider <<<"$out")" == wv-overlap:* ]] && ok "the pairs name their provider" || bad "the pairs name their provider" "$out"
[ "$(jq '[.pairs[] | select(.[0] >= .[1])] | length' <<<"$out")" = 0 ] &&
  [ "$(jq '.pairs | length' <<<"$out")" = "$(jq '.pairs | unique | length' <<<"$out")" ] &&
  ok "each pair is listed once, ordered" || bad "each pair is listed once, ordered" "$out"
[ "$(jq '[.pairs[][] | select(. == "wv-a00004")] | length' <<<"$out")" = 0 ] && ok "no pair names a done node" || bad "no pair names a done node" "$out"
[ "$(jq '[.pairs[] | select(. == ["wv-a00001","wv-a00002"])] | length' <<<"$out")" = 1 ] &&
  [ "$(jq '[.pairs[][] | select(. == "wv-a00005")] | length' <<<"$out")" = 0 ] &&
  ok "overlapping texts pair and an unrelated one does not" || bad "overlapping texts pair and an unrelated one does not" "$out"

echo "=== failures are reported ==="
python3 -I "$SCORER" pairs "$TMP/missing.db" >/dev/null 2>&1; rc=$?
[ "$rc" = 1 ] && ok "an unreadable graph exits 1" || bad "an unreadable graph exits 1" "rc=$rc"
python3 -I "$SCORER" bogus >/dev/null 2>&1; rc=$?
[ "$rc" = 2 ] && ok "a usage error exits 2" || bad "a usage error exits 2" "rc=$rc"
# A copy of the CLI whose scorer always fails: wv add must refuse, not proceed.
cp -r "$ROOT/scripts" "$TMP/broken"
printf '#!/usr/bin/env python3\nimport sys\nsys.exit(1)\n' > "$TMP/broken/lib/wv-overlap.py"
out=$(w "$TMP/broken/wv" add "task: a brand new piece of overlap work" 2>&1); rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"duplicate check could not run"* ]] &&
  [ "$(sqlite3 "$DB" "SELECT COUNT(*) FROM nodes WHERE text LIKE '%brand new piece%'")" = 0 ] &&
  ok "wv add refuses when the scorer fails, and creates nothing" || bad "wv add refuses when the scorer fails" "$out"
out=$(w "$TMP/broken/wv" add "task: a brand new piece of overlap work" --force 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(sqlite3 "$DB" "SELECT COUNT(*) FROM nodes WHERE text LIKE '%brand new piece%'")" = 1 ] &&
  ok "--force still creates the node when the scorer fails" || bad "--force still creates the node when the scorer fails" "$out"
out=$(w "$ROOT/scripts/wv" add "task: quarantine flaky benchmark" 2>&1); rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"Similar active nodes exist"* ]] && ok "the real scorer still refuses a likely duplicate" ||
  bad "the real scorer still refuses a likely duplicate" "$out"

echo "=== the queue collector ==="
obs() {  # obs <lib-dir>
  (cd "$R" && WV_DB="$DB" WV_AGENT_ID=agent-o bash -c "
    for l in wv-config.sh wv-resolve-runtime.sh wv-db-lineage.sh wv-db.sh wv-validate.sh wv-ready-facts.sh; do
      source '$1/'\$l 2>/dev/null; done
    wv_queue_observations_json")
}
out=$(obs "$ROOT/scripts/lib" 2>&1); rc=$?
[ "$rc" = 0 ] && [ "$(jq -c .overlap_pairs <<<"$out")" = "$(python3 -I "$SCORER" pairs "$DB" | jq -c .)" ] &&
  ok "the observations carry the provider's pairs unchanged" || bad "the observations carry the provider's pairs unchanged" "$out"
out=$(obs "$TMP/broken/lib" 2>&1); rc=$?
[ "$rc" != 0 ] && [[ "$out" == *"overlap scorer failed"* ]] && ok "a failed scorer is an error, not an empty observation" ||
  bad "a failed scorer is an error, not an empty observation" "$out"

echo "=== one copy ==="
copies=$(grep -rlE 'math\.log\(n_docs' "$ROOT/scripts" "$ROOT/mcp/src" 2>/dev/null | grep -v '/wv-overlap\.py$' || true)
[ -z "$copies" ] && ok "no second copy of the scorer in scripts/ or mcp/src" || bad "no second copy of the scorer" "$copies"

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
