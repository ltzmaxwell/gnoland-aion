# Aion Conformance & Verification Report (`v0.8.0-dev`)

Generated from `eval/ledger_manifest.json`, `./bin/gnovm`, and `../aion/bin/aionc` (`aion-lia-smt-v2`).
Every number below is measured directly against the **FULL** upstream test suite (`3,251` non-extern GnoVM filetests + `1,229` upstream-Clean `#6344` Go corpus files = `4,480` files) under strict multi-section oracles (`// Output:`, full multi-line `// Error:`, `// TypeCheckError:`, `// Realm:`, `// Gas:`, `// Stacktrace:`).

**What the numbers do and do not say**

- **Engine:** the ledger runs the bytecode engine (`bc_vm.ao`, the runner's default). On-chain deploys (package variables and `init`), `MsgCall`, `MsgRun` and `vm/qeval` / `vm/qrender` run on the same engine. The older tree-walking engine (`gnovm --engine=ast`) is kept for comparison only: it is not scored and not used on chain.
- **Error positions are not compared:** for `// Error:` and `// Stacktrace:` the ledger removes a leading `path.gno:line:col:` from the expected text before comparing (`normalize_go_ast_debug` in `eval/ledger.py`). `658` of the `1187` filetests with an `// Error:` section carry such a position; `547` of the `1003` that count as Clean do, so for those `547` the message is checked but the line and column are not. `// TypeCheckError:` compares the line, not the column.
- **State-root (`AppHash`) and gas parity with Go `gnoland`:** `aion.land` runs its own zero-GC L1 chain natively (`M0–M6` complete). Following the completed `G0` 100-block parity trial (`docs/G0_PARITY_TRIAL_REPORT.md`), **Decision A2 selected Option 1 (`SCOPED`)**: byte-exact mixed-validator Go `AppHash` / `// Gas:` / `// Realm:` parity (`G1+`) is deferred (see [`docs/ROADMAP_SECOND_CLIENT.md`](docs/ROADMAP_SECOND_CLIENT.md)). The `// Realm:` and `// Gas:` files stay in the count below as failures, so the totals are never flattered.

## 1. Full-Denominator Upstream GnoVM / Go Conformance Ledger (`4,480` Files)

- **Total tracked upstream files:** `4480` (`3251` all non-extern `gnovm/tests/files/**/*.gno` + `1229` upstream-Clean `#6344` `gocorpus` out of `2,500` total; `1,205` upstream `Unsupported`, `52` `KnownIssue`, `14` `KnownDivergence`; every file SHA-256 pinned)
- **Clean (strict multi-section match, `0` Perceus RC leaks, `0` OOG fakes):** `4031 / 4480` (`90.0%`)
  - All upstream GnoVM filetests (`3,251` non-extern): `2839 / 3251` (`87.3%`)
  - Upstream-Clean `#6344` Go corpus (`1,229`): `1192 / 1229` (`97.0%`)
- **KnownIssue (explicitly tracked, never hidden):** `449 / 4480` (`10.0%`)
- **PR `#6495` + PR `#6580` Interrealm Security Suite (under strict `TypeCheckError`):** **`226 / 226` (`100.0%`)**
- **Strict consensus oracle status:** `// TypeCheckError:` `559/688`, `// Gas:` `0/47`, `// Realm:` `0/66`, `// Stacktrace:` `18/30`
- **Two-sided ledger drift:** `0`; every file's result matches the manifest. `fixedbugs/issue34395.go` is KnownIssue: it needs a 100-million-element array, which the per-transaction memory limit refuses

| Bucket | Clean | Total | Rate | Honest Notes |
| :--- | ---: | ---: | ---: | :--- |
| `core_run` | 19 | 19 | 100.0% | Core `a0..a19` GnoVM runtime filetests |
| `gnovm_assign_unnamed` | 92 | 94 | 97.9% | Upstream `assign_unnamed_type/*.gno` untyped/unnamed assignability matrix |
| `gnovm_gas` | 1 | 48 | 2.1% | Upstream `gas/*.gno` exact consensus gas-schedule tests (`// Gas:`, `0/47` on files with `// Gas:` directives) |
| `gnovm_recover_misc` | 7 | 9 | 77.8% | Upstream `recover/`, `revive/`, `exploit/`, `govdao/` tests |
| `gnovm_storage` | 3 | 12 | 25.0% | Upstream `storage/*.gno` Amino/store persistence tests (`// Realm:`) |
| `gnovm_top_general` | 1514 | 1751 | 86.5% | All remaining top-level upstream `gnovm/tests/files/*.gno` tests |
| `gnovm_types` | 465 | 483 | 96.3% | Upstream `types/*.gno` type-system & typechecker tests |
| `gocorpus_6344_compile` | 363 | 363 | 100.0% | Go/Gno #6344 valid compile checks (`--check-only`) |
| `gocorpus_6344_errorcheck` | 408 | 439 | 92.9% | Go/Gno #6344 line-accurate negative typechecker tests |
| `gocorpus_6344_run` | 421 | 427 | 98.6% | Go/Gno #6344 runtime execution tests |
| `interrealm_6495_ctw` | 14 | 14 | 100.0% | PR #6495 crossing / call-through-wrapper rules |
| `interrealm_6495_lend` | 135 | 135 | 100.0% | PR #6495 lent-closure & callback isolation |
| `interrealm_6495_recover` | 31 | 31 | 100.0% | PR #6495 cross-boundary panic/recover |
| `interrealm_6580_v3` | 46 | 46 | 100.0% | PR #6580 v3 mut/scoped/ro rules (strict `--check-only` `// TypeCheckError:` verified) |
| `zrealm_general` | 512 | 609 | 84.1% | All 609 upstream general `zrealm_*` realm state/storage/banker/cross tests |
| **TOTAL** | **4031** | **4480** | **90.0%** | **Two-sided SHA-256 verified, 0 Perceus leaks, 0 drift** |

## 2. Transparent Proof & Trust Audit (`trust_summary`)

Per [`aion`](https://github.com/ltzmaxwell/aion) `DESIGN.md` Law 5 (in sibling repo `../aion`), every certificate explicitly separates:
- **`proven_fns`**: functions with machine-checked `requires`/`ensures`/`assert`/`invariant` obligations discharged by `aion-lia-smt-v2` (native `bool`, fixed-width `i8..u64` bounds, QF_LIA + bitmask bounds, Z3 SMT). **Note on `nopanic`:** default `aionc check` discharges `requires`/`ensures`/`assert`/`invariant` obligations (`0` `nopanic` obligations); verifying `nopanic` annotations requires optional external `--gnoprove` (Viper/Silicon), which is not run in default CI.
- **`runtime_checked_fns`**: normal functions without static contracts, still memory-safe via Perceus RC + dynamic exclusivity + bounds/null checks at runtime.
- **`unsafe_fns`**: functions using `extern "C"` / raw FFI.

### 2a. Full `aion.land` Certified Package Summary (Live `bin/.certs/*.cert.json`)

All 44 `aion.land` packages (`42` production packages + `2` top-level legacy facades `packages/tm2` and `packages/aionland`) certify with `status=proven unknown=0` purely via `../aion/bin/aionc` + Z3 (no Docker/Silicon container required; optional `GNOPROVE=1`):

| Package Group | Certified Packages | Cert Status | Proven Obligations | Solver Breakdown | `proven_fns` | `runtime_checked_fns` | `unsafe_fns` |
| :--- | ---: | :--- | ---: | :--- | ---: | ---: | ---: |
| `packages/gnovm` | 1 | `proven` | 500/500 | 497 builtin + 3 Z3 | 104 | 774 | 0 |
| `packages/tm2` (`tm2` + 28 subpackages) | 29 | `proven` | 780/780 | 779 builtin + 1 Z3 | 269 | 953 | 0 |
| `packages/aionland` (`aionland` + 13 subpackages) | 14 | `proven` | 203/203 | 203 builtin | 59 | 418 | 0 |
| **TOTAL (`aion.land`)** | **44** | **`proven`** | **1,483/1,483** | **1,479 builtin + 4 Z3 (`unknown=0`)** | **432** | **2,145** | **0** |
| `../aion/packages/llm` *(AI precompile dep)* | 1 | `proven` | 189/189 | 189 builtin | 102 | 152 | 0 |

**Transitive CLI reachability (`proof_use.py --strict`):** in `packages/gnovm`, **104 of 104** proved functions (`500 of 500` obligations) are transitively reachable from production CLI entrypoints (`apps/gnoland`, `apps/gnokey`, `apps/gnoweb`), enforced on every run by `python3 scripts/proof_use.py --strict bin/.certs/gnovm.cert.json` inside `scripts/verify_aionland.sh`. Library packages in `packages/tm2` and `packages/aionland` still include utility helpers and the 2 legacy facades not all called directly by the 3 CLI mains; inspect any cert with `python3 scripts/proof_use.py bin/.certs/*.cert.json`.

*(Top-level facade & bundle breakdown: `packages/tm2` facade = `49/49` [12 `proven_fns`, 57 `runtime_checked_fns`, 0 `unsafe_fns`]; `packages/aionland` facade = `47/47` [9 `proven_fns`, 12 `runtime_checked_fns`, 0 `unsafe_fns`]. Excluding the 2 legacy facades, the 42 production packages contain `1,387` obligations [`411` `proven_fns`, `2,076` `runtime_checked_fns`]. `make gnosight-certs` signs & exports the 3 top-level packages [`gnovm` + `tm2` facade + `aionland` facade = `596` obligations] with an ephemeral keypair unless `--sign-key`/`--pub-key` are supplied.)*

## 3. Verification Negative Checks (Live CI)

Rather than relying on legacy pre-extraction scripts, live CI directly verifies fail-closed rejection on every run:
1. **On-chain `gnoprove` negative gate:** `./bin/gnovm prove packages/gnovm/tests/gnoprove/buggy_vault.gno` must fail with `status:      failed`, and `scripts/testchain.sh demo` submits `buggy_vault.gno` via `MsgAddPackage` into Charlie's own namespace and asserts `DeliverTx` rejects it specifically with a `gnoprove` postcondition failure.
2. **Certificate supply-chain negative gate (`scripts/export_gnosight_certs.sh`):** rogue Ed25519 pubkey must fail with `E306_CERT_SIGNATURE_INVALID`, and tampered certificate payload must fail with `E304_CERT_INVALID`.
3. **BFT2 simulator & chaos shrinker (`make tm2-sim-bug`, `apps/tm2-chaos/main.ao`):** injecting `--inject-bug=skip-quorum` into `apps/tm2-sim/main.ao` is caught and auto-shrunk, and `apps/tm2-chaos/main.ao` fuzzes real `packages/tm2/pkg/bft/consensus` under both honest and Byzantine (`--byz 1`) equivocation.

## 4. Honest Current Limitations (`v0.8.0-dev`)

The first two are current gaps on the deferred `G1+` `gno.land` mixed-validator state-root parity track (tracked transparently below):

- **Consensus gas (`// Gas:`) is `0 / 47`:** `packages/gnovm` uses rough opcode/native step metering, not upstream GnoVM's exact OpCode + allocator + store gas schedule (`op_exec.go`).
- **Amino realm state diffs (`// Realm:`) are `0 / 66`:** `packages/gnovm` does not emit Go's Amino JSON `ObjectID` / `ObjectHash` / `finalizerealm` object diffs.
- **Panic stack traces (`// Stacktrace:`) are `18 / 30`:** `machine.ao` / `bc_vm.ao` track call frames (`pkg/file:line`), while nested multi-panic elision and full AST call-argument printing remain incomplete.
- **Static `// TypeCheckError:` coverage is `559 / 688`**, and `gnovm_types` (`465/483`), `gnovm_assign_unnamed` (`92/94`), and `zrealm_general` (`512/609`) remain actively tracked.
- **`eval/ledger.py` oracle scope:** `// Storage:`, `// Preprocessed:`, and `// Events:` filetest sections are not yet graded; on tests having both `// Output:` and `// Error:`, `// Error:` is graded; `gocorpus` `compile` checks run `--check-only` without bytecode emission; and some `errorcheck`/`TypeCheckError` fallbacks use curated message-class matchers rather than exact Go compiler wording.
- **Verification scope is QF_LIA + bit-width/bitmask bounds on `requires`/`ensures`/`assert`/`invariant` (`0` `nopanic` obligations in default `aionc check`), not full dependent types or heap separation logic.** Most functions in `packages/gnovm` (`774` `runtime_checked_fns` vs. `104` `proven_fns`, all 104 transitively reachable from production CLI mains) are checked at runtime rather than statically proven; `trust_summary` reports this ratio openly.
- **No `v1.0.0` yet:** Language/stdlib APIs remain pre-1.0 (`v0.8.0-dev`) to leave room for future ergonomics improvements.
