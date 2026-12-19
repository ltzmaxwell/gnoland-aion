#!/usr/bin/env bash
set -euo pipefail

# Local-safe multi-validator + full-node soak harness (graceful SIGTERM only).
# Drives sustained mixed tx/RPC load with rolling snapshot restarts, dynamic
# full-disk stop+recovery, zero-divergence checks, and bounded RSS assertions.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
DURATION="${SOAK_DURATION_SEC:-180}"
BASE="${SOAK_PORT_BASE:-46800}"
SNAP_INT="${SOAK_SNAPSHOT_INTERVAL:-20}"
BLOCK_MS="${SOAK_BLOCK_MS:-250}"
RSS_MAX_MB="${SOAK_RSS_MAX_MB:-256}"
RSS_GROWTH_MB="${SOAK_RSS_GROWTH_MB:-64}"
TELEM_LOG="${SOAK_TELEMETRY_LOG:-/tmp/aionland-soak-telemetry.log}"

CHAIN="aion-soak"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/aion_soak.XXXXXX")"
PIDS=("" "" "" "" "")
NAMES=("val0" "val1" "val2" "val3" "full0")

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
        echo "--- ${NAMES[i]}.log ---" >&2
        tail -n 15 "$TMP/node$i.log" 2>/dev/null | cut -c1-300 >&2 || true
    done
    exit 1
}

[[ -x "$GNOLAND" && -x "$GNOKEY" ]] || fail "build bin/gnoland and bin/gnokey first (scripts/verify_aionland.sh)"

PEERS=""
for i in 0 1 2 3 4; do PEERS="$PEERS${PEERS:+,}$((BASE + 10 * i))"; done

start_node() {
    local i="$1" fsize="${2:-unlimited}" extra=()
    if [[ "$i" -eq 4 ]]; then
        extra=(--full-node --snapshot-interval 0)
    else
        extra=(--val-index "$i" --snapshot-interval "$SNAP_INT")
    fi
    if [[ "$fsize" == "unlimited" ]]; then
        "$GNOLAND" start --chain-id "$CHAIN" --val-count 4 "${extra[@]}" \
            --rpc-port $((BASE + 10 * i + 1)) --p2p-port $((BASE + 10 * i)) --peers "$PEERS" \
            --data-dir "$TMP/node$i" --block-ms "$BLOCK_MS" >>"$TMP/node$i.log" 2>&1 &
    else
        (
            trap '' XFSZ
            ulimit -f "$fsize"
            exec "$GNOLAND" start --chain-id "$CHAIN" --val-count 4 "${extra[@]}" \
                --rpc-port $((BASE + 10 * i + 1)) --p2p-port $((BASE + 10 * i)) --peers "$PEERS" \
                --data-dir "$TMP/node$i" --block-ms "$BLOCK_MS"
        ) >>"$TMP/node$i.log" 2>&1 &
    fi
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

rss_kb() {
    local pid="${PIDS[$1]}"
    if [[ -z "$pid" ]]; then echo 0; return; fi
    ps -o rss= -p "$pid" 2>/dev/null | tr -d ' \t\n' || echo 0
}

wait_height() {
    local idx="$1" want="$2" what="$3"
    for _ in $(seq 1 320); do
        [[ "$(height "$idx")" -ge "$want" ]] && return 0
        if [[ -n "${PIDS[$idx]}" ]] && ! kill -0 "${PIDS[$idx]}" 2>/dev/null; then
            fail "${NAMES[$idx]} exited while waiting for $what"
        fi
        sleep 0.25
    done
    fail "${NAMES[$idx]} did not reach height $want ($what), at $(height "$idx")"
}

# Extracts sorted unique precommit signer addresses (hex) at height $1 from val0's blocks.wal.
wal_signers() {
    python3 - "$TMP/node0/blocks.wal" "$1" <<'PY'
import sys
h = int(sys.argv[2])
seen = set()
with open(sys.argv[1], "r", errors="replace") as fh:
    for idx, line in enumerate(fh, 1):
        if idx == h:
            parts = line.rstrip("\n").split("@@", 1)
            if len(parts) == 2:
                for v in parts[1].split(";"):
                    f = v.split("|")
                    if len(f) == 10:
                        seen.add(f[4])
            break
for addr in sorted(seen):
    print(addr)
PY
}

# Normalizes hex or base64 hash to lowercase hex for cross-path equality checks.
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
bh = norm(d.get("block_id", {}).get("hash", ""))
ah = norm(d.get("block", {}).get("header", {}).get("app_hash", ""))
print(bh, ah)
'
}

check_convergence() {
    local label="$1"
    local min_h=999999999
    for i in 0 1 2 3 4; do
        [[ -n "${PIDS[i]}" ]] || continue
        local hi
        hi="$(height "$i")"
        [[ "$hi" -ge 1 ]] || fail "$label: ${NAMES[i]} height is 0"
        if [[ "$hi" -lt "$min_h" ]]; then min_h="$hi"; fi
    done
    local ref=""
    for i in 0 1 2 3 4; do
        [[ -n "${PIDS[i]}" ]] || continue
        local got
        got="$(block_hashes_at "$i" "$min_h")" || fail "$label: /block?height=$min_h failed on ${NAMES[i]}"
        if [[ -z "$ref" ]]; then
            ref="$got"
        elif [[ "$got" != "$ref" ]]; then
            fail "$label: divergence at height $min_h (${NAMES[i]}='$got' vs ref='$ref')"
        fi
    done
    echo "  [converged:$label] height=$min_h hashes=$ref"
}

query_raw() {
    local idx="$1" qpath="$2" qdata="${3:-}"
    local ep ed
    ep="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$qpath")"
    ed="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$qdata")"
    rpc "$idx" "/abci_query_raw?path=$ep&data=$ed"
}

query_bob_ugnot() {
    query_raw "$1" "bank/balances/$BOB" "" | python3 -c '
import re, sys
m = re.search(r"(\d+)ugnot", sys.stdin.read())
print(int(m.group(1)) if m else -1)
' 2>/dev/null || echo -1
}

query_counter() {
    query_raw "$1" "vm/qeval" "gno.land/r/charlie/soakcounter.Get()" | python3 -c '
import re, sys
m = re.search(r"-?\d+", sys.stdin.read())
print(int(m.group(0)) if m else -1)
' 2>/dev/null || echo -1
}

# Broadcasts tx via gnokey and verifies committed inclusion via /tx?hash=... (code == 0).
send_and_confirm() {
    local what="$1"; shift
    local out th
    out="$("$GNOKEY" maketx "$@" 2>&1)" || fail "$what: $out"
    th="$(echo "$out" | sed -n 's/.*hash=\([0-9a-fA-F]\{64\}\).*/\1/p' | head -n 1)"
    if [[ -z "$th" ]]; then
        th="$(echo "$out" | grep -oE '[0-9a-fA-F]{64}' | head -n 1 || true)"
    fi
    [[ -n "$th" ]] || fail "$what: could not parse tx hash from: $out"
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
            [[ "$code" -eq 0 ]] || fail "$what ($th) committed with non-zero code=$code: $resp"
            return 0
        fi
        sleep 0.2
    done
    fail "$what ($th) did not confirm in time"
}

echo "========================================================================="
echo " Aion.land Soak & Fault Test (duration=${DURATION}s, snap_int=${SNAP_INT}, block_ms=${BLOCK_MS})"
echo "========================================================================="
: >"$TELEM_LOG"
echo "elapsed_s,height_val0,txs_confirmed,val0_rss_kb,val1_rss_kb,val2_rss_kb,val3_rss_kb,full0_rss_kb" >>"$TELEM_LOG"

for i in 0 1 2 3 4; do start_node "$i"; done
wait_height 0 2 "initial blocks"
wait_height 4 2 "full0 initial sync"

BOB="$("$GNOKEY" addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[[ -n "$BOB" ]] || fail "no bob address"
BOB_START="$(query_bob_ugnot 0)"
[[ "$BOB_START" -ge 0 ]] || fail "failed to read initial bob balance"

cat >"$TMP/soakcounter.gno" <<'GNO'
package soakcounter

var count int

func Incr(n int) int {
	count = count + n
	return count
}

func Get() int { return count }
func Render(path string) string { return "soak" }
GNO

cat >"$TMP/soakrun.gno" <<'GNO'
package main

import "gno.land/r/charlie/soakcounter"

func main() {
	_ = soakcounter.Get()
}
GNO

TX_CONFIRMED=0
BOB_SENT=0
COUNTER_EXPECTED=0

send_and_confirm "deploy soakcounter" addpkg --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/soakcounter "$TMP/soakcounter.gno"
TX_CONFIRMED=$((TX_CONFIRMED + 1))

START_S="$(date +%s)"
WARMUP_S=$(( DURATION / 6 ))
if [[ "$WARMUP_S" -gt 20 ]]; then WARMUP_S=20; fi
if [[ "$WARMUP_S" -lt 8 ]]; then WARMUP_S=8; fi

T_VAL1=$(( DURATION * 25 / 100 ))
T_DISK=$(( DURATION * 50 / 100 ))
T_VAL2=$(( DURATION * 75 / 100 ))

DONE_WARMUP=0
DONE_VAL1=0
DONE_DISK=0
DONE_VAL2=0

WARMUP_RSS=(0 0 0 0 0)
PEAK_RSS=(0 0 0 0 0)
LAST_LIVENESS_S="$START_S"
LAST_LIVENESS_H="$(height 0)"
LAST_SAMPLE_S="$START_S"
ITER=0

sample_telemetry() {
    local el="$1" h0
    h0="$(height 0)"
    local r=(0 0 0 0 0)
    for i in 0 1 2 3 4; do
        r[i]="$(rss_kb "$i")"
        if [[ "${r[i]}" -gt "${PEAK_RSS[i]}" ]]; then PEAK_RSS[i]="${r[i]}"; fi
        local mb=$(( r[i] / 1024 ))
        if [[ "$mb" -gt "$RSS_MAX_MB" ]]; then
            fail "${NAMES[i]} RSS ${mb}MB exceeded SOAK_RSS_MAX_MB=${RSS_MAX_MB}MB at t=${el}s"
        fi
    done
    if [[ "$DONE_WARMUP" -eq 0 && "$el" -ge "$WARMUP_S" ]]; then
        DONE_WARMUP=1
        for i in 0 1 2 3 4; do WARMUP_RSS[i]="${r[i]}"; done
        echo "  [warmup t=${el}s h=${h0}] rss_kb: val0=${r[0]} val1=${r[1]} val2=${r[2]} val3=${r[3]} full0=${r[4]}"
    fi
    echo "${el},${h0},${TX_CONFIRMED},${r[0]},${r[1]},${r[2]},${r[3]},${r[4]}" >>"$TELEM_LOG"
}

run_snapshot_restart() {
    local idx="$1" label="$2"
    echo "[$label] rolling SIGTERM restart of ${NAMES[$idx]} (t=${ELAPSED}s, h=$(height 0))"
    wait_height "$idx" "$SNAP_INT" "${NAMES[$idx]} first snapshot before restart"
    stop_node "$idx"
    local tip=$(( $(wc -c <"$TMP/node$idx/blockstore.db.idx") / 24 ))
    # Drive txs while validator is down so cluster advances >= 3 blocks under load.
    send_and_confirm "$label down send" send --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-alice "$CHAIN" "$BOB" "7ugnot"
    BOB_SENT=$((BOB_SENT + 7))
    TX_CONFIRMED=$((TX_CONFIRMED + 1))
    send_and_confirm "$label down call" call --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/soakcounter Incr 1
    COUNTER_EXPECTED=$((COUNTER_EXPECTED + 1))
    TX_CONFIRMED=$((TX_CONFIRMED + 1))
    wait_height 0 $((tip + 3)) "3 blocks without ${NAMES[$idx]}"
    local down_h
    down_h="$(height 0)"
    : >"$TMP/node$idx.log"
    start_node "$idx"
    wait_height "$idx" "$down_h" "${NAMES[$idx]} catch-up after restart"
    local loaded reexec
    loaded="$(sed -n 's/.*loaded snapshot at height \([0-9]*\).*/\1/p' "$TMP/node$idx.log" | head -n 1)"
    reexec="$(sed -n 's/.*re-executed \([0-9]*\) blocks.*/\1/p' "$TMP/node$idx.log" | head -n 1)"
    [[ -n "$loaded" && "$loaded" -ge "$SNAP_INT" ]] || fail "$label: ${NAMES[$idx]} did not load snapshot >= $SNAP_INT (got '$loaded')"
    [[ -n "$reexec" && "$reexec" -eq $((tip - loaded)) && "$reexec" -lt "$SNAP_INT" ]] ||
        fail "$label: ${NAMES[$idx]} re-executed '$reexec', expected $((tip - loaded)) (< $SNAP_INT)"
    local resumed_h
    resumed_h="$(height "$idx")"
    wait_height "$idx" $((resumed_h + 6)) "${NAMES[$idx]} post-restart commits"
    wait_height 0 $((resumed_h + 6)) "val0 post-restart commits"
    local vaddr="" signed_cnt=0 sh
    for sh in $(seq $((resumed_h + 1)) $((resumed_h + 6))); do
        local cand
        cand="$(comm -13 <(wal_signers $((tip + 2))) <(wal_signers "$sh") | head -n 1)"
        if [[ -n "$cand" ]]; then
            if [[ -z "$vaddr" ]]; then vaddr="$cand"; fi
            if [[ "$cand" == "$vaddr" ]]; then signed_cnt=$((signed_cnt + 1)); fi
        fi
    done
    [[ -n "$vaddr" && "$signed_cnt" -ge 2 ]] || fail "$label: ${NAMES[$idx]} signed only $signed_cnt commits in heights $((resumed_h + 1))..$((resumed_h + 6))"
    echo "  [OK:$label] loaded=${loaded}.snap reexec=${reexec} signer=${vaddr} signed=${signed_cnt}/6 tip=$(height "$idx")"
    check_convergence "$label"
}

run_full_disk_fault() {
    echo "[fault:disk] dynamic ulimit -f full-disk injection on val3 (t=${ELAPSED}s, h=$(height 0))"
    stop_node 3
    local wal_sz bs_sz max_sz lim_blocks tip_before
    wal_sz="$(wc -c <"$TMP/node3/blocks.wal" | tr -d ' ')"
    bs_sz="$(wc -c <"$TMP/node3/blockstore.db" | tr -d ' ')"
    tip_before=$(( $(wc -c <"$TMP/node3/blockstore.db.idx") / 24 ))
    max_sz="$wal_sz"
    if [[ "$bs_sz" -gt "$max_sz" ]]; then max_sz="$bs_sz"; fi
    # Compute ulimit -f block unit portably (GNU bash uses 1024B; BSD/POSIX uses 512B).
    local u_blk=512
    if help ulimit 2>/dev/null | grep -q "1024-byte"; then u_blk=1024; fi
    lim_blocks=$(( (max_sz + 4096 + u_blk - 1) / u_blk ))
    : >"$TMP/node3.log"
    start_node 3 "$lim_blocks"
    for _ in $(seq 1 240); do
        kill -0 "${PIDS[3]}" 2>/dev/null || break
        sleep 0.25
    done
    if kill -0 "${PIDS[3]}" 2>/dev/null; then
        fail "fault:disk: val3 kept running under ulimit -f $lim_blocks (height $(height 3))"
    fi
    local st=0
    wait "${PIDS[3]}" || st=$?
    PIDS[3]=""
    [[ "$st" -eq 1 ]] || fail "fault:disk: expected exit status 1 on full disk, got $st"
    grep -qE "CRITICAL STOP: (block [0-9]+ was not saved|priv_validator_state was not saved)" "$TMP/node3.log" ||
        fail "fault:disk: missing CRITICAL STOP log on full disk"
    local stop_msg
    stop_msg="$(grep -oE 'CRITICAL STOP: .*' "$TMP/node3.log" | head -n 1)"
    # Let val0..val2 advance >= 3 blocks strictly AFTER val3 has exited.
    local dead_h
    dead_h="$(height 0)"
    send_and_confirm "disk down send" send --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-alice "$CHAIN" "$BOB" "11ugnot"
    BOB_SENT=$((BOB_SENT + 11))
    TX_CONFIRMED=$((TX_CONFIRMED + 1))
    wait_height 0 $((dead_h + 3)) "cluster liveness during val3 full-disk"
    local down_h
    down_h="$(height 0)"
    # Restore unlimited disk and verify clean recovery + catchup + signing.
    : >"$TMP/node3.log"
    start_node 3 "unlimited"
    wait_height 3 "$down_h" "val3 recovery after full-disk"
    local rec_h
    rec_h="$(height 3)"
    wait_height 3 $((rec_h + 6)) "val3 post-recovery commits"
    wait_height 0 $((rec_h + 6)) "val0 post-recovery commits"
    local v3addr="" v3_signed=0 sh3
    for sh3 in $(seq $((rec_h + 1)) $((rec_h + 6))); do
        local cand3
        cand3="$(comm -13 <(wal_signers $((dead_h + 2))) <(wal_signers "$sh3") | head -n 1)"
        if [[ -n "$cand3" ]]; then
            if [[ -z "$v3addr" ]]; then v3addr="$cand3"; fi
            if [[ "$cand3" == "$v3addr" ]]; then v3_signed=$((v3_signed + 1)); fi
        fi
    done
    [[ -n "$v3addr" && "$v3_signed" -ge 2 ]] || fail "fault:disk: val3 signed only $v3_signed commits in heights $((rec_h + 1))..$((rec_h + 6))"
    echo "  [OK:disk] $stop_msg -> recovered & signed ${v3_signed}/6 commits (signer=$v3addr)"
    check_convergence "post-disk"
}

while true; do
    NOW_S="$(date +%s)"
    ELAPSED=$(( NOW_S - START_S ))
    if [[ "$ELAPSED" -ge "$DURATION" && "$DONE_VAL1" -eq 1 && "$DONE_DISK" -eq 1 && "$DONE_VAL2" -eq 1 ]]; then
        break
    fi

    # Check all running nodes are alive.
    for i in 0 1 2 3 4; do
        if [[ -n "${PIDS[i]}" ]] && ! kill -0 "${PIDS[i]}" 2>/dev/null; then
            fail "${NAMES[i]} died unexpectedly at t=${ELAPSED}s"
        fi
    done

    # Liveness assertion: height must advance every <= 20s.
    if [[ $(( NOW_S - LAST_LIVENESS_S )) -ge 20 ]]; then
        CUR_H="$(height 0)"
        [[ "$CUR_H" -gt "$LAST_LIVENESS_H" ]] || fail "liveness stall: height stuck at $CUR_H for >= 20s"
        LAST_LIVENESS_H="$CUR_H"
        LAST_LIVENESS_S="$NOW_S"
    fi

    # Periodic RSS telemetry every 5s.
    if [[ $(( NOW_S - LAST_SAMPLE_S )) -ge 5 ]]; then
        sample_telemetry "$ELAPSED"
        LAST_SAMPLE_S="$NOW_S"
    fi

    # Proportional fault schedule (25%, 50%, 75%).
    if [[ "$DONE_VAL1" -eq 0 && "$ELAPSED" -ge "$T_VAL1" ]]; then
        run_snapshot_restart 1 "fault:val1"
        DONE_VAL1=1
        continue
    fi
    if [[ "$DONE_DISK" -eq 0 && "$ELAPSED" -ge "$T_DISK" ]]; then
        run_full_disk_fault
        DONE_DISK=1
        continue
    fi
    if [[ "$DONE_VAL2" -eq 0 && "$ELAPSED" -ge "$T_VAL2" ]]; then
        run_snapshot_restart 2 "fault:val2"
        DONE_VAL2=1
        continue
    fi

    # Mixed tx & concurrent RPC read workload.
    ITER=$((ITER + 1))
    if (( ITER % 2 == 1 )); then
        send_and_confirm "send #$ITER" send --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-alice "$CHAIN" "$BOB" "5ugnot"
        BOB_SENT=$((BOB_SENT + 5))
        TX_CONFIRMED=$((TX_CONFIRMED + 1))
    else
        send_and_confirm "call Incr #$ITER" call --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/soakcounter Incr 1
        COUNTER_EXPECTED=$((COUNTER_EXPECTED + 1))
        TX_CONFIRMED=$((TX_CONFIRMED + 1))
    fi
    if (( ITER % 6 == 0 )); then
        send_and_confirm "run #$ITER" run --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-charlie "$CHAIN" "$TMP/soakrun.gno"
        TX_CONFIRMED=$((TX_CONFIRMED + 1))
    fi

    # Concurrent read RPC probes across validators + full node.
    rpc 0 /metrics >/dev/null || fail "val0 /metrics failed"
    rpc 4 /status >/dev/null || fail "full0 /status failed"
    query_raw 4 "bank/balances/$BOB" "" >/dev/null || fail "full0 abci_query_raw failed"
done

# Final sync & telemetry sample.
FINAL_H="$(height 0)"
for i in 1 2 3 4; do wait_height "$i" "$FINAL_H" "final sync ${NAMES[i]}"; done
FINAL_ELAPSED=$(( $(date +%s) - START_S ))
sample_telemetry "$FINAL_ELAPSED"

[[ "$TX_CONFIRMED" -ge 10 ]] || fail "too few confirmed txs: $TX_CONFIRMED (expected >= 10)"
check_convergence "final"

# Verify exact final counter & bob balance across ALL 5 nodes!
WANT_BOB=$(( BOB_START + BOB_SENT ))
for i in 0 1 2 3 4; do
    got_b="$(query_bob_ugnot "$i")"
    got_c="$(query_counter "$i")"
    [[ "$got_b" -eq "$WANT_BOB" ]] || fail "${NAMES[i]} bob balance=$got_b, expected $WANT_BOB"
    [[ "$got_c" -eq "$COUNTER_EXPECTED" ]] || fail "${NAMES[i]} counter=$got_c, expected $COUNTER_EXPECTED"
done

# Verify monotonic /metrics counters on val0!
M_OUT="$(rpc 0 /metrics)"
M_BLKS="$(echo "$M_OUT" | awk '/^aionland_blocks_committed_total / {print $2}')"
M_TXS="$(echo "$M_OUT" | awk '/^aionland_txs_delivered_total / {print $2}')"
[[ "${M_BLKS:-0}" -ge "$FINAL_H" ]] || fail "val0 metrics blocks_committed_total=${M_BLKS:-0} < height=$FINAL_H"
[[ "${M_TXS:-0}" -ge "$TX_CONFIRMED" ]] || fail "val0 metrics txs_delivered_total=${M_TXS:-0} < confirmed=$TX_CONFIRMED"

# Verify bounded snapshot retention on disk!
SNAP_COUNT="$(ls "$TMP/node0/snapshots/"*.snap 2>/dev/null | wc -l | tr -d ' ')"
[[ "$SNAP_COUNT" -ge 1 && "$SNAP_COUNT" -le 5 ]] || fail "val0 snapshot count $SNAP_COUNT out of retention bounds [1..5]"

# Verify bounded RSS growth specifically on never-restarted nodes (val0 and full0)!
[[ "$DONE_WARMUP" -eq 1 ]] || fail "warmup RSS telemetry never recorded"
for idx in 0 4; do
    w_kb="${WARMUP_RSS[$idx]}"
    p_kb="${PEAK_RSS[$idx]}"
    f_kb="$(rss_kb "$idx")"
    [[ "$w_kb" -gt 0 && "$f_kb" -gt 0 ]] || fail "${NAMES[$idx]} missing RSS telemetry (warmup=${w_kb}KB final=${f_kb}KB)"
    growth_limit_kb=$(( w_kb + RSS_GROWTH_MB * 1024 ))
    if [[ "$p_kb" -gt "$growth_limit_kb" ]]; then
        fail "${NAMES[$idx]} peak RSS $((p_kb/1024))MB exceeded warmup $((w_kb/1024))MB + ${RSS_GROWTH_MB}MB"
    fi
    if [[ "$f_kb" -gt "$growth_limit_kb" ]]; then
        fail "${NAMES[$idx]} final RSS $((f_kb/1024))MB exceeded warmup $((w_kb/1024))MB + ${RSS_GROWTH_MB}MB"
    fi
done

echo "  Summary: duration=${FINAL_ELAPSED}s height=${FINAL_H} txs=${TX_CONFIRMED} counter=${COUNTER_EXPECTED} bob=${WANT_BOB}ugnot snaps=${SNAP_COUNT}"
echo "  Peak RSS (MB): val0=$((PEAK_RSS[0]/1024)) val1=$((PEAK_RSS[1]/1024)) val2=$((PEAK_RSS[2]/1024)) val3=$((PEAK_RSS[3]/1024)) full0=$((PEAK_RSS[4]/1024))"
echo "  Telemetry log: $TELEM_LOG"
echo "SOAK_PASS"
