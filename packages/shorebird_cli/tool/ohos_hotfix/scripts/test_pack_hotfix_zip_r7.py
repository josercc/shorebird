#!/usr/bin/env python3
"""R7 unit gate: State.build must pack; empty functions must refuse.

Run:
  python3 tool/ohos_hotfix/scripts/test_pack_hotfix_zip_r7.py
"""

from __future__ import annotations

import json
import subprocess
import sys
import tempfile
import zipfile
from pathlib import Path

HERE = Path(__file__).resolve().parent
PACK = HERE / "pack_hotfix_zip.py"
DBC_MAGIC = b"\x33\x43\x42\x44"


def _write_fixture(tmpdir: Path, functions: list[dict]) -> tuple[Path, Path, Path]:
    dbc = tmpdir / "hotfix.dbc"
    dbc.write_bytes(DBC_MAGIC + b"\x00" * 12)
    linker = tmpdir / "linker_manifest.json"
    linker.write_text(
        json.dumps({"summary": {"test": True}, "functions": functions}) + "\n"
    )
    sel = tmpdir / "selector_map.json"
    sel.write_text(
        json.dumps(
            {
                "tableSelectorCount": 0,
                "namedSelectorCount": 0,
                "namedInTableRange": 0,
                "selectors": [],
            }
        )
        + "\n"
    )
    return dbc, linker, sel


def _run_pack(
    tmpdir: Path, functions: list[dict]
) -> subprocess.CompletedProcess[str]:
    dbc, linker, sel = _write_fixture(tmpdir, functions)
    out_zip = tmpdir / "hotfix.zip"
    out_dir = tmpdir / "hotfix_pkg"
    return subprocess.run(
        [
            sys.executable,
            str(PACK),
            "--dbc",
            str(dbc),
            "--linker-manifest",
            str(linker),
            "--selector-map",
            str(sel),
            "--app-filter",
            "package:ohos_hotfix_counter/",
            "--out-zip",
            str(out_zip),
            "--out-dir",
            str(out_dir),
        ],
        capture_output=True,
        text=True,
    )


def test_keeps_state_build() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        cp = _run_pack(
            tmp,
            [
                {
                    "library": "package:ohos_hotfix_counter/main.dart",
                    "class": "_CounterPageState",
                    "function": "build",
                    "status": "replaced",
                    "decision": "interpreter",
                    "reason": "fingerprint_changed",
                    "oldSize": 100,
                    "newSize": 120,
                },
                {
                    "library": "package:ohos_hotfix_counter/main.dart",
                    "class": "_CounterPageState",
                    "function": "initState",
                    "status": "replaced",
                    "decision": "interpreter",
                    "reason": "noise",
                    "oldSize": 40,
                    "newSize": 40,
                },
            ],
        )
        assert cp.returncode == 0, cp.stderr or cp.stdout
        assert "funcs=1" in (cp.stdout or ""), cp.stdout
        zpath = tmp / "hotfix.zip"
        with zipfile.ZipFile(zpath) as zf:
            man = json.loads(zf.read("manifest.json"))
        names = [f["function"] for f in man["functions"]]
        assert names == ["build"], names
        assert all(f["function"] != "initState" for f in man["functions"])


def test_refuse_empty_after_filters() -> None:
    with tempfile.TemporaryDirectory() as td:
        tmp = Path(td)
        cp = _run_pack(
            tmp,
            [
                {
                    "library": "package:ohos_hotfix_counter/main.dart",
                    "class": "_CounterPageState",
                    "function": "initState",
                    "status": "replaced",
                    "decision": "interpreter",
                    "reason": "lifecycle_only",
                    "oldSize": 40,
                    "newSize": 40,
                },
                {
                    "library": "package:ohos_hotfix_counter/main.dart",
                    "class": "_CounterPageState",
                    "function": "[tear-off] build",
                    "status": "replaced",
                    "decision": "interpreter",
                    "reason": "stub",
                    "oldSize": 80,
                    "newSize": 80,
                },
            ],
        )
        assert cp.returncode != 0, "empty pack must fail"
        err = (cp.stderr or "") + (cp.stdout or "")
        assert "functions=[]" in err or "refuse empty" in err, err
        assert not (tmp / "hotfix.zip").exists()


def main() -> int:
    test_keeps_state_build()
    test_refuse_empty_after_filters()
    print("PASS R7 pack_hotfix_zip: keep State.build + refuse empty")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
