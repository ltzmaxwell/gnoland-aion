#!/usr/bin/env python3
"""Apply mechanical post-ADR-0001 compiler compatibility patches to an archived
historical gnoland-aion tree (01e6352 / 88f2926) without altering snapshot
serialization or consensus behavior."""

import os
import re
import sys


def edit(root: str, rel: str, fn) -> None:
    path = os.path.join(root, rel)
    if not os.path.exists(path):
        return
    with open(path, "r", encoding="utf-8") as f:
        src = f.read()
    dst = fn(src)
    if dst != src:
        with open(path, "w", encoding="utf-8") as f:
            f.write(dst)


def fix_float_predicates(s: str) -> str:
    out = []
    i = 0
    n = len(s)
    while i < n:
        m = re.search(r"\bf64_is_(nan|inf)\(", s[i:])
        if not m:
            out.append(s[i:])
            break
        start = i + m.start()
        out.append(s[i:start])
        j = i + m.end()
        depth = 1
        while j < n and depth > 0:
            if s[j] == "(":
                depth += 1
            elif s[j] == ")":
                depth -= 1
            j += 1
        call = s[start:j]
        tail = re.match(r"\s*==\s*([01])\b", s[j:])
        if tail:
            if tail.group(1) == "1":
                out.append(call)
            else:
                out.append("!" + call)
            i = j + tail.end()
        else:
            out.append(call)
            i = j
    return "".join(out)


def patch_tree(root: str) -> None:
    edit(root, "packages/gnovm/parser.ao", lambda s: re.sub(r"\bParser\b", "GnoParser", s))

    def patch_machine(s: str) -> str:
        s = re.sub(
            r"\nfunc is_builtin_type_name\(name str\) i64 \{.*?\n\}\n",
            "\n",
            s,
            flags=re.DOTALL,
        )
        s = s.replace("make_slice_val(", "gno_make_slice_val(")
        s = s.replace(
            "return val_bool(f64_is_nan(x)), 1",
            "if f64_is_nan(x) { return val_bool(1), 1 }\n            return val_bool(0), 1",
        )
        return fix_float_predicates(s)

    edit(root, "packages/gnovm/machine.ao", patch_machine)
    edit(
        root,
        "packages/gnovm/bc_vm.ao",
        lambda s: fix_float_predicates(s.replace("make_slice_val(", "gno_make_slice_val(")),
    )
    edit(root, "packages/gnovm/call_args.ao", fix_float_predicates)

    def patch_values(s: str) -> str:
        s = fix_float_predicates(s)
        return s.replace(
            "return f64_is_nan(v.fval)",
            "if f64_is_nan(v.fval) { return 1 }\n        return 0",
        )

    edit(root, "packages/gnovm/values.ao", patch_values)
    edit(
        root,
        "packages/gnovm/types.ao",
        lambda s: s.replace(
            'sbt10.name != "error" && sbt10.name != "any"',
            'sbt10.name != "error" && sbt10.name != "any" && sbt10.name != "realm"',
        ),
    )

    edit(
        root,
        "packages/aionland/pkg/gnoland/realms_predict.ao",
        lambda s: s.replace(r"\u2014", "—"),
    )
    edit(
        root,
        "packages/aionland/pkg/gnoland/cluster.ao",
        lambda s: s.replace(
            'home_src := "package home\\nfunc Render(p string) string {\\n\\treturn \\"# Aion.land Live 4-Node BFT2 Testchain\\\\n\\\\nWelcome to **aion.land** — 1:1 gno.land in pure zero-GC formally verified Aion.\\\\n\\\\n## Flagship Apps\\\\n- [AI Prediction Market & Verifiable AI Judge Console](/predict) *(Zero-ZK 1-Layer Fraud Proofs + gnoprove Escrow)*\\\\n- [Verifiable AI Judge Court (`/r/aion/ai_judge`)](/r/aion/ai_judge)\\\\n- [AI Prediction Market Realm (`/r/aion/predict`)](/r/aion/predict)\\\\n\\\\n## Live Core Realms\\\\n- [Live Block Explorer & 4-Node Quorum](/explorer)\\\\n- [Interactive Playground & gnoprove Verifier](/playground)\\\\n- [Verified Vault (gnoprove certified)](/r/demo/vault)\\\\n- [Counter Realm](/r/demo/counter)\\\\n- [Message Boards](/r/demo/boards)\\\\n- [GRC20 AION Token](/r/demo/grc20)\\\\n- [GovDAO Governance](/r/gov/dao)\\\\n- [User Registry](/r/sys/users)\\\\n- [AVL Pure Library](/p/demo/avl)\\\\n\\"\\n}\\n"',
            'home_src := "package home\\nfunc Render(p string) string {\\n\\treturn \\"# gnoland-aion Local 4-Node BFT2 Testnet\\\\n\\\\nWelcome to **gnoland-aion** — zero-GC second-client testbed for **gno.land** written in Aion.\\\\n\\\\n## Demo Apps\\\\n- [AI Prediction Market & Verifiable AI Judge Console](/predict) *(Zero-ZK 1-Layer Fraud Proofs + gnoprove Escrow)*\\\\n- [Verifiable AI Judge Court (`/r/aion/ai_judge`)](/r/aion/ai_judge)\\\\n- [AI Prediction Market Realm (`/r/aion/predict`)](/r/aion/predict)\\\\n\\\\n## Live Core Realms\\\\n- [Live Block Explorer & 4-Node Quorum](/explorer)\\\\n- [Interactive Playground & gnoprove Verifier](/playground)\\\\n- [Verified Vault (gnoprove certified)](/r/demo/vault)\\\\n- [Counter Realm](/r/demo/counter)\\\\n- [Message Boards](/r/demo/boards)\\\\n- [GRC20 Demo Token](/r/demo/grc20)\\\\n- [GovDAO Governance](/r/gov/dao)\\\\n- [User Registry](/r/sys/users)\\\\n- [AVL Pure Library](/p/demo/avl)\\\\n\\"\\n}\\n"',
        )
        .replace(
            'Welcome to the 4-node Aion.land BFT2 testchain!',
            'Welcome to the 4-node gnoland-aion BFT2 local testnet!',
        )
        .replace(
            '# Aion.land Boards\\\\n\\\\n',
            '# gno.land Demo Boards (gnoland-aion)\\\\n\\\\n',
        )
        .replace(
            '# GRC20 Token: AION\\\\n\\\\nInitial supply: `1,000,000 AION`',
            '# GRC20 Demo Token\\\\n\\\\nInitial supply: `1,000,000 DEMO`',
        )
        .replace(
            'Activate Aion.land 4-Node BFT2 Testchain (PASSED)',
            'Activate gnoland-aion Local 4-Node BFT2 Testnet (PASSED)',
        )
        .replace(
            '# Aion.land GovDAO (`/r/gov/dao`)',
            '# gno.land Local GovDAO (`/r/gov/dao`)',
        ),
    )
    edit(
        root,
        "packages/aionland/pkg/gnoland/genesis.ao",
        lambda s: s.replace(
            "    if ok_cnt + fail_cnt < total_cnt { return false }\n"
            "    if ok_cnt + fail_cnt > total_cnt { return false }",
            "    if fail_cnt != total_cnt - ok_cnt { return false }",
        ),
    )
    edit(
        root,
        "packages/tm2/pkg/bech32/bech32.ao",
        lambda s: s.replace(
            "    ensures (sep + 7 > total_len) ==> !result\n{\n"
            "    if sep < 1 {\n        return false\n    }\n"
            "    if sep + 7 > total_len {",
            "    ensures (total_len < 7) ==> !result\n"
            "    ensures (total_len >= 7 && sep > total_len - 7) ==> !result\n{\n"
            "    if sep < 1 {\n        return false\n    }\n"
            "    if total_len < 7 || sep > total_len - 7 {",
        ),
    )
    edit(
        root,
        "packages/tm2/pkg/bft/types/block.ao",
        lambda s: s.replace("const MAX_VOTES_COUNT i64 = 10000\n", ""),
    )
    for rel in (
        "packages/tm2/pkg/crypto/hd/hd.ao",
        "packages/tm2/pkg/crypto/secp256k1.ao",
        "packages/tm2/pkg/netnode/websocket.ao",
    ):
        edit(root, rel, lambda s: s.replace("4294967295 ^ ", "u64(4294967295) ^ "))

    edit(
        root,
        "packages/tm2/pkg/iavl/iavl.ao",
        lambda s: s.replace(
            "    ensures result ==> (left_idx >= 0 && right_idx == left_idx + 1 && right_idx > left_idx)\n"
            "    ensures (left_idx < 0) ==> !result\n"
            "    ensures (right_idx < left_idx + 1) ==> !result\n"
            "    ensures (right_idx > left_idx + 1) ==> !result\n"
            "{\n"
            "    if left_idx < 0 {\n"
            "        return false\n"
            "    }\n"
            "    if right_idx < left_idx + 1 {\n"
            "        return false\n"
            "    }\n"
            "    if right_idx > left_idx + 1 {\n"
            "        return false\n"
            "    }",
            "    ensures result ==> (left_idx >= 0 && right_idx > 0 && right_idx - 1 == left_idx && right_idx > left_idx)\n"
            "    ensures (left_idx < 0) ==> !result\n"
            "    ensures (right_idx <= 0) ==> !result\n"
            "    ensures (right_idx > 0 && right_idx - 1 != left_idx) ==> !result\n"
            "{\n"
            "    if left_idx < 0 || right_idx <= 0 {\n"
            "        return false\n"
            "    }\n"
            "    if right_idx - 1 != left_idx {\n"
            "        return false\n"
            "    }",
        ),
    )
    edit(
        root,
        "packages/tm2/pkg/sdk/sdk.ao",
        lambda s: s.replace(
            "r0 + r1 == from_bal + to_bal", "from_bal - r0 == r1 - to_bal"
        ).replace(
            "nf + nt == from_bal + to_bal", "from_bal - nf == nt - to_bal"
        ),
    )
    edit(
        root,
        "packages/tm2/pkg/std/std.ao",
        lambda s: s.replace("type KVPair struct {", "type StdKVPair struct {")
        .replace("[]KVPair", "[]StdKVPair")
        .replace("r0 + r1 == from_bal + to_bal", "from_bal - r0 == r1 - to_bal")
        .replace("new_from + new_to == from_bal + to_bal", "from_bal - new_from == new_to - to_bal"),
    )


if __name__ == "__main__":
    if len(sys.argv) != 2:
        sys.exit("usage: patch_old_rev_v01.py <tree_dir>")
    patch_tree(sys.argv[1])
