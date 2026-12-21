#!/usr/bin/env bash
set -euo pipefail

# Full-node fast-sync over blocks that hold txs: 1 validator, full node F1 started after every tx block,
# then F2 from a copy of F1's data dir (halt snapshot S) that fast-syncs the later tx blocks.
# App hash, height, balances and upgrade plan must match the validator. SIGTERM only.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
BASE="${FNS_PORT_BASE:-42420}"   # V p2p/rpc BASE/+1, F1 BASE+10/+11, F2 BASE+20/+21 (42420-42449)
VP=$BASE; F1P=$((BASE + 10)); F2P=$((BASE + 20))
CHAIN=fns-chain
UPG_H=100000
TMP="$(mktemp -d "${TMPDIR:-/tmp}/fns.XXXXXX")"
PIDS=()
LOG="$TMP/v.log"

# Every wait has a deadline: SIGTERM, then at most 30 s for the node to exit (never SIGKILL).
stop() {  # pid
    local i
    kill -TERM "$1" 2>/dev/null || return 0
    for i in $(seq 1 120); do
        kill -0 "$1" 2>/dev/null || { wait "$1" 2>/dev/null || true; return 0; }
        sleep 0.25
    done
    echo "WARN: pid $1 still running 30 s after SIGTERM" >&2
}
cleanup() {
    local p
    for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && stop "$p"; done
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    declare -F height >/dev/null && echo "heights: V=$(height "$VP") F1=$(height "$F1P") F2=$(height "$F2P")" >&2
    echo "last fastsync line: $(grep -h '\[fastsync\]' "$LOG" 2>/dev/null | tail -n 1)" >&2
    echo "--- $(basename "$LOG") ---" >&2
    tail -n 25 "$LOG" 2>/dev/null | cut -c1-300 >&2 || true
    exit 1
}

[[ -x "$GNOLAND" && -x "$GNOKEY" ]] || fail "build bin/gnoland and bin/gnokey first (scripts/verify_aionland.sh)"
ALICE="$("$GNOKEY" addr alice aion-dev-alice | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
BOB="$("$GNOKEY" addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[[ -n "$ALICE" && -n "$BOB" ]] || fail "no dev addresses"
printf '[upgrade]\nauthority = "%s"\n' "$ALICE" >"$TMP/params.toml"

start() {  # name, p2p port, peers, data dir, log, extra args...
    local p="$2" peers="$3" dir="$4"
    LOG="$5"
    shift 5
    "$GNOLAND" start --chain-id "$CHAIN" --val-count 1 --snapshot-interval "${SNAP_IV:-0}" --rpc-port $((p + 1)) --p2p-port "$p" \
        --peers "$peers" --data-dir "$dir" --genesis-params "$TMP/params.toml" --block-ms 1000 "$@" >>"$LOG" 2>&1 &
    PIDS+=($!)
    LAST_PID=$!
}
gk() {  # gnokey with a 60 s deadline where timeout(1) exists (CI)
    if command -v timeout >/dev/null; then timeout 60 "$GNOKEY" "$@"; else "$GNOKEY" "$@"; fi
}
rpc() { curl -sf --max-time 5 "http://127.0.0.1:$(($1 + 1))$2"; }
height() { rpc "$1" /status 2>/dev/null | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0; }
ready_field() {  # log, field: from the node's READY line
    sed -n "s/.*\] READY .* $2=\([^ ]*\).*/\1/p" "$1" | tail -n 1
}
wait_height() {  # port, height, what
    local i
    for i in $(seq 1 240); do
        [[ "$(height "$1")" -ge "$2" ]] && return 0
        sleep 0.25
    done
    fail "port $1 did not reach height $2 ($3), at $(height "$1")"
}
# Height and code of a tx from /tx; fails unless code 0.
tx_height() {  # tx hash hex
    local i out
    for i in $(seq 1 80); do
        out="$(rpc "$VP" "/tx?hash=0x$1" 2>/dev/null | python3 -c 'import json,sys
r=json.load(sys.stdin)["result"]
print(int(r["height"]), int(r["tx_result"]["code"]))' 2>/dev/null)" || true
        if [[ -n "$out" ]]; then
            [[ "${out#* }" == 0 ]] || fail "tx $1 failed: $(rpc "$VP" "/tx?hash=0x$1")"
            echo "${out% *}"
            return 0
        fi
        sleep 0.25
    done
    fail "tx $1 not found by /tx"
}
tx_hash_of() { sed -n 's/.*tx_hash=\([0-9a-fA-F]*\).*/\1/p' <<<"$1" | head -n 1 | tr 'A-F' 'a-f'; }
commit_send() {  # key, to
    local out
    out="$(gk maketx send --remote "127.0.0.1:$((VP + 1))" --broadcast "$1" "$CHAIN" "$2" 1000ugnot 2>&1)" ||
        fail "send from $1: $out"
    commit_hash "$out"
}
commit_hash() { python3 -c 'import json,sys; print(json.loads(sys.argv[1])["hash"].lower())' "$1" || fail "no hash in: $1"; }
sign_send() {  # secret, from addr, to: signed at the current sequence
    local acct an sq out hex
    acct="$(query "$VP" "auth/accounts/$2")"
    an="$(sed -n 's/.*"account_number":"*\([0-9]*\).*/\1/p' <<<"$acct")"
    sq="$(sed -n 's/.*"sequence":"*\([0-9]*\).*/\1/p' <<<"$acct")"
    [[ -n "$an" && -n "$sq" ]] || fail "no account number/sequence for $2: $acct"
    out="$(gk maketx send "$1" "$CHAIN" "$an" "$sq" "$3" 1000ugnot 200000 1000 2>&1)" || fail "sign from $1: $out"
    hex="$(sed -n 's/.*tx_hex=\([0-9a-fA-F]*\).*/\1/p' <<<"$out")"
    [[ -n "$hex" ]] || fail "no signed tx from $1: $out"
    echo "$hex"
}
# Sends signed txs at once with broadcast_tx_sync, so one block takes them all; prints their hashes.
sync_send_all() {  # tx hex...
    python3 - "http://127.0.0.1:$((VP + 1))/" "$@" <<'PY' || fail "broadcast_tx_sync refused"
import base64, hashlib, json, sys, threading, urllib.request
txs = [bytes.fromhex(hx) for hx in sys.argv[2:]]
go, res = threading.Barrier(len(txs)), [None] * len(txs)
def send(i):
    body = json.dumps({"jsonrpc": "2.0", "id": 1, "method": "broadcast_tx_sync",
                       "params": {"tx": base64.b64encode(txs[i]).decode()}}).encode()
    go.wait()
    res[i] = json.load(urllib.request.urlopen(urllib.request.Request(sys.argv[1], data=body), timeout=5))
ts = [threading.Thread(target=send, args=(i,)) for i in range(len(txs))]
for t in ts: t.start()
for t in ts: t.join()
for raw, r in zip(txs, res):
    if r is None or r.get("error") is not None or r["result"].get("error") is not None:
        sys.exit("refused: %s" % r)
    print(hashlib.sha256(raw).hexdigest())
PY
}
query() {  # port, abci path -> raw value
    rpc "$1" "/abci_query_raw?path=$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$2")&data="
}
header_app_hash() {  # port, height -> lowercase hex
    rpc "$1" "/block?height=$2" | python3 -c 'import base64,json,sys
h=json.load(sys.stdin)["result"]["block"]["header"]["app_hash"]
try:
    bytes.fromhex(h); print(h.lower())
except ValueError:
    print(base64.b64decode(h).hex())'
}
# Same height as V, then app hash after each tx height (from the log), balances and plan.
check_node() {  # name, port, log, tx heights...
    local name="$1" p="$2" lg="$3" i hv hn h got want
    shift 3
    LOG="$lg"
    for i in $(seq 1 120); do
        hv="$(height "$VP")"; hn="$(height "$p")"
        [[ "$hv" -eq "$hn" && "$hn" -gt "$LAST_TX" ]] && break
        sleep 0.25
    done
    [[ "$hv" -eq "$hn" && "$hn" -gt "$LAST_TX" ]] || fail "$name at $hn, validator at $hv (want equal, > $LAST_TX)"
    local nid
    nid="$(ready_field "$lg" node_id)"
    [[ -n "$nid" && "$nid" != "$(ready_field "$TMP/v.log" node_id)" ]] || fail "$name node_id '$nid' is empty or the validator's"
    [[ "$(ready_field "$lg" validator)" == 0 && "$(ready_field "$TMP/v.log" validator)" == 1 ]] || fail "$name is a validator"
    ! grep -q "peer failed\|verify failed" "$lg" || fail "$name log has a failed sync: $(grep -m1 "peer failed\|verify failed" "$lg")"
    for h in "$@"; do
        got="$(sed -n "s/^\[fastsync\] caught up height=$h app_hash=\([0-9a-fA-F]*\).*/\1/p" "$lg" | tail -n 1 | tr 'A-F' 'a-f')"
        [[ -n "$got" ]] || fail "$name log has no '[fastsync] caught up height=$h'"
        want="$(header_app_hash "$VP" $((h + 1)))"
        [[ "$got" == "$want" ]] || fail "$name app hash after $h is $got, validator header $((h + 1)) has $want"
    done
    for a in "$ALICE" "$BOB"; do
        [[ "$(query "$VP" "bank/balances/$a")" == *ugnot* ]] || fail "no balance for $a on the validator"
        [[ "$(query "$p" "bank/balances/$a")" == "$(query "$VP" "bank/balances/$a")" ]] ||
            fail "$name balance of $a differs from the validator"
    done
    for k in upgrade/at_height upgrade/at_version; do
        [[ "$(query "$p" "store/params/$k")" == "$(query "$VP" "store/params/$k")" ]] || fail "$name $k differs"
    done
    [[ "$(query "$p" store/params/upgrade/at_height)" == "$UPG_H" ]] || fail "$name upgrade plan is not at $UPG_H"
    echo "  $name: height $hn, app hashes at tx heights $*, balances and upgrade plan match"
}

echo "[1/5] validator, tx blocks: send (commit), 2 sends in one block (sync), schedule-upgrade $UPG_H, send"
SNAP_IV=3 start v "$VP" "$VP,$F1P,$F2P" "$TMP/v" "$TMP/v.log" --val-index 0
V_PID=$LAST_PID
wait_height "$VP" 1 "first block"
T1="$(commit_send aion-dev-alice "$BOB")"
X2="$(sign_send aion-dev-alice "$ALICE" "$BOB")"
X3="$(sign_send aion-dev-bob "$BOB" "$ALICE")"
SYNC_HASHES="$(sync_send_all "$X2" "$X3")"
T2="$(sed -n 1p <<<"$SYNC_HASHES")"; T3="$(sed -n 2p <<<"$SYNC_HASHES")"
[[ "$T2" == "$(tx_hash_of "tx_hash=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(bytes.fromhex(sys.argv[1])).hexdigest())' "$X2")")" ]] || fail "tx hash"
wait_height "$VP" "$(($(height "$VP") + 1))" "the 2-tx block"
OUT_U="$(gk maketx schedule-upgrade --remote "127.0.0.1:$((VP + 1))" --broadcast aion-dev-alice "$CHAIN" "$UPG_H" 2 2>&1)" ||
    fail "schedule-upgrade: $OUT_U"
T4="$(commit_hash "$OUT_U")"
T5="$(commit_send aion-dev-bob "$ALICE")"
H1="$(tx_height "$T1")"; H2="$(tx_height "$T2")"; H3="$(tx_height "$T3")"; H4="$(tx_height "$T4")"; H5="$(tx_height "$T5")"
echo "  tx heights: send=$H1 sync=$H2,$H3 schedule=$H4 send=$H5"
[[ "$H2" -eq "$H3" ]] || fail "the two sync sends landed in blocks $H2 and $H3, want one block"
[[ "$H1" -ne "$H2" && "$H2" -ne "$H5" && "$H1" -ne "$H5" ]] || fail "sends not in 3 different blocks"
TX_HS="$(printf '%s\n' "$H1" "$H2" "$H4" "$H5" | sort -n -u | tr '\n' ' ')"
LAST_TX="$(printf '%s\n' $TX_HS | tail -n 1)"
S="$(printf '%s\n' $TX_HS | head -n 1)"
wait_height "$VP" $((LAST_TX + 2)) "past the last tx block"
[[ "$UPG_H" -gt $((LAST_TX + 100)) ]] || fail "upgrade height too close to the tip"

echo "[2/5] F1 (full node, own node_id) starts after every tx block, halts at S=$S"
start f1 "$F1P" "$VP,$F1P" "$TMP/f1" "$TMP/f1a.log" --full-node --halt-height "$S"
F1_PID=$LAST_PID
for i in $(seq 1 240); do kill -0 "$F1_PID" 2>/dev/null || break; sleep 0.25; done
kill -0 "$F1_PID" 2>/dev/null && fail "F1 did not halt at $S within 60 s"
RC=0; wait "$F1_PID" || RC=$?
[[ "$RC" -eq 0 ]] || fail "F1 halt at $S exited $RC"
grep -q "reached halt height $S" "$LOG" || fail "F1 did not halt at $S"
[[ -f "$TMP/f1/snapshots/$S.snap" ]] || fail "no $S.snap in F1's data dir"
cp -R "$TMP/f1" "$TMP/f2"

echo "[3/5] F1 continues from $S.snap by fast-sync to the validator's tip"
start f1 "$F1P" "$VP,$F1P" "$TMP/f1" "$TMP/f1b.log" --full-node
F1_PID=$LAST_PID
wait_height "$F1P" $((LAST_TX + 1)) "F1 catch-up"
cat "$TMP/f1a.log" "$TMP/f1b.log" >"$TMP/f1.log"
check_node F1 "$F1P" "$TMP/f1.log" $TX_HS
stop "$F1_PID"

echo "[4/5] F2 from the copy of F1 at $S fast-syncs the later tx blocks"
start f2 "$F2P" "$VP,$F2P" "$TMP/f2" "$TMP/f2.log" --full-node
F2_PID=$LAST_PID
wait_height "$F2P" $((LAST_TX + 1)) "F2 catch-up"
grep -q "loaded snapshot at height $S," "$LOG" || fail "F2 did not start from $S.snap"
LATER="$(printf '%s\n' $TX_HS | awk -v s="$S" '$1 > s' | tr '\n' ' ')"
[[ -n "$LATER" ]] || fail "no tx block above S=$S"
check_node F2 "$F2P" "$TMP/f2.log" $LATER
stop "$F2_PID"

echo "[5/5] validator restarts on its home (snapshot + blocks.wal accepted); a fresh full node syncs from it"
stop "$V_PID"
SNAP_IV=3 start v "$VP" "$VP,$F1P,$F2P" "$TMP/v" "$TMP/v2.log" --val-index 0
V_PID=$LAST_PID
wait_height "$VP" $((LAST_TX + 4)) "validator after restart"
grep -q "loaded snapshot at height" "$LOG" || fail "validator restart did not load a snapshot"
! grep -q "CRITICAL" "$LOG" || fail "validator restart: $(grep -m1 CRITICAL "$LOG")"
start f3 "$F1P" "$VP,$F1P" "$TMP/f3" "$TMP/f3.log" --full-node
F3_PID=$LAST_PID
wait_height "$F1P" "$(height "$VP")" "fresh full node after the validator restart"
! grep -q "peer failed\|verify failed" "$LOG" || fail "fresh full node: $(grep -m1 "peer failed\|verify failed" "$LOG")"
stop "$F3_PID"
stop "$V_PID"
echo "FULLNODE_SYNC_PASS"
