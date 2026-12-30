#!/usr/bin/env bash
set -euo pipefail

# M6 Launch Rehearsal Gate (Full-Stack Mainnet Dry Run — Zero Mocks):
#   [Phase 1/4] Production 4-val cluster launch (initially running OLD MAX_RULES=1 binary):
#               - Real CSPRNG keys, public-key-only genesis (--valset-authority, --slash-double-sign-bps 1000,
#                 --genesis-bond 500000, upgrade/authority)
#               - val0 signs EXCLUSIVELY via isolated SecretConnection remote signer (zero local priv_validator_key.json)
#               - Large safe retention (--snapshot-interval 15 --retain-blocks 60 --snapshot-keep-recent 4) + PEX
#               - Deploy stateful realm gno.land/r/rehearsal/ledger + mixed MsgSend/MsgCall under live M2-strength
#                 hostile m2-attacker (4000-vote flood at live height + 8000ms non-reader; login verified!)
#   [Phase 2/4] Non-overlapping rolling faults + total quorum loss & recovery:
#               - kill -9 signer0 -> val0 survives -> restart signer0 -> val0 sig returns across multiple commits
#               - kill -9 val1 -> restart val1 -> catches up with identical non-empty AppHash
#               - Total quorum loss: stop val2 + val3 (only 2/4 online) -> height > 0 stalls cleanly -> restart -> resumes!
#   [Phase 3/4] Live validator add (val4, also on MAX_RULES=1) + late double-sign slash on val3
#               (10% bond+bal = 150000ugnot, tombstone, re-add refused with 'tombstoned')
#               + negative snapshot-sync check (wrong sha256 rejected with timeout & error check)
#               + positive trust-pinned peer snapshot sync (full_sync matches AppHash, Balance=350, val3 tombstoned)
#   [Phase 4/4] REAL FULL-CLUSTER TWO-BINARY VALIDATOR UPGRADE (ALL 4 ACTIVE VALIDATORS MAX_RULES=1 -> MAX_RULES=2):
#               - Governance schedules (U = cur + 20, rules_version = 2)
#               - ALL 4 active validators (val0, val1, val2, val4) running MAX_RULES=1 stop cleanly on their own at U
#                 (rc != 0, 'needs a newer binary', blockstore tip == U, zero U.snap, zero U+1 commits!)
#               - Swap ALL 4 active validators to NEW MAX_RULES=2 binary (with val4 passing --halt-height U+6)
#               - Cluster resumes seamlessly across U -> rules_version=2 (aionland_rules_version 2), advances past U+7,
#                 and val4 exits 0 at U+6 with verified (U+6).snap matching cluster's non-empty AppHash at block U+7!

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

AION_ROOT="${AION_ROOT:-../aion}"
if [ -d "$AION_ROOT" ]; then
    AION_ABS="$(cd "$AION_ROOT" && pwd -P)"
elif [ -d "/tmp/aion" ]; then
    AION_ABS="$(cd /tmp/aion && pwd -P)"
else
    AION_ABS=""
fi
AIONC="${AIONC:-$(command -v aionc || echo "${AION_ABS}/bin/aionc")}"
GNOLAND="${GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${GNOKEY:-$ROOT/bin/gnokey}"
ATTACKER="${ATTACKER:-$ROOT/bin/m2-attacker}"

for b in "$GNOLAND" "$GNOKEY" "$ATTACKER"; do
    if [ ! -x "$b" ]; then
        echo "FAIL: missing executable binary: $b" >&2
        exit 1
    fi
done

if [ ! -s "$ROOT/docs/SECURITY_AUDIT_CHECKLIST.md" ]; then
    echo "FAIL: missing docs/SECURITY_AUDIT_CHECKLIST.md" >&2
    exit 1
fi

TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/m6_rehearsal.XXXXXX")"
PIDS=()
SIGNER_PID=""
FULL_PID=""
ATK_PIDS=()

cleanup() {
    for p in "$SIGNER_PID" "$FULL_PID"; do
        if [ -n "$p" ]; then kill -9 "$p" 2>/dev/null || true; fi
    done
    for p in "${ATK_PIDS[@]:-}"; do
        if [ -n "$p" ]; then kill -9 "$p" 2>/dev/null || true; fi
    done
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

assert_hash_eq() {
    local label="$1" a="$2" b="$3"
    if [ "${#a}" -ne 64 ] || [ "${#b}" -ne 64 ] || [ "$a" != "$b" ]; then
        echo "FAIL: AppHash mismatch [$label]: a='$a' b='$b'" >&2
        exit 1
    fi
}

rpc_val_count() {
    (curl -s --max-time 2 "http://127.0.0.1:$1/validators" || true) | python3 -c 'import sys,json
try:
    d=json.load(sys.stdin); r=d.get("result",d)
    print(len(r.get("validators", [])))
except Exception:
    print(0)'
}

abci_query_val() {
    local port="$1" path="$2"
    local ep
    ep="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$path")"
    curl -s --max-time 3 "http://127.0.0.1:$port/abci_query_raw?path=$ep&data=" || true
}

query_ledger_balance() {
    local ep ed
    ep="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "vm/qeval")"
    ed="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "gno.land/r/rehearsal/ledger.Balance()")"
    (curl -s --max-time 3 "http://127.0.0.1:$1/abci_query_raw?path=$ep&data=$ed" || true) | python3 -c 'import re,sys
m=re.search(r"-?\d+", sys.stdin.read())
print(int(m.group(0)) if m else -1)'
}

block_has_val_sig() {
    local port="$1" blk_h="$2" val_addr="$3"
    (curl -s --max-time 2 "http://127.0.0.1:$port/block?height=$blk_h" || true) | python3 -c 'import sys,json
want = sys.argv[1]
try:
    d=json.load(sys.stdin); r=d.get("result",d)
    for pc in r["block"]["last_commit"]["precommits"]:
        if pc and pc.get("validator_address") == want and pc.get("signature"):
            print("1"); sys.exit(0)
except Exception:
    pass
print("0")' "$val_addr"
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
    for j in 0 1 2 3 4; do
        [ -f "$TMPDIR/val$j.log" ] && { echo "--- val$j.log ---" >&2; tail -n 15 "$TMPDIR/val$j.log" >&2 || true; }
    done
    [ -f "$TMPDIR/signer.log" ] && { echo "--- signer.log ---" >&2; tail -n 15 "$TMPDIR/signer.log" >&2 || true; }
    [ -f "$TMPDIR/full_sync.log" ] && { echo "--- full_sync.log ---" >&2; tail -n 15 "$TMPDIR/full_sync.log" >&2 || true; }
    return 1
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

echo "=== [M6 Phase 1/4] Production 4-val launch on MAX_RULES=1 (remote signer + PEX + realm + live M2-strength attack) ==="
CHAIN_ID="aion-m6-rehearsal"

# Build real MAX_RULES=1 binary (or reuse GNOLAND_MAX1 if already provided)
GNOLAND_MAX1="${GNOLAND_MAX1:-}"
MAX1_OUT="${GNOLAND_MAX1:-$TMPDIR/gnoland_max1}"
if [ ! -x "$MAX1_OUT" ]; then
    echo "  Building real MAX_RULES=1 binary for full-cluster two-binary upgrade rehearsal..."
    if [ -z "$AION_ABS" ] || [ ! -x "$AIONC" ]; then
        echo "FAIL: need AION_ROOT and aionc to build MAX_RULES=1 binary (or set GNOLAND_MAX1)" >&2
        exit 1
    fi
    mkdir -p "$TMPDIR/max1_src"
    tar -cf - aion.mod apps packages | tar -x -C "$TMPDIR/max1_src"
    sed "s#^replace aion/llm => .*#replace aion/llm => $AION_ABS/packages/llm#" "$TMPDIR/max1_src/aion.mod" > "$TMPDIR/max1_src/aion.mod.new"
    mv "$TMPDIR/max1_src/aion.mod.new" "$TMPDIR/max1_src/aion.mod"
    sed "s/^const MAX_RULES i64 = [0-9]*/const MAX_RULES i64 = 1/" "$TMPDIR/max1_src/packages/aionland/pkg/gnoland/upgrade.ao" > "$TMPDIR/max1_src/packages/aionland/pkg/gnoland/upgrade.ao.new"
    mv "$TMPDIR/max1_src/packages/aionland/pkg/gnoland/upgrade.ao.new" "$TMPDIR/max1_src/packages/aionland/pkg/gnoland/upgrade.ao"
    MAX1_CERT_FLAGS=()
    if [ -f "$ROOT/bin/.certs/ci.pub" ]; then
        MAX1_CERT_FLAGS+=(--pubkey "$ROOT/bin/.certs/ci.pub")
        for cf in "$ROOT/bin/.certs/"*.cert.json; do
            case "$(basename "$cf")" in
                al_gnoland.cert.json|al_gnoclient.cert.json|al_keyscli.cert.json|al_gnoweb_indexer.cert.json|al_gnoweb.cert.json) ;;
                *) MAX1_CERT_FLAGS+=(--dep-cert "$cf") ;;
            esac
        done
    fi
    (cd "$TMPDIR/max1_src" && "$AIONC" build ${MAX1_CERT_FLAGS[@]+"${MAX1_CERT_FLAGS[@]}"} --c-src apps/gnoland/net_sigpipe.c -o "$MAX1_OUT" apps/gnoland/main.ao) > "$TMPDIR/max1_build.log" 2>&1 || {
        echo "FAIL: MAX_RULES=1 build failed:" >&2
        tail -n 30 "$TMPDIR/max1_build.log" >&2
        exit 1
    }
    echo "  [OK] built real MAX_RULES=1 binary ($MAX1_OUT)"
fi
GNOLAND_MAX1="$MAX1_OUT"

# Generate isolated remote signer for val0 + local keys for val1..val4
"$GNOLAND" signer init --home "$TMPDIR/signer0" > "$TMPDIR/signer0.keys"
ADDR0="$(sed -n 's/.*validator_address=\([^ ]*\).*/\1/p' "$TMPDIR/signer0.keys")"
SIGNER0_NID="$(sed -n 's/.*signer_node_id=\([^ ]*\).*/\1/p' "$TMPDIR/signer0.keys")"
PUB0="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/signer0.keys")"

"$GNOLAND" secrets init --data-dir "$TMPDIR/val0/secrets" >/dev/null
"$GNOLAND" secrets show --data-dir "$TMPDIR/val0/secrets" > "$TMPDIR/val0.keys"
NID0="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val0.keys")"
rm -f "$TMPDIR/val0/secrets/priv_validator_key.json"

for i in 1 2 3 4; do
    "$GNOLAND" secrets init --data-dir "$TMPDIR/val$i/secrets" >/dev/null
    "$GNOLAND" secrets show --data-dir "$TMPDIR/val$i/secrets" > "$TMPDIR/val$i.keys"
done
PUB1="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val1.keys")"
PUB2="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val2.keys")"
PUB3="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val3.keys")"
PUB4="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val4.keys")"
NID1="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val1.keys")"
NID2="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val2.keys")"
NID3="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val3.keys")"
NID4="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val4.keys")"
ADDR3="$(sed -n 's/.*validator_address=\([^ ]*\).*/\1/p' "$TMPDIR/val3.keys")"
ADDR4="$(sed -n 's/.*validator_address=\([^ ]*\).*/\1/p' "$TMPDIR/val4.keys")"

GOV_ADDR="$("$GNOKEY" addr gov m6-gov-secret | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
USER_ADDR="$("$GNOKEY" addr user m6-user-secret | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"

GENESIS="$TMPDIR/genesis.json"
"$GNOLAND" genesis init \
    --chain-id "$CHAIN_ID" \
    --out "$GENESIS" \
    --validator "val0=${PUB0}:10" \
    --validator "val1=${PUB1}:10" \
    --validator "val2=${PUB2}:10" \
    --validator "val3=${PUB3}:10" \
    --valset-authority "$GOV_ADDR" \
    --slash-double-sign-bps 1000 \
    --genesis-bond 500000 \
    --param "upgrade/authority=$GOV_ADDR" \
    --balance "${GOV_ADDR}=500000000ugnot" \
    --balance "${USER_ADDR}=200000000ugnot" \
    --balance "${ADDR3}=1000000ugnot" >/dev/null

SIGNER_PORT="$(free_port)"
P2P0="$(free_port)"; RPC0="$(free_port)"
P2P1="$(free_port)"; RPC1="$(free_port)"
P2P2="$(free_port)"; RPC2="$(free_port)"
P2P3="$(free_port)"; RPC3="$(free_port)"
P2P4="$(free_port)"; RPC4="$(free_port)"

start_signer() {
    "$GNOLAND" signer start \
        --home "$TMPDIR/signer0" \
        --listen "127.0.0.1:$SIGNER_PORT" \
        --chain-id "$CHAIN_ID" \
        --allow-peer "$NID0" \
        >> "$TMPDIR/signer.log" 2>&1 &
    SIGNER_PID=$!
    for _ in $(seq 1 40); do
        if grep -q "AION_SIGNER.*READY" "$TMPDIR/signer.log" 2>/dev/null; then return 0; fi
        sleep 0.1
    done
    echo "FAIL: remote signer did not become ready: $(cat "$TMPDIR/signer.log")" >&2
    exit 1
}

# Current validator binary starts as OLD MAX_RULES=1, then swaps to NEW MAX_RULES=2 in Phase 4!
VAL_BIN="$GNOLAND_MAX1"

start_val() {
    local idx="$1" p2p="$2" rpc="$3" halt_h="${4:-0}"
    local peers=""
    local all_p2p=("$P2P0" "$P2P1" "$P2P2" "$P2P3" "$P2P4")
    local all_nid=("$NID0" "$NID1" "$NID2" "$NID3" "$NID4")
    local max_j=3
    if [ "$idx" = "4" ] || [ -n "${VAL4_ACTIVE:-}" ]; then max_j=4; fi
    for j in $(seq 0 "$max_j"); do
        if [ "$j" != "$idx" ]; then
            peers="${peers}${peers:+,}${all_nid[$j]}@127.0.0.1:${all_p2p[$j]}"
        fi
    done
    local extra=()
    if [ "$idx" = "0" ]; then
        extra+=(--remote-signer "${SIGNER0_NID}@127.0.0.1:${SIGNER_PORT}")
    fi
    if [ "$halt_h" -gt 0 ]; then
        extra+=(--halt-height "$halt_h")
    fi
    "$VAL_BIN" node \
        --home "$TMPDIR/val$idx" \
        --genesis "$GENESIS" \
        --moniker "val$idx" \
        --p2p-port "$p2p" \
        --rpc-port "$rpc" \
        --peers "$peers" \
        --pex=true \
        --allow-private-addrs \
        --block-ms 300 \
        --snapshot-interval 15 \
        --snapshot-keep-recent 4 \
        --retain-blocks 60 \
        ${extra[@]+"${extra[@]}"} \
        >> "$TMPDIR/val$idx.log" 2>&1 &
    PIDS[$idx]="$!"
}

start_signer
start_val 0 "$P2P0" "$RPC0"
start_val 1 "$P2P1" "$RPC1"
start_val 2 "$P2P2" "$RPC2"
start_val 3 "$P2P3" "$RPC3"

wait_height "$RPC0" 5 60
wait_height "$RPC3" 5 60

# Deploy stateful realm and run mixed MsgSend + MsgCall while M2-strength hostile m2-attacker fires live!
cat > "$TMPDIR/ledger.gno" <<'GNO'
package ledger

var total int

func Deposit(n int) int {
	total = total + n
	return total
}

func Balance() int { return total }
func Render(path string) string { return "rehearsal-ledger" }
GNO

H_ATK="$(rpc_height "$RPC0")"
"$ATTACKER" vote-flood 127.0.0.1 "$P2P0" "$CHAIN_ID" 4000 "$((H_ATK + 2))" > "$TMPDIR/atk_vf.log" 2>&1 &
ATK1=$!
"$ATTACKER" non-reader 127.0.0.1 "$P2P0" "$CHAIN_ID" 8000 > "$TMPDIR/atk_nr.log" 2>&1 &
ATK2=$!
ATK_PIDS=("$ATK1" "$ATK2")

tx_broadcast_wait "$RPC0" "bank send" send --remote "127.0.0.1:$RPC0" --broadcast m6-gov-secret "$CHAIN_ID" "$USER_ADDR" 50000ugnot
tx_broadcast_wait "$RPC0" "deploy ledger" addpkg --remote "127.0.0.1:$RPC0" --broadcast m6-user-secret "$CHAIN_ID" gno.land/r/rehearsal/ledger "$TMPDIR/ledger.gno"
tx_broadcast_wait "$RPC0" "Deposit(100)" call --remote "127.0.0.1:$RPC0" --broadcast m6-user-secret "$CHAIN_ID" gno.land/r/rehearsal/ledger Deposit 100
tx_broadcast_wait "$RPC0" "Deposit(250)" call --remote "127.0.0.1:$RPC0" --broadcast m6-user-secret "$CHAIN_ID" gno.land/r/rehearsal/ledger Deposit 250

# Verify both attackers ACTUALLY logged in over SecretConnection and executed!
for alog in "$TMPDIR/atk_vf.log" "$TMPDIR/atk_nr.log"; do
    for _ in $(seq 1 40); do
        if grep -q "ATTACKER_LOGGED_IN" "$alog" 2>/dev/null; then break; fi
        sleep 0.1
    done
    grep -q "ATTACKER_LOGGED_IN" "$alog" || {
        echo "FAIL: attacker did not log in ($alog): $(cat "$alog" 2>/dev/null)" >&2
        exit 1
    }
done
kill -9 "$ATK1" "$ATK2" 2>/dev/null || true
wait "$ATK1" 2>/dev/null || true
wait "$ATK2" 2>/dev/null || true
ATK_PIDS=()

BAL0="$(query_ledger_balance "$RPC0")"
if [ "$BAL0" != "350" ]; then
    echo "FAIL: expected ledger Balance()=350 on val0, got $BAL0" >&2
    exit 1
fi
H_P1="$(rpc_height "$RPC0")"
wait_height "$RPC1" "$H_P1" 45
wait_height "$RPC2" "$H_P1" 45
wait_height "$RPC3" "$H_P1" 45
AH0="$(rpc_apphash_at "$RPC0" "$H_P1")"
for p in "$RPC1" "$RPC2" "$RPC3"; do
    assert_hash_eq "Phase 1 val0 vs peer:$p @H=$H_P1" "$AH0" "$(rpc_apphash_at "$p" "$H_P1")"
done
V0_SIGS=0
for h in $((H_P1 - 2)) $((H_P1 - 1)) "$H_P1"; do
    [ "$(block_has_val_sig "$RPC1" "$h" "$ADDR0")" = "1" ] && V0_SIGS=$((V0_SIGS + 1))
done
if [ "$V0_SIGS" -lt 2 ]; then
    echo "FAIL: val0 remote signer did not sign commits in Phase 1 (seen=$V0_SIGS/3)" >&2
    exit 1
fi
echo "  [OK] Phase 1 passed: 4 vals (MAX_RULES=1) synced at H=$H_P1, remote signer active ($V0_SIGS/3), Balance=350, M2-strength attack survived!"

echo "=== [M6 Phase 2/4] Non-overlapping rolling faults + Total Quorum Loss & Recovery ==="
# 2a. kill -9 remote signer0 -> val0 stays alive -> restart signer0 -> val0 sig returns
kill -9 "$SIGNER_PID" 2>/dev/null || true
wait "$SIGNER_PID" 2>/dev/null || true
SIGNER_PID=""
H_SD="$(rpc_height "$RPC1")"
wait_height "$RPC1" "$((H_SD + 3))" 45
if ! kill -0 "${PIDS[0]}" 2>/dev/null; then
    echo "FAIL: val0 crashed when signer0 was kill -9'd" >&2
    exit 1
fi
start_signer
H_SU="$(rpc_height "$RPC1")"
wait_height "$RPC1" "$((H_SU + 5))" 45
SIGS_BACK=0
for h in $((H_SU + 2)) $((H_SU + 3)) $((H_SU + 4)) $((H_SU + 5)); do
    [ "$(block_has_val_sig "$RPC1" "$h" "$ADDR0")" = "1" ] && SIGS_BACK=$((SIGS_BACK + 1))
done
if [ "$SIGS_BACK" -lt 2 ]; then
    echo "FAIL: val0 sig did not return after signer0 restart (seen=$SIGS_BACK/4)" >&2
    exit 1
fi

# 2b. kill -9 val1 -> wait 4 blocks -> restart val1 -> catches up with identical non-empty AppHash
kill -9 "${PIDS[1]}" 2>/dev/null || true
wait "${PIDS[1]}" 2>/dev/null || true
H_K1="$(rpc_height "$RPC0")"
wait_height "$RPC0" "$((H_K1 + 4))" 45
start_val 1 "$P2P1" "$RPC1"
H_R1="$(rpc_height "$RPC0")"
CHK_H="$((H_R1 + 2))"
wait_height "$RPC1" "$CHK_H" 45
wait_height "$RPC0" "$CHK_H" 45
assert_hash_eq "Phase 2b val1 kill-9 recovery @H=$CHK_H" "$(rpc_apphash_at "$RPC0" "$CHK_H")" "$(rpc_apphash_at "$RPC1" "$CHK_H")"

# 2c. Total Quorum Loss: stop BOTH val2 & val3 (only 2/4 online = 50% < 2/3) -> verify height > 0 stalls -> restart -> resumes!
kill -TERM "${PIDS[2]}" "${PIDS[3]}" 2>/dev/null || true
wait "${PIDS[2]}" 2>/dev/null || true
wait "${PIDS[3]}" 2>/dev/null || true
sleep 1.0
H_STALL_A="$(rpc_height "$RPC0")"
sleep 3.0
H_STALL_B="$(rpc_height "$RPC0")"
if [ "$H_STALL_A" -le 0 ] || [ "$H_STALL_B" -lt "$H_STALL_A" ] || [ "$H_STALL_B" -gt "$((H_STALL_A + 1))" ]; then
    echo "FAIL: invalid quorum-loss observation (H_STALL_A=$H_STALL_A -> H_STALL_B=$H_STALL_B; expected >0 and stalled)" >&2
    exit 1
fi
start_val 2 "$P2P2" "$RPC2"
start_val 3 "$P2P3" "$RPC3"
wait_height "$RPC0" "$((H_STALL_B + 4))" 60
wait_height "$RPC2" "$((H_STALL_B + 4))" 60
wait_height "$RPC3" "$((H_STALL_B + 4))" 60
echo "  [OK] Phase 2 passed: signer kill-9 ($SIGS_BACK/4 sigs back), val1 kill-9 recovery, & 2/4 total quorum loss (stalled at $H_STALL_A->$H_STALL_B) -> clean resume!"

echo "=== [M6 Phase 3/4] Live Valset Add (val4) + Double-Sign Slash (val3) + Negative & Positive Snapshot Sync ==="
# 3a. Governance adds val4 (power=10) + starts val4 (still on MAX_RULES=1!)
VAL4_ACTIVE=1
tx_broadcast_wait "$RPC0" "add val4" update-validator --remote "127.0.0.1:$RPC0" --broadcast m6-gov-secret "$CHAIN_ID" "$PUB4" 10 500000
H_V4="$(rpc_height "$RPC0")"
wait_height "$RPC0" "$((H_V4 + 3))" 45
if [ "$(rpc_val_count "$RPC0")" != "5" ]; then
    echo "FAIL: expected 5 validators after adding val4, got $(rpc_val_count "$RPC0")" >&2
    exit 1
fi
start_val 4 "$P2P4" "$RPC4"
wait_height "$RPC4" "$((H_V4 + 4))" 60

# 3b. Inject late-vote double-sign on val3 -> verify tombstone + 10% slash (150000ugnot) + re-add refused with 'tombstoned'!
H_EV_CUR="$(rpc_height "$RPC0")"
EV_H="$((H_EV_CUR - 2))"
"$ATTACKER" equivocate 127.0.0.1 "$P2P0" "$CHAIN_ID" "$EV_H" "$TMPDIR/val3/secrets/priv_validator_key.json" 3

SLASHED_OK=0
for _ in $(seq 1 60); do
    V3_INFO="$(abci_query_val "$RPC0" "valset/info/$ADDR3")"
    if echo "$V3_INFO" | grep -q '"tombstoned":true' && [ "$(rpc_val_count "$RPC0")" = "4" ]; then
        SLASHED_OK=1
        break
    fi
    sleep 0.4
done
if [ "$SLASHED_OK" != "1" ]; then
    echo "FAIL: val3 was not tombstoned after double-sign (info=$V3_INFO vals=$(rpc_val_count "$RPC0"))" >&2
    exit 1
fi
echo "$V3_INFO" | grep -q '"power":0' && echo "$V3_INFO" | grep -q '"slashed":150000' || {
    echo "FAIL: unexpected val3 10% slash accounting (want slashed:150000): $V3_INFO" >&2
    exit 1
}
if "$GNOKEY" maketx update-validator --remote "127.0.0.1:$RPC0" --broadcast m6-gov-secret "$CHAIN_ID" "$PUB3" 10 0 > "$TMPDIR/readd3.log" 2>&1; then
    echo "FAIL: tombstoned val3 re-add should have been refused!" >&2
    exit 1
fi
grep -qi "tombstoned" "$TMPDIR/readd3.log" || {
    echo "FAIL: re-add refusal missing 'tombstoned' reason: $(cat "$TMPDIR/readd3.log")" >&2
    exit 1
}
# Stop tombstoned val3 cleanly (it has power=0) so the active 4-val set is cleanly val0, val1, val2, val4
kill -TERM "${PIDS[3]}" 2>/dev/null || true
wait "${PIDS[3]}" 2>/dev/null || true
PIDS[3]=""

# 3c. Wait for a fresh post-slash snapshot on val0 (snapshot-interval=15)
H_POST_SLASH="$(rpc_height "$RPC0")"
NEXT_SNAP_H="$(( ((H_POST_SLASH / 15) + 1) * 15 ))"
wait_height "$RPC0" "$((NEXT_SNAP_H + 3))" 90

SNAP_META="$( (curl -s --max-time 3 "http://127.0.0.1:$RPC0/snapshots/list" || true) | head -n 1 )"
SNAP_H="$(echo "$SNAP_META" | awk '{print $1}')"
SNAP_SHA="$(echo "$SNAP_META" | awk '{print $2}')"
if [ -z "$SNAP_H" ] || [ "$SNAP_H" -lt "$NEXT_SNAP_H" ] || [ "${#SNAP_SHA}" -ne 64 ]; then
    echo "FAIL: unexpected snapshot metadata: $SNAP_META (want >= $NEXT_SNAP_H)" >&2
    exit 1
fi

# 3d. Negative snapshot-sync test with bounded timeout: WRONG --trust-snapshot-sha256 MUST fail closed with hash error!
BAD_SHA="ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
if [ "$SNAP_SHA" = "$BAD_SHA" ]; then BAD_SHA="0000000000000000000000000000000000000000000000000000000000000000"; fi
"$GNOLAND" node --full-node --home "$TMPDIR/bad_snap_full" --genesis "$GENESIS" \
    --p2p-port "$(free_port)" --rpc-port "$(free_port)" \
    --peers "${NID0}@127.0.0.1:${P2P0}" \
    --snapshot-sync --trust-snapshot-sha256 "$BAD_SHA" --snapshot-rpc "http://127.0.0.1:$RPC0" \
    > "$TMPDIR/bad_snap.log" 2>&1 &
BAD_SNAP_PID=$!
for _ in $(seq 1 60); do
    kill -0 "$BAD_SNAP_PID" 2>/dev/null || break
    sleep 0.25
done
if kill -0 "$BAD_SNAP_PID" 2>/dev/null; then
    kill -9 "$BAD_SNAP_PID" 2>/dev/null || true
    echo "FAIL: bad-hash --snapshot-sync node hung instead of failing closed!" >&2
    exit 1
fi
BAD_RC=0
wait "$BAD_SNAP_PID" || BAD_RC=$?
if [ "$BAD_RC" -eq 0 ] || ! grep -q "matching --trust-snapshot-sha256 $BAD_SHA" "$TMPDIR/bad_snap.log"; then
    echo "FAIL: expected exact --trust-snapshot-sha256 refusal (rc=$BAD_RC): $(cat "$TMPDIR/bad_snap.log")" >&2
    exit 1
fi

# 3e. Positive trust-pinned peer snapshot sync: joins at SNAP_H, matches non-empty AppHash, Balance=350, and val3 tombstoned!
FULL_P2P="$(free_port)"; FULL_RPC="$(free_port)"
"$GNOLAND" node --full-node --home "$TMPDIR/full_sync" --genesis "$GENESIS" \
    --moniker "full_sync" \
    --p2p-port "$FULL_P2P" --rpc-port "$FULL_RPC" \
    --peers "${NID0}@127.0.0.1:${P2P0},${NID1}@127.0.0.1:${P2P1}" \
    --snapshot-sync --trust-snapshot-sha256 "$SNAP_SHA" --snapshot-rpc "http://127.0.0.1:$RPC0" \
    --block-ms 300 > "$TMPDIR/full_sync.log" 2>&1 &
FULL_PID=$!

H_FS_TGT="$(( $(rpc_height "$RPC0") + 3 ))"
wait_height "$FULL_RPC" "$H_FS_TGT" 60
wait_height "$RPC0" "$H_FS_TGT" 60
grep -q "\[snapshot-sync\] joined at height $SNAP_H sha256=$SNAP_SHA" "$TMPDIR/full_sync.log" || {
    echo "FAIL: missing snapshot-sync confirmation in full_sync.log" >&2
    exit 1
}
assert_hash_eq "Phase 3e full_sync vs val0 @H=$H_FS_TGT" "$(rpc_apphash_at "$FULL_RPC" "$H_FS_TGT")" "$(rpc_apphash_at "$RPC0" "$H_FS_TGT")"
if [ "$(query_ledger_balance "$FULL_RPC")" != "350" ]; then
    echo "FAIL: full_sync Balance() != 350" >&2
    exit 1
fi
FS_V3="$(abci_query_val "$FULL_RPC" "valset/info/$ADDR3")"
echo "$FS_V3" | grep -q '"tombstoned":true' || {
    echo "FAIL: full_sync did not preserve val3 tombstoned state: $FS_V3" >&2
    exit 1
}
kill -TERM "$FULL_PID" 2>/dev/null || true
wait "$FULL_PID" 2>/dev/null || true
FULL_PID=""
echo "  [OK] Phase 3 passed: val4 added, val3 tombstoned & 10% slashed (150000ugnot), wrong sha256 rejected, full_sync verified at H=$SNAP_H!"

echo "=== [M6 Phase 4/4] REAL FULL-CLUSTER TWO-BINARY VALIDATOR UPGRADE (ALL 4 VALS: MAX_RULES=1 -> MAX_RULES=2) + --halt-height ==="
# Schedule coordinated upgrade (U = cur + 20, rules_version = 2) on the live MAX_RULES=1 4-validator cluster!
H_SCHED_BASE="$(rpc_height "$RPC0")"
UPG_H="$((H_SCHED_BASE + 20))"
tx_broadcast_wait "$RPC0" "schedule-upgrade ($UPG_H, v2)" schedule-upgrade --remote "127.0.0.1:$RPC0" --broadcast m6-gov-secret "$CHAIN_ID" "$UPG_H" 2
echo "  Scheduled coordinated upgrade to rules_version=2 at U=$UPG_H (cur=$H_SCHED_BASE) across all 4 MAX_RULES=1 validators"

# Wait for ALL 4 active MAX_RULES=1 validators (val0, val1, val2, val4) to stop cleanly on their own at exact height U!
for idx in 0 1 2 4; do
    vpid="${PIDS[$idx]}"
    for _ in $(seq 1 240); do
        kill -0 "$vpid" 2>/dev/null || break
        sleep 0.25
    done
    if kill -0 "$vpid" 2>/dev/null; then
        echo "FAIL: MAX_RULES=1 validator val$idx did not stop at scheduled upgrade height $UPG_H!" >&2
        tail -n 25 "$TMPDIR/val$idx.log" >&2
        exit 1
    fi
    vrc=0
    wait "$vpid" || vrc=$?
    PIDS[$idx]=""
    if [ "$vrc" -eq 0 ]; then
        echo "FAIL: MAX_RULES=1 validator val$idx exited 0 at unsupported upgrade height $UPG_H!" >&2
        exit 1
    fi
    grep -q "upgrade to rules_version 2 at height $UPG_H needs a newer binary" "$TMPDIR/val$idx.log" || {
        echo "FAIL: val$idx missing needs-newer-binary message:" >&2
        tail -n 20 "$TMPDIR/val$idx.log" >&2
        exit 1
    }
    if [ -f "$TMPDIR/val$idx/snapshots/${UPG_H}.snap" ]; then
        echo "FAIL: MAX_RULES=1 val$idx wrote a snapshot at unsupported height $UPG_H!" >&2
        exit 1
    fi
    vtip="$(python3 - "$TMPDIR/val$idx" <<'PY'
import os, struct, sys
d = sys.argv[1]
root = os.path.join(d, "blockstore.db")
cur_p = root + ".CURRENT"
if os.path.isfile(cur_p):
    gen = int(open(cur_p).read().strip())
    pref = f"{root}.g{gen}" if gen >= 1 else root
else:
    pref = root
idx_p = pref + ".idx"
base_p = pref + ".base"
base_h = int(open(base_p).read().strip()) if os.path.isfile(base_p) else 1
raw = open(idx_p, "rb").read()
assert len(raw) >= 24 and len(raw) % 24 == 0, f"bad idx size {len(raw)} for {idx_p}"
tip_from_cnt = base_h + (len(raw) // 24) - 1
tip_from_rec = struct.unpack(">Q", raw[-24:-16])[0]
assert tip_from_cnt == tip_from_rec, f"tip mismatch cnt={tip_from_cnt} rec={tip_from_rec}"
print(tip_from_rec)
PY
)"
    if [ "$vtip" -ne "$UPG_H" ]; then
        echo "FAIL: MAX_RULES=1 val$idx blockstore tip=$vtip, want exact $UPG_H!" >&2
        exit 1
    fi
done
echo "  [OK] ALL 4 active MAX_RULES=1 validators stopped cleanly at exact tip=$UPG_H (rc!=0, zero U.snap, zero U+1 commits)!"

# Swap ALL 4 active validators to the NEW MAX_RULES=2 binary ($GNOLAND), with val4 passing --halt-height (U+6)!
VAL_BIN="$GNOLAND"
HALT_H="$((UPG_H + 6))"
start_val 0 "$P2P0" "$RPC0"
start_val 1 "$P2P1" "$RPC1"
start_val 2 "$P2P2" "$RPC2"
start_val 4 "$P2P4" "$RPC4" "$HALT_H"

# Wait for upgraded cluster to cross U -> rules_version=2 and commit HALT_H + 1 (whose header holds AppHash AFTER HALT_H)!
wait_height "$RPC0" "$((HALT_H + 1))" 90
wait_height "$RPC1" "$((HALT_H + 1))" 60
wait_height "$RPC2" "$((HALT_H + 1))" 60

curl -s "http://127.0.0.1:$RPC0/metrics" | grep -q "^aionland_rules_version 2$" || {
    echo "FAIL: upgraded cluster did not transition to aionland_rules_version 2 after U=$UPG_H" >&2
    exit 1
}

# Wait for val4 (--halt-height HALT_H) to exit cleanly with rc=0!
V4_PID="${PIDS[4]}"
for _ in $(seq 1 120); do
    kill -0 "$V4_PID" 2>/dev/null || break
    sleep 0.25
done
if kill -0 "$V4_PID" 2>/dev/null; then
    echo "FAIL: upgraded val4 did not exit at --halt-height $HALT_H!" >&2
    tail -n 25 "$TMPDIR/val4.log" >&2
    exit 1
fi
V4_RC=0
wait "$V4_PID" || V4_RC=$?
PIDS[4]=""
if [ "$V4_RC" -ne 0 ]; then
    echo "FAIL: upgraded val4 exited $V4_RC at --halt-height $HALT_H (expected 0):" >&2
    tail -n 25 "$TMPDIR/val4.log" >&2
    exit 1
fi
if [ ! -f "$TMPDIR/val4/snapshots/${HALT_H}.snap" ]; then
    echo "FAIL: missing halt snapshot ${HALT_H}.snap on val4" >&2
    exit 1
fi

# Verify val4's halt snapshot at HALT_H matches the cluster's NON-EMPTY AppHash in block (HALT_H + 1)!
SNAP_V2_VER="$("$GNOLAND" snapshot verify "$TMPDIR/val4/snapshots/${HALT_H}.snap")"
SNAP_AH="$(echo "$SNAP_V2_VER" | sed -n 's/.*app_hash=\([0-9a-fA-F]\{64\}\).*/\1/p' | tr '[:upper:]' '[:lower:]')"
CLUSTER_AH_AFTER_HALT="$(rpc_apphash_at "$RPC0" "$((HALT_H + 1))")"
echo "$SNAP_V2_VER" | grep -q "snapshot_ok height=$HALT_H rules=2 " || {
    echo "FAIL: val4 halt snapshot verify failed: $SNAP_V2_VER" >&2
    exit 1
}
assert_hash_eq "Phase 4 val4 ${HALT_H}.snap vs cluster block $((HALT_H + 1))" "$SNAP_AH" "$CLUSTER_AH_AFTER_HALT"
echo "  [OK] Phase 4 passed: ALL 4 validators upgraded MAX_RULES=1 -> MAX_RULES=2 at U=$UPG_H, rules_version=2 live, val4 halted cleanly at $HALT_H with verified AppHash=$SNAP_AH!"

echo "M6_LAUNCH_REHEARSAL_PASS"
