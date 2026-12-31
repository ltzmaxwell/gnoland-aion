# gnoland-aion Mainnet Security Audit & Launch Readiness Checklist

This checklist defines the pre-mainnet security audit scope, explicit trust boundaries, threat models, fuzzing targets, and incident response procedures for operating an industry-grade `gnoland-aion` L1 blockchain.

---

## 1. Cryptographic, Key Isolation & Consensus Safety

- [x] **Real OS CSPRNG Key Generation**: `gnoland secrets init` and `gnoland signer init` source 32-byte Ed25519 seeds from OS CSPRNG (`/dev/urandom` / `getentropy`) and fail closed on zero or short reads. Production `gnoland node` rejects deterministic dev keys.
- [x] **Public-Key-Only Genesis Ceremony**: `gnoland genesis init` takes validator public keys (`--validator name=<PUBKEY_B64>:<POWER>`) only — private keys never enter genesis tooling or config repos. Operators verify printed `sha256=` out-of-band across all validators.
- [x] **Unique `chain_id` Policy**: Every network launch or reset uses a globally unique `chain_id` to prevent cross-chain replay of signed votes as double-sign evidence.
- [x] **Single-Home `flock(2)` Lock**: `gnoland node` and `gnoland signer start` acquire non-blocking exclusive `flock(2)` (`O_CREAT|O_RDWR|O_CLOEXEC|O_NOFOLLOW`, never unlinked) before touching state/blockstore/WAL and exit `75` (`EX_TEMPFAIL`) on contention. **Requirement**: Never store `--home` on NFS/network filesystems; never copy `priv_validator_key.json` onto two hosts.
- [x] **Out-of-Process Remote Signer (`gnoland signer`)**:
  - Private signing key lives under a separate OS user (`gnoland-signer`, `LimitCORE=0`, `UMask=0077`) or isolated host.
  - Private key files (`priv_validator_key.json`, `signer_node_key.json`) are created under `umask(0077)` and explicitly `chmod(0600)`.
  - Mutually authenticated TM2 STS `SecretConnection` pins both `--allow-peer <VALIDATOR_NODE_ID>` and `--remote-signer <SIGNER_NODE_ID>@host:port`.
  - Monotonic `(Height, Round, Step)` persisted via `WriteFileAtomic` (temp file + `fsync(file)` + atomic `rename` + `fsync(parent_dir)`) **before** releasing any signature.
  - Missing or corrupt `priv_validator_state.json` fails closed (never auto-initializes at height 0).
  - `gnoland signer init` refuses to overwrite existing `priv_validator_key.json` or `priv_validator_state.json` even with `--force`.
  - Validator verifies returned Ed25519 signature over its **own** requested vote/proposal payload + returned timestamp before broadcasting.
  - Bounded `--max-height-jump` (default `10000`) prevents a compromised validator host from jamming the signer watermark to `10^15`.

---

## 2. Governance & Upgrade Authority Threat Model

`gnoland-aion` supports two high-privilege on-chain authority addresses configured at genesis:
- `--valset-authority <G1_ADDR>` (authorizes `MsgUpdateValidator`: validator add/remove/power changes)
- `--param upgrade/authority=<G1_ADDR>` (authorizes `MsgScheduleUpgrade`: coordinated `rules_version` halts/transitions)

### Threat Model & Blast Radius
| Compromise Scenario | Impact | Required Mainnet Mitigation |
| --- | --- | --- |
| Compromised `--valset-authority` key | Attacker can propose malicious validator changes (`> 2/3` power) or removals (sole non-tombstoned validator removal is blocked). | **NEVER use a single hot EOA on mainnet.** Create an offline `M-of-N` (`N <= 7`) multisig authority with `gnokey multisig create` (signed offline via `gnokey multisig sign` + `combine`), set `--valset-timelock <BLOCKS>` so queued updates fire `GnolandValsetUpdatePending` (`aionland_valset_pending_count > 0`) with lead time to inspect `/abci_query_raw?path=valset/pending` and cancel via `MsgCancelValsetUpdate`, and separate `--valset-authority` from `upgrade/authority`. |
| Compromised `upgrade/authority` key | Attacker can schedule an unsupported `rules_version` at height `U >= cur + upgrade/min_lead_blocks`. | Use a separate cold `M-of-N` multisig for `upgrade/authority`, configure `--upgrade-min-lead <BLOCKS>`, monitor `GnolandUpgradeScheduled` (`aionland_upgrade_scheduled_height > 0`), and cancel unauthorized schedules before height `U` via target-bound `MsgCancelUpgrade` (or recover at `U - 1` via `gnoland export`). |
| Compromised validator host (with remote signer) | Attacker cannot extract `priv_validator_key.json` and cannot double-sign past heights/rounds, **but** can withhold votes (liveness impact) or request signatures for future valid heights within `--max-height-jump`. | Harden validator OS, restrict signer network path to private VLAN/WireGuard/localhost, alert on `aionland_signer_refusals_total`, `aionland_signer_errors_total`, and missed signatures, and rotate validator via `MsgUpdateValidator` if compromised. |

### Compromised Governance Key Recovery Runbook
- **Timing & Timelock Defense**: When `--valset-timelock <T>` and `--upgrade-min-lead <L>` are configured at genesis, neither validator-set changes nor protocol upgrades can take effect without an observable lead window (`GnolandValsetUpdatePending` / `GnolandUpgradeScheduled` alerts fire immediately). Note two explicit trade-offs: (1) if an attacker compromises a full threshold of the authority key itself, they can also attempt to re-queue or cancel honest cancellations, so lead time buys detection & social-consensus response time rather than replacing key custody hygiene; and (2) `--valset-timelock <T>` also delays emergency manual removal/replacement of a misbehaving validator (whereas automatic double-sign `MsgSubmitEvidence` tombstoning still removes equivocating validators immediately at `H+2`).
- **Recovery options available today**:
  1. For an unauthorized scheduled upgrade (`U > current_height`): cancel on-chain up through `DeliverTx` of block `U` via `gnokey multisig make-tx ... cancel-upgrade <U> <rules_version>` (or if the authority threshold itself is compromised, halt before `U` and run `gnoland export --height <U-1> --reset-upgrade-authority <NEW_MULTISIG>`).
  2. For an unauthorized pending timelocked validator update: cancel on-chain before `exec_height` via `gnokey multisig make-tx ... cancel-valset-update <PUBKEY> <EXEC_H>` (refunding any held deposit cleanly); for an already-live validator set takeover, halt and recover from `<CLEAN_H>` via `gnoland export --home <dir> --genesis <old_genesis.json> --chain-id <NEW_CHAIN_ID> --height <CLEAN_H> --reset-valset-authority <NEW_MULTISIG> --validator ... --out <new_genesis.json>` (multiple operators export independently and cross-verify `sha256=` before booting the replacement chain).

---

## 3. Network, P2P, Mempool & Free `MsgSubmitEvidence` Anti-DoS Analysis

- [x] **Inbound P2P DoS Protections (M2a/M2b)**:
  - Per-IP connection caps (`--max-inbound-per-ip`), handshake/write deadlines (slowloris protection), non-blocking/bounded send queues (slow-reader isolation), strict MConnection frame size caps, per-peer rate limiting, and fail-closed `MAX_MSG_BYTES`.
  - Eclipse-resistant PEX & persistent `addrbook.json`: /16 subnet diversity, private/loopback IP filtering by default (`--allow-private-addrs` required only for local testnets), `--private-peer-ids` redaction from PEX, and safe peer banning with persistent-peer / validator exemption.
- [x] **Free `MsgSubmitEvidence` DoS Surface Analysis (M4)**:
  - Because `MsgSubmitEvidence` is canonical, unsigned, and zero-fee (so any honest validator can submit equivocation evidence even without funds), it is a prime DoS target if unguarded.
  - **Implemented Controls**:
    1. Strict single-message canonical wire format (`len(msgs) == 1`, zero fee, zero signatures, bounded bytes).
    2. Early `CheckTx` cryptographic verification: checks validator exists, is NOT already tombstoned, `ValsetEvidenceHeightValid` within age window, two distinct votes at identical `(Height, Round, VoteType)` with distinct `BlockID`, and **both Ed25519 signatures verify** against the validator's historical `H+2` pubkey before entering mempool!
    3. Per-offender deduplication in both `ConsEvidencePool` (`evidence_pool.dat`) and mempool (at most 1 pending evidence tx per offending validator).
    4. Sliding-window `ConsVoteTracker` (64 heights, guaranteed low-round `< 8` & committed-vote slots immune to high-round self-flooding, per-`(val, height)` high-round cap 16, late-round cap 256) prevents attackers from evicting honest equivocation witnesses with high-round spam.
  - **Residual Audit Check**: External auditors should verify CPU budget of `CheckTx` Ed25519 signature verification under worst-case invalid `MsgSubmitEvidence` floods arriving via **both P2P and public HTTP JSON-RPC**: P2P per-peer rate limiting does **not** cover RPC `broadcast_tx_*`, so public RPC endpoints MUST enforce reverse-proxy rate limiting and body-size caps (`deploy/nginx-rpc.conf` / `deploy/caddy-rpc.Caddyfile`) in front of the node's bounded RPC worker pool.

---

## 4. Formal Verification Trust Boundary (`aionc check` + Z3)

`gnoland-aion` uses Aion's built-in SMT prover (`aionc check` + Z3) and Ed25519-signed package certificates (`aion/cert/v1`) to formally prove safety invariants on core kernels.

### What `aionc check` DOES Prove
- Panic-freedom (`nopanic`: no out-of-bounds indexing, integer division by zero, or nil dereference) and explicit `requires`/`ensures` contracts on certified packages (`packages/gnovm`, `packages/tm2/pkg/*`, `packages/aionland/pkg/gnoland`), including:
  - `RemoteSignerHRSCheck` (monotonic `(H, R, S)` transition & height-jump bound),
  - `SlashBpsValid`, `ValsetPowerValid`, `ValsetEvidenceHeightValid`, `SlashAmountSafe` (overflow-safe bond + liquid slashing conservation),
  - `GnoVM` contract proof checker (`gnovm prove`).
- Dependency certificate pinning (`--dep-cert` + `--pubkey`) ensures downstream builds cannot silently link modified/uncertified dependency packages.

### What `aionc check` Does NOT Prove (Explicit Trust Boundary!)
- **Compiler & C Codegen Backend**: `aionc` AST-to-C emitter, C runtime (`net_sigpipe.c`), `clang`/`gcc`, libc, and OS syscalls (`flock`, `fsync`, TCP stack) are outside the SMT solver's verified kernel — they are validated by live integration, chaos, differential, and fuzz tests.
- **Unproven Application Glue**: Orchestration loops, CLI flag parsing, JSON formatting, and HTTP/P2P socket handling in `apps/gnoland/main.ao` are tested end-to-end (M0–M6 + soak + fault suite), not mechanically proven in Z3.
- **Distributed Protocol Assumptions**: BFT2 safety holds only under `< 1/3` Byzantine voting power and non-duplicated signing keys; liveness requires partial synchrony and `> 2/3` honest online voting power.

---

## 5. Snapshot Sync & Reproducible Release Trust

- [x] **Trusted Snapshot Hash Sourcing**:
  - `--snapshot-sync` **requires** `--full-node`, an empty `--home`, and an explicit 64-hex `--trust-snapshot-sha256` pinned out-of-band.
  - **Operator Requirement**: Never copy `--trust-snapshot-sha256` from a single untrusted RPC endpoint. Obtain and cross-verify the digest from **at least 2 independent validator operators** (or signed release checkpoints) before running `--snapshot-sync`.
  - Mismatched SHA-256, corrupted payload, out-of-range D12 VM/node bounds, or mismatched `NextValidatorsHash` / valset registry fails closed before persisting state.
- [x] **Reproducible Build & Compiler Pinning**:
  - Every `gnoland-aion` commit pins the exact 40-hex `ltzmaxwell/aion` compiler commit in `AION_PIN`, verified in CI (`scripts/check_aion_pin.sh --check-main-ancestor`) to be an ancestor of `aion/main`.
  - Release artifacts must publish: `AION_PIN`, `gnoland-aion` commit SHA, `sha256sum` of `gnoland`/`gnokey` binaries, and the signed `aion/cert/v1` certificate bundle.

---

## 6. External Audit Fuzzing & Differential Test Targets

External security auditors should prioritize continuous fuzzing (libFuzzer / AFL++ / Go differential harnesses) on these untrusted-input boundaries:
1. **TM2 Wire & P2P Framing**: `packages/tm2/pkg/p2p` SecretConnection STS handshake, AEAD framing, MConnection packet reassembly, PEX message decoding.
2. **Remote Signer Wire Protocol**: `DecodeSignerFrame` & `OpenRemoteSignerStrict` JSON parser (`packages/tm2/pkg/storage/remote_signer.ao`).
3. **Snapshot Deserializer**: `node_snapshot.ao` binary decoding & D12 bounds validation (malformed/truncated/oversized snapshots, integer overflows in counts).
4. **Valset & Evidence Parser**: `packages/aionland/pkg/gnoland/valset.ao` (`MsgUpdateValidator` & `MsgSubmitEvidence` decoding, `H+2` lookup edge cases, bond/liquid rounding).
5. **RPC & ABCI Query Surface**: HTTP request parsing, query path escaping, JSON-RPC body size limits (`deploy/nginx-rpc.conf` / `deploy/caddy-rpc.Caddyfile` + node worker pool).
6. **GnoVM Execution & Parity**: `eval/ledger.py`, `scripts/gnoprove_fuzz.py`, and differential testing against upstream Go `gnoland` (see `G0` report).

---

## 7. Incident Response Plan

1. **Double-Sign / Equivocation Alert (`GnolandDoubleSignEvidenceDetected` — `aionland_evidence_detected_total` increases)**:
   - Confirm offending validator address via `/abci_query_raw?path=valset%2Finfo%2F<ADDR>&data=` (`tombstoned: true`).
   - Verify remaining honest voting power stays `> 2/3`; confirm chain continues committing blocks.
   - Offending operator must **immediately terminate all duplicate signer/node processes**, perform root-cause forensics on key leakage/stale `priv_validator_state.json`, and provision a brand-new validator key before requesting governance admission.
2. **Consensus Stall / Quorum Loss (`GnolandConsensusStalled` or `GnolandRemoteSignerDisconnected`)**:
   - Check `/metrics` across validators: `tendermint_consensus_height`, `tendermint_consensus_round`, `tendermint_p2p_peers`, `aionland_signer_connected`, `aionland_signer_errors_total`, `aionland_signer_refusals_total`.
   - Restore failed signers or offline validators cleanly (NEVER reset `priv_validator_state.json` to height 0!). Once `> 2/3` voting power reconnects, BFT2 automatically resumes from the stalled height.
3. **Coordinated Emergency Halt or Binary Upgrade (`GnolandUpgradeScheduled`)**:
   - Schedule upgrade height `U` with ample lead time (`gnokey maketx schedule-upgrade ... <U> <new_rules_version>`), or instruct operators to set `--halt-height <H>`.
   - Verify old binaries stop deterministically at height `U` (exit != 0, tip == `U`, zero votes at `U + 1`, no snapshot at `U`), verify new binary checksums, swap binaries, and start nodes to cross `U -> U + 1` cleanly.
