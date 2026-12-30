#!/usr/bin/env bash
set -euo pipefail

# M5 Verification Gate: Production Operations
#   [1/5] flock(2) Home Directory Lock (duplicate node fails closed with exit 75 + lock msg on DIFFERENT ports; kill -9 releases cleanly)
#   [2/5] Remote Signer fail-closed guards (missing state refused, unauthorized peer rejected, --priv-val-key + --remote-signer refused)
#   [3/5] Live 4-val cluster where val0 has ZERO local priv_validator_key.json and signs exclusively via authenticated SecretConnection remote signer:
#         verifies val0's exact signature APPEARS in commits -> DISAPPEARS when signer is kill -9'd -> RETURNS when signer restarts -> survives val0 restart!
#   [4/5] Unit tests for remote signer state machine (idempotent t2->t1 retry, double-sign refusal, corrupt state, height jump cap)
#   [5/5] Deployment templates & deploy/alerts.yml YAML + live /metrics cross-check

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

AION_ROOT="${AION_ROOT:-../aion}"
if [ -z "${AIONC:-}" ]; then
    if [ -x "$AION_ROOT/bin/aionc" ]; then
        AIONC="$AION_ROOT/bin/aionc"
    elif command -v aionc >/dev/null 2>&1; then
        AIONC="$(command -v aionc)"
    else
        AIONC="/tmp/aion/bin/aionc"
    fi
fi
GNOLAND="${GNOLAND:-$ROOT/bin/gnoland}"

if [ ! -x "$GNOLAND" ]; then
    echo "missing binary: $GNOLAND" >&2
    exit 1
fi

TMPDIR="$(mktemp -d -t m5_prod_ops.XXXXXX)"
PIDS=()
SIGNER_PID=""
cleanup() {
    if [ -n "$SIGNER_PID" ]; then kill -9 "$SIGNER_PID" 2>/dev/null || true; fi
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
 d=json.load(sys.stdin)
 r=d.get("result",d)
 print(int(r["sync_info"]["latest_block_height"]))
except Exception:
 print(0)'
}

wait_height() {
    local port="$1" target="$2" secs="${3:-45}"
    local i=0
    while [ "$i" -lt "$((secs * 4))" ]; do
        local h
        h="$(rpc_height "$port")"
        if [ "$h" -ge "$target" ]; then return 0; fi
        sleep 0.25
        i=$((i + 1))
    done
    echo "TIMEOUT waiting for port $port height >= $target (got $(rpc_height "$port"))" >&2
    for j in 0 1 2 3; do
        echo "--- val$j.log ---" >&2
        tail -n 15 "$TMPDIR/val$j.log" >&2 || true
    done
    echo "--- signer.log ---" >&2
    tail -n 15 "$TMPDIR/signer.log" >&2 || true
    return 1
}

# Checks whether validator address $3 signed the LastCommit stored inside block $2 on RPC port $1
block_has_val_sig() {
    local port="$1" blk_h="$2" val_addr="$3"
    (curl -s --max-time 2 "http://127.0.0.1:$port/block?height=$blk_h" || true) | python3 -c 'import sys, json
want = sys.argv[1]
try:
    d = json.load(sys.stdin)
    r = d.get("result", d)
    pcs = r["block"]["last_commit"]["precommits"]
    for pc in pcs:
        if pc and pc.get("validator_address") == want and pc.get("signature"):
            print("1")
            sys.exit(0)
except Exception:
    pass
print("0")' "$val_addr"
}

echo "=== [M5 1/5] flock(2) Home Directory Lock (different ports, exact lock error & exit 75, kill -9 release) ==="
CHAIN_ID="aion-m5-ops"

# Initialize isolated signer for val0, and standard local keys for val1..val3
"$GNOLAND" signer init --home "$TMPDIR/signer0" > "$TMPDIR/signer0.keys"
VAL0_ADDR="$(sed -n 's/.*validator_address=\([^ ]*\).*/\1/p' "$TMPDIR/signer0.keys")"
SIGNER0_NID="$(sed -n 's/.*signer_node_id=\([^ ]*\).*/\1/p' "$TMPDIR/signer0.keys")"
PUB0="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/signer0.keys")"

# Verify owner-only 0600 permissions on signer secret key files
for kf in "$TMPDIR/signer0/secrets/priv_validator_key.json" "$TMPDIR/signer0/secrets/signer_node_key.json"; do
    python3 -c 'import os, sys
mode = os.stat(sys.argv[1]).st_mode & 0o777
assert mode == 0o600, f"expected 0600 on {sys.argv[1]}, got {oct(mode)}"' "$kf"
done

# Verify `signer init --force` NEVER destroys an existing validator key or signing state!
ORIG_PVK_SHA="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$TMPDIR/signer0/secrets/priv_validator_key.json")"
if "$GNOLAND" signer init --home "$TMPDIR/signer0" --force > "$TMPDIR/force_init.log" 2>&1; then
    echo "FAIL: signer init --force should have refused to overwrite existing validator key/state" >&2
    exit 1
fi
NEW_PVK_SHA="$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$TMPDIR/signer0/secrets/priv_validator_key.json")"
if [ "$ORIG_PVK_SHA" != "$NEW_PVK_SHA" ]; then
    echo "FAIL: signer init --force modified priv_validator_key.json!" >&2
    exit 1
fi

# Verify documented safe migration sequence (signer init on empty dir -> mv local key + legacy state -> signer show & start)
"$GNOLAND" secrets init --data-dir "$TMPDIR/mig_old/secrets" >/dev/null
MIG_OLD_ADDR="$("$GNOLAND" secrets show --data-dir "$TMPDIR/mig_old/secrets" | sed -n 's/.*validator_address=\([^ ]*\).*/\1/p')"
"$GNOLAND" signer init --home "$TMPDIR/mig_signer" >/dev/null
mv "$TMPDIR/mig_old/secrets/priv_validator_key.json" "$TMPDIR/mig_signer/secrets/priv_validator_key.json"
chmod 0600 "$TMPDIR/mig_signer/secrets/priv_validator_key.json"
printf '{"height":5,"round":0,"step":3,"sig_hex":"%0128d","signbytes_hex":"aabbcc"}\n' 0 > "$TMPDIR/mig_signer/data/priv_validator_state.json"
MIG_SHOW_ADDR="$("$GNOLAND" signer show --home "$TMPDIR/mig_signer" | sed -n 's/.*validator_address=\([^ ]*\).*/\1/p')"
if [ "$MIG_SHOW_ADDR" != "$MIG_OLD_ADDR" ]; then
    echo "FAIL: migrated signer show address mismatch: got=$MIG_SHOW_ADDR want=$MIG_OLD_ADDR" >&2
    exit 1
fi
MIG_PORT="$(free_port)"
"$GNOLAND" signer start --home "$TMPDIR/mig_signer" --listen "127.0.0.1:$MIG_PORT" --chain-id "$CHAIN_ID" --allow-peer "$MIG_OLD_ADDR" > "$TMPDIR/mig_signer.log" 2>&1 &
MIG_PID=$!
MIG_OK=0
for _ in $(seq 1 40); do
    if grep -q "AION_SIGNER.*READY.*hrs=5/0/3" "$TMPDIR/mig_signer.log" 2>/dev/null; then MIG_OK=1; break; fi
    sleep 0.1
done
kill -9 "$MIG_PID" 2>/dev/null || true
wait "$MIG_PID" 2>/dev/null || true
if [ "$MIG_OK" != "1" ]; then
    echo "FAIL: migrated signer did not start cleanly at hrs=5/0/3: $(cat "$TMPDIR/mig_signer.log")" >&2
    exit 1
fi

# Initialize val0 P2P node_key ONLY (delete local priv_validator_key.json completely!)
"$GNOLAND" secrets init --data-dir "$TMPDIR/val0/secrets" >/dev/null
"$GNOLAND" secrets show --data-dir "$TMPDIR/val0/secrets" > "$TMPDIR/val0.keys"
NID0="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val0.keys")"
rm -f "$TMPDIR/val0/secrets/priv_validator_key.json"

for i in 1 2 3; do
    "$GNOLAND" secrets init --data-dir "$TMPDIR/val$i/secrets" >/dev/null
    "$GNOLAND" secrets show --data-dir "$TMPDIR/val$i/secrets" > "$TMPDIR/val$i.keys"
done
PUB1="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val1.keys")"
PUB2="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val2.keys")"
PUB3="$(sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p' "$TMPDIR/val3.keys")"
NID1="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val1.keys")"
NID2="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val2.keys")"
NID3="$(sed -n 's/.*node_id=\([^ ]*\).*/\1/p' "$TMPDIR/val3.keys")"

GENESIS="$TMPDIR/genesis.json"
"$GNOLAND" genesis init \
    --chain-id "$CHAIN_ID" \
    --out "$GENESIS" \
    --validator "val0=${PUB0}:10" \
    --validator "val1=${PUB1}:10" \
    --validator "val2=${PUB2}:10" \
    --validator "val3=${PUB3}:10" >/dev/null

# Start a solo test node on $TMPDIR/locktest, then try starting a SECOND node on DIFFERENT ports!
"$GNOLAND" secrets init --data-dir "$TMPDIR/locktest/secrets" >/dev/null
LP1="$(free_port)"; LR1="$(free_port)"
LP2="$(free_port)"; LR2="$(free_port)"
"$GNOLAND" node --home "$TMPDIR/locktest" --genesis "$GENESIS" --full-node \
    --p2p-port "$LP1" --rpc-port "$LR1" --block-ms 300 > "$TMPDIR/lock1.log" 2>&1 &
LOCK_PID=$!
sleep 0.6

set +e
DUP_OUT="$("$GNOLAND" node --home "$TMPDIR/locktest" --genesis "$GENESIS" --full-node \
    --p2p-port "$LP2" --rpc-port "$LR2" --block-ms 300 2>&1)"
DUP_RC=$?
set -e
if [ "$DUP_RC" -ne 75 ] || ! echo "$DUP_OUT" | grep -qi "already locked"; then
    kill -9 "$LOCK_PID" 2>/dev/null || true
    echo "FAIL: duplicate node on same home expected rc=75 + 'already locked', got rc=$DUP_RC out=$DUP_OUT" >&2
    exit 1
fi
kill -9 "$LOCK_PID" 2>/dev/null || true
wait "$LOCK_PID" 2>/dev/null || true
sleep 0.2
# After kill -9, kernel releases flock(2) automatically so restart MUST succeed!
"$GNOLAND" node --home "$TMPDIR/locktest" --genesis "$GENESIS" --full-node \
    --p2p-port "$LP2" --rpc-port "$LR2" --block-ms 300 > "$TMPDIR/lock2.log" 2>&1 &
LOCK_PID2=$!
sleep 0.5
if ! kill -0 "$LOCK_PID2" 2>/dev/null; then
    echo "FAIL: restart after kill -9 failed to acquire flock(2): $(cat "$TMPDIR/lock2.log")" >&2
    exit 1
fi
kill -TERM "$LOCK_PID2" 2>/dev/null || true
wait "$LOCK_PID2" 2>/dev/null || true
echo "  [OK] flock(2) rejected second node on different ports (rc=75) and released cleanly after kill -9!"

echo "=== [M5 2/5] Remote Signer fail-closed guards (missing state, unauthorized peer, mutual exclusion) ==="
SIGNER_PORT="$(free_port)"

# Missing state file MUST fail closed!
mkdir -p "$TMPDIR/bad_signer/secrets"
cp "$TMPDIR/signer0/secrets/priv_validator_key.json" "$TMPDIR/bad_signer/secrets/"
cp "$TMPDIR/signer0/secrets/signer_node_key.json" "$TMPDIR/bad_signer/secrets/"
if "$GNOLAND" signer start --home "$TMPDIR/bad_signer" --listen "127.0.0.1:$SIGNER_PORT" \
    --chain-id "$CHAIN_ID" --allow-peer "$NID0" > "$TMPDIR/bad_signer.log" 2>&1; then
    echo "FAIL: signer start with missing priv_validator_state.json should have failed closed" >&2
    exit 1
fi
grep -qi "missing signer state file" "$TMPDIR/bad_signer.log" || {
    echo "FAIL: unexpected missing-state error: $(cat "$TMPDIR/bad_signer.log")" >&2
    exit 1
}

# Mutual exclusion: --priv-val-key + --remote-signer MUST fail closed!
if "$GNOLAND" node --home "$TMPDIR/val1" --genesis "$GENESIS" \
    --priv-val-key "$TMPDIR/val1/secrets/priv_validator_key.json" \
    --remote-signer "${SIGNER0_NID}@127.0.0.1:${SIGNER_PORT}" \
    --p2p-port "$(free_port)" > "$TMPDIR/mutex.log" 2>&1; then
    echo "FAIL: --priv-val-key + --remote-signer should have failed closed" >&2
    exit 1
fi

# Start real remote signer for val0 ONLY allowing NID0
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
start_signer

# Unauthorized validator (val1 with NID1 != NID0) attempting to use signer0 MUST fail!
if "$GNOLAND" node --home "$TMPDIR/val1" --genesis "$GENESIS" \
    --remote-signer "${SIGNER0_NID}@127.0.0.1:${SIGNER_PORT}" \
    --p2p-port "$(free_port)" > "$TMPDIR/unauth_signer.log" 2>&1; then
    echo "FAIL: unauthorized peer val1 should have been rejected by remote signer" >&2
    exit 1
fi
grep -q "REJECT unauthorized peer=$NID1" "$TMPDIR/signer.log" || {
    echo "FAIL: signer did not log unauthorized peer rejection: $(cat "$TMPDIR/signer.log")" >&2
    exit 1
}
echo "  [OK] missing state refused, mutual exclusion enforced, unauthorized peer rejected by SecretConnection!"

echo "=== [M5 3/5] Live 4-val cluster with val0 signing exclusively via remote signer (kill -9 signer & val0 restart) ==="
P2P0="$(free_port)"; RPC0="$(free_port)"
P2P1="$(free_port)"; RPC1="$(free_port)"
P2P2="$(free_port)"; RPC2="$(free_port)"
P2P3="$(free_port)"; RPC3="$(free_port)"

start_val() {
    local idx="$1" p2p="$2" rpc="$3"
    local peers=""
    local all_p2p=("$P2P0" "$P2P1" "$P2P2" "$P2P3")
    local all_nid=("$NID0" "$NID1" "$NID2" "$NID3")
    for j in 0 1 2 3; do
        if [ "$j" != "$idx" ]; then
            peers="${peers}${peers:+,}${all_nid[$j]}@127.0.0.1:${all_p2p[$j]}"
        fi
    done
    local extra=()
    if [ "$idx" = "0" ]; then
        extra=(--remote-signer "${SIGNER0_NID}@127.0.0.1:${SIGNER_PORT}")
    fi
    "$GNOLAND" node \
        --home "$TMPDIR/val$idx" \
        --genesis "$GENESIS" \
        --moniker "val$idx" \
        --p2p-port "$p2p" \
        --rpc-port "$rpc" \
        --peers "$peers" \
        --block-ms 300 \
        --snapshot-interval 10 \
        ${extra[@]+"${extra[@]}"} \
        >> "$TMPDIR/val$idx.log" 2>&1 &
    PIDS[$idx]="$!"
}

start_val 0 "$P2P0" "$RPC0"
start_val 1 "$P2P1" "$RPC1"
start_val 2 "$P2P2" "$RPC2"
start_val 3 "$P2P3" "$RPC3"

wait_height "$RPC0" 6 45

# Assert val0's ACTUAL signature appears in recent commits (check heights 3..6)!
SEEN_BEFORE=0
for h in 3 4 5 6; do
    if [ "$(block_has_val_sig "$RPC1" "$h" "$VAL0_ADDR")" = "1" ]; then
        SEEN_BEFORE=$((SEEN_BEFORE + 1))
    fi
done
if [ "$SEEN_BEFORE" -lt 2 ]; then
    echo "FAIL: val0 remote-signer signature did not appear in commits 3..6 (seen=$SEEN_BEFORE) want=$VAL0_ADDR" >&2
    echo "--- /block?height=3 ---" >&2
    curl -s "http://127.0.0.1:$RPC1/block?height=3" | head -c 1200 >&2; echo "" >&2
    exit 1
fi
echo "  [OK] val0 remote-signer signature verified in $SEEN_BEFORE/4 commits (NO local priv_validator_key.json!)"

# kill -9 the remote signer! Verify val0 stays alive, val0 signature DISAPPEARS, and signer metrics reflect disconnect!
kill -9 "$SIGNER_PID" 2>/dev/null || true
wait "$SIGNER_PID" 2>/dev/null || true
SIGNER_PID=""

H_DOWN="$(rpc_height "$RPC1")"
wait_height "$RPC1" "$((H_DOWN + 5))" 45
if ! kill -0 "${PIDS[0]}" 2>/dev/null; then
    echo "FAIL: val0 crashed when remote signer was killed!" >&2
    exit 1
fi
# Check a block committed strictly while signer was dead (H_DOWN + 4 has LastCommit for H_DOWN + 3)
DOWN_SIG="$(block_has_val_sig "$RPC1" "$((H_DOWN + 4))" "$VAL0_ADDR")"
if [ "$DOWN_SIG" != "0" ]; then
    echo "FAIL: val0 somehow signed block $((H_DOWN + 3)) while signer was dead!" >&2
    exit 1
fi
M_DOWN="$(curl -s "http://127.0.0.1:$RPC0/metrics")"
echo "$M_DOWN" | grep -q "^aionland_signer_connected 0$" || {
    echo "FAIL: expected aionland_signer_connected 0 while signer down" >&2
    exit 1
}
echo "  [OK] signer kill -9: val0 survived, val0 sig absent from commits, aionland_signer_connected=0"

# Restart remote signer -> verify val0 automatically reconnects and val0's signature RETURNS!
start_signer
H_UP="$(rpc_height "$RPC1")"
wait_height "$RPC1" "$((H_UP + 6))" 45
SEEN_AFTER=0
for h in $((H_UP + 3)) $((H_UP + 4)) $((H_UP + 5)) $((H_UP + 6)); do
    if [ "$(block_has_val_sig "$RPC1" "$h" "$VAL0_ADDR")" = "1" ]; then
        SEEN_AFTER=$((SEEN_AFTER + 1))
    fi
done
if [ "$SEEN_AFTER" -lt 2 ]; then
    echo "FAIL: val0 signature did not return after signer restart (seen=$SEEN_AFTER)" >&2
    cat "$TMPDIR/signer.log" >&2
    exit 1
fi

# Restart val0 cleanly (SIGTERM + start) -> verify seamless resume with remote signer!
kill -TERM "${PIDS[0]}" 2>/dev/null || true
wait "${PIDS[0]}" 2>/dev/null || true
sleep 0.3
start_val 0 "$P2P0" "$RPC0"
H_V0="$(rpc_height "$RPC1")"
wait_height "$RPC0" "$((H_V0 + 8))" 45
wait_height "$RPC1" "$((H_V0 + 8))" 45
SEEN_RES=0
for h in $((H_V0 + 2)) $((H_V0 + 3)) $((H_V0 + 4)) $((H_V0 + 5)) $((H_V0 + 6)) $((H_V0 + 7)) $((H_V0 + 8)); do
    if [ "$(block_has_val_sig "$RPC1" "$h" "$VAL0_ADDR")" = "1" ]; then
        SEEN_RES=$((SEEN_RES + 1))
    fi
done
if [ "$SEEN_RES" -lt 1 ]; then
    echo "FAIL: val0 did not resume remote signing after val0 restart!" >&2
    exit 1
fi
echo "  [OK] signer restarted + val0 restarted: val0 reconnected and resumed signing ($SEEN_AFTER + $SEEN_RES commits)!"

echo "=== [M5 4/5] Remote Signer state machine unit tests (packages/tm2/pkg/storage) ==="
CERTS="$ROOT/bin/.certs"
ST_DEPS=()
for f in "$CERTS"/avl.cert.json "$CERTS"/gnovm.cert.json "$CERTS"/binary.cert.json "$CERTS"/crypto.cert.json "$CERTS"/tm2_*.cert.json; do
    [ -f "$f" ] || continue
    case "$(basename "$f")" in tm2_storage.cert.json|tm2_netnode.cert.json|tm2.cert.json) continue ;; esac
    ST_DEPS+=(--dep-cert "$f")
done
if [ -f "$CERTS/ci.pub" ] && [ "${#ST_DEPS[@]}" -gt 0 ]; then
    "$AIONC" test --pubkey "$CERTS/ci.pub" "${ST_DEPS[@]}" packages/tm2/pkg/storage
else
    "$AIONC" test packages/tm2/pkg/storage
fi
echo "  [OK] storage & remote signer state-machine unit tests passed (0 leaks)!"

echo "=== [M5 5/5] Deployment templates & deploy/alerts.yml live /metrics cross-check ==="
for f in deploy/nginx-rpc.conf deploy/caddy-rpc.Caddyfile deploy/alerts.yml deploy/gnoland.service deploy/gnoland-signer.service docs/OPERATIONS.md; do
    [ -s "$ROOT/$f" ] || { echo "FAIL: missing deployment artifact $f" >&2; exit 1; }
done

METRICS_LIVE="$(curl -s "http://127.0.0.1:$RPC0/metrics")"
python3 - "$ROOT/deploy/alerts.yml" "$METRICS_LIVE" <<'PY'
import re, sys
alerts_path, metrics_text = sys.argv[1], sys.argv[2]
raw = open(alerts_path, "r", encoding="utf-8").read()
# Verify basic Prometheus YAML structure
assert "groups:" in raw and "rules:" in raw and "alert:" in raw and "expr:" in raw, "malformed alerts.yml"
# Extract exported metric names from live /metrics
live = set()
for ln in metrics_text.splitlines():
    if ln.startswith("#") or not ln.strip():
        continue
    m = re.match(r"^([a-zA-Z_:][a-zA-Z0-9_:]*)\b", ln)
    if m:
        live.add(m.group(1))
# Extract all aionland_* and tendermint_* metric references from deploy/alerts.yml
refs = set(re.findall(r"\b((?:aionland|tendermint)_[a-zA-Z0-9_]+)\b", raw))
assert len(refs) >= 8, f"too few metric refs in alerts.yml: {refs}"
missing = sorted(refs - live)
assert not missing, f"alerts.yml references metrics NOT exported by live /metrics: {missing} (live={sorted(live)})"
print(f"  [OK] alerts.yml validated: all {len(refs)} referenced metrics verified live on /metrics!")
PY

echo "M5_PROD_OPS_PASS"
