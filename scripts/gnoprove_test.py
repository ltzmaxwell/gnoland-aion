#!/usr/bin/env python3
"""Check `gnovm prove` verdicts against contracts whose truth is known.

Each FALSE case names a call that breaks its own @ensures when run; a verdict of
"proven" for any of them is a soundness bug. usage: gnoprove_test.py [gnovm binary]
"""
import os, re, subprocess, sys, tempfile

ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
GNOVM = os.path.abspath(sys.argv[1] if len(sys.argv) > 1 else os.path.join(ROOT, "bin", "gnovm"))
MAX = 9223372036854775807

# name, declarations, violating call, result it prints
FALSE = [
    ("uint_underflow", "// @requires amt >= 0\n// @ensures result <= bal\nfunc F(bal uint64, amt uint64) uint64 { return bal - amt }", "F(1, 2)", "18446744073709551615"),
    ("uint8_wrap", "// @ensures result > x\nfunc F(x uint8) uint8 { return x + 1 }", "F(255)", "0"),
    ("int_wrap", "// @requires a >= 0\n// @requires b >= 0\n// @ensures result >= a\nfunc F(a int, b int) int { return a + b }", f"F({MAX}, 1)", str(-MAX - 1)),
    ("int8_negate", "// @requires x <= 0\n// @ensures result >= 0\nfunc F(x int8) int8 { return -x }", "F(-128)", "-128"),
    ("int32_scale", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int32) int32 { return x * 2 }", "F(1073741824)", "-2147483648"),
    ("wrapped_local", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int { y := x + 1; return y }", f"F({MAX})", str(-MAX - 1)),
    ("wrapped_incdec", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int { x++; return x }", f"F({MAX})", str(-MAX - 1)),
    ("wrapped_guard", "// @requires x >= 0\n// @ensures result < 0\nfunc F(x int) int { if x+1 > 0 { return -1 }; return x }", f"F({MAX})", str(MAX)),
    ("narrowing", "// @requires x >= 0\n// @ensures result == x\nfunc F(x int) uint8 { return uint8(x) }", "F(256)", "0"),
    ("closure", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int { func() { x = -5 }(); return x }", "F(7)", "-5"),
    ("closure_in_literal", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int { fs := []func(){func() { x = -5 }}; fs[0](); return x }", "F(7)", "-5"),
    ("pointer", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int { p := &x; if x < 0 { return 0 }; *p = -5; return x }", "F(7)", "-5"),
    ("global_by_callee", "var total int = 10\nfunc drain() { total = -1000 }\n// @ensures result >= 0\nfunc F() int { if total < 0 { return 0 }; drain(); return total }", "F()", "-1000"),
    ("float", "// @requires x > 0.0\n// @ensures result >= 1\nfunc F(x float64) float64 { return x }", "F(0.5)", "0.5"),
    ("shadow", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int { if x >= 0 { x := -5; return x }; return 0 }", "F(7)", "-5"),
    ("inner_write", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int { { x = -5 }; return x }", "F(7)", "-5"),
    ("var_group", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int { var (\n\t\ty int = -5\n\t)\n\treturn y }", "F(7)", "-5"),
    ("defer_result", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) (r int) { defer func() { r = -5 }(); return x }", "F(7)", "-5"),
    ("param_rewritten", "// @ensures result == x\nfunc F(x int) int { x = 3; return x }", "F(7)", "3"),
    ("one_path_wrong", "// @requires x >= 0\n// @ensures result >= 1\nfunc F(x int) int { if x > 5 { return x }; return x }", "F(0)", "0"),
    ("big_literal", "// @ensures result <= 5\nfunc F() uint64 { return 18446744073709551615 }", "F()", "18446744073709551615"),
    ("switch_path", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int { switch x { case 7: x = -5 }; return x }", "F(7)", "-5"),
    ("loop", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int { for i := 0; i < 3; i++ { x = x - 5 }; return x }", "F(7)", "-8"),
]

TRUE = [
    ("guarded_sub", "// @ensures result >= 0\n// @ensures result == bal - amt\nfunc F(bal int, amt int) int { if amt < 0 || amt > bal { panic(\"bad\") }; return bal - amt }"),
    ("guarded_add", f"// @ensures result >= a\n// @ensures result == a + b\nfunc F(a int, b int) int {{ if a < 0 || b < 0 || a > {MAX}-b {{ panic(\"overflow\") }}; return a + b }}"),
    ("clamp", "// @ensures result >= 0\n// @ensures result <= 100\nfunc F(x int) int { if x < 0 { return 0 }; if x > 100 { return 100 }; return x }"),
    ("uint_sub", "// @ensures result <= bal\nfunc F(bal uint64, amt uint64) uint64 { if amt > bal { panic(\"short\") }; return bal - amt }"),
    ("uint8_types", "// @requires x >= 0\n// @ensures result <= 255\nfunc F(x uint8) uint8 { return x }"),
    ("uint8_inc", "// @ensures result > x\nfunc F(x uint8) uint8 { if x == 255 { panic(\"full\") }; if x >= 255 { panic(\"full\") }; x += 1; return x }"),
    ("convert", "// @ensures result == x\nfunc F(x uint8) int { y := int(x); return y }"),
    ("next", f"// @ensures result == x + 1\nfunc F(x int) int {{ if x >= {MAX} {{ panic(\"overflow\") }}; return x + 1 }}"),
    ("small_steps", "// @ensures result <= x\nfunc F(x int) int { if x < -100 { panic(\"low\") }; return x - 5 }"),
    ("uint_dec", "// @ensures result < x\nfunc F(x uint) uint { if x < 1 { panic(\"zero\") }; x--; return x }"),
    ("entry_value", "// @ensures result <= x\nfunc F(x int) int { y := x; x = 0; if y > 0 { return 0 }; return y }"),
]

CONDITIONAL = [
    ("requires_only", "// @requires bal >= 0\n// @requires amt >= 0\n// @requires bal >= amt\n// @ensures result >= 0\nfunc F(bal int, amt int) int { return bal - amt }"),
]

REFUSED = [
    ("prover_overflow", f"// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int {{ return x * {MAX} * {MAX} }}"),
    ("overflow_in_clause", f"// @ensures result * {MAX} * {MAX} >= 0\nfunc F(x int) int {{ return 1 }}"),
    ("malformed_ensures", "// @ensures(result >= 0)\nfunc F(x int) int { return 1 }"),
    ("redefined_type", "type uint8 int\n// @ensures result <= 255\nfunc F(x uint8) uint8 { return x }"),
    ("redefined_panic", "func panic(s string) {}\n// @ensures result >= 0\nfunc F(x int) int { if x < 0 { panic(\"no\") }; return x }"),
    ("only_panics", "// @ensures result >= 0\nfunc F(x int) int { panic(\"no\") }"),
    ("param_named_result", "// @requires result >= 5\n// @ensures result >= 5\nfunc F(result int) int { return 1 }"),
]


def run(args, src):
    with tempfile.NamedTemporaryFile("w", suffix=".gno", delete=False) as f:
        f.write(src)
    try:
        p = subprocess.run([GNOVM] + args + [f.name], capture_output=True, text=True, timeout=60)
    finally:
        os.unlink(f.name)
    return p.returncode, p.stdout, p.stderr


def status(src):
    rc, out, err = run(["prove"], src)
    m = re.search(r"^status:\s+(\w+)$", out, re.M)
    return (m.group(1) if m else f"CRASH rc={rc} {err.strip()[:120]}"), out


def main():
    bad = []

    def expect(name, src, allowed):
        got, out = status(src)
        if got not in allowed:
            bad.append(f"{name}: got {got}, want {'/'.join(allowed)}\n{out}")

    for name, decl, call, printed in FALSE:
        src = f"// PKGPATH: gno.land/r/test/p\npackage p\n\n{decl}\n\nfunc main() {{\n\tprintln({call})\n}}\n"
        expect(name, src, ["failed"])
        out = run(["run"], src)[1].strip()
        if out != printed:
            bad.append(f"{name}: {call} printed {out!r}, want {printed!r} (the case no longer shows a violation)")
    for group, want in ((TRUE, "proven"), (CONDITIONAL, "conditional"), (REFUSED, "failed")):
        for name, decl in group:
            expect(name, f"package p\n\n{decl}\n", [want])
    total = len(FALSE) + len(TRUE) + len(CONDITIONAL) + len(REFUSED)
    if bad:
        print("\n".join(bad))
        print(f"GNOPROVE_TEST_FAIL {len(bad)} problem(s) in {total} cases")
        return 1
    print(f"GNOPROVE_TEST_PASS {total}/{total} ({len(FALSE)} false contracts refused, {len(TRUE)} true contracts proven)")
    return 0


sys.exit(main())
