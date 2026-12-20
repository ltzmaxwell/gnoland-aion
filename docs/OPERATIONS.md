# Operations Runbook

This runbook documents production key handling, Prometheus observability, and snapshot/peer-join operations for `aion.land` nodes. For scheduled protocol and rules-version upgrades, see [`docs/UPGRADES.md`](UPGRADES.md).

---

## 1. Key Handling & Validator Security

### Node Modes (`consensus-val` vs `start`)

`gnoland` exposes two daemon subcommands with distinct key-loading behavior:

- **`gnoland consensus-val`** (production / standalone BFT2 validator): explicitly loads an operator-managed Ed25519 validator key via `--priv-val-key <path>` (`priv_validator_key.json`) and a separate P2P transport key from `<data-dir>/secrets/node_key.json` (plus `<data-dir>/priv_validator_state.json` and `<data-dir>/consensus_lock.json`).
- **`gnoland start`** (local / multi-node testchain daemon): derives deterministic Ed25519 dev keys from `--val-index` (or disables voting entirely with `--full-node`) and persists `<data-dir>/priv_validator_state.json`. Do **not** use `gnoland start` with default `--val-index` dev keys on an internet-facing validator network.

### Generating & Verifying Validator Secrets (`gnoland secrets`)

Generate fresh, independent Ed25519 keys for a validator and its P2P identity using OS CSPRNG entropy (`csprng_bytes(32)`):

```sh
umask 077
gnoland secrets init --data-dir /var/lib/aionland/secrets
gnoland secrets get --data-dir /var/lib/aionland/secrets
gnoland secrets verify --data-dir /var/lib/aionland/secrets
```

Key guarantees enforced by `gnoland secrets`:

- **No hardcoded default seed:** `gnoland secrets init` always draws 32 bytes of OS CSPRNG entropy separately for `priv_validator_key.json` and `node_key.json` (exiting `1` if the OS CSPRNG fails). Pass an explicit positional `[dev_seed]` only for reproducible local/CI clusters.
- **Overwrite protection:** `gnoland secrets init --data-dir <dir>` refuses to overwrite an existing `priv_validator_key.json`, `node_key.json`, or `priv_validator_state.json` unless `--force` is passed, and **always refuses** (even with `--force`) if an existing `priv_validator_state.json` (in `<dir>` or its parent `<data-dir>` when `<dir>` is `<data-dir>/secrets`) has `height > 0` or is unreadable.
- **Template vs live watermark path (`consensus-val`):** `gnoland secrets init --data-dir <data-dir>/secrets` initializes `secrets/priv_validator_key.json`, `secrets/node_key.json`, and an initial height-0 template at `secrets/priv_validator_state.json`. Once started, `gnoland consensus-val --data-dir <data-dir>` maintains the **live** signing watermark at `<data-dir>/priv_validator_state.json` (and `<data-dir>/consensus_lock.json`).
- **Fail-closed on-disk verification:** `gnoland secrets verify --data-dir <dir>` checks that all three files exist, validates `priv_validator_key.json` (`pub_key.value` and `address` match the derived Ed25519 key + non-small-order check + live Ed25519 sign/verify roundtrip), validates `node_key.json` (`node_id` matches the derived Ed25519 node key + live sign/verify roundtrip), and parses `priv_validator_state.json` HRS bounds. Any missing, corrupt, or mismatched file exits `1`.

### Double-Sign Protection (`priv_validator_state.json`)

BFT2 consensus tracks the validator's highest signed `(height, round, step)` watermark in `priv_validator_state.json`, written atomically with `fsync`.

- If persisting `priv_validator_state.json` or a committed block fails (e.g., full disk or unwritable volume), the node triggers `CRITICAL STOP` and exits `1` rather than risking an unrecorded signature.
- **Never** run two validator processes with the same `priv_validator_key.json`.
- **Never** delete, truncate, or reset `priv_validator_state.json` on an active validator.
- **Safe validator migration:** disable and mask the old host's supervisor unit (`systemctl disable --now gnoland && systemctl mask gnoland`, or equivalent) so it cannot auto-restart after reboot, confirm the old process has fully exited on `SIGTERM`, copy `priv_validator_key.json`, `<data-dir>/secrets/node_key.json`, the **live** `<data-dir>/priv_validator_state.json` (not the unused height-0 template inside `<data-dir>/secrets/`), and `<data-dir>/consensus_lock.json` (for `consensus-val`, preserving `0600` permissions) to the new host, verify the keys, and only then start the replacement node.

### P2P Identity Pinning (`node_key.json`)

Peer connections use encrypted `X25519 + HKDF-SHA256 + ChaCha20-Poly1305` SecretConnection authenticated by each node's `node_key.json` Ed25519 key (kept separate from the validator signing key). Pin trusted peers using `node_id@host:port` so the STS handshake verifies the peer's authenticated Ed25519 `node_id`.

### Account Keys & `gnokey` Encrypted Keystore

`gnokey` manages BIP-39/BIP-32 secp256k1 account keys at `m/44'/118'/0'/0/0` (`packages/tm2/pkg/storage/keystore.ao`), persisted atomically under `<home>/keys/<name>.json`.

- **At-rest encryption:** **PBKDF2-HMAC-SHA256 (`65536` rounds** by default via `"kdf_iters":65536`; `2048` legacy fallback if `kdf_iters` is omitted) + **SHA-256 stream encryption + Encrypt-then-MAC HMAC-SHA256** (constant-time MAC verification before decryption).
- **Important password warning:** `gnokey` defaults `--password` to `"aion-default"` (`apps/gnokey/main.ao`) for dev convenience. Production operators **must always pass a strong, unique `--password`** and avoid leaving secrets in shell history.
- **Workflow:**

```sh
umask 077
# 1. Generate a BIP-39 mnemonic on an offline/air-gapped machine
MNEMONIC="$(gnokey generate)"

# 2. Store encrypted under a dedicated keystore home
gnokey add operator --home /secure/gnokey --mnemonic "$MNEMONIC" --password "$STRONG_PW"
gnokey list --home /secure/gnokey
gnokey show operator --home /secure/gnokey

# 3. Export encrypted ASCII-armor backup & test restore on a separate home
gnokey export operator --home /secure/gnokey --password "$STRONG_PW" --out /secure/operator.armor
gnokey import operator-check /secure/operator.armor --home /tmp/verify-ks --password "$STRONG_PW"
rm -rf /tmp/verify-ks

# 4. Offline signing (omit --broadcast to emit a signed tx payload for air-gapped transfer;
#    positional args: <chain_id> <account_number> <sequence> <to_g1> <amount>)
gnokey maketx send --key operator --home /secure/gnokey --password "$STRONG_PW" \
    <chain_id> <account_number> <sequence> <to_addr> 1000ugnot
```

- **Multisig status:** On-chain `/tm.PubKeyMultisig` threshold signature verification is implemented in the node (`packages/tm2/pkg/crypto` and `AnteHandler`), but there is **no `gnokey multisig` CLI subcommand yet**.

### Host Hardening, Backups, Compromise Response & HSM/KMS Scope

- **OS permissions:** run node and keystore commands under `umask 077`; enforce `chmod 700` on `<data-dir>`, `<data-dir>/secrets`, and `<home>/keys`, and `chmod 600` on `priv_validator_key.json`, `node_key.json`, `priv_validator_state.json`, and exported `.armor` files.
- **Backups:** keep offline encrypted backups of account mnemonics / `.armor` exports and validator `priv_validator_key.json`; never back up `priv_validator_state.json` for rollback (stale watermarks cause double-signing).
- **Compromise response:** immediately stop the affected node (`SIGTERM`), isolate the host, rotate `node_key.json` / account keys, and retire any potentially exposed validator key rather than reusing it.
- **HSM / remote KMS scope:** built-in PKCS#11 HSM, YubiHSM, remote KMS, and Ledger USB HID support are **not built into `gnoland` or `gnokey`**. Hardware or KMS key custody is currently operator-managed outside the node binary.

---

## 2. Prometheus Metrics & Alerting (`/metrics`)

Every node exposes Prometheus text exposition format 0.0.4 (`Content-Type: text/plain; version=0.0.4; charset=utf-8`) at:

```sh
curl -sS http://127.0.0.1:26657/metrics
```

All 18 series are emitted consistently across `gnoland start` (both lock-free worker fast-path and main-thread slow-path) and `gnoland consensus-val`. RPC request/error counters use single-writer per-worker slots summed live at scrape time, and uptime is computed live on every scrape.

### Exposed Series (18 Metrics)

| Metric | Type | Description |
|---|---|---|
| `tendermint_consensus_height` | `gauge` | Latest committed block height |
| `tendermint_consensus_round` | `gauge` | Current consensus round (`0` during healthy commits) |
| `tendermint_consensus_validators` | `gauge` | Number of validators in the active set |
| `tendermint_p2p_peers` | `gauge` | Configured or connected P2P peers |
| `tendermint_mempool_size` | `gauge` | Current transactions queued in mempool |
| `tendermint_mempool_bytes` | `gauge` | Current total bytes of transactions in mempool |
| `aionland_blocks_committed_total` | `counter` | Total committed blocks |
| `aionland_txs_delivered_total` | `counter` | Total delivered transactions |
| `aionland_evidence_detected_total` | `counter` | Pending BFT2 double-sign evidence count |
| `aionland_vm_packages_active` | `gauge` | Total registered GnoVM packages |
| `aionland_rules_version` | `gauge` | Active chain `rules_version` |
| `aionland_upgrade_scheduled_height` | `gauge` | Scheduled upgrade halt height (`0` if none) |
| `aionland_snapshot_latest_height` | `gauge` | Newest state snapshot height written or loaded (`0` if none) |
| `aionland_snapshots_written_total` | `counter` | Total state snapshots written since node start |
| `aionland_disk_save_errors_total` | `counter` | Total persistent storage save errors observed (`0` healthy) |
| `aionland_rpc_requests_total` | `counter` | Total HTTP RPC requests received |
| `aionland_rpc_errors_total` | `counter` | Total HTTP RPC `4xx` and `5xx` error responses |
| `aionland_uptime_seconds` | `gauge` | Node process uptime in seconds |

### Recommended Alert Thresholds

| Condition | Expression / Signal | Severity | Action |
|---|---|---|---|
| **Disk save failure** | `aionland_disk_save_errors_total > 0` | Critical | Node stops (`CRITICAL STOP`); inspect disk space/permissions/SMART before restart |
| **Equivocation detected** | `aionland_evidence_detected_total > 0` | Critical | Inspect validator logs & evidence pool for double-signing |
| **Chain stalled** | `increase(tendermint_consensus_height[2m]) == 0` | Critical | Check validator quorum, peer connectivity, and scheduled upgrade halt |
| **Consensus round escalation** | `tendermint_consensus_round >= 2` for `> 30s` | Warning | Check slow/offline proposers and P2P latency |
| **Peer loss** | `tendermint_p2p_peers < 2` (in a 4+ node net) | Warning | Check firewall, STS `node_id` pins, and seed peers |
| **Missed snapshots** | `tendermint_consensus_height - aionland_snapshot_latest_height > 2 * snap_interval` | Warning | Inspect `[snapshot] warn:` logs and available disk space |
| **RPC error spike** | `rate(aionland_rpc_errors_total[5m]) / clamp_min(rate(aionland_rpc_requests_total[5m]), 1) > 0.05` | Warning | Check malformed/abusive RPC clients or worker queue saturation (`503`) |
| **Node restart loop** | `aionland_uptime_seconds < 120` repeated | Warning | Check supervisor logs for halt-height exits, snapshot errors, or OOM |
| **Host memory / disk** | Host RSS growth unbounded or free disk `< 15%` | Warning | Inspect `/metrics`, snapshot retention, and disk volume headroom |

Verify the `/metrics` surface locally with `bash scripts/verify_metrics.sh` (`METRICS_VERIFY_PASS`).

---

## 3. Snapshots & Peer Snapshot Joining (D12)

### Local Snapshots

Nodes started with `--data-dir <dir>` write `<dir>/snapshots/<height>.snap` (alongside an O(1) `<height>.sha256` sidecar) every `--snapshot-interval` blocks (default `100`, `0` disables periodic snapshots; halt-height snapshots are always written and retained in `snapshots/halts`). Retention keeps the newest 3 valid snapshots plus every halt snapshot.

Inspect and verify local snapshots offline:

```sh
gnoland snapshot list --data-dir /var/lib/aionland
gnoland snapshot verify /var/lib/aionland/snapshots/1000.snap
```

`gnoland snapshot list` prints each snapshot's `height`, `format`, `size`, full-file `sha256`, and `app_hash`. `gnoland snapshot verify` runs full integrity, format-migration, and D12 value-range validation on the file and exits `1` on any corruption or out-of-range field.

### Joining a Fresh Full Node via Peer Snapshot (`--snapshot-sync`)

A new full node can join from a peer's snapshot without replaying from genesis:

1. Obtain the trusted snapshot's 64-hex SHA-256 from a trusted operator/peer (`gnoland snapshot list --data-dir <peer_dir>`).
2. Start the new node on an **empty** `--data-dir` with `--full-node`, `--snapshot-sync`, and `--trust-snapshot-sha256`:

```sh
gnoland start \
    --chain-id <chain_id> \
    --full-node \
    --snapshot-sync \
    --trust-snapshot-sha256 <64-hex-sha256> \
    --data-dir /var/lib/aionland-full \
    --peers <trusted_peer_endpoints>
```

Safety guards enforced automatically:

- `--snapshot-sync` **requires `--full-node`** (refused in validator mode so a validator never joins without its `priv_validator_state.json` signing history).
- `--snapshot-sync` **requires an empty `--data-dir`** and a valid 64-hex `--trust-snapshot-sha256`.
- Downloaded chunks are verified byte-for-byte against the pinned SHA-256, decoded through all VM/app/node D12 value-range validators, and cross-checked against the peer's signed block + commit at the snapshot height.
- On success, the node records `base_height = <snap_height>` (`blockstore.db.base`, `blocks.wal.base`) and catches up from `<snap_height> + 1` via fast-sync. Subsequent restarts load directly from that snapshot with zero genesis replay, and fail closed if `.base` files are tampered or inconsistent.

### D12 Trust Model Rationale

Committed chain headers authenticate the Merkle `AppHash`, but a snapshot also serializes non-`AppHash` state that affects deterministic execution and replay (compiled GnoVM bytecode graph, heap cell numbers, free list, gas/rules parameters, and consensus validator priorities). Because `AppHash` alone cannot cryptographically prove those non-Merkle fields, `aion.land` enforces both:

1. **Strict decode-time D12 value-range validation** (bytecode verification, heap/slice/closure/env/package bounds, sorted unique non-small-order validator set, overflow-checked total voting power, and consensus header/height bounds), and
2. **Explicit out-of-band SHA-256 pinning** (`--trust-snapshot-sha256 <64-hex>`) from an operator-trusted peer before importing any peer snapshot.

### Verification Gates

- Local snapshot restart & version refusal: `bash scripts/verify_snapshot_restart.sh`
- Peer snapshot joining & `base_height` restart: `bash scripts/verify_peer_snapshot_join.sh`
- Scheduled upgrades & halt-height snapshots: `bash scripts/verify_upgrade_schedule.sh` and `bash scripts/verify_upgrade_height.sh` (see [`docs/UPGRADES.md`](UPGRADES.md))
- Prometheus `/metrics` gate: `bash scripts/verify_metrics.sh`
