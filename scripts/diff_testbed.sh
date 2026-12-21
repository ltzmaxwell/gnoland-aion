#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# Two-Node Comparison Testbed & Bidirectional CLI Interop Suite
#   Node A: Real Upstream Go `gnoland` (gnolang/gno)
#   Node B: Pure-Aion `./bin/gnoland` (aion.land)
#
# Checks:
#   1. Bidirectional Interop:
#        - Pure-Aion `./bin/gnokey` -> Real Upstream Go `gnoland` (secp256k1 Amino std.Tx + JSON-RPC 2.0)
#        - Real Upstream Go `gnokey` -> Pure-Aion `./bin/gnoland`
#   2. Identical signed binary `std.Tx` payloads replayed to BOTH nodes give the same
#        - success status, return data and realm events
#        - balances after a plain transfer (amount and fee)
#        - account sequences, qeval and Render()
# Prints but does not compare (they differ by design, see the list at the end):
#   gas used, storage deposits and the balances they change, app and block hashes.
# =============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AION_GNOLAND="${AION_GNOLAND:-$ROOT_DIR/bin/gnoland}"
AION_GNOKEY="${AION_GNOKEY:-$ROOT_DIR/bin/gnokey}"
UPSTREAM_GNOLAND="${UPSTREAM_GNOLAND:-/tmp/upstream_gnoland}"
UPSTREAM_GNOKEY="${UPSTREAM_GNOKEY:-/tmp/upstream_gnokey}"
UPSTREAM_GENESIS_DIR="${UPSTREAM_GENESIS_DIR:-$ROOT_DIR/../aion/.upstream_gno/gno.land/genesis}"
GNOROOT_DIR="${GNOROOT_DIR:-$ROOT_DIR/../aion/.upstream_gno}"

CHAIN_ID="dev"
UP_RPC_PORT="${UP_RPC_PORT:-36657}"
UP_P2P_PORT="${UP_P2P_PORT:-36656}"
AION_RPC_PORT="${AION_RPC_PORT:-36757}"
AION_P2P_PORT="${AION_P2P_PORT:-36756}"

TEST1_MNEMONIC="source bonus chronic canvas draft south burst lottery vacant surface solve popular case indicate oppose farm nothing bullet exhibit title speed wink action roast"
TEST1_ADDR="g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5"
TEST2_ADDR="g1us8428u2a5satrlxzagqqa5m6vmuze025anjlj"

for bin in "$AION_GNOLAND" "$AION_GNOKEY" "$UPSTREAM_GNOLAND" "$UPSTREAM_GNOKEY"; do
    if [[ ! -x "$bin" ]]; then
        echo "ERROR: required binary not executable: $bin" >&2
        exit 1
    fi
done

TMP_DIR="$(mktemp -d /tmp/diff_testbed.XXXXXX)"
UP_PID=""
AION_PID=""

cleanup() {
    if [[ -n "$UP_PID" ]]; then kill "$UP_PID" 2>/dev/null || true; fi
    if [[ -n "$AION_PID" ]]; then kill "$AION_PID" 2>/dev/null || true; fi
    wait "$UP_PID" 2>/dev/null || true
    wait "$AION_PID" 2>/dev/null || true
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

wait_rpc() {
    local port="$1"
    local name="$2"
    for _ in $(seq 1 60); do
        if curl -sf "http://127.0.0.1:${port}/status" >/dev/null 2>&1; then
            return 0
        fi
        sleep 0.25
    done
    echo "ERROR: $name on port $port did not become ready" >&2
    return 1
}

jsonrpc_broadcast() {
    local port="$1"
    local tx_b64="$2"
    curl -sS -X POST "http://127.0.0.1:${port}/" \
        -H "Content-Type: application/json" \
        -d "{\"jsonrpc\":\"2.0\",\"id\":\"diff\",\"method\":\"broadcast_tx_commit\",\"params\":{\"tx\":\"${tx_b64}\"}}"
}

assert_eq() {
    local label="$1"
    local got_up="$2"
    local got_aion="$3"
    if [[ "$got_up" != "$got_aion" ]]; then
        echo "MISMATCH [$label]:" >&2
        echo "  Upstream Go : $got_up" >&2
        echo "  Pure-Aion   : $got_aion" >&2
        exit 1
    fi
    echo "  SAME [$label]: $got_aion"
}

query_balance() {
    "$AION_GNOKEY" query balance "$2" --remote "127.0.0.1:$1" --jsonrpc
}

# Prints both balances and their difference; only for values that are known to differ.
show_balances() {
    python3 - "$1" "$2" "$3" <<'PY'
import re, sys
label, up, aion = sys.argv[1:4]
n = [int(re.search(r"(\d+)ugnot", v).group(1)) for v in (up, aion)]
print(f"  NOT COMPARED [{label}]: Go={n[0]} Aion={n[1]} difference={n[1] - n[0]:+d} ugnot")
PY
}

# Checks that one node charged exactly the amount and the fee, and paid exactly the amount.
assert_transfer() {
    python3 - "$@" <<'PY'
import re, sys
side, from0, from1, to0, to1, amount, fee = sys.argv[1:8]
f0, f1, t0, t1 = (int(re.search(r"(\d+)ugnot", v).group(1)) for v in (from0, from1, to0, to1))
if f0 - f1 != int(amount) + int(fee) or t1 - t0 != int(amount):
    sys.exit(f"MISMATCH [{side} transfer]: sender paid {f0 - f1}, receiver got {t1 - t0}, want {amount} + fee {fee}")
print(f"  TRANSFER OK [{side}]: sender paid {amount} + fee {fee}, receiver got {amount}")
PY
}

compare_tx_results() {
    local label="$1"
    local up_json="$2"
    local aion_json="$3"
    python3 - "$label" "$up_json" "$aion_json" <<'PY'
import base64, json, sys

label, up_raw, aion_raw = sys.argv[1], sys.argv[2], sys.argv[3]
up = json.loads(up_raw)
aion = json.loads(aion_raw)

for side, obj in [("Upstream Go", up), ("Pure-Aion", aion)]:
    if obj.get("error"):
        print(f"FAIL [{label}] {side} RPC error: {obj['error']}", file=sys.stderr)
        sys.exit(1)
    res = obj.get("result") or {}
    ct = (res.get("check_tx") or {}).get("ResponseBase") or {}
    dt = (res.get("deliver_tx") or {}).get("ResponseBase") or {}
    if ct.get("Error") is not None:
        print(f"FAIL [{label}] {side} check_tx Error: {ct}", file=sys.stderr)
        sys.exit(1)
    if dt.get("Error") is not None:
        print(f"FAIL [{label}] {side} deliver_tx Error: {dt}", file=sys.stderr)
        sys.exit(1)

def norm_data(obj):
    dt = ((obj.get("result") or {}).get("deliver_tx") or {}).get("ResponseBase") or {}
    d = dt.get("Data")
    if not d:
        return ""
    return base64.b64decode(d).decode("utf-8", errors="replace")

def gas(obj):
    dt = (obj.get("result") or {}).get("deliver_tx") or {}
    return f"used={dt.get('GasUsed', '?')} wanted={dt.get('GasWanted', '?')}"

STORAGE_EVENTS = ("StorageDeposit", "StorageUnlock")

def storage_events(obj):
    dt = ((obj.get("result") or {}).get("deliver_tx") or {}).get("ResponseBase") or {}
    return [e.get("type") or e.get("@type") or "?" for e in (dt.get("Events") or [])
            if isinstance(e, dict) and (not e.get("type") or e["type"] in STORAGE_EVENTS)]

def norm_events(obj):
    dt = ((obj.get("result") or {}).get("deliver_tx") or {}).get("ResponseBase") or {}
    evs = dt.get("Events") or []
    out = []
    for e in evs:
        if not isinstance(e, dict):
            continue
        etype = e.get("type", "")
        if not etype or etype in STORAGE_EVENTS:
            continue
        attrs = []
        for a in (e.get("attrs") or []):
            attrs.append((a.get("key", ""), a.get("value", "")))
        out.append((etype, attrs))
    return out

def norm_gno_val(s):
    s = s.strip()
    if s.startswith("(") and s.endswith(")"):
        inner = s[1:-1]
        parts = inner.rsplit(" ", 1)
        if len(parts) == 2 and parts[1] in ("string", "int", "int64", "uint64", "bool", "address"):
            v = parts[0]
            if parts[1] == "string" and len(v) >= 2 and v[0] == '"' and v[-1] == '"':
                return json.loads(v)
            return v
    return s

du, da = norm_gno_val(norm_data(up)), norm_gno_val(norm_data(aion))
eu, ea = norm_events(up), norm_events(aion)
allow_deploy_tag = "MsgAddPackage" in label and du == "" and da.startswith("deployed:")
if du != da and not allow_deploy_tag:
    print(f"MISMATCH [{label}] deliver_tx Data:\n  Go  : {du!r}\n  Aion: {da!r}", file=sys.stderr)
    sys.exit(1)
if eu != ea:
    print(f"MISMATCH [{label}] deliver_tx Events:\n  Go  : {eu!r}\n  Aion: {ea!r}", file=sys.stderr)
    sys.exit(1)
data_note = f"data={du!r} " if du == da else ""
print(f"  TX SAME [{label}]: Error=null {data_note}realm events={eu}")
print(f"  NOT COMPARED [{label}] gas: Go {gas(up)} | Aion {gas(aion)}")
su, sa = storage_events(up), storage_events(aion)
if su or sa:
    print(f"  NOT COMPARED [{label}] other events: Go {su} | Aion {sa}")
if du != da:
    print(f"  NOT COMPARED [{label}] deploy data: Go {du!r} | Aion {da!r}")
PY
}

extract_seq() {
    python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("BaseAccount", d).get("sequence", "MISSING"))'
}

norm_qeval() {
    python3 -c 'import json,sys
s=sys.stdin.read().strip()
if s.startswith("(") and s.endswith(")"):
    parts=s[1:-1].rsplit(" ",1)
    if len(parts)==2 and parts[1] in ("string","int","int64","uint64","bool","address"):
        v=parts[0]
        print(json.loads(v) if parts[1]=="string" and len(v)>=2 and v[0]=="\"" else v)
        sys.exit(0)
print(s)'
}

echo "========================================================================="
echo " Two-Node Comparison Testbed (Real Upstream Go vs Pure-Aion aion.land)"
echo "========================================================================="

# -------------------------------------------------------------------------
# 1. Start Node A (Real Upstream Go gnoland) & Node B (Pure-Aion gnoland)
# -------------------------------------------------------------------------
UP_DATA="$TMP_DIR/upstream_data"
AION_DATA="$TMP_DIR/aion_data"
CLEAN_GNOROOT="$TMP_DIR/gnoroot"
mkdir -p "$UP_DATA/config" "$AION_DATA" "$CLEAN_GNOROOT/examples"
ln -s "$GNOROOT_DIR/gnovm" "$CLEAN_GNOROOT/gnovm"
: > "$TMP_DIR/empty_genesis_txs.jsonl"

"$UPSTREAM_GNOLAND" config init -config-path "$UP_DATA/config/config.toml" >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$UP_DATA/config/config.toml" rpc.laddr "tcp://127.0.0.1:${UP_RPC_PORT}" >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$UP_DATA/config/config.toml" p2p.laddr "tcp://127.0.0.1:${UP_P2P_PORT}" >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$UP_DATA/config/config.toml" consensus.timeout_commit 200ms >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$UP_DATA/config/config.toml" consensus.create_empty_blocks true >/dev/null 2>&1

# Let upstream lazy-init generate a 100% authentic genesis.json, then restore test1's full balance
# (upstream start.go line 485 overwrites test1 balance to len(genesisTxs)*2.1M when genesisTxs is empty).
"$UPSTREAM_GNOLAND" start -lazy \
    -chainid "$CHAIN_ID" \
    -data-dir "$UP_DATA" \
    -genesis "$UP_DATA/genesis.json" \
    -gnoroot-dir "$CLEAN_GNOROOT" \
    -genesis-balances-file "$UPSTREAM_GENESIS_DIR/genesis_balances.txt" \
    -genesis-txs-file "$TMP_DIR/empty_genesis_txs.jsonl" \
    -skip-genesis-sig-verification \
    -log-level error \
    >"$TMP_DIR/upstream_init.log" 2>&1 &
INIT_PID=$!
INIT_OK=0
for _ in $(seq 1 150); do
    if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$UP_DATA/genesis.json" 2>/dev/null; then
        INIT_OK=1
        break
    fi
    sleep 0.1
done
kill "$INIT_PID" 2>/dev/null || true
wait "$INIT_PID" 2>/dev/null || true
if [[ "$INIT_OK" -ne 1 ]]; then
    echo "ERROR: upstream gnoland lazy init did not write valid genesis.json within 15s" >&2
    cat "$TMP_DIR/upstream_init.log" >&2 || true
    exit 1
fi
rm -rf "$UP_DATA/db" "$UP_DATA/wal"
python3 - "$UP_DATA/genesis.json" "$UPSTREAM_GENESIS_DIR/genesis_balances.txt" <<'PY'
import json, sys
path, bal_txt = sys.argv[1], sys.argv[2]
with open(path) as f:
    g = json.load(f)
bals = []
seen = set()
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
with open(path, "w") as f:
    json.dump(g, f, indent=2)
PY

"$UPSTREAM_GNOLAND" start \
    -chainid "$CHAIN_ID" \
    -data-dir "$UP_DATA" \
    -genesis "$UP_DATA/genesis.json" \
    -gnoroot-dir "$CLEAN_GNOROOT" \
    -log-level warn \
    >"$TMP_DIR/upstream.log" 2>&1 &
UP_PID=$!

"$AION_GNOLAND" start \
    --chain-id "$CHAIN_ID" \
    --moniker "aion-diff" \
    --rpc-port "$AION_RPC_PORT" \
    --p2p-port "$AION_P2P_PORT" \
    --block-ms 60000 \
    --minimal-genesis \
    --genesis-dir "$UPSTREAM_GENESIS_DIR" \
    --data-dir "$AION_DATA" \
    >"$TMP_DIR/aion.log" 2>&1 &
AION_PID=$!

wait_rpc "$UP_RPC_PORT" "Real Upstream Go gnoland"
wait_rpc "$AION_RPC_PORT" "Pure-Aion gnoland"
# Wait for Upstream Go gnoland to commit block 1 so InitChain genesis balances are committed to query state
for _ in $(seq 1 40); do
    UH="$(curl -sf "http://127.0.0.1:${UP_RPC_PORT}/status" | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0)"
    if [[ "$UH" -ge 1 ]]; then break; fi
    sleep 0.2
done
echo "  Node A (Upstream Go gnoland) ready on 127.0.0.1:${UP_RPC_PORT} (height=${UH})"
echo "  Node B (Pure-Aion gnoland)   ready on 127.0.0.1:${AION_RPC_PORT}"

# -------------------------------------------------------------------------
# 2. Bidirectional Keystore & Initial State Query Parity
# -------------------------------------------------------------------------
echo ""
echo "--- [Phase 1] Pure-Aion gnokey BIP-39 Keystore & Dual-Node Initial Query ---"
AIONKEY_HOME="$TMP_DIR/aionkey_home"
AIONKEY_PASS="testpass"
ADD_OUT="$("$AION_GNOKEY" add test1 --home "$AIONKEY_HOME" --mnemonic "$TEST1_MNEMONIC" --password "$AIONKEY_PASS")"
echo "  $ADD_OUT"
echo "$ADD_OUT" | grep -q "address=${TEST1_ADDR}" || { echo "ERROR: address derivation mismatch" >&2; exit 1; }

UP_BAL0="$("$AION_GNOKEY" query balance "$TEST1_ADDR" --remote "127.0.0.1:${UP_RPC_PORT}" --jsonrpc)"
AION_BAL0="$("$AION_GNOKEY" query balance "$TEST1_ADDR" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc)"
assert_eq "initial test1 balance" "$UP_BAL0" "$AION_BAL0"

UP_BAL2_0="$("$AION_GNOKEY" query balance "$TEST2_ADDR" --remote "127.0.0.1:${UP_RPC_PORT}" --jsonrpc)"
AION_BAL2_0="$("$AION_GNOKEY" query balance "$TEST2_ADDR" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc)"
assert_eq "initial test2 balance" "$UP_BAL2_0" "$AION_BAL2_0"

UP_ACC0="$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${UP_RPC_PORT}" --jsonrpc)"
AION_ACC0="$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc)"
UP_ACCNUM="$(echo "$UP_ACC0" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("BaseAccount", d).get("account_number", "0"))')"
AION_ACCNUM="$(echo "$AION_ACC0" | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("BaseAccount", d).get("account_number", "0"))')"
assert_eq "initial test1 account_number" "$UP_ACCNUM" "$AION_ACCNUM"
assert_eq "initial test1 sequence" "$(echo "$UP_ACC0" | extract_seq)" "$(echo "$AION_ACC0" | extract_seq)"

# -------------------------------------------------------------------------
# 3. Phase 2: Identical Signed Binary std.Tx Replay (Go vs Aion)
# -------------------------------------------------------------------------
echo ""
echo "--- [Phase 2] Identical Signed Binary std.Tx on Both Nodes ---"

# Tx 0: bank.MsgSend (signed ONCE by pure-Aion gnokey, broadcast to BOTH nodes!)
TX0_OUT="$("$AION_GNOKEY" maketx send --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 2000000 --gas-fee 1000000ugnot --memo "diff-send-0" \
    "$CHAIN_ID" "$UP_ACCNUM" 0 "$TEST2_ADDR" "500000ugnot")"
TX0_B64="$(echo "$TX0_OUT" | sed -n 's/.*tx_b64=\([^ ]*\).*/\1/p')"
UP_R0="$(jsonrpc_broadcast "$UP_RPC_PORT" "$TX0_B64")"
AION_R0="$(jsonrpc_broadcast "$AION_RPC_PORT" "$TX0_B64")"
compare_tx_results "Tx0 bank.MsgSend (aionkey -> Go & Aion)" "$UP_R0" "$AION_R0"

UP_BAL1="$(query_balance "$UP_RPC_PORT" "$TEST1_ADDR")"
AION_BAL1="$(query_balance "$AION_RPC_PORT" "$TEST1_ADDR")"
UP_BAL2_1="$(query_balance "$UP_RPC_PORT" "$TEST2_ADDR")"
AION_BAL2_1="$(query_balance "$AION_RPC_PORT" "$TEST2_ADDR")"
assert_transfer "Go" "$UP_BAL0" "$UP_BAL1" "$UP_BAL2_0" "$UP_BAL2_1" 500000 1000000
assert_transfer "Aion" "$AION_BAL0" "$AION_BAL1" "$AION_BAL2_0" "$AION_BAL2_1" 500000 1000000
assert_eq "post-Tx0 test1 balance" "$UP_BAL1" "$AION_BAL1"
assert_eq "post-Tx0 test2 balance" "$UP_BAL2_1" "$AION_BAL2_1"
assert_eq "post-Tx0 test1 sequence" \
    "$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${UP_RPC_PORT}" --jsonrpc | extract_seq)" \
    "$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc | extract_seq)"

# Prepare stateful test realm with chain.Emit + Render + return value
REALM_DIR="$TMP_DIR/vault"
mkdir -p "$REALM_DIR"
cat > "$REALM_DIR/gnomod.toml" <<'TOML'
module = "gno.land/r/diff/vault"
gno = "0.9"
TOML
cat > "$REALM_DIR/vault.gno" <<'GNO'
package vault

import (
	"chain"
	"strconv"
)

var (
	count int
	last  string
)

func Action(cur realm, note string) string {
	count++
	last = note
	chain.Emit("VaultAction", "note", note, "count", strconv.Itoa(count))
	return "ack:" + note + "#" + strconv.Itoa(count)
}

func Count() int {
	return count
}

func Render(path string) string {
	return "# Diff Vault\ncount=" + strconv.Itoa(count) + "\nlast=" + last
}
GNO

# Tx 1: vm.MsgAddPackage (signed ONCE by pure-Aion gnokey, broadcast to BOTH nodes!)
TX1_OUT="$("$AION_GNOKEY" maketx addpkg --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 5000000 --gas-fee 1000000ugnot --max-deposit 10000000ugnot --memo "diff-addpkg-1" \
    "$CHAIN_ID" "$UP_ACCNUM" 1 "gno.land/r/diff/vault" "$REALM_DIR/vault.gno")"
TX1_B64="$(echo "$TX1_OUT" | sed -n 's/.*tx_b64=\([^ ]*\).*/\1/p')"
UP_R1="$(jsonrpc_broadcast "$UP_RPC_PORT" "$TX1_B64")"
AION_R1="$(jsonrpc_broadcast "$AION_RPC_PORT" "$TX1_B64")"
compare_tx_results "Tx1 vm.MsgAddPackage (aionkey -> Go & Aion)" "$UP_R1" "$AION_R1"

assert_eq "post-Tx1 Render()" \
    "$("$AION_GNOKEY" query render "gno.land/r/diff/vault" "" --remote "127.0.0.1:${UP_RPC_PORT}" --jsonrpc)" \
    "$("$AION_GNOKEY" query render "gno.land/r/diff/vault" "" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc)"

show_balances "post-Tx1 test1 balance (storage deposit)" \
    "$(query_balance "$UP_RPC_PORT" "$TEST1_ADDR")" "$(query_balance "$AION_RPC_PORT" "$TEST1_ADDR")"

# Tx 2: vm.MsgCall (signed ONCE by pure-Aion gnokey, broadcast to BOTH nodes!)
TX2_OUT="$("$AION_GNOKEY" maketx call --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 2000000 --gas-fee 1000000ugnot --memo "diff-call-2" \
    "$CHAIN_ID" "$UP_ACCNUM" 2 "gno.land/r/diff/vault" "Action" "hello_differential")"
TX2_B64="$(echo "$TX2_OUT" | sed -n 's/.*tx_b64=\([^ ]*\).*/\1/p')"
UP_R2="$(jsonrpc_broadcast "$UP_RPC_PORT" "$TX2_B64")"
AION_R2="$(jsonrpc_broadcast "$AION_RPC_PORT" "$TX2_B64")"
compare_tx_results "Tx2 vm.MsgCall (aionkey -> Go & Aion)" "$UP_R2" "$AION_R2"

assert_eq "post-Tx2 qeval Count()" \
    "$("$AION_GNOKEY" query qeval "gno.land/r/diff/vault" "Count()" --remote "127.0.0.1:${UP_RPC_PORT}" --jsonrpc | norm_qeval)" \
    "$("$AION_GNOKEY" query qeval "gno.land/r/diff/vault" "Count()" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc | norm_qeval)"
assert_eq "post-Tx2 Render()" \
    "$("$AION_GNOKEY" query render "gno.land/r/diff/vault" "" --remote "127.0.0.1:${UP_RPC_PORT}" --jsonrpc)" \
    "$("$AION_GNOKEY" query render "gno.land/r/diff/vault" "" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc)"

# -------------------------------------------------------------------------
# 4. Phase 3: Live Bidirectional `--broadcast` CLI Interop
# -------------------------------------------------------------------------
echo ""
echo "--- [Phase 3] Live Bidirectional CLI Interop (--broadcast) ---"

# Forward: Pure-Aion ./bin/gnokey --broadcast directly to BOTH Real Go gnoland & Pure-Aion gnoland
UP_B3="$("$AION_GNOKEY" maketx call --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 2000000 --gas-fee 1000000ugnot --broadcast --remote "127.0.0.1:${UP_RPC_PORT}" \
    "$CHAIN_ID" "gno.land/r/diff/vault" "Action" "live_from_aionkey")"
AION_B3="$("$AION_GNOKEY" maketx call --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 2000000 --gas-fee 1000000ugnot --broadcast --remote "127.0.0.1:${AION_RPC_PORT}" \
    "$CHAIN_ID" "gno.land/r/diff/vault" "Action" "live_from_aionkey")"
compare_tx_results "Tx3 Live aionkey --broadcast -> Go & Aion" "$UP_B3" "$AION_B3"

# Reverse: Real Upstream Go gnokey --broadcast directly to BOTH Real Go gnoland & Pure-Aion gnoland
if [[ -x "$UPSTREAM_GNOKEY" ]]; then
    GOKEY_HOME="$TMP_DIR/gokey_home"
    printf '%s\n\n\n' "$TEST1_MNEMONIC" | "$UPSTREAM_GNOKEY" add test1 --recover --home "$GOKEY_HOME" --insecure-password-stdin >/dev/null 2>&1
    printf '\n' | "$UPSTREAM_GNOKEY" maketx call \
        -pkgpath "gno.land/r/diff/vault" -func "Action" -args "live_from_gokey" \
        -gas-wanted 2000000 -gas-fee 1000000ugnot -chainid "$CHAIN_ID" \
        -broadcast -remote "http://127.0.0.1:${UP_RPC_PORT}" \
        -home "$GOKEY_HOME" -insecure-password-stdin test1 >"$TMP_DIR/gokey_go.out"
    printf '\n' | "$UPSTREAM_GNOKEY" maketx call \
        -pkgpath "gno.land/r/diff/vault" -func "Action" -args "live_from_gokey" \
        -gas-wanted 2000000 -gas-fee 1000000ugnot -chainid "$CHAIN_ID" \
        -broadcast -remote "http://127.0.0.1:${AION_RPC_PORT}" \
        -home "$GOKEY_HOME" -insecure-password-stdin test1 >"$TMP_DIR/gokey_aion.out"
    echo "  REVERSE INTEROP OK [Tx4 Real Go gnokey --broadcast -> Go & Aion]"
    gokey_gas() { sed -n 's/^GAS USED: *//p' "$1"; }
    echo "  NOT COMPARED [Tx4] gas: Go used=$(gokey_gas "$TMP_DIR/gokey_go.out") | Aion used=$(gokey_gas "$TMP_DIR/gokey_aion.out")"
fi

assert_eq "final qeval Count()" \
    "$("$AION_GNOKEY" query qeval "gno.land/r/diff/vault" "Count()" --remote "127.0.0.1:${UP_RPC_PORT}" --jsonrpc | norm_qeval)" \
    "$("$AION_GNOKEY" query qeval "gno.land/r/diff/vault" "Count()" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc | norm_qeval)"
assert_eq "final Render()" \
    "$("$AION_GNOKEY" query render "gno.land/r/diff/vault" "" --remote "127.0.0.1:${UP_RPC_PORT}" --jsonrpc)" \
    "$("$AION_GNOKEY" query render "gno.land/r/diff/vault" "" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc)"
assert_eq "final test1 sequence" \
    "$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${UP_RPC_PORT}" --jsonrpc | extract_seq)" \
    "$("$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${AION_RPC_PORT}" --jsonrpc | extract_seq)"

assert_eq "final test2 balance" \
    "$(query_balance "$UP_RPC_PORT" "$TEST2_ADDR")" "$(query_balance "$AION_RPC_PORT" "$TEST2_ADDR")"
show_balances "final test1 balance (storage deposits)" \
    "$(query_balance "$UP_RPC_PORT" "$TEST1_ADDR")" "$(query_balance "$AION_RPC_PORT" "$TEST1_ADDR")"

echo ""
echo "Known differences, printed above but not checked:"
echo "  - Gas used: the two nodes meter gas differently on purpose."
echo "  - Storage deposits: their events, and the sender's balance after a deploy or call."
echo "  - Go's /bank.TransferEvent: Aion does not emit it."
echo "  - MsgAddPackage result data: Aion returns \"deployed:<path>\", Go returns nothing."
echo "Not looked at here: failing transactions, app hashes, block hashes."
echo ""
echo "========================================================================="
echo " DIFF_TESTBED_PASS: 5 successful txs (send, addpkg, 3 calls) sent to Go and Aion gave the same"
echo " sequence, qeval and Render(). Compared tx by tx: realm events (send, addpkg, 2 calls) and result"
echo " data (send, 2 calls). The plain transfer moved the same amount and fee on both nodes."
echo " Not checked: gas, storage deposits, app hashes, failing txs."
echo "========================================================================="
