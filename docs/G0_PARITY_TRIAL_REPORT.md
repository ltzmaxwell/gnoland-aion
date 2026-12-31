# G0 Bounded 100-Block Upstream `gno.land` Parity Trial Report (Decision A2)

**Date**: 2026-12-30  
**Pinned Upstream Commit**: `gnolang/gno@b7190c08ceaa1c055993174bc11a5de78495bf35` (commit date: `2026-12-17 15:43:07 +0100`, verified clean checkout, isolated `GNOROOT`; `/tmp/upstream_gnoland` & `/tmp/upstream_gnokey` built directly from this exact checkout via `CGO_ENABLED=0 go build`)  
**Pure-Aion Client**: Production `gnoland node` + `gnokey` (`bin/gnoland`, `bin/gnokey`, pinned `aionc@7423e51d`, **ZERO `--allow-foreign-app-hash`**)  
**Shared Genesis**: Byte-for-byte identical `genesis.json` (`chain_id="dev"`, identical genesis time, identical `app_state.balances`, `app_state.txs=[]`, and identical solo Ed25519 validator key)  
**Reproducible Harness**: `scripts/verify_g0_parity_trial.sh`

---

## 1. Executive Verdict

**Byte-exact `AppHash` and `LastResultsHash` parity with upstream Go `gnolang/gno` is NOT achieved today (`0/10` tx-aligned `LastResultsHash` matches; `AppHash` diverges immediately at Block 2 on an empty chain with zero transactions, `02f0817e...` vs `6b2a0fef...`).**

Crucially, the gap is **NOT** in the B+32 Merkle tree (where Aion's `packages/tm2/pkg/bptree` already passes Go-vector hash tests), nor in Block 1 `AppHash` timing (production `gnoland node` already matches Go's empty `""` Block 1 `AppHash`). Instead, the gap is dominated by:
1. **GnoVM per-object Amino KV persistence (`oid:`/`rlm:`/`typ:`/`nod:`/`pkg:`) & byte-exact storage deposit/unlock accounting**,
2. **Exact instruction/store/AnteHandler gas metering** (measured live: gas divergence causes BOTH a DeliverTx state split at `800k` gas AND a CheckTx `sequence` desync at `5k` gas!),
3. **Keeper store layout & `LastResultsHash` concrete Amino error/event encoding**,
4. **Default validator key type** (upstream `b7190c08` switched default consensus validator keys to `/tm.PubKeySecp256k1`, whereas Aion `gnoland node` currently supports `/tm.PubKeyEd25519` only), and
5. **Continuous upstream drift** (**286** consensus/state-critical commits in the 12 months prior to `b7190c08`, including **243** in `gnovm/` alone — ~20/month).

Per **Decision A2 (Recorded 2026-12-31)**, **Option 1 (`SCOPED`)** has been formally selected: `aion.land` advances as an independent, industry-grade L1 chain built on `M0–M6` while preserving tested client/wallet/contract interop with `gno.land` and **deferring mixed-validator `G1+`**. See §6 for the recorded options and rationale.

---

## 2. Live Measured Differential Results

Both upstream Go `gnoland` (`b7190c08`) and pure-Aion production `gnoland node` booted from the **exact same `genesis.json`** (verified before any tx: `account_number=0`, `test1` balance `10000000000000ugnot`). Identical pre-signed Amino `std.Tx` payloads were broadcast to both nodes across 100+ blocks:
- **Phase A (`tx0..tx6` + 3 deterministic failures)**: 2 bank sends, 1 stateful Gno realm deploy (`map[string]*Account`, struct pointers, slices, closures, `delete`, `chain.Emit`, `Render`, `qeval`), 4 stateful calls, CheckTx bad sequence, DeliverTx insufficient funds, and DeliverTx realm runtime panic.
- **Measured Pre-Gas-Split State Checkpoint**: Queried `Render()`, `Ops()`, `sequence`, and balances **before** introducing gas-boundary transactions.
- **Phase B (`fail4` + `fail5`)**: `fail4_deliver_oog_800k` (`--gas-wanted 800000`) and `fail5_checktx_oog_5000` (`--gas-wanted 5000`) to test both DeliverTx and CheckTx gas boundaries.

> **Methodology Note (Block-Height Alignment)**: Because two live single-node BFT2 processes commit independent empty blocks between RPC broadcasts (txs landed at heights `19..206` on Go vs `34..215` on Aion), a strict 100-block height-for-height `AppHash` check on live chains cannot isolate per-tx state diffs after Block 2. Instead, we compare: (a) **Block 1 & Block 2 empty-chain `AppHash`** (zero txs, guaranteed aligned), (b) **empty-block `LastResultsHash`** (every height whose predecessor had 0 txs), and (c) **tx-aligned `LastResultsHash`** comparing Go's `header[h_go + 1].last_results_hash` directly against Aion's `header[h_aion + 1].last_results_hash` for each committed tx (asserting `"last_results_hash"` is present and non-empty in both nodes' `/block` JSON!).

### 2.1 Header & State Summary *(Measured)*

| Metric | Upstream Go (`b7190c08`) | Pure-Aion (`gnoland node`) | Exact Match? |
| --- | --- | --- | --- |
| Block 1 `AppHash` (genesis lag) | `""` | `""` | **Yes** |
| Block 2 `AppHash` (after InitChain, 0 txs) | `02f0817e7f32d28855b7cecd7d071afe663538ad2222a4c0ea2f024b0c91007a` | `6b2a0fefd3b2798e561211da3da3769591d8992f8c9b35df60ea639116c4c14f` | **No** |
| Empty-block `LastResultsHash` | `""` (all empty predecessors) | `""` (all empty predecessors) | **Yes** |
| **Tx-aligned `LastResultsHash` (`H_tx + 1`)** | 10 non-empty committed tx blocks | 10 non-empty committed tx blocks | **`0 / 10`** |
| **Pre-gas-split `Render()`** *(measured after `tx6`)* | `ops=4 alice=150 bob=-1` | `ops=4 alice=150 bob=-1` | **Yes** |
| **Pre-gas-split `test1` `sequence`** | `9` | `9` | **Yes** |
| **Pre-gas-split `test2` balance** | `10000000013122ugnot` | `10000000013122ugnot` | **Yes** |
| **Pre-gas-split `test1` balance** | `9999989973778ugnot` | `9999990845378ugnot` | **No (`-871,600 ugnot` deposit delta)** |
| **Post-gas-split `Render()`** *(after `fail4` + `fail5`)* | `ops=4 alice=150 bob=-1` | `ops=5 alice=151 bob=-1` | **No (live OOG state split!)** |
| **Post-gas-split `test1` `sequence`** | `10` (`fail5` rejected in CheckTx) | `11` (`fail5` included in block `215`) | **No (live CheckTx sequence desync!)** |

### 2.2 Transaction-by-Transaction Differential Table *(Measured — Matched by Tx Hash & `header[h+1].last_results_hash`)*

| Tx Label | Go Result (`GasUsed`) | Aion Result (`GasUsed`) | Go `LHR[h+1]` (prefix) | Aion `LHR[h+1]` (prefix) | Observed Divergence |
| --- | --- | --- | --- | --- | --- |
| `tx0_msg_send` | OK, `data=""`, `ev=1` (`/bank.TransferEvent`), `1,237,214` | OK, `data=""`, `5,750` | `6d6b92f230127974` | `6e340b9cffb37a98` | Missing `/bank.TransferEvent`; 215x gas delta |
| `tx1_msg_addpkg` | OK, `data=""`, `ev=1` (`/tm.StorageDepositEvent`), `4,956,367` | OK, `data="deployed:..."`, `44,411` | `376578bc579c2c70` | `6c42840b03381d9d` | `Data` differs; missing `/tm.StorageDepositEvent` |
| `tx2_call_credit_alice_100` | OK, `data="(100 int64)\n\n"`, `ev=2`, `2,824,059` | OK, `data="100"`, `7,695` | `488a7478baf96c8d` | `9bf74605f1802fa0` | Typed Gno `Data`; missing `pkg_path` & deposit event |
| `tx3_call_credit_bob_250` | OK, `data="(250 int64)\n\n"`, `ev=2`, `2,909,472` | OK, `data="250"`, `7,090` | `69dbcf133f601c59` | `9a8394798d54993c` | Same as `tx2` |
| `tx4_call_credit_alice_plus50` | OK, `data="(150 int64)\n\n"`, `ev=2`, `2,827,674` | OK, `data="150"`, `6,062` | `7812661eaf104d81` | `56eb6e31e7e5c627` | Same as `tx2` |
| `tx5_call_delete_bob` | OK, `data="(true bool)\n\n"`, `ev=2` (`+StorageUnlockEvent`), `2,249,740` | OK, `data="true"`, `5,749` | `9845d72012ee6e1b` | `625b61a660a103c6` | Go frees storage & emits `/tm.StorageUnlockEvent` |
| `fail1_checktx_bad_seq` | CheckTx `/std.UnauthorizedError` (`h=0`) | CheckTx rejected (`h=0`) | — | — | Both rejected pre-block (seq unchanged) |
| `fail2_deliver_insufficient_funds` | DeliverTx `/std.InsufficientCoinsError`, `623,728` | DeliverTx `code=5`, `5,770` | `5d7885908c51a982` | `75707a1ad1e96eda` | Go encodes concrete error type; Aion encodes `"5"` |
| `fail3_deliver_realm_panic` | DeliverTx `/abci.StringError("g0_intentional_panic")`, `1,072,844` | DeliverTx `code=5`, `5,460` | `eb6a8532229ba11c` | `75707a1ad1e96eda` | **Note**: Aion `fail2` & `fail3` hash identically (`75707a1a...`) because `deliver_result_bytes` hashes `i64_to_str(code)`! |
| `tx6_post_fail_send` | OK, `data=""`, `ev=1` (`/bank.TransferEvent`), `932,941` | OK, `data=""`, `5,810` | `7b471f0bb163808f` | `6e340b9cffb37a98` | Go `tx0` != `tx6` LHR (event attrs differ); Aion both `SHA256(0x00)` |
| `fail4_deliver_oog_800k` | **DeliverTx `/std.OutOfGasError`**, `858,072` | **OK (`data="151"`)**, `6,042` | `69603726bf4579a3` | `6ac1196200abd9e2` | **Live execution & state split** (`ops=4,alice=150` vs `ops=5,alice=151`) |
| `fail5_checktx_oog_5000` | **CheckTx `/std.OutOfGasError` (`h=0`, seq=10)** | **DeliverTx OOG (`h=215`, seq=11)** | — | `75707a1ad1e96eda` | **Live mempool & sequence desync** (`seq=10` vs `seq=11`) |

*(Note on event attribution: production `gnoland node`'s `/tx?hash=` JSON does not serialize `Events`, so Aion's event differences — emitting `chain.Emit` realm events at `packages/aionland/pkg/sdk/vm/keeper.ao:394` while omitting `pkg_path`, `/bank.TransferEvent`, `/tm.StorageDepositEvent`, and `/tm.StorageUnlockEvent` — are verified from code inspection of `packages/tm2/pkg/bft/state/state.ao:133-170`, `scripts/diff_testbed.sh`, and consistent with the diverging `LastResultsHash` values above.)*

---

## 3. Root-Cause Audit: Separating Tree from Data

Every gap is tagged by evidence class (**Measured**, **Read from Code**, or **Unknown**):

| Layer | Evidence Class | Upstream Go (`b7190c08`) | Pure-Aion (`gnoland-aion`) | Assessment |
| --- | --- | --- | --- | --- |
| **1. B+32 Tree & MultiStore Hashing** | **Measured** (`aionc test`) | `tm2/pkg/store/bptree` + `rootmulti.Commit()` | `packages/tm2/pkg/bptree` (`4 tests, 0 leaks`, incl. 1,200-key Go vectors) + `packages/tm2/pkg/store` (`4 tests, 0 leaks`, 1-key combined `rootmulti` Go vector `6e8a5dfb...`) | **Unit-tested against Go vectors** (caveat: combined `rootmulti` test covers 1 key, not whole-chain write history replay yet). |
| **2. `BaseApp` Store Mounts** | **Read from Code** (`gno.land/pkg/gnoland/app.go:98-124` vs `packages/tm2/pkg/sdk/baseapp.ao:37-41`) | 2 stores: `"main"` (`bptree`) + `"base"` (plain `dbadapter`). All keepers share `"main"`. | 5 IAVL+ stores: `"main"`, `"auth"`, `"bank"`, `"params"`, `"vm"`. | **Medium** — rewire `BaseApp` to `RmsMountBptreeStore("main")` + `RmsMountPlainStore("base")`. |
| **3. `auth` / `bank` / `params` KV Layout** | **Read from Code** (`tm2/pkg/sdk/auth/consts.go`, `bank/balance.go`, `bank/supply.go` vs `packages/tm2/pkg/sdk/sdk.ao`) | Amino `BaseAccount` (holding gas denom), split `BalanceKey` for non-gas denoms, `SupplyKey`, `params` all under `"main"`. | Custom key prefixes (`AuthAcctKey`, `global/next_acc_num`, etc.) across separate IAVL stores. | **Medium** — must match exact keys, write order, and Amino bytes to reproduce Block 2 `02f0817e...`. |
| **4. `LastResultsHash` (`ABCIResult`)** | **Read from Code & Measured** (`tm2/pkg/bft/types/results.go:14-18` vs `packages/tm2/pkg/bft/state/state.ao:133-170`) | Amino `ABCIResult{Error, Data, Events}` with concrete error types, typed Gno `Data`, `pkg_path`, `/bank.TransferEvent`, `/tm.StorageDepositEvent`, `/tm.StorageUnlockEvent`. | `deliver_result_bytes` hashes `i64_to_str(code)` for all errors, omits `pkg_path`, omits bank/storage events, puts `"deployed:..."` / raw strings in `Data`. | **Medium** (coupled to #5 & #6). |
| **5. Gas Metering & AnteHandler** | **Measured** | Instruction-level GnoVM CPU + store-byte + `bptree` depth + `txSize` + `sigVerify` gas (`~623k–4.95M` per tx). | Custom gas schedule (`~5k–44k` per tx — ~100x–450x lower). | **Large** — any boundary mismatch causes live CheckTx seq desync (`fail5`) or DeliverTx state split (`fail4`). |
| **6. GnoVM Per-Object Amino Persistence & Storage Deposits** | **Read from Code & Measured** (`gnovm/pkg/gnolang/store.go:1613-1667` vs `packages/aionland/pkg/sdk/vm/keeper.ao:669-938`) | Persists EVERY live heap object, Realm, Type, AST Node, Package Index, and stdlib/realm MemPackage as Amino KV records (`oid:`, `rlm:`, `typ:`, `nod:`, `pkgidx:`, `pkg:`) in `"main"`, charging/unlocking exact byte deltas (`-871,600 ugnot` delta measured). | Persists 5 summary metadata keys (`pkg/status/`, `pkg/hash/`, `pkg/root/`, `pkg/deposit/`, `pkg/cert/`) in `"vm"` using internal `gnovm.StoreRootHash(m.Store)`. | **VERY LARGE (dominant cost)** — requires matching Go's exact Amino serialization for every object, map, slice, closure, pointer, type, AST node, and stdlib file. |
| **7. Validator Consensus Key Type** | **Measured** | Default validator key switched to `/tm.PubKeySecp256k1` (Ed25519 still optional). | `gnoland node` supports `/tm.PubKeyEd25519` only (`main.ao:4362`). | **Small–Medium** — must add `/tm.PubKeySecp256k1` consensus vote/proposal signing & verification to join default upstream validator sets. |
| **8. Unmeasured Surface** | **Unknown** | EndBlock gas-price EMA / block-limit updates; cross-realm `ObjectID` allocation order across complex interfaces/closures; target mainnet commit vs `b7190c08`. | Not yet audited at byte level. | **Unknown** — prohibits an honest fixed total effort quote for full `G1+` today. |

---

## 4. Architectural Question: Extend Aion GnoVM vs. Separate Go-Compatible Layer

The pre-decision roadmap specifically asked G0 to weigh two designs for `G1+`:
1. **Design A — Extend Aion's existing `packages/gnovm` & `BaseApp` in place** to carry Go's exact `ObjectID`/`TypeID`/`Location` Amino serialization, Go's exact gas meter, and Go's `"main"` `bptree` KV schema.
   - *Pros*: Single VM codebase; no duplicate interpreter to maintain.
   - *Cons*: Couples our standalone `aion.land` chain (its lean gas model, Perceus RC runtime, and Z3 `gnoprove` proofs) to every internal Go GnoVM refactor (~20 commits/month). Any upstream AST/object encoding tweak immediately forces churn across Aion's core VM and proof certificates.
2. **Design B — Keep Aion's native `gnoland-aion` engine clean, and build a dedicated Go-parity persistence/gas adapter layer (`--compat=gnoland`)** behind an explicit feature/store boundary.
   - *Pros*: Isolates standalone `aion.land` from upstream churn; allows clean regression gating without destabilizing our own L1 chain.
   - *Cons*: Still cannot escape the core problem — a "persistence adapter" must still reproduce Go's exact `ObjectID` allocation order, AST node layout, and instruction-level gas counts *inside* GnoVM execution, so in practice it still leaks deep into VM internals AND doubles the maintenance surface.

**Architectural Takeaway**: Because GnoVM's `AppHash` commits directly to Go's internal heap-object & AST Amino representation and instruction-level gas counters, **neither Design A nor Design B is cheap**, and both inherit the permanent upstream-tracking tax measured below.

---

## 5. Measured Upstream Drift & Operational Risk

Measured directly from `git rev-list` on `gnolang/gno` prior to pinned `b7190c08` (`2026-12-17`):
- **Total commits (last 6 months)**: `313`
- **Total commits (last 12 months)**: `735`
- **Consensus / state-critical commits (last 12 months)** (`gnovm/`, `tm2/pkg/store/`, `tm2/pkg/sdk/`, `gno.land/pkg/sdk/`): **`286` commits (~24/month)**:
  - `gnovm/`: **`243` commits (~20/month)**
  - `tm2/pkg/sdk/` + `gno.land/pkg/sdk/`: **`103` commits (~8.6/month)**
  - `tm2/pkg/store/`: **`20` commits (~1.7/month)**

In BFT2 consensus, **any 1-byte state or gas divergence halts the chain** if mixed-client validators hold `>= 1/3` voting power. Shipping a production mixed-validator second client therefore requires a permanent upstream-tracking cadence able to ship matching binaries before every upstream upgrade height.

---

## 6. Decision A2 Outcome & Options Considered

> **Recorded Decision (2026-12-31): Option 1 — `SCOPED` SELECTED.** Mixed-validator byte-exact `G1+` is deferred; active engineering proceeds directly to standalone `aion.land` pre-mainnet hardening & ecosystem differentiation (`P1–P2` in `docs/ROADMAP_SECOND_CLIENT.md`).

With **M0–M6 built and passing their CI verification gates** (multi-day multi-machine soak, external security audit, and standalone `gnoland export` CLI still open before high-value public mainnet launch), the three options evaluated were:

### Option 1 — **SCOPED (Selected): Focus on Standalone `aion.land` Chain + Keep Tested Client/Contract Interop (Defer Mixed-Validator `G1+`)**
- Run `aion.land` as an independent L1 chain powered by `M0–M6` (with Z3-proven core kernels as bounded in `docs/SECURITY_AUDIT_CHECKLIST.md` §4).
- Preserve the **tested** compatibility surface with `gno.land`: BIP-39 `gnokey` wallets, Amino `std.Tx` wire signing, JSON-RPC 2.0, and core Gno realm execution semantics (continuously gated by `scripts/diff_testbed.sh` — noting explicitly that gas schedule, storage deposits, typed `DeliverTx` return formatting, error types, and `AppHash` intentionally differ).
- Connect `aion.land` <-> `gno.land` via a future cross-chain relayer / IBC-style bridge *(not yet implemented; tracked as future work)* instead of sharing a single BFT2 validator set.
- **Why Recommended**: Zero exposure to upstream Go's ~24 state-critical commits/month, zero mixed-validator chain-halt risk, and no dependence on upstream releases; public mainnet launch still waits on the multi-day multi-machine soak and external security audit.

### Option 2 — **Bounded `G1a` Throwaway Probe (Strict Gate Before Any Full `G1+` Commitment)**
- Do **NOT** commit to full `G1+` yet. Fund ONE strictly time-boxed probe switching `BaseApp` to `("main"=bptree, "base"=plain)` and matching Go's `auth`/`bank`/`params` Amino KV layout + `/bank.TransferEvent`.
- **Pass Threshold**: Reproduce upstream Go's exact Block 2 empty-chain `AppHash` (`02f0817e...`) and plain `MsgSend` `AppHash` + `LastResultsHash` byte-for-byte on a throwaway branch within the time budget, plus a replay of Go's actual Block 1–2 write log into Aion's `bptree` — then re-evaluate before touching GnoVM per-object Amino serialization.

### Option 3 — **Full `G1+` Byte-Exact Second Client Commitment**
- Commit to full byte-exact `AppHash` + `LastResultsHash` parity (including GnoVM per-object Amino KV persistence `oid:`/`rlm:`/`typ:`/`nod:`/`pkg:`, exact Go gas metering, storage deposit/unlock accounting, `/tm.PubKeySecp256k1` validator support, and permanent upstream release tracking). Per Decision A4, `--allow-foreign-app-hash` remains strictly forbidden in production under all options.
