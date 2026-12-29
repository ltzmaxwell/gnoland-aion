#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Live Mixed-Client Multi-Validator BFT2 Consensus Gate (Go + Pure-Aion)
#   Validator 0: Real Upstream Go `gnoland` (/tmp/upstream_gnoland), power = 10
#   Validator 1: Pure-Aion `./bin/gnoland consensus-val`,            power = 10
#   Total Power: 20 -> Quorum (>2/3) = 14 -> EVERY block requires BOTH Go AND Pure-Aion!
#
# Proves over real encrypted POSIX TCP SecretConnection + MConnection:
#   1. Pure-Aion val1 proposes Height 1 (Round 0) -> Upstream Go val0 validates,
#      prevotes, precommits, and commits Pure-Aion's proposed block!
#   2. Both validators co-sign Heights >= 3 with 2/2 real Ed25519 signatures
#      in LastCommit and identical block_hash on BOTH Go & Pure-Aion RPCs!
#   3. Live signed `bank.MsgSend` (signed offline by Pure-Aion ./bin/gnokey,
#      submitted to Pure-Aion RPC, gossiped via CH_MEMPOOL 0x30) commits inside
#      a co-validated block with IDENTICAL balances & sequences on BOTH nodes!
#   4. Fault-tolerance safety halt: killing Pure-Aion val1 halts Go val0 at 10/20!
#   5. Restart recovery: restarting Pure-Aion val1 reloads blocks + priv_validator_state,
#      reconnects over encrypted P2P, syncs round, and resumes block finality!
# =============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AION_GNOLAND="${AION_GNOLAND:-$ROOT_DIR/bin/gnoland}"
AION_GNOKEY="${AION_GNOKEY:-$ROOT_DIR/bin/gnokey}"
UPSTREAM_GNOLAND="${UPSTREAM_GNOLAND:-/tmp/upstream_gnoland}"
UPSTREAM_GENESIS_DIR="${UPSTREAM_GENESIS_DIR:-$ROOT_DIR/../aion/.upstream_gno/gno.land/genesis}"
GNOROOT_DIR="${GNOROOT_DIR:-$ROOT_DIR/../aion/.upstream_gno}"

CHAIN_ID="dev"
GO_RPC_PORT="${GO_RPC_PORT:-38957}"
GO_P2P_PORT="${GO_P2P_PORT:-38956}"
AION_RPC_PORT="${AION_RPC_PORT:-38967}"

TEST1_MNEMONIC="source bonus chronic canvas draft south burst lottery vacant surface solve popular case indicate oppose farm nothing bullet exhibit title speed wink action roast"
TEST1_ADDR="g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5"
RECV_ADDR="g1f4v282mwyhu29afke4vq5r2xzcm6z3ftnugcnv"
SEND_AMT="54321ugnot"

for bin in "$AION_GNOLAND" "$AION_GNOKEY" "$UPSTREAM_GNOLAND"; do
    if [[ ! -x "$bin" ]]; then
        echo "ERROR: required binary not executable: $bin" >&2
        exit 1
    fi
done

TMP_DIR="$(mktemp -d /tmp/mixed_cons.XXXXXX)"
GO_PID=""
AION_PID=""

cleanup() {
    if [[ -n "$AION_PID" ]]; then kill "$AION_PID" 2>/dev/null || true; fi
    if [[ -n "$GO_PID" ]]; then kill "$GO_PID" 2>/dev/null || true; fi
    wait "$AION_PID" 2>/dev/null || true
    wait "$GO_PID" 2>/dev/null || true
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "========================================================================="
echo " Live Mixed Go <-> Pure-Aion 2-Validator BFT2 Consensus Gate (50/50 Split)"
echo "========================================================================="

GO_DATA="$TMP_DIR/go_data"
AION_DATA="$TMP_DIR/aion_data"
CLEAN_GNOROOT="$TMP_DIR/gnoroot"
KEY_HOME="$TMP_DIR/gnokey_home"
mkdir -p "$GO_DATA/config" "$AION_DATA/secrets" "$CLEAN_GNOROOT/examples" "$KEY_HOME"
ln -s "$GNOROOT_DIR/gnovm" "$CLEAN_GNOROOT/gnovm"
: > "$TMP_DIR/empty_genesis_txs.jsonl"

# Configure Go val0 with fast BFT2 round timeouts so round-change + failover complete cleanly
"$UPSTREAM_GNOLAND" config init -config-path "$GO_DATA/config/config.toml" >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$GO_DATA/config/config.toml" rpc.laddr "tcp://127.0.0.1:${GO_RPC_PORT}" >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$GO_DATA/config/config.toml" p2p.laddr "tcp://127.0.0.1:${GO_P2P_PORT}" >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$GO_DATA/config/config.toml" consensus.timeout_propose 900ms >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$GO_DATA/config/config.toml" consensus.timeout_prevote 400ms >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$GO_DATA/config/config.toml" consensus.timeout_precommit 400ms >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$GO_DATA/config/config.toml" consensus.timeout_commit 350ms >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$GO_DATA/config/config.toml" consensus.create_empty_blocks true >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$GO_DATA/config/config.toml" fast_sync false >/dev/null 2>&1

# Generate Go val0's authentic secrets + base genesis.json
"$UPSTREAM_GNOLAND" start -lazy \
    -chainid "$CHAIN_ID" \
    -data-dir "$GO_DATA" \
    -genesis "$GO_DATA/genesis.json" \
    -gnoroot-dir "$CLEAN_GNOROOT" \
    -genesis-balances-file "$UPSTREAM_GENESIS_DIR/genesis_balances.txt" \
    -genesis-txs-file "$TMP_DIR/empty_genesis_txs.jsonl" \
    -skip-genesis-sig-verification \
    -log-level error \
    >"$TMP_DIR/go_init.log" 2>&1 &
INIT_PID=$!
INIT_OK=0
for _ in $(seq 1 150); do
    if python3 -c 'import json,sys; json.load(open(sys.argv[1])); json.load(open(sys.argv[2]))' "$GO_DATA/genesis.json" "$GO_DATA/secrets/priv_validator_key.json" 2>/dev/null; then
        INIT_OK=1
        break
    fi
    sleep 0.1
done
kill "$INIT_PID" 2>/dev/null || true
wait "$INIT_PID" 2>/dev/null || true
if [[ "$INIT_OK" -ne 1 ]]; then
    echo "ERROR: upstream gnoland lazy init did not write valid genesis/keys within 15s" >&2
    cat "$TMP_DIR/go_init.log" >&2 || true
    exit 1
fi
rm -rf "$GO_DATA/db" "$GO_DATA/wal"

# Upstream gnolang/gno master switched default validator keys from Ed25519 to secp256k1;
# ensure Go val0 uses an Ed25519 consensus key (still supported by DefaultValidatorParams).
if ! python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("pub_key",{}).get("@type") == "/tm.PubKeyEd25519" else 1)' "$GO_DATA/secrets/priv_validator_key.json"; then
    "$UPSTREAM_GNOLAND" secrets init validator_key -data-dir "$GO_DATA/secrets" -validator-key-type ed25519 -force >/dev/null
fi

# Generate Pure-Aion val1's Ed25519 priv_validator_key.json (choosing a seed whose
# validator address sorts BEFORE Go val0's raw 20-byte address so Pure-Aion is
# deterministically the Height 1 Round 0 Proposer!)
GO_ADDR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["address"])' "$GO_DATA/secrets/priv_validator_key.json")"
AION_PVK="$AION_DATA/secrets/priv_validator_key.json"

python3 - "$AION_GNOLAND" "$GO_DATA/genesis.json" "$UPSTREAM_GENESIS_DIR/genesis_balances.txt" "$GO_DATA/secrets/priv_validator_key.json" "$AION_PVK" "$TMP_DIR/seed_tmp" <<'PY'
import base64, hashlib, json, os, subprocess, sys

aion_bin, gen_path, bal_txt, go_pvk_path, aion_pvk_path, seed_tmp = sys.argv[1:7]
go_pvk = json.load(open(go_pvk_path))
go_pub = base64.b64decode(go_pvk["pub_key"]["value"])
go_addr_bytes = hashlib.sha256(go_pub).digest()[:20]

chosen = None
for n in range(1, 5000):
    d = f"{seed_tmp}_{n}"
    os.makedirs(d, exist_ok=True)
    subprocess.run([aion_bin, "secrets", "init", f"mixed-cons-aion-val-{n}", "--data-dir", d], check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    pvk_file = os.path.join(d, "priv_validator_key.json")
    pvk = json.load(open(pvk_file))
    pub = base64.b64decode(pvk["pub_key"]["value"])
    addr_bytes = hashlib.sha256(pub).digest()[:20]
    if addr_bytes < go_addr_bytes:
        chosen = (pvk, pvk["address"])
        break

if chosen is None:
    print("ERROR: failed to find Pure-Aion validator key sorting before Go val0 in 5000 attempts", file=sys.stderr)
    sys.exit(1)

aion_pvk, aion_addr = chosen
with open(aion_pvk_path, "w") as f:
    json.dump(aion_pvk, f, indent=2)

# Build shared 2-validator genesis.json (Go power=10 + Pure-Aion power=10)
with open(gen_path) as f:
    g = json.load(f)

# Pin consensus_params.Validator explicitly so ConsensusHash is deterministic across
# upstream gnolang/gno versions (master's DefaultValidatorParams added secp256k1 when omitted).
cp = g.get("consensus_params") or {}
cp["Validator"] = {"PubKeyTypeURLs": ["/tm.PubKeyEd25519"]}
g["consensus_params"] = cp

g["validators"] = [
    {
        "address": go_pvk["address"],
        "pub_key": go_pvk["pub_key"],
        "power": "10",
        "name": "go-val0",
    },
    {
        "address": aion_pvk["address"],
        "pub_key": aion_pvk["pub_key"],
        "power": "10",
        "name": "aion-val1",
    },
]

bals, seen = [], set()
with open(bal_txt) as bf:
    for line in bf:
        line = line.split("#", 1)[0].strip()
        if "=" not in line:
            continue
        addr = line.split("=", 1)[0].strip()
        if addr and addr not in seen:
            seen.add(addr)
            bals.append(line)
g["app_state"]["balances"] = bals
with open(gen_path, "w") as f:
    json.dump(g, f, indent=2)

print(f"GO_VAL0={go_pvk['address']}")
print(f"AION_VAL1={aion_addr}")
PY

AION_ADDR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["address"])' "$AION_PVK")"
echo "  Shared 2-validator genesis.json: Go val0=${GO_ADDR} (power=10) + Pure-Aion val1=${AION_ADDR} (power=10)"

echo "[1/5] Starting Go val0 (RPC=${GO_RPC_PORT}, P2P=${GO_P2P_PORT}) & Pure-Aion val1 (RPC=${AION_RPC_PORT})..."
"$UPSTREAM_GNOLAND" start \
    -chainid "$CHAIN_ID" \
    -data-dir "$GO_DATA" \
    -genesis "$GO_DATA/genesis.json" \
    -gnoroot-dir "$CLEAN_GNOROOT" \
    -skip-genesis-sig-verification \
    -log-level info \
    >"$TMP_DIR/go.log" 2>&1 &
GO_PID=$!

# Wait for Go P2P/RPC port to open
for _ in $(seq 1 50); do
    if curl -sf "http://127.0.0.1:${GO_RPC_PORT}/health" >/dev/null 2>&1; then
        break
    fi
    sleep 0.2
done

"$AION_GNOLAND" consensus-val \
    --genesis "$GO_DATA/genesis.json" \
    --priv-val-key "$AION_PVK" \
    --peer "127.0.0.1:${GO_P2P_PORT}" \
    --rpc-port "$AION_RPC_PORT" \
    --data-dir "$AION_DATA" \
    --moniker "aion-val1" \
    --allow-foreign-app-hash --unsafe-test-only \
    >"$TMP_DIR/aion.log" 2>&1 &
AION_PID=$!

get_height() {
    local port="$1"
    curl -sf "http://127.0.0.1:${port}/status" 2>/dev/null | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0
}

# Wait until BOTH Go and Pure-Aion commit Height >= 3!
READY_H=0
for _ in $(seq 1 120); do
    GH="$(get_height "$GO_RPC_PORT")"
    AH="$(get_height "$AION_RPC_PORT")"
    if [[ "$GH" -ge 3 && "$AH" -ge 3 ]]; then
        READY_H="$GH"
        echo "  [OK] Both validators co-validated & committed: Go height=${GH}, Pure-Aion height=${AH}"
        break
    fi
    sleep 0.25
done

if [[ "$READY_H" -lt 3 ]]; then
    echo "ERROR: mixed Go + Pure-Aion cluster failed to reach height >= 3! (Go=$(get_height "$GO_RPC_PORT"), Aion=$(get_height "$AION_RPC_PORT"))" >&2
    echo "--- Pure-Aion log ---" >&2
    tail -n 40 "$TMP_DIR/aion.log" >&2 || true
    echo "--- Go log ---" >&2
    tail -n 40 "$TMP_DIR/go.log" >&2 || true
    exit 1
fi

echo "[2/5] Verifying identical block hashes, Pure-Aion Height-1 proposal, and 2/2 Ed25519 LastCommit signatures..."
python3 - "$GO_RPC_PORT" "$AION_RPC_PORT" "$GO_ADDR" "$AION_ADDR" <<'PY'
import json, sys, urllib.request

go_port, aion_port, go_addr, aion_addr = sys.argv[1:5]

def fetch_block(port, h):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}/block?height={h}", timeout=3) as r:
        return json.load(r)["result"]

for h in (1, 2, 3):
    gb = fetch_block(go_port, h)
    ab = fetch_block(aion_port, h)
    gh = gb["block_meta"]["block_id"]["hash"]
    ah = ab["block_meta"]["block_id"]["hash"]
    assert gh and gh == ah, f"height {h} block_hash mismatch: Go={gh} vs Aion={ah}"
    prop = gb["block"]["header"]["proposer_address"]
    if h == 1:
        print(f"  [OK] Height 1 proposer={prop} (Pure-Aion={aion_addr}) hash={gh[:16]}...")
        assert prop == aion_addr, f"expected Pure-Aion {aion_addr} to propose Height 1, got {prop}"
    else:
        pcs = gb["block"]["last_commit"]["precommits"] or []
        signers = {p["validator_address"] for p in pcs if p and p.get("signature")}
        print(f"  [OK] Height {h} proposer={prop} hash={gh[:16]}... LastCommit signers={len(signers)}/2 ({sorted(signers)})")
        assert go_addr in signers, f"missing Go val0 signature in Height {h} LastCommit"
        assert aion_addr in signers, f"missing Pure-Aion val1 signature in Height {h} LastCommit"
PY

echo "[3/5] Signing bank.MsgSend (${SEND_AMT}) with Pure-Aion gnokey -> broadcasting to Pure-Aion RPC -> verifying identical post-tx state on BOTH validators..."
"$AION_GNOKEY" add test1 --mnemonic "$TEST1_MNEMONIC" --home "$KEY_HOME" >/dev/null
ACC_JSON="$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${GO_RPC_PORT}" --jsonrpc)"
ACC_NUM="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); ba=d.get("BaseAccount",d); print(ba.get("account_number","0"))' "$ACC_JSON")"
ACC_SEQ="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); ba=d.get("BaseAccount",d); print(ba.get("sequence","0"))' "$ACC_JSON")"
SIGNED_OUT="$("$AION_GNOKEY" maketx send --key test1 --home "$KEY_HOME" --gas-wanted 2000000 --gas-fee 1000000ugnot "$CHAIN_ID" "$ACC_NUM" "$ACC_SEQ" "$RECV_ADDR" "$SEND_AMT")"
TX_B64="$(echo "$SIGNED_OUT" | sed -n 's/.*tx_b64=\([^ ]*\).*/\1/p')"
if [[ -z "$TX_B64" ]]; then
    echo "ERROR: failed to build signed tx: $SIGNED_OUT" >&2
    exit 1
fi

# Submit signed tx to Pure-Aion val1 RPC (which gossips to Go val0 over encrypted CH_MEMPOOL 0x30!)
curl -sf -X POST "http://127.0.0.1:${AION_RPC_PORT}/" \
    -H "Content-Type: application/json" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"broadcast_tx_sync\",\"params\":{\"tx\":\"${TX_B64}\"}}" >/dev/null

TX_OK=0
for _ in $(seq 1 60); do
    GO_BAL="$("$AION_GNOKEY" query balance "$RECV_ADDR" --remote "127.0.0.1:${GO_RPC_PORT}" --jsonrpc 2>/dev/null || echo '""')"
    AION_BAL="$("$AION_GNOKEY" query balance "$RECV_ADDR" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc 2>/dev/null || echo '""')"
    if [[ "$GO_BAL" == *"${SEND_AMT}"* && "$AION_BAL" == *"${SEND_AMT}"* ]]; then
        TX_OK=1
        break
    fi
    sleep 0.25
done
GO_SEQ="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); ba=d.get("BaseAccount",d); print(ba.get("sequence","0"))' "$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${GO_RPC_PORT}" --jsonrpc)")"
AION_SEQ="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); ba=d.get("BaseAccount",d); print(ba.get("sequence","0"))' "$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc)")"
echo "  Recipient balance: Go=${GO_BAL} | Pure-Aion=${AION_BAL}"
echo "  Sender sequence:   Go=${GO_SEQ} | Pure-Aion=${AION_SEQ}"
if [[ "$TX_OK" -ne 1 || "$GO_BAL" != "$AION_BAL" || "$GO_SEQ" != "$AION_SEQ" || "$GO_SEQ" -lt 1 ]]; then
    echo "ERROR: post-tx state mismatch between Go and Pure-Aion!" >&2
    tail -n 30 "$TMP_DIR/aion.log" >&2 || true
    tail -n 30 "$TMP_DIR/go.log" >&2 || true
    exit 1
fi

echo "[4/5] Fault-tolerance safety halt: stopping Pure-Aion val1 -> verifying Go val0 halts at 10/20 power..."
kill "$AION_PID" 2>/dev/null || true
wait "$AION_PID" 2>/dev/null || true
AION_PID=""
sleep 0.6
H_HALT="$(get_height "$GO_RPC_PORT")"
sleep 2.5
H_AFTER_WAIT="$(get_height "$GO_RPC_PORT")"
echo "  Go height with Pure-Aion stopped: before_wait=${H_HALT}, after_2.5s=${H_AFTER_WAIT}"
if [[ "$H_HALT" -le 0 || "$H_AFTER_WAIT" -ne "$H_HALT" ]]; then
    echo "ERROR: safety violation or RPC failure during halt check (${H_HALT} -> ${H_AFTER_WAIT})!" >&2
    exit 1
fi
echo "  [OK] Go val0 safely halted at height=${H_HALT} (10/20 < 2/3 quorum)!"

echo "[5/5] Restarting Pure-Aion val1 from persisted state -> verifying BFT2 consensus resumes..."
"$AION_GNOLAND" consensus-val \
    --genesis "$GO_DATA/genesis.json" \
    --priv-val-key "$AION_PVK" \
    --peer "127.0.0.1:${GO_P2P_PORT}" \
    --rpc-port "$AION_RPC_PORT" \
    --data-dir "$AION_DATA" \
    --moniker "aion-val1" \
    --allow-foreign-app-hash --unsafe-test-only \
    >>"$TMP_DIR/aion.log" 2>&1 &
AION_PID=$!

TARGET_H=$((H_HALT + 2))
RESUMED=0
for _ in $(seq 1 120); do
    GH="$(get_height "$GO_RPC_PORT")"
    AH="$(get_height "$AION_RPC_PORT")"
    if [[ "$GH" -ge "$TARGET_H" && "$AH" -ge "$TARGET_H" ]]; then
        RESUMED=1
        echo "  [OK] Consensus resumed cleanly! Go height=${GH}, Pure-Aion height=${AH} (target >= ${TARGET_H})"
        break
    fi
    sleep 0.25
done

if [[ "$RESUMED" -ne 1 ]]; then
    echo "ERROR: cluster did not resume consensus after restarting Pure-Aion val1! (Go=$(get_height "$GO_RPC_PORT"), Aion=$(get_height "$AION_RPC_PORT"), target=${TARGET_H})" >&2
    echo "--- Pure-Aion log ---" >&2
    tail -n 40 "$TMP_DIR/aion.log" >&2 || true
    echo "--- Go log ---" >&2
    tail -n 40 "$TMP_DIR/go.log" >&2 || true
    exit 1
fi

# Verify resumed block hash matches byte-for-byte on both Go & Pure-Aion!
python3 - "$GO_RPC_PORT" "$AION_RPC_PORT" "$TARGET_H" <<'PY'
import json, sys, urllib.request
go_port, aion_port, h = sys.argv[1], sys.argv[2], int(sys.argv[3])
gb = json.load(urllib.request.urlopen(f"http://127.0.0.1:{go_port}/block?height={h}", timeout=3))["result"]
ab = json.load(urllib.request.urlopen(f"http://127.0.0.1:{aion_port}/block?height={h}", timeout=3))["result"]
gh = gb["block_meta"]["block_id"]["hash"]
ah = ab["block_meta"]["block_id"]["hash"]
assert gh and gh == ah, f"resumed height {h} hash mismatch: Go={gh} vs Aion={ah}"
print(f"  [OK] Resumed height {h} identical block_hash={gh[:16]}... on BOTH Go & Pure-Aion!")
PY

echo "========================================================================="
echo "MIXED_CONSENSUS_PASS"
echo "Note: the Aion nodes ran with --allow-foreign-app-hash, so this does NOT check that"
echo "Go and Aion agree on application state (AppHash, LastResultsHash)."
echo "========================================================================="
