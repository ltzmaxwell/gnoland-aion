# gnoland-aion

**The Reth to `gno.land`'s Geth — an experimental, zero-GC, capability-isolated second client & differential testbed for [`gno.land`](https://gno.land) (GnoVM + Tendermint2 BFT2 + `gnoland` / `gnoweb` / `gnokey`), written in [Aion](https://github.com/ltzmaxwell/aion).**

> **Not a separate chain. No separate token.** `gnoland-aion` exists solely to strengthen [`gno.land`](https://gno.land) (`gnolang/gno`) — providing client diversity, catching Go host/VM/consensus discrepancies via live differential testing, and proving [Aion](https://github.com/ltzmaxwell/aion) at full L1 scale on its path toward next-generation Gno. See [`docs/ROADMAP_SECOND_CLIENT.md`](docs/ROADMAP_SECOND_CLIENT.md) for the concrete roadmap to drop `--allow-foreign-app-hash` and sync/validate on `gno.land` testnets.
>
> **Attribution & License:** Built on and derived from [**gno.land**](https://gno.land) (`gnolang/gno`) under the **GNO Network General Public License (GNGL v6)** with Strong Attribution — see [`LICENSE.md`](LICENSE.md).

## Why `gnoland-aion`?

1. **Real-World Verification of the Aion Language** — Proves [Aion](https://github.com/ltzmaxwell/aion) at full L1 systems scale: zero-GC memory safety (`0 leaks` across `41/44` tested Aion packages + GnoVM `.gno` conformance tests), strict capability isolation (`caps strict` on `37/42` production package modules), static + runtime borrow/exclusivity (`E102_MUT_ALIAS`, `E103_IMMUTABLE_MUT`, `Ref[T]` borrow tracking) + `!Send` thread-safety discipline, and **1,719 compositional SMT contract obligations** (`1,712` builtin + `7` Z3, `status=proven unknown=0`, zero Docker/Silicon dependency; covering `requires`/`ensures`/`assert`/`invariant` — `0` `nopanic` obligations in default `aionc check`, optional `--gnoprove` for `nopanic`) across 44 certified packages (`42` production packages = `1,623` obligations + `2` top-level legacy facades = `96` obligations) spanning **`510` `proven_fns` safety kernels** (`1,849` `runtime_checked_fns`, `0` `unsafe_fns`; in `packages/gnovm`: `196` proven vs. `590` runtime-checked — see [`CONFORMANCE.md`](CONFORMANCE.md); plus `189` obligations in `../aion/packages/llm`).
2. **Concrete, Language-Enforced Gains over Go-hosted `gno.land`** — Eliminates specific recurring classes of host-language consensus, overflow, race, and GC hazards documented in upstream `gnolang/gno` by compiler/runtime construction (detailed below and in [`docs/LANGUAGE_GAINS.md`](docs/LANGUAGE_GAINS.md)).
3. **Wire- & Vote-Compatible Second-Client Testbed for `gno.land`** — Speaks Go's encrypted TM2 TCP P2P (`scripts/mixed_p2p_test.sh`: `MIXED_P2P_PASS`) and **wire- and vote-compatible BFT2 consensus with live upstream Go nodes** in both 2-validator (`scripts/mixed_consensus_test.sh`) and 4-validator 2-Go + 2-Pure-Aion (`scripts/mixed_4node_consensus_test.sh`) setups *(requiring Ed25519 validator keys with `consensus_params.Validator.PubKeyTypeURLs = ["/tm.PubKeyEd25519"]` and explicit `--allow-foreign-app-hash`, since Pure-Aion's `AppHash` does not yet match Go's `AppHash` at `H >= 2`; default `consensus-val` strictly enforces `AppHash` and `LastResultsHash`)*, alongside bidirectional Go differential testing for normalized tx/sig/query/balance outcomes (`scripts/diff_testbed.sh` — strips `StorageDeposit`/`StorageUnlock` events and typed return wrappers, and does not compare gas or `AppHash`), byte-for-byte `tm2/pkg/bptree` + `RootMultiStore` hashing parity, **52/52 unmodified upstream production packages & realms** *(manual local corpus run; not yet an automated CI script)*, pure-Aion `crypto/keccak256`, `crypto/modexp` (EIP-198/7823), and `encoding/json` struct-tag reflection, backed by automated GitHub Actions CI (`.github/workflows/ci.yml`).

---

## Real Gains vs. Upstream `gno.land` (Honest Audit)

> **Honest framing:** Re-implementing `gno.land` in Aion does **not** magically eliminate protocol logic bugs, Byzantine consensus corner cases, or guest-VM spec subtleties. What it **does** eliminate — by compiler and runtime construction — is a specific, recurring family of **Go host-language hazards** documented directly in upstream `gnolang/gno` issues, ADRs, and regression tests.

### 1. Language-Level Guarantees Mapped to Real Upstream `gnolang/gno` Bugs

| Gain in `aion.land` | Real Upstream `gnolang/gno` Issue / PR / ADR (Go) | How Aion Enforces It by Construction | Honest Caveat |
|---|---|---|---|
| **1. No Non-Deterministic Map Iteration** | [`gnolang/gno#4580`](https://github.com/gnolang/gno/issues/4580) ([`keeper_test.go#L1533`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/pkg/sdk/vm/keeper_test.go#L1533): `processStorageDeposit` iterated Go `realmDiffs` map randomly, causing non-deterministic errors until manually patched with `slices.SortFunc`); [`adr-003`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/adr-003-genesis-streaming-cache.md); [`PR #5485`](https://github.com/gnolang/gno/pull/5485) ([ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/adr/pr5485_valset_params.md)) | Aion `Map[K, V]` (`SPEC.md §2.2`) is a CoW, binary-search sorted array (`map_keys` always yields total canonical sorted order). Unsorted host-map consensus divergence cannot be expressed. | $O(n)$ insert/delete vs. $O(1)$ hash map (large on-chain keyspaces use IAVL+ / B+32 `bptree`); guest Gno contracts keep Gno's own deterministic insertion order for 1:1 compatibility. |
| **2. No Silent Integer Wraparound** | [`PR #6504`](https://github.com/gnolang/gno/pull/6504) ([`mediantime` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6504_mediantime_positional_index.md): `UnixNano` wrapped year `2611` into honest range → 585-year chain-time jump); [`PR #6164`](https://github.com/gnolang/gno/pull/6164) ([`gasprice` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6164_initial_gasprice_bounds.md)); [`PR #6034`](https://github.com/gnolang/gno/pull/6034) ([`supply` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6034_coin_supply.md)); [`PR #6176`](https://github.com/gnolang/gno/pull/6176) ([`vesting` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6176_bank_spendable_query.md)) | Default trapping `+`, `-`, `*`, unary `-` (`SPEC.md §3`) prevents silent wraparound, backed by **1,719 SMT-proved `requires`/`ensures`/`assert`/`invariant` obligations** (`unknown=0`) across 44 packages. | A runtime trap prevents silent corruption but is still a halt (DoS) if triggered on an unguarded consensus path; avoiding halts requires explicit input bounds and/or optional `--gnoprove` `nopanic` proofs (`0` `nopanic` obs in default `aionc check`). |
| **3. Statically Banned Ambient Non-Determinism** | [`vm/keeper.go#L1603`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/pkg/sdk/vm/keeper.go#L1603-L1610) (splitting `doRecoverNoMachine` so `debug.Stack()` can't leak into tx paths); [`PR #6504`](https://github.com/gnolang/gno/pull/6504) ([`query_budget` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/adr/pr6504_query_budget_and_output_cap.md): manually confining `time.Now()` deadlines to query handlers) | `caps strict` (`E107_CAPABILITY_MISSING`) transitively forbids `time_ms`, `csprng_bytes`, disk, TCP, and C FFI across **37 of 42** production package modules; host effects are confined to thin outer shells (`tm2/pkg/{storage,netnode}`, `aionland/pkg/{gnoclient,gnoweb,integration}`, `apps/*`). | Prevents ambient I/O inside state transitions, but cannot stop an outer shell from passing an unvalidated external value as a function argument. |
| **4. Shared-State Mutation & Data-Race Isolation** | [`PR #5431`](https://github.com/gnolang/gno/pull/5431) ([`concurrent_queries` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr5431_concurrent_queries.md): 4 Go in-memory races incl. `checkState` swap & `cacheNodes` concurrent map write); related architectural bug: [`gnolang/gno#6011`](https://github.com/gnolang/gno/issues/6011) / [`PR #6018`](https://github.com/gnolang/gno/pull/6018) ([`fastindex` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6018_fastindex_snapshot_isolation.md)) | Immutability by default (`E103_IMMUTABLE_MUT`), CoW `[]T`/`Map[K, V]`, static + runtime `mut` exclusivity (`E102_MUT_ALIAS`), and `!Send` on `Ref[T]` (`E112_THREAD_UNSAFE_CAPTURE`). `gnoland`'s 8-worker `RpcPool` (`--rpc-workers`) serves hot queries solely from immutable `Send` `RpcReadSnapshot`s and forwards slow paths via per-request `RpcSlowWork` reply channels. | Static `!Send` prevents in-memory races like `PR #5431`, but does **not** by itself prevent external DB-handle snapshot bugs like `#6011` (`topaz-1` fastindex DB write), which still require explicit MVCC/snapshot architecture; uncached VM queries & writes serialize onto the main thread. |
| **5. Proven Wire/Boundary Safety Kernels** | Commit [`acd01fa29`](https://github.com/gnolang/gno/commit/acd01fa29) ([`multisig` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/acd01fa29_multisig_key_structure_bounds.md), [`bitarray` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/acd01fa29_bitarray_render_bound.md), [`merkle` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/acd01fa29_merkle_proof_nil_root.md)); [`PR #6504`](https://github.com/gnolang/gno/pull/6504) (unchecked `ValidatorIndex` nil-deref halting all honest validators) | SMT-proved `requires`/`ensures` bounds kernels across Amino/varint, `BitArray`, Merkle proofs, `bptree` splits/heap indices, `blocks.idx` seeks, and BFT2 quorum/lock-safety rules (`unknown=0`). | Proofs cover `510` `proven_fns` safety kernels (`1,719` contract obligations; `0` `nopanic` obs in default `aionc check`), while `1,849` functions (`590` in `packages/gnovm`) are `runtime_checked_fns`; `Ref[T]` outside proved kernels still requires `is_nil` guards. |
| **6. Zero-GC Deterministic Ownership (`0 leaks`)** | Related Go GC amplification incidents: [`PR #6488`](https://github.com/gnolang/gno/pull/6488) ([`merkle_root` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6488_merkle_root_no_alloc.md): 24M GC objects on 4M empty txs); [`PR #6504`](https://github.com/gnolang/gno/pull/6504) ([`query_budget` ADR](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/adr/pr6504_query_budget_and_output_cap.md): 1.5 GB+ query expansion) | Perceus deterministic reference counting frees allocations at scope exit with zero stop-the-world GC pauses, no ~2× `GOGC` heap multiplier, and a strict **`0 leaks` CI gate** across `41/44` Aion packages (`aionc test`) plus GnoVM `.gno` conformance tests. | The language alone does **not** prevent algorithmic over-allocation (`#6488`) or unbounded query expansion (`#6504`); and much of the RSS gap vs. Go comes from Go initializing PebbleDB caches & on-disk `gnovm/stdlibs` ASTs at boot. |

### 2. Measured Side-by-Side Footprint & Runtime (Apple Silicon macOS, Same Machine)

| Metric | Upstream Go (`gnolang/gno`) | Pure-Aion (`aion.land`) | Ratio / Notes |
|---|---:|---:|---|
| `gnoland` binary size | 56 MB | **7.0 MB** | **8.0× smaller** |
| `gnokey` binary size | 38 MB | **952 KB** | **40× smaller** |
| `gnoweb` binary size | — | **5.4 MB** | Standalone native binary |
| Cold boot to `/status` (empty genesis) | 0.899 s | **0.068 s** | **13× faster** |
| Resident RSS (empty genesis) | 327.8 MB | **2.6 MB** | **126× smaller** *(not like-for-like: Go initializes PebbleDB + on-disk stdlib ASTs)* |
| 50-client concurrent RPC load (`bench_concurrent.sh`, 2,000 reqs during active commits) | 4,191–6,773 req/s · 0 errs · 339–385 MB RSS | **4,014–7,305 req/s** · **0 errs** · **5.7–9.4 MB RSS** | **Not strictly like-for-like:** Aion serves `/status`, `/block`, `bank/balances`, and `auth/accounts` from a pre-built in-memory `RpcReadSnapshot` cache and does not load Go's stdlib/PebbleDB |
| Persistent storage scale (`bench_storage_scale.sh`: 10,000 accounts + 500 blocks) | — | **10.1–10.6 MB peak RSS** · **0 ms** `blocks.idx` reopen · **1–3 ms** / 100 random seeks | Automatic atomic WAL compaction (`1,325.5 KiB → 823.1 KiB`), 10,000 live keys verified on cold reopen |
| 4-node live BFT2 cluster (`testchain.sh`) | — | **8–10 MB RSS / validator** | Zero GC pause jitter |

### 3. Capabilities Beyond Upstream `gno.land`

- **On-Chain `gnoprove` Formal Contract Verification:** `VMKeeper` statically verifies `@requires`/`@ensures` contracts on `MsgAddPackage` (and live via `POST /vm/verify` in Playground), rejecting broken contracts in `DeliverTx` and attaching `cert_hash` badges to proven realms.
- **Deterministic BFT2 Chaos Simulator & Auto-Shrinker:** `apps/tm2-sim` & `apps/tm2-chaos` fuzz 4-validator BFT2 consensus under packet drops, delays, partitions, and WAL crashes and automatically shrink minimal failing counterexamples (`make tm2-sim-bug`).
- **Verifiable AI Precompile (`r/aion/ai_judge`, `r/aion/predict`):** Deterministic quantized transformer inference with Ed25519 receipts and 1-layer fraud-proof verification.

### 4. Honest Limits (What Aion Does *Not* Solve Automatically)

- **Not yet state-root (`AppHash`) interchangeable with Go `gnoland`:** While `tm2/pkg/bptree` + `RootMultiStore` hashing match Go bit-for-bit on unit vectors, unmodified Go `gnoland` writes 542 internal Go `gnolang.Object` AST stdlib hashes at `InitChain`, AND `packages/gnovm` does not yet match Go's **exact consensus gas schedule (`// Gas:` `0/47`)** or **Amino realm state object diffs (`// Realm:` `0/66`)** (see [`CONFORMANCE.md`](CONFORMANCE.md)). Together, those rule out matching Go's `AppHash` on contract transactions today: default `gnoland consensus-val` strictly checks `AppHash` & `LastResultsHash` (for pure-Aion clusters), while mixed Go+Aion tests pass explicit `--allow-foreign-app-hash` to verify wire- and vote-compatibility rather than state-root co-validation.
- **Protocol & Byzantine state-machine logic** (e.g. equivocating `PartSetHeader`, validator power-bound rules, simultaneous-open P2P) still requires protocol engineering and chaos simulation, not just a host type system.
- **Cryptographic/wire details & guest-VM semantics** (e.g. Ed25519 small-order keys, canonical Amino, [PR `#6580`](https://github.com/gnolang/gno/pull/6580) interrealm v3) still require disciplined differential testing against upstream (`scripts/diff_testbed.sh` checks tx/sig/query/balance parity, not gas, `AppHash`, or storage-deposit events).
- **Other remaining 1:1 gaps:** No PebbleDB LSM backend, hardware Ledger USB HID, or pairing/BLS natives (`crypto/bn254`, `crypto/cometbls`) yet.

See [`docs/ROADMAP_SECOND_CLIENT.md`](docs/ROADMAP_SECOND_CLIENT.md) for the concrete milestones to close these parity gaps and join `gno.land` testnets natively, [`docs/WHY_AION_LAND.md`](docs/WHY_AION_LAND.md) for the architectural rationale, and [`docs/LANGUAGE_GAINS.md`](docs/LANGUAGE_GAINS.md) for primary-source file/line citations into `gnolang/gno`.

## Components

- **`packages/gnovm/`** — Pure zero-GC, `caps strict` GnoVM (`master` + [`#6344`](https://github.com/gnolang/gno/pull/6344) + [`#6495`](https://github.com/gnolang/gno/pull/6495) + [`#6580`](https://github.com/gnolang/gno/pull/6580) + embedded `gnoprove` prover) and its conformance test corpus (`packages/gnovm/tests/`). See [`CONFORMANCE.md`](CONFORMANCE.md).
- **`packages/tm2/`** — Pure-Aion Tendermint2 BFT2 consensus, Amino/Ed25519/WAL, IAVL+ & B+32 `bptree` Merkle stores, ABCI, mempool, P2P, and RPC (**Apache-2.0**, matching upstream `gnolang/gno/tm2/LICENSE`).
- **`packages/aionland/`** — Pure-Aion `gno.land` chain SDK, `gnoland` daemon core, `gnoweb` server-side HTML/Markdown renderer, `gnoclient`, and `keyscli`.
- **`packages/aionvm/`** — Lightweight standalone deterministic VM package with O(1) persistent AVL rollback (outside the 44-package verification gate).
- **`apps/`** — Standalone capability-isolated native binaries:
  - `apps/gnovm-runner/` (`./bin/gnovm` — `run`, `check`, `prove`)
  - `apps/gnoland/` (`./bin/gnoland` — multi-validator BFT2 daemon + JSON-RPC + `/vm/verify`)
  - `apps/gnoweb/` (`./bin/gnoweb` — web renderer + explorer + playground)
  - `apps/gnokey/` & `apps/aionkey/` — key & transaction CLI
  - `apps/tm2-sim/` & `apps/tm2-chaos/` — deterministic 4-validator BFT2 chaos simulator & fault shrinker

## Quick Start

Requires a C11 compiler (`clang`, `cc`, or `gcc`), `z3`, `python3`, `curl`, Go `1.22+` to build `aionc` (or Go **`1.25.9+`** if building upstream `gnolang/gno` for live Go-interop tests), and the [`aion`](https://github.com/ltzmaxwell/aion) compiler checked out alongside `aion.land` (default: `../aion`, override via `AION_ROOT=/path/to/aion`). Set `GNOPROVE=1` on `make gnovm` only if you want optional external Viper/Silicon Tier-2 checking in addition to pure `aionc` + Z3 certification.

> **Upstream Go interop prerequisites:** `scripts/ci_drift_gate.sh`, `scripts/diff_testbed.sh`, `scripts/mixed_*`, and `scripts/bench_concurrent.sh` compare against live upstream Go binaries and require `UPSTREAM_GNOLAND` (default `/tmp/upstream_gnoland`), `UPSTREAM_GNOKEY` (default `/tmp/upstream_gnokey`), and `GNOROOT_DIR` pointing to an upstream `gnolang/gno` checkout (built with `CGO_ENABLED=0 go build`). See `.github/workflows/ci.yml` (`upstream-go-interop`) for the exact build commands.

```bash
# Clone & build the aionc compiler (once)
git clone https://github.com/ltzmaxwell/aion.git ../aion
make -C ../aion build

# Build certified pure-Aion GnoVM (./bin/gnovm)
make gnovm

# Run or formally prove a Gno realm/package
./bin/gnovm run   packages/gnovm/tests/gnoprove/verified_vault.gno
./bin/gnovm prove packages/gnovm/tests/gnoprove/verified_vault.gno
./bin/gnovm prove packages/gnovm/tests/gnoprove/buggy_vault.gno

# Run the GnoVM conformance test suite (or filter by name)
make gnovm-test FILTER=zrealm_ctw_
make gnovm-test FILTER=v3_ VERBOSE=1

# Run deterministic 4-validator BFT2 chaos simulation (200 seeds)
make tm2-sim

# Verify the auto-shrinker catches an injected BFT quorum bug
make tm2-sim-bug

# Full TM2 & aion.land verification (no upstream Go binaries required)
make tm2-verify
make aionland-verify
make gnosight-certs                      # Emit Ed25519-signed `aion/cert/v1` proof bundles for 3 top-level packages (gnovm + tm2/aionland facades = 860 obs; ephemeral key unless --sign-key/--pub-key passed) -> load into ltzmaxwell/gnosight
bash scripts/bench_storage_scale.sh      # 10,000-account + 500-block indexed compacting storage scale benchmark

# Upstream Go interop & unified drift gates (requires upstream gnoland/gnokey + GNOROOT_DIR)
bash scripts/ci_drift_gate.sh            # Runs ALL 10 gates end-to-end (GnoVM, TM2 incl. bptree, Aion.land, live Go diff/P2P/2-node & 4-node wire-compatible BFT2, benchmarks, 4-node testchain)
bash scripts/mixed_consensus_test.sh     # Live 2-validator Go + Pure-Aion wire- & vote-compatible BFT2 (--allow-foreign-app-hash)
bash scripts/mixed_4node_consensus_test.sh # Live 4-validator (2 Go + 2 Pure-Aion) wire- & vote-compatible BFT2 + failover/halt/recovery (--allow-foreign-app-hash)
bash scripts/bench_concurrent.sh         # Live 50-client concurrent RPC benchmark vs. Go (cached snapshot vs. live store)

# Boot a live 4-node BFT2 testchain + gnoweb explorer/playground (http://127.0.0.1:8888)
bash scripts/testchain.sh up
bash scripts/testchain.sh demo    # Realms + gnoprove reject/accept demo
bash scripts/testchain.sh chaos   # Proposer-kill failover + Fast-Sync test
bash scripts/testchain.sh down
```

## Licensing

This repository strictly conforms to upstream [`gnolang/gno`](https://github.com/gnolang/gno) licensing:

- **Root & `gnovm` / `aionland` / `aionvm` / `apps/`:** Licensed under the **GNO Network General Public License (GNGL)** — see [`LICENSE.md`](LICENSE.md). Any public network deployment or web interface built from this work must preserve the Strong Attribution notice linking back to [https://gno.land](https://gno.land).
- **`packages/tm2/`:** Licensed under the **Apache License 2.0** — see [`packages/tm2/LICENSE`](packages/tm2/LICENSE).
- **`packages/gnovm/tests/gocorpus/`:** Conformance test corpus originating from the Go project (BSD 3-Clause License), mirrored via upstream `gnolang/gno`.
