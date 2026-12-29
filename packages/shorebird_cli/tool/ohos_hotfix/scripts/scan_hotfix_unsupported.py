#!/usr/bin/env python3
"""Scan a Flutter/Dart project (+ deps) for HarmonyOS hotfix risk / unsupported shapes.

Reports file path + line for each hit. Heuristic (regex), not a full Dart parser.

Exit: 0 by default (report only). With --fail-on STATUS[,STATUS...] exit 1
when any matching finding exists (e.g. ENGINE_LIMIT,OUT_OF_SCOPE).
"""

from __future__ import annotations

import argparse
import html
import json
import re
import sys
from collections import Counter
from dataclasses import asdict, dataclass
from datetime import datetime
from pathlib import Path

# Status emoji aligned with hotfix-syntax-gate gap scan.
STATUS = {
    "IPA_RISK": "🟡",
    "ENGINE_LIMIT": "❌",
    "UNVERIFIED": "⚪",
    "OUT_OF_SCOPE": "⬛",
}

DIFFICULTY = {
    "IPA_RISK": "🟢",
    "ENGINE_LIMIT": "🔴",
    "UNVERIFIED": "🟢",
    "OUT_OF_SCOPE": "—",
}

SKIP_DIR_NAMES = {
    ".git",
    ".dart_tool",
    "build",
    ".idea",
    ".vscode",
    "ephemeral",
    "ios",
    "android",
    "macos",
    "windows",
    "linux",
    "web",
    # HarmonyOS host shell / SDK vendor trees (not Dart patch surface).
    "ohos",
    "oh_modules",
    ".ohpm",
}

# Flutter / Dart SDK package roots we skip by default (huge + not business patch surface).
SKIP_PKG_PREFIXES = (
    "package:flutter/",
    "package:flutter_test/",
    "package:flutter_localizations/",
    "package:sky_engine/",
    "package:dart_internal/",
)

_ARROW_LIT = re.compile(
    r"""=>\s*(?:r)?(['"])([^'$\\]*(?:\\.[^'$\\]*)*)\1\s*;""",
)
_RETURN_LIT = re.compile(
    r"""return\s+(?:r)?(['"])([^'$\\]*(?:\\.[^'$\\]*)*)\1\s*;""",
)
_CONST_TEXT = re.compile(
    r"""const\s+Text\s*\(\s*(['"])(?P<lit>.*?)\1""",
)
_SETTER = re.compile(r"^\s*(?:static\s+)?set\s+(\w+)\s*\(", re.MULTILINE)
_OPERATOR = re.compile(r"^\s*(?:static\s+)?\w[\w<>,\s\?]*\s+operator\s+", re.MULTILINE)
_FACTORY = re.compile(r"^\s*factory\s+", re.MULTILINE)
_EXTENSION = re.compile(r"^\s*extension\s+(\w+)", re.MULTILINE)
_MIXIN = re.compile(r"^\s*mixin\s+(\w+)", re.MULTILINE)
_GENERIC_CLASS = re.compile(r"^\s*class\s+(\w+)\s*<", re.MULTILINE)
_TOP_LEVEL_FN = re.compile(
    r"^(?:(?:Future(?:Or)?(?:<[^>]+>)?|void|int|double|bool|String|num|dynamic|Object|\w+(?:<[^>]+>)?)\s+)+(\w+)\s*\(",
    re.MULTILINE,
)
# Method-ish: name( … ) with optional type params; count commas in first paren group roughly.
_METHOD_SIG = re.compile(
    r"^\s*(?:static\s+|@override\s+|Future(?:Or)?(?:<[^>]+>)?\s+|void\s+|[\w.]+\s+)*"
    r"(?:get\s+(?P<getter>\w+)|(?P<name>\w+)(?:\s*<[^>(]+>)?\s*\((?P<params>[^)]*)\))",
    re.MULTILINE,
)
_NATIVE_SUFFIXES = {".ets", ".cpp", ".cc", ".c", ".h", ".hpp", ".so", ".abc"}


@dataclass
class Finding:
    status: str
    emoji: str
    difficulty: str
    kind: str
    path: str
    abs_path: str
    line: int
    snippet: str
    package: str
    note: str


def _line_of(text: str, idx: int) -> int:
    return text.count("\n", 0, idx) + 1


def _snippet(text: str, idx: int, width: int = 100) -> str:
    line_start = text.rfind("\n", 0, idx) + 1
    line_end = text.find("\n", idx)
    if line_end < 0:
        line_end = len(text)
    s = text[line_start:line_end].strip()
    return s if len(s) <= width else s[: width - 1] + "…"


def _param_slots(params: str, has_type_args: bool) -> int:
    """Rough stack slot estimate: named/optional still count; +1 if generic method."""
    p = params.strip()
    if not p:
        slots = 0
    else:
        # Split on commas not inside <> or defaults — best-effort.
        parts: list[str] = []
        depth = 0
        cur: list[str] = []
        for ch in p:
            if ch in "<([":
                depth += 1
            elif ch in ">)]":
                depth = max(0, depth - 1)
            if ch == "," and depth == 0:
                parts.append("".join(cur).strip())
                cur = []
                continue
            cur.append(ch)
        if cur:
            parts.append("".join(cur).strip())
        slots = len([x for x in parts if x and not x.startswith("//")])
    if has_type_args:
        slots += 1
    return slots


def _in_class_or_extension(text: str, idx: int) -> bool:
    """True if offset looks nested under class/mixin/extension/enum (brace depth heuristic)."""
    # Count unmatched { before idx after last library-level declaration start.
    head = text[:idx]
    # Crude: if we're after `class X {` with depth>0
    depth = 0
    i = 0
    while i < len(head):
        c = head[i]
        if c == "{":
            depth += 1
        elif c == "}":
            depth = max(0, depth - 1)
        i += 1
    return depth > 0


def scan_dart(path: Path, package: str, rel_root: Path) -> list[Finding]:
    try:
        text = path.read_text(encoding="utf-8", errors="ignore")
    except OSError:
        return []
    findings: list[Finding] = []
    abs_p = str(path.resolve())
    try:
        rel = str(path.resolve().relative_to(rel_root.resolve()))
    except ValueError:
        rel = abs_p

    def add(status: str, kind: str, idx: int, note: str) -> None:
        findings.append(
            Finding(
                status=status,
                emoji=STATUS[status],
                difficulty=DIFFICULTY[status],
                kind=kind,
                path=rel,
                abs_path=abs_p,
                line=_line_of(text, idx),
                snippet=_snippet(text, idx),
                package=package,
                note=note,
            )
        )

    # S10.3 / S12 ADAPTED — pure_literal_arrow / pure_literal_return / const_text
    # are handled by annotate_ipa_never_inline + rewrite_ipa_pure_literal +
    # rewrite_ipa_const_text (before new AOT). Demo: hotfix-lit-arrow / -ret /
    # hotfix-const-v1；N01 真 const Text → hotfix-const-literal（rewrite + Path-D）。
    # Do not report as IPA_RISK gaps.
    _ = (_ARROW_LIT, _RETURN_LIT, _CONST_TEXT)

    # S8.1–S9.4 ADAPTED — do not report as gaps:
    # setter / operator / extension / mixin / factory / generative ctor /
    # bare default ctor / closure / redirecting factory / tear-off parent /
    # async / top-level / wide slots.
    # Pure `=` retarget is G17.2 ADAPTED (redirect_retarget plan + Apply).
    # Remaining ENGINE_LIMIT shapes are not reliably detectable by single-file
    # static scan.
    # generic_class: S10.2 ADAPTED (MUST_HOTFIX hotfix-genbox-v1) — no longer a gap.
    # Keep regex helpers referenced for future ENGINE_LIMIT heuristics if needed:
    _ = (_SETTER, _OPERATOR, _EXTENSION, _MIXIN, _GENERIC_CLASS)

    for m in _METHOD_SIG.finditer(text):
        if m.group("getter"):
            continue
        name = m.group("name")
        if not name or name in {"if", "for", "while", "switch", "catch"}:
            continue
        params = m.group("params") or ""
        # Detect type-args on method: name<T>(
        has_ta = bool(re.search(rf"{re.escape(name)}\s*<", m.group(0)))
        slots = _param_slots(params, has_ta)
        # Instance methods: +1 receiver in trampoline accounting? Demo uses NumParameters;
        # document says stack_slots = NumParameters + (IsGeneric?1:0). Don't add receiver here.
        # S9.4b: no hard stack_slots ceiling (AOT args on Dart stack).
        # Extreme arity is rare; leave as soft note only if absurdly large.
        # S9.4c / G18.1 / G18.2 / N05: join128/255/256/257 Demo + MUST — ≤258 ADAPTED.
        # Soft note only beyond N05 SLA (params >258 → product extreme).
        if slots > 258:
            add(
                "UNVERIFIED",
                "stack_slots_extreme",
                m.start(),
                f"约 stack_slots={slots} 超 Demo SLA(258)；理论可热更但未单独验收",
            )

    return findings


def scan_native(path: Path, package: str, rel_root: Path) -> list[Finding]:
    abs_p = str(path.resolve())
    try:
        rel = str(path.resolve().relative_to(rel_root.resolve()))
    except ValueError:
        rel = abs_p
    return [
        Finding(
            status="OUT_OF_SCOPE",
            emoji=STATUS["OUT_OF_SCOPE"],
            difficulty=DIFFICULTY["OUT_OF_SCOPE"],
            kind="native_or_arkts",
            path=rel,
            abs_path=abs_p,
            line=1,
            snippet=path.name,
            package=package,
            note="非纯 Dart（ArkTS/C++/so）；需发新包",
        )
    ]


def load_package_config(root: Path) -> list[tuple[str, Path]]:
    """Return (package_name, package_uri_root) from .dart_tool/package_config.json."""
    cfg = root / ".dart_tool" / "package_config.json"
    if not cfg.is_file():
        return []
    data = json.loads(cfg.read_text(encoding="utf-8", errors="replace"))
    out: list[tuple[str, Path]] = []
    for pkg in data.get("packages") or []:
        name = pkg.get("name") or ""
        root_uri = pkg.get("rootUri") or ""
        if not name or not root_uri:
            continue
        if root_uri.startswith("file://"):
            base = Path(root_uri[7:])
        else:
            base = (cfg.parent / root_uri).resolve()
        out.append((name, base))
    return out


def iter_scan_roots(
    root: Path,
    *,
    include_deps: bool,
    include_flutter_sdk: bool,
) -> list[tuple[str, Path]]:
    roots: list[tuple[str, Path]] = [("app", root)]
    if not include_deps:
        return roots
    for name, base in load_package_config(root):
        if name in {"flutter", "flutter_test", "flutter_localizations", "sky_engine"}:
            if not include_flutter_sdk:
                continue
        # Skip self
        try:
            if base.resolve() == root.resolve():
                continue
        except OSError:
            pass
        # Prefer package lib/
        lib = base / "lib"
        roots.append((name, lib if lib.is_dir() else base))
    return roots


def walk_files(base: Path) -> list[Path]:
    if not base.exists():
        return []
    files: list[Path] = []
    if base.is_file():
        return [base]
    for p in base.rglob("*"):
        if not p.is_file():
            continue
        if any(part in SKIP_DIR_NAMES for part in p.parts):
            continue
        suf = p.suffix.lower()
        if suf == ".dart" or suf in _NATIVE_SUFFIXES:
            files.append(p)
    return files


def format_summary(findings: list[Finding], root: Path) -> str:
    counts = Counter(f.status for f in findings)
    lines = [
        "==> 鸿蒙热更支持面扫描",
        f"    工程: {root}",
        f"    命中: {len(findings)}",
        (
            "    分类: "
            f"❌ ENGINE_LIMIT={counts.get('ENGINE_LIMIT', 0)}  "
            f"⬛ OUT_OF_SCOPE={counts.get('OUT_OF_SCOPE', 0)}  "
            f"🟡 IPA_RISK={counts.get('IPA_RISK', 0)}  "
            f"⚪ UNVERIFIED={counts.get('UNVERIFIED', 0)}"
        ),
    ]
    hard = [f for f in findings if f.status in {"ENGINE_LIMIT", "OUT_OF_SCOPE"}]
    if hard:
        lines.append("    需关注（硬顶/标尺外，前 20 条）:")
        for f in hard[:20]:
            lines.append(
                f"      {f.emoji} {f.path}:{f.line}  [{f.kind}]  {f.snippet[:80]}"
            )
        if len(hard) > 20:
            lines.append(f"      … 另有 {len(hard) - 20} 条，见报告文件")
    elif findings:
        lines.append("    无硬顶/标尺外；仍有 IPA/未证明风险，见报告文件")
    else:
        lines.append("    未发现启发式命中（不代表 §C 零感已清零）")
    return "\n".join(lines)


def format_markdown(findings: list[Finding], root: Path) -> str:
    counts = Counter(f.status for f in findings)
    lines = [
        "## 热更不支持/风险代码扫描",
        "",
        f"- 工程: `{root}`",
        f"- 命中: **{len(findings)}**",
        (
            f"- 分类: ❌ ENGINE_LIMIT={counts.get('ENGINE_LIMIT', 0)} · "
            f"⬛ OUT_OF_SCOPE={counts.get('OUT_OF_SCOPE', 0)} · "
            f"🟡 IPA_RISK={counts.get('IPA_RISK', 0)} · "
            f"⚪ UNVERIFIED={counts.get('UNVERIFIED', 0)}"
        ),
        "",
        "图例: 🟡 IPA风险 · ❌ 引擎硬顶 · ⚪ 未证明 · ⬛ 标尺外",
        "",
        "| 适配 | 难度 | 类型 | 包 | 文件 | 行 | 片段 | 说明 |",
        "|:----:|:----:|------|----|------|----|------|------|",
    ]
    for f in findings:
        snip = f.snippet.replace("|", "\\|")
        note = f.note.replace("|", "\\|")
        lines.append(
            f"| {f.emoji} | {f.difficulty} | `{f.kind}` | `{f.package}` | `{f.path}` | {f.line} | `{snip}` | {note} |"
        )
    if not findings:
        lines.append("| — | — | — | — | — | — | — | 未发现启发式命中 |")
    lines.append("")
    return "\n".join(lines)


_STATUS_LABEL = {
    "ENGINE_LIMIT": "引擎硬顶",
    "OUT_OF_SCOPE": "标尺外",
    "IPA_RISK": "IPA 风险",
    "UNVERIFIED": "未证明",
}

_STATUS_CSS = {
    "ENGINE_LIMIT": "engine",
    "OUT_OF_SCOPE": "oos",
    "IPA_RISK": "ipa",
    "UNVERIFIED": "unverified",
}


def _editor_href(abs_path: str, line: int) -> str:
    """Cursor/VS Code deep link. file:// alone cannot jump to a line in browsers."""
    # vscode:// works in Cursor too on most setups.
    return f"vscode://file{abs_path}:{line}"


def _kind_label(kind: str) -> str:
    return {
        "pure_literal_arrow": "纯字面量箭头返回",
        "pure_literal_return": "纯字面量 return",
        "const_text": "const Text",
        "stack_slots_extreme": "参数槽极大（>258，理论可热更）",
        "stack_slots_gt_32": "参数槽 > 32（已废弃，S9.4b 无硬顶）",
        "stack_slots_gt_8": "参数槽 > 8（已废弃）",
        "setter": "setter",
        "operator": "operator",
        "factory": "factory",
        "extension": "extension",
        "mixin": "mixin",
        "generic_class": "泛型类",
        "top_level_function": "顶层函数",
        "native_or_arkts": "Native / ArkTS",
    }.get(kind, kind)


def format_html(findings: list[Finding], root: Path) -> str:
    """JSON + client pagination — avoid embedding tens of thousands of DOM nodes."""
    counts = Counter(f.status for f in findings)
    generated = datetime.now().strftime("%Y-%m-%d %H:%M:%S")
    root_esc = html.escape(str(root))

    by_file: dict[str, list[Finding]] = {}
    for f in findings:
        by_file.setdefault(f.abs_path or f.path, []).append(f)

    # Compact rows: [status, kind, line, snippet, note]
    files_payload: list[dict] = []
    for abs_path, items in by_file.items():
        items = sorted(items, key=lambda x: (x.line, x.kind))
        files_payload.append(
            {
                "pkg": items[0].package,
                "path": items[0].path,
                "abs": abs_path,
                "hits": [[x.status, x.kind, x.line, x.snippet, x.note] for x in items],
            }
        )

    kind_labels = {
        k: _kind_label(k)
        for k in sorted({f.kind for f in findings})
    }
    payload = {
        "root": str(root),
        "generated": generated,
        "total": len(findings),
        "counts": dict(counts),
        "kindLabels": kind_labels,
        "statusLabel": dict(_STATUS_LABEL),
        "statusCss": dict(_STATUS_CSS),
        "statusEmoji": dict(STATUS),
        "statusDiff": dict(DIFFICULTY),
        "pageSize": 30,
        "defaultFilter": "ENGINE_LIMIT",
        "files": files_payload,
    }
    # </script> in data would break the page; keep JSON in a text/json script block.
    data_json = json.dumps(payload, ensure_ascii=False, separators=(",", ":"))
    data_json = data_json.replace("<", "\\u003c").replace(">", "\\u003e")

    cards = []
    for key, label in (
        ("ENGINE_LIMIT", "❌ 引擎硬顶"),
        ("IPA_RISK", "🟡 IPA 风险"),
        ("UNVERIFIED", "⚪ 未证明"),
        ("OUT_OF_SCOPE", "⬛ 标尺外"),
    ):
        n = counts.get(key, 0)
        cards.append(
            f'<button type="button" class="stat {_STATUS_CSS[key]}" data-filter="{key}">'
            f'<span class="stat-n">{n}</span><span class="stat-l">{label}</span></button>'
        )

    return f"""<!DOCTYPE html>
<html lang="zh-CN">
<head>
<meta charset="utf-8"/>
<meta name="viewport" content="width=device-width, initial-scale=1"/>
<title>热更不支持/风险代码扫描</title>
<style>
  :root {{
    --bg: #eef2f0; --ink: #14201c; --muted: #5b6b64; --panel: #ffffff; --line: #d5e0da;
    --accent: #0f766e; --accent-soft: #ccfbf1; --code-bg: #0f172a; --code-fg: #e2e8f0;
    --engine: #b91c1c; --engine-bg: #fee2e2; --ipa: #b45309; --ipa-bg: #ffedd5;
    --unv: #57534e; --unv-bg: #f5f5f4; --oos: #1d4ed8; --oos-bg: #dbeafe;
  }}
  * {{ box-sizing: border-box; }}
  body {{
    margin: 0; color: var(--ink);
    font: 15px/1.5 "Source Sans 3", "PingFang SC", "Noto Sans SC", sans-serif;
    background: linear-gradient(180deg, #d9f3ec 0%, transparent 220px), var(--bg);
  }}
  .wrap {{ max-width: 980px; margin: 0 auto; padding: 28px 18px 72px; }}
  h1 {{ margin: 0 0 8px; font-size: 1.7rem; letter-spacing: -0.03em; }}
  .meta {{ color: var(--muted); margin-bottom: 18px; font-size: 13px; }}
  .meta code {{
    font: 12px/1.3 ui-monospace, SFMono-Regular, Menlo, monospace;
    background: #fff; border: 1px solid var(--line); border-radius: 6px; padding: 1px 6px;
  }}
  .stats {{ display: grid; grid-template-columns: repeat(4, 1fr); gap: 10px; margin-bottom: 14px; }}
  @media (max-width: 720px) {{ .stats {{ grid-template-columns: 1fr 1fr; }} }}
  .stat {{
    border: 1px solid var(--line); background: var(--panel); border-radius: 14px;
    padding: 14px; text-align: left; cursor: pointer; outline: 2px solid transparent;
  }}
  .stat:hover {{ transform: translateY(-1px); box-shadow: 0 10px 24px #0f766e14; }}
  .stat.active {{ outline-color: var(--accent); background: var(--accent-soft); }}
  .stat-n {{ display:block; font-size: 1.75rem; font-weight: 800; }}
  .stat-l {{ color: var(--muted); font-size: 12px; }}
  .stat.engine .stat-n {{ color: var(--engine); }}
  .stat.ipa .stat-n {{ color: var(--ipa); }}
  .stat.unverified .stat-n {{ color: var(--unv); }}
  .stat.oos .stat-n {{ color: var(--oos); }}
  .toolbar {{ display:flex; gap:10px; flex-wrap:wrap; margin-bottom: 12px; align-items:center; }}
  .toolbar input {{
    flex:1; min-width: 220px; border:1px solid var(--line); border-radius: 12px;
    padding: 12px 14px; font: inherit; background:#fff;
  }}
  .toolbar select {{
    border:1px solid var(--line); border-radius: 10px; padding: 10px 12px; font: inherit; background:#fff;
  }}
  .toolbar .reset, .btn, .pager button {{
    border:1px solid var(--line); background:#fff; border-radius: 10px;
    padding: 10px 12px; font: inherit; cursor:pointer; color: var(--ink);
    text-decoration:none; display:inline-flex; align-items:center; gap:6px;
  }}
  .btn.primary, .pager button.primary {{
    background: var(--accent); color:#fff; border-color: var(--accent); font-weight: 650;
  }}
  .btn.primary:hover {{ filter: brightness(1.05); }}
  .btn.copy.copied {{ background: var(--accent-soft); border-color: var(--accent); }}
  .pager button:disabled {{ opacity: .45; cursor: not-allowed; }}
  .hint {{
    background: #fff; border: 1px dashed var(--line); border-radius: 12px;
    padding: 10px 12px; color: var(--muted); font-size: 12px; margin-bottom: 14px;
  }}
  .pager {{
    display:flex; flex-wrap:wrap; gap:10px; align-items:center; justify-content:space-between;
    margin: 8px 0 14px; color: var(--muted); font-size: 13px;
  }}
  .pager .btns {{ display:flex; gap:8px; flex-wrap:wrap; }}
  .file {{
    background: var(--panel); border: 1px solid var(--line); border-radius: 16px;
    margin-bottom: 14px; overflow: hidden; box-shadow: 0 8px 24px #14201c08;
  }}
  .file-bar {{
    display:flex; justify-content:space-between; gap:12px; align-items:center;
    padding: 14px 16px; background: #f7fbf9; border-bottom: 1px solid var(--line);
  }}
  .file-meta {{ display:flex; flex-wrap:wrap; gap:8px; align-items:center; min-width:0; }}
  .pkg {{
    font-size: 11px; font-weight: 700; color: var(--accent);
    background: var(--accent-soft); border-radius: 999px; padding: 2px 8px;
  }}
  .file-link {{
    font: 600 14px/1.3 ui-monospace, SFMono-Regular, Menlo, monospace;
    color: var(--ink); text-decoration: none; word-break: break-all;
  }}
  .file-link:hover {{ color: var(--accent); text-decoration: underline; }}
  .file-count {{ color: var(--muted); font-size: 12px; }}
  .issues {{ padding: 12px; display: grid; gap: 10px; }}
  .issue {{
    border: 1px solid var(--line); border-radius: 14px; padding: 12px 12px 10px;
    background: #fff; border-left: 4px solid #a8a29e;
  }}
  .issue.engine {{ border-left-color: var(--engine); background: linear-gradient(90deg, #fef2f2, #fff 42%); }}
  .issue.ipa {{ border-left-color: var(--ipa); background: linear-gradient(90deg, #fff7ed, #fff 42%); }}
  .issue.unverified {{ border-left-color: #a8a29e; }}
  .issue.oos {{ border-left-color: var(--oos); background: linear-gradient(90deg, #eff6ff, #fff 42%); }}
  .issue-head {{ display:flex; flex-wrap:wrap; gap:8px; align-items:center; margin-bottom: 6px; }}
  .emoji {{ font-size: 1.15rem; }}
  .kind {{ font-weight: 750; }}
  .diff {{ margin-left: auto; color: var(--muted); font-size: 12px; }}
  .pill {{ font-size: 11px; font-weight: 700; border-radius: 999px; padding: 2px 8px; }}
  .pill.engine {{ background: var(--engine-bg); color: var(--engine); }}
  .pill.ipa {{ background: var(--ipa-bg); color: var(--ipa); }}
  .pill.unverified {{ background: var(--unv-bg); color: var(--unv); }}
  .pill.oos {{ background: var(--oos-bg); color: var(--oos); }}
  .why {{ margin: 0 0 10px; color: #33403b; }}
  .code {{
    margin: 0 0 10px; padding: 12px 12px 12px 0; overflow:auto;
    background: var(--code-bg); color: var(--code-fg); border-radius: 12px;
    font: 13px/1.45 ui-monospace, SFMono-Regular, Menlo, monospace;
    display:flex; gap: 10px; align-items: flex-start;
  }}
  .code .ln {{
    flex: 0 0 auto; min-width: 42px; text-align:right; padding: 0 10px;
    color: #94a3b8; border-right: 1px solid #1e293b; user-select:none;
  }}
  .code code {{ white-space: pre; padding-right: 12px; }}
  .kw {{ color: #c084fc; }} .ty {{ color: #7dd3fc; }} .str {{ color: #86efac; }} .num {{ color: #fcd34d; }}
  .actions {{ display:flex; flex-wrap:wrap; gap:8px; }}
  .foot {{ margin-top: 16px; color: var(--muted); font-size: 12px; }}
  .count-live {{ font-weight: 800; color: var(--ink); }}
  .toast {{
    position: fixed; right: 16px; bottom: 16px; background: #0f172a; color:#fff;
    padding: 10px 14px; border-radius: 10px; opacity:0; pointer-events:none; transition: .2s ease; z-index: 20;
  }}
  .toast.show {{ opacity: 1; }}
  .empty {{ color: var(--muted); padding: 24px; text-align:center; }}
</style>
</head>
<body>
  <div class="wrap">
    <h1>热更不支持 / 风险代码扫描</h1>
    <div class="meta">
      工程 <code>{root_esc}</code><br/>
      标尺：任意纯 Dart 应可热更（Shorebird）· pin：3.41.9+ohos Path D<br/>
      生成于 {html.escape(generated)} · 合计 <span class="count-live" id="total">{len(findings)}</span> ·
      匹配问题 <span class="count-live" id="visible">0</span> ·
      匹配文件 <span class="count-live" id="files-visible">0</span>
    </div>
    <div class="stats">{"".join(cards)}</div>
    <div class="toolbar">
      <input id="q" type="search" placeholder="搜索文件 / 说明 / 类型…" />
      <label>每页
        <select id="pageSize">
          <option value="15">15 文件</option>
          <option value="30" selected>30 文件</option>
          <option value="50">50 文件</option>
        </select>
      </label>
      <button type="button" class="reset" id="reset">显示全部类型</button>
    </div>
    <div class="hint">
      默认只显示 ❌ 引擎硬顶，并分页渲染（数据在 JSON，不一次性塞满 DOM）。
      「在 Cursor 打开」使用 <code>vscode://file/绝对路径:行号</code>；也可「复制 path:line」后 Cmd+P。
    </div>
    <div class="pager" id="pagerTop">
      <span id="pageInfo">—</span>
      <div class="btns">
        <button type="button" id="prevTop">上一页</button>
        <button type="button" id="nextTop">下一页</button>
      </div>
    </div>
    <div id="list"></div>
    <div class="pager" id="pagerBottom">
      <span id="pageInfoBottom">—</span>
      <div class="btns">
        <button type="button" id="prevBottom">上一页</button>
        <button type="button" id="nextBottom">下一页</button>
      </div>
    </div>
    <p class="foot">
      ❌ 引擎硬顶 · 🟡 IPA 写法风险 · ⚪ 本 pin 未验收（Shorebird 产品面通常仍支持）· ⬛ 非纯 Dart 需发新包。
    </p>
  </div>
  <div class="toast" id="toast">已复制</div>
<script type="application/json" id="scan-data">{data_json}</script>
<script>
(() => {{
  const DATA = JSON.parse(document.getElementById("scan-data").textContent);
  const list = document.getElementById("list");
  const q = document.getElementById("q");
  const visibleEl = document.getElementById("visible");
  const filesVisibleEl = document.getElementById("files-visible");
  const cards = [...document.querySelectorAll(".stat")];
  const toast = document.getElementById("toast");
  const pageSizeEl = document.getElementById("pageSize");
  let statusFilter = DATA.defaultFilter || "ENGINE_LIMIT";
  let page = 0;
  let pageSize = Number(pageSizeEl.value) || DATA.pageSize || 30;
  let matched = [];

  const css = DATA.statusCss || {{}};
  const label = DATA.statusLabel || {{}};
  const emoji = DATA.statusEmoji || {{}};
  const diff = DATA.statusDiff || {{}};
  const kindLabels = DATA.kindLabels || {{}};

  function esc(s) {{
    return String(s ?? "").replace(/[&<>"']/g, c => (
      {{"&":"&amp;","<":"&lt;",">":"&gt;",'"':"&quot;","'":"&#39;"}}[c]
    ));
  }}
  function highlight(snippet) {{
    let s = esc(snippet);
    s = s.replace(/\\b(const|static|final|var|return|async|await|factory|get|set|class|mixin|extension|typedef|void|true|false|null)\\b/g, '<span class="kw">$1</span>');
    s = s.replace(/\\b(String|int|double|bool|num|dynamic|Object|Future|List|Map|Widget|Text)\\b/g, '<span class="ty">$1</span>');
    s = s.replace(/('(?:\\\\.|[^'\\\\])*'|"(?:\\\\.|[^"\\\\])*")/g, '<span class="str">$1</span>');
    s = s.replace(/\\b(\\d+)\\b/g, '<span class="num">$1</span>');
    return s;
  }}
  function editorHref(abs, line) {{
    return "vscode://file/" + encodeURI(abs).replace(/#/g, "%23") + ":" + line;
  }}

  function recompute() {{
    const needle = (q.value || "").trim().toLowerCase();
    matched = [];
    let issueN = 0;
    for (const file of DATA.files) {{
      const hits = [];
      for (const h of file.hits) {{
        const [st, kind, line, snip, note] = h;
        if (statusFilter && st !== statusFilter) continue;
        if (needle) {{
          const blob = (file.pkg + " " + file.path + " " + kind + " " + (kindLabels[kind]||"") + " " + snip + " " + note).toLowerCase();
          if (!blob.includes(needle)) continue;
        }}
        hits.push(h);
      }}
      if (hits.length) {{
        matched.push({{ file, hits }});
        issueN += hits.length;
      }}
    }}
    visibleEl.textContent = String(issueN);
    filesVisibleEl.textContent = String(matched.length);
    const maxPage = Math.max(0, Math.ceil(matched.length / pageSize) - 1);
    if (page > maxPage) page = maxPage;
    render();
  }}

  function render() {{
    const totalPages = Math.max(1, Math.ceil(matched.length / pageSize) || 1);
    const start = page * pageSize;
    const slice = matched.slice(start, start + pageSize);
    const info = matched.length
      ? `第 ${{page + 1}} / ${{totalPages}} 页 · 本页 ${{slice.length}} 文件（共 ${{matched.length}}）`
      : "无匹配";
    document.getElementById("pageInfo").textContent = info;
    document.getElementById("pageInfoBottom").textContent = info;
    for (const id of ["prevTop","prevBottom"]) document.getElementById(id).disabled = page <= 0;
    for (const id of ["nextTop","nextBottom"]) document.getElementById(id).disabled = page >= totalPages - 1 || !matched.length;

    if (!slice.length) {{
      list.innerHTML = '<p class="empty">当前筛选无命中</p>';
      return;
    }}

    const parts = [];
    for (const {{ file, hits }} of slice) {{
      const open0 = editorHref(file.abs, hits[0][2]);
      const issues = hits.map(([st, kind, line, snip, note]) => {{
        const cls = css[st] || "";
        const href = editorHref(file.abs, line);
        const copy = esc(file.abs + ":" + line);
        return `<article class="issue ${{cls}}">
  <header class="issue-head">
    <span class="emoji">${{esc(emoji[st]||"")}}</span>
    <span class="pill ${{cls}}">${{esc(label[st]||st)}}</span>
    <span class="kind">${{esc(kindLabels[kind]||kind)}}</span>
    <span class="diff">难度 ${{esc(diff[st]||"—")}}</span>
  </header>
  <p class="why">${{esc(note)}}</p>
  <pre class="code" tabindex="0"><span class="ln">${{line}}</span><code>${{highlight(snip)}}</code></pre>
  <div class="actions">
    <a class="btn primary" href="${{esc(href)}}">在 Cursor 打开 · 第 ${{line}} 行</a>
    <a class="btn" href="${{esc("file://" + file.abs)}}">file://</a>
    <button type="button" class="btn copy" data-copy="${{copy}}">复制 path:line</button>
  </div>
</article>`;
      }}).join("");
      parts.push(`<section class="file">
  <div class="file-bar">
    <div class="file-meta">
      <span class="pkg">${{esc(file.pkg)}}</span>
      <a class="file-link" href="${{esc(open0)}}" title="${{esc(file.abs)}}">${{esc(file.path)}}</a>
      <span class="file-count">${{hits.length}} 处</span>
    </div>
    <a class="btn primary" href="${{esc(open0)}}">打开文件</a>
  </div>
  <div class="issues">${{issues}}</div>
</section>`);
    }}
    list.innerHTML = parts.join("");
  }}

  cards.forEach(btn => {{
    if (btn.dataset.filter === statusFilter) btn.classList.add("active");
    btn.addEventListener("click", () => {{
      const key = btn.dataset.filter;
      if (statusFilter === key) {{
        statusFilter = "";
        cards.forEach(c => c.classList.remove("active"));
      }} else {{
        statusFilter = key;
        cards.forEach(c => c.classList.toggle("active", c === btn));
      }}
      page = 0;
      recompute();
    }});
  }});

  let qTimer = 0;
  q.addEventListener("input", () => {{
    clearTimeout(qTimer);
    qTimer = setTimeout(() => {{ page = 0; recompute(); }}, 120);
  }});
  pageSizeEl.addEventListener("change", () => {{
    pageSize = Number(pageSizeEl.value) || 30;
    page = 0;
    recompute();
  }});
  document.getElementById("reset").addEventListener("click", () => {{
    statusFilter = "";
    q.value = "";
    cards.forEach(c => c.classList.remove("active"));
    page = 0;
    recompute();
  }});
  function go(delta) {{
    const totalPages = Math.max(1, Math.ceil(matched.length / pageSize) || 1);
    page = Math.min(totalPages - 1, Math.max(0, page + delta));
    render();
    window.scrollTo({{ top: 0, behavior: "smooth" }});
  }}
  document.getElementById("prevTop").onclick = () => go(-1);
  document.getElementById("nextTop").onclick = () => go(1);
  document.getElementById("prevBottom").onclick = () => go(-1);
  document.getElementById("nextBottom").onclick = () => go(1);

  list.addEventListener("click", async (ev) => {{
    const btn = ev.target.closest(".copy");
    if (!btn) return;
    const text = btn.getAttribute("data-copy") || "";
    try {{ await navigator.clipboard.writeText(text); }}
    catch (_) {{
      const ta = document.createElement("textarea");
      ta.value = text; document.body.appendChild(ta); ta.select();
      document.execCommand("copy"); ta.remove();
    }}
    btn.classList.add("copied");
    toast.textContent = "已复制 " + text;
    toast.classList.add("show");
    setTimeout(() => {{ btn.classList.remove("copied"); toast.classList.remove("show"); }}, 1200);
  }});

  recompute();
}})();
</script>
</body>
</html>
"""



def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--root", type=Path, required=True, help="Flutter/Dart project root")
    ap.add_argument("--include-deps", action="store_true", default=True)
    ap.add_argument("--no-deps", action="store_true", help="only scan --root")
    ap.add_argument("--include-flutter-sdk", action="store_true")
    ap.add_argument(
        "--kinds",
        default="",
        help="comma filter: IPA_RISK,ENGINE_LIMIT,UNVERIFIED,OUT_OF_SCOPE",
    )
    ap.add_argument("--json", type=Path, help="write JSON report")
    ap.add_argument("--out", type=Path, help="write markdown report")
    ap.add_argument(
        "--html",
        type=Path,
        default=Path("temp/hotfix_code_scan.html"),
        help="write HTML report (default: temp/hotfix_code_scan.html)",
    )
    ap.add_argument("--no-html", action="store_true", help="skip HTML report")
    ap.add_argument(
        "--quiet-table",
        action="store_true",
        help="print summary only (full markdown still written to --out)",
    )
    ap.add_argument(
        "--fail-on",
        default="",
        help="comma statuses that force exit 1, e.g. ENGINE_LIMIT,OUT_OF_SCOPE",
    )
    args = ap.parse_args()

    root = args.root.resolve()
    if not root.is_dir():
        print(f"ERROR: not a directory: {root}", file=sys.stderr)
        return 2

    include_deps = not args.no_deps
    findings: list[Finding] = []
    for pkg, base in iter_scan_roots(
        root, include_deps=include_deps, include_flutter_sdk=args.include_flutter_sdk
    ):
        for fp in walk_files(base):
            if fp.suffix.lower() == ".dart":
                findings.extend(scan_dart(fp, pkg, root))
            else:
                findings.extend(scan_native(fp, pkg, root))

    kind_filter = {k.strip() for k in args.kinds.split(",") if k.strip()}
    if kind_filter:
        findings = [f for f in findings if f.status in kind_filter]

    # Dedupe (e.g. async matched by both one-line and `) async` patterns).
    seen: set[tuple[str, str, int, str]] = set()
    deduped: list[Finding] = []
    for f in findings:
        key = (f.package, f.path, f.line, f.kind)
        if key in seen:
            continue
        seen.add(key)
        deduped.append(f)
    findings = deduped

    # Stable sort: status severity then path/line
    order = {"ENGINE_LIMIT": 0, "OUT_OF_SCOPE": 1, "IPA_RISK": 2, "UNVERIFIED": 3}
    findings.sort(key=lambda f: (order.get(f.status, 9), f.package, f.path, f.line))

    md = format_markdown(findings, root)
    print(format_summary(findings, root))
    if not args.quiet_table:
        print()
        print(md)

    html_path: Path | None = None
    if not args.no_html:
        html_path = args.html.resolve()
        html_path.parent.mkdir(parents=True, exist_ok=True)
        html_path.write_text(format_html(findings, root), encoding="utf-8")
        print(f"\nHTML report: {html_path}", file=sys.stderr)
        print(f"Open: open '{html_path}'", file=sys.stderr)

    if args.out:
        args.out.parent.mkdir(parents=True, exist_ok=True)
        args.out.write_text(md + "\n", encoding="utf-8")
        print(f"Markdown report: {args.out.resolve()}", file=sys.stderr)
    if args.json:
        args.json.parent.mkdir(parents=True, exist_ok=True)
        args.json.write_text(
            json.dumps([asdict(f) for f in findings], indent=2, ensure_ascii=False) + "\n",
            encoding="utf-8",
        )
        print(f"JSON report: {args.json.resolve()}", file=sys.stderr)

    fail_on = {k.strip() for k in args.fail_on.split(",") if k.strip()}
    if fail_on and any(f.status in fail_on for f in findings):
        return 1
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
