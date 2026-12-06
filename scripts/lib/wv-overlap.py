#!/usr/bin/env python3
"""IDF-weighted word overlap between node texts, the one scorer for Weave (wv-46f300).

The rule is wv-c2d02a's: the share of a text's rare-word weight that another open node
also contains, flagged at 0.45 with at least two shared words longer than four
characters. Texts with fewer than two long words are not compared. Weights count the
compared text as a document, as the wv-c2d02a measurement did.

Two callers, one rule:

  similar DB TEXT   wv add's duplicate check (_add_dedup_check): the open nodes TEXT
                    overlaps, best first, at most three, one 'id|text|status' line each.
  pairs DB          the queue's overlap provider (wv_queue_observations_json): every
                    unordered pair of open nodes where either text, taken as the new
                    one against the rest of the graph, flags the other. Prints one JSON
                    object {provider, pairs}; the graph, not this scorer, decides which
                    pairs an edge already joins.

The database is opened read-only. Any failure exits nonzero with the reason on stderr;
a caller must not read a failed run as 'no overlap'.
"""
from __future__ import annotations

import json
import math
import re
import sqlite3
import sys
from typing import Dict, Iterable, List, Set, Tuple

THRESHOLD = 0.45
MIN_SHARED = 2
PROVIDER = f"wv-overlap:idf-share>={THRESHOLD},shared>={MIN_SHARED}"

Row = Tuple[str, str, str]


def words(text: str | None) -> Set[str]:
    """The lowercased words longer than four characters."""
    return {w.lower() for w in re.split(r"[^0-9A-Za-z]+", text or "") if len(w) > 4}


def read_rows(db_path: str) -> List[Row]:
    """Every node's id, text and status, read through a read-only connection."""
    con = sqlite3.connect(f"file:{db_path}?mode=ro", uri=True)
    try:
        return [(i, t or "", s) for i, t, s in con.execute("SELECT id, text, status FROM nodes")]
    finally:
        con.close()


def document_frequency(rows: Iterable[Row]) -> Dict[str, int]:
    """How many node texts contain each long word."""
    df: Dict[str, int] = {}
    for _, text, _ in rows:
        for w in words(text):
            df[w] = df.get(w, 0) + 1
    return df


def scored(new: Set[str], rows: List[Row], df: Dict[str, int], n_docs: int,
           skip: str | None = None, own_left_out: bool = False,
           row_words: Dict[str, Set[str]] | None = None) -> List[Tuple[float, str, str, str]]:
    """Open nodes whose text shares at least the threshold of new's weight.

    own_left_out: new is a node already counted in df, so each of its words
    counts one document fewer (wv add's view of a text not yet in the graph).
    row_words: each row's word set, computed once by the caller.
    """
    if len(new) < 2:
        return []
    drop = 1 if own_left_out else 0
    idf = {w: math.log(n_docs / (1 + df.get(w, 0) - drop + 1)) for w in new}
    total = sum(idf.values()) or 1.0
    out = []
    for node_id, text, status in rows:
        if status == "done" or node_id == skip:
            continue
        other = row_words[node_id] if row_words is not None else words(text)
        shared = new & other
        score = sum(idf[w] for w in shared) / total
        # Two shared long words at least: in a small graph every word weighs about
        # the same, so one common word ("active") scored 0.5 between distinct nodes.
        if score >= THRESHOLD and len(shared) >= MIN_SHARED:
            out.append((score, node_id, text, status))
    return out


def similar(db_path: str, new_text: str) -> List[str]:
    """wv add's lines for new_text against the graph as it stands."""
    rows = read_rows(db_path)
    hits = scored(words(new_text), rows, document_frequency(rows), len(rows) + 1)
    return [f"{i}|{' '.join(t.split())}|{s}" for _, i, t, s in sorted(hits, reverse=True)[:3]]


def pairs(db_path: str) -> Dict[str, object]:
    """Open-node pairs where either node, taken as the new text, flags the other.

    Each open node is scored as wv add would score it if it were added now: against
    every other node, with its own text left out of the document frequencies.
    """
    rows = read_rows(db_path)
    df = document_frequency(rows)
    # Each text is split into words once, and only open rows are compared: the
    # loop used to re-split every row (closed ones too) for every open node and
    # to copy the whole frequency table per node, ~6-11 s on a 2.4k-node graph
    # (wv-526ea7). Only new's own words enter its weights, so leaving its text
    # out of the frequencies needs no copy. Same pairs, byte for byte.
    open_rows = [r for r in rows if r[2] != "done"]
    row_words = {node_id: words(text) for node_id, text, _ in open_rows}
    found: Set[Tuple[str, str]] = set()
    for node_id, _, _ in open_rows:
        own = row_words[node_id]
        for _, other, _, _ in scored(own, open_rows, df, len(rows), skip=node_id,
                                     own_left_out=True, row_words=row_words):
            found.add((min(node_id, other), max(node_id, other)))
    return {"provider": PROVIDER, "pairs": [list(p) for p in sorted(found)]}


def main(argv: List[str]) -> int:
    """Dispatch on the mode; a usage error exits 2, a failed read exits 1."""
    try:
        if len(argv) == 3 and argv[0] == "similar":
            lines = similar(argv[1], argv[2])
            if lines:
                print("\n".join(lines))
            return 0
        if len(argv) == 2 and argv[0] == "pairs":
            print(json.dumps(pairs(argv[1])))
            return 0
    except sqlite3.Error as exc:
        print(f"wv-overlap: cannot read the graph: {exc}", file=sys.stderr)
        return 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
