# Roadmap: Industry-Grade `aion.land` Chain (`M0–M6`) & `gno.land` Mixed-Node Parity (`G0 → G1+`)

> **Dual-Track Mission:** `aion.land` (`gnoland-aion`) is built in [Aion](https://github.com/ltzmaxwell/aion) for two concrete goals:
> 1. **Own Industry-Grade Chain (`M0–M6`):** Run a zero-GC, capability-isolated, formally verified multi-machine L1 Tendermint2 BFT2 + GnoVM chain (with PoA governance-authorized validator set updates and immediate double-sign tombstone slashing planned for M4).
> 2. **True `gno.land` Mixed-Node Compatibility (`G0 → G1+`):** Achieve byte-exact `AppHash` and `LastResultsHash` parity with upstream [`gnolang/gno`](https://github.com/gnolang/gno) so Aion and Go validators can co-validate without `--allow-foreign-app-hash` — gated first on a bounded `G0` trial.
>
> All code preserves **GNGL v6 with the `gno.land` Strong Attribution clause** (`NewTendermint, LLC`, with `packages/tm2/` under Apache-2.0 matching upstream `gnolang/gno/tm2/LICENSE`).

---

## Track A — Industry-Grade Standalone `aion.land` Chain (`M0–M6`)

Every milestone requires a pre-code architecture review and a post-code diff/log review, with strict pass/fail gates before advancing:

| Milestone | Scope | Strict Pass Gate |
| :--- | :--- | :--- |
| **M0: Pin & Truth** *(Active)* | Single-source [`AION_PIN`](../AION_PIN) + `scripts/check_aion_pin.sh` enforced locally & in CI (no `vars.AION_REF` override); strict CLI flag validation (`exit 1` on unknown flags or missing values); triple-locked `--allow-foreign-app-hash` (forbidden in production; requires `--unsafe-test-only`, test-only chain ID, and writes a permanent data-dir taint marker); unified docs truth | `scripts/verify_m0_cli_and_pin.sh` passes in CI; throwaway pin failures rejected; all existing gates green |
| **M1: One Production Daemon** | Consolidate real keys, full genesis (txs + params + balances), snapshots, upgrade schedules, and full-node mode onto the `consensus-val` BFT2 protocol; mark `start` as dev-only | All existing snapshot, upgrade, full-node, soak, and fault CI gates pass on the unified daemon |
| **M2: Real Multi-Machine Network** | Land bind-address support in `aion` compiler (`net.listen_addr`, bumping `AION_PIN` in its own PR); move P2P handshakes & uncached RPC queries out of the consensus loop; enable PEX discovery, per-IP connection limits, and live peer banning | 4 validators across non-loopback addresses; 100 stalled hostile connections cause 0 missed heights |
| **M3: Scalable Storage & Fail-Closed Recovery** | Snapshot-backed restart & fast-sync past 10,000+ blocks; fail-closed startup on any corrupt block/commit/state | Restart time depends on snapshot age, not chain height; corrupt stored data always halts startup |
| **M4: Validator Lifecycle & Double-Sign Slashing** *(Planned)* | PoA / governance-authorized validator set updates (add, remove, power change) wired end-to-end; equivocation evidence committed on-chain with immediate permanent tombstone & configurable slash (5%–100%) | Injected double-sign produces identical slashing & validator-set root across all nodes at exact height |
| **M5: Production Operations** | Remote signer preventing double-signs across crashes; hardened RPC rate-limiting/TLS proxy config; validated alerting & key-management runbooks | Signer crash stress produces 0 double-signs; RPC overload does not degrade block times |
| **M6: Launch Rehearsal** | Multi-day multi-machine fault soak + live halt-height upgrade rehearsal + external security audit checklist | 0 state divergences, 0 Perceus RC leaks |

---

## Track B — Byte-Exact `gno.land` Mixed-Node Compatibility (`G0 → G1+`)

Today, mixed 2-Go + 2-Aion clusters verify wire and vote compatibility using `--allow-foreign-app-hash --unsafe-test-only` on test chain IDs because state hashes diverge starting in block header `H = 2` (reflecting the state after `InitChain`/block 1).

| Milestone | Scope & Honest Baseline | Pass Gate |
| :--- | :--- | :--- |
| **G0: Bounded Parity Trial** *(Parallel after M0/M1)* | Evaluate carrying Go AST/object persistence metadata & gas accounting vs. a dedicated Go-compatible execution/store layer on **1 stateful contract + bank/accounts** | 100 consecutive blocks matching upstream Go `gnoland` `AppHash` and `LastResultsHash` byte-for-byte with **zero** `--allow-foreign-app-hash` |
| **G1+: Full `gno.land` Parity** *(Gated on G0)* | Bank & account keyspace parity (`/a/<raw>`), `// Realm:` `66/66` Amino persistence + storage-deposit events, `// Gas:` `47/47` consensus gas schedule, live testnet full-node sync, then mixed Go+Aion validator co-validation | Mixed 2-Go + 2-Aion validators propose and validate each other's blocks with **zero** `--allow-foreign-app-hash` |
