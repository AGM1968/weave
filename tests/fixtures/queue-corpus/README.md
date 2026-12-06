# Queue classification corpus

Frozen graph snapshots with expected labels for the read-only work-order queue (node `wv-5099c3`,
step S0 of the work-order proposal `wv-c918c4`). `tests/lib/queue-corpus-check.py` validates the
corpus and `tests/test-queue-corpus.sh` runs the validator.

## Fixture format

Each `NN-name.json` file is one graph shape:

- `graph`: nodes (`id`, `text`, `status`, `metadata`) and edges (`source`, `target`, `type`), in the
  same shape the graph exports. Edge types and node kinds are the contract values.
- `observations`: facts that are not stored in the graph but that the queue receives. These are the
  observing actor, the actors proven live on this host, the test cost per node, and the count of
  commit trailers per node. An `environment` observation names its provider and reports each
  environment requirement `available` or `absent`.
- `repository`: when present, the repository configuration the queue reads, such as the `approvers`
  that hold each approval role.
- `expected`: one label for every open node, with three separate axes (`disposition`, `work_class`,
  `leverage`). A label can also list the reason codes and caveats the queue must emit, plus field
  values such as `test_cost` or `evidence_stage`.
- `expected_order`: when present, the order of the runnable nodes.
- `provenance`: the observed date and the node ids the shape was taken from. Only this field may
  cite ids from outside the snapshot.
- `review`: `proposed` until the owner reviews the labels, then `owner-reviewed`.
- `open_questions`: when present, the label choices that still need an owner ruling.

## Labelling rules

The labels are product decisions. Nothing derives them, and the queue's output must never be used to
write or refresh them.

1. Disposition follows the proposal's precedence: structural checks come first, then eligibility and
   claims, then role. Only a graph or schema invariant forces `reconcile`. Text heuristics are
   caveats only.
2. Work class comes from node kind or explicit metadata only. A `decision` node has class
   `decision`, an explicit `work_class` sets the class, and an open parent whose children are all
   done has class `closure`. Every other node is `unknown`. Words in the node text never set a
   class.
3. Leverage comes from edges only. A node with no semantic edge is an `orphan`, whatever its risk.
4. The snapshots keep each shape and drop its content. Text is synthetic, ids are local to the
   fixture, and the validator refuses paths, URLs, hosts, addresses and foreign node ids.

## Reason codes

The validator accepts the codes the proposal defines and eight more that the owner ruled on
2026-11-26, each after a judge panel over graph-history evidence: `claimed_by_self`,
`claimed_by_own_earlier_session`, `path_to_priority_root`, `source_in_evidence_closure`,
`reserved_slot`, `competing_open_plans`, `overlap_candidate`, and `implementation_commits_exist`. A
ninth, `kind_not_ready_work`, followed the Q9 re-run (`wv-d92d61`), and a tenth, `superseded_open`,
the S1c panel (`wv-202a30`). A code proposed later goes in the validator's extension list, which the
summary line reports, until it has a ruling. The owner ruled the three S3b codes on 2026-11-28
(`wv-df53b7`): `approval_required`, `environment_unavailable` and `environment_unknown`, in fixtures
24 to 26.

Five codes are checked against the authority they name, in both directions (`wv-acfa1e`): a label
must carry the code when the authority holds, and must not carry it otherwise. The claim codes
follow the claim policy: `claimed_by_own_earlier_session` covers only the actor's coarse id or the
session's legacy `-s` id, the two holders `wv work --continue` adopts. `invalid_metadata_shape`
follows the node field registry, `missing_semantic_edge` a `superseded_by` value with no
`supersedes` edge, and `suspicious_criteria_cardinality` the fixed threshold of more than 50
criteria. Since S1c (`wv-202a30`) two more are checked: `superseded_open` follows the node's
outgoing `supersedes` edges, and `overlap_candidate` follows the `overlap_pairs` observation, which
names the provider that reported the pairs. A pair that a `relates_to`, `supersedes`, `implements`
or `blocks` edge joins raises nothing. Overlap is provider evidence, never read from the fixture's
text. The S3b codes are checked the same way. `approval_required` holds when the node declares a
valid approval and the actor's id is not among the `repository` approvers for that role.
`environment_unavailable` holds when the `environment` observation reports a declared requirement
absent, and `environment_unknown` when it reports one not at all. Since 2026-11-28 (`wv-0829fa`)
`competing_open_plans` is checked too. It holds when an open plan or decision implements an open
epic whose open plans fall into two or more groups that no `blocks` or `supersedes` edge joins. A
node belongs to an epic only through its own `implements` edge. An epic's `blocks` edge into a plan,
or a `relates_to` edge, makes no plan a member (fixture 27).

## Seed labels

The seed for the corpus is the hand classification of 87 open nodes made on 2026-09-25. Only its
summary on the work-order epic `wv-eb8d26` was stored, without a per-node table. The fixtures
rebuild the shapes that summary names, plus the drift cases and overlap clusters the owner added on
2026-11-26.

## Review

Every fixture was reviewed on 2026-11-26 and records the basis in its `review` field. A new fixture
starts as `proposed`. Running the check with `--require-reviewed` fails on every fixture that is
still `proposed`. The suite runs that mode over the committed corpus, and so do the queue's
acceptance tests (S2).
