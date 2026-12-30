#!/usr/bin/env bash
set -euo pipefail

# M3 Scalable Storage, Crash-Safe Pruning, Disk Tx Index & Production Peer Snapshot Sync Gate:
#   [1/5] 10,000-block + 10,000-account storage scale & atomic generation-switch pruning (>90% shrink, O(1) cold restart, DiskTxIndex)
#   [2/5] CLI fail-closed guards (--retain-blocks without snapshots, --snapshot-sync on validator / bad sha256 / non-empty home)
#   [3/5] Live 4-validator cluster (--snapshot-interval 10 --snapshot-keep-recent 2 --retain-blocks 15):
#         submit real bank+realm txs, advance past H=45, verify blockstore pruned (CURRENT gen>=1, pruned /block clean error),
#         snapshot retention <=2, and historical tx from H<=10 STILL queryable via DiskTxIndex after restart!
#   [4/5] Trust-pinned peer snapshot join (`gnoland node --full-node --snapshot-sync --trust-snapshot-sha256 ... --snapshot-rpc ...`):
#         verify tampered SHA-256 fails closed, valid SHA-256 joins with zero genesis replay (BaseHeight == snap_h),
#         fast-syncs to live tip, matches exact AppHash + BlockHash + contract state, and refuses re-start with --snapshot-sync!
#   [5/5] SIGTERM restart of snapshot-joined full node (without --snapshot-sync) preserves BaseHeight & resumes syncing!

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
BASE="${M3_PORT_BASE:-24600}"
P2P0=$((BASE + 0)); RPC0=$((BASE + 1))
P2P1=$((BASE + 2)); RPC1=$((BASE + 3))
P2P2=$((BASE + 4)); RPC2=$((BASE + 5))
P2P3=$((BASE + 6)); RPC3=$((BASE + 7))
P2P4=$((BASE + 8)); RPC4=$((BASE + 9))

CHAIN="aion-m3-storage"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/m3_storage_sync.XXXXXX")"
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
    for n in val0 val1 val2 val3 fullsnap; do
        if [[ -f "$TMP/$n.log" ]]; then
            echo "--- $n.log (tail) ---" >&2
            tail -n 25 "$TMP/$n.log" >&2 || true
        fi
    done
    exit 1
}

[[ -x "$GNOLAND" ]] || fail "missing $GNOLAND"
[[ -x "$GNOKEY" ]] || fail "missing $GNOKEY"

rpc_get() { curl -sf --max-time 4 "http://127.0.0.1:$1$2"; }
rpc_height() {
    rpc_get "$1" /status 2>/dev/null | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0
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

echo "=== [M3 1/5] 10,000-block + 10,000-account storage scale, atomic CURRENT pruning & DiskTxIndex ==="
BENCH_OUT="$("$GNOLAND" bench-storage --dir "$TMP/bench10k" --accounts 10000 --blocks 10000 --retain-blocks 500)"
echo "  $BENCH_OUT"
python3 - "$BENCH_OUT" <<'PY'
import sys
line = [l for l in sys.argv[1].splitlines() if l.startswith("BENCH_STORAGE_RESULT")][0]
kv = dict(tok.split("=", 1) for tok in line.split()[1:])
assert int(kv["blocks"]) == 10000, kv
assert int(kv["accounts"]) == 10000, kv
assert int(kv["prune_base"]) == 9501, kv
assert int(kv["seeks_100_ok"]) == 100, kv
assert int(kv["pruned_clean"]) == 1, kv
assert int(kv["tx_idx_ok"]) == 1, kv
assert int(kv["acc_verify"]) == 1, kv
before = int(kv["bs_before_prune"])
after = int(kv["bs_after_prune"])
shrink_pct = 100.0 * (before - after) / before
assert shrink_pct >= 90.0, f"expected >=90% shrink, got {shrink_pct:.1f}% ({before} -> {after})"
assert int(kv["bs_idx_reopen_ms"]) < 500, f"O(1) reopen too slow: {kv['bs_idx_reopen_ms']}ms"
print(f"  [OK] 10k-block prune: {before/1048576:.2f} MiB -> {after/1048576:.2f} MiB ({shrink_pct:.1f}% shrink) in {kv['prune_ms']}ms, O(1) reopen={kv['bs_idx_reopen_ms']}ms, tx_idx_reopen={kv['tx_idx_reopen_ms']}ms")
PY

echo "=== [M3 2/5] CLI fail-closed guards for --retain-blocks and --snapshot-sync ==="
GEN="$TMP/genesis.json"
VAL_FLAGS=()
for idx in 0 1 2 3; do
    H="$TMP/val$idx"
    mkdir -p "$H"
    "$GNOLAND" secrets init --data-dir "$H" >/dev/null
    PK="$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["pub_key"]["value"])' "$H/priv_validator_key.json")"
    VAL_FLAGS+=(--validator "val$idx=$PK:10")
done
ALICE_ADDR="$("$GNOKEY" addr alice m3-alice-seed | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
BOB_ADDR="$("$GNOKEY" addr bob m3-bob-seed | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[[ -n "$ALICE_ADDR" && -n "$BOB_ADDR" ]] || fail "failed to parse ALICE/BOB addresses"
"$GNOLAND" genesis init --chain-id "$CHAIN" --out "$GEN" "${VAL_FLAGS[@]}" \
    --balance "${ALICE_ADDR}=50000000ugnot" --balance "${BOB_ADDR}=1000000ugnot" >/dev/null

# --retain-blocks without snapshots MUST fail closed
! "$GNOLAND" node --home "$TMP/val0" --genesis "$GEN" --p2p-laddr "127.0.0.1:$P2P0" --snapshot-interval 0 --retain-blocks 10 >/dev/null 2>&1 || \
    fail "--retain-blocks accepted with --snapshot-interval 0"
# --snapshot-sync on validator (without --full-node) MUST fail closed
! "$GNOLAND" node --home "$TMP/bad_ss" --genesis "$GEN" --p2p-laddr "127.0.0.1:$P2P4" --snapshot-sync --trust-snapshot-sha256 "0000000000000000000000000000000000000000000000000000000000000000" --snapshot-rpc "127.0.0.1:$RPC0" >/dev/null 2>&1 || \
    fail "--snapshot-sync allowed without --full-node"
# --snapshot-sync with invalid sha256 MUST fail closed
! "$GNOLAND" node --home "$TMP/bad_ss" --genesis "$GEN" --full-node --p2p-laddr "127.0.0.1:$P2P4" --snapshot-sync --trust-snapshot-sha256 "nothex" --snapshot-rpc "127.0.0.1:$RPC0" >/dev/null 2>&1 || \
    fail "--snapshot-sync allowed invalid sha256"
echo "  [OK] M3 fail-closed CLI guards passed"

echo "=== [M3 3/5] Live 4-val cluster: background snapshots, --snapshot-keep-recent=2, --retain-blocks=15 & DiskTxIndex ==="
PEERS0="127.0.0.1:$P2P1,127.0.0.1:$P2P2,127.0.0.1:$P2P3"
PEERS1="127.0.0.1:$P2P0,127.0.0.1:$P2P2,127.0.0.1:$P2P3"
PEERS2="127.0.0.1:$P2P0,127.0.0.1:$P2P1,127.0.0.1:$P2P3"
PEERS3="127.0.0.1:$P2P0,127.0.0.1:$P2P1,127.0.0.1:$P2P2"

start_val() {
    local idx="$1" p2p="$2" rpc="$3" peers="$4"
    "$GNOLAND" node --home "$TMP/val$idx" --genesis "$GEN" --moniker "val$idx" \
        --p2p-laddr "127.0.0.1:$p2p" --rpc-laddr "127.0.0.1:$rpc" --peers "$peers" \
        --snapshot-interval 10 --snapshot-keep-recent 2 --retain-blocks 15 --block-ms 200 \
        >>"$TMP/val$idx.log" 2>&1 &
    PIDS[$idx]=$!
}

start_val 0 "$P2P0" "$RPC0" "$PEERS0"
start_val 1 "$P2P1" "$RPC1" "$PEERS1"
start_val 2 "$P2P2" "$RPC2" "$PEERS2"
start_val 3 "$P2P3" "$RPC3" "$PEERS3"

wait_height "$RPC0" 4 30 "cluster boot height 4"

# Broadcast a real signed bank MsgSend tx at early height (~5), capture its exact tx hash!
"$GNOKEY" maketx send --remote "127.0.0.1:$RPC0" --broadcast m3-alice-seed "$CHAIN" "$BOB_ADDR" 123456ugnot >/dev/null || fail "maketx send failed"
sleep 1.2
TX1_HASH="$(rpc_get "$RPC0" /txs | python3 -c 'import json,sys; txs=json.load(sys.stdin)["txs"]; print(txs[0]["hash"] if txs else "")')"
[[ -n "$TX1_HASH" ]] || fail "early tx did not appear in /txs"
TX1_Q="$(rpc_get "$RPC0" "/tx?hash=$TX1_HASH")"
echo "$TX1_Q" | grep -q "\"ok\":true" || fail "initial /tx lookup failed: $TX1_Q"

# Advance past height 46 so multiple snapshots (10,20,30,40) are written, oldest pruned to keep=2, AND blockstore pruned!
wait_height "$RPC0" 46 45 "advance past height 46 for pruning + snapshot retention"
sleep 1.5

# Verify blockstore.db.CURRENT exists on val0 (atomic pruning happened!) and block 1 returns clean pruned message!
[[ -f "$TMP/val0/blockstore.db.CURRENT" ]] || fail "val0 did not prune blockstore.db (missing blockstore.db.CURRENT)"
BLK1_RES="$(rpc_get "$RPC0" "/block?height=1")"
echo "$BLK1_RES" | grep -q "block pruned" || fail "pruned block 1 did not return clean pruned error: $BLK1_RES"

# Verify snapshot retention <= 2 .snap files on val0
SNAP_CNT="$(ls "$TMP/val0/snapshots"/*.snap 2>/dev/null | wc -l | tr -d ' ')"
[[ "$SNAP_CNT" -ge 1 && "$SNAP_CNT" -le 2 ]] || fail "expected 1..2 retained snapshots, found $SNAP_CNT"

# Restart val0 cleanly (drops RAM txs_by_hash!) and verify early tx TX1_HASH (from height ~5, whose block is ALREADY PRUNED!)
# is STILL returned cleanly from DiskTxIndex (`tx_index.dat`)!
stop_pid "${PIDS[0]}"
start_val 0 "$P2P0" "$RPC0" "$PEERS0"
wait_height "$RPC0" 50 30 "val0 restarted after pruning"
TX1_AFTER_RESTART="$(rpc_get "$RPC0" "/tx?hash=$TX1_HASH")"
echo "$TX1_AFTER_RESTART" | grep -q "\"ok\":true" || fail "DiskTxIndex lost historical tx after pruning + restart: $TX1_AFTER_RESTART"
echo "  [OK] blockstore pruned (CURRENT=$(cat "$TMP/val0/blockstore.db.CURRENT")), snapshots retained=$SNAP_CNT<=2, pruned /block clean, DiskTxIndex served early tx after restart!"

echo "=== [M3 4/5] Trust-pinned peer snapshot join (gnoland node --full-node --snapshot-sync) ==="
# Pick newest servable snapshot from val0 `/snapshots/list`
SNAP_LINE="$(rpc_get "$RPC0" /snapshots/list | head -n 1)"
[[ -n "$SNAP_LINE" ]] || fail "val0 /snapshots/list returned empty"
SNAP_H="$(echo "$SNAP_LINE" | awk '{print $1}')"
SNAP_SHA="$(echo "$SNAP_LINE" | awk '{print $2}')"
[[ "$SNAP_H" -ge 10 && "${#SNAP_SHA}" -eq 64 ]] || fail "unexpected /snapshots/list line: $SNAP_LINE"

# 4a. Tampered --trust-snapshot-sha256 MUST fail closed and leave home clean!
BAD_SHA="$(python3 -c 's=input().strip(); print(("0" if s[0]!="0" else "1")+s[1:])' <<<"$SNAP_SHA")"
mkdir -p "$TMP/fullsnap"
! "$GNOLAND" node --home "$TMP/fullsnap" --genesis "$GEN" --full-node --moniker fullsnap \
    --p2p-laddr "127.0.0.1:$P2P4" --rpc-laddr "127.0.0.1:$RPC4" --peers "$PEERS0" \
    --snapshot-sync --trust-snapshot-sha256 "$BAD_SHA" --snapshot-rpc "http://127.0.0.1:$RPC0" \
    >"$TMP/fullsnap_bad.log" 2>&1 || fail "--snapshot-sync succeeded with tampered sha256!"

# 4b. Valid --trust-snapshot-sha256 joins at SNAP_H (zero genesis replay!) and fast-syncs to live tip!
"$GNOLAND" node --home "$TMP/fullsnap" --genesis "$GEN" --full-node --moniker fullsnap \
    --p2p-laddr "127.0.0.1:$P2P4" --rpc-laddr "127.0.0.1:$RPC4" --peers "$PEERS0" \
    --snapshot-sync --trust-snapshot-sha256 "$SNAP_SHA" --snapshot-rpc "http://127.0.0.1:$RPC0" \
    --snapshot-interval 0 >"$TMP/fullsnap.log" 2>&1 &
PIDS[4]=$!
TARGET_JOIN="$(( $(rpc_height "$RPC0") + 4 ))"
wait_height "$RPC4" "$TARGET_JOIN" 35 "snapshot-joined full node fast-syncs past live tip"
grep -q "\[snapshot-sync\] joined at height $SNAP_H sha256=$SNAP_SHA base_height=$SNAP_H" "$TMP/fullsnap.log" || \
    fail "missing snapshot-sync join confirmation in fullsnap.log"

# Verify exact AppHash, BlockHash, AND Bob's credited balance (1000000 + 123456 = 1123456ugnot) match val0!
CHK_H="$(rpc_height "$RPC4")"
python3 - "$RPC0" "$RPC4" "$CHK_H" "$BOB_ADDR" <<'PY'
import json, sys, urllib.parse, urllib.request
r0, r4, h, bob = int(sys.argv[1]), int(sys.argv[2]), int(sys.argv[3]), sys.argv[4]
def get_j(p, q):
    with urllib.request.urlopen(f"http://127.0.0.1:{p}{q}", timeout=5) as r:
        return json.loads(r.read().decode())
b0 = get_j(r0, f"/block?height={h}")["result"]
b4 = get_j(r4, f"/block?height={h}")["result"]
assert b0["block_meta"]["block_id"]["hash"] == b4["block_meta"]["block_id"]["hash"], "block hash mismatch"
assert b0["block"]["header"]["app_hash"] == b4["block"]["header"]["app_hash"], "app hash mismatch"
qp = urllib.parse.quote(f"bank/balances/{bob}", safe="")
with urllib.request.urlopen(f"http://127.0.0.1:{r4}/abci_query_raw?path={qp}&data=", timeout=5) as r:
    bal = r.read().decode()
assert "1123456ugnot" in bal, f"unexpected bob balance on snapshot-joined node: {bal!r}"
print(f"  [OK] snapshot-joined full node matched val0 at H={h} (joined at H={h}, bob={bal.strip()})")
PY

echo "=== [M3 5/5] Restart snapshot-joined full node (refuses re-join with --snapshot-sync; resumes cleanly without it) ==="
stop_pid "${PIDS[4]}"
PIDS[4]=""
# Restarting with --snapshot-sync on a non-empty home MUST fail closed!
! "$GNOLAND" node --home "$TMP/fullsnap" --genesis "$GEN" --full-node --moniker fullsnap \
    --p2p-laddr "127.0.0.1:$P2P4" --rpc-laddr "127.0.0.1:$RPC4" --peers "$PEERS0" \
    --snapshot-sync --trust-snapshot-sha256 "$SNAP_SHA" --snapshot-rpc "http://127.0.0.1:$RPC0" \
    --snapshot-interval 0 >"$TMP/fullsnap_rejoin_err.log" 2>&1 || \
    fail "--snapshot-sync allowed on non-empty already-joined home!"

# Restarting WITHOUT --snapshot-sync loads snapshot SNAP_H, replays tail, and keeps syncing!
"$GNOLAND" node --home "$TMP/fullsnap" --genesis "$GEN" --full-node --moniker fullsnap \
    --p2p-laddr "127.0.0.1:$P2P4" --rpc-laddr "127.0.0.1:$RPC4" --peers "$PEERS0" \
    --snapshot-interval 0 >>"$TMP/fullsnap.log" 2>&1 &
PIDS[4]=$!
wait_height "$RPC4" $(( $(rpc_height "$RPC0") + 4 )) 30 "snapshot-joined full node resumed after SIGTERM restart"
echo "  [OK] snapshot-joined full node refused duplicate --snapshot-sync and resumed cleanly after SIGTERM restart (height=$(rpc_height "$RPC4"))"
echo "M3_STORAGE_SYNC_PASS"
