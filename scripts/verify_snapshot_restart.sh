#!/usr/bin/env bash
set -euo pipefail

# A validator restarts from its newest snapshot, re-executes only later blocks,
# catches up, signs again and matches a full node; a bad snapshot version stops it.
# 4 validators + 1 full node (no snapshots). Nodes are stopped only with SIGTERM.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
BASE="${SNAP_PORT_BASE:-24300}"   # p2p = BASE+10*i, rpc = BASE+10*i+1, i = 0..4 (outside Linux 32768..60999 ephemeral range)
CHAIN=snap-restart
TMP="$(mktemp -d "${TMPDIR:-/tmp}/snap_restart.XXXXXX")"
PIDS=("" "" "" "" "")

cleanup() {
    chmod 644 "$TMP/node3/snapshots/5.snap" 2>/dev/null || true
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
    for i in 0 1 2 3 4; do echo "--- node$i.log ---" >&2; tail -n 12 "$TMP/node$i.log" 2>/dev/null | cut -c1-300 >&2 || true; done
    exit 1
}

[[ -x "$GNOLAND" && -x "$GNOKEY" ]] || fail "build bin/gnoland and bin/gnokey first (scripts/verify_aionland.sh)"

PEERS=""
for i in 0 1 2 3 4; do PEERS="$PEERS${PEERS:+,}$((BASE + 10 * i))"; done

start_node() {
    local i="$1" extra=()
    if [[ "$i" -eq 4 ]]; then extra=(--full-node --snapshot-interval 0); else extra=(--val-index "$i" --snapshot-interval 5); fi
    "$GNOLAND" start --chain-id "$CHAIN" --val-count 4 "${extra[@]}" \
        --rpc-port $((BASE + 10 * i + 1)) --p2p-port $((BASE + 10 * i)) --peers "$PEERS" \
        --data-dir "$TMP/node$i" --block-ms 500 >>"$TMP/node$i.log" 2>&1 &
    PIDS[i]=$!
}

stop_node() {
    local i="$1"
    kill -TERM "${PIDS[i]}" 2>/dev/null || true
    wait "${PIDS[i]}" 2>/dev/null || true
    PIDS[i]=""
}

rpc() { curl -sf --max-time 10 "http://127.0.0.1:$((BASE + 10 * $1 + 1))$2" 2>/dev/null; }

height() {
    rpc "$1" /status | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0
}

wait_height() {  # node, height, what
    for _ in $(seq 1 360); do
        [[ "$(height "$1")" -ge "$2" ]] && return 0
        if [[ -n "${PIDS[$1]}" ]] && ! kill -0 "${PIDS[$1]}" 2>/dev/null; then fail "node$1 exited while waiting for $3"; fi
        sleep 0.25
    done
    fail "node$1 did not reach height $2 ($3), at $(height "$1")"
}

# Each tx waits two blocks, so the next one from the same account reads the new sequence.
tx() {
    local what="$1" out h0; shift
    h0="$(height 0)"
    out="$("$GNOKEY" maketx "$@" 2>&1)" || fail "$what: $out"
    wait_height 0 $((h0 + 2)) "$what"
}
send() { tx "bank send $1" send --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-alice "$CHAIN" "$BOB" "$1ugnot"; }
incr() { tx "call Incr" call --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/snapcounter Incr; }

# app hash per height from one node's own records: "h app_hash" lines
app_hashes() {
    rpc "$1" "/blocks?limit=100000" | python3 -c 'import json,sys
for b in json.load(sys.stdin): print(b["height"], b["app_hash"])' | sort -n
}

echo "[1/6] start 4 validators (snapshot every 5 blocks) and a full node (none)"
for i in 0 1 2 3 4; do start_node "$i"; done
wait_height 0 2 "first blocks"
BOB="$("$GNOKEY" addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[[ -n "$BOB" ]] || fail "no bob address"

echo "[2/6] bank sends, deploy a counter realm, call it; run to height >= 12"
cat >"$TMP/snapcounter.gno" <<'GNO'
package snapcounter

var count int

func Incr() int {
	count = count + 1
	return count
}

func Render(path string) string { return "count" }
GNO
send 1001
tx "addpkg" addpkg --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-charlie "$CHAIN" gno.land/r/charlie/snapcounter "$TMP/snapcounter.gno"
incr
send 1002
incr
wait_height 1 6 "validator 1's first snapshot"
# A bad line in validator 1's snapshot list must not stop its later snapshots.
printf '999999\njunk\n' >>"$TMP/node1/snapshots/heights"
wait_height 2 12 "height 12"
# An intact snapshot the node cannot read must survive later writes, with a warning.
[[ -f "$TMP/node3/snapshots/5.snap" ]] || fail "validator 3 has no snapshot at height 5"
chmod 000 "$TMP/node3/snapshots/5.snap"
ls "$TMP/node2/snapshots/" | grep -q '^10\.snap$' || fail "validator 2 wrote no snapshot at height 10: $(ls "$TMP/node2/snapshots/" 2>&1 | tr '\n' ' ')"
[[ ! -d "$TMP/node4/snapshots" ]] || [[ -z "$(ls "$TMP/node4/snapshots")" ]] || fail "full node wrote snapshots with --snapshot-interval 0"

echo "[3/6] stop validator 2 (SIGTERM); the other three commit >= 3 blocks"
stop_node 2
TIP=$(( $(wc -c <"$TMP/node2/blockstore.db.idx") / 24 ))
echo "  validator 2 stopped at height $TIP"
send 1003
incr
wait_height 0 $((TIP + 3)) "3 blocks without validator 2"
DOWN_H="$(height 0)"

echo "[4/6] restart validator 2 from its newest snapshot"
: >"$TMP/node2.log"
start_node 2
wait_height 2 "$DOWN_H" "fast-sync after restart"
LOADED="$(sed -n 's/.*loaded snapshot at height \([0-9]*\).*/\1/p' "$TMP/node2.log" | head -n 1)"
REEXEC="$(sed -n 's/.*re-executed \([0-9]*\) blocks.*/\1/p' "$TMP/node2.log" | head -n 1)"
[[ -n "$LOADED" && "$LOADED" -ge 10 ]] || fail "log has no 'loaded snapshot at height N' with N >= 10 (got '$LOADED')"
[[ -n "$REEXEC" && "$REEXEC" -le 3 && "$REEXEC" -eq $((TIP - LOADED)) ]] ||
    fail "re-executed '$REEXEC' blocks, want $((TIP - LOADED)) (tip $TIP - snapshot $LOADED) and <= 3"
echo "  loaded snapshot at height $LOADED, re-executed $REEXEC blocks, fast-synced to $(height 2)"
wait_height 4 "$(height 2)" "full node catch-up"
# Lookups at or below the snapshot answer like the full node, which ran every block.
OLD_TXS="$(rpc 4 "/txs?limit=100" | python3 -c 'import json,sys
for t in json.load(sys.stdin):
    if t["height"] <= int(sys.argv[1]): print(t["hash"])' "$LOADED")" || fail "full node /txs?limit=100 failed"
[[ -n "$OLD_TXS" ]] || fail "no tx at or below the snapshot height $LOADED"
for th in $OLD_TXS; do
    a="$(rpc 2 "/tx?hash=$th")" || fail "validator 2: /tx?hash=$th failed: $a"
    b="$(rpc 4 "/tx?hash=$th")" || fail "full node 4: /tx?hash=$th failed: $b"
    [[ "$a" == "$b" ]] || fail "validator 2 /tx?hash=$th differs from the full node: $a vs $b"
done
for h in $(seq 1 "$LOADED"); do
    req="{\"jsonrpc\":\"2.0\",\"id\":\"1\",\"method\":\"block_results\",\"params\":{\"height\":\"$h\"}}"
    a="$(curl -sf --max-time 10 -X POST "http://127.0.0.1:$((BASE + 21))/" -d "$req")" || fail "validator 2 block_results height $h curl failed"
    b="$(curl -sf --max-time 10 -X POST "http://127.0.0.1:$((BASE + 41))/" -d "$req")" || fail "full node 4 block_results height $h curl failed"
    [[ -n "$a" && "$a" != *'"error"'* && "$a" == "$b" ]] || fail "block_results at height $h differ or errored: validator 2 '$a', full node '$b'"
done
echo "  $(echo "$OLD_TXS" | wc -w | tr -d ' ') tx lookups and block_results 1..$LOADED match the full node"

echo "[5/6] validator 2 signs the next 3 commits and matches the full node"
signers() {  # validator addresses (hex) in the commit for height $1, from validator 0's block log
    python3 -c 'import sys
line = open(sys.argv[1]).read().split("\n")[int(sys.argv[2]) - 1]
for v in line.split("@@", 1)[1].split(";"):
    f = v.split("|")
    if len(f) == 10: print(f[4])' "$TMP/node0/blocks.wal" "$1" | sort
}
R=$(height 2)
send 1004
incr
wait_height 2 $((R + 4)) "3 commits after restart"
# Validator 2's address: the signer of a later commit that was missing while it was down.
V2ADDR="$(comm -13 <(signers $((TIP + 2))) <(signers $((R + 1))) | head -n 1)"
[[ -n "$V2ADDR" ]] || fail "no new signer for height $((R + 1)) compared with height $((TIP + 2)) (validator 2 down)"
for h in $((R + 1)) $((R + 2)) $((R + 3)); do
    signers "$h" | grep -qx "$V2ADDR" || fail "validator 2 ($V2ADDR) did not sign the commit for height $h"
done
wait_height 4 "$(height 2)" "full node catch-up"
END_H="$(height 2)"
app_hashes 2 | awk -v r="$TIP" -v e="$END_H" '$1 > r && $1 <= e' >"$TMP/ah2"
app_hashes 4 | awk -v r="$TIP" -v e="$END_H" '$1 > r && $1 <= e' >"$TMP/ah4"
[[ "$(wc -l <"$TMP/ah2")" -ge $((END_H - TIP)) ]] || fail "validator 2 lists $(wc -l <"$TMP/ah2") heights in ($TIP, $END_H]"
diff "$TMP/ah2" "$TMP/ah4" >/dev/null || fail "app hash differs from the full node: $(diff "$TMP/ah2" "$TMP/ah4" | head -n 4 | tr '\n' ' ')"
echo "  signed heights $((R + 1))..$((R + 3)); app hash equals the full node's at heights $((TIP + 1))..$END_H"

V1_NEWEST="$(sed -n 's/.*\[snapshot\] wrote height \([0-9]*\).*/\1/p' "$TMP/node1.log" | tail -n 1)"
[[ "${V1_NEWEST:-0}" -ge 15 ]] || fail "validator 1 stopped writing snapshots after a bad list line (newest ${V1_NEWEST:-none})"
[[ "$(grep -c 'ignoring .* line(s) in' "$TMP/node1.log")" -eq 1 ]] || fail "want exactly one warning about the bad list lines"
grep -qx 999999 "$TMP/node1/snapshots/heights" && fail "bad list line was kept"
echo "  validator 1 ignored bad list lines once and kept writing (newest $V1_NEWEST)"

ls "$TMP/node3/snapshots/" | grep -qx 5.snap || fail "validator 3 deleted its unreadable 5.snap"
grep -qx 5 "$TMP/node3/snapshots/heights" || fail "validator 3 dropped 5 from its snapshot list"
grep -q "cannot read .*node3/snapshots/5.snap; kept" "$TMP/node3.log" || fail "validator 3 gave no warning for the unreadable 5.snap"
grep -q "deleting .*5.snap" "$TMP/node3.log" && fail "validator 3 logged deleting 5.snap"
echo "  validator 3 kept its unreadable 5.snap with a warning (list: $(tr '\n' ' ' <"$TMP/node3/snapshots/heights"))"

echo "[6/6] a bad format version in the newest snapshot stops the node"
stop_node 2
NEWEST="$(ls "$TMP/node2/snapshots/" | sed -n 's/^\([0-9]*\)\.snap$/\1/p' | sort -n | tail -n 1)"
SNAP="$TMP/node2/snapshots/$NEWEST.snap"
python3 - "$SNAP" <<'PY'
import sys
p = sys.argv[1]
b = open(p, "rb").read()
nl = b.index(b"\n")
f = b[:nl].split(b" ")
f[1] = b"99"
open(p, "wb").write(b" ".join(f) + b[nl:])
PY
: >"$TMP/node2.log"
start_node 2
for _ in $(seq 1 120); do kill -0 "${PIDS[2]}" 2>/dev/null || break; sleep 0.25; done
if kill -0 "${PIDS[2]}" 2>/dev/null; then fail "node kept running on a snapshot with format version 99"; fi
STATUS=0
wait "${PIDS[2]}" || STATUS=$?
PIDS[2]=""
[[ "$STATUS" -ne 0 ]] || fail "exit status 0 on a bad snapshot version"
grep -F "$SNAP" "$TMP/node2.log" | grep -q "99" && grep -F "$SNAP" "$TMP/node2.log" | grep -q "reads 2" ||
    fail "log does not name $SNAP and both versions: $(tail -n 3 "$TMP/node2.log")"
echo "  exit $STATUS: $(grep -F "$SNAP" "$TMP/node2.log" | head -n 1)"

echo "SNAPSHOT_RESTART_PASS"
