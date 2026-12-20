# Second-Client Roadmap: `gnoland-aion` & Aion → Gno Convergence

> **Mission:** `gnoland-aion` is **the Reth to `gno.land`'s Geth** — **not a separate chain, and no separate token.** Its sole purpose is to strengthen [`gno.land`](https://gno.land) (`gnolang/gno`) with a zero-GC, formally verified second client, a live Go ↔ Aion differential bug-hunter, and an L1 proving ground as [Aion](https://github.com/ltzmaxwell/aion) evolves toward next-generation Gno.
>
> All code is licensed under **GNGL v6 with the `gno.land` Strong Attribution clause** (`NewTendermint, LLC`, with `packages/tm2/` matching upstream `gnolang/gno/tm2/LICENSE`) and is ready to integrate under `gnolang/` whenever aligned.

---

## Track 1 — Live Differential Oracle for Upstream `gnolang/gno` *(Active Now)*

Use `gnoland-aion` + [`gnoprove`](https://github.com/ltzmaxwell/gnoprove) to find real bugs in upstream `gnolang/gno` before mainnet impact:

- **Continuous Go ↔ Aion Differential Execution (`scripts/diff_testbed.sh`):** Run unmodified upstream `examples/gno.land/{p,r}` packages & realms and interrealm v3 (`#6495`, `#6580`) suites through both Go `gnoland` and `gnoland-aion`, flagging semantic or edge-case drift.
- **Wire & BFT2 Chaos Interop (`scripts/mixed_4node_consensus_test.sh`, `apps/tm2-chaos`):** Exercise live 2-Go + 2-Aion BFT2 clusters under packet drops, delays, partitions, and WAL restarts to expose consensus/P2P corner cases early.
- **Upstream-First Output:** Every discrepancy or security finding turns into a minimal repro, regression test, or PR against `gnolang/gno`.

---

## Track 2 — Native `gno.land` Testnet Client *(Drop `--allow-foreign-app-hash`)*

Today, `gnoland-aion` already speaks Go's encrypted TM2 P2P and runs live 4-validator (`2 Go + 2 Aion`) vote-compatible BFT2 consensus, **but** mixed clusters require `--allow-foreign-app-hash` because `AppHash` diverges at `H >= 2`.

The core engineering milestone is eliminating `--allow-foreign-app-hash` so `gnoland-aion` can join an official `gno.land` testnet (e.g. Onyx) as a drop-in non-Go full node and validator:

| Milestone | Current Honest Baseline (`CONFORMANCE.md`) | Target for Testnet Parity |
| :--- | :--- | :--- |
| **1. `InitChain` Stdlib Root Parity** | Go writes 542 internal `gnolang.Object` AST stdlib hashes at `InitChain` | Match exact `InitChain` stdlib/store state hashing (`H = 1` `AppHash` match) |
| **2. Consensus Gas Schedule (`// Gas:`)** | `0/47` exact consensus gas parity | `47/47` bit-exact gas accounting matching Go GnoVM |
| **3. Amino Realm State Diffs (`// Realm:`)** | `0/66` exact Amino object persistence diffs | `66/66` byte-exact Amino realm persistence & storage-deposit events |
| **4. Persistent Store & Sync** | `bptree` + `RootMultiStore` unit vectors match Go bit-for-bit | Full fast-sync & state-root co-validation against live Go `gnoland` nodes with **zero** `--allow-foreign-app-hash` |
| **5. Live Testnet Node** | Local 2-Go + 2-Aion cluster | Sync & validate natively alongside Go nodes on a `gno.land` testnet |

---

## Track 3 — Aion → Next-Generation Gno Convergence

Building a full `gno.land` client in [Aion](https://github.com/ltzmaxwell/aion) is the most demanding possible proving ground for bringing Aion's guarantees into Gno's future:

- **Zero-GC Native Execution:** Deterministic Perceus RC (`0 leaks` CI gate, ~7 MB `gnoland`, 0.068 s cold boot, zero stop-the-world GC pauses) with no Rust `'a` lifetime annotations.
- **Capability Isolation (`caps strict`):** Static ban on ambient clock, RNG, disk, and network inside consensus/VM/state transitions (`37/42` modules enforced today).
- **Gradual Built-In Proofs:** Inline `requires`/`ensures`/invariants (`1,719` proved safety-kernel obligations today) + `aionc emit-gno` preserving `// @` verification clauses for `gnoprove`.
- **Convergence Path:** Align Aion's syntax, semantics, and verification model directly with Gno's evolution — whether as a native compilation tier for Gno, a formally verifiable realm/host language, or the foundation for next-generation Gno.
