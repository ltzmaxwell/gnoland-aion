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
    # P2a gnoprove v2 soundness tests (every P0 counterexample must fail closed!)
    ("loop_shadow_outer", "// @ensures result >= 0\nfunc F(n int) int {\n\tif n < 0 { panic(\"neg\") }\n\tx := 0\n\t// @invariant i >= 0\n\t// @invariant x >= 0\n\tfor i := 0; i < n; i++ {\n\t\tx = -1\n\t\tx := 5\n\t\t_ = x\n\t}\n\treturn x\n}", "F(1)", "-1"),
    ("loop_inv_not_preserved", "// @ensures result >= 0\nfunc F(n int) int {\n\tif n < 0 { panic(\"neg\") }\n\tx := 0\n\t// @invariant i >= 0\n\t// @invariant x >= 0\n\tfor i := 0; i < n; i++ {\n\t\tx = x - 1\n\t}\n\treturn x\n}", "F(1)", "-1"),
    ("loop_uint8_wrap", "// @ensures result >= x\nfunc F(x uint8) uint8 {\n\t// @invariant i >= 0\n\t// @invariant i <= 2\n\t// @invariant x >= 0\n\tfor i := 0; i < 2; i++ {\n\t\tx = x + 1\n\t}\n\treturn x\n}", "F(255)", "1"),
    ("loop_var_unconstrained", "// @requires x >= 0\n// @ensures result >= 0\nfunc F(x int) int {\n\t// @invariant i >= 0\n\t// @invariant i <= 3\n\tfor i := 0; i < 3; i++ {\n\t\tx = x - 5\n\t}\n\treturn x\n}", "F(7)", "-8"),
    ("loop_break_bypass", "// @ensures result >= 0\nfunc F(n int) int {\n\tif n < 0 { panic(\"neg\") }\n\tx := 0\n\t// @invariant i >= 0\n\t// @invariant x >= 0\n\tfor i := 0; i < n; i++ {\n\t\tx = -1\n\t\tbreak\n\t}\n\treturn x\n}", "F(1)", "-1"),
    ("switch_default_first_wrong", "// @ensures result >= 0\nfunc F(x int) int {\n\tswitch x {\n\tdefault:\n\t\treturn 1\n\tcase 7:\n\t\treturn -5\n\t}\n}", "F(7)", "-5"),
    ("switch_conjunction_negate", "// @ensures result <= 0\nfunc F(a int, b int) int {\n\tswitch {\n\tcase a > 0 && b > 0:\n\t\treturn -1\n\tdefault:\n\t\treturn b\n\t}\n}", "F(0, 5)", "5"),
    ("switch_fallthrough", "// @ensures result >= 0\nfunc F(x int) int {\n\tswitch x {\n\tcase 1:\n\t\tfallthrough\n\tdefault:\n\t\treturn -1\n\t}\n}", "F(1)", "-1"),
    ("switch_tagged_default_neg", "// @ensures result >= 0\nfunc F(x int) int {\n\tswitch x {\n\tcase 0:\n\t\treturn 0\n\tdefault:\n\t\treturn x\n\t}\n}", "F(-1)", "-1"),
    ("switch_multi_case_one_bad", "// @ensures result > 0\nfunc F(x int) int {\n\tswitch {\n\tcase x > 0, x < -5:\n\t\treturn x\n\t}\n\treturn 1\n}", "F(-6)", "-6"),
    ("switch_default_mutates_x", "// @ensures result <= 1\nfunc F(x int) int {\n\tswitch {\n\tcase x > 0:\n\t\treturn 1\n\tdefault:\n\t\tx = 5\n\t}\n\treturn x\n}", "F(-1)", "5"),
    ("loop_le_max_wrap", f"// @requires n >= 0\n// @ensures result >= 0\nfunc F(n int) int {{\n\ti := n\n\t// @invariant i >= 0\n\tfor i <= n && i >= 0 {{\n\t\ti++\n\t}}\n\treturn i\n}}", f"F({MAX})", str(-MAX - 1)),
    ("assert_false", "// @ensures result >= 10\nfunc F(x int) int {\n\tif x < 0 { panic(\"neg\") }\n\t// @assert x >= 10\n\treturn x\n}", "F(3)", "3"),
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
    # P2a gnoprove v2 positive proofs: inductive loops, mid-function asserts, tagged & tag-less switches
    ("loop_bounded_sum", "// @ensures result == n\n// @ensures result >= 0\nfunc F(n int) int {\n\tif n < 0 { panic(\"neg\") }\n\tsum := 0\n\t// @invariant i >= 0\n\t// @invariant i <= n\n\t// @invariant sum == i\n\tfor i := 0; i < n; i++ {\n\t\tsum = sum + 1\n\t}\n\t// @assert sum == n\n\treturn sum\n}"),
    ("loop_batch_vault", "// @ensures result >= 0\n// @ensures result <= bal\nfunc F(bal int, n int, amt int) int {\n\tif bal < 0 || n < 0 || amt < 0 { panic(\"neg\") }\n\trem := bal\n\t// @assert rem == bal\n\t// @invariant i >= 0\n\t// @invariant i <= n\n\t// @invariant rem >= 0\n\t// @invariant rem <= bal\n\tfor i := 0; i < n; i++ {\n\t\tif rem < amt { panic(\"low\") }\n\t\trem -= amt\n\t}\n\treturn rem\n}"),
    ("loop_outer_i_preserved", "// @ensures result == 42\nfunc F(n int) int {\n\tif n < 0 { panic(\"neg\") }\n\ti := 42\n\tsum := 0\n\t// @invariant i >= 0\n\t// @invariant i <= n\n\t// @invariant sum == i\n\tfor i := 0; i < n; i++ {\n\t\tsum = sum + 1\n\t}\n\t// @assert i == 42\n\t_ = sum\n\treturn i\n}"),
    ("switch_tagged_tiers", "// @ensures result >= 5\n// @ensures result <= 50\nfunc F(tier int) int {\n\tswitch tier {\n\tcase 0:\n\t\treturn 50\n\tcase 1, 2:\n\t\treturn 25\n\tdefault:\n\t\treturn 5\n\t}\n}"),
    ("switch_tagless_quorum", "// @ensures result >= 0\n// @ensures result <= 2\nfunc F(y int, n int, q int) int {\n\tswitch {\n\tcase y < 0 || n < 0 || q <= 0:\n\t\tpanic(\"bad\")\n\tcase y >= q && y > n:\n\t\treturn 2\n\tcase n >= q:\n\t\treturn 1\n\tdefault:\n\t\treturn 0\n\t}\n}"),
    ("switch_default_first_sound", "// @ensures result >= 0\nfunc F(x int) int {\n\tswitch {\n\tdefault:\n\t\treturn x\n\tcase x < 0:\n\t\treturn 0\n\t}\n}"),
    ("switch_guard_exit", "// @ensures result >= 0\n// @ensures result <= 100\nfunc F(x int) int {\n\tswitch {\n\tcase x < 0:\n\t\tpanic(\"low\")\n\tcase x > 100:\n\t\tpanic(\"high\")\n\t}\n\t// @assert x >= 0 && x <= 100\n\treturn x\n}"),
    ("assert_only_fn", "func F(x int) {\n\tif x < 0 { panic(\"neg\") }\n\t// @assert x >= 0\n\t_ = x\n}"),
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
    # P2a refused / fail-closed annotation & P0 #4 checks
    ("infinite_loop_no_return", "// @ensures result >= 0\nfunc F(x int) int {\n\ti := 0\n\t// @invariant i >= 0\n\tfor {\n\t\ti = i\n\t}\n}"),
    ("assert_then_panic_no_return", "// @ensures result >= 0\nfunc F(x int) int {\n\tif x < 0 { panic(\"neg\") }\n\t// @assert x >= 0\n\tpanic(\"never returns\")\n}"),
    ("trailing_assert", "// @ensures result >= 0\nfunc F(x int) int {\n\tif x < 0 { panic(\"neg\") }\n\ty := x // @assert y >= 0\n\treturn y\n}"),
    ("block_comment_ensures", "/* @ensures result >= 0 */\nfunc F(x int) int { return -1 }"),
    ("orphan_assert_before_brace", "// @ensures result >= 0\nfunc F(x int) int {\n\tif x < 0 { panic(\"neg\") }\n\t{\n\t\t_ = x\n\t\t// @assert x >= 0\n\t}\n\treturn x\n}"),
    ("assert_uses_result", "// @ensures result >= 0\nfunc F(x int) int {\n\tif x < 0 { panic(\"neg\") }\n\t// @assert result >= 0\n\treturn x\n}"),
    ("invariant_on_if", "// @ensures result >= 0\nfunc F(x int) int {\n\t// @invariant x >= 0\n\tif x < 0 { return 0 }\n\treturn x\n}"),
    ("malformed_invariant", "// @ensures result >= 0\nfunc F(n int) int {\n\tif n < 0 { panic(\"neg\") }\n\t// @invariant(i >= 0)\n\tfor i := 0; i < n; i++ {}\n\treturn n\n}"),
    ("misspelled_ensure", "// @ensure result >= 0\nfunc F(x int) int { return -1 }"),
    ("misspelled_invar", "// @ensures result >= 0\nfunc F(n int) int {\n\tif n < 0 { panic(\"neg\") }\n\t// @invar i >= 0\n\tfor i := 0; i < n; i++ {}\n\treturn n\n}"),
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
