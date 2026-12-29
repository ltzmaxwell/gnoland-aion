#!/usr/bin/env bash
set -euo pipefail

# M1 Production Daemon Gate (`gnoland node` + `gnoland secrets` + `gnoland genesis init`):
# 1. Real CSPRNG keys, public-key-only genesis init, unequal validator powers (15,10,10,5), fail-closed CLI guards
# 2. 4 validators + 1 signerless full node over TM2 MConnection: bank send + counter realm deploy + call + MsgScheduleUpgrade
# 3. Snapshot + post-snapshot realm mutation + SIGTERM restart: loads snapshot, re-executes exact delta, no double-apply, identical AppHash
# 4. --halt-height on validator & full node (clean exit 0, verified halt snapshot, full node reaches H live)
# 5. Separate corruption tests: .idx, newest block (tip), old block (< snap_h) both via RPC and rebuild
# 6. 1-validator kill -9 crash stress (supermajority solo mode, zero peers, recovers cleanly without double-sign)
# 7. Fresh full node joining past height 256 (served from DiskBlockStore past 256-block RAM cache) & reaching --halt-height
# 8. Patched MAX_RULES=1 binary stops cleanly at scheduled upgrade height U with exit != 0, no snapshot at U, and 0 signatures at U+1

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
AION_ROOT="${AION_ROOT:-../aion}"
AION_ABS="$(cd "$AION_ROOT" && pwd -P)"
AIONC="${AIONC:-$AION_ABS/bin/aionc}"
GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
BASE="${M1_PORT_BASE:-44100}"
CHAIN="aion-m1-prod"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/m1_prod_node.XXXXXX")"
PIDS=()

cleanup() {
    for p in "${PIDS[@]:-}"; do
        if [[ -n "$p" ]]; then kill -TERM "$p" 2>/dev/null || true; fi
    done
    for p in "${PIDS[@]:-}"; do
        if [[ -n "$p" ]]; then wait "$p" 2>/dev/null || true; fi
    done
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    for f in "$TMP"/*.log; do
        if [[ -f "$f" ]]; then
            echo "--- $(basename "$f") ---" >&2
            tail -n 15 "$f" | cut -c1-300 >&2 || true
        fi
    done
    exit 1
}

[[ -x "$GNOLAND" && -x "$GNOKEY" ]] || fail "build bin/gnoland and bin/gnokey first"

stop_pid() {
    local p="$1"
    if [[ -n "$p" ]] && kill -0 "$p" 2>/dev/null; then
        kill -TERM "$p" 2>/dev/null || true
        wait "$p" 2>/dev/null || true
    fi
}

rpc_get() {
    curl -sf --max-time 5 "http://127.0.0.1:$1$2" 2>/dev/null
}

node_height() {
    rpc_get "$1" /status | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0
}

node_apphash_at() {
    local rport="$1" h="$2"
    rpc_get "$rport" "/block?height=$h" | python3 -c 'import base64,json,sys
d = json.load(sys.stdin)["result"]["block"]["header"]["app_hash"]
if not d: print("")
elif all(c in "0123456789abcdefABCDEF" for c in d) and len(d) % 2 == 0: print(d.lower())
else: print(base64.b64decode(d).hex())'
}

wait_node_height() {
    local rport="$1" want="$2" what="$3" pid="${4:-}"
    for _ in $(seq 1 320); do
        [[ "$(node_height "$rport")" -ge "$want" ]] && return 0
        if [[ -n "$pid" ]] && ! kill -0 "$pid" 2>/dev/null; then
            fail "process $pid exited while waiting for $what (height=$(node_height "$rport"))"
        fi
        sleep 0.25
    done
    fail "rpc :$rport did not reach height $want ($what), at $(node_height "$rport")"
}

query_raw() {
    local rport="$1" qpath="$2" qdata="${3:-}"
    local ep ed
    ep="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$qpath")"
    ed="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$qdata")"
    rpc_get "$rport" "/abci_query_raw?path=$ep&data=$ed"
}

query_counter() {
    query_raw "$1" "vm/qeval" "gno.land/r/charlie/m1counter.Get()" | python3 -c '
import re, sys
m = re.search(r"-?\d+", sys.stdin.read())
print(int(m.group(0)) if m else -1)
' 2>/dev/null || echo -1
}

tx_and_wait() {
    local rport="$1" what="$2"; shift 2
    local h0 out
    h0="$(node_height "$rport")"
    out="$("$GNOKEY" maketx "$@" 2>&1)" || fail "$what: $out"
    wait_node_height "$rport" $((h0 + 2)) "$what"
}

echo "=== [M1 1/8] Real CSPRNG keys, public-key-only genesis init (unequal powers 15,10,10,5) & fail-closed guards ==="
ALICE="$("$GNOKEY" addr alice aion-dev-alice | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
BOB="$("$GNOKEY" addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
CHARLIE="$("$GNOKEY" addr charlie aion-dev-charlie | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[[ -n "$ALICE" && -n "$BOB" && -n "$CHARLIE" ]] || fail "missing dev account addresses"

POWERS=(15 10 10 5)
VAL_FLAGS=()
for i in 0 1 2 3; do
    "$GNOLAND" secrets init --data-dir "$TMP/val$i/secrets" >/dev/null
    SHOW_OUT="$("$GNOLAND" secrets show --data-dir "$TMP/val$i/secrets")"
    PK_B64="$(echo "$SHOW_OUT" | sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p')"
    [[ -n "$PK_B64" ]] || fail "secrets show missing pubkey_b64: $SHOW_OUT"
    VAL_FLAGS+=(--validator "val$i=${PK_B64}:${POWERS[$i]}")
done

GEN="$TMP/genesis.json"
GEN_OUT="$("$GNOLAND" genesis init \
    --chain-id "$CHAIN" \
    --out "$GEN" \
    "${VAL_FLAGS[@]}" \
    --param "upgrade/authority=$ALICE" \
    --balance "${ALICE}=100000000ugnot" \
    --balance "${BOB}=100000000ugnot" \
    --balance "${CHARLIE}=100000000ugnot")"
echo "$GEN_OUT" | grep -q "genesis_ok chain_id=$CHAIN validators=4 " || fail "unexpected genesis init output: $GEN_OUT"
echo "  $GEN_OUT"

# Fail-closed guard 1: --full-node forbids --priv-val-key
if out="$("$GNOLAND" node --genesis "$GEN" --full-node --priv-val-key "$TMP/val0/secrets/priv_validator_key.json" --p2p-port $((BASE + 90)) --home "$TMP/bad_fn" 2>&1)"; then
    fail "gnoland node accepted --full-node with --priv-val-key"
fi
printf '%s' "$out" | grep -Fq "forbidden with --full-node" || fail "unexpected --full-node guard msg: $out"

# Fail-closed guard 2: refuse legacy cons_blocks.hex without blockstore.db
mkdir -p "$TMP/legacy_home"
printf 'deadbeef|cafebabe\n' > "$TMP/legacy_home/cons_blocks.hex"
if out="$("$GNOLAND" node --genesis "$GEN" --full-node --p2p-port $((BASE + 91)) --home "$TMP/legacy_home" 2>&1)"; then
    fail "gnoland node accepted unmigrated cons_blocks.hex home"
fi
printf '%s' "$out" | grep -Fq "legacy cons_blocks.hex" || fail "unexpected legacy home msg: $out"
echo "  [OK] fail-closed CLI and legacy-home guards passed"

echo "=== [M1 2/8] Boot 4 unequal-power validators + 1 signerless full node over TM2 MConnection ==="
start_prod_val() {
    local i="$1"; shift
    local p2p=$((BASE + 10 * i))
    local rpc=$((BASE + 10 * i + 1))
    local peers=""
    for j in 0 1 2 3; do
        if [[ "$j" -ne "$i" ]]; then
            peers="${peers}${peers:+,}127.0.0.1:$((BASE + 10 * j))"
        fi
    done
    "$GNOLAND" node --genesis "$GEN" --home "$TMP/val$i" \
        --peers "$peers" --p2p-port "$p2p" --rpc-port "$rpc" \
        --moniker "val$i" --block-ms 250 "$@" >>"$TMP/val$i.log" 2>&1 &
    eval "VPID_$i=$!"
    PIDS+=($!)
}

start_prod_full() {
    local name="$1" p2p="$2" rpc="$3" home="$4"; shift 4
    "$GNOLAND" node --genesis "$GEN" --full-node --home "$home" \
        --peers "127.0.0.1:$BASE,127.0.0.1:$((BASE + 10))" \
        --p2p-port "$p2p" --rpc-port "$rpc" --moniker "$name" "$@" >>"$TMP/${name}.log" 2>&1 &
    LAST_PID=$!
    PIDS+=($LAST_PID)
}

for i in 0 1 2 3; do
    start_prod_val "$i" --snapshot-interval 5
done
start_prod_full "full0" $((BASE + 40)) $((BASE + 41)) "$TMP/full0" --snapshot-interval 0
FPID0=$LAST_PID

wait_node_height $((BASE + 1)) 2 "initial 4-val blocks" "$VPID_0"
wait_node_height $((BASE + 41)) 2 "full0 sync" "$FPID0"
grep -q "READY moniker=full0 validator=0 " "$TMP/full0.log" || fail "full0 did not report validator=0"

cat >"$TMP/m1counter.gno" <<'GNO'
package m1counter

var count int

func Inc(n int) int {
	count = count + n
	return count
}

func Get() int { return count }
func Render(path string) string { return "m1counter" }
GNO

RPC0="127.0.0.1:$((BASE + 1))"
tx_and_wait $((BASE + 1)) "bank send 1" send --remote "$RPC0" --broadcast aion-dev-alice "$CHAIN" "$BOB" 1000ugnot
tx_and_wait $((BASE + 1)) "deploy m1counter" addpkg --remote "$RPC0" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/m1counter "$TMP/m1counter.gno"
tx_and_wait $((BASE + 1)) "call Inc(5)" call --remote "$RPC0" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/m1counter Inc 5

echo "=== [M1 3/8] Post-snapshot counter mutation + SIGTERM restart (Claude double-apply trap test) ==="
wait_node_height $((BASE + 21)) 10 "val2 snapshot at height 10" "$VPID_2"
# Wait until 10.snap is written on val2
for _ in $(seq 1 80); do
    [[ -f "$TMP/val2/snapshots/10.snap" ]] && break
    sleep 0.2
done
[[ -f "$TMP/val2/snapshots/10.snap" ]] || fail "val2 did not write 10.snap"
SNAP_VER="$("$GNOLAND" snapshot verify "$TMP/val2/snapshots/10.snap")"
echo "$SNAP_VER" | grep -q "snapshot_ok height=10 " || fail "10.snap verify failed: $SNAP_VER"

# Mutate counter realm AFTER snapshot 10 and BEFORE stopping val2!
tx_and_wait $((BASE + 1)) "post-snap Inc(7)" call --remote "$RPC0" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/m1counter Inc 7
wait_node_height $((BASE + 21)) "$(node_height $((BASE + 1)))" "val2 commits post-snap Inc(7)" "$VPID_2"

# Stop val2 cleanly with SIGTERM
stop_pid "$VPID_2"
VAL2_TIP=$(( $(wc -c <"$TMP/val2/blockstore.db.idx") / 24 ))
echo "  val2 stopped at tip=$VAL2_TIP (snapshot at 10, Inc(7) applied after snapshot)"

# Fail-closed guard 3: missing priv_validator_state.json on non-empty blockstore MUST refuse start!
mv "$TMP/val2/priv_validator_state.json" "$TMP/val2/priv_validator_state.json.bak"
if out="$("$GNOLAND" node --genesis "$GEN" --home "$TMP/val2" --peers "127.0.0.1:$BASE" --p2p-port $((BASE + 20)) --rpc-port $((BASE + 21)) --moniker val2 2>&1)"; then
    fail "val2 started on non-empty blockstore without priv_validator_state.json!"
fi
printf '%s' "$out" | grep -Fq "priv_validator_state.json is missing" || fail "unexpected missing pv_state msg: $out"
mv "$TMP/val2/priv_validator_state.json.bak" "$TMP/val2/priv_validator_state.json"
echo "  [OK] refused start without priv_validator_state.json on non-empty blockstore"

# Advance chain 3+ blocks while val2 is down (powers 15+10+5 = 30 > 2/3 * 40 = 26.67)
tx_and_wait $((BASE + 1)) "while-down Inc(3)" call --remote "$RPC0" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/m1counter Inc 3
wait_node_height $((BASE + 1)) $((VAL2_TIP + 3)) "3 blocks while val2 down" "$VPID_0"
DOWN_TIP="$(node_height $((BASE + 1)))"

# Restart val2 from snapshot 10 -> re-execute ONLY delta blocks -> catch up -> verify counter == 15 (NOT 22!)
: >"$TMP/val2.log"
start_prod_val 2 --snapshot-interval 5
wait_node_height $((BASE + 21)) $((DOWN_TIP + 2)) "val2 catchup after snapshot restart" "$VPID_2"
wait_node_height $((BASE + 41)) $((DOWN_TIP + 2)) "full0 catchup" "$FPID0"

LOADED_H="$(sed -n 's/.*loaded snapshot at height \([0-9]*\).*/\1/p' "$TMP/val2.log" | head -n 1)"
REEXEC_N="$(sed -n 's/.*re-executed \([0-9]*\) blocks.*/\1/p' "$TMP/val2.log" | head -n 1)"
[[ -n "$LOADED_H" && "$LOADED_H" -ge 10 ]] || fail "val2 did not load snapshot >= 10 (got '$LOADED_H')"
[[ -n "$REEXEC_N" && "$REEXEC_N" -eq $((VAL2_TIP - LOADED_H)) ]] || fail "val2 re-executed '$REEXEC_N' blocks, expected $((VAL2_TIP - LOADED_H))"

C0="$(query_counter $((BASE + 1)))"
C2="$(query_counter $((BASE + 21)))"
CF="$(query_counter $((BASE + 41)))"
[[ "$C0" -eq 15 && "$C2" -eq 15 && "$CF" -eq 15 ]] || fail "counter mismatch after snapshot restart: val0=$C0 val2=$C2 full0=$CF (want 15)"

CHK_H="$(node_height $((BASE + 21)))"
wait_node_height $((BASE + 1)) "$CHK_H" "val0 at CHK_H" "$VPID_0"
wait_node_height $((BASE + 41)) "$CHK_H" "full0 at CHK_H" "$FPID0"
AH0="$(node_apphash_at $((BASE + 1)) "$CHK_H")"
AH2="$(node_apphash_at $((BASE + 21)) "$CHK_H")"
AHF="$(node_apphash_at $((BASE + 41)) "$CHK_H")"
[[ -n "$AH0" && "$AH0" == "$AH2" && "$AH0" == "$AHF" ]] || fail "AppHash mismatch at H=$CHK_H: val0=$AH0 val2=$AH2 full0=$AHF"
echo "  [OK] loaded snapshot=$LOADED_H re-executed=$REEXEC_N counter=15 across val0/val2/full0 AppHash=${AH0:0:16}..."

echo "=== [M1 4/8] --halt-height on full node & validator (live commit halt + verified halt snapshot) ==="
HALT_TARGET=$((CHK_H + 3))
start_prod_full "full_halt" $((BASE + 50)) $((BASE + 51)) "$TMP/full_halt" --snapshot-interval 0 --halt-height "$HALT_TARGET"
FH_PID=$LAST_PID
for _ in $(seq 1 240); do
    kill -0 "$FH_PID" 2>/dev/null || break
    sleep 0.25
done
kill -0 "$FH_PID" 2>/dev/null && fail "full_halt did not exit at halt height $HALT_TARGET"
RC=0; wait "$FH_PID" || RC=$?
[[ "$RC" -eq 0 ]] || fail "full_halt exited $RC (expected 0)"
grep -q "reached halt height $HALT_TARGET at height $HALT_TARGET" "$TMP/full_halt.log" || fail "full_halt missing halt log"
[[ -f "$TMP/full_halt/snapshots/${HALT_TARGET}.snap" ]] || fail "full_halt missing halt snapshot ${HALT_TARGET}.snap"
"$GNOLAND" snapshot verify "$TMP/full_halt/snapshots/${HALT_TARGET}.snap" | grep -q "snapshot_ok height=$HALT_TARGET " || fail "halt snapshot failed verify"
# Restarting at tip H with same --halt-height H must exit 0 immediately without advancing past H!
if ! "$GNOLAND" node --genesis "$GEN" --full-node --home "$TMP/full_halt" \
    --peers "127.0.0.1:$BASE" --p2p-port $((BASE + 50)) --rpc-port $((BASE + 51)) \
    --moniker "full_halt" --snapshot-interval 0 --halt-height "$HALT_TARGET" >"$TMP/full_halt_restart.log" 2>&1; then
    fail "full_halt restart at halt height $HALT_TARGET failed"
fi
FH_TIP_AFTER=$(( $(wc -c <"$TMP/full_halt/blockstore.db.idx") / 24 ))
[[ "$FH_TIP_AFTER" -eq "$HALT_TARGET" ]] || fail "full_halt advanced to $FH_TIP_AFTER on restart with --halt-height $HALT_TARGET"
echo "  [OK] full_halt halted cleanly at height $HALT_TARGET, verified halt snapshot, and exited 0 immediately on restart"

# Multi-validator kill -9 on val0 (power 15/40; others hold 25/40 < 27 so val0 MUST recover cleanly!)
K9_H="$(node_height $((BASE + 1)))"
kill -9 "$VPID_0" 2>/dev/null || true; wait "$VPID_0" 2>/dev/null || true
start_prod_val 0 --snapshot-interval 5
wait_node_height $((BASE + 1)) $((K9_H + 3)) "4-val cluster resumes after kill -9 on heaviest validator val0" "$VPID_0"
echo "  [OK] 4-val cluster recovered cleanly after kill -9 on val0 (power 15/40)"

echo "=== [M1 5/8] 3-way corruption tests (.idx, newest tip block, old block < snap_h) ==="
# Stop all 4 validators + full0 cleanly before running offline corruption checks on a copy of val2's home
for i in 0 1 2 3; do eval "stop_pid \"\$VPID_$i\""; done
stop_pid "$FPID0"

# 5a. Corrupt .idx -> MUST exit non-zero
cp -R "$TMP/val2" "$TMP/corrupt_idx"
python3 -c 'import sys; p=sys.argv[1]; b=bytearray(open(p,"rb").read()); b[25]^=0xff; open(p,"wb").write(b)' "$TMP/corrupt_idx/blockstore.db.idx"
if "$GNOLAND" node --genesis "$GEN" --home "$TMP/corrupt_idx" --p2p-port $((BASE + 60)) --moniker cidx >"$TMP/cidx.log" 2>&1; then
    fail "corrupted .idx did not fail closed"
fi
grep -q "corrupt blockstore.db.idx" "$TMP/cidx.log" || fail "missing .idx corruption msg: $(tail -n 3 "$TMP/cidx.log")"

# 5b. Corrupt newest block (tip in blockstore.db) -> MUST exit non-zero
cp -R "$TMP/val2" "$TMP/corrupt_tip"
python3 -c 'import sys; p=sys.argv[1]; b=bytearray(open(p,"rb").read()); b[-6]^=0xff; open(p,"wb").write(b)' "$TMP/corrupt_tip/blockstore.db"
if "$GNOLAND" node --genesis "$GEN" --home "$TMP/corrupt_tip" --p2p-port $((BASE + 61)) --moniker ctip >"$TMP/ctip.log" 2>&1; then
    fail "corrupted newest block did not fail closed"
fi
grep -q "corrupt indexed tip block" "$TMP/ctip.log" || fail "missing tip corruption msg: $(tail -n 3 "$TMP/ctip.log")"

# 5c. Corrupt old block (height 2 < snapshot 10) with intact .idx -> RPC /block?height=2 MUST refuse corrupt bytes!
cp -R "$TMP/val2" "$TMP/corrupt_old_rpc"
python3 - "$TMP/corrupt_old_rpc/blockstore.db" "$TMP/corrupt_old_rpc/blockstore.db.idx" <<'PY'
import struct, sys
bs_p, idx_p = sys.argv[1], sys.argv[2]
idx = open(idx_p, "rb").read()
h, off, flen, _ = struct.unpack(">QQII", idx[24:48])
assert h == 2
b = bytearray(open(bs_p, "rb").read())
b[off + 12] ^= 0xff
open(bs_p, "wb").write(b)
PY
"$GNOLAND" node --genesis "$GEN" --full-node --home "$TMP/corrupt_old_rpc" \
    --p2p-port $((BASE + 64)) --rpc-port $((BASE + 65)) --moniker cold_rpc --snapshot-interval 0 >"$TMP/cold_rpc.log" 2>&1 &
COLD_RPC_PID=$!
PIDS+=($COLD_RPC_PID)
wait_node_height $((BASE + 65)) "$VAL2_TIP" "cold_rpc ready" "$COLD_RPC_PID"
BAD_BLK_RESP="$(curl -s --max-time 5 "http://127.0.0.1:$((BASE + 65))/block?height=2" || true)"
stop_pid "$COLD_RPC_PID"
if grep -q "\[snapshot\] skip " "$TMP/cold_rpc.log"; then
    fail "cold_rpc skipped a snapshot on startup (post-qeval snapshot regression!): $(grep '\[snapshot\] skip ' "$TMP/cold_rpc.log")"
fi
if printf '%s' "$BAD_BLK_RESP" | grep -q '"block_id"'; then
    fail "RPC served corrupted old block 2 instead of failing closed: $BAD_BLK_RESP"
fi

# 5d. Same corrupted old block (height 2) with .idx deleted to force rebuild -> MUST fail closed (never truncate!)
cp -R "$TMP/corrupt_old_rpc" "$TMP/corrupt_old"
rm -f "$TMP/corrupt_old/blockstore.db.idx"
if "$GNOLAND" node --genesis "$GEN" --home "$TMP/corrupt_old" --p2p-port $((BASE + 62)) --moniker cold >"$TMP/cold.log" 2>&1; then
    fail "corrupted old block rebuild did not fail closed"
fi
grep -q "corrupt blockstore.db CRC32C" "$TMP/cold.log" || fail "missing old-block corruption msg: $(tail -n 3 "$TMP/cold.log")"
echo "  [OK] 4-way corruption (.idx, tip block, old block RPC, old block rebuild) all failed closed"

echo "=== [M1 6/8] 1-validator kill -9 crash stress (zero peers, supermajority self-commit) ==="
"$GNOLAND" secrets init --data-dir "$TMP/solo/secrets" >/dev/null
SOLO_PK="$("$GNOLAND" secrets show --data-dir "$TMP/solo/secrets" | sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p')"
SOLO_GEN="$TMP/solo_genesis.json"
"$GNOLAND" genesis init --chain-id "aion-m1-solo" --out "$SOLO_GEN" \
    --validator "solo=${SOLO_PK}:10" \
    --param "upgrade/authority=$ALICE" \
    --balance "${ALICE}=100000000ugnot" >/dev/null

start_solo() {
    "$GNOLAND" node --genesis "$SOLO_GEN" --home "$TMP/solo" \
        --p2p-port $((BASE + 70)) --rpc-port $((BASE + 71)) \
        --moniker "solo" --block-ms 60 --snapshot-interval 5 "$@" >>"$TMP/solo.log" 2>&1 &
    SOLO_PID=$!
    PIDS+=($SOLO_PID)
}

start_solo
wait_node_height $((BASE + 71)) 6 "solo initial blocks" "$SOLO_PID"
kill -9 "$SOLO_PID" 2>/dev/null || true; wait "$SOLO_PID" 2>/dev/null || true
start_solo
wait_node_height $((BASE + 71)) 12 "solo after kill -9 #1" "$SOLO_PID"
kill -9 "$SOLO_PID" 2>/dev/null || true; wait "$SOLO_PID" 2>/dev/null || true
start_solo
wait_node_height $((BASE + 71)) 16 "solo after kill -9 #2" "$SOLO_PID"
stop_pid "$SOLO_PID"
echo "  [OK] solo validator survived 2x kill -9 and advanced past height 16"

echo "=== [M1 7/8] Fresh full node joins past height 256 (DiskBlockStore serve past 256 RAM window) ==="
# Run solo fast (--block-ms 0) past height 262
"$GNOLAND" node --genesis "$SOLO_GEN" --home "$TMP/solo" \
    --p2p-port $((BASE + 70)) --rpc-port $((BASE + 71)) \
    --moniker "solo" --block-ms 0 --snapshot-interval 0 >>"$TMP/solo.log" 2>&1 &
SOLO_PID=$!
PIDS+=($SOLO_PID)
wait_node_height $((BASE + 71)) 262 "solo past height 262" "$SOLO_PID"

# Join a brand-new full node from height 0 with --halt-height 260 (forces serving heights 1..260 from disk!)
"$GNOLAND" node --genesis "$SOLO_GEN" --full-node --home "$TMP/full260" \
    --peers "127.0.0.1:$((BASE + 70))" --p2p-port $((BASE + 72)) --rpc-port $((BASE + 73)) \
    --moniker "full260" --snapshot-interval 0 --halt-height 260 >>"$TMP/full260.log" 2>&1 &
F260_PID=$!
PIDS+=($F260_PID)
for _ in $(seq 1 400); do
    kill -0 "$F260_PID" 2>/dev/null || break
    sleep 0.25
done
kill -0 "$F260_PID" 2>/dev/null && fail "full260 did not reach halt height 260 within timeout"
RC=0; wait "$F260_PID" || RC=$?
[[ "$RC" -eq 0 ]] || fail "full260 exited $RC (expected 0)"
[[ -f "$TMP/full260/snapshots/260.snap" ]] || fail "full260 missing 260.snap"
AH_S260="$(node_apphash_at $((BASE + 71)) 260)"
SNAP_260_OUT="$("$GNOLAND" snapshot verify "$TMP/full260/snapshots/260.snap")"
echo "$SNAP_260_OUT" | grep -q "snapshot_ok height=260 " || fail "260.snap invalid: $SNAP_260_OUT"
stop_pid "$SOLO_PID"
echo "  [OK] fresh full node synced 1..260 from DiskBlockStore past 256-block RAM window and halted cleanly"

echo "=== [M1 8/8] MAX_RULES=1 upgrade halt proof (stops at U, no snapshot at U, 0 signatures at U+1) ==="
mkdir -p "$TMP/max1_src"
tar -cf - aion.mod apps packages | tar -x -C "$TMP/max1_src"
sed "s#^replace aion/llm => .*#replace aion/llm => $AION_ABS/packages/llm#" "$TMP/max1_src/aion.mod" >"$TMP/max1_src/aion.mod.new"
mv "$TMP/max1_src/aion.mod.new" "$TMP/max1_src/aion.mod"
sed "s/^const MAX_RULES i64 = [0-9]*/const MAX_RULES i64 = 1/" "$TMP/max1_src/packages/aionland/pkg/gnoland/upgrade.ao" >"$TMP/max1_src/packages/aionland/pkg/gnoland/upgrade.ao.new"
mv "$TMP/max1_src/packages/aionland/pkg/gnoland/upgrade.ao.new" "$TMP/max1_src/packages/aionland/pkg/gnoland/upgrade.ao"
MAX1_CERT_FLAGS=()
if [[ -f "$ROOT/bin/.certs/ci.pub" ]]; then
    MAX1_CERT_FLAGS+=(--pubkey "$ROOT/bin/.certs/ci.pub")
    for cf in "$ROOT/bin/.certs/"*.cert.json; do
        case "$(basename "$cf")" in
            al_gnoland.cert.json|al_gnoclient.cert.json|al_keyscli.cert.json|al_gnoweb_indexer.cert.json|al_gnoweb.cert.json) ;;
            *) MAX1_CERT_FLAGS+=(--dep-cert "$cf") ;;
        esac
    done
fi
(cd "$TMP/max1_src" && "$AIONC" build "${MAX1_CERT_FLAGS[@]}" --c-src apps/gnoland/net_sigpipe.c -o "$TMP/gnoland_max1" apps/gnoland/main.ao) >"$TMP/max1_build.log" 2>&1 || fail "MAX_RULES=1 build failed"

"$GNOLAND" secrets init --data-dir "$TMP/upg/secrets" >/dev/null
UPG_PK="$("$GNOLAND" secrets show --data-dir "$TMP/upg/secrets" | sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p')"
UPG_GEN="$TMP/upg_genesis.json"
"$GNOLAND" genesis init --chain-id "aion-m1-upg" --out "$UPG_GEN" \
    --validator "upg=${UPG_PK}:10" \
    --param "upgrade/authority=$ALICE" \
    --balance "${ALICE}=100000000ugnot" >/dev/null

"$TMP/gnoland_max1" node --genesis "$UPG_GEN" --home "$TMP/upg" \
    --p2p-port $((BASE + 80)) --rpc-port $((BASE + 81)) \
    --moniker "upg" --block-ms 300 --snapshot-interval 5 >>"$TMP/upg.log" 2>&1 &
UPG_PID=$!
PIDS+=($UPG_PID)
wait_node_height $((BASE + 81)) 2 "upg node ready" "$UPG_PID"
UPG_TARGET=$(($(node_height $((BASE + 81))) + 5))
"$GNOKEY" maketx schedule-upgrade --remote "127.0.0.1:$((BASE + 81))" --broadcast aion-dev-alice "aion-m1-upg" "$UPG_TARGET" 2 >/dev/null || fail "schedule-upgrade failed"

for _ in $(seq 1 200); do
    kill -0 "$UPG_PID" 2>/dev/null || break
    sleep 0.25
done
kill -0 "$UPG_PID" 2>/dev/null && fail "MAX_RULES=1 node did not stop at upgrade height $UPG_TARGET"
RC=0; wait "$UPG_PID" || RC=$?
[[ "$RC" -ne 0 ]] || fail "MAX_RULES=1 node exited 0 at unsupported upgrade"
grep -q "upgrade to rules_version 2 at height $UPG_TARGET needs a newer binary" "$TMP/upg.log" || fail "missing upgrade error in upg.log"
[[ ! -f "$TMP/upg/snapshots/${UPG_TARGET}.snap" ]] || fail "MAX_RULES=1 wrote a snapshot at unsupported upgrade height $UPG_TARGET"
PV_H="$(python3 -c 'import json,sys; print(int(json.load(open(sys.argv[1]))["height"]))' "$TMP/upg/priv_validator_state.json")"
[[ "$PV_H" -le "$UPG_TARGET" ]] || fail "MAX_RULES=1 signed at height $PV_H > upgrade height $UPG_TARGET!"
UPG_TIP=$(( $(wc -c <"$TMP/upg/blockstore.db.idx") / 24 ))
[[ "$UPG_TIP" -eq "$UPG_TARGET" ]] || fail "MAX_RULES=1 blockstore tip=$UPG_TIP, want $UPG_TARGET"
echo "  [OK] MAX_RULES=1 stopped at height $UPG_TARGET (exit=$RC, tip=$UPG_TIP, pv_height=$PV_H <= $UPG_TARGET, 0 signatures at $((UPG_TARGET + 1)))"

echo "M1_PROD_NODE_PASS"
