#!/usr/bin/env bash
set -euo pipefail

# Local-safe e2e gate for D12 peer snapshot joining (--snapshot-sync, /p2p/snapshot/*,
# gnoland snapshot list|verify, base_height > 1 storage & SIGTERM restart).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
BASE="${SNAP_JOIN_PORT_BASE:-47100}"
CHAIN="aion-snapjoin"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/aion_snapjoin.XXXXXX")"
PIDS=("" "" "" "" "")
NAMES=("val0" "val1" "val2" "val3" "full_snap")

cleanup() {
    for p in "${PIDS[@]}"; do
        if [[ -n "$p" ]]; then kill -TERM "$p" 2>/dev/null || true; fi
    done
    for p in "${PIDS[@]}"; do
        if [[ -n "$p" ]]; then wait "$p" 2>/dev/null || true; fi
    done
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    for i in 0 1 2 3 4; do
        if [[ -f "$TMP/node$i.log" ]]; then
            echo "--- ${NAMES[i]}.log ---" >&2
            tail -n 20 "$TMP/node$i.log" | cut -c1-300 >&2 || true
        fi
    done
    exit 1
}

[[ -x "$GNOLAND" && -x "$GNOKEY" ]] || fail "build bin/gnoland and bin/gnokey first"

PEERS=""
for i in 0 1 2 3; do PEERS="$PEERS${PEERS:+,}$((BASE + 10 * i))"; done

start_val() {
    local i="$1"
    "$GNOLAND" start --chain-id "$CHAIN" --val-count 4 --val-index "$i" \
        --snapshot-interval 5 --block-ms 250 \
        --rpc-port $((BASE + 10 * i + 1)) --p2p-port $((BASE + 10 * i)) --peers "$PEERS" \
        --data-dir "$TMP/node$i" >>"$TMP/node$i.log" 2>&1 &
    PIDS[i]=$!
}

stop_node() {
    local i="$1"
    if [[ -n "${PIDS[i]}" ]]; then
        kill -TERM "${PIDS[i]}" 2>/dev/null || true
        wait "${PIDS[i]}" 2>/dev/null || true
        PIDS[i]=""
    fi
}

rpc() { curl -sf --max-time 4 "http://127.0.0.1:$((BASE + 10 * $1 + 1))$2" 2>/dev/null; }

height() {
    rpc "$1" /status | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0
}

wait_height() {
    local idx="$1" want="$2" what="$3"
    for _ in $(seq 1 240); do
        [[ "$(height "$idx")" -ge "$want" ]] && return 0
        if [[ -n "${PIDS[$idx]}" ]] && ! kill -0 "${PIDS[$idx]}" 2>/dev/null; then
            fail "${NAMES[$idx]} exited while waiting for $what"
        fi
        sleep 0.25
    done
    fail "${NAMES[$idx]} did not reach height $want ($what), at $(height "$idx")"
}

block_hashes_at() {
    local idx="$1" h="$2"
    rpc "$idx" "/block?height=$h" | python3 -c '
import base64, json, sys
d = json.load(sys.stdin)["result"]
def norm(s):
    if not s: return ""
    if all(c in "0123456789abcdefABCDEF" for c in s) and len(s) % 2 == 0:
        return s.lower()
    return base64.b64decode(s).hex()
print(norm(d.get("block_id", {}).get("hash", "")), norm(d.get("block", {}).get("header", {}).get("app_hash", "")))
'
}

query_raw() {
    local idx="$1" qpath="$2" qdata="${3:-}"
    local ep ed
    ep="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$qpath")"
    ed="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$qdata")"
    rpc "$idx" "/abci_query_raw?path=$ep&data=$ed"
}

query_counter() {
    query_raw "$1" "vm/qeval" "gno.land/r/charlie/snapjoin.Get()" | python3 -c '
import re, sys
m = re.search(r"-?\d+", sys.stdin.read())
print(int(m.group(0)) if m else -1)
' 2>/dev/null || echo -1
}

query_bob_ugnot() {
    query_raw "$1" "bank/balances/$BOB" "" | python3 -c '
import re, sys
m = re.search(r"(\d+)ugnot", sys.stdin.read())
print(int(m.group(1)) if m else -1)
' 2>/dev/null || echo -1
}

send_and_confirm() {
    local what="$1"; shift
    local out th
    out="$("$GNOKEY" maketx "$@" 2>&1)" || fail "$what: $out"
    th="$(echo "$out" | sed -n 's/.*hash=\([0-9a-fA-F]\{64\}\).*/\1/p' | head -n 1)"
    [[ -n "$th" ]] || th="$(echo "$out" | grep -oE '[0-9a-fA-F]{64}' | head -n 1 || true)"
    [[ -n "$th" ]] || fail "$what: no tx hash in $out"
    for _ in $(seq 1 120); do
        local resp code
        resp="$(rpc 0 "/tx?hash=$th" || true)"
        if [[ -n "$resp" ]] && echo "$resp" | grep -q '"code"'; then
            code="$(echo "$resp" | python3 -c '
import json, sys
d = json.load(sys.stdin)
r = d.get("tx_result", d.get("result", {}).get("tx_result", d))
print(int(r.get("code", -1)))
' 2>/dev/null || echo -1)"
            [[ "$code" -eq 0 ]] || fail "$what committed code=$code"
            return 0
        fi
        sleep 0.2
    done
    fail "$what ($th) did not confirm"
}

echo "[1/6] boot 4 validators (--snapshot-interval 5) & execute txs past height 15"
for i in 0 1 2 3; do start_val "$i"; done
wait_height 0 2 "initial blocks"

BOB="$("$GNOKEY" addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[[ -n "$BOB" ]] || fail "no bob address"
BOB_START="$(query_bob_ugnot 0)"

cat >"$TMP/snapjoin.gno" <<'GNO'
package snapjoin

var count int

func Incr(n int) int {
	count = count + n
	return count
}

func Get() int { return count }
func Render(path string) string { return "snapjoin" }
GNO

RPC0="127.0.0.1:$((BASE + 1))"
send_and_confirm "deploy snapjoin" addpkg --remote "$RPC0" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/snapjoin "$TMP/snapjoin.gno"
send_and_confirm "incr 1" call --remote "$RPC0" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/snapjoin Incr 3
send_and_confirm "send bob" send --remote "$RPC0" --broadcast aion-dev-alice "$CHAIN" "$BOB" 50ugnot
wait_height 0 16 "snapshots up to height 15"

echo "[2/6] verify gnoland snapshot list & verify (honest accepted, tampered rejected)"
LIST_OUT="$("$GNOLAND" snapshot list --data-dir "$TMP/node0")"
[[ -n "$LIST_OUT" ]] || fail "gnoland snapshot list returned empty"
echo "$LIST_OUT" | sed 's/^/  /'
SNAP_LINE="$(echo "$LIST_OUT" | tail -n 1)"
SNAP_H="$(echo "$SNAP_LINE" | sed -n 's/.*height=\([0-9]*\).*/\1/p')"
SNAP_SHA="$(echo "$SNAP_LINE" | sed -n 's/.*sha256=\([0-9a-f]\{64\}\).*/\1/p')"
[[ -n "$SNAP_H" && "$SNAP_H" -ge 10 && -n "$SNAP_SHA" ]] || fail "bad snapshot list line: $SNAP_LINE"

VER_OUT="$("$GNOLAND" snapshot verify "$TMP/node0/snapshots/$SNAP_H.snap")"
echo "$VER_OUT" | grep -q "snapshot_ok height=$SNAP_H " || fail "unexpected verify output: $VER_OUT"
echo "  $VER_OUT"

python3 - "$TMP/node0/snapshots/$SNAP_H.snap" "$TMP/tampered.snap" <<'PY'
import sys
b = bytearray(open(sys.argv[1], "rb").read())
b[-10] ^= 0xff
open(sys.argv[2], "wb").write(b)
PY
if "$GNOLAND" snapshot verify "$TMP/tampered.snap" >/dev/null 2>&1; then
    fail "gnoland snapshot verify accepted tampered snapshot!"
fi
echo "  [OK] tampered snapshot rejected"

echo "[3/6] verify --snapshot-sync refuses validator mode, missing sha256, or wrong sha256 (D12 fail-closed)"
if "$GNOLAND" start --chain-id "$CHAIN" --val-count 4 --val-index 0 --snapshot-sync \
    --trust-snapshot-sha256 "$SNAP_SHA" \
    --rpc-port $((BASE + 41)) --p2p-port $((BASE + 40)) --peers "$PEERS" \
    --data-dir "$TMP/bad0" --block-ms 250 >"$TMP/bad0.log" 2>&1; then
    fail "--snapshot-sync without --full-node unexpectedly succeeded"
fi
grep -q "only allowed with --full-node" "$TMP/bad0.log" || fail "missing --full-node guard error in bad0.log"

if "$GNOLAND" start --chain-id "$CHAIN" --val-count 4 --full-node --snapshot-sync \
    --rpc-port $((BASE + 41)) --p2p-port $((BASE + 40)) --peers "$PEERS" \
    --data-dir "$TMP/bad1" --block-ms 250 >"$TMP/bad1.log" 2>&1; then
    fail "--snapshot-sync without --trust-snapshot-sha256 unexpectedly succeeded"
fi
grep -q "requires --trust-snapshot-sha256" "$TMP/bad1.log" || fail "missing clear D12 error in bad1.log"

WRONG_SHA="0000000000000000000000000000000000000000000000000000000000000000"
if "$GNOLAND" start --chain-id "$CHAIN" --val-count 4 --full-node --snapshot-sync \
    --trust-snapshot-sha256 "$WRONG_SHA" \
    --rpc-port $((BASE + 41)) --p2p-port $((BASE + 40)) --peers "$PEERS" \
    --data-dir "$TMP/bad2" --block-ms 250 >"$TMP/bad2.log" 2>&1; then
    fail "--snapshot-sync with wrong sha256 unexpectedly succeeded"
fi
grep -q "no peer offered snapshot matching" "$TMP/bad2.log" || fail "missing mismatch error in bad2.log"

mkdir -p "$TMP/bad_base"
printf '10\n' > "$TMP/bad_base/blockstore.db.base"
if "$GNOLAND" start --chain-id "$CHAIN" --val-count 4 --full-node --snapshot-sync \
    --trust-snapshot-sha256 "$SNAP_SHA" \
    --rpc-port $((BASE + 41)) --p2p-port $((BASE + 40)) --peers "$PEERS" \
    --data-dir "$TMP/bad_base" --block-ms 250 >"$TMP/bad_base.log" 2>&1; then
    fail "--snapshot-sync with stale .base metadata unexpectedly succeeded"
fi
grep -q "requires an empty data-dir" "$TMP/bad_base.log" || fail "missing stale .base refusal in bad_base.log"
echo "  [OK] fail-closed D12 checks passed"

echo "[4/6] join fresh full node via --snapshot-sync at height $SNAP_H (zero genesis replay)"
"$GNOLAND" start --chain-id "$CHAIN" --val-count 4 --full-node --snapshot-sync \
    --trust-snapshot-sha256 "$SNAP_SHA" --snapshot-interval 0 \
    --rpc-port $((BASE + 41)) --p2p-port $((BASE + 40)) --peers "$PEERS" \
    --data-dir "$TMP/node4" --block-ms 250 >>"$TMP/node4.log" 2>&1 &
PIDS[4]=$!

TIP_NOW="$(height 0)"
wait_height 4 "$TIP_NOW" "full_snap catchup past $SNAP_H"
grep -q "\[snapshot-sync\] joined at height $SNAP_H sha256=$SNAP_SHA (base_height=$SNAP_H, zero genesis replay)" "$TMP/node4.log" ||
    fail "missing snapshot-sync join log line"
BASE_FILE_VAL="$(tr -d ' \t\r\n' <"$TMP/node4/blockstore.db.base")"
[[ "$BASE_FILE_VAL" == "$SNAP_H" ]] || fail "blockstore.db.base='$BASE_FILE_VAL', expected '$SNAP_H'"

echo "[5/6] commit live tx post-join & verify hashes, balances, and realm state match val0"
send_and_confirm "post-join incr" call --remote "$RPC0" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/snapjoin Incr 4
POST_H="$(height 0)"
wait_height 4 "$POST_H" "full_snap post-join tx"
H0_REF="$(block_hashes_at 0 "$POST_H")"
H4_GOT="$(block_hashes_at 4 "$POST_H")"
[[ "$H0_REF" == "$H4_GOT" ]] || fail "hash mismatch at $POST_H: val0='$H0_REF' full_snap='$H4_GOT'"
C4="$(query_counter 4)"
B4="$(query_bob_ugnot 4)"
[[ "$C4" -eq 7 ]] || fail "full_snap counter=$C4 expected 7"
[[ "$B4" -eq $((BOB_START + 50)) ]] || fail "full_snap bob=$B4 expected $((BOB_START + 50))"
echo "  [OK] joined & converged at height=$POST_H counter=$C4 bob=$B4"

echo "[6/6] SIGTERM restart full_snap from its own base_height=$SNAP_H home & verify continuity"
stop_node 4
send_and_confirm "while-full-down incr" call --remote "$RPC0" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/snapjoin Incr 2
DOWN_H="$(height 0)"
wait_height 0 $((DOWN_H + 2)) "val0 advance while full_snap stopped"

: >"$TMP/node4.log"
"$GNOLAND" start --chain-id "$CHAIN" --val-count 4 --full-node --snapshot-interval 0 \
    --rpc-port $((BASE + 41)) --p2p-port $((BASE + 40)) --peers "$PEERS" \
    --data-dir "$TMP/node4" --block-ms 250 >>"$TMP/node4.log" 2>&1 &
PIDS[4]=$!

FINAL_H="$(height 0)"
wait_height 4 "$FINAL_H" "full_snap post-restart catchup"
grep -q "\[snapshot\] loaded snapshot at height $SNAP_H" "$TMP/node4.log" || fail "full_snap did not reload $SNAP_H.snap on restart"
H0_FIN="$(block_hashes_at 0 "$FINAL_H")"
H4_FIN="$(block_hashes_at 4 "$FINAL_H")"
[[ "$H0_FIN" == "$H4_FIN" ]] || fail "post-restart hash mismatch at $FINAL_H: val0='$H0_FIN' full_snap='$H4_FIN'"
C4_FIN="$(query_counter 4)"
[[ "$C4_FIN" -eq 9 ]] || fail "post-restart full_snap counter=$C4_FIN expected 9"
echo "  [OK] restarted from base_height=$SNAP_H & converged at height=$FINAL_H counter=$C4_FIN"

echo "PEER_SNAPSHOT_JOIN_PASS"
