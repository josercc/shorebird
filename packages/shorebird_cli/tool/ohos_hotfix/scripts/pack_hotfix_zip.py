#!/usr/bin/env python3
"""Pack slim hotfix.zip from dbc + linker manifest + selector map."""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import zipfile
from pathlib import Path

DBC_MAGIC = b"\x33\x43\x42\x44"

# Exact lifecycle method names only — do NOT match `build.<anonymous…>` via
# prefix. Widget.build itself is a common intentional patch surface (Counter /
# demo banners live under build); skipping it produced empty funcs=0 zips that
# still shipped hotfix.dbc and crashed in DartHotfix_Apply.
SKIP_LIFECYCLE_EXACT = {
    "initState",
    "dispose",
    "didUpdateWidget",
    "didChangeDependencies",
    "deactivate",
    "reassemble",
    "createState",
}


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--dbc", type=Path, required=True)
    ap.add_argument("--linker-manifest", type=Path, required=True)
    ap.add_argument("--selector-map", type=Path, required=True)
    ap.add_argument("--app-filter", required=True, help="package:name/ prefix")
    ap.add_argument("--out-zip", type=Path, required=True)
    ap.add_argument("--out-dir", type=Path, required=True, help="hotfix_pkg dir")
    args = ap.parse_args()

    dbc = args.dbc.read_bytes()
    if dbc[:4] != DBC_MAGIC:
        raise SystemExit(f"bad dbc magic: {dbc[:4]!r}")

    pkg = args.out_dir
    pkg.mkdir(parents=True, exist_ok=True)
    (pkg / "hotfix.dbc").write_bytes(dbc)

    lm = json.loads(args.linker_manifest.read_text())
    funcs = []
    for r in lm.get("functions") or []:
        if r.get("decision") != "interpreter":
            continue
        if r.get("status") not in ("replaced", "added"):
            continue
        lib = r.get("library") or ""
        if not lib.startswith(args.app_filter):
            continue
        raw_name = r.get("function") or ""
        if raw_name in (".ctor", ".do"):
            continue
        if raw_name.startswith("new ") and raw_name.endswith("."):
            # Bare default generative: keep `new Foo.`
            pass
        name = raw_name[4:] if raw_name.startswith("new ") else raw_name
        if name in SKIP_LIFECYCLE_EXACT:
            continue
        if name.startswith("dyn:"):
            continue
        if name.startswith("[tear-off]") or "[tear-off-extractor]" in name:
            continue
        if name.startswith("[Stub]") or "Allocate " in name:
            continue
        if "<anonymous closure" in name or "@<" in name:
            # N06/S9.1: never solo-Apply nested rows (AOT name often miss).
            # Parent method body recreate nested Functions after redirect.
            continue
        if r.get("status") == "added":
            continue
        funcs.append(
            {
                "id": f"{lib}|{r.get('class') or ''}|{name}",
                "library": lib,
                "class": r.get("class") or "",
                "function": name,
                "status": r.get("status"),
                "decision": "interpreter",
                "reason": r.get("reason") or "linker",
                "oldSize": r.get("oldSize"),
                "newSize": r.get("newSize"),
            }
        )

    if not funcs:
        raise SystemExit(
            "ERR: pack produced functions=[] after filters — refuse empty "
            "hotfix.zip (would crash DartHotfix_Apply). Check linker "
            "replaced set vs skip filters / app-filter."
        )

    # Filter selector map to app package when possible.
    full = json.loads(args.selector_map.read_text())
    kept = []
    for sel in full.get("selectors") or []:
        samples = [str(s) for s in (sel.get("memberSample") or [])]
        if any(args.app_filter in s for s in samples):
            kept.append(sel)
        else:
            # Keep selectors whose names appear in funcs.
            names = set(sel.get("names") or [])
            if any((f.get("function") or "") in names for f in funcs):
                kept.append(sel)
    slim = {
        "input": full.get("input"),
        "inputSha256": full.get("inputSha256"),
        "tableSelectorCount": full.get("tableSelectorCount"),
        "namedSelectorCount": full.get("namedSelectorCount"),
        "namedInTableRange": full.get("namedInTableRange"),
        "invalidSid": full.get("invalidSid", 0),
        "note": f"flutterpatch filtered for {args.app_filter}",
        "selectors": kept,
    }
    sel_path = pkg / "selector_map.json"
    sel_path.write_text(
        json.dumps(slim, ensure_ascii=False, separators=(",", ":")) + "\n"
    )

    man = {
        "schema": "hos-flutter-hotfix-slim/v1",
        "note": "flutterpatch ohos hotfix pipeline",
        "source": "flutterpatch_ohos_hotfix",
        # G16.3: file-path d2b emits a distinct file:// library; Banner is then a
        # "new" class vs package: AOT twin. Budget must be >0 or Apply rc=6.
        "base": {
            "reservedCidCount": int(os.environ.get("HOTFIX_RESERVED_CIDS", "2048")),
            "reservedSidCount": int(
                os.environ.get(
                    "HOTFIX_RESERVED_SELECTORS",
                    os.environ.get("HOTFIX_RESERVED_SIDS", "1024"),
                )
            ),
        },
        "artifacts": {
            "bytecode": {
                "file": "hotfix.dbc",
                "sha256": hashlib.sha256(dbc).hexdigest(),
                "size": len(dbc),
                "status": "real",
                "magic": "3CBD",
            },
            "selectorMap": {
                "file": "selector_map.json",
                "sha256": hashlib.sha256(sel_path.read_bytes()).hexdigest(),
                "size": sel_path.stat().st_size,
                "status": "filtered",
            },
            "linker": {
                "summary": lm.get("summary"),
            },
        },
        "summary": {
            "appReplaced": sum(1 for f in funcs if f.get("status") == "replaced"),
            "appAdded": sum(1 for f in funcs if f.get("status") == "added"),
        },
        "functions": funcs,
    }
    (pkg / "manifest.json").write_text(
        json.dumps(man, ensure_ascii=False, indent=2) + "\n"
    )

    args.out_zip.parent.mkdir(parents=True, exist_ok=True)
    if args.out_zip.exists():
        args.out_zip.unlink()
    with zipfile.ZipFile(args.out_zip, "w", compression=zipfile.ZIP_STORED) as z:
        z.write(pkg / "hotfix.dbc", "hotfix.dbc")
        z.write(pkg / "manifest.json", "manifest.json")
        z.write(sel_path, "selector_map.json")
    print(
        f"wrote {args.out_zip} bytes={args.out_zip.stat().st_size} "
        f"funcs={len(funcs)} selectors={len(kept)}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
