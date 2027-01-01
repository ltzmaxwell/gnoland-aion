# gnoland-aion Production Operations Runbook

This runbook covers key management, remote signer isolation, genesis ceremony, peer snapshot sync, coordinated upgrades, and double-sign incident response for `gnoland-aion` validators and full nodes.

## 1. Security Model & Home Directory Locking (`flock(2)`)

- Every `gnoland node` and `gnoland signer start` acquires an exclusive non-blocking POSIX `flock(2)` lock (`.gnoland.lock` / `.signer.lock`, opened with `O_CREAT|O_RDWR|O_CLOEXEC|O_NOFOLLOW`, never unlinked) **before** touching `blockstore.db`, `tx_index.dat`, or `priv_validator_state.json`.
- If another process holds the lock, `gnoland` exits immediately with status `75` (`EX_TEMPFAIL`), which `deploy/gnoland.service` excludes from `Restart=on-failure` via `RestartPreventExitStatus=75`.
- **Important Limitations:**
  - Do **NOT** place `--home` on NFS or network filesystems where `flock(2)` semantics are unreliable.
  - `flock(2)` protects a single local home directory; it **cannot** stop you from copying `priv_validator_key.json` into two separate home directories or two machines. **NEVER run two validators or standby nodes with copies of the same signing key.**

## 2. Isolated Remote Signer Topology (`gnoland signer`)

For production validators, isolate `priv_validator_key.json` and `priv_validator_state.json` on a separate host (or separate OS user `gnoland-signer` with `LimitCORE=0` on the same machine):

```bash
# 1. Initialize the isolated signer home (generates CSPRNG validator key + separate STS node key + initial HRS state)
sudo -u gnoland-signer gnoland signer init --home /var/lib/gnoland-signer
# Record validator_address, signer_node_id, and pubkey_b64

# 2. Initialize the validator's P2P node_key (without a local priv_validator_key.json)
sudo -u gnoland gnoland secrets init --data-dir /var/lib/gnoland/secrets
sudo -u gnoland gnoland secrets show --data-dir /var/lib/gnoland/secrets  # record node_id
rm -f /var/lib/gnoland/secrets/priv_validator_key.json

# 3. Start the mutually authenticated SecretConnection signer (pins validator's node_id)
sudo -u gnoland-signer gnoland signer start \
  --home /var/lib/gnoland-signer \
  --listen 127.0.0.1:26659 \
  --chain-id aion-mainnet-1 \
  --allow-peer <VALIDATOR_NODE_ID>

# 4. Start the validator node pointing at the signer (pins signer's node_id)
sudo -u gnoland gnoland node \
  --home /var/lib/gnoland \
  --genesis /var/lib/gnoland/config/genesis.json \
  --remote-signer <SIGNER_NODE_ID>@127.0.0.1:26659 \
  --p2p-laddr 0.0.0.0:26656 \
  --rpc-laddr 127.0.0.1:26657
```

**Critical Signer Rules:**
- **NEVER restore an old `priv_validator_state.json` backup.** Restoring a stale HRS file enables double-signing and immediate permanent tombstoning + slashing.
- `gnoland signer start` refuses to start if `data/priv_validator_state.json` is missing or corrupt.
- When migrating an existing local validator to `gnoland signer`:
  1. Stop the local validator cleanly and verify it is no longer running.
  2. Run `gnoland signer init --home /var/lib/gnoland-signer` on an **empty** directory first (this generates `secrets/signer_node_key.json` and the directory structure).
  3. Move (do **not** copy) the old validator's `priv_validator_key.json` to `/var/lib/gnoland-signer/secrets/priv_validator_key.json` and its `priv_validator_state.json` to `/var/lib/gnoland-signer/data/priv_validator_state.json`, replacing the freshly initialized placeholder files, then fix ownership and permissions: `chown gnoland-signer:gnoland-signer /var/lib/gnoland-signer/secrets/priv_validator_key.json /var/lib/gnoland-signer/data/priv_validator_state.json && chmod 0600 /var/lib/gnoland-signer/secrets/priv_validator_key.json`.
  4. Verify `gnoland signer show --home /var/lib/gnoland-signer` prints your existing `validator_address`, start `gnoland signer start` and **confirm that `hrs=` on the signer's `READY` log line matches the old `priv_validator_state.json` height/round/step** (never `0/0/0`!), and confirm zero copies of `priv_validator_key.json` remain on the validator host before starting the validator.
  5. Note: `gnoland signer init` refuses to overwrite any existing `priv_validator_key.json` or `priv_validator_state.json` (even with `--force`) so you cannot accidentally destroy a live validator key or reset HRS state.
- Note what the remote signer does **not** defend against: a fully compromised validator host could still request signatures for valid future heights (bounded by `--max-height-jump`, default `10000`) or withhold votes. Combine remote signing with host hardening and alerting on `aionland_signer_refusals_total` / `aionland_signer_errors_total`.

## 3. Genesis Ceremony & Governance Parameters

```bash
gnoland genesis init \
  --chain-id aion-mainnet-1 \
  --out /var/lib/gnoland/config/genesis.json \
  --validator "val0=<VAL0_PUBKEY_B64>:10" \
  --validator "val1=<VAL1_PUBKEY_B64>:10" \
  --validator "val2=<VAL2_PUBKEY_B64>:10" \
  --validator "val3=<VAL3_PUBKEY_B64>:10" \
  --valset-authority <GOV_G1_ADDRESS> \
  --slash-double-sign-bps 500 \
  --genesis-bond 1000000000 \
  --param "upgrade/authority=<UPGRADE_GOV_G1_ADDRESS>" \
  --balance "<GOV_G1_ADDRESS>=100000000000ugnot"
```

- Always use a **brand-new unique `chain_id`** for any reset or new network; reusing a `chain_id` allows historical votes to be replayed as double-sign evidence.
- Verify the printed `sha256=` digest across all validators out-of-band before starting nodes.

## 4. Fast Bootstrap via Trust-Pinned Peer Snapshot Sync

```bash
# Obtain a trusted snapshot SHA-256 from >= 2 independent operators via /snapshots/list
gnoland node --full-node \
  --home /var/lib/gnoland-new \
  --genesis /var/lib/gnoland/config/genesis.json \
  --snapshot-sync \
  --trust-snapshot-sha256 <64_HEX_SHA256> \
  --snapshot-rpc "http://peer1:26657,http://peer2:26657" \
  --seeds "<SEED_ID>@seed.example.aion.land:26656" \
  --p2p-laddr 0.0.0.0:26656 \
  --rpc-laddr 127.0.0.1:26657
```

- On subsequent restarts of that node, remove `--snapshot-sync` (the node fails closed if `--snapshot-sync` is passed against a non-empty home).

## 5. Coordinated Upgrades (`MsgScheduleUpgrade` & `--halt-height`)

1. Governance schedules the upgrade at a future height `U`:
   ```bash
   gnokey maketx schedule-upgrade --key gov --remote 127.0.0.1:26657 --broadcast aion-mainnet-1 <U> <NEW_RULES_VERSION>
   ```
2. Operators may also set `--halt-height <U>` for planned maintenance stops; `gnoland node` commits height `U`, writes a verified halt snapshot, and exits cleanly with status `0`.
3. Verify identical `app_hash` across operators at height `U`, swap in the upgraded binary, remove `--halt-height`, and restart.

## 6. Monitoring & Reverse Proxy Hardening

- Place public RPC endpoints behind `deploy/nginx-rpc.conf` (or `deploy/caddy-rpc.Caddyfile`) with TLS 1.3 and `/metrics` blocked externally.
- Load `deploy/alerts.yml` in Prometheus and scrape `http://127.0.0.1:26657/metrics` over loopback or private management network only.

## 7. Double-Sign Incident Response

1. If `GnolandDoubleSignEvidenceDetected` fires, inspect `abci_query` `valset/info/<addr>` to confirm the offending validator's tombstone status, slashed bond/balance, and zeroed power.
2. Immediately shut down the compromised validator and remote signer, audit host access logs, and revoke its P2P `node_id` from `--allow-peer`.
3. Generate brand-new CSPRNG keys (`gnoland signer init`) on a clean host and onboard the replacement validator via governance `gnokey maketx update-validator` (re-adding the tombstoned key is permanently refused on-chain).

---

## 7. Multi-Machine Testnet Launch Kit & Observability (`P2b`)

### 7.1 Decentralized Public-Key-Only Genesis Ceremony (Recommended for Multi-Operator Networks)
Each validator operator initializes their isolated signer on their own host and shares **only** `moniker=pubkey_b64:power`:
```bash
# On each operator's isolated signer host (never share priv_validator_key.json!):
gnoland signer init --home /var/lib/gnoland-signer

# On the coordinator machine (public keys only; requires >= 4 validators):
scripts/testnet_launch_kit.sh assemble-genesis \
  --chain-id aion-testnet-1 \
  --genesis-time 2026-06-01T00:00:00Z \
  --out /tmp/genesis.json \
  --gov-authority <M-of-N-multisig-g1-address> \
  --valset-timelock 100 \
  --upgrade-min-lead 1000 \
  --validator "val0=<PUB0>:10" \
  --validator "val1=<PUB1>:10" \
  --validator "val2=<PUB2>:10" \
  --validator "val3=<PUB3>:10"
```

### 7.2 Turnkey Multi-Host Bundle & Pre-Flight Security Verification
For staged rollouts or internal multi-machine testnets, generate isolated per-host bundles (4+ validators with dedicated RFC1918/VPN remote signers, 2+ sentries with `--private-peer-ids`, seed, read-only `gnoweb`, hardened `systemd` units, and SHA-256 manifest):
```bash
scripts/testnet_launch_kit.sh init-bundle \
  --mode multi-host \
  --out /tmp/aion-testnet-1-bundle \
  --chain-id aion-testnet-1 \
  --genesis-time 2026-06-01T00:00:00Z \
  --val-hosts 10.0.1.11,10.0.1.12,10.0.1.13,10.0.1.14 \
  --signer-hosts 10.0.2.11,10.0.2.12,10.0.2.13,10.0.2.14 \
  --sentry-hosts 203.0.113.11,203.0.113.12 \
  --seed-hosts 203.0.113.21 \
  --gov-authority <M-of-N-multisig-g1-address>

# Mandatory security & cross-wiring verification before distributing per-host directories:
scripts/testnet_launch_kit.sh verify-bundle /tmp/aion-testnet-1-bundle
```
- **Never copy the entire bundle to any host:** distribute only each host's own directory plus `shared/genesis.json`.
- **Never overwrite an existing bundle directory:** `init-bundle` refuses non-empty `--out` directories (and git working trees) so `priv_validator_state.json` can never be reset.
- **Public Sentry RPC allowlist:** always front public sentry RPC with [`deploy/nginx-rpc.conf`](../deploy/nginx-rpc.conf) or [`deploy/caddy-rpc.Caddyfile`](../deploy/caddy-rpc.Caddyfile), which explicitly block `/metrics`, `/net_info`, `/dump_consensus_state`, `/consensus_state`, `/shutdown`, and `/unsafe*`.

### 7.3 Prometheus & Grafana Monitoring
Import [`deploy/grafana-dashboard.json`](../deploy/grafana-dashboard.json) (covers all **23/23** live `gnoland` + remote-signer Prometheus metrics) alongside [`deploy/prometheus.yml`](../deploy/prometheus.yml) and [`deploy/alerts.yml`](../deploy/alerts.yml). Always scrape `/metrics` over localhost or a private WireGuard/VPN interface—never expose `/metrics` publicly.

