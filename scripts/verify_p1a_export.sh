#!/usr/bin/env bash
set -euo pipefail

# P1a Verification Gate (`gnoland export` CLI — Deterministic State Export & Recovery):
#   1. Boots 4-validator production chain (`chain-a`) with valset/slashing/genesis-bond/snapshots.
#   2. Deploys stateful realm `gno.land/r/exporttest/vault` (recording mutable state + runtime.ChainHeight()),
#      adds val4 with refundable bond, tombstones val3 via live double-sign equivocation, and schedules
#      an unsupported upgrade (rules_version=3 at U).
#   3. Verifies negative gates:
#      - Live running node home lock (`flock(2)` exit 75)
#      - Reusing same chain_id refused
#      - `--genesis-time` earlier than block H refused
#      - `--validator` resurrecting tombstoned val3 refused
#   4. Verifies BYTE-FOR-BYTE DETERMINISM between snapshot-restored export and full-replay export!
#   5. Exports clean recovery `genesis.json` for `chain-b` (pending upgrade auto-dropped, authorities
#      rotated, val4 replaced by fresh val5 with refundable bond refunded & supply conserved).
#   6. Boots brand-new 4-validator `chain-b` from exported genesis and verifies:
#      - Exact preserved realm state (`total=375`) + live new call (`total=400`)
#      - Strictly monotonic realm height (`lastH > H_EXP` via `vm/height_offset`)
#      - Exact refundable bond refund to owner & val3 tombstone preserved (re-add rejected)
#      - Rotated authority enforced (old authority rejected)
#      - Snapshot write & clean restart on `chain-b` with matching non-empty AppHash!

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

GNOLAND="${GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${GNOKEY:-$ROOT/bin/gnokey}"
ATTACKER="${ATTACKER:-$ROOT/bin/m2-attacker}"

for b in "$GNOLAND" "$GNOKEY" "$ATTACKER"; do
    if [ ! -x "$b" ]; then
        echo "FAIL: missing executable binary: $b" >&2
        exit 1
    fi
done

TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/p1a_export.XXXXXX")"
PIDS=()

cleanup() {
    for p in "${PIDS[@]:-}"; do
        if [ -n "$p" ]; then kill -9 "$p" 2>/dev/null || true; fi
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
    d=json.load(sys.stdin); r=d.get("result",d)
    print(int(r["sync_info"]["latest_block_height"]))
except Exception:
    print(0)'
}

rpc_apphash_at() {
    (curl -s --max-time 2 "http://127.0.0.1:$1/block?height=$2" || true) | python3 -c 'import base64,json,re,sys
try:
    d=json.load(sys.stdin); r=d.get("result",d)
    ah=r["block"]["header"]["app_hash"] or ""
    if ah and not re.fullmatch(r"[0-9a-fA-F]{64}", ah):
        ah=base64.b64decode(ah).hex()
    print(ah.lower())
except Exception:
    print("")'
}

rpc_val_count() {
    (curl -s --max-time 2 "http://127.0.0.1:$1/validators" || true) | python3 -c 'import sys,json
try:
    d=json.load(sys.stdin); r=d.get("result",d)
    print(len(r.get("validators", [])))
except Exception:
    print(0)'
}

wait_height() {
    local port="$1" target="$2" secs="${3:-60}"
    local i=0
    while [ "$i" -lt "$((secs * 4))" ]; do
        local h
        h="$(rpc_height "$port")"
        if [ "$h" -ge "$target" ]; then return 0; fi
        sleep 0.25
        i=$((i + 1))
    done
    echo "TIMEOUT waiting for port $port height >= $target (got $(rpc_height "$port"))" >&2
    for f in "$TMPDIR"/*.log; do
        [ -f "$f" ] && { echo "--- $(basename "$f") ---" >&2; tail -n 15 "$f" >&2 || true; }
    done
    exit 1
}

abci_qeval() {
    local port="$1" expr="$2"
    local ep ed
    ep="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "vm/qeval")"
    ed="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$expr")"
    curl -s --max-time 3 "http://127.0.0.1:$port/abci_query_raw?path=$ep&data=$ed" || true
}

abci_query_raw() {
    local port="$1" path="$2"
    local ep
    ep="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$path")"
    curl -s --max-time 3 "http://127.0.0.1:$port/abci_query_raw?path=$ep&data=" || true
}

query_balance_ugnot() {
    local port="$1" addr="$2"
    abci_query_raw "$port" "bank/balances/$addr" | python3 -c 'import re,sys
m=re.search(r"(\d+)ugnot", sys.stdin.read())
print(int(m.group(1)) if m else 0)'
}

tx_broadcast_wait() {
    local port="$1" label="$2"
    shift 2
    local h0 out
    h0="$(rpc_height "$port")"
    out="$("$GNOKEY" maketx "$@" 2>&1)" || {
        echo "FAIL: tx [$label] failed: $out" >&2
        exit 1
    }
    wait_height "$port" "$((h0 + 2))" 45
}

echo "=== [P1a 1/5] Boot 4-val source chain (chain-a) + deploy stateful realm + valset/slash/upgrade ==="
CHAIN_A="aion-p1a-src"
CHAIN_B="aion-p1a-exp"

declare -a PUBS ADDRS NIDS P2PS RPCS
for i in 0 1 2 3 4 5; do
    "$GNOLAND" secrets init --data-dir "$TMPDIR/src_val$i/secrets" >/dev/null
    "$GNOLAND" secrets show --data-dir "$TMPDIR/src_val$i/secrets" > "$TMPDIR/src_val$i.keys"
    PUBS[$i]="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/src_val$i.keys")"
    ADDRS[$i]="$(sed -n 's/.*validator_address=\([^ ]*\).*/\1/p' "$TMPDIR/src_val$i.keys")"
    NIDS[$i]="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/src_val$i.keys")"
done

GOV_SEED="p1a-gov-secret"
NEW_GOV_SEED="p1a-newgov-secret"
ALICE_SEED="p1a-alice-secret"
BOB_SEED="p1a-bob-secret"
GOV_ADDR="$("$GNOKEY" addr gov "$GOV_SEED" | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
NEW_GOV_ADDR="$("$GNOKEY" addr newgov "$NEW_GOV_SEED" | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
ALICE_ADDR="$("$GNOKEY" addr alice "$ALICE_SEED" | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
BOB_ADDR="$("$GNOKEY" addr bob "$BOB_SEED" | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"

GEN_A="$TMPDIR/genesis_a.json"
"$GNOLAND" genesis init \
    --chain-id "$CHAIN_A" \
    --genesis-time "2026-01-01T00:00:00Z" \
    --out "$GEN_A" \
    --validator "val0=${PUBS[0]}:10" \
    --validator "val1=${PUBS[1]}:10" \
    --validator "val2=${PUBS[2]}:10" \
    --validator "val3=${PUBS[3]}:10" \
    --valset-authority "$GOV_ADDR" \
    --slash-double-sign-bps 1000 \
    --genesis-bond 500000 \
    --param "upgrade/authority=$GOV_ADDR" \
    --balance "${GOV_ADDR}=50000000ugnot" \
    --balance "${NEW_GOV_ADDR}=50000000ugnot" \
    --balance "${ALICE_ADDR}=20000000ugnot" \
    --balance "${BOB_ADDR}=1000000ugnot" \
    --balance "${ADDRS[3]}=1000000ugnot" >/dev/null

for i in 0 1 2 3 4; do
    P2PS[$i]="$(free_port)"
    RPCS[$i]="$(free_port)"
done

peers_for() {
    local me="$1" max_idx="$2" out=""
    for j in $(seq 0 "$max_idx"); do
        if [ "$j" != "$me" ]; then
            [ -n "$out" ] && out="$out,"
            out="${out}${NIDS[$j]}@127.0.0.1:${P2PS[$j]}"
        fi
    done
    echo "$out"
}

start_src_val() {
    local idx="$1" max_idx="${2:-3}"
    local peers
    peers="$(peers_for "$idx" "$max_idx")"
    "$GNOLAND" node \
        --home "$TMPDIR/src_val$idx" \
        --genesis "$GEN_A" \
        --moniker "val$idx" \
        --p2p-port "${P2PS[$idx]}" \
        --rpc-port "${RPCS[$idx]}" \
        --peers "$peers" \
        --allow-private-addrs \
        --block-ms 250 \
        --snapshot-interval 10 \
        --snapshot-keep-recent 4 \
        > "$TMPDIR/src_val$idx.log" 2>&1 &
    PIDS[$idx]=$!
}

for i in 0 1 2 3; do start_src_val "$i" 3; done
wait_height "${RPCS[0]}" 5 45

# Deploy stateful realm recording mutable total AND runtime.ChainHeight()
cat > "$TMPDIR/vault.gno" <<'GNO'
package vault

import "chain/runtime"

var total int = 0
var lastHeight int64 = 0

func Deposit(n int) int {
	if n <= 0 {
		panic("non-positive deposit")
	}
	total = total + n
	lastHeight = runtime.ChainHeight()
	return total
}

func Total() int { return total }
func LastHeight() int64 { return lastHeight }
func Render(path string) string { return "export-vault" }
GNO

tx_broadcast_wait "${RPCS[0]}" "alice->bob send" send --remote "127.0.0.1:${RPCS[0]}" --broadcast "$ALICE_SEED" "$CHAIN_A" "$BOB_ADDR" 123456ugnot
tx_broadcast_wait "${RPCS[0]}" "deploy vault" addpkg --remote "127.0.0.1:${RPCS[0]}" --broadcast "$ALICE_SEED" "$CHAIN_A" gno.land/r/exporttest/vault "$TMPDIR/vault.gno"
tx_broadcast_wait "${RPCS[0]}" "Deposit(250)" call --remote "127.0.0.1:${RPCS[0]}" --broadcast "$ALICE_SEED" "$CHAIN_A" gno.land/r/exporttest/vault Deposit 250
tx_broadcast_wait "${RPCS[0]}" "Deposit(125)" call --remote "127.0.0.1:${RPCS[0]}" --broadcast "$ALICE_SEED" "$CHAIN_A" gno.land/r/exporttest/vault Deposit 125

TOT_A="$(abci_qeval "${RPCS[0]}" "gno.land/r/exporttest/vault.Total()" | python3 -c 'import re,sys; m=re.search(r"-?\d+", sys.stdin.read()); print(int(m.group(0)) if m else -1)')"
if [ "$TOT_A" != "375" ]; then
    echo "FAIL: expected Total()=375 on chain-a, got $TOT_A" >&2
    exit 1
fi

# Add val4 via MsgUpdateValidator with refundable deposit=200000
tx_broadcast_wait "${RPCS[0]}" "add val4" update-validator --remote "127.0.0.1:${RPCS[0]}" --broadcast "$GOV_SEED" "$CHAIN_A" "${PUBS[4]}" 10 200000
H_V4="$(rpc_height "${RPCS[0]}")"
wait_height "${RPCS[0]}" "$((H_V4 + 3))" 45
start_src_val 4 4
wait_height "${RPCS[4]}" "$((H_V4 + 4))" 60

# Trigger live double-sign slashing & tombstoning of val3
H_EV_CUR="$(rpc_height "${RPCS[0]}")"
EV_H="$((H_EV_CUR - 2))"
"$ATTACKER" equivocate 127.0.0.1 "${P2PS[0]}" "$CHAIN_A" "$EV_H" "$TMPDIR/src_val3/secrets/priv_validator_key.json" 3

TOMB_OK=0
for _ in $(seq 1 60); do
    V3_INFO="$(abci_query_raw "${RPCS[0]}" "valset/info/${ADDRS[3]}")"
    if echo "$V3_INFO" | grep -q '"tombstoned":true' && [ "$(rpc_val_count "${RPCS[0]}")" = "4" ]; then
        TOMB_OK=1
        break
    fi
    sleep 0.4
done
if [ "$TOMB_OK" != "1" ]; then
    echo "FAIL: val3 was not tombstoned on chain-a (info=$V3_INFO)" >&2
    exit 1
fi
kill -TERM "${PIDS[3]}" 2>/dev/null || true
wait "${PIDS[3]}" 2>/dev/null || true
PIDS[3]=""
echo "  [OK] val4 added (deposit=200000), val3 tombstoned on chain-a"

# Schedule an UNSUPPORTED upgrade (rules_version=3) at U = cur + 60 so it stays pending while we export at H < U!
H_CUR="$(rpc_height "${RPCS[0]}")"
U_H="$((H_CUR + 60))"
tx_broadcast_wait "${RPCS[0]}" "schedule-upgrade ($U_H, v3)" schedule-upgrade --remote "127.0.0.1:${RPCS[0]}" --broadcast "$GOV_SEED" "$CHAIN_A" "$U_H" 3

# Wait past the next snapshot boundary (snapshot-interval=10) so val0 definitely has a post-tx snapshot!
TARGET_STOP="$(( (( (H_CUR + 4) / 10 ) + 1) * 10 + 3 ))"
wait_height "${RPCS[0]}" "$TARGET_STOP" 90
wait_height "${RPCS[1]}" "$TARGET_STOP" 60

echo "=== [P1a 2/5] Verify flock(2) live-node export refusal (rc=75) ==="
set +e
"$GNOLAND" export --home "$TMPDIR/src_val0" --genesis "$GEN_A" --chain-id "$CHAIN_B" --out "$TMPDIR/should_fail_lock.json" > "$TMPDIR/lock_test.out" 2>&1
LOCK_RC=$?
set -e
if [ "$LOCK_RC" -ne 75 ]; then
    echo "FAIL: expected exit 75 on locked running home, got rc=$LOCK_RC ($(cat "$TMPDIR/lock_test.out"))" >&2
    exit 1
fi
echo "  [OK] live running home refused with rc=75"

# Record balances right before clean shutdown
GOV_BAL_BEFORE="$(query_balance_ugnot "${RPCS[0]}" "$GOV_ADDR")"
BOB_BAL_BEFORE="$(query_balance_ugnot "${RPCS[0]}" "$BOB_ADDR")"

# Cleanly stop all remaining chain-a nodes
for i in 0 1 2 4; do
    if [ -n "${PIDS[$i]:-}" ]; then kill -TERM "${PIDS[$i]}" 2>/dev/null || true; fi
done
for i in 0 1 2 4; do
    if [ -n "${PIDS[$i]:-}" ]; then wait "${PIDS[$i]}" 2>/dev/null || true; PIDS[$i]=""; fi
done

H_EXP="$(python3 -c 'import json; h0=json.load(open("'"$TMPDIR/src_val0/state_tip.json"'"))["height"]; h1=json.load(open("'"$TMPDIR/src_val1/state_tip.json"'"))["height"]; print(min(h0, h1))')"
echo "  chain-a stopped cleanly at H_EXP=$H_EXP (< U=$U_H); gov_bal=$GOV_BAL_BEFORE bob_bal=$BOB_BAL_BEFORE"

echo "=== [P1a 3/5] Negative gates (same chain_id, early genesis-time, tombstoned validator) ==="
if "$GNOLAND" export --home "$TMPDIR/src_val0" --genesis "$GEN_A" --chain-id "$CHAIN_A" --out "$TMPDIR/bad1.json" >/dev/null 2>&1; then
    echo "FAIL: export with identical chain_id unexpectedly succeeded" >&2; exit 1
fi
if "$GNOLAND" export --home "$TMPDIR/src_val0" --genesis "$GEN_A" --chain-id "$CHAIN_B" --genesis-time "2020-01-01T00:00:00Z" --out "$TMPDIR/bad2.json" >/dev/null 2>&1; then
    echo "FAIL: export with --genesis-time earlier than block H unexpectedly succeeded" >&2; exit 1
fi
if "$GNOLAND" export --home "$TMPDIR/src_val0" --genesis "$GEN_A" --chain-id "$CHAIN_B" --validator "val0=${PUBS[0]}:10" --validator "val3=${PUBS[3]}:10" --out "$TMPDIR/bad3.json" >/dev/null 2>&1; then
    echo "FAIL: export resurrecting tombstoned val3 unexpectedly succeeded" >&2; exit 1
fi
echo "  [OK] all 3 negative export gates rejected cleanly"

echo "=== [P1a 4/5] Determinism check (snapshot-restored vs full-replay) + Recovery export ==="
ls "$TMPDIR/src_val0/snapshots"/*.snap >/dev/null 2>&1 || { echo "FAIL: expected >=1 snapshot in src_val0/snapshots" >&2; exit 1; }
cp -a "$TMPDIR/src_val0" "$TMPDIR/src_val0_nosnap"
rm -rf "$TMPDIR/src_val0_nosnap/snapshots"
rm -f "$TMPDIR/src_val0_nosnap/.gnoland.lock"

EXP_SNAP_OUT="$("$GNOLAND" export --home "$TMPDIR/src_val0" --genesis "$GEN_A" --chain-id "$CHAIN_B" --height "$H_EXP" --out "$TMPDIR/exp_snap.json")"
EXP_REPLAY_OUT="$("$GNOLAND" export --home "$TMPDIR/src_val0_nosnap" --genesis "$GEN_A" --chain-id "$CHAIN_B" --height "$H_EXP" --out "$TMPDIR/exp_replay.json")"
EXP_VAL1_OUT="$("$GNOLAND" export --home "$TMPDIR/src_val1" --genesis "$GEN_A" --chain-id "$CHAIN_B" --height "$H_EXP" --out "$TMPDIR/exp_val1.json")"
SHA_SNAP="$(echo "$EXP_SNAP_OUT" | sed -n 's/.* sha256=\([0-9a-f]\{64\}\).*/\1/p')"
SHA_REPLAY="$(echo "$EXP_REPLAY_OUT" | sed -n 's/.* sha256=\([0-9a-f]\{64\}\).*/\1/p')"
SHA_VAL1="$(echo "$EXP_VAL1_OUT" | sed -n 's/.* sha256=\([0-9a-f]\{64\}\).*/\1/p')"
if [ -z "$SHA_SNAP" ] || [ "$SHA_SNAP" != "$SHA_REPLAY" ] || [ "$SHA_SNAP" != "$SHA_VAL1" ]; then
    echo "FAIL: export determinism mismatch: snap=$SHA_SNAP replay=$SHA_REPLAY val1=$SHA_VAL1" >&2
    echo "snap_out:   $EXP_SNAP_OUT" >&2
    echo "replay_out: $EXP_REPLAY_OUT" >&2
    echo "val1_out:   $EXP_VAL1_OUT" >&2
    exit 1
fi
echo "  [OK] snapshot-restored == full-replay == unqueried val1 export byte-for-byte identical (sha256=$SHA_SNAP)!"

# Real recovery export: rotate both authorities to NEW_GOV_ADDR, replace val4 with fresh val5!
GEN_B="$TMPDIR/genesis_b.json"
EXP_REC_OUT="$("$GNOLAND" export \
    --home "$TMPDIR/src_val0" \
    --genesis "$GEN_A" \
    --chain-id "$CHAIN_B" \
    --height "$H_EXP" \
    --reset-valset-authority "$NEW_GOV_ADDR" \
    --reset-upgrade-authority "$NEW_GOV_ADDR" \
    --validator "val0=${PUBS[0]}:10" \
    --validator "val1=${PUBS[1]}:10" \
    --validator "val2=${PUBS[2]}:10" \
    --validator "val5=${PUBS[5]}:10" \
    --out "$GEN_B")"
echo "  $EXP_REC_OUT"
echo "$EXP_REC_OUT" | grep -q "bonds_refunded=200000 " || { echo "FAIL: expected bonds_refunded=200000 for replaced val4" >&2; exit 1; }
echo "$EXP_REC_OUT" | grep -q "vm_height_offset=$H_EXP " || { echo "FAIL: expected vm_height_offset=$H_EXP" >&2; exit 1; }

echo "=== [P1a 5/5] Boot fresh 4-val chain-b from exported genesis & verify full recovery ==="
declare -a B_P2PS B_RPCS B_NIDS B_IDX=(0 1 2 5)
for k in 0 1 2 3; do
    vi="${B_IDX[$k]}"
    mkdir -p "$TMPDIR/dst_val$k/secrets"
    cp "$TMPDIR/src_val$vi/secrets/priv_validator_key.json" "$TMPDIR/dst_val$k/secrets/priv_validator_key.json"
    cp "$TMPDIR/src_val$vi/secrets/node_key.json" "$TMPDIR/dst_val$k/secrets/node_key.json"
    chmod 600 "$TMPDIR/dst_val$k/secrets/priv_validator_key.json" "$TMPDIR/dst_val$k/secrets/node_key.json"
    B_NIDS[$k]="${NIDS[$vi]}"
    B_P2PS[$k]="$(free_port)"
    B_RPCS[$k]="$(free_port)"
done

b_peers_for() {
    local me="$1" out=""
    for j in 0 1 2 3; do
        if [ "$j" != "$me" ]; then
            [ -n "$out" ] && out="$out,"
            out="${out}${B_NIDS[$j]}@127.0.0.1:${B_P2PS[$j]}"
        fi
    done
    echo "$out"
}

start_dst_val() {
    local k="$1"
    local peers
    peers="$(b_peers_for "$k")"
    "$GNOLAND" node \
        --home "$TMPDIR/dst_val$k" \
        --genesis "$GEN_B" \
        --moniker "bval$k" \
        --p2p-port "${B_P2PS[$k]}" \
        --rpc-port "${B_RPCS[$k]}" \
        --peers "$peers" \
        --allow-private-addrs \
        --block-ms 250 \
        --snapshot-interval 5 \
        --snapshot-keep-recent 3 \
        > "$TMPDIR/dst_val$k.log" 2>&1 &
    PIDS[$k]=$!
}

for k in 0 1 2 3; do start_dst_val "$k"; done
wait_height "${B_RPCS[0]}" 6 45

# 1) Verify preserved balances + exact 200000ugnot refundable bond refund to GOV_ADDR!
GOV_BAL_AFTER="$(query_balance_ugnot "${B_RPCS[0]}" "$GOV_ADDR")"
BOB_BAL_AFTER="$(query_balance_ugnot "${B_RPCS[0]}" "$BOB_ADDR")"
if [ "$GOV_BAL_AFTER" -ne "$((GOV_BAL_BEFORE + 200000))" ]; then
    echo "FAIL: expected GOV_ADDR balance $((GOV_BAL_BEFORE + 200000)) (incl. 200000 bond refund), got $GOV_BAL_AFTER" >&2
    exit 1
fi
if [ "$BOB_BAL_AFTER" -ne "$BOB_BAL_BEFORE" ]; then
    echo "FAIL: expected BOB_ADDR balance $BOB_BAL_BEFORE, got $BOB_BAL_AFTER" >&2
    exit 1
fi

# 2) Verify preserved stateful realm + live mutation sees strictly monotonic height (> H_EXP)!
TOT_B0="$(abci_qeval "${B_RPCS[0]}" "gno.land/r/exporttest/vault.Total()" | python3 -c 'import re,sys; m=re.search(r"-?\d+", sys.stdin.read()); print(int(m.group(0)) if m else -1)')"
if [ "$TOT_B0" != "375" ]; then
    echo "FAIL: exported chain-b lost realm state (want Total=375, got $TOT_B0)" >&2
    exit 1
fi

tx_broadcast_wait "${B_RPCS[0]}" "chain-b Deposit(25)" call --remote "127.0.0.1:${B_RPCS[0]}" --broadcast "$ALICE_SEED" "$CHAIN_B" gno.land/r/exporttest/vault Deposit 25

TOT_B1="$(abci_qeval "${B_RPCS[0]}" "gno.land/r/exporttest/vault.Total()" | python3 -c 'import re,sys; m=re.search(r"-?\d+", sys.stdin.read()); print(int(m.group(0)) if m else -1)')"
LAST_H_B="$(abci_qeval "${B_RPCS[0]}" "gno.land/r/exporttest/vault.LastHeight()" | python3 -c 'import re,sys; m=re.search(r"-?\d+", sys.stdin.read()); print(int(m.group(0)) if m else -1)')"
if [ "$TOT_B1" != "400" ]; then
    echo "FAIL: expected Total()=400 on chain-b, got $TOT_B1" >&2
    exit 1
fi
if [ "$LAST_H_B" -le "$H_EXP" ]; then
    echo "FAIL: realm height not monotonic across export: lastH=$LAST_H_B <= H_EXP=$H_EXP" >&2
    exit 1
fi

# 3) Verify val3 is STILL tombstoned on chain-b (re-add by NEW_GOV_SEED MUST FAIL with 'tombstoned'!)
if "$GNOKEY" maketx update-validator --remote "127.0.0.1:${B_RPCS[0]}" --broadcast "$NEW_GOV_SEED" "$CHAIN_B" "${PUBS[3]}" 10 0 > "$TMPDIR/readd3_b.log" 2>&1; then
    echo "FAIL: tombstoned val3 re-add unexpectedly succeeded on chain-b!" >&2
    exit 1
fi
grep -qi "tombstoned" "$TMPDIR/readd3_b.log" || {
    echo "FAIL: expected 'tombstoned' refusal on chain-b, got: $(cat "$TMPDIR/readd3_b.log")" >&2
    exit 1
}

# 4) Verify OLD gov authority is REJECTED on chain-b!
if "$GNOKEY" maketx update-validator --remote "127.0.0.1:${B_RPCS[0]}" --broadcast "$GOV_SEED" "$CHAIN_B" "${PUBS[4]}" 10 0 > "$TMPDIR/oldgov_b.log" 2>&1; then
    echo "FAIL: old gov authority unexpectedly succeeded on chain-b!" >&2
    exit 1
fi

# 5) Verify snapshot write + restart on chain-b with identical AppHash across validators!
wait_height "${B_RPCS[0]}" 13 45
kill -TERM "${PIDS[0]}" 2>/dev/null || true
wait "${PIDS[0]}" 2>/dev/null || true
PIDS[0]=""
start_dst_val 0
H_R="$(rpc_height "${B_RPCS[1]}")"
wait_height "${B_RPCS[0]}" "$((H_R + 4))" 45
H_CHK="$((H_R + 3))"
AH0="$(rpc_apphash_at "${B_RPCS[0]}" "$H_CHK")"
AH1="$(rpc_apphash_at "${B_RPCS[1]}" "$H_CHK")"
if [ "${#AH0}" -ne 64 ] || [ "$AH0" != "$AH1" ]; then
    echo "FAIL: chain-b AppHash mismatch after snapshot restart: ah0='$AH0' ah1='$AH1'" >&2
    exit 1
fi
echo "  [OK] chain-b verified: Total=400, LastHeight=$LAST_H_B > H_EXP=$H_EXP, 200000ugnot bond refunded, val3 tombstone preserved, authority rotated, snapshot restart AppHash=$AH0!"
echo "P1A_EXPORT_PASS"
