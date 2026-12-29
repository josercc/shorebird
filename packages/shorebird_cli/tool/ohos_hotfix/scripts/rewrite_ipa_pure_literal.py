#!/usr/bin/env python3
"""S12 · rewrite changed pure-literal returns to opaque (anti-IPA fold).

When old→new host changes a method whose body is a high-confidence pure string
literal return (`=> '…'` / `return '…';`), rewrite the *new* body to:

  final t = DateTime.now().microsecondsSinceEpoch;
  return '<lit>${t < 0 ? '!' : ''}';

and inject `@pragma('vm:never-inline')` when missing. Must run **before** the
new-host AOT compile so gen_snapshot / Linker see the hardened body.

Usage:
  python3 scripts/rewrite_ipa_pure_literal.py \\
    --old-host temp/demo_user/host_pkg \\
    --new-host temp/demo_user/host_pkg_new \\
    --out temp/demo_user/out/ipa_rewrite_lit.json
"""

from __future__ import annotations

import argparse
import json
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
    # getter: `String get name =>` / `{`
    r"(?:[\w<>,\s\?]+\s+)?get\s+(?P<gname>\w+)\s*"
    r"|"
    # ordinary / static method
    r"(?:static\s+)?(?:[\w<>,\s\?]+\s+)?(?P<name>\w+)\s*"
    r"(?:<[^;{}]+?>)?\s*\([^;{}]*\)\s*"
    r")(?P<body>=>|\{))",
    re.MULTILINE,
)
_NEVER = "@pragma('vm:never-inline')"
_SKIP_NAMES = frozenset({"if", "for", "while", "switch", "catch", "get", "set"})


def _dart_files(root: Path) -> list[Path]:
    lib = root / "lib"
    if not lib.is_dir():
        return []
    return sorted(p for p in lib.rglob("*.dart") if p.is_file())


def _method_span(text: str, m: re.Match[str]) -> tuple[int, int]:
    start = m.start()
    if m.group("body") == "=>":
        semi = text.find(";", m.end())
        return start, (semi + 1) if semi >= 0 else m.end()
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


def _pure_lit(body: str) -> tuple[str, str] | None:
    """Return (quote, literal) if body is a pure string return; else None."""
    if "DateTime.now" in body or "microsecondsSinceEpoch" in body:
        return None
    m = _ARROW_LIT.search(body) or _RETURN_LIT.search(body)
    if not m:
        return None
    # Reject bodies with extra statements beyond the pure return.
    stripped = re.sub(r"@pragma\([^\n]+\)\s*", "", body)
    stripped = re.sub(r"//.*?$", "", stripped, flags=re.MULTILINE)
    stripped = stripped.strip()
    # head… => 'lit';  OR  head… { return 'lit'; }
    if _ARROW_LIT.search(stripped) and stripped.count(";") > 1:
        return None
    if "{" in stripped:
        inner = stripped[stripped.find("{") + 1 : stripped.rfind("}")]
        inner = inner.strip()
        if not _RETURN_LIT.fullmatch(inner.strip().rstrip(";") + ";") and not re.fullmatch(
            r"""return\s+(?:r)?(['"])([^'$\\]*(?:\\.[^'$\\]*)*)\1\s*;""",
            inner,
        ):
            # Allow only whitespace + single return.
            if not re.match(
                r"""^return\s+(?:r)?(['"])([^'$\\]*(?:\\.[^'$\\]*)*)\1\s*;\s*$""",
                inner,
            ):
                return None
    return m.group(1), m.group(2)


def _methods(text: str) -> dict[str, tuple[int, int, str]]:
    """name → (start, end, body_slice) for outermost methods (last wins)."""
    out: dict[str, tuple[int, int, str]] = {}
    for m in _METHOD_HEAD.finditer(text):
        name = m.group("gname") or m.group("name")
        if not name or name in _SKIP_NAMES:
            continue
        a, b = _method_span(text, m)
        out[name] = (a, b, text[a:b])
    return out


def _opaque_replacement(indent: str, quote: str, lit: str, head: str) -> str:
    """Rebuild method from head through opaque brace body."""
    # Trim trailing => or leave head up to before =>/{ 
    head_clean = re.sub(r"(=>|\{)\s*$", "", head).rstrip()
    pragmas = ""
    if "vm:never-inline" not in head_clean:
        pragmas = f"{indent}{_NEVER}\n"
        # If head already started with indent+code, keep indent on pragma only once.
    # Interpolation must stay *inside* the string quotes.
    body = (
        f"{{\n"
        f"{indent}  final t = DateTime.now().microsecondsSinceEpoch;\n"
        f"{indent}  return {quote}{lit}${{t < 0 ? '!' : ''}}{quote};\n"
        f"{indent}}}"
    )
    # head_clean includes leading indent and optional existing pragmas.
    if pragmas and _NEVER not in head_clean:
        # Insert pragma after leading indent of first line.
        lines = head_clean.splitlines(keepends=True)
        if lines:
            # Prepend pragma line before method signature (after any existing pragmas).
            insert_at = 0
            for i, ln in enumerate(lines):
                if ln.lstrip().startswith("@pragma"):
                    insert_at = i + 1
                else:
                    break
            lines.insert(insert_at, pragmas)
            head_clean = "".join(lines)
    return f"{head_clean} {body}"


def rewrite_file(old_text: str, new_text: str) -> tuple[str, list[dict]]:
    old_ms = _methods(old_text)
    new_ms = _methods(new_text)
    hits: list[dict] = []
    # Apply from end so offsets stay valid.
    for name, (a, b, body) in sorted(new_ms.items(), key=lambda kv: -kv[1][0]):
        lit_new = _pure_lit(body)
        if not lit_new:
            continue
        old_body = old_ms.get(name, (0, 0, ""))[2] if name in old_ms else ""
        lit_old = _pure_lit(old_body) if old_body else None
        # Rewrite when literal changed, or new pure-lit method appeared.
        if lit_old is not None and lit_old[1] == lit_new[1]:
            continue
        m = None
        for cand in _METHOD_HEAD.finditer(new_text):
            cname = cand.group("gname") or cand.group("name")
            if cname != name:
                continue
            ca, cb = _method_span(new_text, cand)
            if ca == a and cb == b:
                m = cand
                break
        if m is None:
            continue
        q, lit = lit_new
        indent = m.group("indent")
        repl = _opaque_replacement(indent, q, lit, m.group("head"))
        new_text = new_text[:a] + repl + new_text[b:]
        hits.append(
            {
                "kind": "pure_literal_opaque",
                "method": name,
                "literal": lit,
                "message": f"rewrote {name} pure literal → opaque anti-IPA",
            }
        )
    return new_text, hits


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--old-host", type=Path, required=True)
    ap.add_argument("--new-host", type=Path, required=True)
    ap.add_argument("--out", type=Path, help="JSON report path")
    ap.add_argument("--dry-run", action="store_true")
    args = ap.parse_args()

    report: list[dict] = []
    new_files = {p.relative_to(args.new_host): p for p in _dart_files(args.new_host)}
    for rel, new_p in sorted(new_files.items()):
        if new_p.name == "hotfix_module.dart":
            continue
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
            print(f"REWRITE {rel}: {len(hits)} pure-literal → opaque")
        else:
            for h in hits:
                print(f"DRY {rel}: {h['message']}")

    if not report:
        print("OK: no pure-literal diffs to rewrite")
    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(
            json.dumps({"rewrites": report}, indent=2) + "\n", encoding="utf-8"
        )
        print(f"wrote {args.out}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
