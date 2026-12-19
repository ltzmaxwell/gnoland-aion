#!/usr/bin/env bash
set -euo pipefail

# Hard guard: kill -9 crash recovery & hostile-peer P2P/RPC stress are CI-only.
if [[ "${CI:-}" != "true" && "${ALLOW_CI_FAULTS:-}" != "1" ]]; then
    echo "Refusing to run kill -9 / hostile-peer faults locally; CI only (set CI=true or ALLOW_CI_FAULTS=1)." >&2
    exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
BASE="${FAULT_PORT_BASE:-46900}"
SNAP_INT="${FAULT_SNAPSHOT_INTERVAL:-5}"
BLOCK_MS="${FAULT_BLOCK_MS:-250}"
RSS_MAX_MB="${FAULT_RSS_MAX_MB:-256}"
HOSTILE_SEC="${FAULT_HOSTILE_SEC:-12}"

CHAIN="aion-fault"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/aion_fault.XXXXXX")"
PIDS=("" "" "" "")
NAMES=("val0" "val1" "val2" "val3")
ATTACK_PID=""

cleanup() {
    if [[ -n "$ATTACK_PID" ]]; then
        kill -TERM "$ATTACK_PID" 2>/dev/null || true
        wait "$ATTACK_PID" 2>/dev/null || true
    fi
    for p in "${PIDS[@]}"; do
        if [[ -n "$p" ]]; then kill -TERM "$p" 2>/dev/null || true; fi
    done
    sleep 0.3
    for p in "${PIDS[@]}"; do
        if [[ -n "$p" ]]; then
            kill -KILL "$p" 2>/dev/null || true
            wait "$p" 2>/dev/null || true
        fi
    done
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    for i in 0 1 2 3; do
        echo "--- ${NAMES[i]}.log ---" >&2
        tail -n 20 "$TMP/node$i.log" 2>/dev/null | cut -c1-300 >&2 || true
    done
    exit 1
}

[[ -x "$GNOLAND" && -x "$GNOKEY" ]] || fail "build bin/gnoland and bin/gnokey first (scripts/verify_aionland.sh)"

PEERS=""
for i in 0 1 2 3; do PEERS="$PEERS${PEERS:+,}$((BASE + 10 * i))"; done

start_node() {
    local i="$1"
    "$GNOLAND" start --chain-id "$CHAIN" --val-count 4 --val-index "$i" \
        --snapshot-interval "$SNAP_INT" \
        --rpc-port $((BASE + 10 * i + 1)) --p2p-port $((BASE + 10 * i)) --peers "$PEERS" \
        --data-dir "$TMP/node$i" --block-ms "$BLOCK_MS" >>"$TMP/node$i.log" 2>&1 &
    PIDS[i]=$!
}

kill9_node() {
    local i="$1"
    if [[ -n "${PIDS[i]}" ]]; then
        kill -KILL "${PIDS[i]}" 2>/dev/null || true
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
    for i in 0 1 2 3; do
        [[ -n "${PIDS[i]}" ]] || continue
        local hi
        hi="$(height "$i")"
        [[ "$hi" -ge 1 ]] || fail "$label: ${NAMES[i]} height is 0"
        if [[ "$hi" -lt "$min_h" ]]; then min_h="$hi"; fi
    done
    local ref=""
    for i in 0 1 2 3; do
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

# Asserts blocks.wal lines == blockstore.db.idx / 24 == live height on node $1 (race-free sandwich).
assert_disk_integrity() {
    local idx="$1" label="$2"
    python3 - "$TMP/node$idx" "http://127.0.0.1:$((BASE + 10 * idx + 1))/status" "$label" <<'PY'
import json, os, sys, time, urllib.request

ddir, url, label = sys.argv[1], sys.argv[2], sys.argv[3]
wal_p = os.path.join(ddir, "blocks.wal")
idx_p = os.path.join(ddir, "blockstore.db.idx")

def get_h():
    with urllib.request.urlopen(url, timeout=3) as resp:
        return int(json.load(resp)["result"]["sync_info"]["latest_block_height"])

last_obs = None
for _ in range(30):
    h1 = get_h()
    with open(wal_p, "rb") as fh:
        wal_lines = sum(1 for _ in fh)
    idx_bytes = os.path.getsize(idx_p)
    h2 = get_h()
    last_obs = (h1, h2, wal_lines, idx_bytes)
    if h1 == h2 and h1 > 0 and idx_bytes % 24 == 0:
        idx_entries = idx_bytes // 24
        if wal_lines == idx_entries and wal_lines == h1:
            print(f"  [disk_ok:{label}] height={h1} wal_lines={wal_lines} idx_entries={idx_entries}")
            sys.exit(0)
    time.sleep(0.06)
sys.exit(f"{label}: disk mismatch did not settle (h1,h2,wal_lines,idx_bytes)={last_obs}")
PY
}

query_counter() {
    local idx="$1"
    local ep ed
    ep="$(python3 -c 'import urllib.parse; print(urllib.parse.quote("vm/qeval", safe=""))')"
    ed="$(python3 -c 'import urllib.parse; print(urllib.parse.quote("gno.land/r/charlie/faultcounter.Get()", safe=""))')"
    rpc "$idx" "/abci_query_raw?path=$ep&data=$ed" | python3 -c '
import re, sys
m = re.search(r"-?\d+", sys.stdin.read())
print(int(m.group(0)) if m else -1)
' 2>/dev/null || echo -1
}

confirm_tx_output() {
    local what="$1" out="$2" th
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

send_and_confirm() {
    local what="$1"; shift
    local out
    out="$("$GNOKEY" maketx "$@" 2>&1)" || fail "$what: $out"
    confirm_tx_output "$what" "$out"
}

# Wait for a height with all 4 validators signing so VAL2_ADDR diff is unambiguous.
wait_all4_signed_height() {
    for _ in $(seq 1 60); do
        local h cnt
        h="$(height 0)"
        if [[ "$h" -ge 1 ]]; then
            cnt="$(wal_signers "$h" | wc -l | tr -d ' \t\n')"
            if [[ "$cnt" -eq 4 ]]; then
                echo "$h"
                return 0
            fi
        fi
        sleep 0.2
    done
    fail "never observed a 4-signer block before cycle 1 kill"
}

# Wait for val2 to catch up past val0's live height, then verify 3 consecutive post-catchup commits.
verify_val2_rejoined_and_signed() {
    local label="$1"
    for _ in $(seq 1 80); do
        local h0 h2
        h0="$(height 0)"
        h2="$(height 2)"
        if [[ "$h2" -ge "$h0" && "$h2" -gt 0 ]]; then break; fi
        kill -0 "${PIDS[2]}" 2>/dev/null || fail "val2 exited during catchup ($label)"
        sleep 0.2
    done
    local c_start
    c_start="$(height 2)"
    wait_height 0 $((c_start + 5)) "val0 advancing 5 blocks after $label catchup"
    wait_height 2 $((c_start + 5)) "val2 advancing 5 blocks after $label catchup"
    for off in 2 3 4; do
        if ! wal_signers "$((c_start + off))" | grep -qx "$VAL2_ADDR"; then
            fail "val2 ($VAL2_ADDR) did not sign commit height $((c_start + off)) after $label recovery"
        fi
    done
}

echo "========================================================================="
echo " Aion.land CI Fault Suite (kill -9 crash recovery + hostile P2P/RPC)"
echo "========================================================================="

for i in 0 1 2 3; do start_node "$i"; done
wait_height 0 2 "initial cluster"
for i in 1 2 3; do wait_height "$i" 2 "val$i initial sync"; done

cat >"$TMP/faultcounter.gno" <<'GNO'
package faultcounter

var count int

func Incr(n int) int {
	count = count + n
	return count
}

func Get() int { return count }
func Render(path string) string { return "fault" }
GNO

RPC0="127.0.0.1:$((BASE + 1))"
send_and_confirm "deploy faultcounter" addpkg --remote "$RPC0" --broadcast \
    aion-dev-charlie "$CHAIN" gno.land/r/charlie/faultcounter "$TMP/faultcounter.gno"
EXPECTED_COUNT=0

# --- Test 1, Cycle 1: kill -9 val2 mid-tx block ---
echo "[1/3] kill -9 crash recovery cycle 1 (mid-tx block)..."
send_and_confirm "pre-crash incr 1" call --remote "$RPC0" --broadcast \
    aion-dev-charlie "$CHAIN" gno.land/r/charlie/faultcounter Incr 1
EXPECTED_COUNT=$((EXPECTED_COUNT + 1))
H_ALL4="$(wait_all4_signed_height)"

# Fire a live tx in the background and SIGKILL val2 while the block is in flight, then confirm tx.
"$GNOKEY" maketx call --remote "$RPC0" --broadcast \
    aion-dev-charlie "$CHAIN" gno.land/r/charlie/faultcounter Incr 1 >"$TMP/bg_tx.out" 2>&1 &
TX_BG_PID=$!
sleep 0.05
kill9_node 2
wait "$TX_BG_PID" || fail "background incr during kill -9 cycle 1 failed: $(cat "$TMP/bg_tx.out")"
confirm_tx_output "background incr during kill -9 cycle 1" "$(cat "$TMP/bg_tx.out")"
EXPECTED_COUNT=$((EXPECTED_COUNT + 1))

DEAD1_H="$(height 0)"
wait_height 0 $((DEAD1_H + 3)) "cluster advance while val2 killed (cycle 1)"
DOWN1_H="$(height 0)"
VAL2_ADDR="$(comm -23 <(wal_signers "$H_ALL4" | sort -u) <(wal_signers "$DOWN1_H" | sort -u) | head -n 1)"
[[ -n "$VAL2_ADDR" ]] || fail "could not determine val2 signer address across kill -9 cycle 1"
check_convergence "cycle1-val2-down"

start_node 2
verify_val2_rejoined_and_signed "cycle1"
assert_disk_integrity 2 "cycle1-val2-recovered"
check_convergence "cycle1-recovered"

# --- Test 1, Cycle 2: kill -9 val2 around snapshot height ---
echo "[2/3] kill -9 crash recovery cycle 2 (around snapshot height)..."
send_and_confirm "pre-snap incr" call --remote "$RPC0" --broadcast \
    aion-dev-charlie "$CHAIN" gno.land/r/charlie/faultcounter Incr 1
EXPECTED_COUNT=$((EXPECTED_COUNT + 1))
CUR_H="$(height 2)"
SNAP_TARGET=$(( ((CUR_H / SNAP_INT) + 1) * SNAP_INT ))
if [[ $((SNAP_TARGET - CUR_H)) -lt 2 ]]; then
    SNAP_TARGET=$((SNAP_TARGET + SNAP_INT))
fi
wait_height 2 "$SNAP_TARGET" "val2 reaching snapshot height $SNAP_TARGET"
kill9_node 2

DEAD2_H="$(height 0)"
send_and_confirm "while-val2-down incr" call --remote "$RPC0" --broadcast \
    aion-dev-charlie "$CHAIN" gno.land/r/charlie/faultcounter Incr 1
EXPECTED_COUNT=$((EXPECTED_COUNT + 1))
wait_height 0 $((DEAD2_H + 3)) "cluster advance while val2 killed (cycle 2)"
check_convergence "cycle2-val2-down"

start_node 2
verify_val2_rejoined_and_signed "cycle2"
assert_disk_integrity 2 "cycle2-val2-recovered"
check_convergence "cycle2-recovered"

# --- Test 2: Hostile-network / malformed-peer P2P & RPC stress ---
echo "[3/3] hostile-peer P2P & RPC stress (${HOSTILE_SEC}s)..."
H_HOSTILE_START="$(height 0)"

python3 - "$BASE" "$HOSTILE_SEC" <<'PY' &
import os, socket, struct, sys, threading, time

base = int(sys.argv[1])
dur = float(sys.argv[2])
deadline = time.time() + dur
p2p_ports = [base + 10 * i for i in range(4)]
rpc_ports = [base + 10 * i + 1 for i in range(4)]
big_str = "a" * 262144
big_json = ('{"jsonrpc":"2.0","id":"dos","method":"abci_query","params":{"path":"' + big_str + '"}}').encode()
big_hdr = b"GET /status HTTP/1.1\r\n" + (b"X-Pad: " + b"A" * 1000 + b"\r\n") * 40 + b"\r\n"

def rst_close(s):
    try:
        s.setsockopt(socket.SOL_SOCKET, socket.SO_LINGER, struct.pack("ii", 1, 0))
    except OSError:
        pass
    try:
        s.close()
    except OSError:
        pass

def p2p_attacker(wid):
    idx = wid
    while time.time() < deadline:
        port = p2p_ports[idx % 4]
        mode = idx % 4
        idx += 1
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(0.5)
        try:
            s.connect(("127.0.0.1", port))
            if mode == 0:
                s.sendall(os.urandom(128))
            elif mode == 1:
                s.sendall(b"\xff\xff\xff\xff" + b"\x0f" * 64)
            elif mode == 2:
                # Valid 3B STS header + truncated ephemeral key + immediate TCP RST
                s.sendall(b"\x22\x0a\x20" + os.urandom(10))
                rst_close(s)
                continue
            else:
                # Silent slowloris peer held briefly then RST
                time.sleep(0.15)
                rst_close(s)
                continue
            try:
                s.recv(64)
            except OSError:
                pass
        except OSError:
            pass
        finally:
            try:
                s.close()
            except OSError:
                pass
        time.sleep(0.03)

def rpc_attacker(wid):
    idx = wid
    while time.time() < deadline:
        port = rpc_ports[idx % 4]
        mode = idx % 5
        idx += 1
        s = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        s.settimeout(1.0)
        try:
            s.connect(("127.0.0.1", port))
            if mode == 0:
                s.sendall(b"GARBAGE\r\nNO_METHOD\r\n\r\n")
            elif mode == 1:
                s.sendall(b"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: 9999999999\r\n\r\n{}")
            elif mode == 2:
                req = (f"POST / HTTP/1.1\r\nHost: localhost\r\nContent-Length: {len(big_json)}\r\n\r\n").encode() + big_json
                s.sendall(req)
            elif mode == 3:
                s.sendall(big_hdr)
            else:
                # Abrupt RST mid-RPC to exercise P0 SIGPIPE survival
                s.sendall(b"GET /block?height=1 HTTP/1.1\r\nHost: localhost\r\n\r\n")
                rst_close(s)
                continue
            try:
                s.recv(512)
            except OSError:
                pass
        except OSError:
            pass
        finally:
            try:
                s.close()
            except OSError:
                pass
        time.sleep(0.03)

threads = [threading.Thread(target=p2p_attacker, args=(i,)) for i in range(4)]
threads += [threading.Thread(target=rpc_attacker, args=(i,)) for i in range(4)]
for t in threads:
    t.start()
for t in threads:
    t.join()
PY
ATTACK_PID=$!

# Confirm live txs continue landing while hostile P2P & RPC stress runs.
for step in 1 2 3; do
    sleep 2
    send_and_confirm "under-attack incr $step" call --remote "$RPC0" --broadcast \
        aion-dev-charlie "$CHAIN" gno.land/r/charlie/faultcounter Incr 1
    EXPECTED_COUNT=$((EXPECTED_COUNT + 1))
done

wait "$ATTACK_PID"
ATTACK_PID=""

# Verify all 4 validators survived, advanced >= 5 blocks, converged, matched state, and kept bounded RSS.
for i in 0 1 2 3; do
    kill -0 "${PIDS[$i]}" 2>/dev/null || fail "${NAMES[$i]} died during hostile-peer stress"
done
wait_height 0 $((H_HOSTILE_START + 5)) "post-hostile block progress"
FINAL_H="$(height 0)"
for i in 1 2 3; do
    wait_height "$i" "$FINAL_H" "val$i post-hostile catchup"
done
check_convergence "post-hostile"

RSS_LIMIT_KB=$((RSS_MAX_MB * 1024))
for i in 0 1 2 3; do
    c="$(query_counter "$i")"
    [[ "$c" -eq "$EXPECTED_COUNT" ]] || fail "${NAMES[$i]} counter=$c expected=$EXPECTED_COUNT"
    rk="$(rss_kb "$i")"
    [[ "$rk" -gt 0 && "$rk" -le "$RSS_LIMIT_KB" ]] || fail "${NAMES[$i]} RSS ${rk} KiB exceeds cap ${RSS_LIMIT_KB} KiB"
    echo "  [alive:${NAMES[$i]}] height=$(height "$i") counter=$c rss_kb=$rk"
done

echo "CI_FAULT_SUITE_PASS"
