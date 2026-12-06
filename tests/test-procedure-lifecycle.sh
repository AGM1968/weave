#!/usr/bin/env bash
# Installed canonical bodies update consumer projections only when projected.
set -euo pipefail
export WV_TEST_SUITE=1  # the user's config.env cannot log this suite's wv calls (wv-6b0f57)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP=$(mktemp -d "${TMPDIR:-/tmp}/tmp.XXXXXXXXXX")
trap 'rm -rf "$TMP"' EXIT
CONFIG="$TMP/config"
REPO="$TMP/repo"
mkdir -p "$CONFIG/procedures" "$CONFIG/lib" "$REPO"
cp "$ROOT/scripts/project-procedures.sh" "$CONFIG/project-procedures.sh"
cp "$ROOT/scripts/gen-procedures.sh" "$CONFIG/gen-procedures.sh"
cp "$ROOT/scripts/lib/wv-repository-class.sh" "$CONFIG/lib/wv-repository-class.sh"
cp "$ROOT/scripts/lib/wv-skill-retirement.sh" "$CONFIG/lib/wv-skill-retirement.sh"
chmod +x "$CONFIG/project-procedures.sh" "$CONFIG/gen-procedures.sh"

write_procedure() {
    local body="$1"
    printf '%s\n' '---' 'id: session' 'description: Session' 'fallback: "wv guide --procedure=session"' \
        'adapters: [claude]' 'visibility: shared' 'claude_skill: wv-session' '---' "$body" > "$CONFIG/procedures/session.md"
}

write_procedure '# Version one'
WV_CONFIG_DIR="$CONFIG" "$CONFIG/project-procedures.sh" --repo="$REPO" --agent=claude
grep -qF '# Version one' "$REPO/.claude/skills/wv-session/SKILL.md"

# Install/update changes the canonical body only; the existing projection remains untouched.
write_procedure '# Version two'
grep -qF '# Version one' "$REPO/.claude/skills/wv-session/SKILL.md"

# init-repo --update's projector phase refreshes the consumer surface.
WV_CONFIG_DIR="$CONFIG" "$CONFIG/project-procedures.sh" --repo="$REPO" --agent=claude
grep -qF '# Version two' "$REPO/.claude/skills/wv-session/SKILL.md"

echo 'Results: 3/3 passed'
