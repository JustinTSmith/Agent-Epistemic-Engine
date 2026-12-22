#!/usr/bin/env python3
"""
What a published page may be built from. Zero dependencies (Python 3.9+).

Applies the decision-status rules in CONTEXT_PROTOCOL.md section 9 and prints
the result as JSON. A site build reads this output, never the zones directly.

    python3 scripts/site_inputs.py > site-inputs.json

Exit code 0 = safe to build. 1 = blocked: reasons on stderr, nothing on stdout.
"""

from __future__ import annotations

import argparse
import json
import subprocess
import sys
from pathlib import Path

sys.dont_write_bytecode = True  # a stray __pycache__ would be swept into `git add -A`
import validate


def load(zone: str) -> dict:
    """{repo-relative path: frontmatter} for one zone."""
    return {
        p.relative_to(validate.REPO).as_posix(): validate.parse_frontmatter(p.read_text(encoding="utf-8"))
        for p in sorted((validate.REPO / zone).rglob("*.md"))
    }


def replaced_by(path: str, decisions: dict) -> set:
    """Everything a decision displaces, directly or through a chain.

    Only accepted and superseded decisions ever took effect, so a chain does
    not pass through a proposed or rejected one.
    """
    seen: set = set()
    todo = [path]
    while todo:
        node = decisions[todo.pop()]
        if node["status"] in ("accepted", "superseded"):
            new = set(node.get("supersedes", [])) - seen
            seen |= new
            todo.extend(new)
    return seen


def build(rep: validate.Report) -> dict:
    decisions = load("decisions")
    evidence = load("evidence")
    derived = {p: d for p, d in load("derived").items() if d["status"] == "active"}

    # An accepted ADR is immutable, so its own status may still say accepted
    # after it is replaced. The accepted successor is what displaces it.
    displaced: set = set()
    for path, d in decisions.items():
        if d["status"] == "accepted":
            targets = replaced_by(path, decisions)
            if path in targets:
                rep.error(path, "supersedes itself through a cycle")
            displaced |= targets
    for path, d in decisions.items():
        if d["status"] == "superseded" and path not in displaced:
            rep.error(path, "is superseded but no accepted decision replaces it")

    def with_status(status: str) -> dict:
        return {p: d for p, d in decisions.items() if d["status"] == status and p not in displaced}

    binding = with_status("accepted")

    # Evidence is append-only, so a corrected file is retired by its successor.
    retired = {ref for d in evidence.values() for ref in d.get("supersedes", [])}
    live = {p: d for p, d in evidence.items() if p not in retired}
    for path, d in {**live, **derived}.items():
        for ref in d.get("contradicts", []):
            if ref in binding:
                rep.error(path, f"contradicts accepted decision {ref} -- a human must accept a "
                                f"new decision that supersedes it, whether to change it or reaffirm it")

    def entry(path: str, d: dict) -> dict:
        return {"id": d["id"], "title": d["title"], "path": path}

    def entries(group: dict) -> list:
        return [entry(p, d) for p, d in group.items()]

    def stale_because(d: dict) -> list:
        newer = {p for p, b in binding.items() if b["updated"] > d["updated"]}
        dead = {p for p in d["derived_from"] if p in decisions and (p in displaced or decisions[p]["status"] == "rejected")}
        return sorted(newer | dead)

    return {
        "binding": entries(binding),
        "open_questions": entries(with_status("proposed")),
        "not_live": entries(with_status("rejected")),
        "derived": [
            {**entry(p, d), "confidence": d["confidence"], "stale_because": stale_because(d)}
            for p, d in derived.items()
        ],
    }


def store_commit(rep: validate.Report) -> str:
    """The commit these inputs came from. Uncommitted content has none."""
    def git(*args: str) -> str:
        return subprocess.run(["git", *args], cwd=validate.REPO, capture_output=True,
                              text=True, check=True).stdout.strip()
    try:
        zones = [z for z in validate.TYPED_DIRS if (validate.REPO / z).is_dir()]
        if zones and git("status", "--porcelain", "--untracked-files=all", "--", *zones):
            rep.error("<git>", "store has uncommitted changes -- commit them so the build is traceable")
        return git("rev-parse", "HEAD")
    except subprocess.CalledProcessError as e:
        rep.error("<git>", f"could not read the store commit: {e.stderr.strip()}")
        return ""


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=None, help="read a different store (used by the tests)")
    args = ap.parse_args()
    if args.root:
        validate.REPO = Path(args.root).resolve()

    rep = validate.Report()
    seen_ids: dict = {}
    for f in validate.content_files():
        validate.validate_file(f, rep, seen_ids)

    commit = store_commit(rep)
    # Resolving statuses assumes a schema-clean store.
    inputs = build(rep) if not rep.errors else {}

    if rep.errors:
        for e in rep.errors:
            print(f"ERROR {e}", file=sys.stderr)
        print("\nsite build blocked", file=sys.stderr)
        return 1
    print(json.dumps({"commit": commit, **inputs}, indent=2, ensure_ascii=False))
    return 0


if __name__ == "__main__":
    sys.exit(main())
