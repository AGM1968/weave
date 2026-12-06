#!/usr/bin/env bash
# Suite-driven wv calls are tagged test so call-stats retro reads can exclude them.
export WV_CALL_SOURCE=test
# A read command changes no durable graph content (wv-b3e8bd).
#
# db_ensure used to stamp metadata.promoted_at onto every finding that lacked
# it whenever its migrations ran, which they do on any command, reads
# included, after a schema-stamp change (a new install, an upgrade, a loaded
# graph). A finding's age is now derived at read time (wv_finding_promoted_sql:
# promoted_at, else created_at). This suite proves, on scratch graphs only:
#   - forcing the migrations under read commands leaves wv_graph_identity unchanged;
#   - a finding without promoted_at is still counted as stale by its creation age
#     (wv query stale, wv findings list --stale, the bootstrap advisory);
#   - wv add still stamps promoted_at when a finding is created.
# WV_UNDER_TEST selects the wv to run (default this checkout), so the suite can
# be pointed at an earlier build to show it failing there.
set -uo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WV="${WV_UNDER_TEST:-}"
[ -n "$WV" ] || WV="$ROOT/scripts/wv"
run=0; pass=0
ok()  { run=$((run+1)); pass=$((pass+1)); echo "  ✓ $1"; }
bad() { run=$((run+1)); echo "  ✗ $1"; [ -n "${2:-}" ] && echo "      $2"; }
TMP=$(mktemp -d /tmp/wv-read-path-XXXXXX)
trap 'rm -rf "$TMP"' EXIT

R="$TMP/repo"; mkdir -p "$R" "$TMP/cfg"
git -C "$R" init -q . && git -C "$R" config user.email t@t && git -C "$R" config user.name t
w() { (cd "$R" && WEAVE_DIR="$R/.weave" WV_HOT_ZONE="$TMP/hot" WV_CONFIG_DIR="$TMP/cfg" "$WV" "$@"); }
w init >/dev/null 2>&1
DB="$TMP/hot/brain.db"
ident() { bash -c "source '$ROOT/scripts/lib/wv-graph-diff.sh'; wv_graph_identity '$DB'"; }
promoted() { sqlite3 "$DB" "SELECT COALESCE(json_extract(metadata,'\$.promoted_at'),'<none>') FROM nodes WHERE id='$1';"; }

# A finding that arrived without promoted_at (a load, a consumer graph, a
# direct write), created 30 days ago.
sqlite3 "$DB" "INSERT INTO nodes(id,text,status,metadata,created_at) VALUES
 ('wv-a00001','finding(old): arrived without promoted_at','todo','{\"node_kind\":\"finding\",\"finding\":{\"violation_type\":\"design:flaw\"}}', datetime('now','-30 days'));"

echo "=== reads change no durable content, migrations included ==="
for cmd in "ready" "status" "list --all" "findings list --all" "bootstrap --json" "queue" "queue --json-v2"; do
  rm -f "$DB.ensured"   # a stale schema stamp: the next command runs every migration
  before=$(ident)
  read -ra args <<<"$cmd"
  w "${args[@]}" >/dev/null 2>&1
  after=$(ident)
  [ -n "$before" ] && [ "$before" = "$after" ] && [ -f "$DB.ensured" ] &&
    ok "wv $cmd after a schema-stamp change leaves the graph identity unchanged" ||
    bad "wv $cmd after a schema-stamp change leaves the graph identity unchanged" "$before -> $after"
done
[ "$(promoted wv-a00001)" = "<none>" ] && ok "no read stamped promoted_at" || bad "no read stamped promoted_at" "$(promoted wv-a00001)"

echo "=== the age of such a finding is derived, not lost ==="
out=$(w query type=finding 'stale>=14' 2>&1)
[[ "$out" == *wv-a00001* ]] && ok "wv query stale>=14 counts it by its creation age" || bad "wv query stale>=14 counts it" "$out"
out=$(w query type=finding 'stale>=60' 2>&1)
[[ "$out" != *wv-a00001* ]] && ok "wv query stale>=60 does not" || bad "wv query stale>=60 does not" "$out"
out=$(w findings list --stale=14 --all 2>&1)
[[ "$out" == *wv-a00001* ]] && ok "wv findings list --stale=14 lists it" || bad "wv findings list --stale=14 lists it" "$out"
out=$(w bootstrap --json 2>/dev/null)
jq -e '[.. | strings | select(test("1 open finding\\(s\\) promoted 14\\+ days ago"))] | length > 0' <<<"$out" >/dev/null &&
  ok "the bootstrap advisory counts it" || bad "the bootstrap advisory counts it" "$(jq -c '.readiness.advisories // .advisories' <<<"$out")"

echo "=== a write still stamps it ==="
addout=$(w add "finding(new): created now" --kind=finding --standalone --metadata='{"finding":{"violation_type":"design:flaw"}}' 2>&1)
# wv add confirms on stderr ("✓ wv-<id>: ..."); match on a herestring, never a pipe.
id=$(grep -m1 -oE '^✓ wv-[0-9a-f]{6}:' <<<"$addout")
id=${id#✓ }; id=${id%:}
[ -n "$id" ] && [[ "$(promoted "$id")" =~ ^20[0-9]{2}-[0-9]{2}-[0-9]{2}T ]] &&
  ok "wv add stamps promoted_at on a new finding" || bad "wv add stamps promoted_at on a new finding" "id=$id $(promoted "$id") $addout"

echo "Results: $pass/$run passed"
[ "$pass" -eq "$run" ]
