#!/usr/bin/env python3
"""Stub AutoFill(API26) types when the host HarmonyOS SDK is older (≤API24).

Flutter-OH embedding's OhosAutoFillHelper.ets references autoFillManager.AutoFillType /
ViewData / requestAutoFill. Hosts compiling with API ≤24 fail ArkTS. Hotfix demos do
not need autofill — rewrite those call sites to early-return stubs.

Usage:
  patch_autofill_host_sdk.py <flutterRoot> [projectOhosDir]
"""

import gzip
import io
import os
import re
import sys
import tarfile
from pathlib import Path
from typing import Optional

MARKER = "/* FLUTTERPATCH_HOST_AUTOFILL_STUB */"


def patch_text(text):
  # type: (str) -> Optional[str]
    if MARKER in text or "COMMUNITY_API24_AUTOFILL_STUB" in text:
        return None
    text = text.replace(
        "autoFillType: autoFillManager.AutoFillType;",
        "autoFillType: number;",
    )
    text = re.sub(
        r"private static toSdkAutoFillType\(value: number\): autoFillManager\.AutoFillType \{\s*"
        r"return value as autoFillManager\.AutoFillType;\s*\}",
        "private static toSdkAutoFillType(value: number): number {\n    return value;\n  }",
        text,
        count=1,
        flags=re.S,
    )
    text = re.sub(
        r"private static toManagerViewData\(viewData: OhosViewData\): autoFillManager\.ViewData \{.*?"
        r"return managerViewData as autoFillManager\.ViewData;\s*\}",
        "private static toManagerViewData(viewData: OhosViewData): Object {\n"
        "    return viewData as Object;\n  }",
        text,
        count=1,
        flags=re.S,
    )
    text = text.replace(
        "static parseFillResult(viewData: autoFillManager.ViewData): Map<number, string> {",
        "static parseFillResult(viewData: Object): Map<number, string> {",
    )
    text = re.sub(
        r"static requestAutoFill\(\s*"
        r"uiContext: UIContext,\s*"
        r"viewData: OhosViewData,\s*"
        r"autoFillType: number,\s*"
        r"onSuccess: \(values: Map<number, string>\) => void,\s*"
        r"onFailure: \(errCode: number\) => void,\s*"
        r"\): void \{.*?\n  \}",
        "static requestAutoFill(\n"
        "    uiContext: UIContext,\n"
        "    viewData: OhosViewData,\n"
        "    autoFillType: number,\n"
        "    onSuccess: (values: Map<number, string>) => void,\n"
        "    onFailure: (errCode: number) => void,\n"
        "  ): void {\n"
        "    // FLUTTERPATCH_HOST_AUTOFILL_STUB: host SDK lacks AutoFillType/ViewData.\n"
        "    onFailure(-1);\n"
        "  }",
        text,
        count=1,
        flags=re.S,
    )
    text = re.sub(
        r"static requestAutoSave\(\s*"
        r"uiContext: UIContext,\s*"
        r"viewData: OhosViewData,\s*"
        r"napiCallback: autoFillManager\.AutoSaveCallback,\s*"
        r"\): void \{.*?\n  \}",
        "static requestAutoSave(\n"
        "    uiContext: UIContext,\n"
        "    viewData: OhosViewData,\n"
        "    napiCallback: autoFillManager.AutoSaveCallback,\n"
        "  ): void {\n"
        "    // FLUTTERPATCH_HOST_AUTOFILL_STUB\n"
        "    napiCallback.onFailure();\n"
        "  }",
        text,
        count=1,
        flags=re.S,
    )
    live = "\n".join(
        ln
        for ln in text.splitlines()
        if not ln.strip().startswith(("*", "/*", "//")) and "/**" not in ln
    )
    if (
        "autoFillManager.AutoFillType" in live
        or "autoFillManager.ViewData" in live
        or "autoFillManager.FillRequest" in live
        or "autoFillManager.requestAutoFill" in live
        or "as autoFillManager.SaveRequest" in live
    ):
        raise SystemExit("autofill patch incomplete (live refs remain)")
    return MARKER + "\n" + text


def patch_ets_file(path: Path) -> bool:
    text = path.read_text(encoding="utf-8")
    new = patch_text(text)
    if new is None:
        print(f"already patched: {path}")
        return False
    path.write_text(new, encoding="utf-8")
    print(f"patched ets → {path}")
    return True


def patch_embedding_har(har: Path) -> bool:
    raw = gzip.decompress(har.read_bytes())
    changed = False
    out = io.BytesIO()
    with tarfile.open(fileobj=io.BytesIO(raw), mode="r:") as tin, tarfile.open(
        fileobj=out, mode="w"
    ) as tout:
        for member in tin.getmembers():
            base = Path(member.name).name
            if base.startswith("._"):
                continue
            if base == "OhosAutoFillHelper.ets":
                f = tin.extractfile(member)
                data = f.read() if f is not None else b""
                text = data.decode("utf-8")
                new = patch_text(text)
                if new is None:
                    info = tarfile.TarInfo(name=member.name)
                    info.size = len(data)
                    info.mode = member.mode
                    info.mtime = member.mtime or 0
                    tout.addfile(info, io.BytesIO(data))
                    print(f"already patched (in har): {har.name}")
                    continue
                payload = new.encode("utf-8")
                info = tarfile.TarInfo(name=member.name)
                info.size = len(payload)
                info.mode = member.mode
                info.mtime = member.mtime or 0
                tout.addfile(info, io.BytesIO(payload))
                changed = True
                continue
            fileobj = tin.extractfile(member)
            tout.addfile(member, fileobj if fileobj is not None else io.BytesIO())
    if not changed:
        return False
    tmp = har.with_suffix(har.suffix + ".tmp")
    tmp.write_bytes(gzip.compress(out.getvalue(), compresslevel=9))
    os.replace(tmp, har)
    print(f"patched embedding har → {har}")
    return True


def main() -> None:
    if len(sys.argv) < 2:
        raise SystemExit("usage: patch_autofill_host_sdk.py <flutterRoot> [projectOhosDir]")
    flutter_root = Path(sys.argv[1])
    project_ohos = Path(sys.argv[2]) if len(sys.argv) > 2 else None
    ets_hits = 0
    har_hits = 0

    eng = (
        flutter_root
        / "bin"
        / "cache"
        / "artifacts"
        / "engine"
        / "ohos-arm64-release"
    )
    if eng.is_dir():
        for har in eng.glob("flutter_embedding_*.har"):
            if patch_embedding_har(har):
                har_hits += 1
    else:
        print(f"WARN: engine dir missing: {eng}")

    if project_ohos is not None and project_ohos.exists():
        for path in project_ohos.rglob("OhosAutoFillHelper.ets"):
            if patch_ets_file(path):
                ets_hits += 1

    if ets_hits == 0 and har_hits == 0:
        print(
            "WARN: no OhosAutoFillHelper.ets / embedding har patched "
            "(may already be stubbed, or not extracted yet)"
        )


if __name__ == "__main__":
    main()
