#!/usr/bin/env python3
"""S12 · inject vm:never-inline on pure-literal return methods (anti-IPA fold).

Scans Dart under --root/lib and inserts:
  @pragma('vm:never-inline')
before methods whose body is a high-confidence IPA-foldable pure string return,
when the pragma is not already present.

This does not disable TFA globally; it hardens leaf callees so callers are less
likely to fold the return through IPA across force-indirect edges.

Usage:
  python3 scripts/annotate_ipa_never_inline.py --root demo/hotfix_user_demo
"""

from __future__ import annotations

import argparse
import re
import sys
from pathlib import Path

_ARROW_LIT = re.compile(
    r"""=>\s*(?:r)?(['"])([^'$\\]*(?:\\.[^'$\\]*)*)\1\s*;""",
)
_RETURN_LIT = re.compile(
    r"""return\s+(?:r)?(['"])([^'$\\]*(?:\\.[^'$\\]*)*)\1\s*;""",
)
_METHOD_HEAD = re.compile(
    r"(?P<head>^(?P<indent>\s*)(?:@pragma\([^\n]+\)\s*)*"
    r"(?:"
    r"(?:[\w<>,\s\?]+\s+)?get\s+(?P<gname>\w+)\s*"
    r"|"
    r"(?:static\s+)?(?:[\w<>,\s\?]+\s+)?(?P<name>\w+)\s*"
    r"(?:<[^;{}]+?>)?\s*\([^;{}]*\)\s*"
    r")(?P<body>=>|\{))",
    re.MULTILINE,
)
_NEVER = "@pragma('vm:never-inline')"


def _needs(body: str) -> bool:
    if "DateTime.now" in body or "microsecondsSinceEpoch" in body:
        return False
    return bool(_ARROW_LIT.search(body) or _RETURN_LIT.search(body))


def _method_span(text: str, m: re.Match[str]) -> tuple[int, int]:
    start = m.start()
    if m.group("body") == "=>":
        semi = text.find(";", m.end())
        return start, (semi + 1) if semi >= 0 else m.end()
    # brace body
    i = text.find("{", m.start())
    depth = 0
    j = i
    while j < len(text):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return start, j + 1
        j += 1
    return start, m.end()


def rewrite(text: str) -> tuple[str, int]:
    inserts = 0
    out = text
    # Process from end so offsets stay valid.
    matches = list(_METHOD_HEAD.finditer(text))
    for m in reversed(matches):
        name = m.group("gname") or m.group("name")
        if not name or name in {"if", "for", "while", "switch", "catch"}:
            continue
        a, b = _method_span(text, m)
        body = text[a:b]
        if not _needs(body):
            continue
        head = m.group("head")
        if _NEVER in head or 'vm:never-inline' in head:
            continue
        indent = m.group("indent")
        insert_at = m.start()
        pragma = f"{indent}{_NEVER}\n"
        out = out[:insert_at] + pragma + out[insert_at:]
        inserts += 1
    return out, inserts


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--root", type=Path, required=True)
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()
    lib = args.root / "lib"
    if not lib.is_dir():
        print(f"no lib under {args.root}", file=sys.stderr)
        return 2
    total = 0
    for p in sorted(lib.rglob("*.dart")):
        if p.name == "hotfix_module.dart":
            continue
        src = p.read_text(encoding="utf-8")
        new, n = rewrite(src)
        if n == 0:
            continue
        total += n
        print(f"{p}: +{n} never-inline")
        if not args.dry_run:
            p.write_text(new, encoding="utf-8")
    print(f"annotated methods: {total}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
