#!/usr/bin/env python3
"""S10.3 · auto-rewrite const Text literal diffs to non-const Text.

When old→new host changes `const Text('…')` string literals, strip the
leading `const ` so the widget is no longer a folded const tree leaf.
Reports rewritten sites; precheck can treat those as mitigated.

Usage:
  python3 scripts/rewrite_ipa_const_text.py \\
    --old-host temp/demo_user/host_pkg \\
    --new-host temp/demo_user/host_pkg_new \\
    --out temp/demo_user/out/ipa_rewrite.json
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

_CONST_TEXT = re.compile(
    r"""\bconst\s+Text\s*\(\s*(?P<q>['"])(?P<lit>(?:(?!\1).|\\.)*)(?P=q)"""
)
_CONST_TEXT_CALL = re.compile(r"\bconst\s+Text\s*\(")


def _dart_files(root: Path) -> list[Path]:
    lib = root / "lib"
    if not lib.is_dir():
        return []
    return sorted(p for p in lib.rglob("*.dart") if p.is_file())


def rewrite_file(old_text: str, new_text: str) -> tuple[str, list[dict]]:
    """Strip const from Text(...) when the literal set changed vs old."""
    old_lits = {m.group("lit") for m in _CONST_TEXT.finditer(old_text)}
    new_lits = {m.group("lit") for m in _CONST_TEXT.finditer(new_text)}
    if old_lits == new_lits:
        return new_text, []

    count = len(_CONST_TEXT_CALL.findall(new_text))
    if count == 0:
        return new_text, []

    rewritten = _CONST_TEXT_CALL.sub("Text(", new_text)
    if rewritten == new_text:
        return new_text, []
    return rewritten, [
        {
            "kind": "const_text_deconst",
            "count": count,
            "added": sorted(new_lits - old_lits)[:5],
            "removed": sorted(old_lits - new_lits)[:5],
            "message": f"stripped const from {count} Text(…) site(s) after literal diff",
        }
    ]


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--old-host", type=Path, required=True)
    ap.add_argument("--new-host", type=Path, required=True)
    ap.add_argument("--out", type=Path, help="JSON report path")
    ap.add_argument(
        "--dry-run",
        action="store_true",
        help="report only; do not write new-host files",
    )
    args = ap.parse_args()

    report: list[dict] = []
    new_files = {p.relative_to(args.new_host): p for p in _dart_files(args.new_host)}
    for rel, new_p in sorted(new_files.items()):
        old_p = args.old_host / rel
        old_text = old_p.read_text(encoding="utf-8") if old_p.is_file() else ""
        new_text = new_p.read_text(encoding="utf-8")
        rewritten, hits = rewrite_file(old_text, new_text)
        if not hits:
            continue
        for h in hits:
            h["path"] = str(rel)
            report.append(h)
        if not args.dry_run and rewritten != new_text:
            new_p.write_text(rewritten, encoding="utf-8")
            print(f"REWRITE {rel}: {hits[0]['message']}")

    if not report:
        print("OK: no const Text literal diffs to rewrite")
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(
            json.dumps({"rewrites": report}, indent=2) + "\n", encoding="utf-8"
        )
        print(f"wrote {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
