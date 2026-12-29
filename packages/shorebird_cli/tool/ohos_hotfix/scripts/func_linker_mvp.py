#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""
产品级函数 Linker（Shorebird iOS 公开架构 · R2）

产品语义：patch = 整程序相对 release；本工具比较 previous⊕new，按函数决定
  keep_aot（复用 release AOT）| interpreter（差集解释，经 R1 激活链接管）。
禁止把「手写函数白名单 Apply」当作产品语义；本输出才是分流真源。

索引来源（禁止字节级整文件 diff 作为主路径）：
  - sizes.json   ← gen_snapshot --print_instructions_sizes_to
                  函数身份 + 指令尺寸/内容指纹
  - trace.json   ← gen_snapshot --trace_precompiler_to
                  预编译期静态调用图（与 static_calls_target_table 同源，
                  AOT 落盘时该表会被裁成 empty_array，故必须在编译期旁路导出）
  - source_fp    ← hash_dart_methods.py（同尺寸字面量编辑补检）

输入：
  --old-sizes / --new-sizes
  --old-trace / --new-trace   （可选，用于 callers 反查）
  --old-aot   / --new-aot     （生成 patch.bin）
  --new-kernel                （记入 manifest）
  --out                       输出目录

输出：
  manifest.json               （含 summary.reusePct = Shorebird 式 link%）
  replaced_functions.txt
  keep_aot_functions.txt
  call_index.json
  patch.bin
  hotfix.dbc.stub
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import re
import struct
import sys
import time
import urllib.parse
from collections import defaultdict
from pathlib import Path
from typing import Dict, Iterable, List, Optional, Set, Tuple

FuncId = Tuple[str, str, str]  # (library_key, class_name, func_name)


def _sha256_file(path: Path) -> str:
    h = hashlib.sha256()
    with path.open("rb") as f:
        for chunk in iter(lambda: f.read(1 << 20), b""):
            h.update(chunk)
    return h.hexdigest()


def _sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def normalize_library(uri: Optional[str]) -> str:
    """跨目录构建时把 file:///.../main.dart 收敛为稳定键（仅 basename）。"""
    if not uri:
        return ""
    u = urllib.parse.unquote(uri)
    if u.startswith("file:"):
        path = u[5:]
        if path.startswith("///"):
            path = path[2:]
        elif path.startswith("//"):
            path = path[1:]
        return f"file:app/{Path(path).name}"
    return u


_OPT_PREFIX = re.compile(r"^\[Optimized\]\s*")
# S9.1: nested functions embed source token positions that drift when earlier
# text in the same library changes length. Match by stable identity instead.
_ANON_CLOS_RE = re.compile(
    r"^(?P<head>.+)\.<anonymous closure @(?P<pos>\d+)>$"
)
_NAMED_LOCAL_RE = re.compile(
    r"^(?P<head>.+)\.(?P<local>\w+)@<(?P<pos>\d+)>$"
)


def scrub_func_name(name: str) -> str:
    return _OPT_PREFIX.sub("", name or "").strip()


def _nested_identity(
    lib: str, cls: str, name: str
) -> Optional[Tuple[str, str, str, str, Optional[str], Optional[int]]]:
    """Return (lib, cls, kind, head, local_or_None, pos_or_None) for nested fns."""
    m = _ANON_CLOS_RE.match(name)
    if m:
        return (lib, cls, "anon", m.group("head"), None, int(m.group("pos")))
    m = _NAMED_LOCAL_RE.match(name)
    if m:
        return (
            lib,
            cls,
            "local",
            m.group("head"),
            m.group("local"),
            int(m.group("pos")),
        )
    return None


def rematch_position_shifted_closures(rows: List[dict]) -> List[dict]:
    """Collapse removed+added nested pairs (token-pos drift) into replaced.

    Apply LookupFunction needs the *base* AOT name (old `@N` / `@<N>`). The
    new bytecode still comes from the new build; only the lookup key is old.
    """
    removed_idx: Dict[int, dict] = {}
    added_idx: Dict[int, dict] = {}
    for i, r in enumerate(rows):
        ident = _nested_identity(r["library"], r["class"], r["function"])
        if ident is None:
            continue
        if r["status"] == "removed":
            removed_idx[i] = {**r, "_ident": ident}
        elif r["status"] == "added":
            added_idx[i] = {**r, "_ident": ident}

    if not removed_idx or not added_idx:
        return rows

    # Named locals: exact (lib,cls,head,local). Anons: (lib,cls,head) + ordinal by pos.
    local_removed: Dict[Tuple, List[Tuple[int, dict]]] = defaultdict(list)
    local_added: Dict[Tuple, List[Tuple[int, dict]]] = defaultdict(list)
    anon_removed: Dict[Tuple, List[Tuple[int, dict]]] = defaultdict(list)
    anon_added: Dict[Tuple, List[Tuple[int, dict]]] = defaultdict(list)

    for i, r in removed_idx.items():
        lib, cls, kind, head, local, pos = r["_ident"]
        if kind == "local":
            local_removed[(lib, cls, head, local)].append((i, r))
        else:
            anon_removed[(lib, cls, head)].append((i, r))
    for i, r in added_idx.items():
        lib, cls, kind, head, local, pos = r["_ident"]
        if kind == "local":
            local_added[(lib, cls, head, local)].append((i, r))
        else:
            anon_added[(lib, cls, head)].append((i, r))

    drop: Set[int] = set()
    merged: List[dict] = []

    def _pair(old_i: int, old_r: dict, new_i: int, new_r: dict) -> None:
        drop.add(old_i)
        drop.add(new_i)
        # removed row → oldFingerprint; added row → newFingerprint
        fp_old = old_r.get("oldFingerprint")
        fp_new = new_r.get("newFingerprint")
        same = fp_old is not None and fp_old == fp_new
        merged.append(
            {
                "id": old_r["id"],  # base Apply id / name
                "library": old_r["library"],
                "class": old_r["class"],
                "function": old_r["function"],  # base AOT name
                "status": "unchanged" if same else "replaced",
                "decision": "keep_aot" if same else "interpreter",
                "reason": (
                    "closure_pos_rematch_equal"
                    if same
                    else "closure_pos_rematch"
                ),
                "oldSize": old_r.get("oldSize"),
                "newSize": new_r.get("newSize"),
                "oldFingerprint": fp_old,
                "newFingerprint": fp_new,
                "oldSourceFingerprint": old_r.get("oldSourceFingerprint"),
                "newSourceFingerprint": new_r.get("newSourceFingerprint"),
                "functionNew": new_r["function"],
            }
        )

    for key, olds in local_removed.items():
        news = local_added.get(key) or []
        if len(olds) == 1 and len(news) == 1:
            _pair(olds[0][0], olds[0][1], news[0][0], news[0][1])

    for key, olds in anon_removed.items():
        news = anon_added.get(key) or []
        olds_s = sorted(olds, key=lambda t: t[1]["_ident"][5] or 0)
        news_s = sorted(news, key=lambda t: t[1]["_ident"][5] or 0)
        for (oi, orow), (ni, nrow) in zip(olds_s, news_s):
            _pair(oi, orow, ni, nrow)

    if not drop:
        return rows
    out = [r for i, r in enumerate(rows) if i not in drop]
    out.extend(merged)
    out.sort(key=lambda r: (r["library"], r["class"], r["function"]))
    return out


def _combine_u32(a: int, b: int) -> int:
    """Match Dart CombineHashes (vm/hash.h) for multi-segment merge."""
    h = (a + b) & 0xFFFFFFFF
    h = (h + ((h << 10) & 0xFFFFFFFF)) & 0xFFFFFFFF
    h ^= h >> 6
    return h & 0xFFFFFFFF


def load_sizes(path: Path) -> Dict[FuncId, dict]:
    raw = json.loads(path.read_text(encoding="utf-8"))
    out: Dict[FuncId, dict] = {}
    for item in raw:
        lib = normalize_library(item.get("l"))
        cls = item.get("c") or ""
        name = scrub_func_name(item.get("n") or "")
        if not name:
            continue
        # stub / 无库的内部符号也纳入，但 library_key 为空
        fid: FuncId = (lib, cls, name)
        size = int(item["s"])
        # Optional S5 field from gen_snapshot DumpInstructionsSizes.
        content_h = item.get("h")
        content_h = int(content_h) if content_h is not None else None
        # Optional S5.1 pool-constant fingerprint (string/int literals).
        pool_h = item.get("p")
        pool_h = int(pool_h) if pool_h is not None else None
        # R3: text-section offset (image_snapshot InstructionsData.text_offset_).
        text_off = item.get("o")
        text_off = int(text_off) if text_off is not None else None
        # 同名合并（tear-off / 重复条目）：累加尺寸；合并内容哈希
        prev = out.get(fid)
        if prev is None:
            out[fid] = {
                "size": size,
                "content_hash": content_h,
                "pool_hash": pool_h,
                "text_offset": text_off,
                "raw_name": item.get("n"),
                "library_uri_raw": item.get("l"),
                "segments": 1,
            }
        else:
            prev["size"] += size
            prev["segments"] += 1
            if content_h is not None and prev.get("content_hash") is not None:
                prev["content_hash"] = _combine_u32(prev["content_hash"], content_h)
            elif content_h is not None and prev.get("content_hash") is None:
                prev["content_hash"] = content_h
            if pool_h is not None and prev.get("pool_hash") is not None:
                prev["pool_hash"] = _combine_u32(prev["pool_hash"], pool_h)
            elif pool_h is not None and prev.get("pool_hash") is None:
                prev["pool_hash"] = pool_h
    return out


def fingerprint(entry: dict) -> str:
    """Prefer instruction content hash (S5) + pool-constant hash (S5.1)."""
    h = entry.get("content_hash")
    p = entry.get("pool_hash")
    if h is not None:
        if p is not None and int(p) != 0:
            return f"ihash:{int(h)}:phash:{int(p)}:isize:{entry['size']}"
        return f"ihash:{int(h)}:isize:{entry['size']}"
    return f"isize:{entry['size']}"


def is_framework_library(lib: str) -> bool:
    """dart:/Flutter SDK — cascade ihash from app edits should not force interpret."""
    if not lib:
        return True  # stubs / trampolines
    if lib.startswith("dart:"):
        return True
    if "package:flutter" in lib or "package:collection" in lib:
        return True
    return False


# R3 previous-aware bridge until gen_snapshot reuses previous instruction bytes:
# same isize + same phash + ihash≠ is codegen cascade, not a source edit.
CascadeMode = str  # "framework" | "all" | "off"


def parse_trace_call_graph(path: Path) -> Dict[str, Set[str]]:
    """
    解析 --trace_precompiler_to：
      entities: 交错记录 C/F/S/V
      trace: R/C/S/... 事件，'C' + entityId 后跟一组被引用 entityId，直到下一个事件字

    返回：caller_key → {callee_key,...}
    key 形如 library|class|name
    """
    data = json.loads(path.read_text(encoding="utf-8"))
    strings: List[str] = data["strings"]
    entities: List = data["entities"]
    trace: List = data["trace"]

    # entity id → (lib, cls, name)
    entity_info: Dict[int, Tuple[str, str, str]] = {}
    # entities 按 4 元组：type, a, b, c
    n_ent = len(entities) // 4
    class_lib: Dict[int, str] = {}

    def str_at(i: int) -> str:
        return strings[i] if 0 <= i < len(strings) else f"#{i}"

    for eid in range(n_ent):
        base = eid * 4
        typ = entities[base]
        a, b, c = entities[base + 1], entities[base + 2], entities[base + 3]
        if typ == "C":
            lib = normalize_library(str_at(a))
            cls = str_at(b)
            entity_info[eid] = (lib, cls, "")
            class_lib[eid] = lib
        elif typ in ("F", "S"):
            # a = class entity id
            parent = entity_info.get(a)
            if parent:
                lib, cls, _ = parent
            else:
                lib, cls = "", f"class#{a}"
            name = scrub_func_name(str_at(b))
            entity_info[eid] = (lib, cls, name)
        elif typ == "V":
            parent = entity_info.get(a)
            lib, cls = (parent[0], parent[1]) if parent else ("", "")
            entity_info[eid] = (lib, cls, f"field:{str_at(b)}")

    def key_of(eid: int) -> Optional[str]:
        info = entity_info.get(eid)
        if not info:
            return None
        lib, cls, name = info
        if not name:
            return None
        return f"{lib}|{cls}|{name}"

    calls: Dict[str, Set[str]] = defaultdict(set)
    i = 0
    current: Optional[str] = None
    while i < len(trace):
        op = trace[i]
        i += 1
        if op == "E":
            break
        if op == "R":
            current = "<root>"
            # 随后 refs 直到非 int
            while i < len(trace) and isinstance(trace[i], int):
                cal = key_of(trace[i])
                if current and cal:
                    calls[current].add(cal)
                i += 1
            continue
        if op == "C":
            if i >= len(trace) or not isinstance(trace[i], int):
                continue
            current = key_of(trace[i]) or f"entity#{trace[i]}"
            i += 1
            while i < len(trace) and isinstance(trace[i], int):
                cal = key_of(trace[i])
                if current and cal:
                    calls[current].add(cal)
                i += 1
            continue
        if op == "S":
            # selector / 其他，跳过一个 int（若有）
            if i < len(trace) and isinstance(trace[i], int):
                i += 1
            while i < len(trace) and isinstance(trace[i], int):
                i += 1
            continue
        # 未知操作：若跟 int 则吞掉连续 int
        while i < len(trace) and isinstance(trace[i], int):
            i += 1

    return dict(calls)


def decide(
    old: Dict[FuncId, dict],
    new: Dict[FuncId, dict],
    source_old: Optional[Dict[str, str]] = None,
    source_new: Optional[Dict[str, str]] = None,
    cascade_mode: str = "framework",
) -> List[dict]:
    """Decide keep_aot vs interpreter.

    Primary: sizes.json fingerprint — instruction content hash when present
    (S5 `h` field), else instruction-size only.
    Secondary (S3 fallback): optional Dart method-body hashes for older
    gen_snapshot builds that lack `h`.

    R3 cascade_mode (previous-aware bridge until gen_snapshot reuses bytes):
      off        — ihash≠ always interpret
      framework  — same isize+phash, source not changed: keep_aot for
                   dart:/flutter/…; app needs source-fp equal
      all        — same rule for every library (aggressive)
    """
    if cascade_mode not in ("off", "framework", "all"):
        raise ValueError(f"bad cascade_mode: {cascade_mode}")
    source_old = source_old or {}
    source_new = source_new or {}
    rows = []
    all_ids = sorted(set(old) | set(new), key=lambda x: (x[0], x[1], x[2]))
    for fid in all_ids:
        lib, cls, name = fid
        o = old.get(fid)
        n = new.get(fid)
        id_key = f"{lib}|{cls}|{name}"
        src_o = source_old.get(id_key)
        src_n = source_new.get(id_key)
        if o is None and n is not None:
            status = "added"
            decision = "interpreter"
            reason = "new_function"
            fp_old, fp_new = None, fingerprint(n)
        elif o is not None and n is None:
            status = "removed"
            decision = "keep_aot"  # 旧码仍在基线 image；不主动替换
            reason = "removed_in_new"
            fp_old, fp_new = fingerprint(o), None
        else:
            assert o is not None and n is not None
            fp_old, fp_new = fingerprint(o), fingerprint(n)
            if fp_old != fp_new:
                # S5.1 guard: phash scans can false-positive on large functions
                # (mis-decoded pool loads against a rebuilt global pool). Trust
                # phash-only diffs only for small bodies; otherwise require
                # ihash/isize change or a source-fp change.
                same_ihash = o.get("content_hash") == n.get("content_hash")
                same_isize = o.get("size") == n.get("size")
                same_phash = o.get("pool_hash") == n.get("pool_hash")
                phash_only = same_ihash and same_isize
                src_changed = (
                    src_o is not None and src_n is not None and src_o != src_n
                )
                src_equal = (
                    src_o is not None and src_n is not None and src_o == src_n
                )
                small = int(n.get("size") or 0) <= 256
                if phash_only and not src_changed and not small:
                    status = "unchanged"
                    decision = "keep_aot"
                    reason = "phash_noise_ignored"
                elif (
                    cascade_mode != "off"
                    and (not same_ihash)
                    and same_isize
                    and same_phash
                    and not src_changed
                    and (
                        cascade_mode == "all"
                        or src_equal
                        or is_framework_library(lib)
                    )
                ):
                    # Cross-dill codegen cascade: reuse previous AOT (S2).
                    status = "unchanged"
                    decision = "keep_aot"
                    reason = "cascade_ihash_reuse_previous"
                else:
                    status = "replaced"
                    decision = "interpreter"
                    reason = "fingerprint_changed"
            elif src_o is not None and src_n is not None and src_o != src_n:
                status = "replaced"
                decision = "interpreter"
                reason = "source_body_changed"
                fp_old = f"{fp_old}+{src_o}"
                fp_new = f"{fp_new}+{src_n}"
            else:
                status = "unchanged"
                decision = "keep_aot"
                reason = "fingerprint_equal"
        rows.append(
            {
                "id": id_key,
                "library": lib,
                "class": cls,
                "function": name,
                "status": status,
                "decision": decision,
                "reason": reason,
                "oldSize": None if o is None else o["size"],
                "newSize": None if n is None else n["size"],
                "oldFingerprint": fp_old,
                "newFingerprint": fp_new,
                "oldSourceFingerprint": src_o,
                "newSourceFingerprint": src_n,
            }
        )
    return rows


def build_anchor_patch(old: bytes, new: bytes) -> bytes:
    """轻量锚点差包（与 make_kpatch 同思路），避免整文件当主路径。"""
    MAGIC = b"ALP1"  # AOT Linker Patch v1
    ANCHOR_STEP = 8192
    ANCHOR_LEN = 48
    ops = []
    anchors = []
    pos = 0
    while pos + ANCHOR_LEN <= len(new):
        probe = new[pos : pos + ANCHOR_LEN]
        bpos = old.find(probe)
        if bpos >= 0:
            anchors.append((pos, bpos))
        pos += ANCHOR_STEP

    lit_start = 0
    cur_t = 0
    cur_b = 0

    def flush_lit(end: int) -> None:
        nonlocal lit_start
        if end > lit_start:
            ops.append((1, new[lit_start:end], 0))

    for tpos, bpos in anchors:
        if tpos < cur_t or bpos < cur_b:
            continue
        back = 0
        max_back = min(tpos - cur_t, bpos - cur_b)
        while back < max_back and new[tpos - back - 1] == old[bpos - back - 1]:
            back += 1
        start_t = tpos - back
        start_b = bpos - back
        length = back
        while (
            start_t + length < len(new)
            and start_b + length < len(old)
            and new[start_t + length] == old[start_b + length]
        ):
            length += 1
        if length < ANCHOR_LEN:
            continue
        flush_lit(start_t)
        ops.append((0, start_b, length))
        lit_start = start_t + length
        cur_t = lit_start
        cur_b = start_b + length
    flush_lit(len(new))

    parts = [MAGIC, struct.pack("<IIII", 1, len(old), len(new), len(ops))]
    for tag, a, b in ops:
        if tag == 0:
            parts.append(struct.pack("<BII", 0, a, b))
        else:
            blob = a
            parts.append(struct.pack("<BI", 1, len(blob)))
            parts.append(blob)
    return b"".join(parts)


def fid_key(fid: FuncId) -> str:
    return f"{fid[0]}|{fid[1]}|{fid[2]}"


def _reuse_stats(rows: List[dict]) -> dict:
    """Shorebird link% = share of compared surface that reuses previous AOT."""
    keep = interp = removed = other = 0
    for r in rows:
        st = r.get("status")
        d = r.get("decision")
        if st == "removed":
            removed += 1
            continue
        if d == "keep_aot":
            keep += 1
        elif d == "interpreter":
            interp += 1
        else:
            other += 1
    denom = keep + interp
    reuse = (100.0 * keep / denom) if denom else 0.0
    interpret = (100.0 * interp / denom) if denom else 0.0
    return {
        "keepAot": keep,
        "interpreter": interp,
        "removed": removed,
        "other": other,
        "compared": denom,
        "reusePct": round(reuse, 2),
        "interpretPct": round(interpret, 2),
        "linkPct": round(reuse, 2),  # Shorebird public naming
        "formula": "keep_aot / (keep_aot + interpreter) * 100",
    }


def _resolve_selectors_script() -> Optional[Path]:
    here = Path(__file__).resolve().parent
    candidates = [
        here / "linker_resolve_selectors.py",  # scripts/
        # tool/ohos_hotfix/scripts/ → repo/scripts/
        here.parents[2] / "scripts" / "linker_resolve_selectors.py",
        here.parents[3] / "scripts" / "linker_resolve_selectors.py",
    ]
    for c in candidates:
        if c.is_file():
            return c
    return None


def main(argv: Optional[List[str]] = None) -> int:
    ap = argparse.ArgumentParser(
        description=(
            "Product Linker: previous⊕new → per-function keep_aot|interpreter "
            "(Shorebird iOS public architecture / R2)"
        )
    )
    ap.add_argument("--old-sizes", required=True)
    ap.add_argument("--new-sizes", required=True)
    ap.add_argument("--old-trace")
    ap.add_argument("--new-trace")
    ap.add_argument("--old-aot", required=True)
    ap.add_argument("--new-aot", required=True)
    ap.add_argument("--new-kernel")
    ap.add_argument("--out", required=True)
    ap.add_argument(
        "--app-filter",
        default="",
        help=(
            "只把 library 含此子串的函数写入 manifest 分流清单；"
            "逗号分隔多个前缀/子串（例: package:app/,package:feature_cart/）。"
            "空=排除 dart:/package:flutter/collection 后的其余 package"
        ),
    )
    ap.add_argument(
        "--base-selector-map",
        default="",
        help="可选：跑完后自动调用 linker_resolve_selectors.py 写 selectorBindings",
    )
    ap.add_argument(
        "--include-toplevel-selectors",
        action="store_true",
        help="与 --base-selector-map 联用：把无 class 的顶层函数也送去解析",
    )
    ap.add_argument(
        "--old-source-fp",
        default="",
        help="可选：hash_dart_methods.py 产出的旧版方法体指纹 JSON",
    )
    ap.add_argument(
        "--new-source-fp",
        default="",
        help="可选：hash_dart_methods.py 产出的新版方法体指纹 JSON",
    )
    ap.add_argument(
        "--cascade-mode",
        choices=("framework", "all", "off"),
        default="framework",
        help=(
            "R3 previous-aware bridge: treat same-isize+same-phash ihash drift "
            "as keep_aot (reuse previous). framework=default (dart:/flutter + "
            "app with equal source-fp); all=every lib; off=legacy strict ihash"
        ),
    )
    args = ap.parse_args(argv)

    out = Path(args.out)
    out.mkdir(parents=True, exist_ok=True)

    old_sizes = load_sizes(Path(args.old_sizes))
    new_sizes = load_sizes(Path(args.new_sizes))
    source_old = (
        json.loads(Path(args.old_source_fp).read_text(encoding="utf-8"))
        if args.old_source_fp
        else {}
    )
    source_new = (
        json.loads(Path(args.new_source_fp).read_text(encoding="utf-8"))
        if args.new_source_fp
        else {}
    )
    rows = decide(
        old_sizes,
        new_sizes,
        source_old,
        source_new,
        cascade_mode=args.cascade_mode,
    )
    rows = rematch_position_shifted_closures(rows)

    app_filters = [p.strip() for p in (args.app_filter or "").split(",") if p.strip()]

    def is_app(row: dict) -> bool:
        lib = row["library"]
        if not lib:
            return False
        if app_filters:
            return any(f in lib for f in app_filters)
        # 默认：非 dart: / package:flutter 等 SDK
        if lib.startswith("dart:"):
            return False
        if "package:flutter" in lib or "package:collection" in lib:
            return False
        return True

    replaced = [r for r in rows if r["status"] == "replaced" and is_app(r)]
    keep = [r for r in rows if r["decision"] == "keep_aot" and is_app(r)]
    added = [r for r in rows if r["status"] == "added" and is_app(r)]
    global_reuse = _reuse_stats(rows)

    call_index = {}
    callers_of_replaced = defaultdict(list)
    if args.new_trace and Path(args.new_trace).exists():
        graph = parse_trace_call_graph(Path(args.new_trace))
        # 精简：只保留 app 相关边
        replaced_ids = {r["id"] for r in replaced} | {r["id"] for r in added}
        slim = {}
        for caller, callees in graph.items():
            interesting = sorted(c for c in callees if c in replaced_ids)
            if interesting:
                slim[caller] = interesting
                for c in interesting:
                    callers_of_replaced[c].append(caller)
        call_index = {
            "edgeCount": sum(len(v) for v in slim.values()),
            "callersOfReplaced": {k: sorted(set(v)) for k, v in callers_of_replaced.items()},
            "note": "call graph from --trace_precompiler_to (static_calls_target_table live phase)",
        }

    old_aot = Path(args.old_aot)
    new_aot = Path(args.new_aot)
    patch = build_anchor_patch(old_aot.read_bytes(), new_aot.read_bytes())
    patch_path = out / "patch.bin"
    patch_path.write_bytes(patch)

    stub = (
        b"DBCSTUB1\n"
        b"# hotfix.dbc placeholder - real bytecode extraction is Task 3\n"
        + ("\n".join(r["id"] for r in replaced + added) + "\n").encode()
    )
    (out / "hotfix.dbc.stub").write_bytes(stub)

    app_rows = [r for r in rows if is_app(r)]
    reuse = _reuse_stats(app_rows)
    manifest = {
        "schema": "hos-flutter-hotfix-linker/v1",
        "productSemantics": (
            "patch replaces all Dart relative to release; "
            "per-function keep_aot|interpreter from previous⊕new"
        ),
        "generatedAt": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
        "inputs": {
            "oldSizes": str(Path(args.old_sizes).resolve()),
            "newSizes": str(Path(args.new_sizes).resolve()),
            "oldTrace": str(Path(args.old_trace).resolve()) if args.old_trace else None,
            "newTrace": str(Path(args.new_trace).resolve()) if args.new_trace else None,
            "oldAot": str(old_aot.resolve()),
            "newAot": str(new_aot.resolve()),
            "newKernel": str(Path(args.new_kernel).resolve()) if args.new_kernel else None,
        },
        "artifacts": {
            "patch": {
                "file": "patch.bin",
                "sha256": _sha256_bytes(patch),
                "size": len(patch),
                "algorithm": "anchor-lit-v1",
                "oldAotSha256": _sha256_file(old_aot),
                "newAotSha256": _sha256_file(new_aot),
            },
            "bytecode": {
                "file": "hotfix.dbc.stub",
                "sha256": _sha256_bytes(stub),
                "size": len(stub),
                "status": "stub_pending_task3",
            },
        },
        "index": {
            "basis": [
                "print_instructions_sizes_to",
                "trace_precompiler_to",
            ],
            "staticCallsTargetTableNote": (
                "AOT 最终 image 中 Code.static_calls_target_table_ 被裁为 empty_array；"
                "用编译期 sizes/trace 旁路导出建立函数级索引，禁止整文件字节 diff。"
            ),
            "fingerprint": "instruction_content_hash_or_size+optional_source_body",
            "sourceFingerprints": bool(source_old or source_new),
            "instructionContentHash": any(
                e.get("content_hash") is not None for e in new_sizes.values()
            ),
            "oldFunctionCount": len(old_sizes),
            "newFunctionCount": len(new_sizes),
        },
        "summary": {
            "appReplaced": len(replaced),
            "appAdded": len(added),
            "appKeepAot": len(keep),
            "appFilters": app_filters,
            "cascadeMode": args.cascade_mode,
            "cascadeKeepAot": sum(
                1 for r in rows if r.get("reason") == "cascade_ihash_reuse_previous"
            ),
            "globalRows": len(rows),
            "reusePct": reuse["reusePct"],
            "interpretPct": reuse["interpretPct"],
            "linkPct": reuse["linkPct"],
            "reuseFormula": reuse["formula"],
            "globalReusePct": global_reuse["reusePct"],
            "globalLinkPct": global_reuse["linkPct"],
            "globalKeepAot": global_reuse["keepAot"],
            "globalInterpreter": global_reuse["interpreter"],
        },
        "functions": app_rows,
        "callIndex": call_index,
    }
    (out / "manifest.json").write_text(
        json.dumps(manifest, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )

    def write_list(path: Path, items: Iterable[dict]) -> None:
        lines = [
            f"{r['decision']}\t{r['status']}\t{r['oldSize']}\t{r['newSize']}\t{r['id']}"
            for r in items
        ]
        path.write_text("\n".join(lines) + ("\n" if lines else ""), encoding="utf-8")

    write_list(out / "replaced_functions.txt", replaced + added)
    write_list(out / "keep_aot_functions.txt", keep)
    (out / "call_index.json").write_text(
        json.dumps(call_index, ensure_ascii=False, indent=2) + "\n", encoding="utf-8"
    )

    print("=== Product Linker (R2) ===")
    print(f"out: {out}")
    print(
        f"app replaced={len(replaced)} added={len(added)} keep_aot={len(keep)} "
        f"(global functions old={len(old_sizes)} new={len(new_sizes)})"
    )
    print(
        f"app reuse/link %: {reuse['reusePct']}%  "
        f"({reuse['keepAot']}/{reuse['compared']})  "
        f"interpret %: {reuse['interpretPct']}%"
    )
    print(
        f"global reuse/link %: {global_reuse['reusePct']}%  "
        f"({global_reuse['keepAot']}/{global_reuse['compared']})"
    )
    print("marked → interpreter:")
    for r in replaced + added:
        print(
            f"  [{r['status']}] {r['function']}  "
            f"size {r['oldSize']} → {r['newSize']}  ({r['library']})"
        )
    print(f"patch.bin: {len(patch)} bytes  sha256={manifest['artifacts']['patch']['sha256'][:16]}…")

    if args.base_selector_map:
        # Optional post-step: replaced → selectorBindings (rule 10 / PrepareEx).
        resolve_py = _resolve_selectors_script()
        if resolve_py is None:
            print(
                "WARN: --base-selector-map set but linker_resolve_selectors.py missing",
                file=sys.stderr,
            )
        else:
            import subprocess

            cmd = [
                sys.executable,
                str(resolve_py),
                "--linker-pkg",
                str(out),
                "--base-map",
                str(Path(args.base_selector_map)),
                "--write-hotfix",
                "--hotfix-out",
                str(out),  # in-place merge into manifest.json
                "--out",
                str(out / "selector_bindings.json"),
            ]
            if args.include_toplevel_selectors:
                cmd.append("--include-toplevel")
            print("=== selector resolve ===")
            print(" ".join(cmd))
            proc = subprocess.run(cmd, check=False)
            if proc.returncode != 0:
                print(
                    f"WARN: linker_resolve_selectors exited {proc.returncode}",
                    file=sys.stderr,
                )
            else:
                print(
                    f"selector_bindings → {out / 'selector_bindings.json'} "
                    "(merged into manifest)"
                )

    return 0


if __name__ == "__main__":
    sys.exit(main())
