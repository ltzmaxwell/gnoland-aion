#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

TM2D="$ROOT/bin/tm2d"
CLUSTER_DIR="$(mktemp -d /tmp/tm2_live_cluster.XXXXXX)"
PIDS=()

cleanup() {
    local rc=$?
    # On failure, show which nodes were still running and the end of each log.
    if [ "$rc" -ne 0 ]; then
        for pid in "${PIDS[@]:-}"; do
            [ -n "$pid" ] && { kill -0 "$pid" 2>/dev/null && echo "pid $pid: running" || echo "pid $pid: gone"; } >&2
        done
        for f in "$CLUSTER_DIR"/*.log; do
            [ -f "$f" ] && { echo "--- last lines of $(basename "$f")"; tail -n 30 "$f"; } >&2
        done
    fi
    for pid in "${PIDS[@]:-}"; do
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill -TERM "$pid" 2>/dev/null || true
        fi
    done
    sleep 0.3
    for pid in "${PIDS[@]:-}"; do
        if [ -n "$pid" ] && kill -0 "$pid" 2>/dev/null; then
            kill -9 "$pid" 2>/dev/null || true
        fi
    done
    rm -rf "$CLUSTER_DIR"
}
trap cleanup EXIT

if [ ! -x "$TM2D" ]; then
    echo "FAIL: $TM2D not built. Run scripts/verify_tm2.sh first." >&2
    exit 1
fi

GO_BIN="$(command -v go || true)"
if [ -z "$GO_BIN" ] && [ -x "/usr/local/go/bin/go" ]; then GO_BIN="/usr/local/go/bin/go"; fi
if [ -z "$GO_BIN" ] && [ -x "/opt/homebrew/bin/go" ]; then GO_BIN="/opt/homebrew/bin/go"; fi
UPSTREAM_GNO=""
for cand in "${GNOROOT_DIR:-}" "$ROOT/../upstream_gno" "$ROOT/../aion/.upstream_gno" "$ROOT/.upstream_gno"; do
    if [ -n "$cand" ] && [ -f "$cand/go.mod" ] && [ -d "$cand/tm2" ]; then
        UPSTREAM_GNO="$(cd "$cand" && pwd)"
        break
    fi
done
GO_INTEROP_RAN=0

echo "========================================================================="
echo " [1/7] LIVE Aion bin/tm2d <-> Upstream Go TM2 SecretConnection TCP Interop"
echo "========================================================================="
if [ -n "$GO_BIN" ] && [ -n "$UPSTREAM_GNO" ]; then
    SEED="0102030405060708090a0b0c0d0e0f101112131415161718191a1b1c1d1e1f20"

    cat > "$CLUSTER_DIR/tm2_go_sts_client.go" <<'EOF'
package main

import (
	"encoding/hex"
	"fmt"
	"net"
	"os"
	"time"

	"github.com/gnolang/gno/tm2/pkg/crypto/ed25519"
	"github.com/gnolang/gno/tm2/pkg/p2p/conn"
)

func main() {
	c, err := net.DialTimeout("tcp", "127.0.0.1:27998", 3*time.Second)
	if err != nil {
		fmt.Fprintf(os.Stderr, "dial error: %v\n", err)
		os.Exit(1)
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(5 * time.Second))

	goPriv := ed25519.GenPrivKeyFromSecret([]byte("upstream-go-tm2-client-secret-key"))
	sc, err := conn.MakeSecretConnection(c, goPriv)
	if err != nil {
		fmt.Fprintf(os.Stderr, "MakeSecretConnection FAILED: %v\n", err)
		os.Exit(1)
	}
	msg := "hello from upstream Go TM2!"
	if _, err := sc.Write([]byte(msg)); err != nil {
		fmt.Fprintf(os.Stderr, "Write failed: %v\n", err)
		os.Exit(1)
	}
	buf := make([]byte, 256)
	n, err := sc.Read(buf)
	if err != nil {
		fmt.Fprintf(os.Stderr, "Read failed: %v\n", err)
		os.Exit(1)
	}
	got := string(buf[:n])
	if got != "AION_STS_ACK:"+msg {
		fmt.Fprintf(os.Stderr, "MISMATCH: got %q\n", got)
		os.Exit(1)
	}
	fmt.Printf("  OK: Go<->Aion X25519+ChaCha20-Poly1305 STS verified (aion_pub=%s)\n", hex.EncodeToString(sc.RemotePubKey().Bytes()))
}
EOF
    (cd "$UPSTREAM_GNO" && CGO_ENABLED=0 "$GO_BIN" build -o "$CLUSTER_DIR/tm2_go_sts_client" "$CLUSTER_DIR/tm2_go_sts_client.go")
    "$TM2D" sts-interop-server 27998 "$SEED" > "$CLUSTER_DIR/tm2_sts_interop.log" 2>&1 &
    STS_PID=$!
    PIDS+=("$STS_PID")
    for _ in $(seq 1 50); do
        grep -q "STS_READY" "$CLUSTER_DIR/tm2_sts_interop.log" 2>/dev/null && break
        sleep 0.1
    done
    "$CLUSTER_DIR/tm2_go_sts_client"
    wait "$STS_PID"

    echo "--- [1b] LIVE 4-Layer Go <-> Aion SecretConnection + NodeInfo + MConnection + Consensus NewRoundStep ---"
    cat > "$CLUSTER_DIR/tm2_go_mconn_client.go" <<'EOF'
package main

import (
	"fmt"
	"net"
	"os"
	"time"

	"github.com/gnolang/gno/tm2/pkg/amino"
	cs "github.com/gnolang/gno/tm2/pkg/bft/consensus"
	"github.com/gnolang/gno/tm2/pkg/crypto/ed25519"
	"github.com/gnolang/gno/tm2/pkg/p2p/conn"
	p2ptypes "github.com/gnolang/gno/tm2/pkg/p2p/types"
)

func main() {
	c, err := net.DialTimeout("tcp", "127.0.0.1:27997", 3*time.Second)
	if err != nil {
		fmt.Fprintf(os.Stderr, "dial error: %v\n", err)
		os.Exit(1)
	}
	defer c.Close()

	// Layer 1: SecretConnection
	goPriv := ed25519.GenPrivKeyFromSecret([]byte("upstream-go-mconn-client-secret!"))
	sc, err := conn.MakeSecretConnection(c, goPriv)
	if err != nil {
		fmt.Fprintf(os.Stderr, "SecretConnection failed: %v\n", err)
		os.Exit(1)
	}

	// Layer 2: NodeInfo exchange over SecretConnection
	goNI := p2ptypes.NodeInfo{
		NetAddress: &p2ptypes.NetAddress{
			ID:   p2ptypes.ID(goPriv.PubKey().Address().String()),
			IP:   net.ParseIP("127.0.0.1"),
			Port: 27991,
		},
		Network:  "gnoland-interop",
		Software: "tm2-go",
		Version:  "1.0.0",
		Channels: []byte{0x20, 0x40},
		Moniker:  "go-tm2-peer",
	}
	if _, err := amino.MarshalSizedWriter(sc, goNI); err != nil {
		fmt.Fprintf(os.Stderr, "send NodeInfo failed: %v\n", err)
		os.Exit(1)
	}
	var aionNI p2ptypes.NodeInfo
	if _, err := amino.UnmarshalSizedReader(sc, &aionNI, 10240); err != nil {
		fmt.Fprintf(os.Stderr, "recv NodeInfo failed: %v\n", err)
		os.Exit(1)
	}
	if aionNI.Moniker != "aion-tm2d" || aionNI.Network != "gnoland-interop" {
		fmt.Fprintf(os.Stderr, "NodeInfo mismatch: %+v\n", aionNI)
		os.Exit(1)
	}

	// Layer 3 & 4: Full upstream Go MConnection + Consensus NewRoundStepMessage decoding!
	gotCh := make(chan []byte, 1)
	errCh := make(chan error, 1)
	chDescs := []*conn.ChannelDescriptor{
		{ID: 0x20, Priority: 5, SendQueueCapacity: 10, RecvBufferCapacity: 65536, RecvMessageCapacity: 65536},
		{ID: 0x40, Priority: 5, SendQueueCapacity: 10, RecvBufferCapacity: 65536, RecvMessageCapacity: 65536},
	}
	mc := conn.NewMConnection(sc, chDescs, func(chID byte, msgBytes []byte) {
		if chID == 0x20 {
			gotCh <- msgBytes
		}
	}, func(r error) {
		select {
		case errCh <- r:
		default:
		}
	})
	if err := mc.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "MConnection start failed: %v\n", err)
		os.Exit(1)
	}
	defer mc.Stop()

	if !mc.Send(0x40, []byte("go-mconn-hello")) {
		fmt.Fprintf(os.Stderr, "MConnection Send failed\n")
		os.Exit(1)
	}

	select {
	case raw := <-gotCh:
		var msg cs.ConsensusMessage
		if err := amino.Unmarshal(raw, &msg); err != nil {
			fmt.Fprintf(os.Stderr, "amino.Unmarshal NewRoundStep failed: %v\n", err)
			os.Exit(1)
		}
		nrs, ok := msg.(*cs.NewRoundStepMessage)
		if !ok || nrs.Height != 5 || nrs.Round != 1 || nrs.Step != 3 {
			fmt.Fprintf(os.Stderr, "unexpected consensus msg: %+v\n", msg)
			os.Exit(1)
		}
		fmt.Printf("  OK: 4-Layer Go<->Aion Interop verified (NodeInfo=%q, MConnection ch=0x20, NewRoundStep H=%d R=%d S=%d)\n",
			aionNI.Moniker, nrs.Height, nrs.Round, nrs.Step)
	case r := <-errCh:
		fmt.Fprintf(os.Stderr, "MConnection error: %v\n", r)
		os.Exit(1)
	case <-time.After(5 * time.Second):
		fmt.Fprintf(os.Stderr, "timeout waiting for Aion MConnection reply\n")
		os.Exit(1)
	}
}
EOF
    (cd "$UPSTREAM_GNO" && CGO_ENABLED=0 "$GO_BIN" build -o "$CLUSTER_DIR/tm2_go_mconn_client" "$CLUSTER_DIR/tm2_go_mconn_client.go")
    "$TM2D" mconn-interop-server 27997 "$SEED" > "$CLUSTER_DIR/tm2_mconn_interop.log" 2>&1 &
    MC_PID=$!
    PIDS+=("$MC_PID")
    for _ in $(seq 1 50); do
        grep -q "MCONN_READY" "$CLUSTER_DIR/tm2_mconn_interop.log" 2>/dev/null && break
        sleep 0.1
    done
    "$CLUSTER_DIR/tm2_go_mconn_client"
    wait "$MC_PID"
    cat "$CLUSTER_DIR/tm2_mconn_interop.log"
    GO_INTEROP_RAN=1
else
    if [ "${REQUIRE_GO_INTEROP:-0}" = "1" ]; then
        echo "FAIL: REQUIRE_GO_INTEROP=1 but Go ($GO_BIN) or upstream_gno ($UPSTREAM_GNO) not found!" >&2
        exit 1
    fi
    echo "  SKIP: Go binary or upstream gnolang/gno checkout not found (set GNOROOT_DIR to enable)"
fi

echo "========================================================================="
echo " [2/7] Booting 4 Separate OS tm2d Validator Processes over Loopback TCP"
echo "========================================================================="
rm -rf "$CLUSTER_DIR"
INIT_OUT="$("$TM2D" init-cluster "$CLUSTER_DIR" gnoland-live 4)"
echo "$INIT_OUT"
ALICE_SEED="$(echo "$INIT_OUT" | grep '^ALICE_SEED=' | cut -d= -f2)"
BOB_ADDR="$(echo "$INIT_OUT" | grep '^BOB_ADDR=' | cut -d= -f2)"
ALICE_KEY_HEX="$(echo "$INIT_OUT" | grep '^ALICE_KEY_HEX=' | cut -d= -f2)"
BOB_KEY_HEX="$(echo "$INIT_OUT" | grep '^BOB_KEY_HEX=' | cut -d= -f2)"

"$TM2D" start --home "$CLUSTER_DIR/val0" --moniker val0 --p2p-port 27656 --rpc-port 27666 --peers "127.0.0.1:27657,127.0.0.1:27658,127.0.0.1:27659" > "$CLUSTER_DIR/val0.log" 2>&1 &
VAL0_PID=$!; PIDS+=("$VAL0_PID")

"$TM2D" start --home "$CLUSTER_DIR/val1" --moniker val1 --p2p-port 27657 --rpc-port 27667 --peers "127.0.0.1:27656,127.0.0.1:27658,127.0.0.1:27659" > "$CLUSTER_DIR/val1.log" 2>&1 &
VAL1_PID=$!; PIDS+=("$VAL1_PID")

"$TM2D" start --home "$CLUSTER_DIR/val2" --moniker val2 --p2p-port 27658 --rpc-port 27668 --peers "127.0.0.1:27656,127.0.0.1:27657,127.0.0.1:27659" > "$CLUSTER_DIR/val2.log" 2>&1 &
VAL2_PID=$!; PIDS+=("$VAL2_PID")

"$TM2D" start --home "$CLUSTER_DIR/val3" --moniker val3 --p2p-port 27659 --rpc-port 27669 --peers "127.0.0.1:27656,127.0.0.1:27657,127.0.0.1:27658" > "$CLUSTER_DIR/val3.log" 2>&1 &
VAL3_PID=$!; PIDS+=("$VAL3_PID")

get_height() {
    local port="$1"
    curl -sf "http://127.0.0.1:$port/status" | python3 -c 'import sys,json; print(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"])' 2>/dev/null || echo 0
}

get_apphash_at_block() {
    local port="$1"
    local h="$2"
    curl -sf "http://127.0.0.1:$port/block?height=$h" | python3 -c 'import sys,json; print(json.load(sys.stdin)["result"]["block"]["header"]["app_hash"])' 2>/dev/null || echo ""
}

wait_height() {
    local port="$1"
    local target="$2"
    local tries=0
    while [ "$tries" -lt 80 ]; do
        local h
        h="$(get_height "$port")"
        if [ "$h" -ge "$target" ]; then
            return 0
        fi
        sleep 0.25
        tries=$((tries + 1))
    done
    echo "FAIL: node on rpc :$port did not reach height $target (got $(get_height "$port"))" >&2
    for f in "$CLUSTER_DIR"/*.log; do echo "=== $f ==="; tail -n 20 "$f"; done >&2
    exit 1
}

wait_height 27666 2
echo "  val0 /health:   $(curl -sf http://127.0.0.1:27666/health)"
echo "  val0 /net_info: $(curl -sf http://127.0.0.1:27666/net_info)"
echo "  val0 /status:   $(curl -sf http://127.0.0.1:27666/status)"

tx_commit_height() {
    echo "$1" | tail -n 1 | python3 -c 'import sys,json; print(int(json.load(sys.stdin)["result"]["height"]))' 2>/dev/null || echo 0
}

echo "========================================================================="
echo " [3/7] Submitting Real Ed25519 Signed Bank MsgSend Txs via HTTP JSON-RPC"
echo "========================================================================="
TX1_RESP="$("$TM2D" tx-send --rpc-host 127.0.0.1 --rpc-port 27666 --chain-id gnoland-live --from-seed "$ALICE_SEED" --acc-num 0 --seq 0 --to "$BOB_ADDR" --amount 250000ugnot --fee 1000ugnot --memo "live-tx1" --mode commit 2>&1)" || { echo "FAIL: TX1 command failed: $TX1_RESP" >&2; exit 1; }
echo "  TX1 commit resp: $(echo "$TX1_RESP" | tail -n 1)"
echo "$TX1_RESP" | grep -q '"code":0' || { echo "FAIL: TX1 did not commit with code 0" >&2; exit 1; }
wait_height 27667 "$(tx_commit_height "$TX1_RESP")"

TX2_RESP="$("$TM2D" tx-send --rpc-host 127.0.0.1 --rpc-port 27667 --chain-id gnoland-live --from-seed "$ALICE_SEED" --acc-num 0 --seq 1 --to "$BOB_ADDR" --amount 100000ugnot --fee 1000ugnot --memo "live-tx2" --mode commit 2>&1)" || { echo "FAIL: TX2 command failed: $TX2_RESP" >&2; exit 1; }
echo "  TX2 commit resp: $(echo "$TX2_RESP" | tail -n 1)"
echo "$TX2_RESP" | grep -q '"code":0' || { echo "FAIL: TX2 did not commit with code 0" >&2; exit 1; }
wait_height 27666 "$(tx_commit_height "$TX2_RESP")"

# Query Alice & Bob accounts via live HTTP abci_query with verified IAVL+ Merkle proofs!
QA_RESP="$(curl -sf "http://127.0.0.1:27666/abci_query?path=auth&data=$ALICE_KEY_HEX")"
QB_RESP="$(curl -sf "http://127.0.0.1:27666/abci_query?path=auth&data=$BOB_KEY_HEX")"
echo "  Alice abci_query: $QA_RESP"
echo "  Bob   abci_query: $QB_RESP"
echo "$QA_RESP" | grep -q '"proof_ok":true' || { echo "FAIL: Alice IAVL proof failed" >&2; exit 1; }
echo "$QB_RESP" | grep -q '"proof_ok":true' || { echo "FAIL: Bob IAVL proof failed" >&2; exit 1; }

echo "========================================================================="
echo " [3b/7] Deploying & Executing Real GnoVM Realm (gno.land/r/demo/counter)"
echo "========================================================================="
cat > "$CLUSTER_DIR/counter.gno" <<'EOF'
package counter

var count int

func Inc(delta int) int {
	count += delta
	return count
}

func Get() int {
	return count
}
EOF

TX3_RESP="$("$TM2D" tx-addpkg --rpc-host 127.0.0.1 --rpc-port 27666 --chain-id gnoland-live --from-seed "$ALICE_SEED" --acc-num 0 --seq 2 --pkg-path gno.land/r/demo/counter --src-file "$CLUSTER_DIR/counter.gno" --fee 1000ugnot --mode commit 2>&1)" || { echo "FAIL: TX3 command failed: $TX3_RESP" >&2; exit 1; }
echo "  TX3 MsgAddPackage resp: $(echo "$TX3_RESP" | tail -n 1)"
echo "$TX3_RESP" | grep -q '"code":0' || { echo "FAIL: MsgAddPackage failed" >&2; exit 1; }
wait_height 27667 "$(tx_commit_height "$TX3_RESP")"

TX4_RESP="$("$TM2D" tx-call --rpc-host 127.0.0.1 --rpc-port 27667 --chain-id gnoland-live --from-seed "$ALICE_SEED" --acc-num 0 --seq 3 --pkg-path gno.land/r/demo/counter --func Inc --args 7 --fee 1000ugnot --mode commit 2>&1)" || { echo "FAIL: TX4 command failed: $TX4_RESP" >&2; exit 1; }
echo "  TX4 MsgCall Inc(7) resp: $(echo "$TX4_RESP" | tail -n 1)"
echo "$TX4_RESP" | grep -q '"code":0' || { echo "FAIL: MsgCall Inc(7) failed" >&2; exit 1; }
wait_height 27668 "$(tx_commit_height "$TX4_RESP")"

TX5_RESP="$("$TM2D" tx-call --rpc-host 127.0.0.1 --rpc-port 27668 --chain-id gnoland-live --from-seed "$ALICE_SEED" --acc-num 0 --seq 4 --pkg-path gno.land/r/demo/counter --func Inc --args 35 --fee 1000ugnot --mode commit 2>&1)" || { echo "FAIL: TX5 command failed: $TX5_RESP" >&2; exit 1; }
echo "  TX5 MsgCall Inc(35) resp: $(echo "$TX5_RESP" | tail -n 1)"
echo "$TX5_RESP" | grep -q '"code":0' || { echo "FAIL: MsgCall Inc(35) failed" >&2; exit 1; }
wait_height 27666 "$(tx_commit_height "$TX5_RESP")"

QEVAL_HEX="$(python3 -c 'print(b"gno.land/r/demo/counter|Get".hex())')"
VMROOT_HEX="$(python3 -c 'print(b"vm/root/gno.land/r/demo/counter".hex())')"
QV_RESP="$(curl -sf "http://127.0.0.1:27666/abci_query?path=vm/qeval&data=$QEVAL_HEX")"
QR_RESP="$(curl -sf "http://127.0.0.1:27666/abci_query?path=vm&data=$VMROOT_HEX")"
echo "  val0 vm/qeval Get():  $QV_RESP"
echo "  val0 vm/root IAVL:    $QR_RESP"
# "42" in ASCII hex is "3432"
echo "$QV_RESP" | grep -q '"value_hex":"3432"' || { echo "FAIL: expected Get()==42 (hex 3432)" >&2; exit 1; }
echo "$QR_RESP" | grep -q '"proof_ok":true' || { echo "FAIL: vm/root IAVL proof failed" >&2; exit 1; }

echo "========================================================================="
echo " [4/7] LIVE kill -9 Crash Test (val3) -> 3/4 Quorum Round-Change -> Reboot"
echo "========================================================================="
H_BEFORE="$(get_height 27666)"
echo "  Killing val3 (pid=$VAL3_PID) at height $H_BEFORE..."
kill -9 "$VAL3_PID"
wait "$VAL3_PID" 2>/dev/null || true

TARGET_OFFLINE=$((H_BEFORE + 3))
echo "  Waiting for remaining 3/4 validators to advance through offline-proposer round-change to height $TARGET_OFFLINE..."
wait_height 27666 "$TARGET_OFFLINE"
echo "  OK: 3/4 cluster survived crash & reached height $(get_height 27666)!"

echo "  Restarting val3 from persisted disk (--home $CLUSTER_DIR/val3)..."
"$TM2D" start --home "$CLUSTER_DIR/val3" --moniker val3 --p2p-port 27659 --rpc-port 27669 --peers "127.0.0.1:27656,127.0.0.1:27657,127.0.0.1:27658" > "$CLUSTER_DIR/val3_restarted.log" 2>&1 &
VAL3_NEW_PID=$!; PIDS+=("$VAL3_NEW_PID")
wait_height 27669 "$TARGET_OFFLINE"
echo "  OK: restarted val3 replayed disk + fast-synced to height $(get_height 27669)!"

echo "========================================================================="
echo " [5/7] Booting 5th Fresh Full Node (sync0) -> Fast-Sync & AppHash Convergence"
echo "========================================================================="
"$TM2D" start --home "$CLUSTER_DIR/sync0" --moniker sync0 --p2p-port 27660 --rpc-port 27670 --peers "127.0.0.1:27656,127.0.0.1:27657" > "$CLUSTER_DIR/sync0.log" 2>&1 &
SYNC0_PID=$!; PIDS+=("$SYNC0_PID")

CHECK_H="$(get_height 27666)"
wait_height 27670 "$CHECK_H"

H0_APP="$(get_apphash_at_block 27666 "$CHECK_H")"
H1_APP="$(get_apphash_at_block 27667 "$CHECK_H")"
H2_APP="$(get_apphash_at_block 27668 "$CHECK_H")"
H3_APP="$(get_apphash_at_block 27669 "$CHECK_H")"
HS_APP="$(get_apphash_at_block 27670 "$CHECK_H")"

echo "  Height $CHECK_H AppHash across all 5 OS processes:"
echo "    val0:  $H0_APP"
echo "    val1:  $H1_APP"
echo "    val2:  $H2_APP"
echo "    val3:  $H3_APP"
echo "    sync0: $HS_APP"

if [ -z "$H0_APP" ] || [ "$H0_APP" != "$H1_APP" ] || [ "$H0_APP" != "$H2_APP" ] || [ "$H0_APP" != "$H3_APP" ] || [ "$H0_APP" != "$HS_APP" ]; then
    echo "FAIL: AppHash divergence across cluster nodes!" >&2
    exit 1
fi

QS_RESP="$(curl -sf "http://127.0.0.1:27670/abci_query?path=auth&data=$BOB_KEY_HEX")"
echo "  sync0 Bob abci_query: $QS_RESP"
echo "$QS_RESP" | grep -q '"proof_ok":true' || { echo "FAIL: sync0 IAVL proof failed" >&2; exit 1; }

QSV_RESP="$(curl -sf "http://127.0.0.1:27670/abci_query?path=vm/qeval&data=$QEVAL_HEX")"
QV3_RESP="$(curl -sf "http://127.0.0.1:27669/abci_query?path=vm/qeval&data=$QEVAL_HEX")"
echo "  val3 (restarted) vm/qeval Get(): $QV3_RESP"
echo "  sync0 (fast-synced) vm/qeval Get(): $QSV_RESP"
echo "$QV3_RESP" | grep -q '"value_hex":"3432"' || { echo "FAIL: restarted val3 GnoVM Get()!=42" >&2; exit 1; }
echo "$QSV_RESP" | grep -q '"value_hex":"3432"' || { echo "FAIL: fast-synced sync0 GnoVM Get()!=42" >&2; exit 1; }

TX3_H="$(echo "$TX3_RESP" | tail -n 1 | python3 -c "import sys,json; print(json.load(sys.stdin)['result']['height'])")"
if [ -n "$GO_BIN" ] && [ -n "$UPSTREAM_GNO" ]; then
    echo "========================================================================="
    echo " [6/7] LIVE MIXED GO PEER <-> LIVE AION CLUSTER (Full Block Sync +"
    echo "       ValidateBasic + Header.Hash + Ed25519 Commit + Live Consensus)"
    echo "========================================================================="
    TX3_BLK_HASH="$(curl -sf "http://127.0.0.1:27666/block?height=$TX3_H" | python3 -c "import sys,json; print(json.load(sys.stdin)['result']['block_id']['hash'])")"
    echo "  Target GnoVM deploy block on val0: height=$TX3_H hash=$TX3_BLK_HASH"

    cat > "$CLUSTER_DIR/tm2_go_live_peer.go" <<'EOF'
package main

import (
	"encoding/hex"
	"encoding/json"
	"fmt"
	"net"
	"os"
	"strconv"
	"sync"
	"time"

	"github.com/gnolang/gno/tm2/pkg/amino"
	_ "github.com/gnolang/gno/tm2/pkg/bft/blockchain"
	cs "github.com/gnolang/gno/tm2/pkg/bft/consensus"
	"github.com/gnolang/gno/tm2/pkg/bft/types"
	"github.com/gnolang/gno/tm2/pkg/crypto/ed25519"
	"github.com/gnolang/gno/tm2/pkg/p2p/conn"
	p2ptypes "github.com/gnolang/gno/tm2/pkg/p2p/types"
)

type genesisVal struct {
	Address string `json:"address"`
	PubKey  struct {
		Value string `json:"value"`
	} `json:"pub_key"`
	Power int64 `json:"power"`
}
type genesisFile struct {
	ChainID    string       `json:"chain_id"`
	Validators []genesisVal `json:"validators"`
}

func main() {
	if len(os.Args) < 5 {
		fmt.Fprintf(os.Stderr, "usage: go_live_peer <addr> <genesis.json> <target_height> <expected_hash>\n")
		os.Exit(1)
	}
	addr := os.Args[1]
	genPath := os.Args[2]
	targetH, _ := strconv.ParseInt(os.Args[3], 10, 64)
	expectedHash := os.Args[4]

	genBytes, err := os.ReadFile(genPath)
	if err != nil {
		fmt.Fprintf(os.Stderr, "read genesis: %v\n", err)
		os.Exit(1)
	}
	var gen genesisFile
	if err := json.Unmarshal(genBytes, &gen); err != nil {
		fmt.Fprintf(os.Stderr, "parse genesis: %v\n", err)
		os.Exit(1)
	}
	goVals := make([]*types.Validator, len(gen.Validators))
	valPubByAddr := make(map[string]ed25519.PubKeyEd25519)
	for i, v := range gen.Validators {
		pkb, err := hex.DecodeString(v.PubKey.Value)
		if err != nil || len(pkb) != 32 {
			fmt.Fprintf(os.Stderr, "bad pubkey %d\n", i)
			os.Exit(1)
		}
		var pk ed25519.PubKeyEd25519
		copy(pk[:], pkb)
		goVals[i] = types.NewValidator(pk, v.Power)
		valPubByAddr[pk.Address().String()] = pk
	}
	valSet := types.NewValidatorSet(goVals)

	c, err := net.DialTimeout("tcp", addr, 3*time.Second)
	if err != nil {
		fmt.Fprintf(os.Stderr, "dial %s failed: %v\n", addr, err)
		os.Exit(1)
	}
	defer c.Close()

	// Layer 1: SecretConnection
	goPriv := ed25519.GenPrivKeyFromSecret([]byte("upstream-go-live-cluster-peer-key!"))
	sc, err := conn.MakeSecretConnection(c, goPriv)
	if err != nil {
		fmt.Fprintf(os.Stderr, "SecretConnection failed: %v\n", err)
		os.Exit(1)
	}

	// Layer 2: NodeInfo (standard TM2 channels ONLY — NO 0x41!)
	ourNI := p2ptypes.NodeInfo{
		NetAddress: &p2ptypes.NetAddress{
			ID:   p2ptypes.ID(goPriv.PubKey().Address().String()),
			IP:   net.ParseIP("127.0.0.1"),
			Port: 27990,
		},
		Network:  gen.ChainID,
		Software: "go-tm2",
		Version:  "v1.0.0-rc.0",
		Channels: []byte{0x20, 0x21, 0x22, 0x23, 0x30, 0x40},
		Moniker:  "go-live-peer",
		Other:    p2ptypes.NodeInfoOther{TxIndex: "on", RPCAddress: "tcp://0.0.0.0:27991"},
	}
	var theirNI p2ptypes.NodeInfo
	errCh := make(chan error, 2)
	go func() { _, e := amino.MarshalSizedWriter(sc, ourNI); errCh <- e }()
	go func() { _, e := amino.UnmarshalSizedReader(sc, &theirNI, 10240); errCh <- e }()
	for i := 0; i < 2; i++ {
		if e := <-errCh; e != nil {
			fmt.Fprintf(os.Stderr, "NodeInfo exchange failed: %v\n", e)
			os.Exit(1)
		}
	}
	if theirNI.Network != gen.ChainID {
		fmt.Fprintf(os.Stderr, "network mismatch: got %q want %q\n", theirNI.Network, gen.ChainID)
		os.Exit(1)
	}

	// Layer 3 & 4: Real Go MConnection over standard TM2 channels
	var mu sync.Mutex
	blocks := make(map[int64]*types.Block)
	propPartRoots := make(map[int64][]byte)
	var gotNRS, gotProp, gotPart, gotVote int
	var verifiedVoteSigs int
	var verifiedPartProofs int
	var mconnErr error

	chDescs := []*conn.ChannelDescriptor{
		{ID: 0x20, Priority: 5, SendQueueCapacity: 64, RecvBufferCapacity: 4096, RecvMessageCapacity: 1 << 20},
		{ID: 0x21, Priority: 10, SendQueueCapacity: 64, RecvBufferCapacity: 65536, RecvMessageCapacity: 2 << 20},
		{ID: 0x22, Priority: 5, SendQueueCapacity: 64, RecvBufferCapacity: 4096, RecvMessageCapacity: 1 << 20},
		{ID: 0x23, Priority: 1, SendQueueCapacity: 64, RecvBufferCapacity: 4096, RecvMessageCapacity: 1 << 20},
		{ID: 0x30, Priority: 5, SendQueueCapacity: 64, RecvBufferCapacity: 4096, RecvMessageCapacity: 1 << 20},
		{ID: 0x40, Priority: 5, SendQueueCapacity: 64, RecvBufferCapacity: 65536, RecvMessageCapacity: 4 << 20},
	}

	onRecv := func(chID byte, msgBytes []byte) {
		var msg any
		if err := amino.Unmarshal(msgBytes, &msg); err != nil {
			// Mempool raw tx on 0x30 is not Amino Any; ignore non-Any on 0x30
			if chID != 0x30 {
				mu.Lock()
				mconnErr = fmt.Errorf("ch 0x%02x amino.Unmarshal failed: %v (len=%d hex=%x)", chID, err, len(msgBytes), msgBytes[:min(32, len(msgBytes))])
				mu.Unlock()
			}
			return
		}
		mu.Lock()
		defer mu.Unlock()
		switch m := msg.(type) {
		case *cs.NewRoundStepMessage:
			gotNRS++
		case *cs.ProposalMessage:
			gotProp++
			if m.Proposal != nil && len(m.Proposal.BlockID.PartsHeader.Hash) == 32 {
				propPartRoots[m.Proposal.Height] = m.Proposal.BlockID.PartsHeader.Hash
			}
		case *cs.BlockPartMessage:
			gotPart++
			if m.Part != nil && m.Part.ValidateBasic() == nil {
				root := propPartRoots[m.Height]
				if len(root) == 32 {
					if err := m.Part.Proof.Verify(root, m.Part.Bytes); err == nil {
						verifiedPartProofs++
					}
				} else if m.Part.Proof.Total == 1 {
					if err := m.Part.Proof.Verify(m.Part.Proof.LeafHash, m.Part.Bytes); err == nil {
						verifiedPartProofs++
					}
				}
			}
		case *cs.VoteMessage:
			gotVote++
			if m.Vote != nil {
				if pk, ok := valPubByAddr[m.Vote.ValidatorAddress.String()]; ok {
					if err := m.Vote.Verify(gen.ChainID, pk); err == nil {
						verifiedVoteSigs++
					}
				}
			}
		default:
			// Check if Blockchain BlockResponse via Amino JSON inspection (unexported Go type)
			j := amino.MustMarshalJSON(msg)
			var probe struct {
				Block json.RawMessage `json:"Block"`
			}
			if json.Unmarshal(j, &probe) == nil && len(probe.Block) > 4 && string(probe.Block) != "null" {
				var blk types.Block
				if err := amino.UnmarshalJSON(probe.Block, &blk); err == nil && blk.Height > 0 {
					blocks[blk.Height] = &blk
				}
			}
		}
	}
	onErr := func(e error) {
		mu.Lock()
		if mconnErr == nil {
			mconnErr = e
		}
		mu.Unlock()
	}

	mc := conn.NewMConnection(sc, chDescs, onRecv, onErr)
	if err := mc.Start(); err != nil {
		fmt.Fprintf(os.Stderr, "MConnection.Start failed: %v\n", err)
		os.Exit(1)
	}
	defer mc.Stop()

	// Send real upstream Go /tm.StatusRequest + /tm.BlockRequest(targetH) + /tm.BlockRequest(targetH+1)
	sendBC := func(jsonStr string) {
		var m any
		if err := amino.UnmarshalJSON([]byte(jsonStr), &m); err != nil {
			fmt.Fprintf(os.Stderr, "marshal bc req: %v\n", err)
			os.Exit(1)
		}
		if !mc.Send(0x40, amino.MustMarshalAny(m)) {
			fmt.Fprintf(os.Stderr, "mc.Send(0x40) failed\n")
			os.Exit(1)
		}
	}
	sendBC(`{"@type":"/tm.StatusRequest","Height":"0"}`)
	sendBC(fmt.Sprintf(`{"@type":"/tm.BlockRequest","Height":"%d"}`, targetH))
	sendBC(fmt.Sprintf(`{"@type":"/tm.BlockRequest","Height":"%d"}`, targetH+1))

	deadline := time.Now().Add(8 * time.Second)
	for time.Now().Before(deadline) {
		mu.Lock()
		b1 := blocks[targetH]
		b2 := blocks[targetH+1]
		vsigs := verifiedVoteSigs
		errNow := mconnErr
		mu.Unlock()
		if errNow != nil {
			fmt.Fprintf(os.Stderr, "MConnection error: %v\n", errNow)
			os.Exit(1)
		}
		if b1 != nil && b2 != nil && vsigs > 0 && gotProp > 0 && gotPart > 0 {
			break
		}
		time.Sleep(100 * time.Millisecond)
	}

	mu.Lock()
	b1 := blocks[targetH]
	b2 := blocks[targetH+1]
	nNRS, nProp, nPart, nVote, nVSigs, nPartsOK := gotNRS, gotProp, gotPart, gotVote, verifiedVoteSigs, verifiedPartProofs
	errFinal := mconnErr
	mu.Unlock()

	if errFinal != nil {
		fmt.Fprintf(os.Stderr, "MConnection error: %v\n", errFinal)
		os.Exit(1)
	}
	if b1 == nil || b2 == nil {
		fmt.Fprintf(os.Stderr, "did not receive both blocks %d and %d from live Aion val0\n", targetH, targetH+1)
		os.Exit(1)
	}
	if err := b1.ValidateBasic(); err != nil {
		fmt.Fprintf(os.Stderr, "upstream Go b1.ValidateBasic() FAILED: %v\n", err)
		os.Exit(1)
	}
	if err := b2.ValidateBasic(); err != nil {
		fmt.Fprintf(os.Stderr, "upstream Go b2.ValidateBasic() FAILED: %v\n", err)
		os.Exit(1)
	}
	goHash := hex.EncodeToString(b1.Hash())
	if goHash != expectedHash {
		fmt.Fprintf(os.Stderr, "Block %d Hash MISMATCH: go=%s aion_rpc=%s\n", targetH, goHash, expectedHash)
		os.Exit(1)
	}
	if len(b1.Data.Txs) == 0 {
		fmt.Fprintf(os.Stderr, "expected GnoVM tx inside block %d\n", targetH)
		os.Exit(1)
	}
	// Verify full +2/3 BFT2 Commit (BlockID + 64 KiB PartSetHeader + Header.Hash + Ed25519 Precommit Quorum)
	// using upstream Go's REAL `ValidatorSet.VerifyCommit`!
	b1BID := types.BlockID{
		Hash:        b1.Hash(),
		PartsHeader: b1.MakePartSet(types.BlockPartSizeBytes).Header(),
	}
	if err := valSet.VerifyCommit(gen.ChainID, b1BID, targetH, b2.LastCommit); err != nil {
		fmt.Fprintf(os.Stderr, "upstream Go valSet.VerifyCommit FAILED: %v\n", err)
		os.Exit(1)
	}
	validCommitSigs := 0
	for _, pc := range b2.LastCommit.Precommits {
		if pc != nil {
			validCommitSigs++
		}
	}
	if nVSigs == 0 {
		fmt.Fprintf(os.Stderr, "expected >=1 live Go-verified consensus Vote signature, got 0 (votes=%d)\n", nVote)
		os.Exit(1)
	}
	if nPartsOK == 0 {
		fmt.Fprintf(os.Stderr, "expected >=1 live Go-verified BlockPart Merkle proof, got 0 (parts=%d)\n", nPart)
		os.Exit(1)
	}
	fmt.Printf("  OK: Upstream Go live peer synced Block %d & %d from LIVE Aion val0 (%s)!\n", targetH, targetH+1, theirNI.Moniker)
	fmt.Printf("      - Go ValidateBasic() == nil on both blocks (b%d has %d GnoVM tx)\n", targetH, len(b1.Data.Txs))
	fmt.Printf("      - Go Header.Hash() == Aion RPC Hash: %s\n", goHash)
	fmt.Printf("      - Go valSet.VerifyCommit() == nil (%d/4 real Ed25519 Precommit sigs + 64 KiB PartSetHeader verified!)\n", validCommitSigs)
	fmt.Printf("      - Live Go-decoded consensus gossip: NRS=%d Prop=%d Part=%d(ok=%d) Vote=%d(sig_ok=%d)\n", nNRS, nProp, nPart, nPartsOK, nVote, nVSigs)
}
EOF
    (cd "$UPSTREAM_GNO" && "$GO_BIN" run "$CLUSTER_DIR/tm2_go_live_peer.go" "127.0.0.1:27656" "$CLUSTER_DIR/val0/config/genesis.json" "$TX3_H" "$TX3_BLK_HASH")
else
    echo "========================================================================="
    echo " [6/7] SKIPPED: Upstream Go Live Peer Interop (set GNOROOT_DIR to enable)"
    echo "========================================================================="
fi

echo "========================================================================="
echo " [7/7] Ecosystem Gate: Live RFC 6455 /websocket + /tx_search + Keys CLI"
echo "========================================================================="
# 1. Live /tx_search & /consensus_state against running val0
TS_RESP="$(curl -sf "http://127.0.0.1:27666/tx_search?query=tx.height%3D${TX3_H}&page=1&per_page=10")"
CS_RESP="$(curl -sf "http://127.0.0.1:27666/consensus_state")"
echo "  val0 /tx_search (height=${TX3_H}): $TS_RESP"
echo "  val0 /consensus_state:         $CS_RESP"
echo "$TS_RESP" | grep -q '"total_count":1' || { echo "FAIL: /tx_search did not find deployed GnoVM tx!" >&2; exit 1; }
echo "$CS_RESP" | grep -q '"height/round/step"' || { echo "FAIL: /consensus_state missing height/round/step!" >&2; exit 1; }

# 2. Live RFC 6455 WebSocket /websocket subscription to tm.event='NewBlock' on running val0!
python3 - <<'PY'
import base64, hashlib, json, os, socket, struct, sys

s = socket.create_connection(("127.0.0.1", 27666), timeout=5)
key = base64.b64encode(os.urandom(16)).decode()
req = (
    "GET /websocket HTTP/1.1\r\n"
    "Host: 127.0.0.1:27666\r\n"
    "Upgrade: websocket\r\n"
    "Connection: Upgrade\r\n"
    f"Sec-WebSocket-Key: {key}\r\n"
    "Sec-WebSocket-Version: 13\r\n\r\n"
)
s.sendall(req.encode())
hdr = s.recv(4096).decode()
exp_acc = base64.b64encode(hashlib.sha1((key + "258EAFA5-E914-47DA-95CA-C5AB0DC85B11").encode()).digest()).decode()
assert "101 Switching Protocols" in hdr, f"bad ws upgrade: {hdr}"
assert exp_acc in hdr, f"bad Sec-WebSocket-Accept: {hdr}"

def ws_send_text(sock, text):
    data = text.encode()
    mask = os.urandom(4)
    hdr_b = bytearray([0x81])
    if len(data) <= 125:
        hdr_b.append(0x80 | len(data))
    else:
        hdr_b.append(0x80 | 126)
        hdr_b.extend(struct.pack("!H", len(data)))
    hdr_b.extend(mask)
    masked = bytes(b ^ mask[i % 4] for i, b in enumerate(data))
    sock.sendall(bytes(hdr_b) + masked)

def ws_recv_text(sock):
    def read_n(n):
        buf = b""
        while len(buf) < n:
            c = sock.recv(n - len(buf))
            if not c:
                raise EOFError("ws closed")
            buf += c
        return buf
    b0, b1 = read_n(2)
    ln = b1 & 0x7f
    if ln == 126:
        ln = struct.unpack("!H", read_n(2))[0]
    elif ln == 127:
        ln = struct.unpack("!Q", read_n(8))[0]
    return read_n(ln).decode()

ws_send_text(s, json.dumps({
    "jsonrpc": "2.0",
    "id": "sub1",
    "method": "subscribe",
    "params": {"query": "tm.event='NewBlock'"},
}))
ack = ws_recv_text(s)
assert '"id":"sub1"' in ack and '"result":{}' in ack, f"bad subscribe ack: {ack}"
ev = ws_recv_text(s)
assert "tendermint/event/NewBlock" in ev, f"expected NewBlock event, got: {ev}"
print(f"  OK: Live RFC 6455 /websocket received real-time NewBlock event: {ev}")
s.close()
PY

# 3. Encrypted gnokey-compatible BIP-39/BIP-32 secp256k1 Keystore CLI (GnoLand test1 golden address!)
TEST1_MNEMONIC="source bonus chronic canvas draft south burst lottery vacant surface solve popular case indicate oppose farm nothing bullet exhibit title speed wink action roast"
KEYS_ADD="$("$TM2D" keys add --home "$CLUSTER_DIR/keystore" --name test1 --mnemonic "$TEST1_MNEMONIC" --password "aion-gnokey-pw")"
KEYS_SHOW="$("$TM2D" keys show --home "$CLUSTER_DIR/keystore" --name test1)"
KEYS_LIST="$("$TM2D" keys list --home "$CLUSTER_DIR/keystore")"
echo "  tm2d keys add:  $KEYS_ADD"
echo "  tm2d keys list: $KEYS_LIST"
echo "$KEYS_ADD" | grep -q "g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5" || { echo "FAIL: keys add address mismatch!" >&2; exit 1; }
echo "$KEYS_SHOW" | grep -q "g1jg8mtutu9khhfwc4nxmuhcpftf0pajdhfvsqf5" || { echo "FAIL: keys show address mismatch!" >&2; exit 1; }
echo "$KEYS_LIST" | grep -q '"name":"test1"' || { echo "FAIL: keys list missing test1!" >&2; exit 1; }

if [ "$GO_INTEROP_RAN" -eq 1 ]; then
    GO_STATUS="Go STS+MConn+Live Peer Interop: VERIFIED"
else
    GO_STATUS="Go Interop: SKIPPED (set GNOROOT_DIR to enable)"
fi
echo "========================================================================="
echo "OK: REAL 5-PROCESS TM2 CLUSTER PASSED ($GO_STATUS"
echo "    + Live TCP BFT2 + GnoVM Realms + IAVL Proofs + kill -9 +"
echo "    5th Node Fast-Sync + Live /websocket + /tx_search + BIP39/secp256k1)"
echo "========================================================================="
