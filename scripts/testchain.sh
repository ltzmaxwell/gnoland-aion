#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

CHAIN_ID="${AION_CHAIN_ID:-aion-testchain-1}"
BLOCK_MS="${AION_BLOCK_MS:-1500}"
STATE_DIR="$ROOT/.aion/testchain"
LOG_DIR="$STATE_DIR/logs"
PID_DIR="$STATE_DIR/pids"
DATA_DIR="$STATE_DIR/data"
PEERS="26656,26666,26676,26686"

RPC_PORTS=(26657 26667 26677 26687)
P2P_PORTS=(26656 26666 26676 26686)
GNOWEB_PORT="${AION_GNOWEB_PORT:-8888}"

ensure_bins() {
    if [ ! -x ./bin/gnoland ] || [ ! -x ./bin/gnokey ] || [ ! -x ./bin/gnoweb ]; then
        echo "Building pure-Aion gnoland, gnokey, and gnoweb binaries..."
        make aionland-verify
    fi
}

get_height() {
    local rp="$1"
    curl -sf --max-time 2 "http://127.0.0.1:${rp}/status" 2>/dev/null \
        | sed -n 's/.*"latest_block_height":\([0-9]*\).*/\1/p' || echo ""
}

get_apphash() {
    local rp="$1"
    curl -sf --max-time 2 "http://127.0.0.1:${rp}/status" 2>/dev/null \
        | sed -n 's/.*"latest_app_hash":"\([^"]*\)".*/\1/p' || echo ""
}

start_one_val() {
    local i="$1"
    local rp="${RPC_PORTS[$i]}"
    local pp="${P2P_PORTS[$i]}"
    local vdir="$DATA_DIR/val${i}"
    mkdir -p "$vdir" "$LOG_DIR" "$PID_DIR"
    nohup ./bin/gnoland start \
        --chain-id "$CHAIN_ID" \
        --val-index "$i" \
        --val-count 4 \
        --rpc-port "$rp" \
        --p2p-port "$pp" \
        --peers "$PEERS" \
        --data-dir "$vdir" \
        --block-ms "$BLOCK_MS" \
        >>"$LOG_DIR/val${i}.log" 2>&1 &
    echo "$!" >"$PID_DIR/val${i}.pid"
    echo "  launched val${i} (pid $!)  RPC=http://127.0.0.1:${rp}  P2P=127.0.0.1:${pp}"
}

kill_one_val() {
    local i="$1"
    local pf="$PID_DIR/val${i}.pid"
    if [ -f "$pf" ]; then
        local pid
        pid="$(cat "$pf")"
        if kill -0 "$pid" 2>/dev/null; then
            kill "$pid" 2>/dev/null || true
            sleep 0.2
            kill -9 "$pid" 2>/dev/null || true
        fi
        rm -f "$pf"
    fi
}

cmd_down() {
    echo "Stopping 4-node Aion.land testchain..."
    local pids=()
    if [ -d "$PID_DIR" ]; then
        for pf in "$PID_DIR"/*.pid; do
            [ -f "$pf" ] || continue
            pid="$(cat "$pf")"
            name="$(basename "$pf" .pid)"
            if kill -0 "$pid" 2>/dev/null; then
                kill "$pid" 2>/dev/null || true
                pids+=("$pid")
                echo "  stopped $name (pid $pid)"
            fi
            rm -f "$pf"
        done
    fi
    for p in 26657 26667 26677 26687; do
        curl -s --max-time 1 "http://127.0.0.1:${p}/shutdown" >/dev/null 2>&1 || true
    done
    curl -s --max-time 1 "http://127.0.0.1:${GNOWEB_PORT}/__shutdown" >/dev/null 2>&1 || true
    curl -s --max-time 1 "http://127.0.0.1:8899/__shutdown" >/dev/null 2>&1 || true
    # Wait up to 3s for graceful exit, then escalate to SIGKILL
    for _ in $(seq 1 15); do
        local alive=0
        for pid in "${pids[@]:-}"; do
            if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then alive=1; fi
        done
        [ "$alive" -eq 0 ] && break
        sleep 0.2
    done
    for pid in "${pids[@]:-}"; do
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill -9 "$pid" 2>/dev/null || true
        fi
    done
    echo "Testchain stopped."
}

cmd_up() {
    ensure_bins
    cmd_down >/dev/null 2>&1 || true
    if [ "${1:-}" != "--keep-data" ]; then
        rm -rf "$DATA_DIR" "$LOG_DIR"
    fi
    mkdir -p "$LOG_DIR" "$PID_DIR" "$DATA_DIR"

    echo "========================================================================"
    echo " Starting 4-Node Pure-Aion BFT2 Testchain ($CHAIN_ID)"
    echo "========================================================================"

    for i in 0 1 2 3; do
        start_one_val "$i"
    done

    echo -n "Waiting for 4 validators to boot..."
    local vals_ready=0
    for _ in $(seq 1 60); do
        ok=0
        for rp in "${RPC_PORTS[@]}"; do
            if curl -sf --max-time 1 "http://127.0.0.1:${rp}/health" >/dev/null 2>&1; then
                ok=$((ok + 1))
            fi
        done
        if [ "$ok" -eq 4 ]; then vals_ready=1; break; fi
        sleep 0.25
        echo -n "."
    done
    if [ "$vals_ready" -ne 1 ]; then
        echo " TIMEOUT!" >&2
        for i in 0 1 2 3; do echo "--- val${i}.log ---" >&2; tail -n 20 "$LOG_DIR/val${i}.log" >&2 || true; done
        exit 1
    fi
    echo " ready!"

    nohup ./bin/gnoweb \
        --port "$GNOWEB_PORT" \
        --remote "127.0.0.1:26657" \
        --chain-id "$CHAIN_ID" \
        --domain "gno.land" \
        --dev-mode \
        >"$LOG_DIR/gnoweb.log" 2>&1 &
    echo "$!" >"$PID_DIR/gnoweb.pid"
    echo "  launched gnoweb (pid $!)  URL=http://127.0.0.1:${GNOWEB_PORT}"

    if [ -x ./bin/aion-judge-worker ] && [ -f ./models/Qwen3-0.6B-Q8_0.gguf ]; then
        nohup ./bin/aion-judge-worker \
            --dir models \
            --model Qwen3-0.6B-Q8_0.gguf \
            --serve 8899 \
            >"$LOG_DIR/judge_worker.log" 2>&1 &
        echo "$!" >"$PID_DIR/judge_worker.pid"
        echo -n "  loading off-chain Qwen3-0.6B-Q8_0 judge-worker (pid $!)..."
        for _ in $(seq 1 40); do
            if curl -sf --max-time 1 "http://127.0.0.1:8899/health" >/dev/null 2>&1; then break; fi
            sleep 0.25
            echo -n "."
        done
        echo " ready! URL=http://127.0.0.1:8899"
    fi

    echo -n "Waiting for first 4-validator BFT2 block..."
    local blk_ready=0
    for _ in $(seq 1 60); do
        h="$(get_height 26657)"
        if [ -n "$h" ] && [ "$h" -ge 1 ]; then blk_ready=1; break; fi
        sleep 0.3
        echo -n "."
    done
    if [ "$blk_ready" -ne 1 ]; then
        echo " TIMEOUT!" >&2
        for i in 0 1 2 3; do echo "--- val${i}.log ---" >&2; tail -n 20 "$LOG_DIR/val${i}.log" >&2 || true; done
        exit 1
    fi
    echo " committed!"
    echo ""
    cmd_status
    echo ""
    print_cheatsheet
}

cmd_status() {
    echo "=== 4-Node BFT2 Cluster Status ($CHAIN_ID) ==="
    for i in 0 1 2 3; do
        rp="${RPC_PORTS[$i]}"
        st="$(curl -sf --max-time 2 "http://127.0.0.1:${rp}/status" 2>/dev/null || echo "OFFLINE")"
        if [ "$st" = "OFFLINE" ]; then
            printf "  val%d (:%d)  OFFLINE\n" "$i" "$rp"
        else
            h="$(echo "$st" | sed -n 's/.*"latest_block_height":\([0-9]*\).*/\1/p')"
            ah="$(echo "$st" | sed -n 's/.*"latest_app_hash":"\([^"]*\)".*/\1/p' | cut -c1-16)"
            bh="$(echo "$st" | sed -n 's/.*"latest_block_hash":"\([^"]*\)".*/\1/p' | cut -c1-16)"
            rss_kb=""
            if [ -f "$PID_DIR/val${i}.pid" ]; then
                rss_kb="$(ps -o rss= -p "$(cat "$PID_DIR/val${i}.pid")" 2>/dev/null | tr -d ' ' || true)"
            fi
            rss_mb="?"
            if [ -n "$rss_kb" ]; then rss_mb="$((rss_kb / 1024))MB"; fi
            printf "  val%d (:%d)  ONLINE   height=%-4s  app_hash=%s...  block_hash=%s...  rss=%s\n" "$i" "$rp" "$h" "$ah" "$bh" "$rss_mb"
        fi
    done
    if curl -sf --max-time 1 "http://127.0.0.1:${GNOWEB_PORT}/robots.txt" >/dev/null 2>&1; then
        echo "  gnoweb (:${GNOWEB_PORT}) ONLINE   http://127.0.0.1:${GNOWEB_PORT}/predict  |  Explorer: http://127.0.0.1:${GNOWEB_PORT}/explorer  |  Playground: http://127.0.0.1:${GNOWEB_PORT}/playground"
    else
        echo "  gnoweb (:${GNOWEB_PORT}) OFFLINE"
    fi
    if curl -sf --max-time 1 "http://127.0.0.1:8899/health" >/dev/null 2>&1; then
        echo "  judge  (:8899) ONLINE   Qwen3-0.6B-Instruct-Q8_0 (28 Layers, AION-DET-Q8-V1)"
    fi
}

print_cheatsheet() {
    ALICE_ADDR="$(./bin/gnokey addr alice aion-dev-alice | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
    BOB_ADDR="$(./bin/gnokey addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
    echo "=== Ready-to-Play Dev Accounts (100,000,000 ugnot each) ==="
    echo "  alice   secret=aion-dev-alice    addr=$ALICE_ADDR"
    echo "  bob     secret=aion-dev-bob      addr=$BOB_ADDR"
    echo ""
    echo "=== Quick Commands ==="
    if [ "$(uname -s)" = "Darwin" ]; then
        echo "  open http://127.0.0.1:${GNOWEB_PORT}/explorer      # Live 4-Node Explorer + Faucet"
        echo "  open http://127.0.0.1:${GNOWEB_PORT}/playground    # Live Gno Playground + gnoprove Verifier"
        echo "  open http://127.0.0.1:${GNOWEB_PORT}/r/demo/vault  # Formally Verified Vault Realm"
    else
        echo "  Explorer URL:   http://127.0.0.1:${GNOWEB_PORT}/explorer"
        echo "  Playground URL: http://127.0.0.1:${GNOWEB_PORT}/playground"
        echo "  Vault URL:      http://127.0.0.1:${GNOWEB_PORT}/r/demo/vault"
    fi
    echo "  bash scripts/testchain.sh demo                     # Full Realms + gnoprove Reject/Accept Demo"
    echo "  bash scripts/testchain.sh chaos                    # Live Proposer-Kill Failover + Fast-Sync Chaos Test"
    echo "  bash scripts/testchain.sh bench                    # Live 4-Node TPS & Latency Benchmark"
}

cmd_demo() {
    ALICE_ADDR="$(./bin/gnokey addr alice aion-dev-alice | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
    BOB_ADDR="$(./bin/gnokey addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"

    echo "=== 1. Core Genesis Realms & gnoprove Vault Certification ==="
    echo "  Active packages:"
    ./bin/gnokey query paths --remote 127.0.0.1:26657 | sed 's/^/    /'
    echo "  /r/sys/users Resolve(alice): $(./bin/gnokey query qeval --remote 127.0.0.1:26657 gno.land/r/sys/users 'Resolve("alice")')"
    echo "  /r/demo/grc20 BalanceOf(alice): $(./bin/gnokey query qeval --remote 127.0.0.1:26667 gno.land/r/demo/grc20 'BalanceOf("alice")')"
    echo "  /r/demo/vault Balance(): $(./bin/gnokey query qeval --remote 127.0.0.1:26677 gno.land/r/demo/vault 'Balance()')"
    VAULT_META="$(curl -sf "http://127.0.0.1:26657/abci_query_raw?path=vm%2Fqpkgmeta_json&data=gno.land%2Fr%2Fdemo%2Fvault")"
    echo "  /r/demo/vault gnoprove metadata: $VAULT_META"

    echo ""
    echo "=== 2. gnoprove Live Security Gate: Reject Buggy Contract vs Accept Proven Contract ==="
    BUGGY_GNO="$STATE_DIR/buggy_vault.gno"
    cat >"$BUGGY_GNO" <<'EOF'
package buggy
// @requires bal >= 0
// @requires amt >= 0
// @ensures result >= 0
func UnsafeWithdraw(bal int, amt int) int {
	return bal - amt
}
EOF
    wait_next_block() {
        local h0
        h0="$(get_height 26657)"
        for _ in $(seq 1 150); do
            local hc
            hc="$(get_height 26657)"
            if [ -n "$hc" ] && [ "$hc" -gt "${h0:-0}" ]; then return 0; fi
            sleep 0.2
        done
        echo "FAIL: timed out waiting for next block after height ${h0:-0}" >&2
        for i in 0 1 2 3; do echo "--- val${i}.log ---" >&2; tail -n 20 "$LOG_DIR/val${i}.log" >&2 || true; done
        return 1
    }

    echo "  Verifying buggy contract via POST /vm/verify:"
    VERIFY_BUGGY="$(curl -sf -X POST "http://127.0.0.1:26657/vm/verify" --data-binary @"$BUGGY_GNO")"
    echo "    $VERIFY_BUGGY"
    echo "$VERIFY_BUGGY" | grep -q '"status":"failed"' || { echo "FAIL: /vm/verify did not reject buggy_vault.gno!" >&2; exit 1; }
    echo "  Attempting MsgAddPackage of buggy contract into Charlie's namespace (MUST fail gnoprove in DeliverTx!):"
    BUGGY_RES="$(./bin/gnokey maketx addpkg --remote 127.0.0.1:26657 --broadcast aion-dev-charlie "$CHAIN_ID" gno.land/r/charlie/buggy "$BUGGY_GNO")"
    echo "    broadcast: $BUGGY_RES"
    BUGGY_HASH="$(echo "$BUGGY_RES" | sed -n 's/.*"hash":"\([^"]*\)".*/\1/p')"
    if [ -z "$BUGGY_HASH" ]; then
        echo "FAIL: buggy_vault.gno broadcast did not return tx hash!" >&2
        exit 1
    fi
    wait_next_block
    wait_next_block
    BUGGY_DELIVER="$(curl -sf "http://127.0.0.1:26657/tx?hash=${BUGGY_HASH}")"
    echo "    deliver_tx: $BUGGY_DELIVER"
    if echo "$BUGGY_DELIVER" | grep -q '"code":0'; then
        echo "FAIL: buggy_vault.gno unexpectedly passed DeliverTx!" >&2
        exit 1
    fi
    if ! echo "$BUGGY_DELIVER" | grep -qiE "gnoprove|postcondition|ensures|counterexample|failed"; then
        echo "FAIL: buggy_vault.gno failed for unexpected reason (not gnoprove): $BUGGY_DELIVER" >&2
        exit 1
    fi
    if echo "$BUGGY_DELIVER" | grep -qi "unauthorized"; then
        echo "FAIL: buggy_vault.gno hit namespace auth instead of gnoprove: $BUGGY_DELIVER" >&2
        exit 1
    fi

    echo ""
    echo "=== 3. Live Cross-Validator Txs: GRC20 Transfer + Vault Deposit + GovDAO + Interactive gnoweb POST ==="
    ./bin/gnokey maketx call --remote 127.0.0.1:26657 --broadcast aion-dev-alice   "$CHAIN_ID" gno.land/r/demo/grc20 Transfer "alice,bob,50000"
    ./bin/gnokey maketx call --remote 127.0.0.1:26657 --broadcast aion-dev-charlie "$CHAIN_ID" gno.land/r/demo/vault Deposit "250"
    ./bin/gnokey maketx call --remote 127.0.0.1:26657 --broadcast aion-dev-bob     "$CHAIN_ID" gno.land/r/gov/dao Propose "2,Enable_FastSync_V2"
    echo "  Triggering interactive gnoweb POST /action/call (boards.Post):"
    CALL_HTML="$(curl -sf -X POST -H "Origin: http://127.0.0.1:${GNOWEB_PORT}" "http://127.0.0.1:${GNOWEB_PORT}/action/call" \
        -d "signer=faucet&pkg_path=gno.land/r/demo/boards&func_name=Post&args=gnoweb,Sent_from_Interactive_Browser_Form")"
    echo "$CALL_HTML" | grep -o "Tx Broadcasted:[^<]*" || { echo "FAIL: gnoweb /action/call did not broadcast tx!" >&2; exit 1; }
    wait_next_block
    wait_next_block

    echo ""
    echo "=== 4. Track 2 Interactive gnoweb (Faucet + Playground Verify/Deploy) & Track 4 Base64 JSON-RPC 2.0 ==="
    echo "  gnoweb POST /action/faucet -> bob:"
    FAUCET_HTML="$(curl -sf -X POST -H "Origin: http://127.0.0.1:${GNOWEB_PORT}" "http://127.0.0.1:${GNOWEB_PORT}/action/faucet" -d "to=${BOB_ADDR}")"
    echo "$FAUCET_HTML" | grep -o "Faucet Result[^<]*" || { echo "FAIL: gnoweb /action/faucet failed!" >&2; exit 1; }
    wait_next_block
    echo "  gnoweb POST /playground/verify (valid proven contract):"
    PVER_HTML="$(curl -sf -X POST -H "Origin: http://127.0.0.1:${GNOWEB_PORT}" "http://127.0.0.1:${GNOWEB_PORT}/playground/verify" \
        --data-urlencode "pkg_path=gno.land/r/demo/play_demo" \
        --data-urlencode "code=package play_demo
// @ensures result == x + 1
func Next(x int) int { if x >= 9223372036854775807 { panic(\"overflow\") }; return x + 1 }
func Render(p string) string { return \"# Deployed from Playground!\" }")"
    echo "$PVER_HTML" | grep -o "gnoprove result (proven)[^<]*" || { echo "FAIL: gnoweb /playground/verify did not return proven!" >&2; exit 1; }
    echo "  gnoweb POST /playground/deploy (live MsgAddPackage from Playground):"
    PDEP_HTML="$(curl -sf -X POST -H "Origin: http://127.0.0.1:${GNOWEB_PORT}" "http://127.0.0.1:${GNOWEB_PORT}/playground/deploy" \
        --data-urlencode "signer=alice" \
        --data-urlencode "pkg_path=gno.land/r/demo/play_demo" \
        --data-urlencode "code=package play_demo
// @ensures result == x + 1
func Next(x int) int { if x >= 9223372036854775807 { panic(\"overflow\") }; return x + 1 }
func Render(p string) string { return \"# Deployed from Playground!\" }")"
    echo "$PDEP_HTML" | grep -o "Deploy Broadcasted:[^<]*" || { echo "FAIL: gnoweb /playground/deploy failed!" >&2; exit 1; }
    wait_next_block
    wait_next_block
    echo "  Track 4 Tendermint JSON-RPC 2.0 POST / with BASE64-encoded tx:"
    BOB_ACC="$(./bin/gnokey query account --remote 127.0.0.1:26657 "$BOB_ADDR")"
    BOB_NUM="$(echo "$BOB_ACC" | sed -n 's/.*"account_number":\{0,1\}"\{0,1\}\([0-9][0-9]*\).*/\1/p' | head -n 1)"
    BOB_SEQ="$(echo "$BOB_ACC" | sed -n 's/.*"sequence":\{0,1\}"\{0,1\}\([0-9][0-9]*\).*/\1/p' | head -n 1)"
    TX_HEX="$(./bin/gnokey maketx send aion-dev-bob "$CHAIN_ID" "$BOB_NUM" "$BOB_SEQ" "$ALICE_ADDR" 777ugnot 200000 1000 | sed -n 's/.*tx_hex=\([0-9a-f]*\).*/\1/p' | head -n 1)"
    TX_B64="$(python3 -c "import base64, sys; print(base64.b64encode(bytes.fromhex(sys.argv[1])).decode())" "$TX_HEX")"
    B64_RESP="$(curl -sf -X POST "http://127.0.0.1:26657/" -H "Content-Type: application/json" \
        -d "{\"jsonrpc\":\"2.0\",\"id\":\"b64-1\",\"method\":\"broadcast_tx_sync\",\"params\":{\"tx\":\"${TX_B64}\"}}")"
    echo "    rpc_b64_resp: $B64_RESP"
    echo "$B64_RESP" | grep -q '"error":null' && echo "$B64_RESP" | grep -q '"hash":"' || { echo "FAIL: Track 4 base64 broadcast_tx_sync failed ($B64_RESP)" >&2; exit 1; }
    wait_next_block

    echo ""
    echo "=== 5. Verify 4-Node State Replication ==="
    cmd_status
    GRC20_BOB="$(./bin/gnokey query qeval --remote 127.0.0.1:26687 gno.land/r/demo/grc20 'BalanceOf("bob")')"
    VAULT_BAL="$(./bin/gnokey query qeval --remote 127.0.0.1:26687 gno.land/r/demo/vault 'Balance()')"
    PLAY_RENDER="$(./bin/gnokey query render --remote 127.0.0.1:26687 gno.land/r/demo/play_demo)"
    echo "  GRC20 BalanceOf(bob)  (val3): $GRC20_BOB"
    echo "  Vault Balance()       (val3): $VAULT_BAL"
    echo "  Playground Realm      (val3): $PLAY_RENDER"
    echo "$GRC20_BOB" | grep -q "50000" || { echo "FAIL: GRC20 transfer did not replicate to val3 ($GRC20_BOB)" >&2; exit 1; }
    echo "$VAULT_BAL" | grep -q "1250" || { echo "FAIL: Vault deposit did not replicate to val3 ($VAULT_BAL)" >&2; exit 1; }
    echo "$PLAY_RENDER" | grep -q "Deployed from Playground!" || { echo "FAIL: Playground realm did not replicate to val3 ($PLAY_RENDER)" >&2; exit 1; }
    echo "  gnoweb /r/demo/boards:"
    BOARDS_MD="$(curl -sf "http://127.0.0.1:${GNOWEB_PORT}/r/demo/boards" -H "Accept: text/markdown")"
    echo "$BOARDS_MD" | sed 's/^/    /'
    echo "$BOARDS_MD" | grep -q "Sent_from_Interactive_Browser_Form" || { echo "FAIL: boards.Post from gnoweb missing on /r/demo/boards!" >&2; exit 1; }
    EXP_CODE="$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${GNOWEB_PORT}/explorer")"
    PLAY_CODE="$(curl -s -o /dev/null -w "%{http_code}" "http://127.0.0.1:${GNOWEB_PORT}/playground")"
    echo "  gnoweb /explorer HTTP status: $EXP_CODE"
    echo "  gnoweb /playground HTTP status: $PLAY_CODE"
    [ "$EXP_CODE" = "200" ] || { echo "FAIL: /explorer returned HTTP $EXP_CODE" >&2; exit 1; }
    [ "$PLAY_CODE" = "200" ] || { echo "FAIL: /playground returned HTTP $PLAY_CODE" >&2; exit 1; }
}

cmd_chaos() {
    echo "========================================================================"
    echo " Live 4-Node BFT2 Chaos Test (Failover + Safe Halt + WAL + Fast-Sync)"
    echo "========================================================================"

    h0="$(get_height 26657)"
    if [ -z "$h0" ] || [ "$h0" -le 0 ]; then
        echo "FAIL: baseline height invalid (h0=$h0)" >&2
        exit 1
    fi
    echo "[Step 1] Baseline height across 4/4 validators: h=$h0"
    cmd_status

    echo ""
    echo "[Step 2] Killing val3 (testing 3/4 > 2/3 liveness + Round-1 proposer failover across 5+ blocks)..."
    kill_one_val 3
    sleep 1
    target_h=$((h0 + 5))
    echo -n "  Waiting for remaining 3/4 validators to advance past height $target_h (including val3's proposer slot!)..."
    for _ in $(seq 1 90); do
        h_now="$(get_height 26657)"
        if [ -n "$h_now" ] && [ "$h_now" -ge "$target_h" ]; then break; fi
        sleep 0.5
        echo -n "."
    done
    h_after_1kill="$(get_height 26657)"
    echo " reached h=$h_after_1kill!"
    if [ -z "$h_after_1kill" ] || [ "$h_after_1kill" -lt "$target_h" ]; then
        echo "FAIL: 3/4 cluster stalled instead of failing over to Round 1!" >&2
        exit 1
    fi
    ah0="$(get_apphash 26657)"
    ah1="$(get_apphash 26667)"
    ah2="$(get_apphash 26677)"
    echo "  3/4 PASS: val0/val1/val2 all alive at h=$h_after_1kill (app_hash=${ah0:0:16}...)"
    if [ -z "$ah0" ] || [ "$ah0" != "$ah1" ] || [ "$ah1" != "$ah2" ]; then
        echo "FAIL: AppHash empty or diverged across 3/4 live validators! ($ah0 | $ah1 | $ah2)" >&2
        exit 1
    fi

    echo ""
    echo "[Step 3] Killing val2 as well (2/4 <= 2/3 -> BFT2 MUST HALT SAFELY)..."
    kill_one_val 2
    sleep 1
    h_frozen_a="$(get_height 26657)"
    sleep 3.5
    h_frozen_b="$(get_height 26657)"
    echo "  2/4 height check: before=$h_frozen_a after_3.5s=$h_frozen_b"
    if [ -z "$h_frozen_a" ] || [ "$h_frozen_a" -le 0 ] || [ "$h_frozen_a" != "$h_frozen_b" ]; then
        echo "FAIL: Consensus advanced or node unreachable during 2/4 halt check ($h_frozen_a -> $h_frozen_b)!" >&2
        exit 1
    fi
    echo "  2/4 SAFE HALT PASS: zero illegal blocks produced without >2/3 quorum!"

    echo ""
    echo "[Step 4] Restarting val2 & val3 -> Disk WAL Replay + Automatic Fast-Sync Catchup..."
    start_one_val 2
    start_one_val 3
    echo -n "  Waiting for val2 & val3 to replay WAL, fast-sync, and resume 4/4 finality..."
    resume_target=$((h_frozen_b + 3))
    RECOVERED=0
    for _ in $(seq 1 100); do
        h0c="$(get_height 26657)"
        h2c="$(get_height 26677)"
        h3c="$(get_height 26687)"
        if [ -n "$h0c" ] && [ -n "$h2c" ] && [ -n "$h3c" ] && [ "$h0c" -ge "$resume_target" ] && [ "$h2c" -ge "$resume_target" ] && [ "$h3c" -ge "$resume_target" ]; then
            RECOVERED=1
            break
        fi
        sleep 0.4
        echo -n "."
    done
    if [ "$RECOVERED" -ne 1 ]; then
        echo " TIMEOUT!" >&2
        echo "FAIL: 4/4 validators did not converge to height >= $resume_target (val0=$h0c val2=$h2c val3=$h3c)!" >&2
        for i in 0 1 2 3; do echo "--- val${i}.log ---" >&2; tail -n 20 "$LOG_DIR/val${i}.log" >&2 || true; done
        exit 1
    fi
    echo " converged!"
    echo ""
    cmd_status

    ah0f="$(get_apphash 26657)"
    ah1f="$(get_apphash 26667)"
    ah2f="$(get_apphash 26677)"
    ah3f="$(get_apphash 26687)"
    if [ -z "$ah0f" ] || [ "$ah0f" != "$ah1f" ] || [ "$ah1f" != "$ah2f" ] || [ "$ah2f" != "$ah3f" ]; then
        echo "FAIL: AppHash empty or mismatch after recovery! ($ah0f | $ah1f | $ah2f | $ah3f)" >&2
        exit 1
    fi
    echo "CHAOS TEST PASSED: Round-1 Failover + Safe 2/4 Halt + Disk WAL Replay + 4/4 Fast-Sync Convergence!"
}

cmd_bench() {
    local rounds="${1:-10}"
    local total_txs=$((rounds * 4))
    echo "========================================================================"
    echo " Live 4-Node Pure-Aion BFT2 Throughput & Latency Benchmark ($total_txs Txs, $rounds Rounds x 4 Signers)"
    echo "========================================================================"
    ALICE_ADDR="$(./bin/gnokey addr alice aion-dev-alice | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
    BOB_ADDR="$(./bin/gnokey addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
    CHARLIE_ADDR="$(./bin/gnokey addr charlie aion-dev-charlie | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
    FAUCET_ADDR="$(./bin/gnokey addr faucet aion-dev-faucet | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"

    get_seq() {
        ./bin/gnokey query account --remote 127.0.0.1:26657 "$1" | sed -En 's/.*"sequence": *"?([0-9]+)"?.*/\1/p' | head -n 1
    }

    S0_A="$(get_seq "$ALICE_ADDR")"
    S0_B="$(get_seq "$BOB_ADDR")"
    S0_C="$(get_seq "$CHARLIE_ADDR")"
    S0_F="$(get_seq "$FAUCET_ADDR")"
    if [ -z "$S0_A" ] || [ -z "$S0_B" ] || [ -z "$S0_C" ] || [ -z "$S0_F" ]; then
        echo "FAIL: could not parse initial account sequences (alice='$S0_A' bob='$S0_B' charlie='$S0_C' faucet='$S0_F')" >&2
        exit 1
    fi
    START_H="$(get_height 26657)"

    echo "  Start height=$START_H | seqs: alice=$S0_A bob=$S0_B charlie=$S0_C faucet=$S0_F"
    echo "  Running $rounds parallel 4-signer bursts across val0..val3 (pure Ed25519 + BFT2 4/4 finality)..."

    T0="$(python3 -c 'import time; print(time.time())')"
    for r in $(seq 1 "$rounds"); do
        h_before="$(get_height 26657)"
        rp="${RPC_PORTS[$(( (r - 1) % 4 ))]}"
        ./bin/gnokey maketx send --remote "127.0.0.1:${rp}" --broadcast aion-dev-alice   "$CHAIN_ID" "$BOB_ADDR"     10ugnot >/dev/null 2>&1 &
        ./bin/gnokey maketx send --remote "127.0.0.1:${rp}" --broadcast aion-dev-bob     "$CHAIN_ID" "$CHARLIE_ADDR" 10ugnot >/dev/null 2>&1 &
        ./bin/gnokey maketx send --remote "127.0.0.1:${rp}" --broadcast aion-dev-charlie "$CHAIN_ID" "$FAUCET_ADDR"  10ugnot >/dev/null 2>&1 &
        ./bin/gnokey maketx send --remote "127.0.0.1:${rp}" --broadcast aion-dev-faucet  "$CHAIN_ID" "$ALICE_ADDR"   10ugnot >/dev/null 2>&1 &
        wait
        # Wait for the BFT2 block to commit this 4-tx burst before starting next nonce round
        for _ in $(seq 1 40); do
            s_a="$(get_seq "$ALICE_ADDR")"
            s_b="$(get_seq "$BOB_ADDR")"
            s_c="$(get_seq "$CHARLIE_ADDR")"
            s_f="$(get_seq "$FAUCET_ADDR")"
            if [ "${s_a:-0}" -ge $((S0_A + r)) ] && [ "${s_b:-0}" -ge $((S0_B + r)) ] && [ "${s_c:-0}" -ge $((S0_C + r)) ] && [ "${s_f:-0}" -ge $((S0_F + r)) ]; then
                break
            fi
            sleep 0.1
        done
    done
    T1="$(python3 -c 'import time; print(time.time())')"
    sleep 0.5
    END_H="$(get_height 26657)"
    S1_A="$(get_seq "$ALICE_ADDR")"
    S1_B="$(get_seq "$BOB_ADDR")"
    S1_C="$(get_seq "$CHARLIE_ADDR")"
    S1_F="$(get_seq "$FAUCET_ADDR")"
    COMMITTED=$(( (S1_A - S0_A) + (S1_B - S0_B) + (S1_C - S0_C) + (S1_F - S0_F) ))
    python3 - "$T0" "$T1" "$COMMITTED" "$total_txs" "$START_H" "$END_H" <<'PY'
import sys
t0, t1, n, target, h0, h1 = float(sys.argv[1]), float(sys.argv[2]), int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5]), int(sys.argv[6])
dt = max(t1 - t0, 0.001)
blocks = max(h1 - h0, 1)
print(f"  Committed Txs:    {n}/{target} across {blocks} BFT2 blocks (heights {h0} -> {h1})")
print(f"  Elapsed:          {dt:.2f}s  |  Effective TPS: {n/dt:.2f} tx/s  |  Avg Txs/Block: {n/blocks:.2f}")
print(f"  Avg Finality:     {dt/blocks*1000:.0f} ms/block (end-to-end 4-validator 3-phase BFT2 commit)")
assert n == target, f"FAIL: expected {target} committed txs, got {n}"
PY
    cmd_status
}

cmd_logs() {
    local who="${1:-val0}"
    if [ -f "$LOG_DIR/${who}.log" ]; then
        tail -n 40 "$LOG_DIR/${who}.log"
    else
        echo "No log found for $who (available: val0, val1, val2, val3, gnoweb)"
        exit 1
    fi
}

case "${1:-help}" in
    up)      cmd_up "${2:-}" ;;
    down)    cmd_down ;;
    status)  cmd_status ;;
    demo)    cmd_demo ;;
    chaos)   cmd_chaos ;;
    bench)   cmd_bench "${2:-10}" ;;
    logs)    cmd_logs "${2:-val0}" ;;
    *)
        echo "usage: bash scripts/testchain.sh <up [--keep-data]|status|demo|chaos|bench [N]|logs [val0..val3|gnoweb]|down>"
        ;;
esac
