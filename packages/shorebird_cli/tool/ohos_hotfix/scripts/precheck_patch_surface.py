#!/usr/bin/env python3
"""Patch-time precheck: IPA fold risk + unsupported surface (native/assets/perms).

Exit codes:
  0 — clean, or soft IPA warnings only
  2 — hard unsupported surface without --allow-* (native / assets / permissions)
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
import sys
import zipfile
from pathlib import Path

OPAQUE_MARKERS = (
    "DateTime.now",
    "microsecondsSinceEpoch",
    "millisecondsSinceEpoch",
    "Random(",
    "Platform.",
    "fromEnvironment",
    "hashCode",
    "identityHashCode",
)

# Pure constant / foldable return shapes (IPA can propagate into callers).
# Only flag string literals with NO interpolation (`$` / `${`).
_ARROW_LIT = re.compile(
    r"""=>\s*(?:r)?(['"])([^'$\\]*(?:\\.[^'$\\]*)*)\1\s*;""",
)
_RETURN_LIT = re.compile(
    r"""return\s+(?:r)?(['"])([^'$\\]*(?:\\.[^'$\\]*)*)\1\s*;""",
)
_CONST_TEXT = re.compile(
    r"""const\s+Text\s*\(\s*(['"])(?P<lit>.*?)\1""",
)

_METHOD_RE = re.compile(
    r"^(?P<indent>\s*)(?:static\s+)?"
    r"(?:"
    r"(?:(?P<get_ret>[\w<>,\s\?]+?)\s+)?get\s+(?P<get_name>\w+)\s*(?P<get_body>=>|\{)"
    r"|"
    r"(?:(?P<ret>[\w<>,\s\?]+?)\s+)?(?P<name>\w+)(?:\s*<[^;{}]+?>)?\s*\("
    r")",
    re.MULTILINE,
)
_CLASS_RE = re.compile(
    r"^class\s+(\w+)(?:\s+extends\s+\w+)?\s*\{",
    re.MULTILINE,
)

NATIVE_SUFFIXES = (
    ".so",
    ".abc",
    ".ets",
    ".cpp",
    ".cc",
    ".c",
    ".h",
    ".hpp",
)
ASSET_MARKERS = (
    "/flutter_assets/",
    "/resources/base/media/",
    "/resources/rawfile/",
)
IGNORE_BASENAMES = {
    "module.json",  # version bumps expected
    "pack.info",
    "pac.json",
    "rpcid.sc",
    "resources.index",
}


def _brace_end(text: str, open_idx: int) -> int:
    depth = 0
    j = open_idx
    while j < len(text):
        if text[j] == "{":
            depth += 1
        elif text[j] == "}":
            depth -= 1
            if depth == 0:
                return j + 1
        j += 1
    raise ValueError("unbalanced braces")


def _method_end(body: str, start: int, m: re.Match[str]) -> int:
    rest = body[start:]
    if m.groupdict().get("get_name"):
        if m.group("get_body") == "=>":
            return start + rest.find(";") + 1
        return start + _brace_end(rest, rest.find("{"))
    paren = rest.find("(")
    depth = 0
    i = paren
    while i < len(rest):
        if rest[i] == "(":
            depth += 1
        elif rest[i] == ")":
            depth -= 1
            if depth == 0:
                i += 1
                break
        i += 1
    after = rest[i:].lstrip()
    skipped = len(rest[i:]) - len(after)
    if after.startswith("=>"):
        return start + i + skipped + after.find(";") + 1
    return start + i + skipped + _brace_end(after, after.find("{"))


def _method_key(m: re.Match[str]) -> str:
    if m.groupdict().get("get_name"):
        return f"get:{m.group('get_name')}"
    return m.group("name")


def extract_methods(path: Path) -> dict[str, str]:
    text = path.read_text(encoding="utf-8", errors="replace")
    out: dict[str, str] = {}
    for cm in _CLASS_RE.finditer(text):
        cls = cm.group(1)
        try:
            end = _brace_end(text, cm.end() - 1)
        except ValueError:
            continue
        class_text = text[cm.start() : end]
        open_b = class_text.find("{")
        close_b = class_text.rfind("}")
        body = class_text[open_b + 1 : close_b]
        for m in _METHOD_RE.finditer(body):
            indent = m.group("indent") or ""
            spaces = len(indent.replace("\n", "").expandtabs(2))
            if spaces > 2:
                continue
            key = f"{cls}.{_method_key(m)}"
            try:
                mend = _method_end(body, m.start(), m)
            except ValueError:
                continue
            out[key] = body[m.start() : mend].strip()
    return out


def is_ipa_risk(body: str) -> bool:
    if any(m in body for m in OPAQUE_MARKERS):
        return False
    # Interpolation with non-literal parts still often folds when args are const;
    # flag pure string literal returns only (high-confidence IPA miss).
    if _ARROW_LIT.search(body) or _RETURN_LIT.search(body):
        return True
    # Block that only returns a non-interpolated string literal.
    stripped = re.sub(r"//.*?$", "", body, flags=re.MULTILINE)
    stripped = re.sub(r"/\*.*?\*/", "", stripped, flags=re.DOTALL)
    if re.search(
        r"""\{\s*return\s+(?:r)?(['"])([^'$\\]*(?:\\.[^'$\\]*)*)\1\s*;\s*\}""",
        stripped,
        re.DOTALL,
    ):
        return True
    return False


# Same surface as hash_dart_methods — avoid brittle full-tree parses of main.dart.
_IPA_SCAN_FILES = (
    "animal.dart",
    "api.dart",
    "promo.dart",
    "catalog.dart",
    "missed.dart",
    "state_box.dart",
    "hotfix_module.dart",
    "main.dart",  # const Text only; method extract is best-effort
    "gen_box.dart",
    "const_copy.dart",
    "lit_box.dart",
    "tfa_fold_box.dart",
    "wide_box.dart",
    "reserve_box.dart",
    "cid_slot.dart",
    "cid_gate.dart",
    "iface_gate.dart",
)


_REDIR_FACTORY = re.compile(
    r"factory\s+(\w+)\.(\w+)\s*\([^)]*\)\s*=\s*(\w+)(?:\.(\w+))?;",
    re.MULTILINE,
)


def scan_redirect_retarget(old_host: Path, new_host: Path) -> list[dict]:
    """G17.2: pure `=` retarget is supported (manifest redirect_retarget + Apply).

    Returns informational soft rows (not hard blocks) for visibility.
    """
    soft: list[dict] = []
    old_lib, new_lib = old_host / "lib", new_host / "lib"
    if not old_lib.is_dir() or not new_lib.is_dir():
        return soft
    for new_p in sorted(x for x in new_lib.rglob("*.dart") if not x.name.startswith("._")):
        rel = new_p.relative_to(new_host)
        old_p = old_host / rel
        if not old_p.is_file():
            continue
        old_t = old_p.read_text(encoding="utf-8", errors="replace")
        new_t = new_p.read_text(encoding="utf-8", errors="replace")
        old_m = {
            (m.group(1), m.group(2)): (m.group(3), m.group(4) or "")
            for m in _REDIR_FACTORY.finditer(old_t)
        }
        new_m = {
            (m.group(1), m.group(2)): (m.group(3), m.group(4) or "")
            for m in _REDIR_FACTORY.finditer(new_t)
        }
        for key, new_tgt in new_m.items():
            old_tgt = old_m.get(key)
            if old_tgt is None or old_tgt == new_tgt:
                continue
            soft.append(
                {
                    "kind": "redirect_retarget",
                    "id": f"{rel}:{key[0]}.{key[1]}",
                    "message": (
                        f"{rel} factory {key[0]}.{key[1]} retarget "
                        f"{old_tgt[0]}.{old_tgt[1] or ''} → {new_tgt[0]}.{new_tgt[1] or ''} "
                        "(G17.2: emit redirect_retarget plan; Apply rewires AOT call sites)"
                    ),
                }
            )
    return soft


def scan_ipa(old_host: Path, new_host: Path) -> list[dict]:
    warnings: list[dict] = []
    old_lib = old_host / "lib"
    new_lib = new_host / "lib"
    if not old_lib.is_dir() or not new_lib.is_dir():
        return warnings

    dart_names = [n for n in _IPA_SCAN_FILES if (new_lib / n).exists()]
    for name in dart_names:
        old_p = old_lib / name
        new_p = new_lib / name
        if not new_p.exists():
            continue
        old_methods = extract_methods(old_p) if old_p.exists() else {}
        new_methods = extract_methods(new_p)
        for key, new_body in new_methods.items():
            old_body = old_methods.get(key)
            if old_body == new_body:
                continue
            if not is_ipa_risk(new_body):
                continue
            warnings.append(
                {
                    "kind": "ipa_constant_return",
                    "id": f"{name}|{key}",
                    "message": (
                        f"{name} {key}: body looks like a pure string literal "
                        "return; TFA IPA may fold it into callers so Apply can "
                        "succeed while UI stays base. Use an opaque value "
                        "(e.g. DateTime.now()) in the return."
                    ),
                }
            )

        # const Text('...') edits never reach a Dart call site.
        if old_p.exists():
            old_texts = {m.group("lit") for m in _CONST_TEXT.finditer(old_p.read_text(encoding="utf-8", errors="replace"))}
            new_texts = {m.group("lit") for m in _CONST_TEXT.finditer(new_p.read_text(encoding="utf-8", errors="replace"))}
            added = new_texts - old_texts
            removed = old_texts - new_texts
            if added or removed:
                warnings.append(
                    {
                        "kind": "const_text_literal",
                        "id": name,
                        "message": (
                            f"{name}: const Text literals changed "
                            f"(added={sorted(added)[:3]}, removed={sorted(removed)[:3]}); "
                            "const widgets are not hotfix targets — ship a new package "
                            "or move the string behind a Dart call."
                        ),
                    }
                )
    return warnings


def _sha256(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _flatten_archive(path: Path) -> dict[str, str]:
    """Map flattened entry path → sha256 (nested hap/hsp expanded)."""
    out: dict[str, str] = {}

    def walk(blob: bytes, prefix: str = "") -> None:
        with zipfile.ZipFile(__import__("io").BytesIO(blob)) as z:
            for info in z.infolist():
                if info.is_dir():
                    continue
                name = info.filename.replace("\\", "/")
                key = name if not prefix else f"{prefix}!{name}"
                data = z.read(info)
                lower = name.lower()
                if lower.endswith(".hap") or lower.endswith(".hsp"):
                    walk(data, key)
                else:
                    base = Path(name).name
                    if base in IGNORE_BASENAMES:
                        continue
                    if "/META-INF/" in key:
                        continue
                    out[key] = _sha256(data)

    raw = path.read_bytes()
    lower = path.name.lower()
    if lower.endswith((".app", ".hap", ".hsp", ".zip")):
        walk(raw)
    else:
        out[path.name] = _sha256(raw)
    return out


def _classify(path: str) -> str | None:
    norm = path.replace("\\", "/").lower()
    base = Path(norm.split("!")[-1]).name
    if base in IGNORE_BASENAMES:
        return None
    if norm.endswith("libapp.so") or norm.endswith("hotfix.dbc") or norm.endswith("kernel_blob.bin"):
        return "dart"
    # Engine binary is intentionally swapped by demo packaging; still a product
    # boundary (new store package) unless --allow-engine.
    if base == "libflutter.so" or norm.endswith("/libflutter.so"):
        return "engine"
    if any(m in norm for m in ASSET_MARKERS):
        return "asset"
    if any(norm.endswith(suf) for suf in NATIVE_SUFFIXES):
        return "native"
    if norm.endswith("module.json5") or norm.endswith("config.json"):
        return "native"
    return None


def _permission_names(app: Path) -> set[str]:
    keys: set[str] = set()
    try:
        with zipfile.ZipFile(app) as z:
            for name in z.namelist():
                if not (name.endswith(".hap") or name.endswith(".hsp")):
                    continue
                data = z.read(name)
                with zipfile.ZipFile(__import__("io").BytesIO(data)) as hz:
                    if "module.json" not in hz.namelist():
                        continue
                    mod = json.loads(hz.read("module.json"))
                    perms = (mod.get("module") or {}).get("requestPermissions") or []
                    for p in perms:
                        if isinstance(p, dict) and p.get("name"):
                            keys.add(str(p["name"]))
                        elif isinstance(p, str):
                            keys.add(p)
    except OSError:
        pass
    return keys


def scan_archives(old_app: Path, new_app: Path) -> tuple[list[dict], list[dict]]:
    hard: list[dict] = []
    soft: list[dict] = []
    old_h = _flatten_archive(old_app)
    new_h = _flatten_archive(new_app)
    keys = set(old_h) | set(new_h)
    native_paths: list[str] = []
    engine_paths: list[str] = []
    asset_paths: list[str] = []
    for k in sorted(keys):
        if old_h.get(k) == new_h.get(k):
            continue
        kind = _classify(k)
        if kind == "native":
            native_paths.append(k)
        elif kind == "engine":
            engine_paths.append(k)
        elif kind == "asset":
            asset_paths.append(k)
    if native_paths:
        hard.append(
            {
                "kind": "native_changed",
                "paths": native_paths[:40],
                "message": (
                    f"native / ArkTS / plugin surface changed ({len(native_paths)} files); "
                    "hotfix cannot ship these — release a new store package "
                    "(or pass --allow-native)."
                ),
            }
        )
    if engine_paths:
        hard.append(
            {
                "kind": "engine_changed",
                "paths": engine_paths[:40],
                "message": (
                    f"libflutter / engine binary changed ({len(engine_paths)} files); "
                    "engine bumps are not patchable — release a new store package "
                    "(or pass --allow-engine for intentional demo/engine inject)."
                ),
            }
        )
    if asset_paths:
        hard.append(
            {
                "kind": "asset_changed",
                "paths": asset_paths[:40],
                "message": (
                    f"asset / resource surface changed ({len(asset_paths)} files); "
                    "not included in slim dbc patch — release a new package "
                    "(or pass --allow-assets)."
                ),
            }
        )

    old_p = _permission_names(old_app)
    new_p = _permission_names(new_app)
    added = sorted(new_p - old_p)
    removed = sorted(old_p - new_p)
    if added or removed:
        hard.append(
            {
                "kind": "permissions_changed",
                "added": added,
                "removed": removed,
                "message": (
                    "requestPermissions changed; permissions are not patchable. "
                    "Ship a new store package (or pass --allow-native)."
                ),
            }
        )
    return hard, soft


def scan_source_trees(old_host: Path, new_host: Path) -> list[dict]:
    """Flag non-Dart files that differ under host trees (when present)."""
    hard: list[dict] = []
    old_files = {p.relative_to(old_host): p for p in old_host.rglob("*") if p.is_file()} if old_host.exists() else {}
    new_files = {p.relative_to(new_host): p for p in new_host.rglob("*") if p.is_file()} if new_host.exists() else {}
    for rel in sorted(set(old_files) | set(new_files)):
        s = str(rel).replace("\\", "/")
        if s.endswith(".dart") or "/.dart_tool/" in f"/{s}/":
            continue
        if s in ("pubspec.yaml", "pubspec.lock", "analysis_options.yaml"):
            continue
        old_p = old_files.get(rel)
        new_p = new_files.get(rel)
        if old_p and new_p and _sha256(old_p.read_bytes()) == _sha256(new_p.read_bytes()):
            continue
        lower = s.lower()
        kind = None
        if any(lower.endswith(suf) for suf in NATIVE_SUFFIXES) or "/ohos/" in f"/{lower}/" or "/android/" in f"/{lower}/":
            kind = "native_source"
        elif lower.startswith("assets/") or "/assets/" in f"/{lower}/":
            kind = "asset_source"
        if kind:
            hard.append(
                {
                    "kind": kind,
                    "id": s,
                    "message": f"non-Dart change under host tree: {s} (not patchable)",
                }
            )
    return hard


def scan_tearoff_stubs(manifest: Path) -> list[dict]:
    """N07: synthetic [tear-off] stubs are out of the pure-Dart product surface.

    Tear-off *rebind* is supported by patching the parent that creates
    `fn = alpha` → `fn = beta` (S9.3). Solo Path-D of `[tear-off] …` rows is
    refused at pack time and hard-blocked here if they leak into the plan.
    """
    hard: list[dict] = []
    if not manifest.is_file():
        return hard
    try:
        man = json.loads(manifest.read_text(encoding="utf-8", errors="replace"))
    except json.JSONDecodeError:
        return hard
    for f in man.get("functions") or []:
        name = f.get("function") or ""
        if name.startswith("[tear-off]") or "[tear-off-extractor]" in name:
            hard.append(
                {
                    "kind": "tearoff_stub",
                    "id": f.get("id") or name,
                    "message": (
                        "synthetic [tear-off] stub is out of hotfix surface "
                        "(N07 §A); patch the parent that creates the tear-off "
                        "(S9.3 TearBox.run), not the stub row"
                    ),
                }
            )
    return hard


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--old-host", type=Path, help="base host package root")
    ap.add_argument("--new-host", type=Path, help="new host package root")
    ap.add_argument("--old-app", type=Path, help="release .app/.hap")
    ap.add_argument("--new-app", type=Path, help="newly built .app/.hap")
    ap.add_argument(
        "--hotfix-manifest",
        type=Path,
        help="hotfix Apply plan manifest.json (N07 tear-off stub hard gate)",
    )
    ap.add_argument("--allow-native", action="store_true")
    ap.add_argument("--allow-assets", action="store_true")
    ap.add_argument(
        "--allow-engine",
        action="store_true",
        help="allow libflutter.so diffs (demo inject / intentional engine swap)",
    )
    ap.add_argument(
        "--fail-on-ipa-risk",
        action="store_true",
        help="exit 2 when IPA constant-return risks are found",
    )
    ap.add_argument(
        "--ipa-rewrite-report",
        type=Path,
        help="S10.3 rewrite_ipa_const_text JSON — drop mitigated const_text IPA rows",
    )
    ap.add_argument("--out", type=Path, help="write JSON report")
    ap.add_argument(
        "--merge-out",
        type=Path,
        help="merge into existing JSON (keeps prior ipa_risks/hard_blocks)",
    )
    args = ap.parse_args()

    ipa: list[dict] = []
    hard: list[dict] = []
    rewritten_paths: set[str] = set()
    rewritten_methods: set[str] = set()
    if args.ipa_rewrite_report and args.ipa_rewrite_report.is_file():
        try:
            rr = json.loads(args.ipa_rewrite_report.read_text(encoding="utf-8", errors="replace"))
            for row in rr.get("rewrites") or []:
                p = row.get("path") or ""
                if p:
                    rewritten_paths.add(Path(p).name)
                if row.get("kind") == "pure_literal_opaque" and row.get("method"):
                    rewritten_methods.add(f"{Path(p).name}|{row['method']}")
        except json.JSONDecodeError:
            pass

    if args.old_host and args.new_host:
        ipa.extend(scan_ipa(args.old_host, args.new_host))
        hard.extend(scan_source_trees(args.old_host, args.new_host))
        # G17.2: pure `=` retarget is informational only (no longer hard).
        for row in scan_redirect_retarget(args.old_host, args.new_host):
            print(f"INFO redirect_retarget: {row.get('message')}")

    if rewritten_paths or rewritten_methods:
        kept: list[dict] = []
        for row in ipa:
            kind = row.get("kind") or ""
            rid = row.get("id") or ""
            if kind == "const_text_literal":
                if Path(rid).name in rewritten_paths or rid in rewritten_paths:
                    print(f"MITIGATED IPA (S10.3 rewrite): {row.get('message')}")
                    continue
            if kind == "ipa_constant_return" and "|" in rid:
                base = Path(rid.split("|", 1)[0]).name
                meth = rid.split("|", 1)[-1].split(".")[-1]
                if f"{base}|{meth}" in rewritten_methods:
                    print(f"MITIGATED IPA (S12 rewrite): {row.get('message')}")
                    continue
            kept.append(row)
        ipa = kept

    if args.old_app and args.new_app:
        if not args.old_app.exists() or not args.new_app.exists():
            print(
                f"WARN: archive precheck skipped "
                f"(old exists={args.old_app.exists()} new exists={args.new_app.exists()})",
                file=sys.stderr,
            )
        else:
            h, _ = scan_archives(args.old_app, args.new_app)
            hard.extend(h)

    if args.hotfix_manifest:
        hard.extend(scan_tearoff_stubs(args.hotfix_manifest))

    # Allow-flags filter hard blocks.
    filtered: list[dict] = []
    for row in hard:
        k = row.get("kind") or ""
        if k in ("native_changed", "native_source", "permissions_changed") and args.allow_native:
            print(f"ALLOW native: {row.get('message')}")
            continue
        if k == "engine_changed" and (args.allow_engine or args.allow_native):
            print(f"ALLOW engine: {row.get('message')}")
            continue
        if k in ("asset_changed", "asset_source") and args.allow_assets:
            print(f"ALLOW assets: {row.get('message')}")
            continue
        # tearoff_stub has no --allow-*; always hard (N07 §A).
        filtered.append(row)
    hard = filtered

    print("=== patch surface precheck ===")
    print(f"IPA risks: {len(ipa)}; hard blocks: {len(hard)}")
    for w in ipa:
        print(f"WARN IPA: {w['message']}")
    for w in hard:
        print(f"BLOCK: {w['message']}")
    if not ipa and not hard:
        print("OK: no IPA / unsupported-surface findings")

    report = {
        "ipa_risks": ipa,
        "hard_blocks": hard,
        "boundary": [
            "const Text / const literals (no Dart call site)",
            "pure string-literal returns (IPA may fold into callers)",
            "native ArkTS/C++/plugin / libflutter.so",
            "assets / resources / permissions / engine version",
            "synthetic [tear-off] stubs (N07 §A; patch parent — S9.3)",
        ],
    }

    def _write(path: Path, payload: dict) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(json.dumps(payload, indent=2) + "\n", encoding="utf-8")
        print(f"wrote {path}")

    if args.merge_out and args.merge_out.exists():
        try:
            prev = json.loads(args.merge_out.read_text(encoding="utf-8", errors="replace"))
        except json.JSONDecodeError:
            prev = {}
        merged = {
            "ipa_risks": list(prev.get("ipa_risks") or []) + ipa,
            "hard_blocks": list(prev.get("hard_blocks") or []) + hard,
            "boundary": report["boundary"],
        }
        # de-dupe by message
        for key in ("ipa_risks", "hard_blocks"):
            seen: set[str] = set()
            uniq = []
            for row in merged[key]:
                msg = str((row or {}).get("message") or row)
                if msg in seen:
                    continue
                seen.add(msg)
                uniq.append(row)
            merged[key] = uniq
        report = merged
        _write(args.merge_out, report)

    if args.out:
        _write(args.out, report)

    if hard:
        return 2
    if ipa and args.fail_on_ipa_risk:
        return 2
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
