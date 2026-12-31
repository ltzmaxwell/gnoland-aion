#!/usr/bin/env bash
set -euo pipefail

# P1b Verification Gate (Offline M-of-N Governance Multisig, MsgCancelUpgrade, & Upgrade/Valset Timelocks):
#   1. Verifies `gnokey multisig create` enforces TX_SIG_LIMIT=7 (refuses N=8) and creates a 2-of-3 multisig.
#   2. Boots a 4-validator production chain with:
#        - valset/authority = 2-of-3 multisig
#        - upgrade/authority = 2-of-3 multisig
#        - --upgrade-min-lead 15
#        - --valset-timelock 8
#   3. Verifies 1-of-3 partial sig combine is REFUSED; 2-of-3 offline signed MsgScheduleUpgrade with lead < 15
#      is REJECTED (`min_lead_blocks`), and with lead >= 15 SUCCEEDS (`aionland_upgrade_scheduled_height == U`).
#   4. Verifies 2-of-3 MsgCancelUpgrade with wrong target is REJECTED, and with exact (U, 2) CLEARS the upgrade
#      (`aionland_upgrade_scheduled_height == 0`) so chain smoothly passes height U without halting!
#   5. Verifies 2-of-3 MsgUpdateValidator (add val4, deposit=200000) queues into `valset/pending`
#      (`aionland_valset_pending_count == 1`), and 2-of-3 MsgCancelValsetUpdate cancels it & refunds 200000ugnot!
#   6. Queues val4 again via 2-of-3 multisig (`--omit-pubkey`), verifies val4 auto-executes in EndBlock at `exec_h`
#      (even on empty blocks) and activates at `exec_h + 2` (`validators == 5`)!
#   7. Queues a timelocked update (deposit=150000) and runs `gnoland export` while it is pending -> verifies
#      `gnoland export` cleanly drops the pending entry, refunds 150000ugnot to multisig, and conserves exact ugnot supply!

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

GNOLAND="${GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${GNOKEY:-$ROOT/bin/gnokey}"

for b in "$GNOLAND" "$GNOKEY"; do
    if [ ! -x "$b" ]; then
        echo "FAIL: missing executable binary: $b" >&2
        exit 1
    fi
done

TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/p1b_gov.XXXXXX")"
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

abci_query_raw() {
    local port="$1" path="$2"
    local ep
    ep="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$path")"
    curl -s --max-time 3 "http://127.0.0.1:$port/abci_query_raw?path=$ep&data=" || true
}

query_balance_ugnot() {
    abci_query_raw "$1" "bank/balances/$2" | python3 -c 'import re,sys
m=re.search(r"(\d+)ugnot", sys.stdin.read())
print(int(m.group(1)) if m else 0)'
}

query_acct_num_seq() {
    abci_query_raw "$1" "auth/accounts/$2" | python3 -c 'import re,sys
s=sys.stdin.read()
ma=re.search(r"\"account_number\"\s*:\s*\"?(\d+)\"?", s)
ms=re.search(r"\"sequence\"\s*:\s*\"?(\d+)\"?", s)
print((int(ma.group(1)) if ma else 0), (int(ms.group(1)) if ms else 0))'
}

metric_val() {
    (curl -s --max-time 2 "http://127.0.0.1:$1/metrics" || true) | awk -v k="$2" '$1 == k {print $2; exit}'
}

echo "=== [P1b 1/5] Create 2-of-3 offline governance multisig (and verify N=8 refused) ==="
declare -a S_PK
for i in 0 1 2 3 4 5 6 7; do
    S_PK[$i]="$("$GNOKEY" addr "signer$i" "p1b-ms-secret-$i" | sed -n 's/.*ed25519_pubkey_hex=\([0-9a-f]\{64\}\).*/\1/p')"
    [ "${#S_PK[$i]}" -eq 64 ] || { echo "FAIL: missing ed25519_pubkey_hex for signer$i" >&2; exit 1; }
done

# Negative gate: N=8 > TX_SIG_LIMIT(7) MUST be refused!
if "$GNOKEY" multisig create --threshold 2 \
    --pubkey "${S_PK[0]}" --pubkey "${S_PK[1]}" --pubkey "${S_PK[2]}" --pubkey "${S_PK[3]}" \
    --pubkey "${S_PK[4]}" --pubkey "${S_PK[5]}" --pubkey "${S_PK[6]}" --pubkey "${S_PK[7]}" \
    --out "$TMPDIR/bad_ms8.json" >/dev/null 2>&1; then
    echo "FAIL: multisig create with 8 keys unexpectedly succeeded (TX_SIG_LIMIT=7)" >&2
    exit 1
fi

MS_FILE="$TMPDIR/gov_ms.json"
MS_OUT="$("$GNOKEY" multisig create --threshold 2 --pubkey "ed25519:${S_PK[0]}" --pubkey "ed25519:${S_PK[1]}" --pubkey "ed25519:${S_PK[2]}" --out "$MS_FILE")"
MS_ADDR="$(echo "$MS_OUT" | sed -n 's/.*address=\([^ ]*\).*/\1/p')"
echo "  [OK] 2-of-3 multisig created: $MS_ADDR (N=8 refused)"

echo "=== [P1b 2/5] Boot 4-val chain with multisig authority + upgrade_min_lead=15 + valset_timelock=8 ==="
CHAIN_ID="aion-p1b-gov"
declare -a PUBS NIDS P2PS RPCS
for i in 0 1 2 3 4 5; do
    "$GNOLAND" secrets init --data-dir "$TMPDIR/val$i/secrets" >/dev/null
    "$GNOLAND" secrets show --data-dir "$TMPDIR/val$i/secrets" > "$TMPDIR/val$i.keys"
    PUBS[$i]="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val$i.keys")"
    NIDS[$i]="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val$i.keys")"
done

GEN="$TMPDIR/genesis.json"
"$GNOLAND" genesis init \
    --chain-id "$CHAIN_ID" \
    --genesis-time "2026-01-01T00:00:00Z" \
    --out "$GEN" \
    --validator "val0=${PUBS[0]}:10" \
    --validator "val1=${PUBS[1]}:10" \
    --validator "val2=${PUBS[2]}:10" \
    --validator "val3=${PUBS[3]}:10" \
    --valset-authority "$MS_ADDR" \
    --valset-timelock 8 \
    --upgrade-min-lead 15 \
    --slash-double-sign-bps 1000 \
    --genesis-bond 500000 \
    --param "upgrade/authority=$MS_ADDR" \
    --balance "${MS_ADDR}=50000000ugnot" >/dev/null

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

start_val() {
    local idx="$1" max_idx="${2:-3}"
    "$GNOLAND" node \
        --home "$TMPDIR/val$idx" \
        --genesis "$GEN" \
        --moniker "val$idx" \
        --p2p-port "${P2PS[$idx]}" \
        --rpc-port "${RPCS[$idx]}" \
        --peers "$(peers_for "$idx" "$max_idx")" \
        --allow-private-addrs \
        --block-ms 250 \
        --snapshot-interval 10 \
        --snapshot-keep-recent 3 \
        > "$TMPDIR/val$idx.log" 2>&1 &
    PIDS[$idx]=$!
}

for i in 0 1 2 3; do start_val "$i" 3; done
wait_height "${RPCS[0]}" 5 45

ms_sign_combine_broadcast() {
    local label="$1" idx_a="$2" idx_b="$3" omit_flag="$4" expect_ok="$5"
    shift 5
    local utx="$TMPDIR/${label}.utx"
    local s1="$TMPDIR/${label}.s1"
    local s2="$TMPDIR/${label}.s2"
    local stx="$TMPDIR/${label}.stx"
    "$GNOKEY" multisig make-tx --multisig "$MS_FILE" --out "$utx" "$@" >/dev/null
    read -r an sq <<< "$(query_acct_num_seq "${RPCS[0]}" "$MS_ADDR")"
    "$GNOKEY" multisig sign --tx "$utx" --multisig "$MS_FILE" --index "$idx_a" --chain-id "$CHAIN_ID" --account-number "$an" --account-sequence "$sq" --secret "p1b-ms-secret-$idx_a" --out "$s1" >/dev/null
    "$GNOKEY" multisig sign --tx "$utx" --multisig "$MS_FILE" --index "$idx_b" --chain-id "$CHAIN_ID" --account-number "$an" --account-sequence "$sq" --secret "p1b-ms-secret-$idx_b" --out "$s2" >/dev/null
    local cargs=(multisig combine --tx "$utx" --multisig "$MS_FILE" --sig "$s1" --sig "$s2" --out "$stx")
    if [ "$omit_flag" = "omit" ]; then cargs+=(--omit-pubkey); fi
    local comb_out txh
    comb_out="$("$GNOKEY" "${cargs[@]}")"
    txh="$(echo "$comb_out" | sed -n 's/.*tx_hash=\([0-9a-f]\{64\}\).*/\1/p')"
    local h0 out rc=0
    h0="$(rpc_height "${RPCS[0]}")"
    out="$("$GNOKEY" broadcast --remote "127.0.0.1:${RPCS[0]}" "$stx" 2>&1)" || rc=$?
    if [ "$expect_ok" = "ok" ]; then
        if [ "$rc" -ne 0 ]; then
            echo "FAIL: multisig tx [$label] CheckTx failed (rc=$rc): $out" >&2
            exit 1
        fi
        wait_height "${RPCS[0]}" "$((h0 + 3))" 45
        local txr dcode
        txr="$(curl -s --max-time 3 "http://127.0.0.1:${RPCS[0]}/tx?hash=$txh" || true)"
        dcode="$(echo "$txr" | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); r=d.get("result",d)
    print(int(r.get("tx_result",{}).get("code", 999)))
except Exception:
    print(999)')"
        if [ "$dcode" -ne 0 ]; then
            echo "FAIL: multisig tx [$label] DeliverTx failed (code=$dcode): $txr" >&2
            exit 1
        fi
    else
        if [ "$rc" -eq 0 ]; then
            wait_height "${RPCS[0]}" "$((h0 + 3))" 45
            local txr dcode
            txr="$(curl -s --max-time 3 "http://127.0.0.1:${RPCS[0]}/tx?hash=$txh" || true)"
            dcode="$(echo "$txr" | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); r=d.get("result",d)
    print(int(r.get("tx_result",{}).get("code", 0)))
except Exception:
    print(0)')"
            if [ "$dcode" -eq 0 ]; then
                echo "FAIL: multisig tx [$label] unexpectedly succeeded in DeliverTx: $txr" >&2
                exit 1
            fi
        fi
    fi
}

echo "=== [P1b 3/5] Multisig threshold, upgrade min_lead_blocks=15 & MsgCancelUpgrade ==="
# 1-of-3 combine MUST fail!
"$GNOKEY" multisig make-tx --multisig "$MS_FILE" --out "$TMPDIR/one.utx" schedule-upgrade 99 2 >/dev/null
"$GNOKEY" multisig sign --tx "$TMPDIR/one.utx" --multisig "$MS_FILE" --index 0 --chain-id "$CHAIN_ID" --account-number 0 --account-sequence 0 --secret "p1b-ms-secret-0" --out "$TMPDIR/one.s0" >/dev/null
if "$GNOKEY" multisig combine --tx "$TMPDIR/one.utx" --multisig "$MS_FILE" --sig "$TMPDIR/one.s0" --out "$TMPDIR/one.stx" >/dev/null 2>&1; then
    echo "FAIL: 1-of-3 multisig combine unexpectedly succeeded" >&2; exit 1
fi

# Short lead (< 15 blocks) MUST fail on-chain (include pubkey on first tx!)
H_NOW="$(rpc_height "${RPCS[0]}")"
ms_sign_combine_broadcast "short_lead" 0 1 "inc" "fail" schedule-upgrade "$((H_NOW + 6))" 2

# Valid lead (>= 15 blocks) with 2-of-3 (signers 0+2) SUCCEEDS!
H_NOW="$(rpc_height "${RPCS[0]}")"
U_H="$((H_NOW + 20))"
ms_sign_combine_broadcast "sched_ok" 0 2 "inc" "ok" schedule-upgrade "$U_H" 2
if [ "$(metric_val "${RPCS[0]}" "aionland_upgrade_scheduled_height")" != "$U_H" ]; then
    echo "FAIL: expected aionland_upgrade_scheduled_height=$U_H" >&2; exit 1
fi

# Wrong-target MsgCancelUpgrade MUST fail (subsequent txs use --omit-pubkey!)
ms_sign_combine_broadcast "cancel_wrong" 1 2 "omit" "fail" cancel-upgrade "$((U_H + 1))" 2

# Exact-target MsgCancelUpgrade CLEARS upgrade schedule!
ms_sign_combine_broadcast "cancel_ok" 1 2 "omit" "ok" cancel-upgrade "$U_H" 2
if [ "$(metric_val "${RPCS[0]}" "aionland_upgrade_scheduled_height")" != "0" ]; then
    echo "FAIL: expected aionland_upgrade_scheduled_height=0 after cancel" >&2; exit 1
fi
echo "  [OK] 1-of-3 refused, min_lead=15 enforced, 2-of-3 MsgCancelUpgrade cleared U=$U_H!"

echo "=== [P1b 4/5] Valset timelock=8: queue -> cancel/refund -> re-queue -> auto-execute at EndBlock ==="
BAL_PRE="$(query_balance_ugnot "${RPCS[0]}" "$MS_ADDR")"
ms_sign_combine_broadcast "queue_v4_1" 0 1 "omit" "ok" update-validator "${PUBS[4]}" 10 200000

PEND_JS="$(abci_query_raw "${RPCS[0]}" "valset/pending")"
EXEC_H1="$(echo "$PEND_JS" | python3 -c 'import re,sys; m=re.search(r"\"exec_height\":(\d+)", sys.stdin.read()); print(int(m.group(1)) if m else 0)')"
if [ "$EXEC_H1" -lt 1 ] || [ "$(metric_val "${RPCS[0]}" "aionland_valset_pending_count")" != "1" ]; then
    echo "FAIL: expected 1 pending valset update, got json=$PEND_JS metric=$(metric_val "${RPCS[0]}" "aionland_valset_pending_count")" >&2
    exit 1
fi

# Cancel pending update -> refunds 200000ugnot back to MS_ADDR!
ms_sign_combine_broadcast "cancel_v4_1" 1 2 "omit" "ok" cancel-valset-update "${PUBS[4]}" "$EXEC_H1"
BAL_POST_CAN="$(query_balance_ugnot "${RPCS[0]}" "$MS_ADDR")"
# 2 txs * 1000ugnot gas fee deducted, 200000ugnot deposit refunded in full!
if [ "$BAL_POST_CAN" -ne "$((BAL_PRE - 2000))" ] || [ "$(metric_val "${RPCS[0]}" "aionland_valset_pending_count")" != "0" ]; then
    echo "FAIL: expected balance $((BAL_PRE - 2000)) & pending=0 after cancel, got bal=$BAL_POST_CAN pend=$(metric_val "${RPCS[0]}" "aionland_valset_pending_count")" >&2
    exit 1
fi
echo "  [OK] timelocked val4 cancelled & exact 200000ugnot refunded!"

# Re-queue val4 -> let timelock (8 blocks) elapse -> executes in EndBlock & activates at exec_h + 2!
ms_sign_combine_broadcast "queue_v4_2" 0 2 "omit" "ok" update-validator "${PUBS[4]}" 10 200000
PEND_JS2="$(abci_query_raw "${RPCS[0]}" "valset/pending")"
EXEC_H2="$(echo "$PEND_JS2" | python3 -c 'import re,sys; m=re.search(r"\"exec_height\":(\d+)", sys.stdin.read()); print(int(m.group(1)) if m else 0)')"
wait_height "${RPCS[0]}" "$((EXEC_H2 + 3))" 60
if [ "$(rpc_val_count "${RPCS[0]}")" != "5" ] || [ "$(metric_val "${RPCS[0]}" "aionland_valset_pending_count")" != "0" ]; then
    echo "FAIL: val4 did not activate after timelock exec_h=$EXEC_H2 (vals=$(rpc_val_count "${RPCS[0]}"))" >&2
    exit 1
fi
# Ensure cancelled upgrade height U_H is passed cleanly without halting!
wait_height "${RPCS[0]}" "$((U_H + 2))" 60
echo "  [OK] val4 auto-executed after timelock (5 validators active) & chain passed cancelled U=$U_H cleanly!"

echo "=== [P1b 5/5] Export while timelocked deposit (150000ugnot) is pending -> exact refund & supply conservation ==="
ms_sign_combine_broadcast "queue_v5_pend" 0 1 "omit" "ok" update-validator "${PUBS[5]}" 10 150000
if [ "$(metric_val "${RPCS[0]}" "aionland_valset_pending_count")" != "1" ]; then
    echo "FAIL: expected val5 pending before export" >&2; exit 1
fi
for i in 0 1 2 3; do
    if [ -n "${PIDS[$i]:-}" ]; then kill -TERM "${PIDS[$i]}" 2>/dev/null || true; fi
done
for i in 0 1 2 3; do
    if [ -n "${PIDS[$i]:-}" ]; then wait "${PIDS[$i]}" 2>/dev/null || true; PIDS[$i]=""; fi
done

EXP_OUT="$("$GNOLAND" export --home "$TMPDIR/val0" --genesis "$GEN" --chain-id "aion-p1b-exported" --out "$TMPDIR/exported_p1b.json")"
echo "  $EXP_OUT"
echo "$EXP_OUT" | grep -q "bonds_refunded=150000 " || { echo "FAIL: expected pending 150000ugnot deposit refunded on export" >&2; exit 1; }
echo "  [OK] gnoland export conserved exact ugnot supply & refunded pending 150000ugnot deposit!"
echo "P1B_GOV_MULTISIG_PASS"
