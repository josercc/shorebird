#!/usr/bin/env python3
"""S4 patch-time warnings for changes Linker cannot / should not ship.

Compares source method fingerprints (base vs new). Any body that changed but
did not land in the interpreter set is reported. Also prints the fixed product
boundary: const literals / native / assets / engine stay out of patch.
"""

from __future__ import annotations

import argparse
import json
import sys
from pathlib import Path


BOUNDARY = (
    "const Text / const literals (no Dart call site)",
    "native ArkTS/C++/plugin implementations",
    "assets / permissions / engine version bumps",
)


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--old-source-fp", type=Path, required=True)
    ap.add_argument("--new-source-fp", type=Path, required=True)
    ap.add_argument("--linker-manifest", type=Path, required=True)
    ap.add_argument("--out", type=Path, help="optional warnings.json")
    ap.add_argument(
        "--fail-on-missed",
        action="store_true",
        help="S11: exit 1 when source body changed but Linker kept AOT",
    )
    ap.add_argument(
        "--allow-missed",
        action="append",
        default=[],
        help="function id substring to allow as missed (repeatable)",
    )
    args = ap.parse_args()

    old = json.loads(args.old_source_fp.read_text(encoding="utf-8", errors="replace"))
    new = json.loads(args.new_source_fp.read_text(encoding="utf-8", errors="replace"))
    lm = json.loads(args.linker_manifest.read_text(encoding="utf-8", errors="replace"))

    interpreted = set()
    for row in lm.get("functions") or []:
        if row.get("decision") == "interpreter" and row.get("status") in (
            "replaced",
            "added",
        ):
            interpreted.add(row.get("id") or "")

    def covered_by_mixin_application(fid: str) -> bool:
        # Source-fp keys mixin decl (`…|BadgeMix|badge`); Linker/AOT often marks
        # the application (`…|_MixCard&Object&BadgeMix|badge`) instead.
        parts = fid.split("|")
        if len(parts) != 3:
            return False
        lib, cls, name = parts
        if not cls or "&" in cls:
            return False
        needle = f"&{cls}|{name}"
        prefix = f"{lib}|"
        for iid in interpreted:
            if iid.startswith(prefix) and needle in iid and "&" in iid:
                return True
        return False

    changed = [k for k in sorted(set(old) | set(new)) if old.get(k) != new.get(k)]
    missed = [
        k
        for k in changed
        if k not in interpreted and not covered_by_mixin_application(k)
    ]

    warnings: list[dict] = []
    for fid in missed:
        warnings.append(
            {
                "id": fid,
                "kind": "source_changed_not_interpreter",
                "message": (
                    f"method body changed but Linker did not mark interpreter: {fid}"
                ),
            }
        )

    print("=== S4 patch boundary (always out of hotfix) ===")
    for b in BOUNDARY:
        print(f"  - {b}")
    print(f"source body diffs: {len(changed)}; interpreter: {len(interpreted)}; missed: {len(missed)}")
    for w in warnings:
        print(f"WARN: {w['message']}")
    if not warnings:
        print("OK: all source body diffs are in the interpreter set")

    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(
            json.dumps(
                {
                    "boundary": list(BOUNDARY),
                    "changed": changed,
                    "interpreted": sorted(interpreted),
                    "warnings": warnings,
                },
                indent=2,
            )
            + "\n",
            encoding="utf-8",
        )
        print(f"wrote {args.out}")

    if args.fail_on_missed and warnings:
        allow = tuple(args.allow_missed or ())
        hard = [
            w
            for w in warnings
            if not any(a and a in (w.get("id") or "") for a in allow)
        ]
        if hard:
            print(f"FAIL: {len(hard)} source body diff(s) not in interpreter set")
            return 1
    # Soft warn by default — product may intentionally keep AOT.
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
