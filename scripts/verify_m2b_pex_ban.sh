#!/usr/bin/env bash
set -euo pipefail

# M2b PEX, Eclipse-Resistant AddrBook & Safe Peer-ID Banning Verification Gate:
#   [1/6] CLI fail-closed guards (--seeds id@host:port required, wildcard rejected, default routability filter)
#   [2/6] Seed-only 4-validator cluster (val1..3 ONLY know val0 via --seeds -> full mesh n_peers=3 each!)
#   [3/6] Kill seed val0 -> cluster keeps advancing -> restart val3 from addrbook.json with seed STILL DEAD!
#   [4/6] --private-peer-ids exclusion (never leaked in PEX or addrbook.json) & --pex=false ignore-without-ban
#   [5/6] Safe peer-ID banning: unsolicited PEX, malformed PEX, oversized PEX, bad-sig vote BANNED; future-height vote NOT banned
#   [6/6] Corrupt addrbook.json fail-safe recovery + zero false bans among honest validators

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

AION_ROOT="${AION_ROOT:-../aion}"
AIONC="${AIONC:-$AION_ROOT/bin/aionc}"
GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
ATTACKER="${M2_ATTACKER:-$ROOT/bin/m2-attacker}"

BASE="${M2B_PORT_BASE:-24400}"
P2P0=$((BASE + 0)); RPC0=$((BASE + 1))
P2P1=$((BASE + 2)); RPC1=$((BASE + 3))
P2P2=$((BASE + 4)); RPC2=$((BASE + 5))
P2P3=$((BASE + 6)); RPC3=$((BASE + 7))
P2P4=$((BASE + 8)); RPC4=$((BASE + 9))
P2P5=$((BASE + 10)); RPC5=$((BASE + 11))

CHAIN="aion-m2b-pex"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/m2b_pex_ban.XXXXXX")"
PIDS=()

stop_pid() {
    local p="$1" i
    [[ -n "$p" ]] || return 0
    kill -TERM "$p" 2>/dev/null || return 0
    for i in $(seq 1 40); do
        kill -0 "$p" 2>/dev/null || { wait "$p" 2>/dev/null || true; return 0; }
        sleep 0.1
    done
    kill -KILL "$p" 2>/dev/null || true
    wait "$p" 2>/dev/null || true
}

cleanup() {
    local p
    for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && stop_pid "$p"; done
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    for n in val0 val1 val2 val3 privnode nopex; do
        if [[ -f "$TMP/$n.log" ]]; then
            echo "--- $n.log (tail) ---" >&2
            tail -n 25 "$TMP/$n.log" >&2 || true
        fi
    done
    exit 1
}

[[ -x "$GNOLAND" ]] || fail "missing $GNOLAND"
[[ -x "$ATTACKER" ]] || fail "missing $ATTACKER"

rpc_get() { curl -sf --max-time 4 "http://127.0.0.1:$1$2"; }
rpc_height() {
    rpc_get "$1" /status 2>/dev/null | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0
}
rpc_peers() {
    rpc_get "$1" /net_info 2>/dev/null | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["n_peers"]))' 2>/dev/null || echo 0
}
wait_height() {
    local port="$1" target="$2" secs="$3" label="$4" i
    for i in $(seq 1 $((secs * 4))); do
        local h; h="$(rpc_height "$port")"
        if [[ "$h" -ge "$target" ]]; then return 0; fi
        sleep 0.25
    done
    fail "port $port did not reach height $target ($label), stuck at $(rpc_height "$port")"
}
wait_peers() {
    local port="$1" target="$2" secs="$3" label="$4" i
    for i in $(seq 1 $((secs * 4))); do
        local np; np="$(rpc_peers "$port")"
        if [[ "$np" -ge "$target" ]]; then return 0; fi
        sleep 0.25
    done
    fail "port $port did not reach $target peers ($label), stuck at $(rpc_peers "$port")"
}

echo "=== [M2b 1/6] CLI --seeds fail-closed guards & key/genesis setup ==="
GEN="$TMP/genesis.json"
VAL_FLAGS=()
NODE_IDS=()
VAL_ADDRS=()
for idx in 0 1 2 3; do
    H="$TMP/val$idx"
    mkdir -p "$H"
    SOUT="$("$GNOLAND" secrets init --data-dir "$H")"
    NID="$(echo "$SOUT" | sed -n 's/.*node_id=\([^ ]*\).*/\1/p')"
    VADDR="$(echo "$SOUT" | sed -n 's/.*validator_address=\([^ ]*\).*/\1/p')"
    [[ -n "$NID" && -n "$VADDR" ]] || fail "failed to parse secrets init for val$idx: $SOUT"
    NODE_IDS+=("$NID")
    VAL_ADDRS+=("$VADDR")
    PK="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pub_key"]["value"])' "$H/priv_validator_key.json")"
    VAL_FLAGS+=(--validator "val$idx=$PK:10")
done
"$GNOLAND" genesis init --chain-id "$CHAIN" --out "$GEN" "${VAL_FLAGS[@]}" >/dev/null

# Seeds MUST require id@host:port and reject wildcard hosts
! "$GNOLAND" node --home "$TMP/val1" --genesis "$GEN" --p2p-laddr "127.0.0.1:$P2P1" --seeds "127.0.0.1:$P2P0" >/dev/null 2>&1 || \
    fail "--seeds accepted address without id@"
! "$GNOLAND" node --home "$TMP/val1" --genesis "$GEN" --p2p-laddr "127.0.0.1:$P2P1" --seeds "${NODE_IDS[0]}@0.0.0.0:$P2P0" >/dev/null 2>&1 || \
    fail "--seeds accepted wildcard 0.0.0.0 host"
echo "  [OK] --seeds strict id@host:port & wildcard fail-closed guards passed"

echo "=== [M2b 2/6] Seed-only 4-validator full-mesh discovery (ZERO --peers between val1..val3) ==="
SEED0="${NODE_IDS[0]}@127.0.0.1:$P2P0"

# val0 is ONLY a listener/seed (no --peers, no --seeds)
"$GNOLAND" node --home "$TMP/val0" --genesis "$GEN" --moniker val0 \
    --p2p-laddr "127.0.0.1:$P2P0" --rpc-laddr "127.0.0.1:$RPC0" \
    --allow-private-addrs --block-ms 300 --snapshot-interval 0 \
    >"$TMP/val0.log" 2>&1 &
PIDS+=($!)
sleep 0.6

# val1, val2, val3 ONLY pass --seeds val0! They discover each other exclusively via CH_DISCOVERY PEX!
"$GNOLAND" node --home "$TMP/val1" --genesis "$GEN" --moniker val1 \
    --p2p-laddr "127.0.0.1:$P2P1" --rpc-laddr "127.0.0.1:$RPC1" \
    --seeds "$SEED0" --allow-private-addrs --block-ms 300 --snapshot-interval 0 \
    >"$TMP/val1.log" 2>&1 &
PIDS+=($!)
"$GNOLAND" node --home "$TMP/val2" --genesis "$GEN" --moniker val2 \
    --p2p-laddr "127.0.0.1:$P2P2" --rpc-laddr "127.0.0.1:$RPC2" \
    --seeds "$SEED0" --allow-private-addrs --block-ms 300 --snapshot-interval 0 \
    >"$TMP/val2.log" 2>&1 &
PIDS+=($!)
"$GNOLAND" node --home "$TMP/val3" --genesis "$GEN" --moniker val3 \
    --p2p-laddr "127.0.0.1:$P2P3" --rpc-laddr "127.0.0.1:$RPC3" \
    --seeds "$SEED0" --allow-private-addrs --block-ms 300 --snapshot-interval 0 \
    >"$TMP/val3.log" 2>&1 &
PIDS+=($!)

wait_peers "$RPC0" 3 25 "val0 full mesh"
wait_peers "$RPC1" 3 25 "val1 discovered val2+val3 via PEX"
wait_peers "$RPC2" 3 25 "val2 discovered val1+val3 via PEX"
wait_peers "$RPC3" 3 25 "val3 discovered val1+val2 via PEX"
wait_height "$RPC0" 6 25 "seed-only mesh height 6"
wait_height "$RPC3" 6 15 "val3 synced height 6"
echo "  [OK] seed-only 4-val cluster formed full mesh (n_peers=3 each) and reached height $(rpc_height "$RPC0")"

echo "=== [M2b 3/6] Kill seed val0 -> cluster keeps advancing -> restart val3 from addrbook.json with seed STILL DEAD ==="
stop_pid "${PIDS[0]}"
PIDS[0]=""
H_AFTER_SEED_KILL="$(rpc_height "$RPC1")"
wait_height "$RPC1" $((H_AFTER_SEED_KILL + 5)) 25 "3-val cluster continues after seed val0 killed"
wait_height "$RPC2" $((H_AFTER_SEED_KILL + 5)) 15 "val2 advances without seed"
wait_height "$RPC3" $((H_AFTER_SEED_KILL + 5)) 15 "val3 advances without seed"

# Stop val3 cleanly (writes addrbook.json), verify addrbook.json has peers, then restart val3 with val0 STILL DEAD!
stop_pid "${PIDS[3]}"
[[ -f "$TMP/val3/addrbook.json" ]] || fail "val3 did not persist addrbook.json on shutdown"
grep -q "${NODE_IDS[1]}" "$TMP/val3/addrbook.json" || grep -q "${NODE_IDS[2]}" "$TMP/val3/addrbook.json" || \
    fail "val3/addrbook.json missing discovered peers: $(cat "$TMP/val3/addrbook.json")"

H_BEFORE_V3="$(rpc_height "$RPC1")"
sleep 1

# Restart val3 on a BRAND-NEW P2P port (P2P3+100) while seed val0 is STILL DEAD!
# Because val1 & val2 only knew val3's old port P2P3, they CANNOT dial val3 — proving val3
# itself loaded addrbook.json and dialed val1/val2 outbound!
P2P3_NEW=$((P2P3 + 100))
"$GNOLAND" node --home "$TMP/val3" --genesis "$GEN" --moniker val3 \
    --p2p-laddr "127.0.0.1:$P2P3_NEW" --rpc-laddr "127.0.0.1:$RPC3" \
    --seeds "$SEED0" --allow-private-addrs --block-ms 300 --snapshot-interval 0 \
    >>"$TMP/val3.log" 2>&1 &
PIDS[3]=$!
wait_peers "$RPC3" 2 20 "val3 dialed peers outbound from addrbook.json on new port with seed val0 dead"
grep -q "LOADED_ADDRBOOK" "$TMP/val3.log" || fail "val3 did not log LOADED_ADDRBOOK on restart"
wait_height "$RPC3" $((H_BEFORE_V3 + 5)) 25 "val3 resumed consensus after addrbook.json restart"
echo "  [OK] cluster survived seed death AND val3 dialed out from addrbook.json on fresh port with seed STILL DEAD (height=$(rpc_height "$RPC3"))"

echo "=== [M2b 4/6] --private-peer-ids exclusion, default routability filter & --pex=false ==="
mkdir -p "$TMP/privnode" "$TMP/nopex" "$TMP/pubonly"
"$GNOLAND" secrets init --data-dir "$TMP/privnode" >/dev/null
"$GNOLAND" secrets init --data-dir "$TMP/nopex" >/dev/null
"$GNOLAND" secrets init --data-dir "$TMP/pubonly" >/dev/null

# privnode connects to BOTH val1 and val2, marking val1 as --private-peer-ids!
"$GNOLAND" node --home "$TMP/privnode" --genesis "$GEN" --full-node --moniker privnode \
    --p2p-laddr "127.0.0.1:$P2P4" --rpc-laddr "127.0.0.1:$RPC4" \
    --peers "${NODE_IDS[1]}@127.0.0.1:$P2P1,${NODE_IDS[2]}@127.0.0.1:$P2P2" \
    --private-peer-ids "${NODE_IDS[1]}" --allow-private-addrs --snapshot-interval 0 \
    >"$TMP/privnode.log" 2>&1 &
PIDS+=($!)
wait_peers "$RPC4" 2 15 "privnode connected to val1+val2"

PQ_OUT="$("$ATTACKER" pex-query 127.0.0.1 "$P2P4" "$CHAIN" 3000 2>&1)" || fail "pex-query failed: $PQ_OUT"
echo "$PQ_OUT" | grep -q "got_resp=1" || fail "privnode did not reply to DISC_MSG_REQUEST: $PQ_OUT"
echo "$PQ_OUT" | grep -q "PEX_ENTRY ${NODE_IDS[2]}@" || fail "privnode did not share non-private peer val2: $PQ_OUT"
! echo "$PQ_OUT" | grep -q "${NODE_IDS[1]}" || fail "PRIVACY LEAK: private peer val1 appeared in PEX response: $PQ_OUT"

# Stop privnode to flush addrbook.json and verify private peer ID is NEVER persisted in addrbook.json
stop_pid "${PIDS[4]}"
PIDS[4]=""
if [[ -f "$TMP/privnode/addrbook.json" ]]; then
    ! grep -q "${NODE_IDS[1]}" "$TMP/privnode/addrbook.json" || \
        fail "PRIVACY LEAK: private peer val1 persisted in addrbook.json: $(cat "$TMP/privnode/addrbook.json")"
fi

# Test default routability filter (WITHOUT --allow-private-addrs): loopback 127.0.0.1 MUST NOT be shared or saved!
"$GNOLAND" node --home "$TMP/pubonly" --genesis "$GEN" --full-node --moniker pubonly \
    --p2p-laddr "127.0.0.1:$P2P4" --rpc-laddr "127.0.0.1:$RPC4" \
    --peers "${NODE_IDS[1]}@127.0.0.1:$P2P1" --snapshot-interval 0 \
    >"$TMP/pubonly.log" 2>&1 &
PIDS[4]=$!
wait_peers "$RPC4" 1 15 "pubonly connected to val1"
PQ_PUB=""
for _ in 1 2 3; do
    PQ_PUB="$("$ATTACKER" pex-query 127.0.0.1 "$P2P4" "$CHAIN" 6000 2>&1)" || fail "pubonly pex-query failed: $PQ_PUB"
    echo "$PQ_PUB" | grep -q "got_resp=1" && break
    sleep 1
done
echo "$PQ_PUB" | grep -q "got_resp=1 count=0" || fail "default routability filter leaked loopback addr in PEX: $PQ_PUB"
stop_pid "${PIDS[4]}"
PIDS[4]=""
[[ ! -f "$TMP/pubonly/addrbook.json" ]] || ! grep -q "127\.0\.0\.1" "$TMP/pubonly/addrbook.json" || \
    fail "default routability filter saved loopback addr to addrbook.json"

# Test --pex=false: unsolicited DISC_MSG_RESPONSE is ignored WITHOUT banning!
"$GNOLAND" node --home "$TMP/nopex" --genesis "$GEN" --full-node --moniker nopex \
    --p2p-laddr "127.0.0.1:$P2P5" --rpc-laddr "127.0.0.1:$RPC5" \
    --peers "${NODE_IDS[1]}@127.0.0.1:$P2P1" --pex=false --allow-private-addrs --snapshot-interval 0 \
    >"$TMP/nopex.log" 2>&1 &
PIDS+=($!)
wait_peers "$RPC5" 1 15 "nopex connected to val1"
NP_PROBE="$("$ATTACKER" ban-probe 127.0.0.1 "$P2P5" "$CHAIN" 1 2>&1)" || fail "nopex ban-probe failed: $NP_PROBE"
echo "$NP_PROBE" | grep -q "first_ok=1 second_ok=1" || fail "--pex=false wrongly banned unsolicited PEX sender: $NP_PROBE"
echo "  [OK] --private-peer-ids exclusion, default routability filter (0 loopback leaks), and --pex=false ignore-without-ban passed"

echo "=== [M2b 5/6] Safe Peer-ID Banning (sender-verifiable faults banned; future-height vote NOT banned) ==="
# 5a. Unsolicited DISC_MSG_RESPONSE against PEX-enabled val1 -> MUST BE BANNED (second_ok=0)
BP1="$("$ATTACKER" ban-probe 127.0.0.1 "$P2P1" "$CHAIN" 1 2>&1)" || fail "ban-probe kind=1 failed: $BP1"
echo "$BP1" | grep -q "first_ok=1 second_ok=0" || fail "unsolicited PEX response was NOT banned: $BP1"

# 5b. Malformed CH_DISCOVERY payload against val1 -> MUST BE BANNED (second_ok=0)
BP2="$("$ATTACKER" ban-probe 127.0.0.1 "$P2P1" "$CHAIN" 2 2>&1)" || fail "ban-probe kind=2 failed: $BP2"
echo "$BP2" | grep -q "first_ok=1 second_ok=0" || fail "malformed CH_DISCOVERY was NOT banned: $BP2"

# 5c. Oversized >32-entry DISC_MSG_RESPONSE against val1 -> MUST BE BANNED (second_ok=0)
BP5="$("$ATTACKER" ban-probe 127.0.0.1 "$P2P1" "$CHAIN" 5 2>&1)" || fail "ban-probe kind=5 failed: $BP5"
echo "$BP5" | grep -q "first_ok=1 second_ok=0" || fail "oversized >32 PEX response was NOT banned: $BP5"

# 5d. Bad Ed25519 signature vote at current height against val1 -> MUST BE BANNED (second_ok=0)
# Fetch sorted validator[0] address from live /validators RPC so ValidatorIndex=0 matches ValidatorAddress!
VAL_IDX0_ADDR="$(rpc_get "$RPC1" /validators | python3 -c 'import json,sys; print(json.load(sys.stdin)["result"]["validators"][0]["address"])')"
CUR_H_BAN="$(( $(rpc_height "$RPC1") + 1 ))"
BP4="$("$ATTACKER" ban-probe 127.0.0.1 "$P2P1" "$CHAIN" 4 "$CUR_H_BAN" "$VAL_IDX0_ADDR" 2>&1)" || fail "ban-probe kind=4 failed: $BP4"
echo "$BP4" | grep -q "first_ok=1 second_ok=0" || fail "forged Ed25519 vote sig at cur_height was NOT banned: $BP4"

# 5e. Future-height vote (H=999999) against val1 -> MUST NOT BE BANNED (second_ok=1)!
BP3="$("$ATTACKER" ban-probe 127.0.0.1 "$P2P1" "$CHAIN" 3 2>&1)" || fail "ban-probe kind=3 failed: $BP3"
echo "$BP3" | grep -q "first_ok=1 second_ok=1" || fail "future-height vote caused FALSE-POSITIVE BAN: $BP3"
echo "  [OK] safe peer-ID banning passed (unsolicited/malformed/oversized PEX + bad-sig vote BANNED; future-height vote NOT banned)"

echo "=== [M2b 6/6] Corrupt addrbook.json fail-safe recovery & zero false bans among honest validators ==="
# Write corrupt addrbook.json into nopex home, restart with deterministic exempt persistent peer ID, verify warning + persistent ban exemption!
stop_pid "${PIDS[5]}"
PIDS[5]=""
EXEMPT_ID="$("$ATTACKER" print-exempt-id)"
printf 'CORRUPT_NOT_JSON{{{broken\n' > "$TMP/nopex/addrbook.json"
"$GNOLAND" node --home "$TMP/nopex" --genesis "$GEN" --full-node --moniker nopex \
    --p2p-laddr "127.0.0.1:$P2P5" --rpc-laddr "127.0.0.1:$RPC5" \
    --peers "${NODE_IDS[1]}@127.0.0.1:$P2P1,${EXEMPT_ID}@127.0.0.1:44499" --allow-private-addrs --snapshot-interval 0 \
    >"$TMP/nopex_corrupt.log" 2>&1 &
PIDS[5]=$!
wait_peers "$RPC5" 1 15 "nopex recovered from corrupt addrbook.json"
grep -q "WARN: corrupt addrbook.json" "$TMP/nopex_corrupt.log" || fail "corrupt addrbook.json did not log warning"

# Persistent peer sending malformed CH_DISCOVERY MUST be disconnected but NOT banned (second_ok=1 + PEER_FAULT_EXEMPT)!
BP6="$("$ATTACKER" ban-probe 127.0.0.1 "$P2P5" "$CHAIN" 6 2>&1)" || fail "ban-probe kind=6 failed: $BP6"
echo "$BP6" | grep -q "first_ok=1 second_ok=1" || fail "configured persistent peer was wrongly BANNED: $BP6"
grep -q "PEER_FAULT_EXEMPT persistent_peer=$EXEMPT_ID" "$TMP/nopex_corrupt.log" || fail "missing PEER_FAULT_EXEMPT log for persistent peer"

# Verify ZERO honest validators were ever banned in any validator log!
for idx in 1 2 3; do
    for hon in "${NODE_IDS[@]}"; do
        if grep -q "PEER_BANNED id=$hon " "$TMP/val$idx.log"; then
            fail "FALSE BAN: honest validator $hon was banned in val$idx.log!"
        fi
    done
done
echo "  [OK] corrupt addrbook.json recovered, persistent peer ban exemption verified & 0 false bans across honest validators"
echo "M2B_PEX_BAN_PASS"
