#!/usr/bin/env python3
"""Flutterpatch OHOS hotfix pipeline (dbc + linker → hotfix.zip).

Uses the OHOS-pinned Flutter SDK (FLUTTER_ROOT) — no external workspace.

Modes:
  baseline  Capture AOT baseline under build/ohos/flutterpatch/baseline/
  patch     Diff current lib/ vs baseline → build/ohos/flutterpatch/hotfix.zip

Env / args:
  --flutter-root   CPF/OHOS Flutter SDK root
  --project-root   Flutter app root (pubspec.yaml + ohos/ + lib/)
  --package-name   pubspec name (auto-read if omitted)

R3 previous-aware (product default ON for patch):
  FLUTTERPATCH_PREVIOUS_ELF=1|0   gen_snapshot --previous_elf + sizes (default 1)
  FLUTTERPATCH_CASCADE_MODE       linker cascade bridge: off|framework|all
                                  (default framework)
"""

from __future__ import annotations

import argparse
import json
import os
import shutil
import subprocess
import sys
from pathlib import Path

SCRIPTS = Path(__file__).resolve().parent / "scripts"


def die(msg: str) -> None:
    print(f"ERR: {msg}", file=sys.stderr)
    raise SystemExit(1)


def gen_dynamic_interface(
    *,
    package_name: str,
    host_lib: Path,
    out: Path,
    mode: str,
    flutter_root: Path,
    package_config: Path,
) -> None:
    """Write dynamic_interface.yaml (release) or dynamic_interface_d2b.yaml."""
    cmd = [
        sys.executable,
        str(SCRIPTS / "gen_dynamic_interface.py"),
        "--host-name",
        package_name,
        "--host-lib",
        str(host_lib),
        "--exclude",
        "_flutterpatch_d2b_entry.dart",
        "--mode",
        mode,
        "--flutter-root",
        str(flutter_root),
        "--out",
        str(out),
    ]
    if package_config.is_file():
        cmd.extend(["--package-config", str(package_config)])
    run(cmd)


def run(cmd: list[str], *, cwd: Path | None = None, log: Path | None = None) -> int:
    print("+", " ".join(cmd), flush=True)
    if log is None:
        return subprocess.call(cmd, cwd=str(cwd) if cwd else None)
    with log.open("w") as fh:
        p = subprocess.run(
            cmd,
            cwd=str(cwd) if cwd else None,
            stdout=fh,
            stderr=subprocess.STDOUT,
            text=True,
        )
        return p.returncode


def read_package_name(project: Path) -> str:
    pubspec = project / "pubspec.yaml"
    if not pubspec.is_file():
        die(f"missing {pubspec}")
    for line in pubspec.read_text().splitlines():
        if line.startswith("name:"):
            return line.split(":", 1)[1].strip().strip("'\"")
    die("pubspec.yaml missing name:")
    return ""


def tool_paths(flutter_root: Path) -> dict[str, Path]:
    dart = flutter_root / "bin" / "cache" / "dart-sdk" / "bin" / "dart"
    dartao = flutter_root / "bin" / "cache" / "dart-sdk" / "bin" / "dartaotruntime"
    fs = (
        flutter_root
        / "bin"
        / "cache"
        / "dart-sdk"
        / "bin"
        / "snapshots"
        / "frontend_server_aot.dart.snapshot"
    )
    d2b = (
        flutter_root
        / "bin"
        / "cache"
        / "dart-sdk"
        / "bin"
        / "snapshots"
        / "dart2bytecode.dart.snapshot"
    )
    sdkroot = (
        flutter_root
        / "bin"
        / "cache"
        / "artifacts"
        / "engine"
        / "common"
        / "flutter_patched_sdk_product"
    )
    platform = (
        flutter_root
        / "bin"
        / "cache"
        / "dart-sdk"
        / "lib"
        / "_internal"
        / "vm_platform.dill"
    )
    # Host gen_snapshot for ohos-arm64-release (macOS/Linux host arches).
    engine = flutter_root / "bin" / "cache" / "artifacts" / "engine"
    gs_candidates = [
        engine / "ohos-arm64-release" / "darwin-arm64" / "gen_snapshot",
        engine / "ohos-arm64-release" / "darwin-x64" / "gen_snapshot",
        engine / "ohos-arm64-release" / "linux-arm64" / "gen_snapshot",
        engine / "ohos-arm64-release" / "linux-x64" / "gen_snapshot",
        engine / "darwin-arm64" / "gen_snapshot",
        engine / "darwin-x64" / "gen_snapshot",
        engine / "linux-arm64" / "gen_snapshot",
        engine / "linux-x64" / "gen_snapshot",
    ]
    gs = next((p for p in gs_candidates if p.is_file()), None)
    if gs is None:
        # Last resort: any gen_snapshot under ohos-arm64-release.
        ohos_rel = engine / "ohos-arm64-release"
        if ohos_rel.is_dir():
            found = sorted(ohos_rel.rglob("gen_snapshot"))
            gs = next((p for p in found if p.is_file()), None)
    if gs is None:
        die("gen_snapshot not found under Flutter SDK (ohos-arm64-release)")
    for label, path in {
        "dart": dart,
        "dartaotruntime": dartao,
        "frontend_server": fs,
        "dart2bytecode": d2b,
        "sdkroot": sdkroot,
        "platform": platform,
    }.items():
        if not path.exists():
            die(f"missing {label}: {path}")
    # Optional: dart package_config for dump_selector_map (kernel/vm).
    pc = (
        flutter_root
        / "engine"
        / "src"
        / "flutter"
        / "third_party"
        / "dart"
        / ".dart_tool"
        / "package_config.json"
    )
    return {
        "dart": dart,
        "dartao": dartao,
        "fs": fs,
        "d2b": d2b,
        "sdkroot": sdkroot,
        "platform": platform,
        "gs": gs,
        "package_config": pc,
    }


def write_pkg_cfg(src_cfg: Path, host_root: Path, package_name: str, out_cfg: Path) -> None:
    cfg = json.loads(src_cfg.read_text())
    root = host_root.resolve().as_uri() + "/"
    pkgs = []
    for p in cfg.get("packages", []):
        p = dict(p)
        if p.get("name") == package_name:
            p["rootUri"] = root
            p["packageUri"] = "lib/"
        pkgs.append(p)
    cfg["packages"] = pkgs
    out_cfg.parent.mkdir(parents=True, exist_ok=True)
    out_cfg.write_text(json.dumps(cfg, indent=2) + "\n")


def rsync_lib(src_lib: Path, dst_host: Path) -> None:
    dst_lib = dst_host / "lib"
    if dst_lib.exists():
        shutil.rmtree(dst_lib)
    dst_host.mkdir(parents=True, exist_ok=True)
    shutil.copytree(src_lib, dst_lib)


def gen_snapshot_supports_previous_elf(gs: Path) -> bool:
    """Probe gen_snapshot binary for --previous_elf (custom Dart flag; not in --help)."""
    try:
        return b"previous_elf" in gs.read_bytes()
    except OSError:
        return False


def previous_aware_enabled() -> bool:
    """Product default ON; set FLUTTERPATCH_PREVIOUS_ELF=0 to disable."""
    return os.environ.get("FLUTTERPATCH_PREVIOUS_ELF", "1").strip() != "0"


def cascade_mode() -> str:
    """Linker cascade bridge default framework (R3 previous-aware product path)."""
    mode = os.environ.get("FLUTTERPATCH_CASCADE_MODE", "framework").strip() or "framework"
    if mode not in ("off", "framework", "all"):
        die(f"bad FLUTTERPATCH_CASCADE_MODE={mode!r} (want off|framework|all)")
    return mode


def build_gen_snapshot_cmd(
    gs: Path,
    *,
    dill: Path,
    elf: Path,
    sizes: Path,
    trace: Path,
    previous_sizes: Path | None = None,
    previous_elf: Path | None = None,
) -> tuple[list[str], dict[str, object]]:
    """Assemble gen_snapshot argv + previous-aware evidence dict."""
    cmd = [
        str(gs),
        "--snapshot-kind=app-aot-elf",
        f"--elf={elf}",
        "--strip",
        "--force-indirect-calls",
        f"--print_instructions_sizes_to={sizes}",
        f"--trace_precompiler_to={trace}",
    ]
    evidence: dict[str, object] = {
        "previousAwareRequested": False,
        "previousElfApplied": False,
        "gsSupportsPreviousElf": gen_snapshot_supports_previous_elf(gs),
        "previousSizes": None,
        "previousElf": None,
    }
    if previous_sizes is not None and previous_elf is not None and previous_aware_enabled():
        evidence["previousAwareRequested"] = True
        evidence["previousSizes"] = str(previous_sizes)
        evidence["previousElf"] = str(previous_elf)
        if evidence["gsSupportsPreviousElf"]:
            cmd.extend(
                [
                    f"--previous_instructions_sizes={previous_sizes}",
                    f"--previous_elf={previous_elf}",
                ]
            )
            evidence["previousElfApplied"] = True
    cmd.append(str(dill))
    return cmd, evidence


def compile_aot(
    tools: dict[str, Path],
    *,
    entry: str,
    packages: Path,
    di: Path,
    dill: Path,
    elf: Path,
    sizes: Path,
    trace: Path,
    log: Path,
    plugin_args: list[str],
    previous_sizes: Path | None = None,
    previous_elf: Path | None = None,
    previous_aware_out: Path | None = None,
) -> dict[str, object]:
    fs_cmd = [
        str(tools["dartao"]),
        str(tools["fs"]),
        "--sdk-root",
        str(tools["sdkroot"]),
        "--target=flutter",
        "--aot",
        "--tfa",
        "--dynamic-interface",
        str(di),
        "--packages",
        str(packages),
        "--output-dill",
        str(dill),
        "--verbosity=error",
        *plugin_args,
        entry,
    ]
    rc = run(fs_cmd, log=log)
    text = log.read_text(errors="replace") if log.is_file() else ""
    if "Error:" in text:
        print(text[-4000:], file=sys.stderr)
        die(f"frontend_server Error (see {log})")
    if not dill.is_file() or dill.stat().st_size == 0:
        die(f"missing dill {dill} rc={rc}")

    gs_log = log.with_name(log.stem + "_gs.log")
    gs_cmd, evidence = build_gen_snapshot_cmd(
        tools["gs"],
        dill=dill,
        elf=elf,
        sizes=sizes,
        trace=trace,
        previous_sizes=previous_sizes,
        previous_elf=previous_elf,
    )
    if evidence.get("previousElfApplied"):
        print(
            "  R3 previous-aware: --previous_elf + --previous_instructions_sizes",
            flush=True,
        )
    elif evidence.get("previousAwareRequested") and not evidence.get(
        "gsSupportsPreviousElf"
    ):
        print(
            "WARN: FLUTTERPATCH_PREVIOUS_ELF=1 but gen_snapshot lacks --previous_elf (skip)",
            file=sys.stderr,
        )
    gs_rc = run(gs_cmd, log=gs_log)
    if gs_rc != 0 or not elf.is_file() or elf.stat().st_size == 0:
        print(gs_log.read_text(errors="replace")[-4000:], file=sys.stderr)
        die(f"gen_snapshot failed rc={gs_rc}")
    if not sizes.is_file():
        die(f"sizes missing: {sizes}")
    if previous_aware_out is not None:
        previous_aware_out.parent.mkdir(parents=True, exist_ok=True)
        previous_aware_out.write_text(json.dumps(evidence, indent=2) + "\n")
    return evidence


def plugin_args(project: Path) -> list[str]:
    reg = project / ".dart_tool" / "flutter_build" / "dart_plugin_registrant.dart"
    if not reg.is_file():
        return []
    uri = reg.resolve().as_uri()
    return [
        "--source",
        uri,
        "--source",
        "package:flutter/src/dart_plugin_registrant.dart",
        f"-Dflutter.dart_plugin_registrant={uri}",
    ]


def cmd_baseline(args: argparse.Namespace) -> None:
    flutter_root = Path(args.flutter_root)
    project = Path(args.project_root)
    package_name = args.package_name or read_package_name(project)
    tools = tool_paths(flutter_root)

    out = project / "build" / "ohos" / "flutterpatch"
    baseline = out / "baseline"
    stage = out / "stage_baseline"
    stage_out = stage / "out"
    for d in (baseline, stage_out):
        d.mkdir(parents=True, exist_ok=True)

    src_cfg = project / ".dart_tool" / "package_config.json"
    if not src_cfg.is_file():
        die("run flutter pub get first (missing .dart_tool/package_config.json)")

    host = stage / "host"
    rsync_lib(project / "lib", host)
    # Save pristine lib for later IPA / source_fp.
    if (baseline / "lib").exists():
        shutil.rmtree(baseline / "lib")
    shutil.copytree(host / "lib", baseline / "lib")

    run(
        [
            sys.executable,
            str(SCRIPTS / "annotate_ipa_never_inline.py"),
            "--root",
            str(host),
        ]
    )
    di = stage / "dynamic_interface.yaml"
    di_d2b = stage / "dynamic_interface_d2b.yaml"
    gen_dynamic_interface(
        package_name=package_name,
        host_lib=host / "lib",
        out=di,
        mode="release",
        flutter_root=flutter_root,
        package_config=src_cfg,
    )
    gen_dynamic_interface(
        package_name=package_name,
        host_lib=host / "lib",
        out=di_d2b,
        mode="d2b",
        flutter_root=flutter_root,
        package_config=src_cfg,
    )
    pkg_cfg = stage / "package_config.json"
    write_pkg_cfg(src_cfg, host, package_name, pkg_cfg)

    compile_aot(
        tools,
        entry=f"package:{package_name}/main.dart",
        packages=pkg_cfg,
        di=di,
        dill=stage_out / "host_aot.dill",
        elf=stage_out / "libapp.so",
        sizes=stage_out / "sizes_base.json",
        trace=stage_out / "trace_base.json",
        log=stage_out / "frontend_aot.log",
        plugin_args=plugin_args(project),
    )

    # Persist baseline artifacts
    for name in (
        "host_aot.dill",
        "libapp.so",
        "sizes_base.json",
        "trace_base.json",
    ):
        shutil.copy2(stage_out / name, baseline / name)
    shutil.copy2(di, baseline / "dynamic_interface.yaml")
    shutil.copy2(di_d2b, baseline / "dynamic_interface_d2b.yaml")
    shutil.copy2(pkg_cfg, baseline / "package_config.json")
    # Also keep no-aot dill for d2b import-dill
    fs_cmd = [
        str(tools["dartao"]),
        str(tools["fs"]),
        "--sdk-root",
        str(tools["sdkroot"]),
        "--target=flutter",
        "--no-aot",
        "--dynamic-interface",
        str(di),
        "--packages",
        str(pkg_cfg),
        "--output-dill",
        str(stage_out / "host_no_aot.dill"),
        "--verbosity=error",
        *plugin_args(project),
        f"package:{package_name}/main.dart",
    ]
    run(fs_cmd, log=stage_out / "frontend_no_aot.log")
    if (stage_out / "host_no_aot.dill").is_file():
        shutil.copy2(stage_out / "host_no_aot.dill", baseline / "host_no_aot.dill")

    meta = {
        "package": package_name,
        "flutter_root": str(flutter_root),
    }
    (baseline / "meta.json").write_text(json.dumps(meta, indent=2) + "\n")
    print(f"PASS baseline → {baseline}")


def cmd_patch(args: argparse.Namespace) -> None:
    flutter_root = Path(args.flutter_root)
    project = Path(args.project_root)
    package_name = args.package_name or read_package_name(project)
    tools = tool_paths(flutter_root)

    out = project / "build" / "ohos" / "flutterpatch"
    baseline = out / "baseline"
    if not (baseline / "libapp.so").is_file():
        die(
            f"missing baseline at {baseline}\n"
            "Run a release first (flutterpatch release --platforms=ohos) "
            "so baseline AOT artifacts are captured."
        )

    # Lab/verify: reuse a prebuilt slim zip (skip linker/d2b) then let CLI upload.
    prebuilt = os.environ.get("FLUTTERPATCH_PREBUILT_HOTFIX_ZIP", "").strip()
    if prebuilt:
        src = Path(prebuilt)
        if not src.is_file():
            die(f"FLUTTERPATCH_PREBUILT_HOTFIX_ZIP missing: {src}")
        dest = out / "hotfix.zip"
        dest.parent.mkdir(parents=True, exist_ok=True)
        shutil.copy2(src, dest)
        print(f"PASS patch (prebuilt) → {dest}")
        return

    stage = out / "stage_patch"
    if stage.exists():
        shutil.rmtree(stage)
    stage_out = stage / "out"
    linker_out = stage / "linker_out"
    hotfix_pkg = stage / "hotfix_pkg"
    for d in (stage_out, linker_out, hotfix_pkg):
        d.mkdir(parents=True, exist_ok=True)

    src_cfg = project / ".dart_tool" / "package_config.json"
    if not src_cfg.is_file():
        die("run flutter pub get first")

    host_old = stage / "host_old"
    host_new = stage / "host_new"
    rsync_lib(baseline / "lib", host_old)
    rsync_lib(project / "lib", host_new)

    # IPA harden + rewrite on host_new
    run(
        [
            sys.executable,
            str(SCRIPTS / "annotate_ipa_never_inline.py"),
            "--root",
            str(host_new),
        ]
    )
    run(
        [
            sys.executable,
            str(SCRIPTS / "rewrite_ipa_pure_literal.py"),
            "--old-host",
            str(host_old),
            "--new-host",
            str(host_new),
            "--out",
            str(stage_out / "ipa_rewrite_lit.json"),
        ]
    )
    run(
        [
            sys.executable,
            str(SCRIPTS / "rewrite_ipa_const_text.py"),
            "--old-host",
            str(host_old),
            "--new-host",
            str(host_new),
            "--out",
            str(stage_out / "ipa_rewrite.json"),
        ]
    )
    # merge rewrite reports
    rows = []
    for name in ("ipa_rewrite.json", "ipa_rewrite_lit.json"):
        p = stage_out / name
        if p.is_file():
            rows.extend(json.loads(p.read_text()).get("rewrites") or [])
    (stage_out / "ipa_rewrite_all.json").write_text(
        json.dumps({"rewrites": rows}, indent=2) + "\n"
    )

    pc_rc = run(
        [
            sys.executable,
            str(SCRIPTS / "precheck_patch_surface.py"),
            "--old-host",
            str(host_old),
            "--new-host",
            str(host_new),
            "--ipa-rewrite-report",
            str(stage_out / "ipa_rewrite_all.json"),
            "--out",
            str(out / "precheck_patch_surface.json"),
        ]
    )
    if pc_rc != 0:
        die(f"precheck_patch_surface failed rc={pc_rc}")
    # Product default: allow new .dart libraries (engine soft-New); CID/SID
    # windows from release. Strict opt-out: HOTFIX_DENY_NEW_LIBRARY=1.
    cid_cmd = [
        sys.executable,
        str(SCRIPTS / "precheck_new_cid.py"),
        "--old-host",
        str(host_old),
        "--new-host",
        str(host_new),
        "--reserved-cid-count",
        os.environ.get("HOTFIX_RESERVED_CIDS", "2048"),
        "--reserved-sid-count",
        os.environ.get("HOTFIX_RESERVED_SELECTORS", "1024"),
        "--out",
        str(stage_out / "precheck_new_cid.json"),
    ]
    if os.environ.get("HOTFIX_DENY_NEW_LIBRARY", "0") == "1":
        cid_cmd.append("--deny-new-library")
    cid_rc = run(cid_cmd)
    if cid_rc != 0:
        die(f"precheck_new_cid failed rc={cid_rc}")

    di = baseline / "dynamic_interface.yaml"
    if not di.is_file():
        di = stage / "dynamic_interface.yaml"
        gen_dynamic_interface(
            package_name=package_name,
            host_lib=host_new / "lib",
            out=di,
            mode="release",
            flutter_root=flutter_root,
            package_config=src_cfg,
        )

    # d2b --validate needs broad-sdk callable (Material / dart:ui / code_push).
    # Always refresh so older baselines with a narrow validate yaml still patch.
    di_d2b = baseline / "dynamic_interface_d2b.yaml"
    gen_dynamic_interface(
        package_name=package_name,
        host_lib=host_new / "lib",
        out=di_d2b,
        mode="d2b",
        flutter_root=flutter_root,
        package_config=src_cfg,
    )

    pkg_new = stage / "package_config_new.json"
    write_pkg_cfg(src_cfg, host_new, package_name, pkg_new)

    prev_sizes = baseline / "sizes_base.json"
    prev_elf = baseline / "libapp.so"
    if not prev_sizes.is_file() or not prev_elf.is_file():
        die(f"baseline missing sizes/libapp for previous-aware: {prev_sizes} / {prev_elf}")

    pa_evidence = compile_aot(
        tools,
        entry=f"package:{package_name}/main.dart",
        packages=pkg_new,
        di=di,
        dill=stage_out / "host_aot_new.dill",
        elf=stage_out / "libapp_new.so",
        sizes=stage_out / "sizes_new.json",
        trace=stage_out / "trace_new.json",
        log=stage_out / "frontend_aot_new.log",
        plugin_args=plugin_args(project),
        previous_sizes=prev_sizes,
        previous_elf=prev_elf,
        previous_aware_out=stage_out / "previous_aware.json",
    )

    run(
        [
            sys.executable,
            str(SCRIPTS / "hash_dart_methods.py"),
            "--host",
            str(host_old),
            "--host-name",
            package_name,
            "--out",
            str(stage_out / "source_fp_base.json"),
        ]
    )
    run(
        [
            sys.executable,
            str(SCRIPTS / "hash_dart_methods.py"),
            "--host",
            str(host_new),
            "--host-name",
            package_name,
            "--out",
            str(stage_out / "source_fp_new.json"),
        ]
    )

    cm = cascade_mode()
    linker_cmd = [
        sys.executable,
        str(SCRIPTS / "func_linker_mvp.py"),
        "--old-sizes",
        str(baseline / "sizes_base.json"),
        "--new-sizes",
        str(stage_out / "sizes_new.json"),
        "--old-trace",
        str(baseline / "trace_base.json"),
        "--new-trace",
        str(stage_out / "trace_new.json"),
        "--old-aot",
        str(baseline / "libapp.so"),
        "--new-aot",
        str(stage_out / "libapp_new.so"),
        "--new-kernel",
        str(stage_out / "host_aot_new.dill"),
        "--old-source-fp",
        str(stage_out / "source_fp_base.json"),
        "--new-source-fp",
        str(stage_out / "source_fp_new.json"),
        "--out",
        str(linker_out),
        "--app-filter",
        f"package:{package_name}/",
        "--cascade-mode",
        cm,
    ]
    print(
        f"  R3 product path: previous_elf_applied={pa_evidence.get('previousElfApplied')} "
        f"cascade_mode={cm}",
        flush=True,
    )
    if run(linker_cmd) != 0:
        die("linker failed")
    if not (linker_out / "manifest.json").is_file():
        die("linker manifest missing")

    warn_rc = run(
        [
            sys.executable,
            str(SCRIPTS / "warn_unpatchable.py"),
            "--old-source-fp",
            str(stage_out / "source_fp_base.json"),
            "--new-source-fp",
            str(stage_out / "source_fp_new.json"),
            "--linker-manifest",
            str(linker_out / "manifest.json"),
            "--out",
            str(stage_out / "unpatchable_warnings.json"),
            "--fail-on-missed",
        ]
    )
    if warn_rc != 0:
        die(f"warn_unpatchable failed rc={warn_rc}")

    # no-aot dill for import-dill (prefer baseline copy)
    no_aot = baseline / "host_no_aot.dill"
    if not no_aot.is_file():
        no_aot = stage_out / "host_no_aot.dill"
        fs_cmd = [
            str(tools["dartao"]),
            str(tools["fs"]),
            "--sdk-root",
            str(tools["sdkroot"]),
            "--target=flutter",
            "--no-aot",
            "--dynamic-interface",
            str(di),
            "--packages",
            str(pkg_new),
            "--output-dill",
            str(no_aot),
            "--verbosity=error",
            *plugin_args(project),
            f"package:{package_name}/main.dart",
        ]
        run(fs_cmd, log=stage_out / "frontend_no_aot.log")

    # dart2bytecode: compile ONLY patched app libraries (never whole main.dart).
    # Importing main.dart pulls Flutter Material into the dbc and Apply aborts with
    # "Unable to find library package:flutter/src/widgets/binding.dart".
    linker_man = linker_out / "manifest.json"
    if not linker_man.is_file():
        die(f"missing linker manifest: {linker_man}")
    lm = json.loads(linker_man.read_text())
    patch_libs: list[str] = []
    prefix = f"package:{package_name}/"
    for r in lm.get("functions") or []:
        if r.get("decision") != "interpreter":
            continue
        if r.get("status") not in ("replaced", "added"):
            continue
        lib = r.get("library") or ""
        if not lib.startswith(prefix):
            continue
        raw_name = r.get("function") or ""
        # Match pack_hotfix_zip filters: stubs/tear-offs must not pull a whole
        # library into dbc (Allocate stubs → "Unable to find function Object.").
        if raw_name.startswith("[Stub]") or "Allocate " in raw_name:
            continue
        if raw_name.startswith("[tear-off]") or "[tear-off-extractor]" in raw_name:
            continue
        if raw_name.startswith("dyn:"):
            continue
        if raw_name in (".ctor", ".do"):
            continue
        name = raw_name[4:] if raw_name.startswith("new ") else raw_name
        # R7: keep Widget.build in d2b surface (same set as pack_hotfix_zip).
        if name in {
            "initState",
            "dispose",
            "didUpdateWidget",
            "didChangeDependencies",
            "deactivate",
            "reassemble",
            "createState",
        }:
            continue
        rel = lib[len(prefix) :]
        if rel and rel not in patch_libs:
            patch_libs.append(rel)
    if not patch_libs:
        die("no app interpreter libs for d2b entry — refuse empty bytecode surface")
    # Prefer leaf libs; drop main.dart when other libs exist.
    if len(patch_libs) > 1 and "main.dart" in patch_libs:
        patch_libs = [x for x in patch_libs if x != "main.dart"]
    for rel in patch_libs:
        if not (host_new / "lib" / rel).is_file():
            die(f"d2b entry missing lib/{rel}")
    # Compile the primary patched library as the d2b root.
    # A stub that only `import`s the lib is NOT enough — with --import-dill,
    # imports are satisfied from dill and never re-emitted (empty-main dbc).
    # package: URI + --import-dill null-checks on large hosts (CFE crash);
    # meta_app / demo use the staged *file path* instead. Apply still binds
    # via prefer_lib / package URI recorded in the bytecode component.
    #
    # Flutter-touching interpreter libs: URI-split via make_uri_split_bc_entry
    # (stage/out/_flutterpatch_d2b_entry.dart) so BC URI ≠ package: AOT twin.
    primary = patch_libs[0]
    primary_path = (host_new / "lib" / primary).resolve()
    # Under host_new/lib so package URI ≠ AOT twin; stage/out file:// CFE-crashes
    # with import-dill on large hosts (meta_app).
    uri_split_out = host_new / "lib" / "_flutterpatch_d2b_entry.dart"
    uri_split_script = SCRIPTS / "make_uri_split_bc_entry.py"
    if not uri_split_script.is_file():
        # Fallback: repo scripts/ when tool tree copy is missing.
        uri_split_script = (
            Path(__file__).resolve().parents[2]
            / "scripts"
            / "make_uri_split_bc_entry.py"
        )
    uri_cmd = [
        sys.executable,
        str(uri_split_script),
        "--host-new-lib",
        str(host_new / "lib"),
        "--out",
        str(uri_split_out),
        "--package-name",
        package_name,
        "--linker-manifest",
        str(linker_man),
        # Prefer the same primary leaf run_pipeline already selected.
        "--rel",
        primary,
    ]
    uri_rc = run(uri_cmd, log=stage_out / "uri_split_bc_entry.log")
    if uri_rc == 0 and uri_split_out.is_file():
        primary_path = uri_split_out.resolve()
        print(f"d2b mode=uri_split_auto entry={primary_path} libs={patch_libs}")
    elif uri_rc not in (0, 2):
        die(f"make_uri_split_bc_entry failed rc={uri_rc}")
    else:
        primary_text = primary_path.read_text()
        # d2b needs an entry-point. If the primary lib already declares main
        # (e.g. State.build-only patches on main.dart), annotate that main —
        # do NOT append a second `void main() {}` (CFE duplicate declaration).
        if "@pragma('vm:entry-point')" not in primary_text:
            import re as _re

            m = _re.search(
                r"(?m)^(?:Future<void>|void|dynamic)\s+main\s*\(",
                primary_text,
            )
            if m:
                primary_path.write_text(
                    primary_text[: m.start()]
                    + "// flutterpatch d2b entry-point (generated)\n"
                    + "@pragma('vm:entry-point')\n"
                    + primary_text[m.start() :]
                )
            else:
                primary_path.write_text(
                    primary_text.rstrip()
                    + "\n\n// flutterpatch d2b entry-point (generated)\n"
                    + "@pragma('vm:entry-point')\n"
                    + "void main() {}\n"
                )
        print(f"d2b entry libs: {patch_libs} root={primary} path={primary_path}")

    dbc = stage_out / "hotfix.dbc"
    # No --packages: with import-dill, package: resolution remaps the file to
    # an already-indexed library URI and CFE null-checks. File path keeps a
    # distinct file:// library; Apply finds Banner.label via prefer_lib (bc_lib)
    # then AttachHotfixBytecode onto the AOT Function from manifest library.
    d2b_cmd = [
        str(tools["dartao"]),
        str(tools["d2b"]),
        "--platform",
        str(tools["platform"]),
        "--target",
        "vm",
        "--import-dill",
        str(no_aot),
        "--validate",
        str(di_d2b),
        "-o",
        str(dbc),
        str(primary_path),
    ]
    d2b_log = stage_out / "d2b.log"
    d2b_rc = run(d2b_cmd, log=d2b_log)
    if d2b_rc != 0 or not dbc.is_file():
        print(d2b_log.read_text(errors="replace")[-6000:], file=sys.stderr)
        die(f"dart2bytecode failed rc={d2b_rc}")
    if dbc.read_bytes()[:4] != b"\x33\x43\x42\x44":
        die("hotfix.dbc magic not 3CBD")

    # selector map — need engine dart package_config (kernel/vm). OHOS Flutter
    # SDK cache often lacks engine/src/...; fall back to DART_PACKAGE_CONFIG /
    # FlutterHOS checkout used by dump_selector_map.sh.
    sel_full = stage_out / "selector_map_full.json"
    if sel_full.exists():
        sel_full.unlink()
    pc = tools["package_config"]
    pc_fallbacks = [
        Path(os.environ["DART_PACKAGE_CONFIG"])
        if os.environ.get("DART_PACKAGE_CONFIG")
        else None,
        Path(
            "/Volumes/FlutterHOS/sdk/flutter_flutter/engine/src/flutter/"
            "third_party/dart/.dart_tool/package_config.json"
        ),
    ]
    if not pc.is_file():
        for cand in pc_fallbacks:
            if cand is not None and cand.is_file():
                pc = cand
                break
    aot_dill = baseline / "host_aot.dill"
    dump_script = SCRIPTS / "dump_selector_map.dart"
    if not dump_script.is_file():
        # Repo checkout may only ship a subset; use sibling flutterpatch scripts.
        alt = Path(__file__).resolve().parents[2] / "scripts" / "dump_selector_map.dart"
        if alt.is_file():
            dump_script = alt
    if pc.is_file() and aot_dill.is_file() and dump_script.is_file():
        env = os.environ.copy()
        env["DUMP_SELECTOR_SHA256"] = __import__("hashlib").sha256(
            aot_dill.read_bytes()
        ).hexdigest()
        # Prefer engine-tree dart when available (matches dump_selector_map.sh).
        dart_bin = tools["dart"]
        hos_dart = Path(
            "/Volumes/FlutterHOS/sdk/flutter_flutter/bin/cache/dart-sdk/bin/dart"
        )
        if hos_dart.is_file():
            dart_bin = hos_dart
        dump = [
            str(dart_bin),
            f"--packages={pc}",
            str(dump_script),
            str(aot_dill),
            str(sel_full),
            "--compact",
        ]
        dump_rc = subprocess.call(dump, env=env)
        if dump_rc != 0:
            print(f"WARN: dump_selector_map rc={dump_rc}", file=sys.stderr)
    if not sel_full.is_file() or sel_full.stat().st_size < 64:
        # FlutterHOS / engine dart pkgs may be unavailable (volume unmounted).
        # Instance-method patches prefer a real map, but empty selectors still
        # Prepare for named LookupFunction paths; do not block packaging.
        print(
            "WARN: selector_map dump failed/empty — packing with selectors=[] "
            f"(tried {pc}). Mount engine dart pkgs or set DART_PACKAGE_CONFIG "
            "for a full map.",
            file=sys.stderr,
        )
        sel_full.write_text(
            json.dumps(
                {
                    "note": "selector_map unavailable (no engine dart pkgs); "
                    "toplevel/named LookupFunction patches still work",
                    "selectors": [],
                }
            )
            + "\n"
        )

    zip_path = out / "hotfix.zip"
    run(
        [
            sys.executable,
            str(SCRIPTS / "pack_hotfix_zip.py"),
            "--dbc",
            str(dbc),
            "--linker-manifest",
            str(linker_out / "manifest.json"),
            "--selector-map",
            str(sel_full),
            "--app-filter",
            f"package:{package_name}/",
            "--out-zip",
            str(zip_path),
            "--out-dir",
            str(hotfix_pkg),
        ]
    )
    print(f"PASS patch → {zip_path}")


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--flutter-root", required=True)
    ap.add_argument("--project-root", required=True)
    ap.add_argument("--package-name", default=None)
    ap.add_argument(
        "mode",
        choices=("baseline", "patch"),
        help="baseline=capture release AOT; patch=build hotfix.zip",
    )
    args = ap.parse_args()
    if args.mode == "baseline":
        cmd_baseline(args)
    else:
        cmd_patch(args)
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
