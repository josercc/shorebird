#!/usr/bin/env python3
"""Emit a staged URI-split dart2bytecode entry for Flutter-touching patches.

SAME-URI d2b of a library already in the AOT isolate (esp. Widget.build /
Flutter ctors on large hosts) → LoadBytecode hang or Apply skip_not_found.
prefer_lib binds BC under a *distinct* file:// URI, then AttachHotfixBytecode
onto the package: AOT twin from the linker manifest.

Pure-Dart leaves should keep single_leaf / ladder file_uri_split — this helper
only fires when an interpreted app lib imports package:flutter/.

Exit codes:
  0  wrote --out (Flutter surface; print contains uri_split_auto)
  2  no Flutter-touching interpreter libs (caller keeps existing d2b path)
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

_ENTRY_MAIN = (
    "\n\n// flutterpatch URI-split d2b entry (generated — not product source)\n"
    "@pragma('vm:entry-point')\n"
    "void main() {}\n"
)
_LIBRARY_RE = re.compile(r"(?m)^\s*library\s+.+?;\s*\n")
_FLUTTER_IMPORT_RE = re.compile(r"package:flutter/")


def _ensure_entrypoint(text: str) -> str:
    if "@pragma('vm:entry-point')" in text and re.search(
        r"(?m)^(?:Future<void>|void|dynamic)\s+main\s*\(", text
    ):
        return text
    if re.search(r"(?m)^(?:Future<void>|void|dynamic)\s+main\s*\(", text):
        return re.sub(
            r"(?m)^((?:Future<void>|void|dynamic)\s+main\s*\()",
            r"@pragma('vm:entry-point')\n\1",
            text,
            count=1,
        )
    return text.rstrip() + _ENTRY_MAIN


def _is_app_interpreter_row(row: dict, prefix: str) -> bool:
    lib = str(row.get("library") or "")
    if not lib.startswith(prefix):
        return False
    if row.get("decision") != "interpreter":
        return False
    if row.get("status") not in ("replaced", "added"):
        return False
    raw = str(row.get("function") or "")
    if raw.startswith("[Stub]") or "Allocate " in raw:
        return False
    if raw.startswith("[tear-off]") or "[tear-off-extractor]" in raw:
        return False
    if raw.startswith("dyn:") or "<anonymous" in raw:
        return False
    return True


def collect_flutter_patch_rels(
    *,
    host_new_lib: Path,
    package_name: str,
    linker_manifest: Path | None,
    force_rels: list[str],
) -> list[str]:
    """Return package-relative paths of Flutter-importing patched libs."""
    prefix = f"package:{package_name}/"
    rels: list[str] = []
    seen: set[str] = set()

    def maybe_add(rel: str) -> None:
        rel = rel.lstrip("/")
        if not rel or rel in seen:
            return
        src = host_new_lib / rel
        if not src.is_file():
            return
        text = src.read_text(encoding="utf-8", errors="replace")
        if not _FLUTTER_IMPORT_RE.search(text):
            return
        seen.add(rel)
        rels.append(rel)

    # Explicit --rel wins: only those Flutter libs (avoids AOT-size noise
    # marking unrelated Flutter controllers as interpreter).
    for rel in force_rels:
        maybe_add(rel)

    if not rels and linker_manifest is not None and linker_manifest.is_file():
        lm = json.loads(linker_manifest.read_text(encoding="utf-8"))
        for row in lm.get("functions") or []:
            if not _is_app_interpreter_row(row, prefix):
                continue
            lib = str(row.get("library") or "")
            rel = lib[len(prefix) :]
            maybe_add(rel)

    # Prefer leaf libs over main.dart when both present (same as run_pipeline).
    if len(rels) > 1 and "main.dart" in rels:
        rels = [r for r in rels if r != "main.dart"]
    return rels


def write_uri_split_entry(*, primary_src: Path, out: Path, rel: str) -> None:
    body = primary_src.read_text(encoding="utf-8")
    body = _LIBRARY_RE.sub("", body)
    header = (
        "/// Staged-only URI-split BC entry (URI ≠ package: AOT twin).\n"
        f"/// Source: {rel}\n"
        "/// Prefer host_new/lib/_flutterpatch_d2b_entry.dart (package URI split).\n"
        "/// prefer_lib AttachHotfixBytecode onto package: AOT functions.\n"
    )
    text = _ensure_entrypoint(header + body)
    out.parent.mkdir(parents=True, exist_ok=True)
    out.write_text(text, encoding="utf-8")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--host-new-lib", type=Path, required=True)
    ap.add_argument("--out", type=Path, required=True)
    ap.add_argument("--package-name", required=True)
    ap.add_argument("--linker-manifest", type=Path, default=None)
    ap.add_argument(
        "--rel",
        action="append",
        default=[],
        help="Force-check this package-relative lib (repeatable)",
    )
    args = ap.parse_args()

    rels = collect_flutter_patch_rels(
        host_new_lib=args.host_new_lib,
        package_name=args.package_name,
        linker_manifest=args.linker_manifest,
        force_rels=list(args.rel),
    )
    if not rels:
        print("d2b mode=uri_split_skip (no Flutter-touching interpreter libs)")
        return 2

    primary = rels[0]
    src = args.host_new_lib / primary
    write_uri_split_entry(primary_src=src, out=args.out, rel=primary)
    print(
        f"d2b mode=uri_split_auto entry={args.out} "
        f"primary={primary} flutter_libs={rels} bytes={args.out.stat().st_size}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
