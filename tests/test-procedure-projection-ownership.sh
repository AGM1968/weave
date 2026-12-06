#!/usr/bin/env bash
# Projection ownership + contract-integrity gate (pre-S3):
#   - cross-file uniqueness of id and claude_skill (gen-procedures)
#   - status:draft never projects to any adapter
#   - managed Claude stale removal across claude/codex/copilot on demotion
#   - collision protection for hand-written skills
#   - resource copy semantics (non-executable resources are copied)
#   - Codex ownership: deleted/demoted managed entries pruned, manual preserved
#   - resources removed from a contract are reconciled out of the skill dir
#   - validate-before-mutate: unsafe paths / collisions / bad adapters rejected
# shellcheck source=tests/lib/sed-inplace.sh
source "$(dirname "${BASH_SOURCE[0]}")/lib/sed-inplace.sh"  # sed -i is GNU-only (wv-076a98)
set -euo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
GEN="$ROOT/scripts/gen-procedures.sh"
PROJECT="$ROOT/scripts/project-procedures.sh"
MARKER='WEAVE-MANAGED-SKILL'
TMP=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'cd /tmp; rm -rf "$TMP"' EXIT

mkproc() { # dir name adapters extra-lines...
    local dir="$1" name="$2" adapters="$3"; shift 3
    {
        printf '%s\n' '---' "id: $name" "description: $name proc" \
            "fallback: \"wv guide --procedure=$name\"" "adapters: $adapters"
        local line; for line in "$@"; do printf '%s\n' "$line"; done
        printf '%s\n' '---' "# $name body"
    } > "$dir/$name.md"
}

# --- A. cross-file uniqueness (gen-procedures) -------------------------------
A="$TMP/a"; mkdir -p "$A"
mkproc "$A" alpha '[codex]' 'visibility: shared'
mkproc "$A" beta '[codex]' 'visibility: shared'
"$GEN" --source="$A" --check >/dev/null    # unique -> passes

# duplicate id (two files declaring id: alpha)
sed_inplace 's/^id: beta/id: alpha/' "$A/beta.md"
if "$GEN" --source="$A" --check >/dev/null 2>&1; then echo "FAIL: duplicate id not rejected"; exit 1; fi
sed_inplace 's/^id: alpha/id: beta/' "$A/beta.md"

# duplicate claude_skill (distinct ids, same skill name)
mkproc "$A" alpha '[claude]' 'visibility: shared' 'claude_skill: shared-skill'
mkproc "$A" beta '[claude]' 'visibility: shared' 'claude_skill: shared-skill'
if "$GEN" --source="$A" --check >/dev/null 2>&1; then echo "FAIL: duplicate claude_skill not rejected"; exit 1; fi

# --- B. status:draft never projects -----------------------------------------
B="$TMP/b"; BREPO="$TMP/brepo"; mkdir -p "$B" "$BREPO"
mkproc "$B" draftproc '[claude, codex, copilot]' 'visibility: shared' 'status: draft' 'claude_skill: wv-draftproc'
bash "$PROJECT" --source="$B" --repo="$BREPO"
[ ! -e "$BREPO/.claude/skills/wv-draftproc" ] || { echo "FAIL: draft projected to claude"; exit 1; }
[ ! -e "$BREPO/.codex/weave.json" ] || [ "$(jq -r '[.procedures[]?.id] | index("draftproc")' "$BREPO/.codex/weave.json")" = "null" ] || { echo "FAIL: draft projected to codex"; exit 1; }
[ ! -e "$BREPO/.github/copilot-instructions.md" ] || ! grep -qF 'wv guide --procedure=draftproc' "$BREPO/.github/copilot-instructions.md" || { echo "FAIL: draft projected to copilot"; exit 1; }

# --- C. demotion stale removal across all three adapters ---------------------
C="$TMP/c"; CREPO="$TMP/crepo"; mkdir -p "$C" "$CREPO"
mkproc "$C" liveproc '[claude, codex, copilot]' 'visibility: shared' 'claude_skill: wv-liveproc'
bash "$PROJECT" --source="$C" --repo="$CREPO"
[ -f "$CREPO/.claude/skills/wv-liveproc/SKILL.md" ]
grep -qF -- "$MARKER" "$CREPO/.claude/skills/wv-liveproc/SKILL.md"   # generated skills carry the marker
[ "$(jq -r '[.procedures[].id] | index("liveproc")' "$CREPO/.codex/weave.json")" != "null" ]
grep -qF 'wv guide --procedure=liveproc' "$CREPO/.github/copilot-instructions.md"

# demote shared -> local and re-project: must disappear from every surface
mkproc "$C" liveproc '[claude, codex, copilot]' 'visibility: local' 'claude_skill: wv-liveproc'
bash "$PROJECT" --source="$C" --repo="$CREPO"
[ ! -e "$CREPO/.claude/skills/wv-liveproc" ] || { echo "FAIL: demoted claude skill not removed"; exit 1; }
[ "$(jq -r '[.procedures[].id] | index("liveproc")' "$CREPO/.codex/weave.json")" = "null" ] || { echo "FAIL: demoted codex entry not removed"; exit 1; }
! grep -qF 'wv guide --procedure=liveproc' "$CREPO/.github/copilot-instructions.md" || { echo "FAIL: demoted copilot line not removed"; exit 1; }

# --- C2. generated frontmatter is YAML even when the description holds ': ' --
# Written bare, 'description: Establish ...: reproduce ...' failed a strict
# parser, which then dropped every field of the skill (wv-ed1dbb).
C2="$TMP/c2"; C2REPO="$TMP/c2repo"; mkdir -p "$C2" "$C2REPO"
printf '%s\n' '---' 'id: colonproc' 'description:' \
    '  "Hold a fix: reproduce the cause, then a\path; use when: closing"' \
    'fallback: "wv guide --procedure=colonproc"' 'adapters: [claude]' 'visibility: shared' \
    'claude_skill: wv-colonproc' '---' '# colonproc body' > "$C2/colonproc.md"
bash "$PROJECT" --source="$C2" --repo="$C2REPO"
python3 -I - "$C2REPO/.claude/skills/wv-colonproc/SKILL.md" <<'PY' || { echo "FAIL: generated SKILL.md frontmatter is not YAML"; exit 1; }
import sys, yaml
front = open(sys.argv[1], encoding="utf-8").read().split("---", 2)[1]
data = yaml.safe_load(front)
assert data["name"] == "wv-colonproc", data
assert data["description"] == "Hold a fix: reproduce the cause, then a\\path; use when: closing", data
PY

# --- D. collision protection: hand-written skill is never overwritten/removed --
D="$TMP/d"; DREPO="$TMP/drepo"; mkdir -p "$D" "$DREPO/.claude/skills/manual"
printf '%s\n' '---' 'name: manual' 'description: hand written' '---' '# do not touch' > "$DREPO/.claude/skills/manual/SKILL.md"
mkproc "$D" collide '[claude]' 'visibility: shared' 'claude_skill: manual'
if bash "$PROJECT" --source="$D" --repo="$DREPO" 2>/dev/null; then echo "FAIL: collision with hand-written skill not rejected"; exit 1; fi
grep -qF '# do not touch' "$DREPO/.claude/skills/manual/SKILL.md" || { echo "FAIL: hand-written skill body clobbered"; exit 1; }
# stale-removal must also leave the unmarked manual skill alone
DREPO2="$TMP/drepo2"; mkdir -p "$DREPO2/.claude/skills/manual"
printf '%s\n' '---' 'name: manual' '---' '# keep' > "$DREPO2/.claude/skills/manual/SKILL.md"
E2="$TMP/e2"; mkdir -p "$E2"   # no procedures map to 'manual'
mkproc "$E2" other '[codex]' 'visibility: shared'
bash "$PROJECT" --source="$E2" --repo="$DREPO2"
[ -f "$DREPO2/.claude/skills/manual/SKILL.md" ] || { echo "FAIL: stale-removal deleted a hand-written skill"; exit 1; }

# --- E. resource semantics: non-executable resource is copied ----------------
E="$TMP/e"; EREPO="$TMP/erepo"; mkdir -p "$E" "$EREPO"
printf '%s\n' 'reference data' > "$E/data.txt"
printf '%s\n' '#!/usr/bin/env bash' > "$E/run.sh"
{
    printf '%s\n' '---' 'id: withres' 'description: withres proc' \
        'fallback: "wv guide --procedure=withres"' 'adapters: [claude]' 'visibility: shared' \
        'claude_skill: wv-withres' 'resources:' \
        '  - path: data.txt' \
        '  - path: run.sh' '    executable: true' \
        '---' '# body' '' \
        '- a body bullet is not a resource item' \
        '- path: body-text.txt, in the body, is not a resource either'
} > "$E/withres.md"
# resources as the LAST frontmatter key: every parser stops at the closing ---
# (wv-8cd9d9); before, the body's list items failed as malformed resources.
"$GEN" --source="$E" --check >/dev/null || { echo "FAIL: body list read as resource items"; exit 1; }
bash "$PROJECT" --source="$E" --repo="$EREPO"
[ -f "$EREPO/.claude/skills/wv-withres/data.txt" ] || { echo "FAIL: non-executable resource not copied"; exit 1; }
[ ! -x "$EREPO/.claude/skills/wv-withres/data.txt" ] || { echo "FAIL: non-executable resource gained exec bit"; exit 1; }
[ -x "$EREPO/.claude/skills/wv-withres/run.sh" ] || { echo "FAIL: executable resource missing exec bit"; exit 1; }
[ ! -e "$EREPO/.claude/skills/wv-withres/body-text.txt" ] || { echo "FAIL: a body line was projected as a resource"; exit 1; }

# --- F. Codex ownership: deleted managed entry pruned, manual entry preserved -
F="$TMP/f"; FREPO="$TMP/frepo"; mkdir -p "$F" "$FREPO"
mkproc "$F" delproc '[codex]' 'visibility: shared'
bash "$PROJECT" --source="$F" --repo="$FREPO"
ftmp=$(mktemp "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
jq '.procedures += [{id:"manualx",description:"hand-authored",fallback:"x"}]' "$FREPO/.codex/weave.json" > "$ftmp" && mv "$ftmp" "$FREPO/.codex/weave.json"
rm "$F/delproc.md"   # procedure deleted from canonical source
bash "$PROJECT" --source="$F" --repo="$FREPO"
[ "$(jq -r '[.procedures[].id] | index("delproc")' "$FREPO/.codex/weave.json")" = "null" ] || { echo "FAIL: deleted codex entry not pruned"; exit 1; }
[ "$(jq -r '[.procedures[].id] | index("manualx")' "$FREPO/.codex/weave.json")" != "null" ] || { echo "FAIL: manual codex entry not preserved"; exit 1; }

# --- G. Resources removed from a contract are reconciled out of the skill dir -
G="$TMP/g"; GREPO="$TMP/grepo"; mkdir -p "$G" "$GREPO"
printf 'keep\n' > "$G/keep.txt"; printf 'drop\n' > "$G/drop.txt"
gproc() { # resources-block-lines...
    { printf '%s\n' '---' 'id: gres' 'description: gres proc' 'fallback: "wv guide --procedure=gres"' \
        'adapters: [claude]' 'visibility: shared' 'claude_skill: wv-gres' 'resources:'; printf '%s\n' "$@"; printf '%s\n' '---' '# body'; } > "$G/gres.md"
}
gproc '  - path: keep.txt' '  - path: drop.txt'
bash "$PROJECT" --source="$G" --repo="$GREPO"
[ -f "$GREPO/.claude/skills/wv-gres/drop.txt" ] || { echo "FAIL: resource not copied on first projection"; exit 1; }
gproc '  - path: keep.txt'   # drop.txt removed from contract
bash "$PROJECT" --source="$G" --repo="$GREPO"
[ -f "$GREPO/.claude/skills/wv-gres/keep.txt" ] || { echo "FAIL: kept resource missing after update"; exit 1; }
[ ! -e "$GREPO/.claude/skills/wv-gres/drop.txt" ] || { echo "FAIL: removed resource not reconciled out"; exit 1; }

# --- H. validate-before-mutate: unsafe path is rejected (no projection) -------
H="$TMP/h"; HREPO="$TMP/hrepo"; mkdir -p "$H" "$HREPO"
printf '%s\n' '---' 'id: hres' 'description: hres' 'fallback: "wv guide --procedure=hres"' \
    'adapters: [claude]' 'visibility: shared' 'claude_skill: wv-hres' 'resources:' '  - path: ../escape.sh' '---' '# body' > "$H/hres.md"
if bash "$PROJECT" --source="$H" --repo="$HREPO" 2>/dev/null; then echo "FAIL: traversal resource path not rejected"; exit 1; fi

# --- I. basename collision across resources is rejected ----------------------
I="$TMP/i"; IREPO="$TMP/irepo"; mkdir -p "$I/a" "$I/b" "$IREPO"
printf 'x\n' > "$I/a/dup.txt"; printf 'y\n' > "$I/b/dup.txt"
printf '%s\n' '---' 'id: ires' 'description: ires' 'fallback: "wv guide --procedure=ires"' \
    'adapters: [claude]' 'visibility: shared' 'claude_skill: wv-ires' 'resources:' '  - path: a/dup.txt' '  - path: b/dup.txt' '---' '# body' > "$I/ires.md"
if bash "$PROJECT" --source="$I" --repo="$IREPO" 2>/dev/null; then echo "FAIL: basename collision not rejected"; exit 1; fi

# --- J. unknown adapter name is rejected (exact allowlist, no substring) ------
J="$TMP/j"; JREPO="$TMP/jrepo"; mkdir -p "$J" "$JREPO"
mkproc "$J" jres '[notcodex]' 'visibility: shared'
if bash "$PROJECT" --source="$J" --repo="$JREPO" 2>/dev/null; then echo "FAIL: unknown adapter 'notcodex' not rejected"; exit 1; fi

# --- K. Codex same-id collision: manual entry must never be adopted silently --
K="$TMP/k"; KREPO="$TMP/krepo"; mkdir -p "$K" "$KREPO/.codex"
mkproc "$K" owned '[codex]' 'visibility: shared'
printf '%s\n' '{"schema":"weave.codex.v1","procedures":[{"id":"owned","description":"manual","fallback":"manual"}]}' > "$KREPO/.codex/weave.json"
if bash "$PROJECT" --source="$K" --repo="$KREPO" 2>/dev/null; then echo "FAIL: same-id manual Codex entry was adopted"; exit 1; fi
[ "$(jq -r '.procedures[0].fallback' "$KREPO/.codex/weave.json")" = manual ] || { echo "FAIL: manual Codex entry changed"; exit 1; }

# --- L. Resource sub-schema: malformed item and executable value fail ---------
L="$TMP/l"; mkdir -p "$L"
printf '%s\n' '---' 'id: malformed' 'description: malformed' 'fallback: "wv guide --procedure=malformed"' \
    'adapters: [claude]' 'visibility: shared' 'claude_skill: wv-malformed' 'resources:' '  - bogus: data.txt' '---' '# body' > "$L/malformed.md"
if "$GEN" --source="$L" --check >/dev/null 2>&1; then echo "FAIL: malformed resource item accepted"; exit 1; fi
printf '%s\n' 'data' > "$L/data.txt"
printf '%s\n' '---' 'id: malformed' 'description: malformed' 'fallback: "wv guide --procedure=malformed"' \
    'adapters: [claude]' 'visibility: shared' 'claude_skill: wv-malformed' 'resources:' '  - path: data.txt' '    executable: maybe' '---' '# body' > "$L/malformed.md"
if "$GEN" --source="$L" --check >/dev/null 2>&1; then echo "FAIL: non-boolean executable accepted"; exit 1; fi

# --- M. Empty/nested adapter/resource contracts are rejected ------------------
M="$TMP/m"; mkdir -p "$M/sub"
printf '%s\n' 'nested' > "$M/sub/data.txt"
printf '%s\n' '---' 'id: emptyadapters' 'description: empty adapters' 'fallback: "wv guide --procedure=emptyadapters"' \
    'adapters: []' 'visibility: shared' '---' '# body' > "$M/empty.md"
if "$GEN" --source="$M" --check >/dev/null 2>&1; then echo "FAIL: empty adapters accepted"; exit 1; fi
printf '%s\n' '---' 'id: nestedresource' 'description: nested resource' 'fallback: "wv guide --procedure=nestedresource"' \
    'adapters: [claude]' 'visibility: shared' 'claude_skill: wv-nested' 'resources:' '  - path: sub/data.txt' '---' '# body' > "$M/nested.md"
rm "$M/empty.md"
if "$GEN" --source="$M" --check >/dev/null 2>&1; then echo "FAIL: nested resource accepted"; exit 1; fi

# --- N. Full-set preflight: later collision leaves earlier procedure untouched -
N="$TMP/n"; NREPO="$TMP/nrepo"; mkdir -p "$N" "$NREPO/.claude/skills/manual"
mkproc "$N" first '[claude]' 'visibility: shared' 'claude_skill: wv-first'
mkproc "$N" second '[claude]' 'visibility: shared' 'claude_skill: manual'
printf '%s\n' '---' 'name: manual' '---' '# hand written' > "$NREPO/.claude/skills/manual/SKILL.md"
if bash "$PROJECT" --source="$N" --repo="$NREPO" 2>/dev/null; then echo "FAIL: late collision accepted"; exit 1; fi
[ ! -e "$NREPO/.claude/skills/wv-first" ] || { echo "FAIL: earlier procedure mutated before late collision"; exit 1; }

# --- P. AGENTS.md index is marker-gated and universal (wv-6ef83b) -----------
P="$TMP/p"; PREPO="$TMP/prepo"; mkdir -p "$P" "$PREPO"
mkproc "$P" codexonly '[codex]' 'visibility: shared'
mkproc "$P" everywhere '[claude, codex, copilot]' 'visibility: shared' 'claude_skill: wv-everywhere'
mkproc "$P" draftonly '[codex]' 'visibility: shared' 'status: draft'
# no AGENTS.md: never created
bash "$PROJECT" --source="$P" --repo="$PREPO"
[ ! -e "$PREPO/AGENTS.md" ] || { echo "FAIL: projector created AGENTS.md"; exit 1; }
# AGENTS.md without markers: byte-identical afterwards (user-owned)
printf '%s\n' '# Our agents' 'hand text only' > "$PREPO/AGENTS.md"
cp "$PREPO/AGENTS.md" "$TMP/agents.before"
bash "$PROJECT" --source="$P" --repo="$PREPO"
cmp -s "$PREPO/AGENTS.md" "$TMP/agents.before" || { echo "FAIL: AGENTS.md without markers was modified"; exit 1; }
# AGENTS.md with markers: block refreshed, hand text kept, every shared ready
# procedure listed whatever its adapters, drafts never
printf '%s\n' '# Our agents' 'hand text above' '<!-- BEGIN WEAVE PROCEDURES -->' 'stale line' \
    '<!-- END WEAVE PROCEDURES -->' 'hand text below' > "$PREPO/AGENTS.md"
bash "$PROJECT" --source="$P" --repo="$PREPO" --agent=claude
grep -qxF 'hand text above' "$PREPO/AGENTS.md" && grep -qxF 'hand text below' "$PREPO/AGENTS.md" \
    || { echo "FAIL: AGENTS.md hand text not preserved"; exit 1; }
! grep -qxF 'stale line' "$PREPO/AGENTS.md" || { echo "FAIL: AGENTS.md block not refreshed"; exit 1; }
grep -qF 'wv guide --procedure=codexonly' "$PREPO/AGENTS.md" \
    || { echo "FAIL: AGENTS.md index omits a codex-only procedure (must be universal, even for --agent=claude)"; exit 1; }
grep -qF 'wv guide --procedure=everywhere' "$PREPO/AGENTS.md" || { echo "FAIL: AGENTS.md index omits a shared procedure"; exit 1; }
! grep -qF 'wv guide --procedure=draftonly' "$PREPO/AGENTS.md" || { echo "FAIL: draft procedure listed in AGENTS.md"; exit 1; }

# --- O. Repository-class guard precedes every direct projection write --------
O="$TMP/o"; OREPO="$TMP/orepo"; mkdir -p "$O" "$OREPO"
git -C "$OREPO" init -q
git -C "$OREPO" remote add origin git@github.com:example/fork.git
git -C "$OREPO" remote add upstream https://github.com/upstream/canonical.git
mkproc "$O" guarded '[claude, codex, copilot]' 'visibility: shared' 'claude_skill: wv-guarded'
before=$(find "$OREPO" -path "$OREPO/.git" -prune -o -type f -print | sort)
if bash "$PROJECT" --source="$O" --repo="$OREPO" 2>/dev/null; then
    echo "FAIL: direct projector accepted vendored-upstream repository"
    exit 1
fi
after=$(find "$OREPO" -path "$OREPO/.git" -prune -o -type f -print | sort)
[ "$before" = "$after" ] || { echo "FAIL: repository-class refusal mutated projection target"; exit 1; }

# --- Q. Neutral skills surface (.agents/skills, wv-77586c) -------------------
# Written for a run that owns it (section R), byte-identical to the Claude adapter's copy;
# a hand-written neutral skill refuses before any write; a demoted procedure's
# neutral copy is pruned, a hand-written one is kept.
N="$TMP/neutral"; NREPO="$TMP/neutralrepo"; mkdir -p "$N" "$NREPO"
mkproc "$N" neutral '[claude, codex, copilot]' 'visibility: shared' 'claude_skill: wv-neutral'
mkproc "$N" noskill '[codex, copilot]' 'visibility: shared'
bash "$PROJECT" --source="$N" --repo="$NREPO" --agent=codex
grep -qF -- "$MARKER" "$NREPO/.agents/skills/wv-neutral/SKILL.md" \
    || { echo "FAIL: --agent=codex did not write the neutral skill"; exit 1; }
[ ! -e "$NREPO/.claude/skills" ] || { echo "FAIL: --agent=codex wrote the Claude adapter"; exit 1; }
[ "$(ls "$NREPO/.agents/skills")" = wv-neutral ] || { echo "FAIL: a procedure with no skill name reached .agents/skills"; exit 1; }
bash "$PROJECT" --source="$N" --repo="$NREPO" --agent=all
diff -r "$NREPO/.agents/skills/wv-neutral" "$NREPO/.claude/skills/wv-neutral" >/dev/null \
    || { echo "FAIL: neutral and Claude skill copies differ"; exit 1; }
mkdir -p "$NREPO/.agents/skills/mine"; echo '# mine' > "$NREPO/.agents/skills/mine/SKILL.md"
sed_inplace 's/^visibility: shared/visibility: local/' "$N/neutral.md"
bash "$PROJECT" --source="$N" --repo="$NREPO" --agent=claude
[ ! -e "$NREPO/.agents/skills/wv-neutral" ] || { echo "FAIL: demoted neutral skill not pruned"; exit 1; }
[ -f "$NREPO/.agents/skills/mine/SKILL.md" ] || { echo "FAIL: hand-written neutral skill pruned"; exit 1; }
sed_inplace 's/^visibility: local/visibility: shared/' "$N/neutral.md"
mkdir -p "$NREPO/.agents/skills/wv-neutral"; echo '# hand-written' > "$NREPO/.agents/skills/wv-neutral/SKILL.md"
rm -rf "$NREPO/.claude/skills"
if bash "$PROJECT" --source="$N" --repo="$NREPO" --agent=all 2>/dev/null; then
    echo "FAIL: projector overwrote a hand-written neutral skill"; exit 1
fi
[ ! -e "$NREPO/.claude/skills/wv-neutral" ] || { echo "FAIL: neutral collision left a partial Claude write"; exit 1; }
grep -qxF '# hand-written' "$NREPO/.agents/skills/wv-neutral/SKILL.md" || { echo "FAIL: hand-written neutral skill changed"; exit 1; }

# --- R. Neutral skills are opt-in (owner decision on wv-cb5c96) --------------
# Codex and Amp load .agents/skills with no prompt and pi asks for folder trust
# because of it, so it is written only when --agent selects a harness that reads
# it (codex, all, or a comma list naming codex) or when the repository already
# holds a managed copy, the recorded opt-in. --agent takes init-repo's comma list.
R="$TMP/optin"; mkdir -p "$R"
mkproc "$R" optin '[claude, codex, copilot]' 'visibility: shared' 'claude_skill: wv-optin'
RC="$TMP/optin-claude"; mkdir -p "$RC"
bash "$PROJECT" --source="$R" --repo="$RC" --agent=claude
[ -f "$RC/.claude/skills/wv-optin/SKILL.md" ] && [ ! -e "$RC/.agents/skills" ] \
    || { echo "FAIL: a claude-only projection wrote .agents/skills"; exit 1; }
RP="$TMP/optin-copilot"; mkdir -p "$RP"
bash "$PROJECT" --source="$R" --repo="$RP" --agent=copilot
[ ! -e "$RP/.agents/skills" ] || { echo "FAIL: a copilot-only projection wrote .agents/skills"; exit 1; }
RL="$TMP/optin-list"; mkdir -p "$RL"
bash "$PROJECT" --source="$R" --repo="$RL" --agent=claude,codex
grep -qF -- "$MARKER" "$RL/.agents/skills/wv-optin/SKILL.md" && [ -f "$RL/.claude/skills/wv-optin/SKILL.md" ] \
    || { echo "FAIL: --agent=claude,codex did not write both skill surfaces"; exit 1; }
sed_inplace 's/^description: optin proc/description: optin proc revised/' "$R/optin.md"
bash "$PROJECT" --source="$R" --repo="$RL" --agent=claude
grep -qF 'optin proc revised' "$RL/.agents/skills/wv-optin/SKILL.md" \
    || { echo "FAIL: a managed .agents/skills copy was not refreshed under --agent=claude"; exit 1; }
for bad in bogus claude,bogus; do
    if bash "$PROJECT" --source="$R" --repo="$RC" --agent="$bad" 2>/dev/null; then
        echo "FAIL: --agent=$bad accepted"; exit 1
    fi
done
RH="$TMP/optin-hand"; mkdir -p "$RH/.agents/skills/wv-optin"; echo '# mine' > "$RH/.agents/skills/wv-optin/SKILL.md"
bash "$PROJECT" --source="$R" --repo="$RH" --agent=claude \
    || { echo "FAIL: a claude-only projection refused over a hand-written neutral skill it does not own"; exit 1; }
grep -qxF '# mine' "$RH/.agents/skills/wv-optin/SKILL.md" || { echo "FAIL: hand-written neutral skill changed"; exit 1; }

echo 'Results: 49/49 passed'
