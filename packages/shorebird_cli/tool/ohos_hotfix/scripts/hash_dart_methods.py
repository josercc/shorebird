#!/usr/bin/env python3
"""Hash Dart instance/static method bodies for S3 Linker (isize gap fill).

Emits JSON: { "package:...|Class|name": "sha256:...", ... }
Used when instruction-size fingerprints miss same-size body edits.
Also covers setters (`set:name`) and library-level functions (`| |name`).
"""

from __future__ import annotations

import argparse
import hashlib
import json
import re
from pathlib import Path

_CLASS_RE = re.compile(
    # S10.2 / G16.4: type-args / extends / with / implements; abstract/interface/…
    r"^(?:(?:abstract|base|interface|final|sealed|mixin)\s+)*class\s+(\w+)"
    r"(?:\s*<[^;{}]+?>)?"
    r"(?:\s+extends\s+[\w<>,\s\?]+)?"
    r"(?:\s+with\s+[\w<>,\s\?]+)?"
    r"(?:\s+implements\s+[\w<>,\s\?]+)?\s*\{",
    re.MULTILINE,
)
_EXTENSION_RE = re.compile(
    r"^extension\s+(\w+)(?:\s+on\s+[^{]+)?\s*\{",
    re.MULTILINE,
)
_MIXIN_RE = re.compile(
    r"^mixin\s+(\w+)(?:\s+on\s+[^{]+)?\s*\{",
    re.MULTILINE,
)
_METHOD_RE = re.compile(
    r"^(?P<indent>\s*)(?:static\s+)?"
    r"(?:"
    r"(?:(?P<get_ret>[\w<>,\s\?]+?)\s+)?get\s+(?P<get_name>\w+)\s*(?P<get_body>=>|\{)"
    r"|"
    r"set\s+(?P<set_name>\w+)\s*\("
    r"|"
    r"(?:(?P<op_ret>[\w<>,\s\?]+?)\s+)?operator\s+(?P<op_name>[^\s(]+)\s*\("
    r"|"
    r"factory\s+(?P<factory_cls>\w+)(?:\.(?P<factory_name>\w+))?\s*\("
    r"|"
    r"(?P<ctor_cls>\w+)\.(?P<ctor_name>\w+)\s*\("
    r"|"
    r"(?:(?P<ret>[\w<>,\s\?]+?)\s+)?(?P<name>\w+)(?:\s*<[^;{}]+?>)?\s*\("
    r")",
    re.MULTILINE,
)
# Ret type must NOT include unbounded \s (masked class bodies are space/filled;
# [\w<>,\s?]+? over 10k+ spaces → catastrophic backtracking). Same fix as
# stage_linker_new_sources._TOPLEVEL_FN_RE.
_TOPLEVEL_FN_RE = re.compile(
    # Avoid possessive *+ (needs Python 3.11+); keep 3.9-safe.
    r"^(?:(?P<ret>[A-Za-z_][\w]*(?:\s*<[^;{}\n]+?>)?(?:\s*\?)?)\s+)?"
    r"(?P<name>[A-Za-z_]\w*)(?:\s*<[^;{}\n]+?>)?\s*\(",
    re.MULTILINE,
)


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
    raise SystemExit("unbalanced braces")


def _method_end(body: str, start: int, m: re.Match[str]) -> int:
    rest = body[start:]
    get_body = m.groupdict().get("get_body")
    if get_body == "=>":
        return start + rest.find(";") + 1
    if get_body == "{":
        return start + _brace_end(rest, rest.find("{"))
    if (
        m.groupdict().get("name")
        or m.groupdict().get("set_name")
        or m.groupdict().get("op_name")
        or m.groupdict().get("factory_cls")
        or m.groupdict().get("ctor_cls")
    ):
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
        # Optional `async` before `=>` / `{` (S8.5 Future methods).
        if after.startswith("async"):
            rest2 = after[5:].lstrip()
            skipped += len(after) - len(rest2)
            after = rest2
        if after.startswith("=>"):
            return start + i + skipped + after.find(";") + 1
        if after.startswith(";"):
            return start + i + skipped + 1
        # Redirecting factory: `factory Foo.bar() = Foo._target;`
        if after.startswith("="):
            semi = after.find(";")
            if semi < 0:
                raise SystemExit("redirecting factory missing ';'")
            return start + i + skipped + semi + 1
        return start + i + skipped + _brace_end(after, after.find("{"))
    brace = rest.find("{")
    return start + _brace_end(rest, brace)


def _method_key(m: re.Match[str], *, class_name: str | None = None) -> str:
    if m.groupdict().get("get_name"):
        return f"get:{m.group('get_name')}"
    if m.groupdict().get("set_name"):
        return f"set:{m.group('set_name')}"
    if m.groupdict().get("op_name"):
        return m.group("op_name")
    if m.groupdict().get("factory_cls"):
        # Match gen_snapshot / Linker id: `…|MakeBox|new MakeBox.make`
        cls = m.group("factory_cls")
        named = m.group("factory_name")
        return f"new {cls}.{named}" if named else f"new {cls}."
    if m.groupdict().get("ctor_cls"):
        return f"new {m.group('ctor_cls')}.{m.group('ctor_name')}"
    name = m.group("name")
    # Bare default generative ctor `Foo(` → sizes id `new Foo.` (S9.0).
    if class_name and name == class_name:
        return f"new {class_name}."
    return name


def _hash_src(src: str) -> str:
    return f"sha256:{hashlib.sha256(src.encode('utf-8')).hexdigest()}"


def _hash_type_body(
    library_uri: str,
    owner: str,
    body: str,
    *,
    extension: bool = False,
    allow_default_ctor: bool = True,
) -> dict[str, str]:
    """Hash members. Extensions lower to empty class + `Ext|method` in AOT sizes."""
    out: dict[str, str] = {}
    # Only classes get bare default generative `new Owner.` (S9.0).
    ctor_owner = owner if (allow_default_ctor and not extension) else None
    for m in _METHOD_RE.finditer(body):
        indent = m.group("indent") or ""
        spaces = len(indent.replace("\n", "").expandtabs(2))
        if spaces > 2:
            continue
        key = _method_key(m, class_name=ctor_owner)
        mend = _method_end(body, m.start(), m)
        src = body[m.start() : mend].strip()
        if extension:
            # Match gen_snapshot: c='' n='PriceTag|stamped' → id lib||PriceTag|stamped
            out[f"{library_uri}||{owner}|{key}"] = _hash_src(src)
        else:
            out[f"{library_uri}|{owner}|{key}"] = _hash_src(src)
    return out


def hash_file(path: Path, library_uri: str) -> dict[str, str]:
    text = path.read_text(encoding="utf-8", errors="replace")
    out: dict[str, str] = {}
    for cm in _CLASS_RE.finditer(text):
        owner = cm.group(1)
        end = _brace_end(text, cm.end() - 1)
        block = text[cm.start() : end]
        open_b = block.find("{")
        close_b = block.rfind("}")
        body = block[open_b + 1 : close_b]
        out.update(_hash_type_body(library_uri, owner, body))
    for cm in _EXTENSION_RE.finditer(text):
        owner = cm.group(1)
        end = _brace_end(text, cm.end() - 1)
        block = text[cm.start() : end]
        open_b = block.find("{")
        close_b = block.rfind("}")
        body = block[open_b + 1 : close_b]
        out.update(_hash_type_body(library_uri, owner, body, extension=True))
    for cm in _MIXIN_RE.finditer(text):
        owner = cm.group(1)
        end = _brace_end(text, cm.end() - 1)
        block = text[cm.start() : end]
        open_b = block.find("{")
        close_b = block.rfind("}")
        body = block[open_b + 1 : close_b]
        # Mixin methods lower like ordinary class members (c=BadgeMix n=badge).
        # Mixins have no generative ctor — do not remap name==owner to `new Owner.`.
        out.update(
            _hash_type_body(library_uri, owner, body, allow_default_ctor=False)
        )

    # Library-level functions (S8.0): mask class/extension/mixin bodies then hash top-level.
    # Use '#' filler (not space) so _TOPLEVEL_FN_RE never scans huge \s runs.
    masked = list(text)
    for rx in (_CLASS_RE, _EXTENSION_RE, _MIXIN_RE):
        for cm in rx.finditer(text):
            end = _brace_end(text, cm.end() - 1)
            for i in range(cm.start(), end):
                masked[i] = "\n" if text[i] == "\n" else "#"
    flat = "".join(masked)
    for m in _TOPLEVEL_FN_RE.finditer(flat):
        name = m.group("name")
        if name in {"if", "for", "while", "switch", "catch", "get", "set", "main"}:
            continue
        line_start = flat.rfind("\n", 0, m.start()) + 1
        line = flat[line_start : flat.find("\n", m.start())]
        if line.lstrip().startswith(
            ("import ", "export ", "part ", "typedef ", "class ", "enum ", "mixin ", "extension ")
        ):
            continue
        mend = _method_end(text, m.start(), m)
        src = text[m.start() : mend].strip()
        fid = f"{library_uri}||{name}"
        out[fid] = _hash_src(src)
    return out


def main() -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--host", type=Path, required=True, help="host package root")
    ap.add_argument("--host-name", default="hotfix_user_demo")
    ap.add_argument("--cart", type=Path, help="feature_cart package root")
    ap.add_argument("--out", type=Path, required=True)
    args = ap.parse_args()

    # Only hash libraries that participate in the demo patch surface.
    # Full-tree walk breaks on complex main.dart (strings/braces); gen_snapshot
    # content-hash remains the long-term fix for isize gaps.
    host_files = (
        "animal.dart",
        "api.dart",
        "promo.dart",
        "catalog.dart",
        "missed.dart",
        "state_box.dart",
        "top_banner.dart",  # S8.0
        "label_box.dart",  # S8.1
        "tag_pair.dart",  # S8.2
        "price_tag.dart",  # S8.3
        "badge_mix.dart",  # S8.4
        "async_box.dart",  # S8.5
        "make_box.dart",  # S8.6
        "ctor_box.dart",  # S8.7 named generative ctor
        "default_box.dart",  # S9.0 bare default generative ctor
        "closure_box.dart",  # S9.1 closure / named local
        "redirect_box.dart",  # S9.2 redirecting factory
        "retarget_box.dart",  # G17.2 redirecting factory pure `=` retarget
        "tear_box.dart",  # S9.3 tear-off rebind
        "wide_box.dart",  # S9.4 / S9.4c / G18.1 / G18.2 / N05 stack_slots
        "reserve_box.dart",  # S13 reserved slot
        "cid_slot.dart",  # S14 reserved CID slot
        "cid_gate.dart",  # G16.3 call gate for patch-added NewCidBox
        "cid_burst_gate.dart",  # N02 multi-CID burst gate
        "virt_gate.dart",  # N03 unreserved virt gate + VirtHost
        "field_gate.dart",  # N04 unreserved field gate + FieldHost
        "anon_solo_gate.dart",  # N06 nested anon → parent fold
        "iface_gate.dart",  # G16.4 interface gate + BaseIfaceBox
        "gen_box.dart",  # S10.2 generic class
        "const_copy.dart",  # S10.3 non-const copy
        "tfa_fold_box.dart",  # Z04 cross-fn TFA fold adversarial
        "page_state_box.dart",  # Z11 State.build / WidgetsBinding post-frame
    )
    fp: dict[str, str] = {}
    host_lib = args.host / "lib"
    for name in host_files:
        dart = host_lib / name
        if not dart.exists():
            continue
        uri = f"package:{args.host_name}/{name}"
        fp.update(hash_file(dart, uri))
    if args.cart:
        cart_dart = args.cart / "lib" / "cart.dart"
        if cart_dart.exists():
            fp.update(hash_file(cart_dart, "package:feature_cart/cart.dart"))

    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(fp, indent=2, sort_keys=True) + "\n", encoding="utf-8")
    print(f"wrote {args.out} methods={len(fp)}")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
