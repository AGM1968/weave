# Weave Workflow Reference

Canonical reference for `wv` — the task graph CLI for AI coding agents. Full docs: `wv guide` (MCP)
| Command list: `wv --help` | Focused help: `wv help <command>` or `wv <command> --help`

## Core Workflow

```txt
wv bootstrap --json               # 0. Session snapshot — status + active + context + ready + learnings
wv search "<topic>"               # 1. Check for existing related work before claiming/creating
wv ready                          # 2. Find unblocked work
wv work <id>                      # 3. Claim it (sets active, enters execute phase)
# ... do the work ...
git commit                        # 4. Commit work files — prepare-commit-msg appends Weave-ID: <id>
wv done <id> --learning="..."     # 5. Complete with learnings (requires attributed commit + evidence)
wv sync --gh                      # 6. Sync graph + GH (may dirty .weave/)
git add .weave/ && git commit     # 7. Commit graph state if dirty
git push                          # 8. MANDATORY before session end
```

Never edit a file without an active node. If `wv status` shows 0 active, run `wv work <id>` or
create a node first.

Open a file with your harness's native file-read before editing it. Shell reads (`cat`/`grep`/`sed`)
and code-search find the spot but do **not** satisfy harness edit-guards — editing a file you only
inspected via a shell command is blocked ("File has not been read"). Grep/partial-read to locate;
native-read the file you will change.

`wv bootstrap --json` replaces 7 separate calls at session start (see Token Awareness). For a quick
mid-session check, use `wv status` (~31 tokens). `git status && wv status` is the manual fallback
when bootstrap is unavailable.

Read `readiness` in the bootstrap output before claiming work. It lists open nodes marked structural
(`metadata.structural: true`: a red gate, a guard that cannot fire, a tool reporting a result it did
not earn) and, in a repository whose check records its result, whether that check is known green for
HEAD. Fix what it lists first: work on a broken framework measures the breakage, not the work. Mark
a node structural with `wv update <id> --metadata '{"structural": true}'`.

**Sandbox shells:** if `wv` is not on PATH (e.g. Codex sandboxes omit `~/.local/bin`), use the
repo-local `./scripts/wv` wrapper — it appends `$HOME/.local/bin` and `$HOME/.cargo/bin` itself. The
Weave Makefile targets apply the same PATH fallback: `make wv-*` and `make check` work without shell
configuration.

**Step 4 — commit attribution:** The `prepare-commit-msg` git hook (installed by `wv-init-repo`)
appends `Weave-ID: <id>` to every commit message automatically. `wv done` verifies this attribution
exists; if the hook was not installed, add the trailer manually or run
`git commit --amend -m "$(git log -1 --format=%B) Weave-ID: <id>"` before closing.

<!-- BEGIN GENERATED: workflow-classes -->
## Command Classes

This table is generated from `templates/workflow-classes.conf`. The pre-action hook uses the same compiled data.

| Class | Members | Enforcement |
| --- | --- | --- |
| Safe lifecycle/read commands | `add,work,ready,status,list,show,sync,load,doctor,bootstrap,search,context,quick,recover` | Bypass pre-action active-node check |
| Close lifecycle commands | `done,ship` | Require active-node check |
| Pre-action hook adapter tool names | `Edit,Write,NotebookEdit,mcp__ide__executeCode,create_file,replace_string_in_file,insert_edit_into_file,multi_replace_string_in_file,edit_notebook_file` | Require active-node check |
| Claude Code runtime path prefixes | `$HOME/.claude/` | Excluded from project-work enforcement |
<!-- END GENERATED: workflow-classes -->

## Commands

| Command                    | What it does                                                                                                              | Key flags                                                                                                      |
| -------------------------- | ------------------------------------------------------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------- |
| `wv ready`                 | List unblocked work                                                                                                       | `--json`, `--count`                                                                                            |
| `wv work <id>`             | Claim node (sets active); use `--reopen` for done nodes                                                                   | `[--reopen]` to explicitly reopen a done node back to tracked work                                             |
| `wv add "<text>"`          | Create node                                                                                                               | `--gh`, `--status=`, `--parent=`, `--kind=`, `--alias=`, `--standalone`                                        |
| `wv done <id>`             | Complete node (auto-closes linked GH issue)                                                                               | `--learning="..."`, `--no-overlap-check`, `--no-gh`                                                            |
| `wv ship <id>`             | Done + sync in one step; pending Git sync is surfaced separately                                                          | `--learning="..."`, `--no-gh`, `--no-overlap-check`                                                            |
| `wv update <id>`           | Modify node                                                                                                               | `--status=`, `--text=`, `--alias=`, `--metadata=`, `--metadata-file=`, `--echo`                                |
| `wv overview`              | Compact graph/session snapshot                                                                                            | `--json`                                                                                                       |
| `wv help <command>`        | Focused help for one command                                                                                              | Also available as `wv <command> --help`                                                                        |
| `wv bootstrap`             | Session-start composite: status + readiness + active + context + ready + learnings                                        | `--json` (run-cached, 45s TTL)                                                                                 |
| `wv touch`                 | Fire-and-forget intent write (zero stdout)                                                                                | `--intent="TEXT"`, `--files=path1,path2` (record edited paths in node_files)                                   |
| `wv quick "<text>"`        | Track trivial work (create active → commit → done)                                                                        | `--learning="..."`                                                                                             |
| `wv show <id>`             | Node details + blockers                                                                                                   | `--json`                                                                                                       |
| `wv list`                  | Non-done nodes — capped 50 (~120 tok). Always emits alternatives footer. Prefer `wv ready` / `wv query` / `wv search`.    | `--all`, `--status=`, `--json`                                                                                 |
| `wv block <id> --by=<id>`  | Add dependency edge                                                                                                       | `--context='{...}'`                                                                                            |
| `wv tree`                  | Epic → feature → task hierarchy                                                                                           | `--active`, `--depth=N`, `--mermaid`                                                                           |
| `wv path <id>`             | Ancestry chain                                                                                                            | `--format=chain`                                                                                               |
| `wv plan <file>`           | Import markdown as epic + tasks                                                                                           | `--sprint=N`, `--gh`, `--dry-run`                                                                              |
| `wv context <id> --json`   | Context pack (blockers, ancestors, pitfalls)                                                                              | Cached per session                                                                                             |
| `wv discover <id> --json`  | Blindspot report: known facts/gaps/prior learnings plus bounded candidate unknowns                                        | `--depth=N`, `--limit=N`                                                                                       |
| `wv search <query>`        | Full-text search across graph nodes                                                                                       | `--json`, `--status=`                                                                                          |
| `wv index [path]`          | Index code files into brain.db for hybrid search                                                                          | `--ext=`, `--no-embed`, `--json`                                                                               |
| `wv search --code <query>` | Hybrid code search (BM25 + cosine RRF) over indexed chunks                                                                | `--mode=hybrid\|fts\|vector`, `--graph`, `--json`                                                              |
| `wv status`                | Compact status (active/ready/blocked counts)                                                                              |                                                                                                                |
| `wv learnings`             | Show captured decisions/patterns/pitfalls                                                                                 | `--category=`, `--grep=`, `--dedup`                                                                            |
| `wv link <from> <to>`      | Create semantic edge                                                                                                      | `--type=`, `--context='{...}'`                                                                                 |
| `wv unlink <from> <to>`    | Remove a semantic edge                                                                                                    | `--type=`                                                                                                      |
| `wv edges <id>`            | Inspect all edges touching a node                                                                                         | `--type=`, `--json`                                                                                            |
| `wv related <id>`          | Explore N-hop neighborhood of a node                                                                                      | `--type=`, `--direction=`, `--depth=N`, `--json`                                                               |
| `wv refs <file\|-t text>`  | Extract Weave node references from text; optionally create edges                                                          | `--link`, `--from=<id>`, `--json`, `--max=N`                                                                   |
| `wv health`                | System health check with score                                                                                            | `--json`, `--verbose`, `--fix`, `--history[=N]`                                                                |
| `wv audit-pitfalls`        | List all pitfall learnings with resolution status                                                                         |                                                                                                                |
| `wv guide`                 | Workflow quick reference (in-terminal cheat sheet)                                                                        | `--topic=workflow\|github\|learnings\|context\|routing\|mcp\|verification\|instrumentation\|config\|discovery` |
| `wv reindex`               | Rebuild the full-text search index                                                                                        |                                                                                                                |
| `wv sync`                  | Dump to `.weave/state.sql`                                                                                                | `--gh` for GH sync, `--mode=fast\|full\|repair`, `--node=<id>`, `--dry-run`                                    |
| `wv load`                  | Restore from `.weave/state.sql`, then replay `.weave/deltas/`                                                             | Run by session start hook                                                                                      |
| `wv prune`                 | Archive done nodes >48h                                                                                                   | `--age=`, `--orphans-only`, `--dry-run`                                                                        |
| `wv unarchive <id>`        | Restore a pruned node from `.weave/archive/` to live graph                                                                | `--dry-run`                                                                                                    |
| `wv quality scan`          | Scan repo for complexity + churn                                                                                          | `--exclude=`, `--json`                                                                                         |
| `wv quality hotspots`      | Ranked hotspot report                                                                                                     | `--top=N`, `--json`                                                                                            |
| `wv findings <sub>`        | Historical finding promotion/list workflow                                                                                | `list`, `promote`                                                                                              |
| `wv query [pred...]`       | Predicate-based graph reader (key=val, HAS, MATCH, IN, edge-type=)                                                        | `--format=table\|json\|short`, `--limit=N`, `--order=recent\|hygiene`                                          |
| `wv session-summary`       | Session hygiene score (0-100) + nodes created/completed/learnings                                                         |                                                                                                                |
| `wv digest`                | One-line health summary (cheaper than `wv health`)                                                                        | `--json`                                                                                                       |
| `wv cache`                 | Claude prompt-cache diagnostics (read vs creation ratio per session)                                                      | `--sessions=N`, `--all`, `--json`                                                                              |
| `wv hotzone list`          | List all active graph DB directories with node count and owner                                                            | `--json`                                                                                                       |
| `wv hotzone gc`            | Quarantine orphan hot-zone dirs (repo known deleted); purge after retention; `wv hotzone restore` undoes                  | `--dry-run`                                                                                                    |
| `wv compact`               | Retire replayed deltas through Stage A; without --pre-cutover it refuses (age mode retired)                               | `--pre-cutover`, `--dry-run`                                                                                   |
| `wv doctor`                | Installation health check (deps, hooks, ghost settings, matchers)                                                         | `--json`, `--repair`                                                                                           |
| `wv recover`               | Resume interrupted ship/sync flows; list orphaned active nodes                                                            | `--auto`, `--session`, `--json`                                                                                |
| `wv delete <id>`           | Permanently remove a node (closes linked GH issue)                                                                        | `--force`, `--dry-run`, `--no-gh`                                                                              |
| `wv preflight <id>`        | Machine-readable blockers, contradictions, readiness check for a node                                                     | returns JSON                                                                                                   |
| `wv clean-ghosts`          | Remove edges that reference deleted nodes                                                                                 | `--dry-run`                                                                                                    |
| `wv edge-types`            | List valid semantic edge types with live edge counts; `--broken` lists stored edges that break an invariant, with repairs | `--stats`, `--json`, `--broken`                                                                                |
| `wv self-update`           | Refresh installed wv from source clone recorded at install time                                                           |                                                                                                                |

`--standalone` persists `metadata.standalone=true`. `wv health` excludes intentional standalones
from `orphan_nodes` and reports them separately as `intentional_standalones`.

## Node Statuses

| Status             | Meaning                              |
| ------------------ | ------------------------------------ |
| `todo`             | Ready unless blocked                 |
| `active`           | Claimed, in progress                 |
| `done`             | Completed — auto-unblocks dependents |
| `blocked`          | Waiting on another node              |
| `blocked-external` | Waiting on external dep (API, human) |

Lifecycle: `todo` → `active` → `done`. Set `blocked` via `wv block`.

Each node has a kind: epic, feature, task, finding, decision, plan, memory or session_history. Set
it with `--kind=` on `wv add` or `wv update`; without it, the kind comes from the text prefix
(`epic(`, `Plan:`), else task. A change type such as `fix` or `refactor` belongs in the text prefix,
not the kind. A node does not close while an `implements` child is still open, unless the child is
parked (`metadata.deferred` with a `deferred_reason`) or resolved.

## Context Packs

Run `wv context <id> --json` before starting complex work:

- **Cached per session** — second call is ~40% faster
- **Auto-invalidates** — cache clears when edges change
- **Limited output** — top 5 related, top 3 pitfalls (prevents context explosion)
- **Nested learnings** — ancestors include decision/pattern/pitfall from metadata

## Work Loop

Tracked work runs four phases: intake, context, execute, close.

- **Intake.** Work a named node (`wv work <id>`), create one from a description, or pick from
  `wv bootstrap --json` / `wv ready --json`. A `todo` or `blocked` node is claimable; claiming an
  `active` one warns; a `done` one needs `wv work <id> --reopen`. A GitHub issue is read with
  `gh issue view <n>` and worked through its linked node, created with `wv add --gh` when it has
  none. A description too vague to act on (under five words, no action verb) is clarified before the
  node is created (`wv guide --procedure=clarify-spec`).
- **Context.** `wv context <id> --json` before planning or coding. A contradiction is a hard stop:
  resolve it with `wv resolve` first. An unresolved blocker is a stop: work the blocker or remove
  the dependency. Read the ancestors, related nodes and pitfalls it surfaces. Done criteria are set
  before the claim (`wv guide --procedure=quality-gate`); a non-trivial change gets its risks named
  first (`wv guide --procedure=pre-mortem`).
- **Execute.** Edges say what to read: a `references` edge of weight 0.7 or more is read before
  editing, an `implements` edge is the spec to verify against, and a `supersedes` or `obsoletes`
  edge means stop unless the override is deliberate. Locate code with a bounded search
  (`wv guide --procedure=code-search`) and check the plan's assumptions before building on them
  (`wv guide --procedure=blindspot-pass`). Record progress between larger steps with
  `wv touch <id> --intent="..."` instead of re-emitting context.
- **Close.** Show the fix holds (`wv guide --procedure=verify-before-fixed`), commit, then `wv done`
  with a structured learning and verification evidence (see Learnings), then sync and push.

Execution returns to context when the graph changes under it:

| Trigger         | Graph change                 | Action                                       |
| --------------- | ---------------------------- | -------------------------------------------- |
| New blocker     | `wv block`                   | Re-query context; resolve the blocker first  |
| Contradiction   | `wv link --type=contradicts` | Hard stop; resolve with `wv resolve`         |
| Scope expansion | a child node is created      | Block the current node on the child; work it |

Editing files unrelated to the node is scope expansion: create a child node. A defect that surfaces
is not scope expansion and is not deferred (`wv guide --procedure=scope-and-conventions`). The same
approach failing twice is a signal to change strategy or record a blocker node, not to try a third
time (the retry limit: `wv guide --procedure=session`).

## Edge Context

Edges carry a `context` JSON field. Auto-generated summaries use node aliases and are marked
`auto: true`. For edges with semantic meaning, provide explicit context:

```bash
wv link wv-A wv-B --type=blocks --context='{"reason":"Auth API must deploy before client"}'
wv block wv-A --by=wv-B --context='{"reason":"Depends on schema migration"}'
wv resolve A B --winner=A --rationale="Winner has broader scope"
```

- **Auto-context** (`{"summary":"fix-auth blocks deploy","auto":true}`) — scannable at a glance
- **Explicit context** (`{"reason":"..."}`) — semantic, non-derivable, always preserved on re-link
- **Backfill** — `wv health --fix` enriches all empty edges with auto-context

## Procedures

Procedures are harness-agnostic how-to content kept out of standing context. Each lives once as a
canonical source (`templates/procedures/<id>.md` → installed `$CONFIG_DIR/procedures/<id>.md`) and
is projected into each harness's native surface (Claude skill, `.codex/weave.json`, Copilot
instructions). Every procedure resolves anywhere via its fallback command, which serves the
installed canonical body; a pointer keeps working after `wv init-repo`.

| Procedure             | Description                                                              | Fallback                                   |
| --------------------- | ------------------------------------------------------------------------ | ------------------------------------------ |
| `session`             | Session-context management — 5-option framework, rewind, compact, phases | `wv guide --procedure=session`             |
| `agent-memory`        | Agent memory model and per-agent memory surfaces                         | `wv guide --procedure=agent-memory`        |
| `repair`              | Turn workflow defects into tracked remediation                           | `wv guide --procedure=repair`              |
| `subagents`           | Delegate bounded work with inherited graph context                       | `wv guide --procedure=subagents`           |
| `rules`               | Advisory workflow discipline                                             | `wv guide --procedure=rules`               |
| `epic-decompose`      | Break an epic into features and tasks with parent edges and blocking     | `wv guide --procedure=epic-decompose`      |
| `quality-gate`        | Recover from a GraphPolicyViolation (CC threshold) blocking `wv done`    | `wv guide --procedure=quality-gate`        |
| `graph-hygiene`       | Health checks, pruning, orphan classification, stale-node cleanup        | `wv guide --procedure=graph-hygiene`       |
| `precommit-gate`      | Impact-scoped pre-commit test gate + CI `.weave/` hygiene                | `wv guide --procedure=precommit-gate`      |
| `code-search`         | Two-surface code/graph search and `wv ready` re-ranking                  | `wv guide --procedure=code-search`         |
| `discovery-routing`   | Conditional graph, code, impact, and inspection routing                  | `wv guide --procedure=discovery-routing`   |
| `blindspot-pass`      | Unknown-taxonomy pass before implementation with release and MCP probes  | `wv guide --procedure=blindspot-pass`      |
| `design-audits`       | Five audits before committing: outcomes, dimensions, facts, mechanisms   | `wv guide --procedure=design-audits`       |
| `verify-before-fixed` | Show a fix holds: the test failing without it, the expected failures     | `wv guide --procedure=verify-before-fixed` |
| `cutover`             | Migrate a repository to causal delta ordering with `wv cutover`          | `wv guide --procedure=cutover`             |

All procedure bodies live only in their canonical file and are reachable through their fallback.

A repository can author its own procedures in `.weave/procedures/<id>.md`, under the same contract
(the file name is the id). They are this repository's lessons and conventions, never shipped and
never installed for other repositories. `wv guide --procedure=<id>` reads the repository's file
first; one with a package procedure's id replaces it here. A repository procedure without
`visibility: shared` is read only through its fallback; a shared one projects into this repository's
surfaces on `wv init-repo --update`, and `wv doctor` reports a projection that is out of date.

## GitHub Integration

```bash
wv add "Fix auth bug" --gh          # Create node + GH issue (linked)
wv done <id>                        # Closes node AND linked GH issue
wv sync --gh                        # Sync all nodes ↔ GH issues
```

Always use `--gh` when work should be visible in GitHub. `wv done` auto-closes linked issues.

### Sync modes (`--mode=fast|full|repair`)

`wv sync --gh` accepts a mode flag that controls scope and recovery behaviour:

| Mode     | When                                                                 | Behaviour                                                                                                             |
| -------- | -------------------------------------------------------------------- | --------------------------------------------------------------------------------------------------------------------- |
| `fast`   | Default for `wv ship`                                                | Bounded to focus node + parent + children + blockers; skips Phase 2/3                                                 |
| `full`   | Manual exhaustive reconcile; suspected drift; bulk import            | Walks every node and issue (slowest, most thorough)                                                                   |
| `repair` | After a timeout/Ctrl-C/crash mid-sync — `wv recover` recommends this | Same scope as `full` but resumes from `.weave/repair-checkpoint.json`; SIGINT/SIGTERM print the resume hint to stderr |

The checkpoint is removed on clean completion. To reset it manually:

```bash
rm -f .weave/repair-checkpoint.json
wv sync --gh --mode=full
```

## Learnings

```bash
wv done <id> --learning="decision: what was chosen | pattern: reusable technique | pitfall: gotcha to avoid"
```

Good learnings are specific, actionable, and scoped to a concrete context. Every close carries one,
trivial work included (there is no `--skip-learnings`). For non-trivial work, draft it with the
`learning-curator` agent, or the `weave_learnings` MCP tool, from the node text, the files changed
and a summary of the work. A close also needs verification evidence (tests passed, a build, a manual
check); `--skip-verification` is for trivial work only. When the evidence and the learning are
already in hand, `--no-overlap-check` closes without the learning-overlap prompt.

## Memory

Durable cross-agent memory lives in the graph. Each harness also keeps memory of its own (Claude
memory files, Codex's memory store, Copilot's); that is evidence about one host's sessions, which
`wv memory scan` and `wv memory import` bring in as candidates for review.

```bash
wv bootstrap --json                   # .memory: one index line per active memory
wv memory recall --agent=all --json   # the full text; read it before relying on a memory
wv remember "<text>"                  # capture durable project knowledge every agent needs
wv memory review <id> --verdict=promote|merge|reject|verify --reason="<why>"
wv memory review <id> --verdict=graduate --reason="<why>" --target=<repo path>  # a repo surface carries it now
```

Remember what every agent working here needs: rules, hazards, architecture facts, owner rulings.
Leave out advice about one harness's own tools, which belongs in that host's memory, and
point-in-time status, which the graph's nodes already hold. Write the first sentence to stand on its
own: the projections and `wv bootstrap` show it as the memory's index line. MCP clients use
`weave_bootstrap`, `weave_memory_recall` and `weave_remember`. Procedure:
`wv guide --procedure=agent-memory`.

## Enforcement

Hooks and the CLI enforce active-node, close, and verification invariants. For advisory workflow
discipline and repair/delegation guidance, use the Procedures index above.

Claude Code hooks (`~/.claude/settings.json`, `.claude/hooks/*`) and Codex hooks
(`.codex/hooks.json`, opt-in via `wv init-repo --agent=codex --codex-hooks`) are separate host
surfaces with independent config, trust review, and lifecycle events — one does not fire for the
other. Both call the same shared dispatcher (`wv hook dispatch --event=<event>`) so enforcement
logic is not duplicated per-host; only the adapter differs. `wv doctor --agent` reports each host's
hook/config state independently.

## Repair Workflow

When execution reveals a workflow problem (broken hook, stale guidance, close-time friction, or a
missing guardrail), turn the defect into tracked remediation rather than fixing it silently:

1. Fix it in the current node only if it directly blocks safe completion.
2. Otherwise create a tracked repair node: `wv add "task: ..." --gh --parent=<feature-or-epic>`.
3. If current work depends on the fix, block it: `wv block <current-id> --by=<repair-id>`.
4. Save a trail before continuing:
   `wv trails save --msg="Detected workflow issue, created repair node, next step is ..."`.

For a GitHub sync interrupted by a timeout, Ctrl-C, or crash, resume with
`wv sync --gh --mode=repair` (see Sync modes above).

### Untrack runtime files once after upgrading

Repositories scaffolded before rc.16 may have committed machine-local runtime files under `.weave/`,
most often `.weave/.applied_deltas`, which every `wv load` rewrites. While they stay tracked, a
read-only `wv` call leaves `git status` dirty, and a clone that is behind cannot
`git pull --ff-only` until the file is restored. `wv init-repo --update` adds them to `.gitignore`,
but git keeps tracking a file that was committed before it was ignored. The update names those files
and prints the command:

```bash
git rm --cached -- .weave/.applied_deltas && git commit -m 'chore(weave): untrack runtime files'
```

Run the printed command once per repository, with the file list it shows; the files stay on disk.
After that commit, hydrating and read-only calls leave the tree clean and pulls fast-forward. Other
clones pick the untrack up on their next pull; until then a local `.applied_deltas` change blocks
that pull; restore it first with `git checkout -- .weave/.applied_deltas`. That pull removes the
clone's copy, which is safe: the file is a record of the last replay, never trusted to skip one, and
the next `wv load` writes it again.

### Resumable close (`needs_human_verification`)

When `wv done` cannot auto-verify a close, the node is not lost: it is captured in a `pending_close`
state and flagged `needs_human_verification` rather than blocking the agent. Resume the close with
explicit human approval once the evidence is in hand. This keeps non-interactive agent flows from
hanging on close-time prompts while preserving the verification gate.

## Graph Persistence

The live graph is a database in the hot zone, a tmpfs a reboot clears. Every `wv` write publishes
its change as a new file under `.weave/deltas/`. A write that cannot publish says so on stderr, and
`wv add` and `wv done` refuse with `NOT PERSISTED` and a non-zero exit. The tracked snapshot
(`.weave/state.sql`, `nodes.jsonl`, `edges.jsonl`) is rewritten only by `wv sync`, an
auto-checkpoint commit and `wv load`; ordinary writes leave no tracked file modified.

- **Branch switch.** `git checkout` is not refused over graph state. Deltas not yet committed are
  untracked files and stay in the working tree, and the hot-zone graph is shared by every branch;
  the next `wv sync` or checkpoint on the new branch writes it into that branch's snapshot.
- **Crash or reboot.** `wv load` (run by the session-start hook) rebuilds the graph from `state.sql`
  and then replays every delta: each write that reported success comes back. File attribution
  recorded with `wv touch --files` reaches disk only with the snapshot; run `wv sync` to keep it
  across a reboot.
- **Concurrent trails.** `.weave/trails.md` merges through the `wv-trails` driver that
  `wv init-repo` registers: both sides' notes and completion records are kept, and the generated
  sections are rebuilt by the next `wv trails save`.

## Session End Behavior

The stop hook has one hard block; everything else soft-warns:

- **Active node open** → hard block. Close with `wv done <id> --learning="..."` first.
- **Uncommitted changes** → soft warning, does not block.
- **Unpushed commits / dirty .weave/** → soft warning. Run `git push` or `/close-session`.

No network calls in the hook (wv sync / git push belong in `/close-session`, not stop hook). The
`/close-session` skill handles the full protocol (sync, commit, push). Invoke it only when the work
is done — a soft warning is not a signal to stop working.

The session-end hook (`wv hook dispatch --event=SessionEnd`, on hosts that register it) runs only
fast local steps: prune, a local `wv sync`, a `.weave/` checkpoint commit and clearing the crash
sentinel. It never runs `wv sync --gh` or `git push`. Before you end a session, run
`wv sync --gh && git push` on any host, or `make wv-close` where the Weave Makefile is installed.

## Skills

- `/weave [<id>|<text>]` — Graph-first orchestrator (primary interface)
- `/trails [<id>]` — Session memory capsule
- `/close-session` — End-of-session sync + push protocol

### Local Skills

Create project-specific skills by adding a `SKILL.md` file in `.claude/skills/<name>/`:

```bash
mkdir -p .claude/skills/my-skill
cat > .claude/skills/my-skill/SKILL.md << 'EOF'
---
name: my-skill
description: "What it does. Use when <trigger condition>."
---

# My Skill

Instructions here. Agents that support .claude/skills/ discover this automatically.
EOF
```

- **Skills** are auto-discovered from `.claude/skills/` by supporting agents (Claude Code, etc.) —
  no registration needed
- **Agents without skill support** (e.g. VS Code Copilot) use MCP tools or `copilot-instructions.md`
  instead
- Local skills are committed to git and shared with your team
- `wv init-repo --update` preserves user-created skills (only updates Weave-shipped ones)

## Agents

The default `weave` MCP server exposes all 45 tools. When `weave-inspect` is also registered,
read-only agents can use its 17-tool inspect subset.

- **weave-guide** — Workflow best practices, anti-patterns (session lifecycle tools)
- **epic-planner** — Strategic planning, scope, dependencies, risks (graph mutation tools)
- **learning-curator** — Extract learnings, retrospective analysis (read-only inspect tools)
