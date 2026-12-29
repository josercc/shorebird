#!/usr/bin/env python3
"""S14/G16.3/N03 · gate new libraries/classes/methods against reserved budgets.

Product default (Shorebird / 任意纯 Dart):
  - Brand-new `.dart` libraries → allowed (engine kLibrary soft-New).
  - New top-level `class` / `mixin` / `extension` → allowed within
    `--reserved-cid-count` (release `manifest.base.reservedCidCount`, default 2048).
  - New instance methods → allowed within `--reserved-sid-count` (default 1024);
    excess is WARN soft unless `--require-reserved-sid`.

Strict opt-out: `--deny-new-library` (or HOTFIX_DENY_NEW_LIBRARY=1 in callers).

Usage:
  python3 scripts/precheck_new_cid.py \\
    --old-host temp/demo_user/host_pkg \\
    --new-host temp/demo_user/host_pkg_new \\
    --reserved-cid-count 2048 \\
    --reserved-sid-count 1024 \\
    --out temp/demo_user/out/precheck_new_cid.json
"""

from __future__ import annotations

import argparse
import json
import re
import sys
from pathlib import Path

_TYPE_RE = re.compile(
    r"^(?:abstract\s+)?(?:class|mixin|extension)\s+(\w+)\b",
    re.MULTILINE,
)
_METHOD = re.compile(
    r"^\s+(?:static\s+)?(?:[\w<>,\s\?]+\s+)?(\w+)\s*(?:<[^;{}]+?>)?\s*\(",
    re.MULTILINE,
)
_METHOD_SKIP = {"if", "for", "while", "switch", "catch", "assert", "get", "set"}


def _lib_dart(root: Path) -> dict[str, str]:
    lib = root / "lib"
    out: dict[str, str] = {}
    if not lib.is_dir():
        return out
    for p in lib.rglob("*.dart"):
        if p.name.startswith("._"):
            continue  # macOS AppleDouble metadata, not Dart source
        if not p.is_file():
            continue
        rel = str(p.relative_to(root))
        # hotfix_module is staging-only bytecode source — skip for CID surface.
        if rel.endswith("hotfix_module.dart"):
            continue
        out[rel] = p.read_text(encoding="utf-8", errors="replace")
    return out


def _types(text: str) -> set[str]:
    return {m.group(1) for m in _TYPE_RE.finditer(text)}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--old-host", type=Path, required=True)
    ap.add_argument("--new-host", type=Path, required=True)
    ap.add_argument("--out", type=Path)
    ap.add_argument(
        "--reserved-cid-count",
        type=int,
        default=2048,
        help="G16.3 budget: allow up to N new types (product default 2048)",
    )
    lib_group = ap.add_mutually_exclusive_group()
    lib_group.add_argument(
        "--allow-new-library",
        dest="allow_new_library",
        action="store_true",
        default=True,
        help="allow brand-new .dart libraries (product default; soft-New)",
    )
    lib_group.add_argument(
        "--deny-new-library",
        dest="allow_new_library",
        action="store_false",
        help="HARD-block brand-new .dart libraries (strict / legacy)",
    )
    ap.add_argument(
        "--allow-new-type",
        action="append",
        default=[],
        help="type name allowed as new (repeatable; escape hatch)",
    )
    ap.add_argument(
        "--allow-new-method",
        action="append",
        default=[],
        help="method name allowed as new (repeatable; escape hatch)",
    )
    ap.add_argument(
        "--reserved-sid-count",
        type=int,
        default=1024,
        help="N03 budget: allow up to N new instance methods (product default 1024)",
    )
    ap.add_argument(
        "--require-reserved-sid",
        action="store_true",
        help="treat new instance methods beyond budget/allow as HARD",
    )
    args = ap.parse_args()

    old = _lib_dart(args.old_host)
    new = _lib_dart(args.new_host)
    hard: list[dict] = []
    soft: list[dict] = []

    new_libs = sorted(set(new) - set(old))
    for rel in new_libs:
        row = {
            "kind": "new_library",
            "id": rel,
            "message": f"new Dart library in patch host: {rel}",
        }
        if args.allow_new_library:
            soft.append(
                {
                    **row,
                    "message": (
                        f"new Dart library in patch host: {rel} "
                        "(product default; engine soft-New)"
                    ),
                }
            )
        else:
            hard.append(
                {
                    **row,
                    "message": (
                        f"new Dart library in patch host: {rel} "
                        "(denied via --deny-new-library)"
                    ),
                }
            )

    allow = set(args.allow_new_type or [])
    budget = max(0, int(args.reserved_cid_count or 0))
    pending_new: list[tuple[str, str]] = []

    # Existing libraries: new types.
    for rel in sorted(set(old) & set(new)):
        added = _types(new[rel]) - _types(old[rel])
        for name in sorted(added):
            if name in allow:
                soft.append(
                    {
                        "kind": "new_type_allowed",
                        "id": f"{rel}:{name}",
                        "message": f"new type {name} in {rel} allowed via --allow-new-type",
                    }
                )
                continue
            pending_new.append((rel, name))

    # Brand-new libraries: all declared types also consume reservedCid window.
    for rel in new_libs:
        for name in sorted(_types(new[rel])):
            if name in allow:
                soft.append(
                    {
                        "kind": "new_type_allowed",
                        "id": f"{rel}:{name}",
                        "message": (
                            f"new type {name} in new library {rel} "
                            "allowed via --allow-new-type"
                        ),
                    }
                )
                continue
            pending_new.append((rel, name))

    if pending_new and len(pending_new) <= budget:
        for rel, name in pending_new:
            soft.append(
                {
                    "kind": "new_type_reserved_cid",
                    "id": f"{rel}:{name}",
                    "message": (
                        f"new type {name} in {rel} within reservedCidCount="
                        f"{budget} ({len(pending_new)}/{budget})"
                    ),
                }
            )
    elif pending_new:
        for rel, name in pending_new:
            hard.append(
                {
                    "kind": "new_type",
                    "id": f"{rel}:{name}",
                    "message": (
                        f"new type {name} in {rel} — raise release "
                        f"HOTFIX_RESERVED_CIDS / reservedCidCount "
                        f"(have {len(pending_new)}, budget {budget})"
                    ),
                }
            )

    # N03/S13: new instance method names on existing classes (heuristic).
    allow_m = set(args.allow_new_method or [])
    sid_budget = max(0, int(args.reserved_sid_count or 0))
    pending_m: list[tuple[str, str]] = []
    for rel in sorted(set(old) & set(new)):
        old_m = {m.group(1) for m in _METHOD.finditer(old[rel])}
        new_m = {m.group(1) for m in _METHOD.finditer(new[rel])}
        added_m = {
            n for n in (new_m - old_m) if n not in _METHOD_SKIP and not n[0].isupper()
        }
        for name in sorted(added_m):
            if name in allow_m:
                soft.append(
                    {
                        "kind": "new_method_allowed",
                        "id": f"{rel}:{name}",
                        "message": (
                            f"new method {name} in {rel} allowed via "
                            "--allow-new-method"
                        ),
                    }
                )
                continue
            pending_m.append((rel, name))

    if pending_m and len(pending_m) <= sid_budget:
        for rel, name in pending_m:
            soft.append(
                {
                    "kind": "new_method_reserved_sid",
                    "id": f"{rel}:{name}",
                    "message": (
                        f"new method {name} in {rel} within reservedSidCount="
                        f"{sid_budget} ({len(pending_m)}/{sid_budget}) "
                        "— Class hang (N03); not DT append"
                    ),
                }
            )
    else:
        for rel, name in pending_m:
            row = {
                "kind": "new_instance_method",
                "id": f"{rel}:{name}",
                "message": (
                    f"new method {name} in {rel} exceeds reservedSidCount="
                    f"{sid_budget} (have {len(pending_m)}) — Class hang still "
                    "possible; prefer body change or raise HOTFIX_RESERVED_SELECTORS"
                ),
            }
            if args.require_reserved_sid:
                hard.append(row)
            else:
                soft.append(row)

    print(
        f"new_cid hard blocks: {len(hard)}; soft: {len(soft)}; "
        f"reservedCidCount={budget}; reservedSidCount={sid_budget}; "
        f"allowNewLibrary={args.allow_new_library}"
    )
    for h in hard:
        print(f"HARD: {h['message']}")
    for s in soft:
        kind = s.get("kind", "")
        if kind == "new_type_reserved_cid":
            prefix = "INFO G16.3"
        elif kind == "new_method_reserved_sid":
            prefix = "INFO N03"
        elif kind in ("new_method_allowed", "new_library", "new_type_allowed"):
            prefix = "INFO"
        else:
            prefix = "WARN"
        print(f"{prefix}: {s['message']}")
    if not hard and not soft:
        print("OK: no new library/type/method surface")

    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(
            json.dumps(
                {
                    "hard_blocks": hard,
                    "soft_warnings": soft,
                    "reservedCidCount": budget,
                    "reservedSidCount": sid_budget,
                    "allowNewLibrary": args.allow_new_library,
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
        print(f"wrote {args.out}")

    return 1 if hard else 0


if __name__ == "__main__":
    raise SystemExit(main())
