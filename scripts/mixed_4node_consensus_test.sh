#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Live 4-Validator Mixed-Client BFT2 Consensus Gate (2 Go + 2 Pure-Aion)
#   val0: Real Upstream Go `gnoland`,                power = 10
#   val1: Real Upstream Go `gnoland`,                power = 10
#   val2: Pure-Aion `./bin/gnoland consensus-val`,   power = 10
#   val3: Pure-Aion `./bin/gnoland consensus-val`,   power = 10
#   Total Power: 40 -> Quorum (>2/3) = 27 -> Requires >= 3/4 (BOTH Go & Aion!)
#
# Proves over real encrypted POSIX TCP SecretConnection + MConnection:
#   1. All 4 validators (2 Go + 2 Pure-Aion) co-validate & commit Heights >= 3
#      with identical block_hash on ALL 4 RPCs and cross-client Ed25519 LastCommit!
#   2. Live signed `bank.MsgSend` submitted to Pure-Aion val2 gossips across
#      encrypted P2P and produces identical balances & sequences on ALL 4 nodes!
#   3. 3/4 Mixed Liveness: killing Pure-Aion val3 leaves 2 Go + 1 Aion (30/40 > 2/3)
#      which MUST keep committing blocks cleanly!
#   4. 2/4 Mixed Safety Halt: killing Pure-Aion val2 too leaves 2 Go (20/40 <= 2/3)
#      which MUST halt strictly (0 illegal blocks)!
#   5. 4/4 Restart Recovery: restarting Pure-Aion val2 & val3 resumes 4/4 finality
#      with identical block_hash across all 4 validators!
# =============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AION_GNOLAND="${AION_GNOLAND:-$ROOT_DIR/bin/gnoland}"
AION_GNOKEY="${AION_GNOKEY:-$ROOT_DIR/bin/gnokey}"
UPSTREAM_GNOLAND="${UPSTREAM_GNOLAND:-/tmp/upstream_gnoland}"
UPSTREAM_GENESIS_DIR="${UPSTREAM_GENESIS_DIR:-$ROOT_DIR/../aion/.upstream_gno/gno.land/genesis}"
GNOROOT_DIR="${GNOROOT_DIR:-$ROOT_DIR/../aion/.upstream_gno}"

CHAIN_ID="dev"
GO0_RPC="${GO0_RPC:-39157}"; GO0_P2P="${GO0_P2P:-39156}"
GO1_RPC="${GO1_RPC:-39167}"; GO1_P2P="${GO1_P2P:-39166}"
AO2_RPC="${AO2_RPC:-39177}"; AO2_P2P="${AO2_P2P:-39176}"
AO3_RPC="${AO3_RPC:-39187}"; AO3_P2P="${AO3_P2P:-39186}"

TEST1_MNEMONIC="source bonus chronic canvas draft south burst lottery vacant surface solve popular case indicate oppose farm nothing bullet exhibit title speed wink action roast"
TEST1_ADDR="g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5"
RECV_ADDR="g1f4v282mwyhu29afke4vq5r2xzcm6z3ftnugcnv"
SEND_AMT="65432ugnot"

for bin in "$AION_GNOLAND" "$AION_GNOKEY" "$UPSTREAM_GNOLAND"; do
    if [[ ! -x "$bin" ]]; then
        echo "ERROR: required binary not executable: $bin" >&2
        exit 1
    fi
done

TMP_DIR="$(mktemp -d /tmp/mixed_4node.XXXXXX)"
GO0_PID=""; GO1_PID=""; AO2_PID=""; AO3_PID=""

cleanup() {
    for p in "$AO3_PID" "$AO2_PID" "$GO1_PID" "$GO0_PID"; do
        if [[ -n "$p" ]]; then kill "$p" 2>/dev/null || true; fi
    done
    for p in "$AO3_PID" "$AO2_PID" "$GO1_PID" "$GO0_PID"; do
        if [[ -n "$p" ]]; then wait "$p" 2>/dev/null || true; fi
    done
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "========================================================================="
echo " Live 4-Validator Mixed BFT2 Consensus Gate (2 Go + 2 Pure-Aion, 25% each)"
echo "========================================================================="

GO0_DATA="$TMP_DIR/go0"; GO1_DATA="$TMP_DIR/go1"
AO2_DATA="$TMP_DIR/ao2"; AO3_DATA="$TMP_DIR/ao3"
CLEAN_GNOROOT="$TMP_DIR/gnoroot"
KEY_HOME="$TMP_DIR/gnokey_home"
mkdir -p "$GO0_DATA/config" "$GO1_DATA/config" "$AO2_DATA/secrets" "$AO3_DATA/secrets" "$CLEAN_GNOROOT/examples" "$KEY_HOME"
ln -s "$GNOROOT_DIR/gnovm" "$CLEAN_GNOROOT/gnovm"
: > "$TMP_DIR/empty_genesis_txs.jsonl"

init_go_node() {
    local d="$1" rpc="$2" p2p="$3"
    "$UPSTREAM_GNOLAND" config init -config-path "$d/config/config.toml" >/dev/null 2>&1
    "$UPSTREAM_GNOLAND" config set -config-path "$d/config/config.toml" rpc.laddr "tcp://127.0.0.1:${rpc}" >/dev/null 2>&1
    "$UPSTREAM_GNOLAND" config set -config-path "$d/config/config.toml" p2p.laddr "tcp://127.0.0.1:${p2p}" >/dev/null 2>&1
    "$UPSTREAM_GNOLAND" config set -config-path "$d/config/config.toml" p2p.allow_duplicate_ip true >/dev/null 2>&1
    "$UPSTREAM_GNOLAND" config set -config-path "$d/config/config.toml" consensus.timeout_propose 900ms >/dev/null 2>&1
    "$UPSTREAM_GNOLAND" config set -config-path "$d/config/config.toml" consensus.timeout_prevote 400ms >/dev/null 2>&1
    "$UPSTREAM_GNOLAND" config set -config-path "$d/config/config.toml" consensus.timeout_precommit 400ms >/dev/null 2>&1
    "$UPSTREAM_GNOLAND" config set -config-path "$d/config/config.toml" consensus.timeout_commit 350ms >/dev/null 2>&1
    "$UPSTREAM_GNOLAND" config set -config-path "$d/config/config.toml" consensus.create_empty_blocks true >/dev/null 2>&1
    "$UPSTREAM_GNOLAND" config set -config-path "$d/config/config.toml" fast_sync false >/dev/null 2>&1

    "$UPSTREAM_GNOLAND" start -lazy \
        -chainid "$CHAIN_ID" \
        -data-dir "$d" \
        -genesis "$d/genesis.json" \
        -gnoroot-dir "$CLEAN_GNOROOT" \
        -genesis-balances-file "$UPSTREAM_GENESIS_DIR/genesis_balances.txt" \
        -genesis-txs-file "$TMP_DIR/empty_genesis_txs.jsonl" \
        -skip-genesis-sig-verification \
        -log-level error \
        >"$d/init.log" 2>&1 &
    local pid=$!
    local init_ok=0
    for _ in $(seq 1 150); do
        if python3 -c 'import json,sys; json.load(open(sys.argv[1])); json.load(open(sys.argv[2])); json.load(open(sys.argv[3]))' \
            "$d/genesis.json" "$d/secrets/priv_validator_key.json" "$d/secrets/node_key.json" 2>/dev/null; then
            init_ok=1
            break
        fi
        sleep 0.1
    done
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    if [[ "$init_ok" -ne 1 ]]; then
        echo "ERROR: upstream gnoland lazy init failed in $d within 15s" >&2
        cat "$d/init.log" >&2 || true
        exit 1
    fi
    rm -rf "$d/db" "$d/wal"
    # Upstream gnolang/gno master switched default validator keys from Ed25519 to secp256k1;
    # ensure Go validators use Ed25519 consensus keys (supported by DefaultValidatorParams).
    if ! python3 -c 'import json,sys; sys.exit(0 if json.load(open(sys.argv[1])).get("pub_key",{}).get("@type") == "/tm.PubKeyEd25519" else 1)' "$d/secrets/priv_validator_key.json"; then
        "$UPSTREAM_GNOLAND" secrets init validator_key -data-dir "$d/secrets" -validator-key-type ed25519 -force >/dev/null
    fi
}

init_go_node "$GO0_DATA" "$GO0_RPC" "$GO0_P2P"
init_go_node "$GO1_DATA" "$GO1_RPC" "$GO1_P2P"

# Generate Pure-Aion val2 & val3 Ed25519 keys
"$AION_GNOLAND" secrets init "mixed-4node-aion-val2" --data-dir "$AO2_DATA/secrets" >/dev/null
"$AION_GNOLAND" secrets init "mixed-4node-aion-val3" --data-dir "$AO3_DATA/secrets" >/dev/null

# Extract Go val0 node_id so Go val1 persistently peers with Go val0
GO0_NODE_ID="$("$UPSTREAM_GNOLAND" secrets get node_id -data-dir "$GO0_DATA/secrets" 2>/dev/null | grep -oE 'g1[0-9a-z]+' | head -n 1 || true)"
if [[ -z "$GO0_NODE_ID" ]]; then
    GO0_NODE_ID="$(python3 - "$GO0_DATA/secrets/node_key.json" <<'PY'
import base64, hashlib, json, sys
# Fallback: derive bech32 address from ed25519 pubkey embedded in 64-byte priv_key
nk = json.load(open(sys.argv[1]))
raw = base64.b64decode(nk["priv_key"]["value"])
pub = raw[32:] if len(raw) == 64 else raw
h = hashlib.sha256(pub).digest()[:20]
CHARSET = "qpzry9x8gf2tvdw0s3jn54khce6mua7l"
def polymod(values):
    GEN = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
    chk = 1
    for v in values:
        b = chk >> 25
        chk = ((chk & 0x1ffffff) << 5) ^ v
        for i in range(5):
            chk ^= GEN[i] if ((b >> i) & 1) else 0
    return chk
def hrp_expand(hrp): return [ord(x) >> 5 for x in hrp] + [0] + [ord(x) & 31 for x in hrp]
def conv(data):
    acc, bits, ret = 0, 0, []
    for b in data:
        acc = (acc << 8) | b; bits += 8
        while bits >= 5:
            bits -= 5; ret.append((acc >> bits) & 31)
    if bits: ret.append((acc << (5 - bits)) & 31)
    return ret
d5 = conv(h)
pm = polymod(hrp_expand("g") + d5 + [0]*6) ^ 1
chk = [(pm >> 5*(5-i)) & 31 for i in range(6)]
print("g1" + "".join(CHARSET[x] for x in d5 + chk))
PY
)"
fi
"$UPSTREAM_GNOLAND" config set -config-path "$GO1_DATA/config/config.toml" p2p.persistent_peers "${GO0_NODE_ID}@127.0.0.1:${GO0_P2P}" >/dev/null 2>&1

# Build shared 4-validator genesis.json (2 Go + 2 Pure-Aion, 10 power each = 40 total)
SHARED_GEN="$TMP_DIR/genesis.json"
python3 - "$GO0_DATA/genesis.json" "$SHARED_GEN" "$UPSTREAM_GENESIS_DIR/genesis_balances.txt" \
    "$GO0_DATA/secrets/priv_validator_key.json" \
    "$GO1_DATA/secrets/priv_validator_key.json" \
    "$AO2_DATA/secrets/priv_validator_key.json" \
    "$AO3_DATA/secrets/priv_validator_key.json" <<'PY'
import json, sys

base_gen, out_gen, bal_txt, p0, p1, p2, p3 = sys.argv[1:8]
g = json.load(open(base_gen))
# Pin consensus_params.Validator explicitly so ConsensusHash is deterministic across
# upstream gnolang/gno versions (master's DefaultValidatorParams added secp256k1 when omitted).
cp = g.get("consensus_params") or {}
cp["Validator"] = {"PubKeyTypeURLs": ["/tm.PubKeyEd25519"]}
g["consensus_params"] = cp
vals = []
for name, p in [("go-val0", p0), ("go-val1", p1), ("aion-val2", p2), ("aion-val3", p3)]:
    pvk = json.load(open(p))
    vals.append({
        "address": pvk["address"],
        "pub_key": pvk["pub_key"],
        "power": "10",
        "name": name,
    })
g["validators"] = vals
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
with open(out_gen, "w") as f:
    json.dump(g, f, indent=2)
PY
cp "$SHARED_GEN" "$GO0_DATA/genesis.json"
cp "$SHARED_GEN" "$GO1_DATA/genesis.json"

GO0_ADDR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["address"])' "$GO0_DATA/secrets/priv_validator_key.json")"
GO1_ADDR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["address"])' "$GO1_DATA/secrets/priv_validator_key.json")"
AO2_ADDR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["address"])' "$AO2_DATA/secrets/priv_validator_key.json")"
AO3_ADDR="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["address"])' "$AO3_DATA/secrets/priv_validator_key.json")"
echo "  Validators (10 power each, total=40, quorum>26.6):"
echo "    go-val0   = $GO0_ADDR (RPC=$GO0_RPC P2P=$GO0_P2P)"
echo "    go-val1   = $GO1_ADDR (RPC=$GO1_RPC P2P=$GO1_P2P)"
echo "    aion-val2 = $AO2_ADDR (RPC=$AO2_RPC P2P=$AO2_P2P)"
echo "    aion-val3 = $AO3_ADDR (RPC=$AO3_RPC P2P=$AO3_P2P)"

echo "[1/6] Booting 2 Go gnoland + 2 Pure-Aion consensus-val validators..."
"$UPSTREAM_GNOLAND" start -chainid "$CHAIN_ID" -data-dir "$GO0_DATA" -genesis "$GO0_DATA/genesis.json" -gnoroot-dir "$CLEAN_GNOROOT" -skip-genesis-sig-verification -log-level info >"$TMP_DIR/go0.log" 2>&1 &
GO0_PID=$!
"$UPSTREAM_GNOLAND" start -chainid "$CHAIN_ID" -data-dir "$GO1_DATA" -genesis "$GO1_DATA/genesis.json" -gnoroot-dir "$CLEAN_GNOROOT" -skip-genesis-sig-verification -log-level info >"$TMP_DIR/go1.log" 2>&1 &
GO1_PID=$!

for p in "$GO0_RPC" "$GO1_RPC"; do
    for _ in $(seq 1 50); do
        if curl -sf "http://127.0.0.1:${p}/health" >/dev/null 2>&1; then break; fi
        sleep 0.2
    done
done

"$AION_GNOLAND" consensus-val \
    --genesis "$SHARED_GEN" \
    --priv-val-key "$AO2_DATA/secrets/priv_validator_key.json" \
    --peers "127.0.0.1:${GO0_P2P},127.0.0.1:${GO1_P2P}" \
    --p2p-port "$AO2_P2P" \
    --rpc-port "$AO2_RPC" \
    --data-dir "$AO2_DATA" \
    --moniker "aion-val2" \
    --allow-foreign-app-hash --unsafe-test-only \
    >"$TMP_DIR/ao2.log" 2>&1 &
AO2_PID=$!

"$AION_GNOLAND" consensus-val \
    --genesis "$SHARED_GEN" \
    --priv-val-key "$AO3_DATA/secrets/priv_validator_key.json" \
    --peers "127.0.0.1:${GO0_P2P},127.0.0.1:${GO1_P2P},127.0.0.1:${AO2_P2P}" \
    --p2p-port "$AO3_P2P" \
    --rpc-port "$AO3_RPC" \
    --data-dir "$AO3_DATA" \
    --moniker "aion-val3" \
    --allow-foreign-app-hash --unsafe-test-only \
    >"$TMP_DIR/ao3.log" 2>&1 &
AO3_PID=$!

get_height() {
    local port="$1"
    curl -sf --max-time 2 "http://127.0.0.1:${port}/status" 2>/dev/null \
        | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0
}

READY=0
for _ in $(seq 1 140); do
    H0="$(get_height "$GO0_RPC")"; H1="$(get_height "$GO1_RPC")"
    H2="$(get_height "$AO2_RPC")"; H3="$(get_height "$AO3_RPC")"
    if [[ "$H0" -ge 3 && "$H1" -ge 3 && "$H2" -ge 3 && "$H3" -ge 3 ]]; then
        READY=1
        echo "  [OK] 4/4 mixed cluster live: go0=${H0} go1=${H1} aion2=${H2} aion3=${H3}"
        break
    fi
    sleep 0.25
done
if [[ "$READY" -ne 1 ]]; then
    echo "ERROR: 4-node mixed cluster failed to reach height >= 3! (h=${H0},${H1},${H2},${H3})" >&2
    for f in go0 go1 ao2 ao3; do echo "--- $f.log ---" >&2; tail -n 25 "$TMP_DIR/$f.log" >&2 || true; done
    exit 1
fi

echo "[2/6] Verifying identical block hashes across ALL 4 validators & cross-client Go+Aion LastCommit quorum..."
python3 - "$GO0_RPC" "$GO1_RPC" "$AO2_RPC" "$AO3_RPC" "$GO0_ADDR" "$GO1_ADDR" "$AO2_ADDR" "$AO3_ADDR" <<'PY'
import json, sys, urllib.request

ports = sys.argv[1:5]
go_addrs = set(sys.argv[5:7])
aion_addrs = set(sys.argv[7:9])

def fetch_block(port, h):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}/block?height={h}", timeout=3) as r:
        return json.load(r)["result"]

for h in (1, 2, 3):
    blks = [fetch_block(p, h) for p in ports]
    hashes = [b["block_meta"]["block_id"]["hash"] for b in blks]
    assert hashes[0] and len(set(hashes)) == 1, f"Height {h} hash mismatch across 4 nodes: {hashes}"
    if h >= 2:
        pcs = blks[0]["block"]["last_commit"]["precommits"] or []
        signers = {p["validator_address"] for p in pcs if p and p.get("signature")}
        go_s = signers & go_addrs
        aion_s = signers & aion_addrs
        print(f"  [OK] Height {h}: 4/4 identical hash={hashes[0][:16]}... | LastCommit={len(signers)}/4 (Go={len(go_s)}, Pure-Aion={len(aion_s)})")
        assert len(signers) >= 3, f"expected >= 3/4 signers at height {h}, got {len(signers)}"
        assert len(go_s) >= 1 and len(aion_s) >= 1, f"expected BOTH Go and Pure-Aion signers in LastCommit at height {h}"
    else:
        print(f"  [OK] Height 1: 4/4 identical hash={hashes[0][:16]}...")
PY

echo "[3/6] Submitting live signed bank.MsgSend (${SEND_AMT}) to Pure-Aion val2 -> verifying 4/4 identical post-tx state..."
"$AION_GNOKEY" add test1 --mnemonic "$TEST1_MNEMONIC" --home "$KEY_HOME" >/dev/null
ACC_JSON="$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${GO0_RPC}" --jsonrpc)"
ACC_NUM="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); ba=d.get("BaseAccount",d); print(ba.get("account_number","0"))' "$ACC_JSON")"
ACC_SEQ="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); ba=d.get("BaseAccount",d); print(ba.get("sequence","0"))' "$ACC_JSON")"
SIGNED_OUT="$("$AION_GNOKEY" maketx send --key test1 --home "$KEY_HOME" --gas-wanted 2000000 --gas-fee 1000000ugnot "$CHAIN_ID" "$ACC_NUM" "$ACC_SEQ" "$RECV_ADDR" "$SEND_AMT")"
TX_B64="$(echo "$SIGNED_OUT" | sed -n 's/.*tx_b64=\([^ ]*\).*/\1/p')"
curl -sf -X POST "http://127.0.0.1:${AO2_RPC}/" \
    -H "Content-Type: application/json" \
    -d "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"broadcast_tx_sync\",\"params\":{\"tx\":\"${TX_B64}\"}}" >/dev/null

TX_OK=0
for _ in $(seq 1 80); do
    B0="$("$AION_GNOKEY" query balance "$RECV_ADDR" --remote "127.0.0.1:${GO0_RPC}" --jsonrpc 2>/dev/null || echo '""')"
    B1="$("$AION_GNOKEY" query balance "$RECV_ADDR" --remote "127.0.0.1:${GO1_RPC}" --jsonrpc 2>/dev/null || echo '""')"
    B2="$("$AION_GNOKEY" query balance "$RECV_ADDR" --remote "127.0.0.1:${AO2_RPC}" --jsonrpc 2>/dev/null || echo '""')"
    B3="$("$AION_GNOKEY" query balance "$RECV_ADDR" --remote "127.0.0.1:${AO3_RPC}" --jsonrpc 2>/dev/null || echo '""')"
    if [[ "$B0" == *"${SEND_AMT}"* && "$B0" == "$B1" && "$B1" == "$B2" && "$B2" == "$B3" ]]; then
        TX_OK=1
        echo "  [OK] 4/4 identical recipient balance: $B0"
        break
    fi
    sleep 0.25
done
if [[ "$TX_OK" -ne 1 ]]; then
    echo "ERROR: post-tx state mismatch across 4 mixed validators! ($B0 | $B1 | $B2 | $B3)" >&2
    exit 1
fi
SEQS=()
for p in "$GO0_RPC" "$GO1_RPC" "$AO2_RPC" "$AO3_RPC"; do
    SQ="$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); ba=d.get("BaseAccount",d); print(int(ba.get("sequence","0")))' "$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${p}" --jsonrpc)")"
    SEQS+=("$SQ")
done
echo "  [OK] 4/4 sender sequence check: go0=${SEQS[0]} go1=${SEQS[1]} aion2=${SEQS[2]} aion3=${SEQS[3]}"
if [[ "${SEQS[0]}" -lt 1 || "${SEQS[0]}" != "${SEQS[1]}" || "${SEQS[1]}" != "${SEQS[2]}" || "${SEQS[2]}" != "${SEQS[3]}" ]]; then
    echo "ERROR: sender sequence mismatch across 4 mixed validators: ${SEQS[*]}" >&2
    exit 1
fi

echo "[4/6] 3/4 Mixed Liveness: killing Pure-Aion val3 -> verifying 2 Go + 1 Pure-Aion (30/40 > 2/3) keeps advancing..."
kill "$AO3_PID" 2>/dev/null || true
wait "$AO3_PID" 2>/dev/null || true
AO3_PID=""
H_BASE="$(get_height "$GO0_RPC")"
TARGET_34=$((H_BASE + 2))
LIVE_34=0
for _ in $(seq 1 100); do
    H0="$(get_height "$GO0_RPC")"; H1="$(get_height "$GO1_RPC")"; H2="$(get_height "$AO2_RPC")"
    if [[ "$H0" -ge "$TARGET_34" && "$H1" -ge "$TARGET_34" && "$H2" -ge "$TARGET_34" ]]; then
        LIVE_34=1
        echo "  [OK] 3/4 (2 Go + 1 Pure-Aion) advanced cleanly: h=${H_BASE} -> go0=${H0}, go1=${H1}, aion2=${H2}"
        break
    fi
    sleep 0.25
done
if [[ "$LIVE_34" -ne 1 ]]; then
    echo "ERROR: 3/4 mixed cluster stalled after killing val3! (base=$H_BASE now=${H0},${H1},${H2})" >&2
    exit 1
fi

echo "[5/6] 2/4 Mixed Safety Halt: killing Pure-Aion val2 too -> verifying 2 Go (20/40 <= 2/3) HALTS strictly..."
kill "$AO2_PID" 2>/dev/null || true
wait "$AO2_PID" 2>/dev/null || true
AO2_PID=""
sleep 1.2
H_FROZEN_A="$(get_height "$GO0_RPC")"
sleep 3.0
H_FROZEN_B="$(get_height "$GO0_RPC")"
echo "  2/4 Go-only height check: before=${H_FROZEN_A}, after_3s=${H_FROZEN_B}"
if [[ "$H_FROZEN_A" -le 0 || "$H_FROZEN_A" != "$H_FROZEN_B" ]]; then
    echo "ERROR: Go validators illegally advanced or RPC unreachable during 2/4 halt (${H_FROZEN_A} -> ${H_FROZEN_B})!" >&2
    exit 1
fi
echo "  [OK] 2/4 BFT2 safety halt verified!"

echo "[6/6] Restarting Pure-Aion val2 & val3 -> verifying 4/4 resumption & block_hash convergence..."
"$AION_GNOLAND" consensus-val \
    --genesis "$SHARED_GEN" \
    --priv-val-key "$AO2_DATA/secrets/priv_validator_key.json" \
    --peers "127.0.0.1:${GO0_P2P},127.0.0.1:${GO1_P2P}" \
    --p2p-port "$AO2_P2P" \
    --rpc-port "$AO2_RPC" \
    --data-dir "$AO2_DATA" \
    --moniker "aion-val2" \
    --allow-foreign-app-hash --unsafe-test-only \
    >>"$TMP_DIR/ao2.log" 2>&1 &
AO2_PID=$!

"$AION_GNOLAND" consensus-val \
    --genesis "$SHARED_GEN" \
    --priv-val-key "$AO3_DATA/secrets/priv_validator_key.json" \
    --peers "127.0.0.1:${GO0_P2P},127.0.0.1:${GO1_P2P},127.0.0.1:${AO2_P2P}" \
    --p2p-port "$AO3_P2P" \
    --rpc-port "$AO3_RPC" \
    --data-dir "$AO3_DATA" \
    --moniker "aion-val3" \
    --allow-foreign-app-hash --unsafe-test-only \
    >>"$TMP_DIR/ao3.log" 2>&1 &
AO3_PID=$!

RESUME_TARGET=$((H_FROZEN_B + 2))
RESUMED=0
for _ in $(seq 1 120); do
    H0="$(get_height "$GO0_RPC")"; H1="$(get_height "$GO1_RPC")"
    H2="$(get_height "$AO2_RPC")"; H3="$(get_height "$AO3_RPC")"
    if [[ "$H0" -ge "$RESUME_TARGET" && "$H1" -ge "$RESUME_TARGET" && "$H2" -ge "$RESUME_TARGET" && "$H3" -ge "$RESUME_TARGET" ]]; then
        RESUMED=1
        echo "  [OK] 4/4 mixed cluster resumed & converged: go0=${H0} go1=${H1} aion2=${H2} aion3=${H3}"
        break
    fi
    sleep 0.25
done
if [[ "$RESUMED" -ne 1 ]]; then
    echo "ERROR: 4/4 mixed cluster failed to resume after restarting Pure-Aion val2 & val3! (target=$RESUME_TARGET now=${H0},${H1},${H2},${H3})" >&2
    for f in go0 go1 ao2 ao3; do echo "--- $f.log ---" >&2; tail -n 25 "$TMP_DIR/$f.log" >&2 || true; done
    exit 1
fi

python3 - "$GO0_RPC" "$GO1_RPC" "$AO2_RPC" "$AO3_RPC" "$RESUME_TARGET" <<'PY'
import json, sys, urllib.request
ports = sys.argv[1:5]
h = int(sys.argv[5])
hashes = []
for p in ports:
    with urllib.request.urlopen(f"http://127.0.0.1:{p}/block?height={h}", timeout=3) as r:
        hashes.append(json.load(r)["result"]["block_meta"]["block_id"]["hash"])
assert hashes[0] and len(set(hashes)) == 1, f"Post-restart height {h} hash mismatch: {hashes}"
print(f"  [OK] Post-restart height {h}: 4/4 identical block_hash={hashes[0][:16]}...")
PY

echo "========================================================================="
echo "MIXED_4NODE_CONSENSUS_PASS"
echo "Note: the Aion nodes ran with --allow-foreign-app-hash, so this does NOT check that"
echo "Go and Aion agree on application state (AppHash, LastResultsHash)."
echo "========================================================================="
