#!/usr/bin/env bash
set -euo pipefail

# End-to-end upgrade across height U=15 (rules_version 1 -> 2, snapshot format 3 -> 4):
# Binary A (88f2926, MAX_RULES=1, format 3) deploys a realm, runs calls, schedules (15, 2) from
# authority only, stops at 12 (with 10.snap). Binary B (this tree, v1+v2, format 4, BC_ADD_CONST)
# loads 10.snap through 3->4 migration, verifies v1 gas at 13..15 and v2 gas at 16..20, deploys an
# identical realm after 16 with v2 bytecode, restarts from 20.snap (21..22 v2 gas), matches a second
# B node replaying from genesis (app hash at 20, func ids, bytecode lengths, gas), fast-syncs a full
# node across U, and refuses a MIN_RULES=2 build on a home holding only 10.snap. SIGTERM only.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
AION_ROOT="${AION_ROOT:-../aion}"
AION_ABS="$(cd "$AION_ROOT" && pwd)"
AIONC="${AIONC:-$AION_ABS/bin/aionc}"
[[ "$AIONC" == /* ]] || AIONC="$(cd "$(dirname "$AIONC")" && pwd)/$(basename "$AIONC")"
GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
OLD_REV=88f2926
BASE="${UPH_PORT_BASE:-42350}"  # V=BASE/+1, B2=BASE+10/+11, F=BASE+20/+21, min2=BASE+30/+31 (42350-42399)
VP=$BASE; B2P=$((BASE + 10)); FP=$((BASE + 20)); M2P=$((BASE + 30))
. "$ROOT/scripts/old_aion.sh"
CHAIN=upg-height
TMP="$(mktemp -d "${TMPDIR:-/tmp}/upg_height.XXXXXX")"
PIDS=()
LOG="$TMP/none.log"

stop_pid() {
    local p="$1" i
    [[ -n "$p" ]] || return 0
    kill -TERM "$p" 2>/dev/null || return 0
    for i in $(seq 1 120); do
        kill -0 "$p" 2>/dev/null || { wait "$p" 2>/dev/null || true; return 0; }
        sleep 0.25
    done
    echo "WARN: pid $p still running 30 s after SIGTERM" >&2
}
cleanup() {
    local p
    for p in "${PIDS[@]:-}"; do [[ -n "$p" ]] && stop_pid "$p"; done
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    echo "--- $(basename "$LOG") ---" >&2
    tail -n 30 "$LOG" 2>/dev/null | cut -c1-300 >&2 || true
    exit 1
}

[[ -x "$GNOLAND" && -x "$GNOKEY" ]] || fail "build bin/gnoland and bin/gnokey first (scripts/verify_aionland.sh)"
[[ -x "$AIONC" ]] || fail "no aionc at $AIONC"

prepare_tree() {  # dir, "old"|"new"
    local dir="$1" src="$2" aion="$AION_ABS"
    mkdir -p "$dir"
    if [[ "$src" == "old" ]]; then
        git -C "$ROOT" archive "$OLD_REV" | tar -x -C "$dir"
        python3 "$ROOT/scripts/patch_old_rev_v01.py" "$dir"
        aion="$OLD_AION"
    else
        tar -cf - aion.mod apps packages | tar -x -C "$dir"
    fi
    sed "s#^replace aion/llm => .*#replace aion/llm => $aion/packages/llm#" "$dir/aion.mod" >"$dir/aion.mod.new"
    mv "$dir/aion.mod.new" "$dir/aion.mod"
}
patch_const() {  # dir, name, value
    local f="$1/packages/aionland/pkg/gnoland/upgrade.ao"
    sed "s/^const $2 i64 = [0-9]*/const $2 i64 = $3/" "$f" >"$f.new"
    mv "$f.new" "$f"
    grep -q "^const $2 i64 = $3\$" "$f" || fail "patching $2=$3 in $f"
}
build_tree() {  # dir, compiler (default: AIONC)
    (cd "$1" && "${2:-$AIONC}" build --c-src apps/gnoland/net_sigpipe.c -o "$1/gnoland" apps/gnoland/main.ao) >"$1.build.log" 2>&1
}

gk() {
    if command -v timeout >/dev/null; then timeout 60 "$GNOKEY" "$@"; else "$GNOKEY" "$@"; fi
}
start_node() {  # bin, p2p_port, peers, home, log, block_ms, snap_iv, extra...
    local bin="$1" p="$2" peers="$3" home="$4" ms="$6" iv="$7"
    LOG="$5"
    shift 7
    "$bin" start --chain-id "$CHAIN" --val-count 1 --snapshot-interval "$iv" \
        --rpc-port $((p + 1)) --p2p-port "$p" --peers "$peers" --data-dir "$home" \
        --genesis-params "$TMP/params.toml" --block-ms "$ms" "$@" >>"$LOG" 2>&1 &
    LAST_PID=$!
    PIDS+=("$LAST_PID")
}
wait_exit() {  # pid, seconds -> sets RC
    local p="$1" i
    for i in $(seq 1 $(($2 * 4))); do
        if ! kill -0 "$p" 2>/dev/null; then
            RC=0
            wait "$p" || RC=$?
            return 0
        fi
        sleep 0.25
    done
    fail "pid $p did not exit within $2 s"
}
rpc() { curl -sf --max-time 5 "http://127.0.0.1:$(($1 + 1))$2"; }
height() {
    rpc "$1" /status 2>/dev/null |
        python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0
}
wait_height() {  # port, target, pid, what
    local i
    for i in $(seq 1 320); do
        [[ "$(height "$1")" -ge "$2" ]] && return 0
        kill -0 "$3" 2>/dev/null || fail "node exited while waiting for $4"
        sleep 0.25
    done
    fail "port $1 did not reach height $2 ($4), at $(height "$1")"
}
query() {  # port, path, data
    local ep ed
    ep="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$2")"
    ed="$(python3 -c 'import sys,urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "${3:-}")"
    rpc "$1" "/abci_query_raw?path=$ep&data=$ed"
}
header_app_hash() {  # port, height -> lowercase hex
    rpc "$1" "/block?height=$2" | python3 -c 'import base64,json,sys
h=json.load(sys.stdin)["result"]["block"]["header"]["app_hash"]
try:
    bytes.fromhex(h); print(h.lower())
except ValueError:
    print(base64.b64decode(h).hex())'
}
tip() { echo $(($(wc -c <"$1/blockstore.db.idx") / 24)); }
snap_fmt() { head -n 1 "$1" | LC_ALL=C cut -d ' ' -f 2; }
ready_field() { sed -n "s/.*\] READY .* $2=\([^ ]*\).*/\1/p" "$1" | tail -n 1; }

# Broadcasts a realm call via gnokey and returns "height gas_used data" (fails if code != 0).
call_inc() {  # port, pkg_path
    local p="$1" pkg="$2" out meta hx h data gas
    out="$(gk maketx call --remote "127.0.0.1:$((p + 1))" --broadcast aion-dev-alice "$CHAIN" "$pkg" Inc - 2>&1)" ||
        fail "call $pkg.Inc: $out"
    meta="$(python3 -c 'import json,sys
j=json.loads(sys.argv[1])
if int(j.get("code",1)) != 0: sys.exit("code!=0: "+sys.argv[1])
print(j["hash"].lower(), int(j["height"]), j.get("data",""))' "$out")" || fail "bad call response: $out"
    hx="$(awk '{print $1}' <<<"$meta")"
    h="$(awk '{print $2}' <<<"$meta")"
    data="$(awk '{print $3}' <<<"$meta")"
    gas="$(curl -sf --max-time 5 -X POST "http://127.0.0.1:$((p + 1))/" \
        -d '{"jsonrpc":"2.0","id":"1","method":"tx_search","params":{}}' | python3 -c 'import json,sys
want=sys.argv[1]
for t in json.load(sys.stdin)["result"]["txs"]:
    if t["hash"].lower() == want:
        tr=t["tx_result"]
        if int(tr["code"]) != 0: sys.exit(1)
        print(int(tr["gas_used"]))
        sys.exit(0)
sys.exit(1)' "$hx")" || fail "tx $hx not found in tx_search"
    echo "$h $gas $data"
}

# Parses BcFunc records for $2 (pkg_path) directly from an AIONNODESNAP format-3 file $1.
snap_extract_funcs() {  # snap_path, pkg_path -> JSON list [{id,name,entry_ip,end_ip,len}]
    python3 - "$1" "$2" <<'PY'
import json, sys
raw = open(sys.argv[1], "rb").read()
pkg = sys.argv[2]
nl = raw.index(b"\n")
body = raw[nl + 1:]
# Find embedded AIONSNAP header inside node snapshot body.
i = body.index(b"AIONSNAP ")
anl = body.index(b"\n", i)
ab = body[anl + 1:]
# Scan VS_K_BCFN (21;) records by finding "<len>;<pkg>" preceded by id;name;
needle = f"{len(pkg)};{pkg}".encode()
pos = 0
def read_i64(buf, p):
    e = buf.index(b";", p)
    return int(buf[p:e]), e + 1
def read_str(buf, p):
    n, p = read_i64(buf, p)
    return buf[p:p + n].decode(), p + n
# Locate the exact VM section start: find all occurrences of pkg_path inside VS_K_BCFN records.
funcs = []
seen = set()
idx = 0
while True:
    idx = ab.find(needle, idx)
    if idx < 0:
        break
    # Walk backwards up to 128 bytes looking for "21;<id>;<nlen>;<name>;" directly before needle.
    start = max(0, idx - 128)
    win = ab[start:idx]
    k = 0
    while True:
        k = win.find(b"21;", k)
        if k < 0:
            break
        p = start + k + 3
        try:
            fid, p = read_i64(ab, p)
            fname, p = read_str(ab, p)
            if p == idx:
                pp, p = read_str(ab, p)
                fnm, p = read_str(ab, p)
                eip, p = read_i64(ab, p)
                endip, p = read_i64(ab, p)
                if pp == pkg and fid >= 0 and eip >= 0 and endip > eip and fid not in seen:
                    seen.add(fid)
                    funcs.append({"id": fid, "name": fname, "entry_ip": eip, "end_ip": endip, "len": endip - eip})
                break
        except Exception:
            pass
        k += 1
    idx += len(needle)
funcs.sort(key=lambda x: x["id"])
print(json.dumps(funcs, separators=(",", ":")))
PY
}

ALICE="$("$GNOKEY" addr alice aion-dev-alice | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
BOB="$("$GNOKEY" addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[[ -n "$ALICE" && -n "$BOB" ]] || fail "no dev addresses"
printf '[upgrade]\nauthority = "%s"\n' "$ALICE" >"$TMP/params.toml"

R_OLD="gno.land/r/$ALICE/ctr_a"
R_NEW="gno.land/r/$ALICE/ctr_b"
cat >"$TMP/ctr_a.gno" <<'GNO'
package ctr_a

var count int

func Inc(cur realm) int {
	count = count + 1
	return count
}

func Get() int {
	return count
}
GNO
sed 's/^package ctr_a$/package ctr_b/' "$TMP/ctr_a.gno" >"$TMP/ctr_b.gno"

echo "[0/6] build binary A ($OLD_REV, MAX_RULES=1) and B-without-v1 (this tree, MIN_RULES=2)"
OLD_AION="$TMP/old_aion"
build_old_aion "$AION_ABS" "$OLD_AION" >"$TMP/old_aion.log" 2>&1 || { LOG="$TMP/old_aion.log"; fail "build aion $OLD_AION_REV"; }
prepare_tree "$TMP/binA" old
patch_const "$TMP/binA" MAX_RULES 1
prepare_tree "$TMP/binB_min2" new
patch_const "$TMP/binB_min2" MIN_RULES 2
build_tree "$TMP/binA" "$OLD_AION/bin/aionc" & BA=$!
build_tree "$TMP/binB_min2" & BM=$!
wait "$BA" || { LOG="$TMP/binA.build.log"; fail "binary A ($OLD_REV) build"; }
wait "$BM" || { LOG="$TMP/binB_min2.build.log"; fail "MIN_RULES=2 build"; }
for b in binA binB_min2; do [[ -x "$TMP/$b/gnoland" ]] || fail "build $b produced no binary"; done

HOME_V="$TMP/home_v"

echo "[1/6] binary A runs 1..12: deploys $R_OLD, sends coins, calls Inc, schedules (15, 2) from authority only"
start_node "$TMP/binA/gnoland" "$VP" "$VP" "$HOME_V" "$TMP/a.log" 2500 5 --val-index 0
A_PID=$LAST_PID
wait_height "$VP" 1 "$A_PID" "binary A height 1"

gk maketx send --remote "127.0.0.1:$((VP + 1))" --broadcast aion-dev-alice "$CHAIN" "$BOB" 2500ugnot >/dev/null ||
    fail "bank send under A"
gk maketx addpkg --remote "127.0.0.1:$((VP + 1))" --broadcast aion-dev-alice "$CHAIN" "$R_OLD" "$TMP/ctr_a.gno" >/dev/null ||
    fail "deploy $R_OLD under A"
RES_A="$(call_inc "$VP" "$R_OLD")"
H_A="$(awk '{print $1}' <<<"$RES_A")"
GAS_A="$(awk '{print $2}' <<<"$RES_A")"
OUT_A="$(awk '{print $3}' <<<"$RES_A")"
[[ "$OUT_A" == 1 && "$GAS_A" -gt 0 ]] || fail "unexpected Inc result under A: $RES_A"
echo "  A: deployed $R_OLD, Inc() at height $H_A -> $OUT_A (gas=$GAS_A)"

wait_height "$VP" 7 "$A_PID" "binary A height 7 before schedule"
SCHED_OK="$(gk maketx schedule-upgrade --remote "127.0.0.1:$((VP + 1))" --broadcast aion-dev-alice "$CHAIN" 15 2 2>&1)" ||
    fail "authority schedule refused: $SCHED_OK"
RC=0
SCHED_BAD="$(gk maketx schedule-upgrade --remote "127.0.0.1:$((VP + 1))" --broadcast aion-dev-bob "$CHAIN" 15 2 2>&1)" || RC=$?
[[ "$RC" -ne 0 ]] || fail "non-authority schedule accepted: $SCHED_BAD"
echo "$SCHED_BAD" | grep -q "signer $BOB is not the upgrade_authority" || fail "refusal does not name reason: $SCHED_BAD"
BOB_BAL_A="$(query "$VP" "bank/balances/$BOB")"
[[ "$BOB_BAL_A" == *ugnot* ]] || fail "no Bob balance under A: $BOB_BAL_A"

wait_height "$VP" 12 "$A_PID" "binary A height 12"
stop_pid "$A_PID"
TIP_A="$(tip "$HOME_V")"
[[ "$TIP_A" -eq 12 && -f "$HOME_V/snapshots/10.snap" && ! -f "$HOME_V/snapshots/12.snap" ]] ||
    fail "want tip 12 with 10.snap (no 12.snap), got tip=$TIP_A snaps=$(ls "$HOME_V/snapshots" 2>&1 | tr '\n' ' ')"
[[ "$(snap_fmt "$HOME_V/snapshots/10.snap")" == 3 ]] || fail "10.snap is not format 3 (got $(snap_fmt "$HOME_V/snapshots/10.snap"))"
SNAP10_FUNCS="$(snap_extract_funcs "$HOME_V/snapshots/10.snap" "$R_OLD")"
[[ "$SNAP10_FUNCS" == *'"name":"Inc"'* && "$SNAP10_FUNCS" == *'"name":"Get"'* ]] ||
    fail "could not extract $R_OLD BcFuncs from A's 10.snap: $SNAP10_FUNCS"
echo "  A stopped at 12; 10.snap is format 3; $R_OLD funcs=$SNAP10_FUNCS"

# Prepare home holding ONLY snapshot 10 for the B-without-v1 refusal test.
cp -R "$HOME_V" "$TMP/home_snap10"
rm -f "$TMP/home_snap10/snapshots/5.snap"
printf '10\n' >"$TMP/home_snap10/snapshots/heights"

echo "[2/6] binary B loads 10.snap (3->4 migration), replays 11..12, runs 13..20 (halt 20)"
start_node "$GNOLAND" "$VP" "$VP" "$HOME_V" "$TMP/b1.log" 2500 5 --val-index 0 --halt-height 20
B1_PID=$LAST_PID
wait_height "$VP" 12 "$B1_PID" "B1 restore to 12"
grep -q "migrated $HOME_V/snapshots/10.snap from format 3 to 4" "$LOG" || fail "B1 log missing 3->4 migration of 10.snap"
grep -q "loaded snapshot at height 10," "$LOG" || fail "B1 did not load 10.snap"
QBC_OLD_AT12="$(query "$VP" "vm/qbc" "$R_OLD")"
python3 - "$SNAP10_FUNCS" "$QBC_OLD_AT12" <<'PY' || fail "migrated bytecode check at height 12 failed"
import json, sys
s10 = json.loads(sys.argv[1])
old = json.loads(sys.argv[2])
old_meta = [{"id": f["id"], "name": f["name"], "entry_ip": f["entry_ip"], "end_ip": f["end_ip"], "len": f["len"]} for f in old]
assert old_meta == s10, f"A-era realm funcs changed on 10.snap load: {old_meta} != {s10}"
assert all(f["compile_rules"] == 1 for f in old), f"migrated compile_rules != 1 right after 10.snap load: {old}"
inc = [f for f in old if f["name"] == "Inc"][0]
assert "ADD_CONST" not in inc["ops"], f"A-era Inc should not have ADD_CONST: {inc}"
PY

RES_PRE="$(call_inc "$VP" "$R_OLD")"
H_PRE="$(awk '{print $1}' <<<"$RES_PRE")"
GAS_PRE="$(awk '{print $2}' <<<"$RES_PRE")"
OUT_PRE="$(awk '{print $3}' <<<"$RES_PRE")"
[[ "$H_PRE" -ge 13 && "$H_PRE" -le 15 ]] || fail "pre-U call landed at $H_PRE, want 13..15"
[[ "$OUT_PRE" == 2 && "$GAS_PRE" -eq "$GAS_A" ]] ||
    fail "pre-U call at $H_PRE: out=$OUT_PRE (want 2), gas=$GAS_PRE (want $GAS_A)"
echo "  B1 pre-U: height $H_PRE -> out=$OUT_PRE gas=$GAS_PRE (matches A's $GAS_A)"

wait_height "$VP" 16 "$B1_PID" "B1 past U=15"
[[ "$(query "$VP" "store/params/upgrade/rules_version")" == 2 ]] || fail "rules_version not 2 after U=15"
[[ "$(query "$VP" "bank/balances/$BOB")" == "$BOB_BAL_A" ]] || fail "Bob balance changed across upgrade"
[[ "$(query "$VP" "vm/qeval" "$R_OLD.Get()")" == 2 ]] || fail "$R_OLD.Get() lost state across upgrade"

RES_POST="$(call_inc "$VP" "$R_OLD")"
H_POST="$(awk '{print $1}' <<<"$RES_POST")"
GAS_B_OLD="$(awk '{print $2}' <<<"$RES_POST")"
OUT_POST="$(awk '{print $3}' <<<"$RES_POST")"
[[ "$H_POST" -ge 16 && "$H_POST" -le 20 ]] || fail "post-U call landed at $H_POST, want 16..20"
[[ "$OUT_POST" == 3 && "$GAS_B_OLD" -ne "$GAS_A" ]] ||
    fail "post-U call at $H_POST: out=$OUT_POST (want 3), gas=$GAS_B_OLD (want != $GAS_A)"
echo "  B1 post-U: $R_OLD.Inc() at $H_POST -> out=$OUT_POST gas=$GAS_B_OLD (A was $GAS_A)"

gk maketx addpkg --remote "127.0.0.1:$((VP + 1))" --broadcast aion-dev-alice "$CHAIN" "$R_NEW" "$TMP/ctr_b.gno" >/dev/null ||
    fail "deploy $R_NEW under B after U"
RES_NEW="$(call_inc "$VP" "$R_NEW")"
H_NEW="$(awk '{print $1}' <<<"$RES_NEW")"
GAS_B_NEW="$(awk '{print $2}' <<<"$RES_NEW")"
OUT_NEW="$(awk '{print $3}' <<<"$RES_NEW")"
[[ "$H_NEW" -le 20 && "$OUT_NEW" == 1 && "$GAS_B_NEW" -lt "$GAS_B_OLD" ]] ||
    fail "post-U $R_NEW.Inc(): h=$H_NEW out=$OUT_NEW gas=$GAS_B_NEW (want < $GAS_B_OLD)"
echo "  B1 post-U: $R_NEW.Inc() at $H_NEW -> out=$OUT_NEW gas=$GAS_B_NEW (< v1 realm gas $GAS_B_OLD)"

wait_exit "$B1_PID" 120
[[ "$RC" -eq 0 ]] || fail "B1 halt at 20 exited $RC"
[[ "$(tip "$HOME_V")" -eq 20 && -f "$HOME_V/snapshots/20.snap" ]] || fail "want tip 20 and 20.snap"
[[ "$(snap_fmt "$HOME_V/snapshots/20.snap")" == 4 ]] || fail "20.snap is not format 4"
grep -a -q "AIONSNAP 2 2 20 " "$HOME_V/snapshots/20.snap" || fail "20.snap not at app format 2 / rules_version 2"

# Copy home at tip 20 with NO snapshots for the genesis-replay twin B2.
cp -R "$HOME_V" "$TMP/home_replay"
rm -rf "$TMP/home_replay/snapshots"

echo "[3/6] B1 restarts from 20.snap (format 4): 21..22 keep v2 gas; check A-era vs B-era bytecode"
start_node "$GNOLAND" "$VP" "$VP,$FP" "$HOME_V" "$TMP/b1_after.log" 1500 5 --val-index 0
B1_PID=$LAST_PID
wait_height "$VP" 20 "$B1_PID" "B1 restart from 20.snap"
grep -q "loaded snapshot at height 20," "$LOG" || fail "B1 restart did not load 20.snap"

RES_21="$(call_inc "$VP" "$R_OLD")"
H_21="$(awk '{print $1}' <<<"$RES_21")"
GAS_21="$(awk '{print $2}' <<<"$RES_21")"
OUT_21="$(awk '{print $3}' <<<"$RES_21")"
[[ "$H_21" -ge 21 && "$OUT_21" == 4 && "$GAS_21" -eq "$GAS_B_OLD" ]] ||
    fail "after 20.snap restart at $H_21: out=$OUT_21 gas=$GAS_21 (want 4, $GAS_B_OLD)"
RES_22="$(call_inc "$VP" "$R_OLD")"
GAS_22="$(awk '{print $2}' <<<"$RES_22")"
OUT_22="$(awk '{print $3}' <<<"$RES_22")"
[[ "$OUT_22" == 5 && "$GAS_22" -eq "$GAS_B_OLD" ]] ||
    fail "second call after 20.snap restart: out=$OUT_22 gas=$GAS_22 (want 5, $GAS_B_OLD)"
echo "  B1 after 20.snap: Inc() -> $OUT_21/$OUT_22 gas=$GAS_21/$GAS_22 (matches v2 gas $GAS_B_OLD)"

APP_HASH_20_B1="$(header_app_hash "$VP" 21)"
APP_HASH_15_B1="$(header_app_hash "$VP" 16)"
QBC_OLD_B1="$(query "$VP" "vm/qbc" "$R_OLD")"
QBC_NEW_B1="$(query "$VP" "vm/qbc" "$R_NEW")"
python3 - "$SNAP10_FUNCS" "$QBC_OLD_B1" "$QBC_NEW_B1" <<'PY' || fail "bytecode check on B1 failed"
import json, sys
s10 = json.loads(sys.argv[1])
old = json.loads(sys.argv[2])
new = json.loads(sys.argv[3])
old_meta = [{"id": f["id"], "name": f["name"], "entry_ip": f["entry_ip"], "end_ip": f["end_ip"], "len": f["len"]} for f in old]
assert old_meta == s10, f"A-era realm funcs changed across snapshot load: {old_meta} != {s10}"
assert all(f["compile_rules"] == 1 for f in old), f"A-era compile_rules != 1: {old}"
old_inc = [f for f in old if f["name"] == "Inc"][0]
assert "ADD_CONST" not in old_inc["ops"], f"A-era Inc should not have ADD_CONST: {old_inc}"
assert all(f["compile_rules"] == 2 for f in new), f"B-era compile_rules != 2: {new}"
new_inc = [f for f in new if f["name"] == "Inc"][0]
assert "ADD_CONST" in new_inc["ops"], f"B-era Inc missing ADD_CONST: {new_inc}"
assert new_inc["len"] < old_inc["len"], f"B-era Inc len {new_inc['len']} not shorter than A-era {old_inc['len']}"
print(f"  bytecode ok: A-era Inc id={old_inc['id']} len={old_inc['len']} rules=1; B-era Inc id={new_inc['id']} len={new_inc['len']} rules=2 (ADD_CONST)")
PY

echo "[4/6] second B node (B2) replays 1..20 from genesis (no snapshots): compare app hash, func ids, lengths, gas"
start_node "$GNOLAND" "$B2P" "$B2P" "$TMP/home_replay" "$TMP/b2.log" 60000 0 --val-index 0
B2_PID=$LAST_PID
wait_height "$B2P" 20 "$B2_PID" "B2 genesis replay to 20"
! grep -q "loaded snapshot" "$LOG" || fail "B2 loaded a snapshot instead of replaying from genesis"
RES_B2="$(call_inc "$B2P" "$R_OLD")"
GAS_B2="$(awk '{print $2}' <<<"$RES_B2")"
OUT_B2="$(awk '{print $3}' <<<"$RES_B2")"
[[ "$OUT_B2" == 4 && "$GAS_B2" -eq "$GAS_B_OLD" ]] ||
    fail "B2 call after replay: out=$OUT_B2 gas=$GAS_B2 (want 4, $GAS_B_OLD)"
APP_HASH_20_B2="$(header_app_hash "$B2P" 21)"
[[ "$APP_HASH_20_B2" == "$APP_HASH_20_B1" ]] ||
    fail "app hash at 20 differs: B1=$APP_HASH_20_B1 B2=$APP_HASH_20_B2"
QBC_OLD_B2="$(query "$B2P" "vm/qbc" "$R_OLD")"
QBC_NEW_B2="$(query "$B2P" "vm/qbc" "$R_NEW")"
[[ "$QBC_OLD_B2" == "$QBC_OLD_B1" ]] || fail "A-era realm bytecode differs between B1 and B2:\nB1=$QBC_OLD_B1\nB2=$QBC_OLD_B2"
[[ "$QBC_NEW_B2" == "$QBC_NEW_B1" ]] || fail "B-era realm bytecode differs between B1 and B2:\nB1=$QBC_NEW_B1\nB2=$QBC_NEW_B2"
stop_pid "$B2_PID"
echo "  B2 genesis replay matches B1: app_hash@20=${APP_HASH_20_B2:0:16}... func ids, lengths, ops and gas identical"

echo "[5/6] full node F starts after U and catches up across U by fast-sync"
start_node "$GNOLAND" "$FP" "$VP,$FP" "$TMP/home_fn" "$TMP/fn.log" 1500 0 --full-node
F_PID=$LAST_PID
wait_height "$FP" "$(height "$VP")" "$F_PID" "full node catch-up past U"
for i in $(seq 1 120); do
    HV="$(height "$VP")"; HF="$(height "$FP")"
    [[ "$HV" -eq "$HF" && "$HF" -ge 22 ]] && break
    sleep 0.25
done
[[ "$HV" -eq "$HF" && "$HF" -ge 22 ]] || fail "full node at $HF, validator at $HV"
FN_ID="$(ready_field "$TMP/fn.log" node_id)"
V_ID="$(ready_field "$TMP/b1_after.log" node_id)"
[[ -n "$FN_ID" && "$FN_ID" != "$V_ID" && "$(ready_field "$TMP/fn.log" validator)" == 0 ]] ||
    fail "full node identity/role invalid (id=$FN_ID v_id=$V_ID)"
! grep -q "peer failed\|verify failed" "$TMP/fn.log" || fail "full node sync error: $(grep -m1 'peer failed\|verify failed' "$TMP/fn.log")"
FN_H15="$(sed -n 's/^\[fastsync\] caught up height=15 app_hash=\([0-9a-fA-F]*\).*/\1/p' "$TMP/fn.log" | tail -n 1 | tr 'A-F' 'a-f')"
[[ -n "$FN_H15" && "$FN_H15" == "$APP_HASH_15_B1" ]] ||
    fail "full node app hash after U=15 is '$FN_H15', validator header 16 has '$APP_HASH_15_B1'"
[[ "$(query "$FP" "store/params/upgrade/rules_version")" == 2 ]] || fail "full node not at rules_version 2"
[[ "$(query "$FP" "vm/qeval" "$R_OLD.Get()")" == "$(query "$VP" "vm/qeval" "$R_OLD.Get()")" ]] || fail "full node $R_OLD state mismatch"
[[ "$(query "$FP" "vm/qbc" "$R_OLD")" == "$QBC_OLD_B1" && "$(query "$FP" "vm/qbc" "$R_NEW")" == "$QBC_NEW_B1" ]] ||
    fail "full node bytecode mismatch"
stop_pid "$F_PID"
stop_pid "$B1_PID"
echo "  full node F caught up to $HF across U=15 (app_hash@15=${FN_H15:0:16}..., rules_version=2, bytecode matches)"

echo "[6/6] binary B without v1 (MIN_RULES=2) refuses home with only 10.snap"
start_node "$TMP/binB_min2/gnoland" "$M2P" "$M2P" "$TMP/home_snap10" "$TMP/min2.log" 1500 5 --val-index 0
M2_PID=$LAST_PID
wait_exit "$M2_PID" 120
[[ "$RC" -ne 0 ]] || fail "MIN_RULES=2 build exited 0 on rules_version 1 snapshot"
grep -q "state rules_version 1 is outside this binary's supported range 2\.\.2" "$LOG" ||
    fail "MIN_RULES=2 refusal does not name rules_version 1 and oldest supported (2)"
echo "  MIN_RULES=2 build refused 10.snap with exit $RC"

echo "UPGRADE_HEIGHT_PASS"
