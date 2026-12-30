#!/usr/bin/env python3
"""Enable Flutter Module (type=1) version injection in flutter-hvigor-plugin.

Stock Flutter-OH only writes versionName/versionCode from local.properties
into app.json5 for Flutter *app* projects (flutterProjectType === 0). Module
hosts (`.ohos`, type === 1) keep AppScope/app.json5 defaults (often
1.0.0 / 1000000), so `flutter build app --build-name/--build-number` and
`flutterpatch release` register the wrong release version.

This patch makes Module builds honor flutter.versionName / flutter.versionCode
the same way app projects do. Idempotent.

Usage:
  patch_module_version_inject.py <flutterRoot> [projectRoot]
"""

from __future__ import annotations

import re
import sys
from pathlib import Path

MARKER = "FLUTTERPATCH_MODULE_VERSION_INJECT"

# Stock guard only injects for app projects (type 0).
_STOCK = re.compile(
    r"// app\.json5\s*\n"
    r"\s*if \(flutterProjectType === 0\) \{\s*\n"
    r"(\s*)const appJsonOpt = appContext\.getAppJsonOpt\(\)\s*\n"
    r"\s*appJsonOpt\['app'\]\['versionCode'\] = Number\(properties\['flutter\.versionCode'\] \?\? 1\)\s*\n"
    r"\s*appJsonOpt\['app'\]\['versionName'\] = properties\['flutter\.versionName'\] \?\? '1\.0'\s*\n"
    r"\s*appContext\.setAppJsonOpt\(appJsonOpt\)\s*\n"
    r"\s*\}",
    re.M,
)

_PATCHED = """// app.json5 — FLUTTERPATCH_MODULE_VERSION_INJECT
        // Also inject for Flutter Module (type 1): Flutter writes
        // flutter.versionName/Code to .ohos/local.properties, but stock
        // plugin only applied them for app projects (type 0).
        if (flutterProjectType === 0 || flutterProjectType === 1) {
          const appJsonOpt = appContext.getAppJsonOpt()
          appJsonOpt['app']['versionCode'] = Number(properties['flutter.versionCode'] ?? 1)
          appJsonOpt['app']['versionName'] = properties['flutter.versionName'] ?? '1.0'
          appContext.setAppJsonOpt(appJsonOpt)
        }"""


def _patch_file(path: Path) -> str:
    text = path.read_text(encoding="utf-8")
    if MARKER in text:
        return "already"
    match = _STOCK.search(text)
    if not match:
        return "no_match"
    path.write_text(_STOCK.sub(_PATCHED, text, count=1), encoding="utf-8")
    return "patched"


def _candidates(flutter_root: Path, project_root: Path | None) -> list[Path]:
    out: list[Path] = []
    seen: set[str] = set()

    def add(path: Path) -> None:
        key = str(path.resolve()) if path.exists() else str(path)
        if key in seen:
            return
        seen.add(key)
        out.append(path)

    add(
        flutter_root
        / "packages"
        / "flutter_tools"
        / "hvigor"
        / "src"
        / "plugin"
        / "flutter-hvigor-plugin.ts"
    )

    if project_root is not None:
        for rel in (
            Path(".ohos")
            / "node_modules"
            / "flutter-hvigor-plugin"
            / "src"
            / "plugin"
            / "flutter-hvigor-plugin.ts",
            Path("ohos")
            / "node_modules"
            / "flutter-hvigor-plugin"
            / "src"
            / "plugin"
            / "flutter-hvigor-plugin.ts",
        ):
            add(project_root / rel)

    return out


def main(argv: list[str]) -> int:
    if len(argv) < 2:
        print(
            "usage: patch_module_version_inject.py <flutterRoot> [projectRoot]",
            file=sys.stderr,
        )
        return 2

    flutter_root = Path(argv[1]).expanduser().resolve()
    project_root = (
        Path(argv[2]).expanduser().resolve() if len(argv) > 2 else None
    )
    if not flutter_root.is_dir():
        print(f"ERR: flutterRoot missing: {flutter_root}", file=sys.stderr)
        return 1

    patched = 0
    already = 0
    missing = 0
    for path in _candidates(flutter_root, project_root):
        if not path.is_file():
            missing += 1
            continue
        status = _patch_file(path)
        if status == "patched":
            print(f"patched {path}")
            patched += 1
        elif status == "already":
            print(f"already {path}")
            already += 1
        else:
            print(f"WARN: no Ohos Module version inject site in {path}")

    if patched == 0 and already == 0:
        print(
            "WARN: no flutter-hvigor-plugin.ts patched "
            "(may already be stubbed, or not extracted yet)"
        )
        return 0

    print(
        f"module_version_inject: patched={patched} already={already} "
        f"missing={missing}"
    )
    return 0


if __name__ == "__main__":
    raise SystemExit(main(sys.argv))
