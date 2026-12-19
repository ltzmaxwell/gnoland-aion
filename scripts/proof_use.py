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


def _parse_imports(root, pkg_dir, raw):
    """Extract per-file import aliases -> normalized repo-relative pkg dir."""
    imports = {}
    # Strip only comments (keep string literals for import paths).
    no_comments = re.sub(r"/\*.*?\*/", "", raw, flags=re.S)
    no_comments = re.sub(r"//[^\n]*", "", no_comments)
    for m in re.finditer(
        r'(?m)^\s*import\s+(?:([A-Za-z_][A-Za-z0-9_]*)\s+)?"([^"]+)"', no_comments
    ):
        alias, path = m.group(1), m.group(2)
        imp_dir = _resolve_import(root, pkg_dir, path)
        if imp_dir:
            imports[alias if alias else os.path.basename(imp_dir)] = imp_dir
    for m in re.finditer(r"(?ms)^\s*import\s*\((.*?)\)", no_comments):
        for m2 in re.finditer(
            r'(?m)^\s*(?:([A-Za-z_][A-Za-z0-9_]*)\s+)?"([^"]+)"', m.group(1)
        ):
            alias, path = m2.group(1), m2.group(2)
            imp_dir = _resolve_import(root, pkg_dir, path)
            if imp_dir:
                imports[alias if alias else os.path.basename(imp_dir)] = imp_dir
    return imports


def _extract_recv_type(recv_text):
    """Return receiver base type name from `(r Ref[Foo])` or `(r Foo)`."""
    tokens = re.findall(r"[A-Za-z_][A-Za-z0-9_]*", recv_text)
    if not tokens:
        return None
    if tokens[-1] in ("Ref", "mut") and len(tokens) >= 2:
        return tokens[-2]
    return tokens[-1]


def _at_line_start(text, idx):
    k = idx - 1
    while k >= 0 and text[k] != "\n":
        if not text[k].isspace():
            return False
        k -= 1
    return True


def parse_file_funcs(raw):
    """Parse top-level func definitions; return list of (fn_key, bare_name, body)."""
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
        elif (
            depth == 0
            and clean[i : i + 4] == "func"
            and _at_line_start(clean, i)
            and (i + 4 < n and (clean[i + 4].isspace() or clean[i + 4] == "("))
        ):
            j = i + 4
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
                i += 4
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
        # pkg_dir -> {"pkg_name": str, "funcs": {fn_key: [(imports, body), ...]},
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
            imports = _parse_imports(self.root, norm_dir, raw)
            for fn_key, bare, body in parse_file_funcs(raw):
                funcs.setdefault(fn_key, []).append((imports, body))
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
        for imports, body in info["funcs"].get(fn_key, ()):
            # Qualified calls: alias.fn( or recv.Method(
            for m in re.finditer(
                r"\b([A-Za-z_][A-Za-z0-9_]*)\s*\.\s*([A-Za-z_][A-Za-z0-9_]*)\s*\(",
                body,
            ):
                lhs, callee = m.group(1), m.group(2)
                if lhs in imports:
                    td = imports[lhs]
                    tinfo = pkg_map.get(td)
                    if tinfo and callee in tinfo["funcs"]:
                        out.append((td, callee))
                else:
                    # Same-package or imported-package receiver method call.
                    for mk in info["methods_by_bare"].get(callee, ()):
                        out.append((pkg_dir, mk))
                    for td in imports.values():
                        tinfo = pkg_map.get(td)
                        if tinfo:
                            for mk in tinfo["methods_by_bare"].get(callee, ()):
                                out.append((td, mk))
            # Unqualified calls within the same package only.
            for m in re.finditer(r"(?<!\.)\b([A-Za-z_][A-Za-z0-9_]*)\s*\(", body):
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

        # Check all in-repo package dirs (including dead facades if inspected directly).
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
        # Prefer exact basename/prefix hint when multiple packages share pkg_name.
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
    """Verify parser hazards, dead-cluster, runner-only, and strict failure."""
    with tempfile.TemporaryDirectory(prefix="proof_use_test_") as td:
        def write(rel, content):
            p = os.path.join(td, rel)
            os.makedirs(os.path.dirname(p), exist_ok=True)
            with open(p, "w") as fh:
                fh.write(content)

        write(
            "apps/gnoland/main.ao",
            'package main\nimport "../../packages/a"\nfunc main() { a.live_entry() }\n',
        )
        write(
            "apps/gnovm-runner/main.ao",
            'package main\nimport "../../packages/a"\nfunc main() { a.runner_only_fn() }\n',
        )
        # Exercises char literals '{'/'}', backtick string, comments, multiline sig,
        # receiver method, contract-header call, dead cluster, runner-only, 0-callers.
        write(
            "packages/a/a.ao",
            """package a
type Box struct { v i64 }
type Cb func(x i64) i64

func live_entry() i64 {
    c1 := '{'
    c2 := '}'
    s1 := `}` + "}"
    // fake_comment_call()
    /* fake_block_call() */
    _ = c1 + c2
    _ = s1
    var b Box = Box{v: 1}
    return b.live_method(1) + live_helper(2)
}

func (b Box) live_method(
    x i64,
) i64
    requires contract_only_fn(x) == 1
{
    return b.v + x
}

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
            "package b\nfunc live_helper(x i64) i64 { return x }\n",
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
                            "live_helper",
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
                        "proven_fns": ["live_entry", "Box.live_method", "live_helper"]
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
                    "trust_summary": {"proven_fns": ["live_helper"]},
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
            "contract_only_fn": "0-callers",
            "runner_only_fn": "runner-only",
            "cluster_a": "dead-cluster",
            "cluster_b": "dead-cluster",
            "zero_caller_fn": "0-callers",
            "deleted_stale_fn": "missing-from-source",
        }
        assert ra["reachable_fns"] == 3, f"expected 3 reachable in a, got {ra}"
        assert got_a == want_a, f"expected {want_a}, got {got_a}"

        ra_ok = analyze_cert(g, cert_a_ok, cli_r, run_r)
        assert ra_ok["reachable_fns"] == 3 and not ra_ok["unreachable"], f"clean cert failed: {ra_ok}"

        rb = analyze_cert(g, cert_b, cli_r, run_r)
        assert rb["reachable_fns"] == 0 and dict(rb["unreachable"]) == {
            "live_helper": "0-callers"
        }, f"cross-package collision leaked: {rb}"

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
            print(f"  ERROR: certificate status is '{res['status']}', expected 'proven'", file=sys.stderr)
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
