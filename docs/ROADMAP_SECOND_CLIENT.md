# Roadmap: Industry-Grade `aion.land` Chain (`M0–M6` Complete → `P1–P2` Active) & `gno.land` Interop (`G0` Complete, `G1+` Deferred)

> **Recorded Direction (Decision A2 = Option 1 `SCOPED`, 2026-12-31):**
> 1. **Standalone Industry-Grade `aion.land` L1 Chain (`M0–M6` Complete, `P1–P2` Active):** Run a zero-GC, capability-isolated, formally verified multi-machine L1 Tendermint2 BFT2 + GnoVM chain with isolated remote signing, automatic double-sign slashing, coordinated binary upgrades, and Z3 on-chain contract verification (`gnoprove`).
> 2. **Scoped `gno.land` Interop (`G0` Complete → `G1+` Deferred):** Following the empirical [`G0` 100-block parity trial](G0_PARITY_TRIAL_REPORT.md) (which measured immediate Block 2 `AppHash` divergence, `0/10` tx-aligned `LastResultsHash`, live gas-boundary splits, and 286 state-critical upstream commits in 12 months), we preserve tested client/wallet/tx/contract compatibility (`gnokey`, Amino `std.Tx`, JSON-RPC 2.0, GnoVM realms) and **defer byte-exact mixed-validator `G1+`**. `--allow-foreign-app-hash` remains permanently forbidden in production.
>
> All code preserves **GNGL v6 with the `gno.land` Strong Attribution clause** (`NewTendermint, LLC`, with `packages/tm2/` under Apache-2.0 matching upstream `gnolang/gno/tm2/LICENSE`).

---

## Track A — Industry-Grade Standalone `aion.land` Chain (`M0–M6`: Complete)

Every milestone passed pre-code design challenge, post-code independent Claude audit, and 3/3 GitHub Actions CI gates (`ubuntu-latest`, `macos-latest`, `upstream-go-interop`):

| Milestone | Status & PR | Scope & Verified Pass Gate |
| :--- | :--- | :--- |
| **M0: Pin & Truth** | **Complete** ([PR #6](https://github.com/ltzmaxwell/gnoland-aion/pull/6)) | Single-source [`AION_PIN`](../AION_PIN) + `scripts/check_aion_pin.sh`; strict CLI flag validation; triple-locked `--allow-foreign-app-hash`; unified docs truth |
| **M1: One Production Daemon** | **Complete** ([PR #7](https://github.com/ltzmaxwell/gnoland-aion/pull/7)) | Unified production `gnoland node` daemon with fail-closed storage, snapshots, upgrade halts, and full-node mode |
| **M2a/M2b: Real Multi-Machine Network & PEX** | **Complete** ([PR #8](https://github.com/ltzmaxwell/gnoland-aion/pull/8), [PR #9](https://github.com/ltzmaxwell/gnoland-aion/pull/9), [PR #10](https://github.com/ltzmaxwell/gnoland-aion/pull/10)) | `AION_PIN -> 7423e51d`; async multi-machine P2P reactor, per-IP limits, hostile slow-reader & forged-vote DoS hardening, RPC isolation, eclipse-resistant PEX `addrbook.json`, safe peer-ID banning |
| **M3: Scalable Storage & Snapshot Sync** | **Complete** ([PR #11](https://github.com/ltzmaxwell/gnoland-aion/pull/11)) | Atomic `CURRENT`-generation blockstore pruning, persistent `DiskTxIndex`, trust-pinned `--snapshot-sync` with fail-closed validation |
| **M4: Validator Lifecycle & Double-Sign Slashing** | **Complete** ([PR #12](https://github.com/ltzmaxwell/gnoland-aion/pull/12)) | PoA/Gov validator add/remove/power updates, locked bonds, automatic `MsgSubmitEvidence` equivocation detection, permanent tombstone & configurable 5%–100% slash |
| **M5: Production Operations** | **Complete** ([PR #13](https://github.com/ltzmaxwell/gnoland-aion/pull/13)) | `flock(2)` single-home lock, isolated SecretConnection `gnoland signer`, `umask(0077)` + `0600` key perms, `--force` key/state protection, Prometheus alerts (13/13 live metrics) & systemd/nginx/caddy templates |
| **M6: Launch Rehearsal & Security Checklist** | **Complete** ([PR #14](https://github.com/ltzmaxwell/gnoland-aion/pull/14)) | 4-phase full-stack launch rehearsal (4-validator real two-binary `MAX_RULES=1 -> MAX_RULES=2` upgrade with 3s P2P grace window, signer & node `kill -9`, 2/4 quorum loss recovery, live slashing, negative/positive snapshot sync) & [`docs/SECURITY_AUDIT_CHECKLIST.md`](SECURITY_AUDIT_CHECKLIST.md) |

---

## Track A+ — Post-M6 Pre-Mainnet Hardening & Aion Differentiation (`P0–P2`: Complete)

| Milestone | Status | Scope & Pass Gate |
| :--- | :--- | :--- |
| **P0: Decision A2 Truth Sync** | **Complete** ([PR #16](https://github.com/ltzmaxwell/gnoland-aion/pull/16)) | Record Decision A2 = Option 1 (`SCOPED`) across `README.md`, `CONFORMANCE.md`, `docs/WHY_AION_LAND.md`, `docs/ROADMAP_SECOND_CLIENT.md`, and `docs/G0_PARITY_TRIAL_REPORT.md` |
| **P1a: `gnoland export` CLI** | **Complete** ([PR #17](https://github.com/ltzmaxwell/gnoland-aion/pull/17)) | Deterministic state export from committed home/height/snapshot into a clean replacement `genesis.json` (new `chain_id`, accounts/balances/bonds, active non-tombstoned validators, params, lossless VM state + monotonic height offset, permanent tombstone preservation, optional `--clear-upgrade` & authority rotation); verified end-to-end by `scripts/verify_p1a_export.sh` |
| **P1b: Governance Multisig, Timelock & `MsgCancelUpgrade`** | **Complete** ([PR #18](https://github.com/ltzmaxwell/gnoland-aion/pull/18)) | Offline `M-of-N` multisig authority CLI (`gnokey multisig create/make-tx/sign/combine` with full canonical SignDoc preview), `MsgCancelUpgrade`, `MsgCancelValsetUpdate`, `upgrade/min_lead_blocks`, and `valset/timelock_blocks` atomic escrow queue; verified by `scripts/verify_p1b_gov_multisig.sh` |
| **P2a: `gnoprove` v2 & `gnoweb` Verification Badges** | **Complete** ([PR #19](https://github.com/ltzmaxwell/gnoland-aion/pull/19)) | Pure-Aion inductive `for` loop `@invariant`, mid-function `@assert`, tagged/tag-less `switch`, bounded 2-step relational proving, parser depth/chain DoS protection, flagship verified realms & 73-case soundness + fuzzer suite, surfaced as anti-spoofed `cert_hash` + clause-count badges in `gnoweb`; verified by `scripts/verify_p2a_gnoprove_v2.sh` |
| **P2b: Multi-Machine Testnet Launch Kit** | **Complete** ([PR #20](https://github.com/ltzmaxwell/gnoland-aion/pull/20)) | Turnkey 4+ Validator + Isolated Remote Signer + 2+ Sentry (`--private-peer-ids`) + Seed + Read-Only `gnoweb` Explorer launch kit (`scripts/testnet_launch_kit.sh` with `init-bundle`, `assemble-genesis`, and `verify-bundle`), hardened allowlist RPC proxies, verified `deploy/grafana-dashboard.json` (23/23 live `/metrics` coverage), and live 12-process fault/reconnect soak (`scripts/verify_p2b_launch_kit.sh`) |

---

## Track B — Upstream `gno.land` Parity Evaluation (`G0`: Complete, `G1+`: Deferred)

| Milestone | Status & PR | Outcome |
| :--- | :--- | :--- |
| **G0: Bounded 100-Block Parity Trial** | **Complete** ([PR #15](https://github.com/ltzmaxwell/gnoland-aion/pull/15)) | Reproducible harness (`scripts/verify_g0_parity_trial.sh`) & empirical report (`docs/G0_PARITY_TRIAL_REPORT.md`) pinned to `gnolang/gno@b7190c08` |
| **G1+: Mixed-Validator Byte-Exact Parity** | **Deferred** *(Decision A2 = Option 1)* | Revisit only if upstream `gnolang/gno` freezes its GnoVM storage/gas spec or dedicated second-client funding is prioritized; cross-chain interop will use an external relayer/bridge instead |
