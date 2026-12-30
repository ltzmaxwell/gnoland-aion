#!/usr/bin/env bash
set -euo pipefail

# G0 Bounded 100-Block Upstream gno.land Parity Trial (Decision A2)
#
# Runs a live, zero-mock differential comparison between:
#   - Node A: Real Upstream Go `gnoland` pinned at gnolang/gno@b7190c08ceaa1c055993174bc11a5de78495bf35
#   - Node B: Pure-Aion production `gnoland node` (ZERO `--allow-foreign-app-hash`)
#
# Both nodes boot from the EXACT SAME `genesis.json` (identical chain_id, genesis_time, balances,
# zero genesis txs, and identical solo validator key!).
#
# Measures:
#   1. Block 1 & Block 2 empty-chain AppHash & LastResultsHash baseline (asserting `last_results_hash` key exists in JSON!)
#   2. Identical signed Amino std.Tx bytes replayed to BOTH nodes:
#        - tx0..tx6: bank sends, stateful realm deploy (map, struct pointer, slice, closure, delete, chain.Emit),
#          4 stateful calls, and 3 deterministic failures (bad seq, insufficient funds, realm panic)
#        - Measured pre-split state checkpoint (Render, Ops, test1 seq, test1/test2 balances) BEFORE gas boundary test
#        - fail4_gas_boundary_800k (DeliverTx OOG on Go vs success on Aion -> live state split)
#        - fail5_checktx_oog_5000 (CheckTx OOG on Go vs DeliverTx on Aion -> live sequence desync)
#   3. Tx-aligned LastResultsHash comparison: for each tx at height h on Go and height h' on Aion,
#      compares Go's header[h+1].last_results_hash against Aion's header[h'+1].last_results_hash,
#      plus empty-block LastResultsHash parity across heights 1..100.

ROOT_DIR="${ROOT_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)}"
AION_GNOLAND="${AION_GNOLAND:-$ROOT_DIR/bin/gnoland}"
AION_GNOKEY="${AION_GNOKEY:-$ROOT_DIR/bin/gnokey}"
UPSTREAM_GNOLAND="${UPSTREAM_GNOLAND:-/tmp/upstream_gnoland}"
UPSTREAM_GNOKEY="${UPSTREAM_GNOKEY:-/tmp/upstream_gnokey}"
GNOROOT_DIR="${GNOROOT_DIR:-/tmp/upstream-gno}"
UPSTREAM_GENESIS_DIR="${UPSTREAM_GENESIS_DIR:-$GNOROOT_DIR/gno.land/genesis}"
EXPECTED_UPSTREAM_SHA="b7190c08ceaa1c055993174bc11a5de78495bf35"
G0_REPORT_JSON="${G0_REPORT_JSON:-/tmp/g0_trial/g0_results.json}"

# Verify pinned upstream commit cleanly (zero local edits!)
ACTUAL_SHA="$(git -C "$GNOROOT_DIR" rev-parse HEAD)"
if [ "$ACTUAL_SHA" != "$EXPECTED_UPSTREAM_SHA" ]; then
    echo "FAIL: upstream-gno HEAD=$ACTUAL_SHA != pinned $EXPECTED_UPSTREAM_SHA" >&2
    exit 1
fi
if [ -n "$(git -C "$GNOROOT_DIR" status --porcelain)" ]; then
    echo "FAIL: upstream-gno has uncommitted local edits!" >&2
    exit 1
fi

# Verify upstream binaries exist (or build them directly from the pinned checkout if REBUILD_UPSTREAM=1)
if [ "${REBUILD_UPSTREAM:-0}" = "1" ] || [ ! -x "$UPSTREAM_GNOLAND" ] || [ ! -x "$UPSTREAM_GNOKEY" ]; then
    GO_BIN="${GO_BIN:-$(command -v go || echo /usr/local/go/bin/go)}"
    echo "  Building upstream Go binaries from pinned $ACTUAL_SHA..."
    (cd "$GNOROOT_DIR" && CGO_ENABLED=0 "$GO_BIN" build -o "$UPSTREAM_GNOLAND" ./gno.land/cmd/gnoland && CGO_ENABLED=0 "$GO_BIN" build -o "$UPSTREAM_GNOKEY" ./gno.land/cmd/gnokey)
fi

for b in "$AION_GNOLAND" "$AION_GNOKEY" "$UPSTREAM_GNOLAND" "$UPSTREAM_GNOKEY"; do
    if [ ! -x "$b" ]; then
        echo "FAIL: missing binary: $b" >&2
        exit 1
    fi
done

free_port() {
    python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

UP_RPC="$(free_port)"; UP_P2P="$(free_port)"
AION_RPC="$(free_port)"; AION_P2P="$(free_port)"
CHAIN_ID="dev"
TEST1_MNEMONIC="source bonus chronic canvas draft south burst lottery vacant surface solve popular case indicate oppose farm nothing bullet exhibit title speed wink action roast"
TEST1_ADDR="g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5"
TEST2_ADDR="g1us8428u2a5satrlxzagqqa5m6vmuze025anjlj"

TMP_DIR="$(mktemp -d /tmp/g0_parity_run.XXXXXX)"
UP_PID=""
AION_PID=""
cleanup() {
    [ -n "$UP_PID" ] && kill -9 "$UP_PID" 2>/dev/null || true
    [ -n "$AION_PID" ] && kill -9 "$AION_PID" 2>/dev/null || true
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

echo "=== [G0 1/5] Initializing Upstream Go (b7190c08) & Pure-Aion production 'gnoland node' on IDENTICAL genesis.json ==="
UP_DATA="$TMP_DIR/up_data"
AION_DATA="$TMP_DIR/aion_data"
CLEAN_GNOROOT="$TMP_DIR/gnoroot"
mkdir -p "$UP_DATA/config" "$AION_DATA/secrets" "$CLEAN_GNOROOT/examples" "$(dirname "$G0_REPORT_JSON")"
ln -s "$GNOROOT_DIR/gnovm" "$CLEAN_GNOROOT/gnovm"
: > "$TMP_DIR/empty_genesis_txs.jsonl"

export GNOROOT="$CLEAN_GNOROOT"

"$UPSTREAM_GNOLAND" config init -config-path "$UP_DATA/config/config.toml" >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$UP_DATA/config/config.toml" rpc.laddr "tcp://127.0.0.1:${UP_RPC}" >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$UP_DATA/config/config.toml" p2p.laddr "tcp://127.0.0.1:${UP_P2P}" >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$UP_DATA/config/config.toml" consensus.timeout_commit 80ms >/dev/null 2>&1
"$UPSTREAM_GNOLAND" config set -config-path "$UP_DATA/config/config.toml" consensus.create_empty_blocks true >/dev/null 2>&1

"$UPSTREAM_GNOLAND" start -lazy \
    -chainid "$CHAIN_ID" \
    -data-dir "$UP_DATA" \
    -genesis "$UP_DATA/genesis.json" \
    -gnoroot-dir "$CLEAN_GNOROOT" \
    -genesis-balances-file "$UPSTREAM_GENESIS_DIR/genesis_balances.txt" \
    -genesis-txs-file "$TMP_DIR/empty_genesis_txs.jsonl" \
    -skip-genesis-sig-verification \
    -log-level error >"$TMP_DIR/up_init.log" 2>&1 &
INIT_PID=$!
for _ in $(seq 1 150); do
    if python3 -c 'import json,sys; json.load(open(sys.argv[1]))' "$UP_DATA/genesis.json" 2>/dev/null; then break; fi
    sleep 0.1
done
kill "$INIT_PID" 2>/dev/null || true
wait "$INIT_PID" 2>/dev/null || true
rm -rf "$UP_DATA/db" "$UP_DATA/wal"

# Upstream gnolang/gno@b7190c08 switched default validator key to /tm.PubKeySecp256k1;
# re-init an Ed25519 validator key (supported by both Go DefaultValidatorParams and Aion) so
# BOTH nodes run from the BYTE-FOR-BYTE IDENTICAL genesis.json and identical validator key!
"$UPSTREAM_GNOLAND" secrets init validator_key -data-dir "$UP_DATA/secrets" -validator-key-type ed25519 -force >/dev/null

# Restore full genesis balances cleanly on the shared genesis.json (0 genesis txs for BOTH nodes!)
python3 - "$UP_DATA/genesis.json" "$UPSTREAM_GENESIS_DIR/genesis_balances.txt" "$UP_DATA/secrets/priv_validator_key.json" <<'PY'
import json, sys
path, bal_txt, pvk_path = sys.argv[1], sys.argv[2], sys.argv[3]
with open(path) as f:
    g = json.load(f)
pvk = json.load(open(pvk_path))
g["validators"] = [{
    "address": pvk["address"],
    "pub_key": pvk["pub_key"],
    "power": "10",
    "name": "g0-solo-val",
}]
bals, seen = [], set()
with open(bal_txt) as bf:
    for line in bf:
        line = line.split("#", 1)[0].strip()
        if "=" not in line: continue
        addr = line.split("=", 1)[0].strip()
        if addr and addr not in seen:
            seen.add(addr); bals.append(line)
g["app_state"]["balances"] = bals
g["app_state"]["txs"] = []
with open(path, "w") as f:
    json.dump(g, f, indent=2)
PY

# Give Aion's production `gnoland node` a fresh P2P node_key + the EXACT SAME solo priv_validator_key.json from Go!
"$AION_GNOLAND" secrets init --data-dir "$AION_DATA/secrets" >/dev/null
cp "$UP_DATA/secrets/priv_validator_key.json" "$AION_DATA/secrets/priv_validator_key.json"

"$UPSTREAM_GNOLAND" start \
    -chainid "$CHAIN_ID" \
    -data-dir "$UP_DATA" \
    -genesis "$UP_DATA/genesis.json" \
    -gnoroot-dir "$CLEAN_GNOROOT" \
    -log-level warn >"$TMP_DIR/up.log" 2>&1 &
UP_PID=$!

"$AION_GNOLAND" node \
    --home "$AION_DATA" \
    --genesis "$UP_DATA/genesis.json" \
    --moniker "aion-g0" \
    --rpc-port "$AION_RPC" \
    --p2p-port "$AION_P2P" \
    --block-ms 80 >"$TMP_DIR/aion.log" 2>&1 &
AION_PID=$!

wait_height() {
    local port="$1" tgt="$2" label="$3"
    for _ in $(seq 1 240); do
        local h
        h="$( (curl -s --max-time 2 "http://127.0.0.1:${port}/status" || true) | python3 -c 'import json,sys
try:
 d=json.load(sys.stdin); r=d.get("result",d)
 print(int(r["sync_info"]["latest_block_height"]))
except Exception: print(0)' )"
        if [ "$h" -ge "$tgt" ]; then return 0; fi
        sleep 0.15
    done
    echo "FAIL: $label (port $port) did not reach height $tgt" >&2
    tail -n 25 "$TMP_DIR/up.log" "$TMP_DIR/aion.log" >&2 || true
    exit 1
}

wait_height "$UP_RPC" 3 "Upstream Go gnoland"
wait_height "$AION_RPC" 3 "Pure-Aion gnoland node"

# Assert initial genesis balances & account numbers match BEFORE any transactions!
AIONKEY_HOME="$TMP_DIR/aionkey_home"
AIONKEY_PASS="testpass"
"$AION_GNOKEY" add test1 --home "$AIONKEY_HOME" --mnemonic "$TEST1_MNEMONIC" --password "$AIONKEY_PASS" >/dev/null

get_acc_field() {
    "$AION_GNOKEY" query account "$TEST1_ADDR" --remote "127.0.0.1:${1}" --jsonrpc | python3 -c 'import json,sys; d=json.loads(sys.stdin.read()); print(d.get("BaseAccount",d).get(sys.argv[1],""))' "$2"
}
UP_ACCNUM="$(get_acc_field "$UP_RPC" account_number)"
AION_ACCNUM="$(get_acc_field "$AION_RPC" account_number)"
UP_BAL1_INIT="$("$AION_GNOKEY" query balance "$TEST1_ADDR" --remote "127.0.0.1:${UP_RPC}" --jsonrpc)"
AION_BAL1_INIT="$("$AION_GNOKEY" query balance "$TEST1_ADDR" --remote "127.0.0.1:${AION_RPC}" --jsonrpc)"
if [ "$UP_ACCNUM" != "$AION_ACCNUM" ] || [ "$UP_BAL1_INIT" != "$AION_BAL1_INIT" ]; then
    echo "FAIL: initial genesis state mismatch: accnum Go=$UP_ACCNUM Aion=$AION_ACCNUM | bal Go=$UP_BAL1_INIT Aion=$AION_BAL1_INIT" >&2
    exit 1
fi
echo "  [OK] Both nodes live on IDENTICAL genesis.json (acc_num=$UP_ACCNUM, init_bal=$UP_BAL1_INIT)"

# Prepare rich stateful Gno realm (map, struct pointer, slice, closure, delete, panic, Render, qeval)
REALM_DIR="$TMP_DIR/g0ledger"
mkdir -p "$REALM_DIR"
cat > "$REALM_DIR/g0ledger.gno" <<'GNO'
package g0ledger

import (
	"chain"
	"strconv"
	"strings"
)

type Account struct {
	Owner string
	Amt   int64
}

var (
	balances map[string]*Account
	order    []string
	ops      int64
)

func init() {
	balances = make(map[string]*Account)
}

func makeAdder(delta int64) func(int64) int64 {
	return func(val int64) int64 {
		return val + delta
	}
}

func Credit(cur realm, entry string) int64 {
	parts := strings.Split(entry, "=")
	who := parts[0]
	amt, _ := strconv.ParseInt(parts[1], 10, 64)
	ops++
	acc, ok := balances[who]
	if !ok {
		acc = &Account{Owner: who, Amt: 0}
		balances[who] = acc
		order = append(order, who)
	}
	fn := makeAdder(amt)
	acc.Amt = fn(acc.Amt)
	chain.Emit("Credit", "who", who, "amt", strconv.FormatInt(acc.Amt, 10))
	return acc.Amt
}

func Delete(cur realm, who string) bool {
	ops++
	if _, ok := balances[who]; !ok {
		return false
	}
	delete(balances, who)
	chain.Emit("Delete", "who", who)
	return true
}

func PanicNow(cur realm) {
	panic("g0_intentional_panic")
}

func Get(who string) int64 {
	if acc, ok := balances[who]; ok {
		return acc.Amt
	}
	return -1
}

func Ops() int64 { return ops }

func Render(path string) string {
	return "ops=" + strconv.FormatInt(ops, 10) + " alice=" + strconv.FormatInt(Get("alice"), 10) + " bob=" + strconv.FormatInt(Get("bob"), 10)
}
GNO

cat > "$REALM_DIR/gnomod.toml" <<'TOML'
module = "gno.land/r/g0trial/g0ledger"
gno = "0.9"
TOML

echo "=== [G0 2/5] Replaying identical signed std.Tx workload (tx0..tx6 + 3 failures) to BOTH nodes ==="
TX_LOG="$TMP_DIR/tx_comparisons.jsonl"
: > "$TX_LOG"

sign_b64() {
    local b64
    b64="$("$AION_GNOKEY" maketx "$@" | sed -n 's/.*tx_b64=\([^ ]*\).*/\1/p')"
    if [ -z "$b64" ]; then
        echo "FAIL: gnokey maketx produced empty tx_b64 for args: $*" >&2
        exit 1
    fi
    printf '%s' "$b64"
}

replay_tx() {
    local label="$1" b64="$2" expect_ok="${3:-0}"
    local up_r aion_r
    up_r="$(curl -sS -X POST "http://127.0.0.1:${UP_RPC}/" -H "Content-Type: application/json" \
        -d "{\"jsonrpc\":\"2.0\",\"id\":\"g0\",\"method\":\"broadcast_tx_commit\",\"params\":{\"tx\":\"${b64}\"}}")"
    aion_r="$(curl -sS -X POST "http://127.0.0.1:${AION_RPC}/" -H "Content-Type: application/json" \
        -d "{\"jsonrpc\":\"2.0\",\"id\":\"g0\",\"method\":\"broadcast_tx_commit\",\"params\":{\"tx\":\"${b64}\"}}")"
    python3 - "$label" "$up_r" "$aion_r" "$TX_LOG" "$expect_ok" "$AION_RPC" <<'PY'
import json, sys, base64, time, urllib.request
label, up_s, aion_s, out_path, expect_ok, aion_rpc = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5]), sys.argv[6]
up, aion = json.loads(up_s), json.loads(aion_s)
def summarize(obj):
    if "error" in obj and obj["error"]:
        return {"rpc_error": obj["error"]}
    r = obj.get("result") or {}
    ct = (r.get("check_tx") or {}).get("ResponseBase") or {}
    dt = (r.get("deliver_tx") or {}).get("ResponseBase") or {}
    data_b64 = dt.get("Data") or ""
    data_txt = base64.b64decode(data_b64).decode("utf-8", "replace") if data_b64 else ""
    evs = []
    for e in (dt.get("Events") or []):
        if isinstance(e, dict):
            evs.append({"@type": e.get("@type",""), "type": e.get("type",""), "pkg_path": e.get("pkg_path",""),
                        "attrs": [(a.get("key",""), a.get("value","")) for a in (e.get("attrs") or [])]})
    return {
        "height": int(r.get("height") or 0),
        "hash": r.get("hash") or "",
        "check_err": ct.get("Error"),
        "deliver_err": dt.get("Error"),
        "data": data_txt,
        "events": evs,
        "gas_wanted": (r.get("deliver_tx") or {}).get("GasWanted"),
        "gas_used": (r.get("deliver_tx") or {}).get("GasUsed"),
    }
g = summarize(up)
a = summarize(aion)
# Production `gnoland node` broadcasts asynchronously into the next BFT2 block; poll /tx?hash=0x<hex> for committed result!
if a.get("height", 0) == 0 and a.get("check_err") is None and a.get("hash"):
    hx = base64.b64decode(a["hash"]).hex()
    for _ in range(80):
        try:
            with urllib.request.urlopen(f"http://127.0.0.1:{aion_rpc}/tx?hash=0x{hx}", timeout=2) as resp:
                txr = json.loads(resp.read().decode()).get("result") or {}
                tr = txr.get("tx_result") or {}
                a["height"] = int(txr.get("height") or 0)
                a["gas_used"] = str(tr.get("gas_used", txr.get("gas_used", 0)))
                a["data"] = tr.get("data") or ""
                code = int(tr.get("code") or 0)
                if code != 0:
                    a["deliver_err"] = {"code": code, "log": tr.get("log") or ""}
                break
        except Exception:
            time.sleep(0.1)
rec = {"label": label, "go": g, "aion": a}
with open(out_path, "a") as f:
    f.write(json.dumps(rec) + "\n")
print(f"  [{label}]")
print(f"    Go  : h={g.get('height')} check_err={g.get('check_err')} deliv_err={g.get('deliver_err')} gas={g.get('gas_used')} data={g.get('data')!r} ev_cnt={len(g.get('events',[]))}")
print(f"    Aion: h={a.get('height')} check_err={a.get('check_err')} deliv_err={a.get('deliver_err')} gas={a.get('gas_used')} data={a.get('data')!r}")
if expect_ok:
    assert g.get("height", 0) > 0 and g.get("check_err") is None and g.get("deliver_err") is None, f"expected Go success on {label}: {g}"
    assert a.get("height", 0) > 0 and a.get("check_err") is None and a.get("deliver_err") is None, f"expected Aion success on {label}: {a}"
PY
}

SEQ=0
B0="$(sign_b64 send --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 2000000 --gas-fee 1000000ugnot --memo "g0-send-1" \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "$TEST2_ADDR" 12345ugnot)"
replay_tx "tx0_msg_send" "$B0" 1
SEQ=$((SEQ + 1))

B1="$(sign_b64 addpkg --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 5000000 --gas-fee 1000000ugnot --max-deposit 10000000ugnot --memo "g0-addpkg" \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "gno.land/r/g0trial/g0ledger" "$REALM_DIR/g0ledger.gno")"
replay_tx "tx1_msg_addpkg" "$B1" 1
SEQ=$((SEQ + 1))

B2="$(sign_b64 call --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 3000000 --gas-fee 1000000ugnot --max-deposit 5000000ugnot \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "gno.land/r/g0trial/g0ledger" "Credit" "alice=100")"
replay_tx "tx2_call_credit_alice_100" "$B2" 1
SEQ=$((SEQ + 1))

B3="$(sign_b64 call --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 3000000 --gas-fee 1000000ugnot --max-deposit 5000000ugnot \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "gno.land/r/g0trial/g0ledger" "Credit" "bob=250")"
replay_tx "tx3_call_credit_bob_250" "$B3" 1
SEQ=$((SEQ + 1))

B4="$(sign_b64 call --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 3000000 --gas-fee 1000000ugnot --max-deposit 5000000ugnot \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "gno.land/r/g0trial/g0ledger" "Credit" "alice=50")"
replay_tx "tx4_call_credit_alice_plus50" "$B4" 1
SEQ=$((SEQ + 1))

B5="$(sign_b64 call --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 3000000 --gas-fee 1000000ugnot --max-deposit 5000000ugnot \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "gno.land/r/g0trial/g0ledger" "Delete" "bob")"
replay_tx "tx5_call_delete_bob" "$B5" 1
SEQ=$((SEQ + 1))

# Failure 1: CheckTx bad sequence (does NOT increment SEQ)
BF1="$(sign_b64 send --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 2000000 --gas-fee 1000000ugnot \
    "$CHAIN_ID" "$UP_ACCNUM" "999" "$TEST2_ADDR" 1ugnot)"
replay_tx "fail1_checktx_bad_seq" "$BF1" 0

# Failure 2: DeliverTx insufficient funds (increments SEQ)
BF2="$(sign_b64 send --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 2000000 --gas-fee 1000000ugnot \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "$TEST2_ADDR" 999999999999999999ugnot)"
replay_tx "fail2_deliver_insufficient_funds" "$BF2" 0
SEQ=$((SEQ + 1))

# Failure 3: DeliverTx realm runtime panic (increments SEQ)
BF3="$(sign_b64 call --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 2000000 --gas-fee 1000000ugnot \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "gno.land/r/g0trial/g0ledger" "PanicNow")"
replay_tx "fail3_deliver_realm_panic" "$BF3" 0
SEQ=$((SEQ + 1))

B6="$(sign_b64 send --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 2000000 --gas-fee 1000000ugnot --memo "g0-post-fail-send" \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "$TEST2_ADDR" 777ugnot)"
replay_tx "tx6_post_fail_send" "$B6" 1
SEQ=$((SEQ + 1))

echo "=== [G0 3/5] Measured Pre-Gas-Split State Checkpoint (BEFORE fail4/fail5) ==="
PRE_UP_RENDER="$("$AION_GNOKEY" query render "gno.land/r/g0trial/g0ledger" "" --remote "127.0.0.1:${UP_RPC}" --jsonrpc)"
PRE_AION_RENDER="$("$AION_GNOKEY" query render "gno.land/r/g0trial/g0ledger" "" --remote "127.0.0.1:${AION_RPC}" --jsonrpc)"
PRE_UP_OPS="$("$AION_GNOKEY" query qeval "gno.land/r/g0trial/g0ledger" "Ops()" --remote "127.0.0.1:${UP_RPC}" --jsonrpc)"
PRE_AION_OPS="$("$AION_GNOKEY" query qeval "gno.land/r/g0trial/g0ledger" "Ops()" --remote "127.0.0.1:${AION_RPC}" --jsonrpc)"
PRE_UP_SEQ="$(get_acc_field "$UP_RPC" sequence)"
PRE_AION_SEQ="$(get_acc_field "$AION_RPC" sequence)"
PRE_UP_BAL2="$("$AION_GNOKEY" query balance "$TEST2_ADDR" --remote "127.0.0.1:${UP_RPC}" --jsonrpc)"
PRE_AION_BAL2="$("$AION_GNOKEY" query balance "$TEST2_ADDR" --remote "127.0.0.1:${AION_RPC}" --jsonrpc)"
PRE_UP_BAL1="$("$AION_GNOKEY" query balance "$TEST1_ADDR" --remote "127.0.0.1:${UP_RPC}" --jsonrpc)"
PRE_AION_BAL1="$("$AION_GNOKEY" query balance "$TEST1_ADDR" --remote "127.0.0.1:${AION_RPC}" --jsonrpc)"
echo "  Pre-split Render : Go='$PRE_UP_RENDER' | Aion='$PRE_AION_RENDER'"
echo "  Pre-split Seq    : Go=$PRE_UP_SEQ | Aion=$PRE_AION_SEQ"
echo "  Pre-split test2  : Go=$PRE_UP_BAL2 | Aion=$PRE_AION_BAL2"
echo "  Pre-split test1  : Go=$PRE_UP_BAL1 | Aion=$PRE_AION_BAL1"

echo "=== [G0 4/5] Gas-Boundary Failure Modes (fail4 DeliverTx OOG + fail5 CheckTx OOG) ==="
# Failure 4: DeliverTx OOG on Go (800k gas) vs SUCCESS on Aion!
BF4="$(sign_b64 call --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 800000 --gas-fee 1000000ugnot --max-deposit 5000000ugnot \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "gno.land/r/g0trial/g0ledger" "Credit" "alice=1")"
replay_tx "fail4_deliver_oog_800k" "$BF4" 0
SEQ=$((SEQ + 1))

# Failure 5: CheckTx OOG on Go (5k gas -> rejected pre-block, seq stays 10) vs accepted into block on Aion (seq becomes 11)!
BF5="$(sign_b64 call --key test1 --home "$AIONKEY_HOME" --password "$AIONKEY_PASS" \
    --gas-wanted 5000 --gas-fee 100000ugnot \
    "$CHAIN_ID" "$UP_ACCNUM" "$SEQ" "gno.land/r/g0trial/g0ledger" "Credit" "alice=1")"
replay_tx "fail5_checktx_oog_5000" "$BF5" 0

echo "=== [G0 5/5] Waiting for BOTH nodes >= height 100 & auditing tx-aligned LastResultsHash + headers ==="
wait_height "$UP_RPC" 100 "Upstream Go gnoland"
wait_height "$AION_RPC" 100 "Pure-Aion gnoland node"

POST_UP_RENDER="$("$AION_GNOKEY" query render "gno.land/r/g0trial/g0ledger" "" --remote "127.0.0.1:${UP_RPC}" --jsonrpc)"
POST_AION_RENDER="$("$AION_GNOKEY" query render "gno.land/r/g0trial/g0ledger" "" --remote "127.0.0.1:${AION_RPC}" --jsonrpc)"
POST_UP_OPS="$("$AION_GNOKEY" query qeval "gno.land/r/g0trial/g0ledger" "Ops()" --remote "127.0.0.1:${UP_RPC}" --jsonrpc)"
POST_AION_OPS="$("$AION_GNOKEY" query qeval "gno.land/r/g0trial/g0ledger" "Ops()" --remote "127.0.0.1:${AION_RPC}" --jsonrpc)"
POST_UP_SEQ="$(get_acc_field "$UP_RPC" sequence)"
POST_AION_SEQ="$(get_acc_field "$AION_RPC" sequence)"
POST_UP_BAL1="$("$AION_GNOKEY" query balance "$TEST1_ADDR" --remote "127.0.0.1:${UP_RPC}" --jsonrpc)"
POST_AION_BAL1="$("$AION_GNOKEY" query balance "$TEST1_ADDR" --remote "127.0.0.1:${AION_RPC}" --jsonrpc)"
POST_UP_BAL2="$("$AION_GNOKEY" query balance "$TEST2_ADDR" --remote "127.0.0.1:${UP_RPC}" --jsonrpc)"
POST_AION_BAL2="$("$AION_GNOKEY" query balance "$TEST2_ADDR" --remote "127.0.0.1:${AION_RPC}" --jsonrpc)"

python3 - "$UP_RPC" "$AION_RPC" "$TX_LOG" "$G0_REPORT_JSON" \
    "$PRE_UP_RENDER" "$PRE_AION_RENDER" "$PRE_UP_OPS" "$PRE_AION_OPS" "$PRE_UP_SEQ" "$PRE_AION_SEQ" \
    "$PRE_UP_BAL1" "$PRE_AION_BAL1" "$PRE_UP_BAL2" "$PRE_AION_BAL2" \
    "$POST_UP_RENDER" "$POST_AION_RENDER" "$POST_UP_OPS" "$POST_AION_OPS" "$POST_UP_SEQ" "$POST_AION_SEQ" \
    "$POST_UP_BAL1" "$POST_AION_BAL1" "$POST_UP_BAL2" "$POST_AION_BAL2" <<'PY'
import base64, json, re, sys, urllib.request

(up_rpc, aion_rpc, tx_log, report_path,
 pre_ur, pre_ar, pre_uo, pre_ao, pre_us, pre_as, pre_ub1, pre_ab1, pre_ub2, pre_ab2,
 post_ur, post_ar, post_uo, post_ao, post_us, post_as, post_ub1, post_ab1, post_ub2, post_ab2) = sys.argv[1:25]

def norm_hash(s):
    if not s:
        return ""
    if re.fullmatch(r"[0-9a-fA-F]{64}", s):
        return s.lower()
    return base64.b64decode(s).hex()

def get_block(port, h, who):
    with urllib.request.urlopen(f"http://127.0.0.1:{port}/block?height={h}", timeout=3) as resp:
        d = json.loads(resp.read().decode())
        r = d.get("result", d)
        hdr = r["block"]["header"]
        # Fail closed if /block JSON omits the `last_results_hash` key entirely!
        assert "last_results_hash" in hdr, f"{who} /block?height={h} missing 'last_results_hash' field in header!"
        txs = (r["block"].get("data") or {}).get("txs") or []
        return {
            "height": h,
            "app_hash": norm_hash(hdr.get("app_hash") or ""),
            "last_results_hash": norm_hash(hdr.get("last_results_hash") or ""),
            "tx_count": len(txs),
        }

go_blks = {h: get_block(up_rpc, h, "Go") for h in range(1, 102)}
aion_blks = {h: get_block(aion_rpc, h, "Aion") for h in range(1, 102)}

# Confirm Aion actually emits non-empty last_results_hash after tx blocks!
aion_nonempty_lrh = sum(1 for h in range(2, 101) if aion_blks[h]["last_results_hash"])
go_nonempty_lrh = sum(1 for h in range(2, 101) if go_blks[h]["last_results_hash"])
assert aion_nonempty_lrh > 0, "Aion never emitted a non-empty last_results_hash!"
assert go_nonempty_lrh > 0, "Go never emitted a non-empty last_results_hash!"

# Compare empty-block AppHash baseline (block 1 & 2) and sweep 1..100
app_matches = sum(1 for h in range(1, 101) if go_blks[h]["app_hash"] == aion_blks[h]["app_hash"])

# Tx-aligned LastResultsHash comparison: compare header[h_go + 1].last_results_hash vs header[h_aion + 1].last_results_hash!
txs = [json.loads(ln) for ln in open(tx_log) if ln.strip()]
tx_lrh_aligned = []
tx_lrh_matches = 0
tx_lrh_compared = 0
for rec in txs:
    gh = rec["go"].get("height") or 0
    ah = rec["aion"].get("height") or 0
    if gh > 0 and ah > 0:
        g_lrh = go_blks[gh + 1]["last_results_hash"] if (gh + 1) in go_blks else get_block(up_rpc, gh + 1, "Go")["last_results_hash"]
        a_lrh = aion_blks[ah + 1]["last_results_hash"] if (ah + 1) in aion_blks else get_block(aion_rpc, ah + 1, "Aion")["last_results_hash"]
        assert g_lrh and a_lrh, f"expected non-empty LHR for {rec['label']}: go={g_lrh!r} aion={a_lrh!r}"
        eq = (g_lrh == a_lrh)
        tx_lrh_compared += 1
        if eq:
            tx_lrh_matches += 1
        tx_lrh_aligned.append({
            "label": rec["label"],
            "go_height": gh, "go_next_lrh": g_lrh,
            "aion_height": ah, "aion_next_lrh": a_lrh,
            "match": eq,
        })
assert tx_lrh_compared == 10, f"expected 10 tx-aligned LHR comparisons (tx0..tx6 + fail2..fail4), got {tx_lrh_compared}"

# Empty-block LastResultsHash check: blocks whose previous block had 0 txs
go_empty_lrh = [go_blks[h]["last_results_hash"] for h in range(2, 101) if go_blks[h - 1]["tx_count"] == 0]
aion_empty_lrh = [aion_blks[h]["last_results_hash"] for h in range(2, 101) if aion_blks[h - 1]["tx_count"] == 0]
empty_go_val = sorted(set(go_empty_lrh))
empty_aion_val = sorted(set(aion_empty_lrh))
empty_lrh_parity = (empty_go_val == empty_aion_val)

report = {
    "upstream_commit": "b7190c08ceaa1c055993174bc11a5de78495bf35",
    "blocks_swept": 100,
    "app_hash_matches_by_height": app_matches,
    "empty_block_lrh": {"go_unique": empty_go_val, "aion_unique": empty_aion_val, "match": empty_lrh_parity},
    "tx_aligned_lrh": {"matches": tx_lrh_matches, "compared": tx_lrh_compared, "rows": tx_lrh_aligned},
    "sample_blocks": [{"height": h, "go": go_blks[h], "aion": aion_blks[h]} for h in (1, 2, 3, 100)],
    "pre_gas_split_state": {
        "render": {"go": pre_ur, "aion": pre_ar, "match": pre_ur == pre_ar},
        "ops": {"go": pre_uo, "aion": pre_ao},
        "test1_seq": {"go": pre_us, "aion": pre_as, "match": pre_us == pre_as},
        "test1_bal": {"go": pre_ub1, "aion": pre_ab1, "match": pre_ub1 == pre_ab1},
        "test2_bal": {"go": pre_ub2, "aion": pre_ab2, "match": pre_ub2 == pre_ab2},
    },
    "post_gas_split_state": {
        "render": {"go": post_ur, "aion": post_ar, "match": post_ur == post_ar},
        "ops": {"go": post_uo, "aion": post_ao},
        "test1_seq": {"go": post_us, "aion": post_as, "match": post_us == post_as},
        "test1_bal": {"go": post_ub1, "aion": post_ab1, "match": post_ub1 == post_ab1},
        "test2_bal": {"go": post_ub2, "aion": post_ab2, "match": post_ub2 == post_ab2},
    },
    "tx_comparisons": txs,
}
with open(report_path, "w") as f:
    json.dump(report, f, indent=2)

print("\n=== G0 100-BLOCK PARITY SUMMARY (PRODUCTION 'gnoland node', IDENTICAL genesis.json) ===")
print(f"  Block 1 AppHash        : Go={go_blks[1]['app_hash']!r} | Aion={aion_blks[1]['app_hash']!r}")
print(f"  Block 2 AppHash        : Go={go_blks[2]['app_hash']!r} | Aion={aion_blks[2]['app_hash']!r}")
print(f"  AppHash matches (1..100): {app_matches}/100")
print(f"  Empty-block LHR parity : match={empty_lrh_parity} (Go={empty_go_val}, Aion={empty_aion_val})")
print(f"  Tx-aligned LHR matches : {tx_lrh_matches}/{tx_lrh_compared} (non-empty LHR count: Go={go_nonempty_lrh}, Aion={aion_nonempty_lrh})")
for row in tx_lrh_aligned:
    print(f"    {row['label']:32s} Go[H={row['go_height']+1}]={row['go_next_lrh'][:16]}.. vs Aion[H={row['aion_height']+1}]={row['aion_next_lrh'][:16]}.. match={row['match']}")
print(f"  Pre-split  Render/Seq/Bal2: render_match={pre_ur==pre_ar} seq={pre_us}/{pre_as} bal2_match={pre_ub2==pre_ab2}")
print(f"  Post-split Render/Seq/Bal2: Go=({post_ur!r}, seq={post_us}) vs Aion=({post_ar!r}, seq={post_as})")
print(f"  JSON report saved: {report_path}")
PY
echo "G0_PARITY_TRIAL_COMPLETE"
