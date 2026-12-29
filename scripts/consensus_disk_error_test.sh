#!/usr/bin/env bash
set -euo pipefail

# =============================================================================
# A validator that cannot save a committed block must stop, not carry on.
#   val0 (power 10) decides blocks on its own; val1 and val2 (power 1) follow it.
#   1. val1's block file becomes unwritable -> val1 must print the reason and exit
#      with status 1.
#   2. The file comes back with a half-written last line (what a full disk leaves)
#      -> val1 must resume, and a later start must replay every block it saved.
#   3. The same for `gnoland start`, whose disk fills up in the middle of a write.
# =============================================================================

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
AION_GNOLAND="${AION_GNOLAND:-$ROOT_DIR/bin/gnoland}"
# Uses eight ports from here: p2p and rpc for each validator, then for `gnoland start`.
DISK_PORT_BASE="${DISK_PORT_BASE:-38990}"

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cons_disk.XXXXXX")"
PIDS=("" "" "")
cleanup() {
    for p in "${PIDS[@]}"; do
        if [[ -n "$p" ]]; then kill "$p" 2>/dev/null || true; wait "$p" 2>/dev/null || true; fi
    done
    rm -rf "$TMP_DIR"
}
trap cleanup EXIT

fail() {
    echo "ERROR: $1" >&2
    for i in 0 1 2; do echo "--- val$i.log ---" >&2; tail -n 15 "$TMP_DIR/val$i.log" | cut -c1-300 >&2 || true; done
    exit 1
}

for i in 0 1 2; do
    "$AION_GNOLAND" secrets init "disk-val$i" --data-dir "$TMP_DIR/val$i/secrets" >/dev/null
done
python3 - "$TMP_DIR" <<'PY'
import datetime, json, sys
d = sys.argv[1]
vals = []
for i, power in enumerate((10, 1, 1)):
    key = json.load(open(f"{d}/val{i}/secrets/priv_validator_key.json"))
    vals.append({"address": key["address"], "pub_key": key["pub_key"], "power": str(power), "name": f"val{i}"})
json.dump({
    "genesis_time": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ"),
    "chain_id": "disk-error",
    "consensus_params": {
        "Block": {"MaxTxBytes": "1000000", "MaxDataBytes": "2000000", "MaxBlockBytes": "0", "MaxGas": "3000000000", "TimeIotaMS": "100"},
        "Validator": {"PubKeyTypeURLs": ["/tm.PubKeyEd25519"]},
    },
    "validators": vals,
    "app_hash": None,
    "app_state": {"@type": "/gno.GenesisState", "balances": [], "txs": []},
}, open(f"{d}/genesis.json", "w"), indent=2)
PY

start_val() {
    local i="$1" peers=()
    if [[ "$i" -ne 0 ]]; then peers=(--peers "127.0.0.1:${DISK_PORT_BASE}"); fi
    "$AION_GNOLAND" consensus-val --genesis "$TMP_DIR/genesis.json" \
        --priv-val-key "$TMP_DIR/val$i/secrets/priv_validator_key.json" \
        ${peers[@]+"${peers[@]}"} \
        --p2p-port $((DISK_PORT_BASE + 2 * i)) --rpc-port $((DISK_PORT_BASE + 2 * i + 1)) \
        --data-dir "$TMP_DIR/val$i/data" --moniker "val$i" >>"$TMP_DIR/val$i.log" 2>&1 &
    PIDS[i]=$!
}

# Height of val1, or 0 while it does not answer.
height() {
    curl -sf "http://127.0.0.1:$((DISK_PORT_BASE + 3))/status" 2>/dev/null |
        python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0
}

wait_height() {
    for _ in $(seq 1 240); do
        if [[ "$(height)" -ge "$1" ]]; then return 0; fi
        kill -0 "${PIDS[1]}" 2>/dev/null || return 1
        sleep 0.25
    done
    return 1
}

BLOCKS="$TMP_DIR/val1/data/blockstore.db"

echo "[1/3] val1's blockstore hits a write limit -> val1 must stop"
for i in 0 1 2; do start_val "$i"; done
wait_height 2 || fail "val1 did not reach height 2"
kill "${PIDS[1]}" 2>/dev/null || true
wait "${PIDS[1]}" 2>/dev/null || true
PIDS[1]=""
# Restart val1 with a tiny ulimit -f so the next block write to blockstore.db fails short!
(
    trap '' XFSZ
    ulimit -f 2
    exec "$AION_GNOLAND" consensus-val --genesis "$TMP_DIR/genesis.json" \
        --priv-val-key "$TMP_DIR/val1/secrets/priv_validator_key.json" \
        --peers "127.0.0.1:${DISK_PORT_BASE}" \
        --p2p-port $((DISK_PORT_BASE + 2)) --rpc-port $((DISK_PORT_BASE + 3)) \
        --data-dir "$TMP_DIR/val1/data" --moniker "val1"
) >>"$TMP_DIR/val1.log" 2>&1 &
PIDS[1]=$!
for _ in $(seq 1 120); do
    kill -0 "${PIDS[1]}" 2>/dev/null || break
    sleep 0.25
done
if kill -0 "${PIDS[1]}" 2>/dev/null; then
    fail "val1 kept running (height $(height)) after it failed to save a block"
fi
STATUS=0
wait "${PIDS[1]}" || STATUS=$?
PIDS[1]=""
[[ "$STATUS" -eq 1 ]] || fail "expected exit status 1, got $STATUS"
grep -q "CRITICAL \[AION_CONS\] STOP: block [0-9]* was not saved" "$TMP_DIR/val1.log" || fail "no clear message about the unsaved block"
echo "  [OK] exit status 1, log says: $(grep -o 'STOP: block [0-9]* was not saved' "$TMP_DIR/val1.log" | head -n 1)"

echo "[2/3] Restart on blockstore.db with an unindexed torn EOF tail -> val1 must truncate tail & resume"
SAVED_H=$(( $(wc -c <"${BLOCKS}.idx") / 24 ))
printf 'TORN_CRASH_TAIL_BYTES' >>"$BLOCKS"
start_val 1
wait_height $((SAVED_H + 2)) || fail "val1 did not resume after height $SAVED_H"
kill "${PIDS[1]}"; wait "${PIDS[1]}" 2>/dev/null || true
PIDS[1]=""
SAVED_NOW=$(( $(wc -c <"${BLOCKS}.idx") / 24 ))
start_val 1
wait_height 1 || fail "val1 did not start again"
grep "READY moniker=val1" "$TMP_DIR/val1.log" | tail -n 1 | grep -q "restored_height=${SAVED_NOW} " ||
    fail "val1 saved $SAVED_NOW blocks but replayed fewer"
echo "  [OK] resumed after height $SAVED_H; the next start replayed all $SAVED_NOW saved blocks"

echo "[3/3] gnoland start: the disk fills up -> it must stop, then resume without losing a block"
for i in 0 1 2; do
    if [[ -n "${PIDS[i]}" ]]; then kill "${PIDS[i]}" 2>/dev/null || true; wait "${PIDS[i]}" 2>/dev/null || true; PIDS[i]=""; fi
done
SOLO="$TMP_DIR/solo"
SOLO_RPC=$((DISK_PORT_BASE + 7))
# $1: largest file the node may write, in ulimit blocks. With SIGXFSZ ignored, writes come up short.
start_solo() {
    (
        trap '' XFSZ
        ulimit -f "$1"
        exec "$AION_GNOLAND" start --chain-id disk-solo --val-index 0 --val-count 1 --minimal-genesis \
            --rpc-port "$SOLO_RPC" --p2p-port $((DISK_PORT_BASE + 6)) --block-ms 200 --data-dir "$SOLO"
    ) > >(cat >>"$TMP_DIR/val0.log") 2>&1 &
    PIDS[0]=$!
}
solo_height() {
    curl -sf "http://127.0.0.1:${SOLO_RPC}/status" 2>/dev/null | grep -oE '"latest_block_height":"?[0-9]+' | grep -oE '[0-9]+$' || echo 0
}

start_solo 40
for _ in $(seq 1 240); do kill -0 "${PIDS[0]}" 2>/dev/null || break; sleep 0.25; done
if kill -0 "${PIDS[0]}" 2>/dev/null; then fail "gnoland start kept running (height $(solo_height)) on a full disk"; fi
STATUS=0
wait "${PIDS[0]}" || STATUS=$?
PIDS[0]=""
[[ "$STATUS" -eq 1 ]] || fail "gnoland start: expected exit status 1, got $STATUS"
FAILED_H="$(sed -n 's/^CRITICAL STOP: block \([0-9]*\) was not saved.*/\1/p' "$TMP_DIR/val0.log" | head -n 1)"
[[ -n "$FAILED_H" && "$FAILED_H" -gt 1 ]] || fail "gnoland start: no clear message about the unsaved block"
for run in 1 2; do
    start_solo unlimited
    want=$((FAILED_H + 2 * run))
    for _ in $(seq 1 240); do
        if [[ "$(solo_height)" -ge "$want" ]]; then break; fi
        kill -0 "${PIDS[0]}" 2>/dev/null || fail "gnoland start: restart $run failed"
        sleep 0.25
    done
    [[ "$(solo_height)" -ge "$want" ]] || fail "gnoland start: restart $run did not reach height $want"
    kill "${PIDS[0]}"; wait "${PIDS[0]}" 2>/dev/null || true; PIDS[0]=""
done
# Line h of the log is block h: all lines complete, one per index entry (24 bytes each).
python3 -c '
import os, sys
raw = open(sys.argv[1] + "/blocks.wal").read()
lines, blocks = raw.splitlines(), os.path.getsize(sys.argv[1] + "/blockstore.db.idx") // 24
print(f"  log lines: {len(lines)}, stored blocks: {blocks}")
sys.exit(not (raw.endswith("\n") and len(lines) == blocks and len(set(lines)) == blocks and all("@@" in l for l in lines)))
' "$SOLO" || fail "gnoland start: log and block store disagree"
echo "  [OK] stopped at block $FAILED_H, then resumed twice"

echo "CONSENSUS_DISK_ERROR_PASS"
