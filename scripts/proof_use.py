#!/usr/bin/env python3
"""Package-aware transitive reachability check for certified proved functions.

Roots strictly at production CLI entrypoints (apps/gnoland, apps/gnokey,
apps/gnoweb), excluding tests, non-production runners/simulators, and dead
legacy facades.

usage: proof_use.py [--list] [--strict] [--self-test] <package cert.json>...
"""
from collections import deque
import json
import os
import re
import sys
import tempfile

DEFAULT_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

CLI_ROOTS = (
    ("apps/gnoland", "main"),
    ("apps/gnokey", "main"),
    ("apps/gnoweb", "main"),
)
RUNNER_ROOTS = (
    ("apps/gnovm-runner", "main"),
    ("apps/tm2-sim", "main"),
    ("apps/tm2-chaos", "main"),
)
EXCLUDED_RUNNER_DIRS = {d for d, _ in RUNNER_ROOTS}
DEAD_FACADE_FILES = {
    "packages/aionland/sdk.ao",
}
DEAD_FACADE_DIRS = {
    "packages/tm2",
}


def strip_comments_preserve_strings(src):
    """Single-pass stripper removing // and /* */ while preserving literals."""
    out = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            i += 2
            while i < n and src[i] != "\n":
                i += 1
            continue
        if c == "/" and i + 1 < n and src[i + 1] == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                if src[i] == "\n":
                    out.append("\n")
                i += 1
            i += 2
            continue
        if c == "`":
            out.append(c)
            i += 1
            while i < n and src[i] != "`":
                out.append(src[i])
                i += 1
            if i < n:
                out.append(src[i])
                i += 1
            continue
        if c == '"' or c == "'":
            q = c
            out.append(c)
            i += 1
            while i < n and src[i] != q:
                if src[i] == "\\" and i + 1 < n:
                    out.append(src[i])
                    out.append(src[i + 1])
                    i += 2
                else:
                    out.append(src[i])
                    i += 1
            if i < n:
                out.append(src[i])
                i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def strip_comments_and_literals(src):
    """Strip //, /* */, `...`, "...", and '...' while preserving newlines."""
    out = []
    i = 0
    n = len(src)
    while i < n:
        c = src[i]
        if c == "/" and i + 1 < n and src[i + 1] == "/":
            i += 2
            while i < n and src[i] != "\n":
                i += 1
            continue
        if c == "/" and i + 1 < n and src[i + 1] == "*":
            i += 2
            while i + 1 < n and not (src[i] == "*" and src[i + 1] == "/"):
                if src[i] == "\n":
                    out.append("\n")
                i += 1
            i += 2
            continue
        if c == "`":
            i += 1
            out.append(" ")
            while i < n and src[i] != "`":
                if src[i] == "\n":
                    out.append("\n")
                i += 1
            i += 1
            continue
        if c == '"':
            i += 1
            out.append(" ")
            while i < n and src[i] != '"':
                if src[i] == "\\" and i + 1 < n:
                    if src[i + 1] == "\n":
                        out.append("\n")
                    i += 2
                else:
                    if src[i] == "\n":
                        out.append("\n")
                    i += 1
            i += 1
            continue
        if c == "'":
            i += 1
            out.append(" ")
            while i < n and src[i] != "'":
                if src[i] == "\\" and i + 1 < n:
                    i += 2
                else:
                    i += 1
            i += 1
            continue
        out.append(c)
        i += 1
    return "".join(out)


def _resolve_import(root, pkg_dir, imp_path):
    if imp_path.startswith("."):
        cand = os.path.normpath(os.path.join(pkg_dir, imp_path))
        if os.path.isdir(os.path.join(root, cand)):
            return cand
    return None


def _dir_pkg_name(root, imp_dir):
    abs_dir = os.path.join(root, imp_dir)
    for fn in sorted(os.listdir(abs_dir)):
        if fn.endswith(".ao") and not fn.endswith("_test.ao"):
            with open(os.path.join(abs_dir, fn), errors="ignore") as fh:
                m = re.search(r"(?m)^\s*package\s+([A-Za-z_][A-Za-z0-9_]*)", fh.read())
                if m:
                    return m.group(1)
    return os.path.basename(imp_dir)


def _parse_imports(root, pkg_dir, raw):
    """Extract per-file local imports (alias -> pkg_dir) and external aliases."""
    imports = {}
    ext_imports = set()
    no_comments = strip_comments_preserve_strings(raw)

    def _record(alias, path):
        imp_dir = _resolve_import(root, pkg_dir, path)
        if imp_dir:
            key = alias if alias else _dir_pkg_name(root, imp_dir)
            imports[key] = imp_dir
        else:
            ext_alias = alias if alias else path.rstrip("/").split("/")[-1]
            if ext_alias:
                ext_imports.add(ext_alias)

    for m in re.finditer(
        r'(?m)^\s*import\s+(?:([A-Za-z_][A-Za-z0-9_]*)\s+)?"([^"]+)"', no_comments
    ):
        _record(m.group(1), m.group(2))
    for m in re.finditer(r"(?ms)^\s*import\s*\((.*?)\)", no_comments):
        for m2 in re.finditer(
            r'(?m)^\s*(?:([A-Za-z_][A-Za-z0-9_]*)\s+)?"([^"]+)"', m.group(1)
        ):
            _record(m2.group(1), m2.group(2))
    return imports, ext_imports


def _extract_recv_type(recv_text):
    """Format receiver type matching aionc parser.go (`Ref_<T>` or `<T>`)."""
    s = recv_text.strip()
    m = re.match(r"^mut\s+(.+)$", s, flags=re.S)
    if m:
        s = m.group(1).strip()
    # Strip receiver name plus optional `mut` / `:` (parser.go:644-655).
    m_name = re.match(
        r"^[A-Za-z_][A-Za-z0-9_]*(?:\s+mut\b)?\s*:?\s*(.+)$", s, flags=re.S
    )
    if m_name and m_name.group(1) and not m_name.group(1).startswith("["):
        ty = m_name.group(1).strip()
    else:
        ty = s
    m_mut2 = re.match(r"^mut\s+(.+)$", ty, flags=re.S)
    if m_mut2:
        ty = m_mut2.group(1).strip()
    m_ref = re.match(r"^Ref\s*\[\s*([A-Za-z_][A-Za-z0-9_]*)", ty)
    if m_ref:
        return "Ref_" + m_ref.group(1)
    m_base = re.match(r"^([A-Za-z_][A-Za-z0-9_]*)", ty)
    return m_base.group(1) if m_base else None


def _at_line_start(text, idx):
    k = idx - 1
    while k >= 0 and text[k] != "\n":
        if not text[k].isspace():
            return False
        k -= 1
    return True


def _is_call_at(body, pos):
    """Return True if `body[pos:]` starts a call `(...)` or generic `[...](...)`."""
    n = len(body)
    j = pos
    while j < n and body[j].isspace():
        j += 1
    if j < n and body[j] == "[":
        depth = 1
        j += 1
        while j < n and depth > 0:
            if body[j] == "[":
                depth += 1
            elif body[j] == "]":
                depth -= 1
            j += 1
        if depth != 0:
            return False
        while j < n and body[j].isspace():
            j += 1
    return j < n and body[j] == "("


def _preceded_by_dot(body, pos):
    """Return True if the nearest non-whitespace char before `pos` is `.`."""
    k = pos - 1
    while k >= 0 and body[k].isspace():
        k -= 1
    return k >= 0 and body[k] == "."


def parse_file_funcs(raw):
    """Parse top-level func/fn definitions; return list of (fn_key, bare, body)."""
    clean = strip_comments_and_literals(raw)
    out = []
    i = 0
    n = len(clean)
    depth = 0
    while i < n:
        c = clean[i]
        if c == "{":
            depth += 1
            i += 1
        elif c == "}":
            depth = max(0, depth - 1)
            i += 1
        elif depth == 0 and _at_line_start(clean, i):
            kw_len = 0
            if (
                clean[i : i + 4] == "func"
                and i + 4 < n
                and (clean[i + 4].isspace() or clean[i + 4] == "(")
            ):
                kw_len = 4
            elif (
                clean[i : i + 2] == "fn"
                and i + 2 < n
                and (clean[i + 2].isspace() or clean[i + 2] == "(")
            ):
                kw_len = 2
            if kw_len == 0:
                i += 1
                continue
            j = i + kw_len
            while j < n and clean[j].isspace():
                j += 1
            recv_type = None
            if j < n and clean[j] == "(":
                r_start = j + 1
                pdepth = 1
                j += 1
                while j < n and pdepth > 0:
                    if clean[j] == "(":
                        pdepth += 1
                    elif clean[j] == ")":
                        pdepth -= 1
                    j += 1
                recv_type = _extract_recv_type(clean[r_start : j - 1])
                while j < n and clean[j].isspace():
                    j += 1
            m_name = re.match(r"[A-Za-z_][A-Za-z0-9_]*", clean[j:])
            if not m_name:
                i += kw_len
                continue
            fname = m_name.group(0)
            j += len(fname)
            while j < n and clean[j] != "{":
                j += 1
            if j >= n:
                break
            body_start = j + 1
            bdepth = 1
            j += 1
            while j < n and bdepth > 0:
                if clean[j] == "{":
                    bdepth += 1
                elif clean[j] == "}":
                    bdepth -= 1
                j += 1
            body = clean[body_start : j - 1]
            fn_key = f"{recv_type}.{fname}" if recv_type else fname
            out.append((fn_key, fname, body))
            i = j
        else:
            i += 1
    return out


class RepoGraph:
    def __init__(self, root):
        self.root = root
        # pkg_dir -> {"pkg_name": str,
        #             "funcs": {fn_key: [(imports, ext_imports, body), ...]},
        #             "methods_by_bare": {bare: [fn_key, ...]}}
        self.pkgs = {}
        self.runner_pkgs = {}
        self._load()

    def _load_dir(self, norm_dir, target, exclude_dead_facades):
        abs_dir = os.path.join(self.root, norm_dir)
        pkg_name = None
        funcs = {}
        methods_by_bare = {}
        for fn in sorted(os.listdir(abs_dir)):
            if not fn.endswith(".ao") or fn.endswith("_test.ao"):
                continue
            rel = os.path.normpath(os.path.join(norm_dir, fn))
            if exclude_dead_facades and (
                rel in DEAD_FACADE_FILES or norm_dir in DEAD_FACADE_DIRS
            ):
                continue
            with open(os.path.join(self.root, rel), errors="ignore") as fh:
                raw = fh.read()
            m_pkg = re.search(r"(?m)^\s*package\s+([A-Za-z_][A-Za-z0-9_]*)", raw)
            if m_pkg:
                pkg_name = m_pkg.group(1)
            imports, ext_imports = _parse_imports(self.root, norm_dir, raw)
            for fn_key, bare, body in parse_file_funcs(raw):
                funcs.setdefault(fn_key, []).append((imports, ext_imports, body))
                if "." in fn_key:
                    methods_by_bare.setdefault(bare, [])
                    if fn_key not in methods_by_bare[bare]:
                        methods_by_bare[bare].append(fn_key)
        if funcs or pkg_name:
            target[norm_dir] = {
                "pkg_name": pkg_name or os.path.basename(norm_dir),
                "funcs": funcs,
                "methods_by_bare": methods_by_bare,
            }

    def _load(self):
        for base in ("apps", "packages"):
            base_abs = os.path.join(self.root, base)
            if not os.path.isdir(base_abs):
                continue
            for dirpath, _, filenames in os.walk(base_abs):
                norm = os.path.normpath(os.path.relpath(dirpath, self.root))
                if not any(
                    f.endswith(".ao") and not f.endswith("_test.ao") for f in filenames
                ):
                    continue
                if norm in EXCLUDED_RUNNER_DIRS:
                    self._load_dir(norm, self.runner_pkgs, exclude_dead_facades=False)
                else:
                    self._load_dir(norm, self.pkgs, exclude_dead_facades=True)

    def _callees_of(self, pkg_map, pkg_dir, fn_key):
        info = pkg_map.get(pkg_dir)
        if not info:
            return []
        out = []
        for imports, ext_imports, body in info["funcs"].get(fn_key, ()):
            # Qualified calls: alias.fn(...), alias.fn[T](...), or recv.Method(...)
            for m in re.finditer(
                r"\b([A-Za-z_][A-Za-z0-9_]*)\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)\b",
                body,
            ):
                if not _is_call_at(body, m.end()):
                    continue
                lhs, callee = m.group(1), m.group(2)
                if lhs in imports:
                    td = imports[lhs]
                    tinfo = pkg_map.get(td)
                    if tinfo and callee in tinfo["funcs"]:
                        out.append((td, callee))
                elif lhs in ext_imports:
                    # External/stdlib import call: never treat as local method call.
                    continue
                else:
                    for mk in info["methods_by_bare"].get(callee, ()):
                        out.append((pkg_dir, mk))
                    for td in imports.values():
                        tinfo = pkg_map.get(td)
                        if tinfo:
                            for mk in tinfo["methods_by_bare"].get(callee, ()):
                                out.append((td, mk))
            # Unqualified calls within the same package only (skip anything after `.`).
            for m in re.finditer(r"\b([A-Za-z_][A-Za-z0-9_]*)\b", body):
                if _preceded_by_dot(body, m.start()):
                    continue
                if not _is_call_at(body, m.end()):
                    continue
                callee = m.group(1)
                if callee in info["funcs"]:
                    out.append((pkg_dir, callee))
        return out

    def bfs(self, roots, include_runners=False):
        pkg_map = dict(self.pkgs)
        if include_runners:
            pkg_map.update(self.runner_pkgs)
        visited = set()
        q = deque()
        for r in roots:
            info = pkg_map.get(r[0])
            if info and r[1] in info["funcs"]:
                visited.add(r)
                q.append(r)
        while q:
            d, fn = q.popleft()
            for nxt in self._callees_of(pkg_map, d, fn):
                if nxt not in visited:
                    visited.add(nxt)
                    q.append(nxt)
        return visited

    def non_self_callers(self, target_dir):
        """Return set of fn_keys in target_dir called by any non-self production func."""
        called = set()
        for d, info in self.pkgs.items():
            for fn_key in info["funcs"]:
                for cd, cfn in self._callees_of(self.pkgs, d, fn_key):
                    if cd == target_dir and not (d == target_dir and fn_key == cfn):
                        called.add(cfn)
        return called

    def resolve_cert_pkg(self, cert_path, cert_data):
        """Map a cert JSON to its in-repo package directory, or None if external."""
        pkg_name = cert_data.get("package", "")
        ts = cert_data.get("trust_summary", {})
        proven = set(ts.get("proven_fns", []))
        all_cert_fns = proven | set(ts.get("runtime_checked_fns", []))

        candidates = []
        all_dirs = dict(self.pkgs)
        for fd in DEAD_FACADE_DIRS:
            if os.path.isdir(os.path.join(self.root, fd)):
                self._load_dir(fd, all_dirs, exclude_dead_facades=False)
        for ff in DEAD_FACADE_FILES:
            fd = os.path.dirname(ff)
            if os.path.isfile(os.path.join(self.root, ff)) and fd not in all_dirs:
                self._load_dir(fd, all_dirs, exclude_dead_facades=False)

        for d, info in sorted(all_dirs.items()):
            if not d.startswith("packages/"):
                continue
            if info["pkg_name"] != pkg_name:
                continue
            defined = set(info["funcs"].keys())
            overlap = len(all_cert_fns & defined)
            if all_cert_fns and overlap * 2 < len(all_cert_fns):
                continue
            candidates.append((overlap, d))

        if not candidates:
            return None
        bn = os.path.basename(cert_path)
        for _, d in candidates:
            if bn == "gnovm.cert.json" and d == "packages/gnovm":
                return d
            if bn == "tm2.cert.json" and d == "packages/tm2":
                return d
            if bn == "aionland.cert.json" and d == "packages/aionland":
                return d
            if bn.startswith("tm2_") and d.startswith("packages/tm2/"):
                return d
            if bn.startswith("al_") and d.startswith("packages/aionland/"):
                return d
        candidates.sort(key=lambda x: (-x[0], x[1]))
        return candidates[0][1]


def analyze_cert(graph, cert_path, cli_reach, runner_reach):
    with open(cert_path) as fh:
        c = json.load(fh)
    pkg_dir = graph.resolve_cert_pkg(cert_path, c)
    bn = os.path.basename(cert_path)
    fns = sorted(c["trust_summary"]["proven_fns"])
    obls = c.get("obligations", [])
    status = c.get("status", "unknown")
    if pkg_dir is None:
        return {
            "cert": bn,
            "external": True,
            "status": status,
            "package": c.get("package", ""),
            "total_fns": len(fns),
            "total_obls": len(obls),
            "reachable_fns": 0,
            "reachable_obls": 0,
            "unreachable": [],
        }

    pkg_cli = {fn for (d, fn) in cli_reach if d == pkg_dir}
    pkg_runner = {fn for (d, fn) in runner_reach if d == pkg_dir}
    prod_called = graph.non_self_callers(pkg_dir)
    pkg_info = graph.pkgs.get(pkg_dir)
    defined_in_pkg = set(pkg_info["funcs"].keys()) if pkg_info else set()

    unreachable = []
    for fn in fns:
        if fn in pkg_cli:
            continue
        if pkg_info and fn not in defined_in_pkg:
            kind = "missing-from-source"
        elif fn in pkg_runner:
            kind = "runner-only"
        elif fn in prod_called:
            kind = "dead-cluster"
        else:
            kind = "0-callers"
        unreachable.append((fn, kind))

    unreach_set = {fn for fn, _ in unreachable}
    n_unreach_obls = sum(1 for o in obls if o.get("fn") in unreach_set)
    return {
        "cert": bn,
        "external": False,
        "status": status,
        "pkg_dir": pkg_dir,
        "total_fns": len(fns),
        "total_obls": len(obls),
        "reachable_fns": len(fns) - len(unreachable),
        "reachable_obls": len(obls) - n_unreach_obls,
        "unreachable": unreachable,
    }


def run_self_test():
    """Verify parser hazards, A71/A72 edge cases, dead clusters, and strict checks."""
    with tempfile.TemporaryDirectory(prefix="proof_use_test_") as td:
        def write(rel, content):
            p = os.path.join(td, rel)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "w") as fh:
                fh.write(content)

        # Exercises // /* comment before import, stdlib import (A71), generic call (A72).
        write(
            "apps/gnoland/main.ao",
            """package main
// /* line comment containing block opener
import "std/strings"
import "../../packages/a"
/* normal block comment */
func main() {
    _ = strings.trim(" hi ")
    _ = a.live_entry()
    _ = a.wrap[i64](1)
}
""",
        )
        write(
            "apps/gnovm-runner/main.ao",
            'package main\nimport "../../packages/a"\nfunc main() { a.runner_only_fn() }\n',
        )
        # Exercises char literals, backtick strings, multiline sigs, value & Ref[T]
        # receivers, fn keyword, dot+whitespace call (A71), contract-only call,
        # dead method colliding with stdlib strings.trim (A71), dead cluster, 0-callers.
        write(
            "packages/a/a.ao",
            """package a
import "../../packages/b"
type Box struct { v i64 }
type DeadBox struct { v i64 }
type Cb func(x i64) i64

func live_entry() i64 {
    c1 := '{'
    c2 := '}'
    s1 := `}` + "}"
    // fake_comment_call()
    /* fake_block_call() */
    _ = c1 + c2
    _ = s1
    _ = b.
        other_only(1)
    var bx Box = Box{v: 1}
    var rbx Ref[Box] = new(Box{v: 2})
    return (
        bx.live_method(1)
        + bx.live_mut_val_method(1)
        + bx.live_colon_method(1)
        + rbx.live_ref_method(2)
        + rbx.live_mut_ref_method(2)
        + live_helper(2)
        + fn_kw_live(3)
    )
}

func wrap[T](x T) i64 { return live_via_generic() }
fn fn_kw_live(x i64) i64 { return x }
func live_via_generic() i64 { return 1 }

func (bx Box) live_method(
    x i64,
) i64
    requires contract_only_fn(x) == 1
{
    return bx.v + x
}

func (bx mut Box) live_mut_val_method(x i64) i64 { return bx.v + x }
func (bx: Box) live_colon_method(x i64) i64 { return bx.v + x }
func (r Ref[Box]) live_ref_method(x i64) i64 { return r.v + x }
func (r mut Ref[Box]) live_mut_ref_method(x i64) i64 { return r.v + x }
func (d DeadBox) trim(x i64) i64 { return x }
func other_only(x i64) i64 { return x }
func live_helper(x i64) i64 { return x }
func contract_only_fn(x i64) i64 { return 1 }
func runner_only_fn() i64 { return 1 }
func cluster_a() i64 { return cluster_b() }
func cluster_b() i64 { return cluster_a() }
func zero_caller_fn() i64 { return 0 }
""",
        )
        write(
            "packages/b/b.ao",
            "package b\nfunc other_only(x i64) i64 { return x }\nfunc live_helper(x i64) i64 { return x }\n",
        )
        write(
            "packages/a/a_test.ao",
            "package a\nfunc test_x() { _ = zero_caller_fn(); _ = cluster_a() }\n",
        )
        cert_a = os.path.join(td, "a.cert.json")
        with open(cert_a, "w") as fh:
            json.dump(
                {
                    "package": "a",
                    "status": "proven",
                    "trust_summary": {
                        "proven_fns": [
                            "live_entry",
                            "Box.live_method",
                            "Box.live_mut_val_method",
                            "Box.live_colon_method",
                            "Ref_Box.live_ref_method",
                            "Ref_Box.live_mut_ref_method",
                            "live_helper",
                            "fn_kw_live",
                            "live_via_generic",
                            "DeadBox.trim",
                            "other_only",
                            "contract_only_fn",
                            "runner_only_fn",
                            "cluster_a",
                            "cluster_b",
                            "zero_caller_fn",
                            "deleted_stale_fn",
                        ]
                    },
                    "obligations": [],
                },
                fh,
            )
        cert_a_ok = os.path.join(td, "a_ok.cert.json")
        with open(cert_a_ok, "w") as fh:
            json.dump(
                {
                    "package": "a",
                    "status": "proven",
                    "trust_summary": {
                        "proven_fns": [
                            "live_entry",
                            "Box.live_method",
                            "Box.live_mut_val_method",
                            "Box.live_colon_method",
                            "Ref_Box.live_ref_method",
                            "Ref_Box.live_mut_ref_method",
                            "live_helper",
                            "fn_kw_live",
                            "live_via_generic",
                        ]
                    },
                    "obligations": [],
                },
                fh,
            )
        cert_b = os.path.join(td, "b.cert.json")
        with open(cert_b, "w") as fh:
            json.dump(
                {
                    "package": "b",
                    "status": "proven",
                    "trust_summary": {"proven_fns": ["other_only", "live_helper"]},
                    "obligations": [],
                },
                fh,
            )
        cert_ext = os.path.join(td, "ext.cert.json")
        with open(cert_ext, "w") as fh:
            json.dump(
                {
                    "package": "extpkg",
                    "status": "proven",
                    "trust_summary": {"proven_fns": ["foo"]},
                    "obligations": [],
                },
                fh,
            )

        g = RepoGraph(td)
        cli_r = g.bfs(CLI_ROOTS, include_runners=False)
        run_r = g.bfs(RUNNER_ROOTS, include_runners=True)

        ra = analyze_cert(g, cert_a, cli_r, run_r)
        got_a = dict(ra["unreachable"])
        want_a = {
            "DeadBox.trim": "0-callers",
            "other_only": "0-callers",
            "contract_only_fn": "0-callers",
            "runner_only_fn": "runner-only",
            "cluster_a": "dead-cluster",
            "cluster_b": "dead-cluster",
            "zero_caller_fn": "0-callers",
            "deleted_stale_fn": "missing-from-source",
        }
        assert ra["reachable_fns"] == 9, f"expected 9 reachable in a, got {ra}"
        assert got_a == want_a, f"expected {want_a}, got {got_a}"

        ra_ok = analyze_cert(g, cert_a_ok, cli_r, run_r)
        assert ra_ok["reachable_fns"] == 9 and not ra_ok["unreachable"], (
            f"clean cert failed: {ra_ok}"
        )

        rb = analyze_cert(g, cert_b, cli_r, run_r)
        assert rb["reachable_fns"] == 1 and dict(rb["unreachable"]) == {
            "live_helper": "0-callers"
        }, f"cross-package or dot-newline bug: {rb}"

        rext = analyze_cert(g, cert_ext, cli_r, run_r)
        assert rext["external"] is True, f"external cert misclassified: {rext}"

    print("PROOF_USE_SELF_TEST_PASS")
    return 0


def main(argv):
    args = argv[1:]
    show_list = "--list" in args
    strict = "--strict" in args
    self_test = "--self-test" in args
    certs = [a for a in args if not a.startswith("--")]

    if self_test:
        rc = run_self_test()
        if not certs:
            return rc

    if not certs:
        print(
            "usage: proof_use.py [--list] [--strict] [--self-test] <cert.json>...",
            file=sys.stderr,
        )
        return 2

    graph = RepoGraph(DEFAULT_ROOT)
    cli_reach = graph.bfs(CLI_ROOTS, include_runners=False)
    runner_reach = graph.bfs(RUNNER_ROOTS, include_runners=True)

    failed = False
    for cert_path in certs:
        if not os.path.isfile(cert_path):
            print(f"ERROR: certificate not found: {cert_path}", file=sys.stderr)
            return 2
        res = analyze_cert(graph, cert_path, cli_reach, runner_reach)
        if res["external"]:
            print(
                f"{res['cert']}: external package '{res['package']}' "
                f"({res['total_fns']} proved functions, {res['total_obls']} obligations; "
                f"outside aion.land CLI-root scope)"
            )
            if strict:
                failed = True
            continue
        print(
            f"{res['cert']} ({res['pkg_dir']}): {res['reachable_fns']} of "
            f"{res['total_fns']} proved functions reachable from CLI mains "
            f"({res['reachable_obls']} of {res['total_obls']} obligations)"
        )
        if strict and res["status"] != "proven":
            print(
                f"  ERROR: certificate status is '{res['status']}', expected 'proven'",
                file=sys.stderr,
            )
            failed = True
        if res["unreachable"]:
            if show_list or strict:
                for fn, kind in res["unreachable"]:
                    print(f"  unreachable [{kind}]: {fn}")
            if strict:
                failed = True
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
