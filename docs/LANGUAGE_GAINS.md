# Real Language-Level Gains: Upstream `gnolang/gno` Bugs vs. Aion

> **Core thesis (stated honestly):** Re-implementing `gno.land` in [Aion](https://github.com/ltzmaxwell/aion) does **not** magically eliminate protocol design bugs, Byzantine consensus corner cases, or Gno guest-VM spec subtleties. What it **does** eliminate — by compiler and runtime construction — is a specific, recurring family of **Go host-language hazards** that have repeatedly caused consensus divergence, validator halts, silent integer wraparound, data races, and heap spikes in upstream `gnolang/gno`.

Every upstream bug, ADR, and test cited below comes directly from `gnolang/gno` (`gno.land/`, `tm2/`, `gnovm/`), paired with the exact Aion compiler/runtime mechanism in `aion` and an **explicit statement of what Aion still does not solve automatically**.

---

## 1. Non-Deterministic Map Iteration → Impossible by Language Spec

### What happened in upstream `gnolang/gno` (Go)
Go intentionally randomizes `map` iteration order on every run. In a BFT blockchain, forgetting to copy keys into a slice and sort them before iterating over any Go `map` on a consensus path produces different execution orders, different errors, or different `AppHash`es across validators:

- **[`gnolang/gno#4580`](https://github.com/gnolang/gno/issues/4580)** ([`gno.land/pkg/sdk/vm/keeper.go`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/pkg/sdk/vm/keeper.go), [`keeper_test.go#L1533`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/pkg/sdk/vm/keeper_test.go#L1533) — `TestVMKeeper_RealmDiffIterationDeterminism`): `processStorageDeposit` iterated directly over Go's `realmDiffs` map (`map[string]int64`). When a transaction modified multiple realms and hit a deposit limit, different nodes processed realms in random order and returned **non-deterministic error messages / outcomes** across runs until manually patched with `slices.SortFunc(sortedRealm, strings.Compare)`.
- **[`tm2/adr/adr-003-genesis-streaming-cache.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/adr-003-genesis-streaming-cache.md)**: `(*GenesisStateRef).StreamJSON` must explicitly *"Sort smallFields keys (Go map iteration is randomized; sort for byte-stability)"*.
- **[`PR #5485`](https://github.com/gnolang/gno/pull/5485) ([`gno.land/adr/pr5485_valset_params.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/adr/pr5485_valset_params.md))**: `ValidatorUpdates.UpdatesFrom` must manually sort output *"to give a deterministic order independent of map iteration"*.
- **[`gno.land/pkg/sdk/vm/genesis.go`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/pkg/sdk/vm/genesis.go)**: Amino refuses to support Go maps at all (*"amino doesn't support maps (for determinism)"*).
- **[`gno.land/pkg/integration/testdata/stdlib_ibc_crypto_determinism.txtar`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/pkg/integration/testdata/stdlib_ibc_crypto_determinism.txtar)**: Documents Go map iteration in bridged crypto libraries as a recurring non-determinism source requiring restart-compare gas pinning in CI.

### What Aion gives by construction
In Aion (`SPEC.md §2.2`, implemented in `aion/src/runtime_sys.go` `AION_DEFINE_MAP` / `AION_DEFINE_MAP_I64`), `Map[K, V]` is **not** a randomly seeded hash table. It is a **Copy-on-Write, binary-search sorted array** maintained in canonical order (`aion_str_cmp` for `str`, `<` for `i64`) on every `map_set`. `map_keys(m)` **always** yields keys in total canonical sorted order across every run, machine, and insertion history.

An upstream `gnolang/gno#4580`-style bug (iterating a host `Map` without remembering a manual `slices.Sort`) **cannot be expressed in Aion**. See `test_aion_canonical_map_determinism_issue_4580` in `packages/aionland/pkg/sdk/vm/vm_test.ao`, which inserts the exact 10 upstream `#4580` realm paths in forward and reverse order and asserts byte-identical sorted `map_keys` output with zero manual sorting.

### Honest caveat
- **Algorithmic trade-off:** Aion's sorted-array `Map` has $O(\log n)$ lookup and $O(n)$ `memmove` on insert/delete instead of $O(1)$ amortized hash-map insert. For bounded maps (per-tx realm diffs, package tables, headers, params) it is cache-friendly and deterministic; for large on-chain keyspaces, `aion.land` still uses persistent Merkle IAVL+ / AVL trees ($O(\log n)$ insert + cryptographic proofs).
- **Guest GnoVM semantics:** Inside GnoVM, *guest Gno smart-contract maps* preserve Gno's own deterministic insertion-order semantics for 1:1 Gno language compatibility. Aion's sorted `Map[K, V]` protects the **host node, SDK, consensus, VM runtime, and codecs**.

---

## 2. Silent Integer Wraparound → Default Trapping Math + Compile-Time SMT Proofs

### What happened in upstream `gnolang/gno` (Go)
Go's `+`, `-`, `*` silently wrap modulo $2^{64}$ on overflow. Consensus and economic code must remember to call `tm2/pkg/overflow` (`overflow.Addp`, `overflow.Mulp`) or `math/big` at every site — missing even one creates a subtle consensus or economic vulnerability:

- **[`PR #6504`](https://github.com/gnolang/gno/pull/6504) ([`tm2/adr/pr6504_mediantime_positional_index.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6504_mediantime_positional_index.md))**: `WeightedMedian` sorted precommit timestamps by `UnixNano()`, which **silently wrapped** for years after 2262. A single validator voting with year `2611-05-12` wrapped into the honest range, became the block median time, jumped chain time 585 years forward, and instantaneously vested every vesting schedule and expired every session.
- **[`PR #6164`](https://github.com/gnolang/gno/pull/6164) ([`tm2/adr/pr6164_initial_gasprice_bounds.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6164_initial_gasprice_bounds.md))**: Unchecked `int64` components in `auth:p:initial_gasprice` overflowed during repeated `EndBlock` dynamic gas-price growth, requiring manual `big.Int` cross-products and $10^{12}$ caps.
- **[`PR #6034`](https://github.com/gnolang/gno/pull/6034) ([`tm2/adr/pr6034_coin_supply.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6034_coin_supply.md))**: Per-account balances checked `overflow.Add`, but aggregate denom supply was unbounded — two accounts could each hold `MaxInt64` and silently overflow the sum.
- **[`PR #6176`](https://github.com/gnolang/gno/pull/6176) ([`tm2/adr/pr6176_bank_spendable_query.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6176_bank_spendable_query.md))**: Linear vesting calculation `amount * elapsed` silently overflows `int64` on large grants unless manually lifted into `big.Int`.

### What Aion gives by construction
1. **Default trapping arithmetic (`SPEC.md §3`):** Every `+`, `-`, `*`, and unary `-` traps on signed overflow/underflow or unsigned wraparound unless wrapping is explicitly requested. Silent wraparound (like `UnixNano` wrapping year 2611 into a valid-looking smaller integer) **cannot happen silently**.
2. **Compile-time SMT contract verification (`requires`/`ensures`/`assert`/`invariant`):** Across `aion.land`, **1,483 proof obligations across 44 certified packages** (`42` production packages = `1,387` obligations + `2` legacy facades = `96` obligations: `packages/gnovm`: `500` [`497` builtin + `3` Z3, all `104/104` proved functions transitively reachable from CLI mains], `packages/tm2`: `780` [`779` builtin + `1` Z3] across 29 packages including `bptree`, `packages/aionland`: `203` across 14 packages; plus `189` in `../aion/packages/llm`) are statically proved with `status=proven unknown=0` purely via `aionc` builtin LIA + Z3 SMT (zero Docker/Silicon dependency; optional `GNOPROVE=1`) — covering overflow-free gas charging (`gas_charge_step`), coin conservation (`coin_transfer_conserves`, `bc_banker_transfer_checked`), storage deposit bounds, B+32 `bptree` split/heap/depth bounds, `blocks.idx` $O(1)$ index offset bounds, auto-compaction thresholds, and BFT2 quorum/lock-safety math. *(Honest note: `mul_u64_128` is a `runtime_checked_fns` helper rather than SMT-proven, and default `aionc check` discharges `requires`/`ensures`/`assert`/`invariant` obligations with `0` `nopanic` obligations — `nopanic` verification requires optional `--gnoprove` Viper/Silicon, which is not run in default CI.)*

### Honest caveat
- **Trap ≠ Recovery:** Turning silent wraparound into a runtime trap prevents silent state corruption, but an unguarded trap on a consensus path would still halt a validator (DoS). Eliminating the halt requires explicit input bounds and/or SMT-checked preconditions (or optional `--gnoprove` `nopanic` verification).
- **Domain specs still matter:** Subtle multi-step protocol accounting rules (e.g., `gno.land/adr/pr6504_endblock_valset_power_bound.md`, where `verifyUpdates` ignores same-delta removals) are protocol design invariants — Aion makes them statically verifiable once specified, but does not invent protocol rules on its own.

---

## 3. Ambient Non-Determinism (`time.Now`, `rand`, I/O, `debug.Stack`) → Statically Forbidden by `caps strict`

### What happened in upstream `gnolang/gno` (Go)
Go allows any package anywhere in the import graph to call `time.Now()`, `math/rand`, `os.Open`, `net.Dial`, or `runtime/debug.Stack()`. Keeping consensus and VM paths pure relies purely on code review and convention:

- **[`gno.land/pkg/sdk/vm/keeper.go#L1603`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/pkg/sdk/vm/keeper.go#L1603-L1610)**: `doRecoverNoMachine` had to be carefully split from query recovery so `debug.Stack()` (non-deterministic host paths and goroutine traces) never leaks into transaction-path errors.
- **[`PR #6504`](https://github.com/gnolang/gno/pull/6504) ([`gno.land/adr/pr6504_query_budget_and_output_cap.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/adr/pr6504_query_budget_and_output_cap.md))**: Wall-clock `time.Now()` deadlines had to be manually confined to `handleQueryCustom` so `.app/simulate`, `CheckTx`, and `DeliverTx` cannot observe host wall time and diverge.

### What Aion gives by construction
Under `caps strict` (`SPEC.md §6.2`), the Aion compiler **transitively rejects (`E107_CAPABILITY_MISSING`)** any call to `time_ms`, `csprng_bytes`, `file_*`, `tcp_*`, or `extern "C"` unless an explicit capability ticket is passed.

In `aion.land`, **37 of 42 package modules** enforce `caps strict` — including `packages/gnovm`, 26 of 28 `packages/tm2/pkg/*` consensus/crypto/store/`bptree`/SDK modules, and 10 of 13 `packages/aionland/pkg/*` (`gnoland`, `sdk/vm`, `keyscli`, `upgrades`, `log`, `ugnot`, `gnoweb/{weburl,markdown,components,indexer}`). Host effects are statically quarantined to thin outer shells & test harnesses (`tm2/pkg/storage`, `tm2/pkg/netnode`, `aionland/pkg/gnoclient`, `aionland/pkg/gnoweb`, `aionland/pkg/integration`, `tm2/cmd/tm2d`, and `apps/*`). (During Wave 3, when `gnoclient` gained live `tcp_connect` support, `aionc` immediately caught and blocked `gnoweb` at compile time because `gnoweb` declared `caps strict`.)

### Honest caveat
- `caps strict` guarantees **zero ambient host I/O** inside core state transitions. It cannot prevent a bug if the outer shell explicitly passes a bad external argument (e.g., an unvalidated local clock timestamp) into a pure function.

---

## 4. Accidental Shared-State Mutation & Data Races → Immutability, CoW, `mut` Exclusivity & `!Send`

### What happened in upstream `gnolang/gno` (Go)
Go pointers, slices, and maps are freely aliased and mutable across goroutines without compiler-enforced read/write exclusivity:

- **[`gnolang/gno#6011`](https://github.com/gnolang/gno/issues/6011) / [`PR #6018`](https://github.com/gnolang/gno/pull/6018) ([`tm2/adr/pr6018_fastindex_snapshot_isolation.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6018_fastindex_snapshot_isolation.md), [`app_query_race_test.go`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/pkg/gnoland/app_query_race_test.go))**: The **`topaz-1` block 227,783 AppHash divergence incident**. A "read-only" ABCI query connection held a live writable DB handle and triggered `ensureFastIndex()` → `rebuildFastIndex()` concurrently with consensus `Commit()`, silently overwriting committed block-227773 state with stale block-224859 values.
- **[`PR #5431`](https://github.com/gnolang/gno/pull/5431) ([`tm2/adr/pr5431_concurrent_queries.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr5431_concurrent_queries.md))**: Enabling concurrent ABCI queries immediately surfaced four Go data races: an unsynchronized `app.checkState` pointer swap, unversioned `dbadapter` torn reads, torn multi-write commits, and a fatal `concurrent map read and map write` crash on `VMKeeper.gnoStore.cacheNodes`.
- **[`tm2/pkg/iavl/mutable_tree_test.go#L63`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/pkg/iavl/mutable_tree_test.go#L63)**: Dedicated Go regression documenting `fatal error: concurrent map iteration and map write`.

### What Aion gives by construction
- **Immutability by default (`:=` vs `var`, explicit `mut` parameters):** A function taking `app Ref[GnoLandApp]` without `mut` cannot mutate fields or invoke `mut` writers (`E103_IMMUTABLE_MUT`).
- **Perceus Copy-on-Write (`[]T` and `Map[K, V]`):** Passing a slice or map to a read-only query shares backing memory in $O(1)$ (`rc_inc`) and automatically copies on write if mutated — a query view cannot corrupt a live map.
- **Static & runtime aliasing/concurrency safety (`SPEC.md §5`):** Overlapping mutable borrows in a call are rejected at compile time (`E102_MUT_ALIAS`); `Ref[T]` enforces runtime exclusivity (`borrow_state`); and `Ref[T]` / mutable-capturing closures are statically `!Send`, forbidding unsynchronized cross-thread sharing of mutable state (forcing explicit `Mutex[T]`, `Chan[T]`, or immutable value snapshots).

- **Live implementation in `apps/gnoland/main.ao` (`RpcPool` + `Mutex[RpcReadSnapshot]`):** Both `gnoland start` and `gnoland consensus-val` spawn a dedicated TCP acceptor thread (with non-blocking HTTP 503 overload shedding) + **8 concurrent OS HTTP RPC worker threads** by default (`--rpc-workers`, via `thread_spawn`). Every worker thread reads ONLY an immutable `Send` value struct (`RpcReadSnapshot`, containing zero `Ref[T]` fields) published under `Mutex[RpcReadSnapshot]` after each committed block; write RPCs (`/broadcast_tx_*`) and dynamic uncached queries forward safely to the main app thread using per-request `RpcSlowWork` one-shot reply channels (`Chan[str]`) with non-blocking `chan_try_send` so a timed-out client can never desynchronize subsequent responses or deadlock consensus. Attempting to capture `Ref[GnoLandNode]` or `Ref[GnoLandApp]` in any RPC worker thread is rejected at compile time with **`E112_THREAD_UNSAFE_CAPTURE`**.

### Live Concurrent Query Benchmark (`scripts/bench_concurrent.sh`, 50 Clients × 2,000 Requests During Active Block Production)

Measured on Apple Silicon macOS hammering `/status`, JSON-RPC `abci_query` (`bank/balances`, `auth/accounts`), and `/block?height=1` with **50 concurrent clients** while blocks actively commit (the first of two runs on the same machine; in the second Go served 7,544.6 req/s and Pure-Aion 6,044.8, so neither is reliably faster):

| Client | Reqs (50 conc.) | Errors | Throughput | p50 | p99 | Blocks Committed | Live RSS |
|---|---:|---:|---:|---:|---:|---:|---:|
| **Upstream Go `gnoland`** | 2,000 | 0 | 4,578.2 req/s | 9.47 ms | 24.65 ms | +1 (no stall) | 387.4–387.9 MB |
| **Pure-Aion `gnoland` (8-worker `RpcPool`)** | 2,000 | **0** | **5,431.0 req/s** | **8.13 ms** | **18.81 ms** | **+1 (no stall)** | **14.1–14.4 MB** (~27× lower) |

### Honest caveat
- Hot read paths (`/status`, `/block` recent cache, `/validators`, `/metrics`, tracked `bank/balances/*`, `auth/accounts/*`, `vm/qpaths`) run lock-free across the worker threads from `RpcReadSnapshot`; historical `/block`/`/tx` cache misses, dynamic uncached VM queries (`vm/qeval`, `.app/simulate`, `abci_query` with `height > 0` or `prove=true`), and writes (`/broadcast_tx_*`) serialize safely onto the main app thread via per-request `RpcSlowWork` channels.
- **Not strictly like-for-like:** `bench_concurrent.sh` compares Aion serving those hot routes from its pre-built in-memory `RpcReadSnapshot` cache (without PebbleDB or Go's on-disk stdlib ASTs) against Go hitting live store.
- Even with `!Send` statically blocking `PR #5431`-style in-memory races (`checkState`/`cacheNodes`), **on-disk / external DB-handle** snapshot bugs like `#6011` (`topaz-1` fastindex DB write) are **not** prevented by host language semantics alone — they still require an explicit MVCC/snapshot architecture.

---

## 5. Boundary Panics, Sentinel Collisions & Contract Verification → SMT-Checked Safety Kernels + On-Chain `gnoprove`

### What happened in upstream `gnolang/gno` (Go)
- **Commit [`acd01fa29`](https://github.com/gnolang/gno/commit/acd01fa29) ([`tm2/adr/acd01fa29_multisig_key_structure_bounds.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/acd01fa29_multisig_key_structure_bounds.md))**: `amino.MustUnmarshal` panicked on 4 bytes of `0xff`, and `PubKeyMultisigThreshold.VerifyBytes` panicked with `index out of range [2] with length 2` when given 3 set bits and 2 signatures.
- **Commit [`acd01fa29`](https://github.com/gnolang/gno/commit/acd01fa29) ([`tm2/adr/acd01fa29_bitarray_render_bound.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/acd01fa29_bitarray_render_bound.md))**: Unbounded `Bits` varint caused `BitArray` rendering to walk past `len(Elems)`.
- **[`PR #6504`](https://github.com/gnolang/gno/pull/6504) ([`tm2/adr/pr6504_mediantime_positional_index.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6504_mediantime_positional_index.md))**: Unchecked `validators.GetByIndex(vote.ValidatorIndex)` returned `nil` on an out-of-range unauthenticated index, causing a nil-pointer dereference in `ValidateBlock` that halted **every honest validator at the same height**.
- **Commit [`acd01fa29`](https://github.com/gnolang/gno/commit/acd01fa29) ([`tm2/adr/acd01fa29_merkle_proof_nil_root.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/acd01fa29_merkle_proof_nil_root.md))**: `ComputeRootHash()` returned `nil` on error and `bytes.Equal(nil, []byte{}) == true`, making invalid Merkle proofs verify as `true` against an empty root.

### What Aion gives by construction
- **SMT-checked safety kernels (`requires`/`ensures`/`assert`/`invariant`):** Wire-length caps, varint/frame bounds, `BitArray` index guards, Merkle leaf bounds, BFT2 vote/quorum/lock-safety checks, and `gnoweb` URL/nesting guards have machine-checked `requires`/`ensures` contract obligations (`unknown=0`) discharged by `aionc` LIA + Z3. *(Optional `--gnoprove` adds Viper/Silicon `nopanic` checking outside default CI.)*
- **On-chain `gnoprove` smart-contract verification:** Beyond host safety, `aion.land`'s `VMKeeper` runs static `@requires`/`@ensures` verification on `MsgAddPackage` (and live via `POST /vm/verify` in Playground), rejecting contracts it cannot prove before deployment and attaching `cert_hash` badges to proven realms. It models builtin integer types only (wraparound included) and refuses functions with loops, `switch`, `defer`, closures, `&x` or globals. `proven` needs no trust in callers; a proof that leans on `@requires`, which nothing checks at call time, is reported as `conditional` and gets no badge.

### Honest caveat
- **SMT contract proofs in `aion.land` cover the `432` `proven_fns` safety kernels (`1,483` `requires`/`ensures`/`assert`/`invariant` obligations; `0` `nopanic` obligations in default `aionc check`)**, not every line of the Gno parser, VM interpreter, or HTTP glue (`2,145` `runtime_checked_fns`). Aion's `Ref[T]` is still nullable outside proved kernels, so nil checks in general application code rely on explicit `is_nil(...)` guards and testing, not a non-null type system.

---

## 6. Zero-GC Deterministic Ownership (`0 leaks`) vs. Go GC Heap Spikes

### What happened in upstream `gnolang/gno` (Go)
- **[`PR #6488`](https://github.com/gnolang/gno/pull/6488) ([`tm2/adr/pr6488_merkle_root_no_alloc.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6488_merkle_root_no_alloc.md))**: Hashing a single 8 MB block of 4M empty transactions allocated **1,190 MB across 24M GC heap objects**, requiring a manual stack-buffer rewrite audited with `go build -gcflags=-m`.
- **[`PR #6504`](https://github.com/gnolang/gno/pull/6504) ([`gno.land/adr/pr6504_query_budget_and_output_cap.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/adr/pr6504_query_budget_and_output_cap.md))**: Uncapped VM query rendering expanded shared references into **1.5 GB+** of heap allocations under Go's GC.

### Measured Side-by-Side Footprint (Apple Silicon macOS, same machine)

Measured directly against real upstream Go binaries (`gnolang/gno` HEAD) and Pure-Aion `./bin/*` binaries:

| Metric | Upstream Go (`gnolang/gno`) | Pure-Aion (`aion.land`) | Ratio |
|---|---:|---:|---:|
| `gnoland` binary size | 56 MB | **12.2 MB** | **4.6× smaller** |
| `gnokey` binary size | 38 MB | **1.2 MB** | **31× smaller** |
| `gnoweb` binary size | — | **9.9 MB** | — |
| Cold boot to `/status` (empty genesis) | 0.899 s | **0.05 s** | **~17× faster** |
| Resident RSS (empty genesis) | 327.8 MB | **13.6 MB** | **24× smaller** |
| Resident RSS (50-client concurrent RPC load) | 387.4–387.9 MB | **14.1–14.4 MB** | **~27× smaller** |
| Resident RSS (10,000-account + 500-block storage scale) | — | **11.0 MB peak** | Zero GC pauses |
| Resident RSS (10-realm genesis / 4-node live cluster) | — | **14–15 MB / validator** | Zero GC pauses |
| Memory leak gate | N/A (tracing GC) | **`0 leaks` enforced in CI** (`41/44` Aion pkgs + GnoVM `.gno` tests) | Deterministic drop |

### Indexed Compacting Persistent Storage Scale (`scripts/bench_storage_scale.sh`)
`packages/tm2/pkg/storage` provides CRC32C-framed `DiskKV` (with threshold-triggered crash-safe atomic WAL compaction + physical crash-tail truncation) and `DiskBlockStore` (with a fixed 24-byte/height binary `blocks.idx` offset index for $O(1)$ random-access block seeks and automatic crash rebuild):
- **10,000 accounts seeded:** `~385 ms` (~26,000 accounts/s)
- **500 blocks + 12,500 hot-account state updates committed:** `~1,061 ms` (~471 blocks/s)
- **Automatic atomic WAL compaction:** `state.db` shrunk `1,325.5 KiB → 823.1 KiB` (all 10,000 live keys verified after cold reopen)
- **$O(1)$ `blocks.idx` cold reopen:** `0 ms` (`blockstore.db.idx` = `12 KiB` for 500 heights); **100 random CRC32C-verified block seeks:** `4 ms` (~40 µs/block)
- **Cold `DiskKV` replay (10,000 live accounts):** `~651 ms`; **Peak RSS:** `11.0 MB` (measured portably via Python `resource.getrusage`)

### Honest breakdown of the RSS difference
Do **not** attribute the entire `327.8 MB → 13.6 MB` difference solely to "Aion vs. Go GC":
- **Real Aion language gains:** Zero-GC Perceus reference counting frees allocations immediately at scope exit (no `GOGC=100` ~2× live-heap multiplier, no stop-the-world mark/sweep pauses during BFT2 rounds), and the C11 runtime adds kilobytes rather than a Go runtime + reflection metadata.
- **Architectural differences that also contribute:** Upstream Go `gnoland` initializes PebbleDB LSM memtables/block caches and pre-loads/parses the on-disk `gnovm/stdlibs` AST directory at boot, whereas `aion.land`'s current `DiskKV`/`DiskBlockStore` is a leaner append/snapshot store with embedded stdlib dispatch. Under multi-gigabyte mainnet state with LSM caching, `aion.land`'s RSS would rise accordingly — while still avoiding GC headroom and pause jitter.

---

## 7. What Aion Does *Not* Automatically Solve (Honest Limits)

To keep this evaluation grounded, here are major upstream `gnolang/gno` bug classes where Aion provides **no automatic silver bullet**:

1. **Byzantine Consensus & Protocol Logic:** Equivocating `PartSetHeader` cuts ([`pr6504_byz_proposer_parts_header_halt.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6504_byz_proposer_parts_header_halt.md)), `valset:current` dry-run vs. consensus apply rules ([`pr6504_endblock_valset_power_bound.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/gno.land/adr/pr6504_endblock_valset_power_bound.md)), or peer simultaneous-open semantics ([`PR #6305`](https://github.com/gnolang/gno/pull/6305), [`pr6305_p2p_simultaneous_open.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6305_p2p_simultaneous_open.md)) are protocol-level state-machine problems. Deterministic simulation (`apps/tm2-sim`, `apps/tm2-chaos`) helps catch them, not the host type system alone.
2. **Cryptographic & Wire-Encoding Subtlety:** Ed25519 small-order public keys ([`pr6504_ed25519_small_order_keys.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6504_ed25519_small_order_keys.md)), canonical Amino encoding ([`PR #6406`](https://github.com/gnolang/gno/pull/6406), [`pr6406_canonical_tx_enforcement.md`](https://github.com/gnolang/gno/blob/88512d77066fede5efcf35fa4388fba7559db32b/tm2/adr/pr6406_canonical_tx_enforcement.md)), and `SIGN_LEDGER` JSON formatting require exact domain engineering and cross-client differential testing (`scripts/diff_testbed.sh`, `scripts/mixed_p2p_test.sh`).
3. **1:1 Gno Guest-Language Compatibility:** Re-implementing GnoVM in another language inevitably requires closing subtle Go/Gno runtime details (e.g., `make(url.Values)`, single-pass `time.Format`, `chain.Coin` struct copy metadata, [`PR #6580`](https://github.com/gnolang/gno/pull/6580) interrealm v3). Passing 52/52 unmodified upstream packages *(manual local corpus run)* and 46/46 `interrealm_6580_v3` came from disciplined differential testing against upstream, not magic.

---

## 8. Honest 1:1 Parity Status (Post-Phase V + Adversarial Hardening)

| Subsystem | Verified 1:1 Parity | Honest Remaining Differences |
|---|---|---|
| **GnoVM & Upstream Realms** | `interrealm_6580_v3` 46/46, `interrealm` 226/226, `core_run` 19/19, **52/52** unmodified upstream production packages & realms *(manual local corpus run — not yet an automated CI script)* (`boards2/v0`, `wugnot`, `coins`, `blog`, `events`, `home`, `gov/dao/*/v0`, `grc20reg/v0`, `sys/users`), plus pure-Aion gas-metered `crypto/keccak256` (Legacy Keccak-256), `crypto/modexp` (EIP-198/EIP-7823 up to 1024B via base-$10^9$ Knuth D `GnoBigInt`), and RFC 8259-hardened `encoding/json` struct-tag reflection (`json:"name,omitempty"`, `json:"-"`, `MarshalIndent`) | **Exact consensus gas (`// Gas:` `0/47`) and Amino realm object diffs (`// Realm:` `0/66`) differ from Go by design** (see `CONFORMANCE.md`), so `AppHash` does too; specialized pairing/BLS natives (`crypto/bn254`, `crypto/cometbls`, `crypto/cometblszk`) are also not yet mirrored 1:1 |
| **TM2 B+32 Merkle Store, P2P & Consensus** | Pure-Aion **`packages/tm2/pkg/bptree`** + `RootMultiStore` matching upstream Go `tm2/pkg/bptree` & `rootmulti` **byte-for-byte** across all 8 Go test vectors (empty, 1-key, 3-key, 90/10 append split, 50/50 split, 1,200-key multi-level splits, updates, 1,180 removals/merges/collapse, `SimpleHashFromMap({"base":nil,"main":bptree})` `AppHash`, and ICS23 membership/non-membership proofs). **Wire- and vote-compatible Go ↔ Pure-Aion BFT2 interop** verified in both **2-validator (`MIXED_CONSENSUS_PASS`)** and **4-validator 2-Go + 2-Pure-Aion (`MIXED_4NODE_CONSENSUS_PASS`)** over encrypted `SecretConnection` + `MConnection` (`0x20..0x23`, `0x30`, `0x40`, `0x50`): 4/4 Ed25519 `LastCommit` signatures (`Go=2, Pure-Aion=2`), identical block hashes & live `bank.MsgSend` balances across all 4 nodes, 3/4 liveness on 1-node kill, 2/4 safety halt on 2-node kill, and 4/4 restart convergence | **Not state-root (`AppHash`) co-validating with Go, and not a goal:** unmodified upstream Go `gnoland` writes 542 internal Go `gnolang.Object` AST-serialized `gnovm/stdlibs` hashes into `"main"` during `InitChain`, and GnoVM gas/realm diffs do not match Go (`0/47`, `0/66`); therefore default `consensus-val` strictly enforces `app_hash` and `last_results_hash` (for pure-Aion clusters), while mixed Go+Aion tests pass explicit `--allow-foreign-app-hash` to verify wire- and vote-compatibility |
| **Concurrent RPC, Storage & CI** | 8-worker (`--rpc-workers`) snapshot-isolated HTTP RPC pool with per-request `RpcSlowWork` reply channels and HTTP 503 overload shedding (`BENCH_CONCURRENT_PASS`: `5.4k–6.0k req/s`, 0 errors at `14.1–14.4 MB RSS` under 50 concurrent clients vs. Go's `387–388 MB`, static `!Send` isolation); indexed compacting `DiskKV` + `DiskBlockStore` wired into `gnoland start` (`blocks.idx` 24B/height $O(1)$ seeks + physical crash-tail truncation + automatic atomic WAL compaction, `BENCH_STORAGE_SCALE_PASS`: 10k accounts + 500 blocks at `11.0 MB` peak RSS); full `gnokey`, live HTTP JSON-RPC 2.0 `gnoclient`, all 14 ABCI VM queries; unified 10-stage `scripts/ci_drift_gate.sh` + GitHub Actions `.github/workflows/ci.yml` (dual-OS PR gate + nightly live Go interop) | No PebbleDB LSM storage backend yet; no hardware Ledger USB HID transport |
| **`gnoweb`** | `<gno-form>` `POST` → `303 See Other`, `<gno-foreign>` anti-phishing sandbox, `<gno-frame>`/`<gno-button>`/`<gno-icon>`, `@mention`, ordered/task lists, syntax highlighting, prefilled `$help` wallet-first CLI + `gnoconnect`/Adena meta, `--dev-mode` lockout, `/u/<username>` via `r/sys/users`, LRU cache + `ETag`/`304`, per-request CSP nonces + security headers | No IPFS gateway proxy, PR preview middleware, or upstream client-side JS bundle parity beyond core views |
