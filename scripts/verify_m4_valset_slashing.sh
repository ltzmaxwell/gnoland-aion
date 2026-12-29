#!/usr/bin/env bash
set -euo pipefail

# M4 Verification Gate: Validator Lifecycle (PoA/Gov Add/Update/Remove + Bond)
# and Live Double-Sign Equivocation Detection, Automatic Evidence Submission,
# Permanent Tombstone & Configurable Slash (5%..100%).

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

AIONC="${AIONC:-$(command -v aionc || echo /tmp/aion/bin/aionc)}"
GNOLAND="${GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${GNOKEY:-$ROOT/bin/gnokey}"
ATTACKER="${ATTACKER:-$ROOT/bin/m2-attacker}"

if [ ! -x "$GNOLAND" ] || [ ! -x "$GNOKEY" ] || [ ! -x "$ATTACKER" ]; then
    echo "missing binaries: need $GNOLAND, $GNOKEY, $ATTACKER" >&2
    exit 1
fi

TMPDIR="$(mktemp -d -t m4_valset_slash.XXXXXX)"
PIDS=()
cleanup() {
    for p in "${PIDS[@]:-}"; do
        kill -9 "$p" 2>/dev/null || true
    done
    rm -rf "$TMPDIR"
}
trap cleanup EXIT

free_port() {
    python3 -c 'import socket; s=socket.socket(); s.bind(("127.0.0.1",0)); print(s.getsockname()[1]); s.close()'
}

rpc_height() {
    (curl -s --max-time 2 "http://127.0.0.1:$1/status" || true) | python3 -c 'import sys,json
try:
 d=json.load(sys.stdin)
 r=d.get("result",d)
 print(int(r["sync_info"]["latest_block_height"]))
except Exception:
 print(0)'
}

rpc_val_count() {
    (curl -s --max-time 2 "http://127.0.0.1:$1/validators" || true) | python3 -c 'import sys,json
try:
 d=json.load(sys.stdin)
 r=d.get("result",d)
 print(len(r.get("validators",[])))
except Exception:
 print(-1)'
}

rpc_val_power() {
    (curl -s --max-time 2 "http://127.0.0.1:$1/validators" || true) | python3 -c "import sys,json
try:
 d=json.load(sys.stdin)
 r=d.get('result',d)
 for v in r.get('validators',[]):
  if v.get('address')=='$2':
   print(int(v.get('voting_power',0)))
   sys.exit(0)
 print(0)
except Exception:
 print(-1)"
}

abci_query_val() {
    local port="$1" path="$2"
    local ep
    ep="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$path")"
    curl -s --max-time 3 "http://127.0.0.1:$port/abci_query_raw?path=$ep&data=" || true
}

wait_height() {
    local port="$1" target="$2" secs="${3:-45}"
    local i=0
    while [ "$i" -lt "$((secs * 4))" ]; do
        local h
        h="$(rpc_height "$port")"
        if [ "$h" -ge "$target" ]; then return 0; fi
        sleep 0.25
        i=$((i + 1))
    done
    echo "TIMEOUT waiting for port $port height >= $target (got $(rpc_height "$port"))" >&2
    for j in 0 1 2 3 4; do
        echo "--- val$j.log ---" >&2
        tail -n 10 "$TMPDIR/val$j.log" 2>/dev/null >&2 || true
    done
    return 1
}

echo "=== [M4 1/5] Fail-closed slash bps guards & real CSPRNG genesis init (4 vals + standby 5th) ==="
CHAIN_ID="aion-m4-valset"

for i in 0 1 2 3 4; do
    "$GNOLAND" secrets init --data-dir "$TMPDIR/val$i/secrets" >/dev/null
    "$GNOLAND" secrets show --data-dir "$TMPDIR/val$i/secrets" > "$TMPDIR/val$i.keys"
done

PUB0="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val0.keys")"
PUB1="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val1.keys")"
PUB2="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val2.keys")"
PUB3="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val3.keys")"
PUB4="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val4.keys")"

NID0="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val0.keys")"
NID1="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val1.keys")"
NID2="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val2.keys")"
NID3="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val3.keys")"
NID4="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val4.keys")"

ADDR3="$(sed -n 's/.*validator_address=\([^ ]*\).*/\1/p' "$TMPDIR/val3.keys")"
ADDR4="$(sed -n 's/.*validator_address=\([^ ]*\).*/\1/p' "$TMPDIR/val4.keys")"

GOV_ADDR="$("$GNOKEY" addr gov m4-gov-secret | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
EVE_ADDR="$("$GNOKEY" addr eve m4-eve-secret | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"

# Fail-closed check: bps < 500 or > 10000 must fail!
if "$GNOLAND" genesis init --chain-id "$CHAIN_ID" --out "$TMPDIR/bad.json" \
    --validator "val0=${PUB0}:10" --slash-double-sign-bps 400 >/dev/null 2>&1; then
    echo "FAIL: --slash-double-sign-bps 400 should have been rejected" >&2
    exit 1
fi
if "$GNOLAND" genesis init --chain-id "$CHAIN_ID" --out "$TMPDIR/bad.json" \
    --validator "val0=${PUB0}:10" --slash-double-sign-bps 10001 >/dev/null 2>&1; then
    echo "FAIL: --slash-double-sign-bps 10001 should have been rejected" >&2
    exit 1
fi

GENESIS="$TMPDIR/genesis.json"
"$GNOLAND" genesis init \
    --chain-id "$CHAIN_ID" \
    --out "$GENESIS" \
    --validator "val0=${PUB0}:10" \
    --validator "val1=${PUB1}:10" \
    --validator "val2=${PUB2}:10" \
    --validator "val3=${PUB3}:10" \
    --valset-authority "$GOV_ADDR" \
    --slash-double-sign-bps 2500 \
    --genesis-bond 400000 \
    --balance "${GOV_ADDR}=10000000ugnot" \
    --balance "${EVE_ADDR}=5000000ugnot" \
    --balance "${ADDR3}=1000000ugnot" >/dev/null

echo "  [OK] genesis initialized (valset/authority=$GOV_ADDR, slash_bps=2500, genesis_bond=400000)"

echo "=== [M4 2/5] Boot 4 live validators + standby val4; verify unauthorized update refused ==="
P2P0="$(free_port)"; RPC0="$(free_port)"
P2P1="$(free_port)"; RPC1="$(free_port)"
P2P2="$(free_port)"; RPC2="$(free_port)"
P2P3="$(free_port)"; RPC3="$(free_port)"
P2P4="$(free_port)"; RPC4="$(free_port)"

start_val() {
    local idx="$1" p2p="$2" rpc="$3"
    local peers=""
    local all_p2p=("$P2P0" "$P2P1" "$P2P2" "$P2P3" "$P2P4")
    local all_nid=("$NID0" "$NID1" "$NID2" "$NID3" "$NID4")
    for j in 0 1 2 3 4; do
        if [ "$j" != "$idx" ]; then
            peers="${peers}${peers:+,}${all_nid[$j]}@127.0.0.1:${all_p2p[$j]}"
        fi
    done
    "$GNOLAND" node \
        --home "$TMPDIR/val$idx" \
        --genesis "$GENESIS" \
        --moniker "val$idx" \
        --p2p-port "$p2p" \
        --rpc-port "$rpc" \
        --peers "$peers" \
        --block-ms 300 \
        --snapshot-interval 10 \
        >> "$TMPDIR/val$idx.log" 2>&1 &
    PIDS[$idx]="$!"
}

start_val 0 "$P2P0" "$RPC0"
start_val 1 "$P2P1" "$RPC1"
start_val 2 "$P2P2" "$RPC2"
start_val 3 "$P2P3" "$RPC3"
start_val 4 "$P2P4" "$RPC4"

wait_height "$RPC0" 3 45
wait_height "$RPC4" 3 45

if [ "$(rpc_val_count "$RPC0")" != "4" ]; then
    echo "FAIL: expected 4 initial validators, got $(rpc_val_count "$RPC0")" >&2
    exit 1
fi

# Unauthorized eve tries to add val4 -> MUST be rejected!
if "$GNOKEY" maketx update-validator --remote "127.0.0.1:$RPC0" --broadcast m4-eve-secret "$CHAIN_ID" "$PUB4" 10 200000 > "$TMPDIR/eve_out.txt" 2>&1; then
    echo "FAIL: unauthorized eve update-validator unexpectedly succeeded: $(cat "$TMPDIR/eve_out.txt")" >&2
    exit 1
fi
echo "  [OK] 4-val cluster live & unauthorized update-validator refused"

echo "=== [M4 3/5] Live PoA/Gov validator add (val4 + 200k bond), power update (10->15), & clean removal ==="
"$GNOKEY" maketx update-validator --remote "127.0.0.1:$RPC0" --broadcast m4-gov-secret "$CHAIN_ID" "$PUB4" 10 200000 > "$TMPDIR/add4.txt" 2>&1 || {
    echo "FAIL: gov add val4 failed: $(cat "$TMPDIR/add4.txt")" >&2
    exit 1
}
H_ADD="$(rpc_height "$RPC0")"
wait_height "$RPC0" "$((H_ADD + 3))" 45

if [ "$(rpc_val_count "$RPC0")" != "5" ] || [ "$(rpc_val_power "$RPC0" "$ADDR4")" != "10" ]; then
    echo "FAIL: val4 not active at power=10 after add (cnt=$(rpc_val_count "$RPC0"), pwr=$(rpc_val_power "$RPC0" "$ADDR4"))" >&2
    cat "$TMPDIR/add4.txt" >&2
    exit 1
fi
V4_INFO="$(abci_query_val "$RPC0" "valset/info/$ADDR4")"
echo "  val4 added: $V4_INFO"
echo "$V4_INFO" | grep -q '"power":10' && echo "$V4_INFO" | grep -q '"bond":200000' || { echo "FAIL: bad val4 info: $V4_INFO" >&2; exit 1; }

# Update val4 power 10 -> 15
"$GNOKEY" maketx update-validator --remote "127.0.0.1:$RPC0" --broadcast m4-gov-secret "$CHAIN_ID" "$PUB4" 15 0 > "$TMPDIR/upd4.txt" 2>&1 || {
    echo "FAIL: gov update val4 failed: $(cat "$TMPDIR/upd4.txt")" >&2
    exit 1
}
H_UPD="$(rpc_height "$RPC0")"
wait_height "$RPC0" "$((H_UPD + 3))" 45
if [ "$(rpc_val_power "$RPC0" "$ADDR4")" != "15" ]; then
    echo "FAIL: val4 power not updated to 15 (got $(rpc_val_power "$RPC0" "$ADDR4"))" >&2
    exit 1
fi

# Voluntarily remove val4 (power=0) -> bond 200k cleanly refunded!
"$GNOKEY" maketx update-validator --remote "127.0.0.1:$RPC0" --broadcast m4-gov-secret "$CHAIN_ID" "$PUB4" 0 0 > "$TMPDIR/rm4.txt" 2>&1 || {
    echo "FAIL: gov remove val4 failed: $(cat "$TMPDIR/rm4.txt")" >&2
    exit 1
}
H_RM="$(rpc_height "$RPC0")"
wait_height "$RPC0" "$((H_RM + 3))" 45
if [ "$(rpc_val_count "$RPC0")" != "4" ] || [ "$(rpc_val_power "$RPC0" "$ADDR4")" != "0" ]; then
    echo "FAIL: val4 not removed cleanly (cnt=$(rpc_val_count "$RPC0"), pwr=$(rpc_val_power "$RPC0" "$ADDR4"))" >&2
    exit 1
fi
V4_RM_INFO="$(abci_query_val "$RPC0" "valset/info/$ADDR4")"
echo "$V4_RM_INFO" | grep -q '"bond":0' && echo "$V4_RM_INFO" | grep -q '"tombstoned":false' || { echo "FAIL: val4 bond not refunded cleanly: $V4_RM_INFO" >&2; exit 1; }
echo "  [OK] live validator add -> power update (10->15) -> voluntary removal & bond refund verified!"

echo "=== [M4 4/5] Live late-vote double-sign injection on val3 -> automatic tombstone & 25% slash ==="
H_NOW="$(rpc_height "$RPC0")"
if [ "$H_NOW" -lt 14 ]; then
    wait_height "$RPC0" 14 45
    H_NOW="$(rpc_height "$RPC0")"
fi
EV_H="$((H_NOW - 2))"
echo "  Injecting late-vote Ed25519 equivocation for val3 ($ADDR3) at past height=$EV_H (cur=$H_NOW)..."
"$ATTACKER" equivocate 127.0.0.1 "$P2P0" "$CHAIN_ID" "$EV_H" "$TMPDIR/val3/secrets/priv_validator_key.json" 3

# Wait for automatic evidence detection, canonical zero-fee tx inclusion, and H+2 validator removal!
SLASHED_OK=0
for _ in $(seq 1 60); do
    V3_INFO="$(abci_query_val "$RPC0" "valset/info/$ADDR3")"
    if echo "$V3_INFO" | grep -q '"tombstoned":true' && [ "$(rpc_val_count "$RPC0")" = "3" ]; then
        SLASHED_OK=1
        break
    fi
    sleep 0.4
done

V3_INFO="$(abci_query_val "$RPC0" "valset/info/$ADDR3")"
V3_BAL="$(abci_query_val "$RPC0" "bank/balances/$ADDR3")"
echo "  val3 post-slash: info=$V3_INFO bal=$V3_BAL vals=$(rpc_val_count "$RPC0")"
if [ "$SLASHED_OK" != "1" ]; then
    echo "FAIL: val3 was not automatically tombstoned & removed after double-sign!" >&2
    grep -E "EVIDENCE|slashed|REJECT_VOTE" "$TMPDIR/val0.log" | tail -n 20 >&2 || true
    exit 1
fi
# 25% of 400000 bond = 100000 burned (remaining 300000) + 25% of 1000000 liquid bal = 250000 burned (remaining 750000) -> total slashed = 350000!
echo "$V3_INFO" | grep -q '"power":0' && echo "$V3_INFO" | grep -q '"bond":300000' && echo "$V3_INFO" | grep -q '"slashed":350000' || {
    echo "FAIL: unexpected val3 slash accounting: $V3_INFO" >&2
    exit 1
}
if [ "$V3_BAL" != '"750000ugnot"' ]; then
    echo "FAIL: expected val3 liquid balance \"750000ugnot\", got $V3_BAL" >&2
    exit 1
fi
H_POST="$(rpc_height "$RPC0")"
wait_height "$RPC0" "$((H_POST + 5))" 45
echo "  [OK] val3 automatically tombstoned, power=0, 25% bond+balance slashed (350000ugnot), 3 honest vals keep committing!"

echo "=== [M4 5/5] Permanent tombstone re-add refusal & snapshot/restart registry verification ==="
if "$GNOKEY" maketx update-validator --remote "127.0.0.1:$RPC0" --broadcast m4-gov-secret "$CHAIN_ID" "$PUB3" 10 0 > "$TMPDIR/readd3.txt" 2>&1; then
    echo "FAIL: governance re-add of permanently tombstoned val3 MUST be refused: $(cat "$TMPDIR/readd3.txt")" >&2
    exit 1
fi
grep -qi "tombstoned" "$TMPDIR/readd3.txt" || { echo "FAIL: expected tombstoned refusal message, got: $(cat "$TMPDIR/readd3.txt")" >&2; exit 1; }

# Restart val2 from snapshot/disk and verify registry consistency + exact val3 info match with val0!
VAL2_PID="${PIDS[2]}"
kill -TERM "$VAL2_PID" 2>/dev/null || true
wait "$VAL2_PID" 2>/dev/null || true
sleep 0.5
start_val 2 "$P2P2" "$RPC2"
H_RES="$(rpc_height "$RPC0")"
wait_height "$RPC2" "$((H_RES + 3))" 45
wait_height "$RPC0" "$((H_RES + 3))" 45

V3_INFO_VAL2="$(abci_query_val "$RPC2" "valset/info/$ADDR3")"
if [ "$V3_INFO_VAL2" != "$V3_INFO" ]; then
    echo "FAIL: restarted val2 val3 info mismatch: $V3_INFO_VAL2 != $V3_INFO" >&2
    exit 1
fi
echo "  [OK] tombstoned val3 re-add refused & val2 restarted cleanly with verified registry!"
echo "M4_VALSET_SLASHING_PASS"
