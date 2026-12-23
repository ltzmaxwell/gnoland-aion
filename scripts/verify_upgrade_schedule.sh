#!/usr/bin/env bash
set -euo pipefail

# Upgrade schedule on 1 validator: a format-2 snapshot from the real old build (01e6352) loads through
# the 2->4 migration; gnokey schedules (15, 2); halt heights keep their snapshots; builds patched to
# MIN_RULES=3 / MAX_RULES=1 refuse or stop. Nodes stop on their own or by SIGTERM only.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
AION_ROOT="${AION_ROOT:-../aion}"
AION_ABS="$(cd "$AION_ROOT" && pwd)"
AIONC="${AIONC:-$AION_ABS/bin/aionc}"
[[ "$AIONC" == /* ]] || AIONC="$(cd "$(dirname "$AIONC")" && pwd)/$(basename "$AIONC")"
GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
OLD_REV=01e6352
BASE="${UPG_PORT_BASE:-42300}"   # p2p = BASE, rpc = BASE+1 (range 42300-42349)
. "$ROOT/scripts/old_aion.sh"
CHAIN=upg-sched
TMP="$(mktemp -d "${TMPDIR:-/tmp}/upg_sched.XXXXXX")"
PID=""
LOG="$TMP/none.log"

cleanup() {
    chmod 755 "$TMP/home_r/snapshots" 2>/dev/null || true
    if [[ -n "$PID" ]]; then kill -TERM "$PID" 2>/dev/null || true; wait "$PID" 2>/dev/null || true; fi
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    echo "--- $(basename "$LOG") ---" >&2
    tail -n 25 "$LOG" 2>/dev/null | cut -c1-300 >&2 || true
    exit 1
}

[[ -x "$GNOLAND" && -x "$GNOKEY" ]] || fail "build bin/gnoland and bin/gnokey first (scripts/verify_aionland.sh)"
[[ -x "$AIONC" ]] || fail "no aionc at $AIONC"

# Copies a source tree into $1 (old revision or this tree), points aion/llm at AION_ROOT and builds it.
prepare_tree() {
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

AUTH="$("$GNOKEY" addr alice aion-dev-alice | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
OTHER="$("$GNOKEY" addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[[ -n "$AUTH" && -n "$OTHER" ]] || fail "no dev addresses"
printf '[upgrade]\nauthority = "%s"\n' "$AUTH" >"$TMP/params.toml"

start_node() {  # binary, home, log, block_ms, extra args...
    local bin="$1" home="$2" ms="$4"
    LOG="$3"
    shift 4
    "$bin" start --chain-id "$CHAIN" --val-count 1 --val-index 0 --snapshot-interval "${SNAP_IV:-5}" \
        --rpc-port $((BASE + 1)) --p2p-port "$BASE" --data-dir "$home" \
        --genesis-params "$TMP/params.toml" --block-ms "$ms" "$@" >>"$LOG" 2>&1 &
    PID=$!
}
stop_node() {
    kill -TERM "$PID" 2>/dev/null || true
    wait "$PID" 2>/dev/null || true
    PID=""
}
wait_exit() {  # seconds; sets RC to the node's exit code
    local i
    for i in $(seq 1 $(($1 * 4))); do
        if ! kill -0 "$PID" 2>/dev/null; then
            RC=0
            wait "$PID" || RC=$?
            PID=""
            return 0
        fi
        sleep 0.25
    done
    fail "node did not stop within $1s"
}
height() {
    curl -sf --max-time 3 "http://127.0.0.1:$((BASE + 1))/status" 2>/dev/null |
        python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0
}
wait_height() {  # height, what
    local i
    for i in $(seq 1 480); do
        [[ "$(height)" -ge "$1" ]] && return 0
        kill -0 "$PID" 2>/dev/null || fail "node exited while waiting for $2"
        sleep 0.25
    done
    fail "node did not reach height $1 ($2), at $(height)"
}
tip() { echo $(($(wc -c <"$1/blockstore.db.idx") / 24)); }
snap_fmt() { head -n 1 "$1" | LC_ALL=C cut -d ' ' -f 2; }

echo "[0/11] build $OLD_REV and two patched builds of this tree (MIN_RULES=3, MAX_RULES=1)"
OLD_AION="$TMP/old_aion"
build_old_aion "$AION_ABS" "$OLD_AION" >"$TMP/old_aion.log" 2>&1 || { LOG="$TMP/old_aion.log"; fail "build aion $OLD_AION_REV"; }
prepare_tree "$TMP/old" old
prepare_tree "$TMP/min3" new
patch_const "$TMP/min3" MIN_RULES 3
prepare_tree "$TMP/max1" new
patch_const "$TMP/max1" MAX_RULES 1
build_tree "$TMP/old" "$OLD_AION/bin/aionc" & B1=$!
build_tree "$TMP/min3" & B2=$!
build_tree "$TMP/max1" & B3=$!
wait "$B1" || { LOG="$TMP/old.build.log"; fail "old build"; }
wait "$B2" || { LOG="$TMP/min3.build.log"; fail "MIN_RULES=3 build"; }
wait "$B3" || { LOG="$TMP/max1.build.log"; fail "MAX_RULES=1 build"; }
for b in old min3 max1; do [[ -x "$TMP/$b/gnoland" ]] || fail "build $b produced no binary"; done
HOME_A="$TMP/home"

echo "[1/11] $OLD_REV runs to height 10 (format-2 snapshot) and stops"
start_node "$TMP/old/gnoland" "$HOME_A" "$TMP/old.log" 3000
wait_height 10 "old build height 10"
stop_node
[[ "$(tip "$HOME_A")" -eq 10 ]] || fail "old build stopped at $(tip "$HOME_A"), want 10"
[[ "$(snap_fmt "$HOME_A/snapshots/10.snap")" == 2 ]] || fail "10.snap is not format 2"

echo "[2/11] this tree, halt 12: loads 10 through 2->4, schedules (15, 2) from the authority only"
start_node "$GNOLAND" "$HOME_A" "$TMP/run12.log" 5000 --halt-height 12
wait_height 10 "restart on the old home"
grep -q "migrated $HOME_A/snapshots/10.snap from format 2 to 4" "$LOG" || fail "log shows no 2->4 migration of 10.snap"
grep -q "loaded snapshot at height 10" "$LOG" || fail "did not load snapshot 10"
OUT_A="$("$GNOKEY" maketx schedule-upgrade --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-alice "$CHAIN" 15 2 2>&1)" ||
    fail "authority schedule refused: $OUT_A"
RC=0
OUT_B="$("$GNOKEY" maketx schedule-upgrade --remote "127.0.0.1:$((BASE + 1))" --broadcast aion-dev-bob "$CHAIN" 15 2 2>&1)" || RC=$?
[[ "$RC" -ne 0 ]] || fail "schedule from another key accepted: $OUT_B"
echo "$OUT_B" | grep -q "signer $OTHER is not the upgrade_authority" || fail "refusal does not name why: $OUT_B"
wait_exit 120
[[ "$RC" -eq 0 ]] || fail "halt at 12 exited $RC"
grep -q "reached halt height 12" "$LOG" || fail "no halt line"
[[ "$(tip "$HOME_A")" -eq 12 && -f "$HOME_A/snapshots/12.snap" ]] || fail "want tip 12 and 12.snap, got $(tip "$HOME_A")"
[[ "$(snap_fmt "$HOME_A/snapshots/12.snap")" == 4 ]] || fail "12.snap is not format 4"
cp -R "$HOME_A" "$TMP/home12"

echo "[3/11] restart, halt 22: loads 12, passes 15 (rules_version 2), 12.snap survives retention"
start_node "$GNOLAND" "$HOME_A" "$TMP/run22.log" 500 --halt-height 22
wait_exit 120
[[ "$RC" -eq 0 ]] || fail "halt at 22 exited $RC"
grep -q "loaded snapshot at height 12" "$LOG" || fail "did not load snapshot 12"
[[ "$(tip "$HOME_A")" -eq 22 && -f "$HOME_A/snapshots/22.snap" ]] || fail "want tip 22 and 22.snap"
[[ -f "$HOME_A/snapshots/12.snap" ]] || fail "retention deleted the halt snapshot 12.snap: $(ls "$HOME_A/snapshots" | tr '\n' ' ')"
grep -a -q "AIONSNAP 2 2 22 " "$HOME_A/snapshots/22.snap" || fail "22.snap state is not at rules_version 2"

echo "[4/11] MIN_RULES=3 build refuses that home"
start_node "$TMP/min3/gnoland" "$HOME_A" "$TMP/min3.log" 500
wait_exit 120
[[ "$RC" -ne 0 ]] || fail "MIN_RULES=3 build exited 0"
grep -q "state rules_version 2 is outside this binary's supported range 3\.\.2" "$LOG" || fail "no range sentence (r=2, MIN=3)"

echo "[5/11] MAX_RULES=1 build on a copy of the halt-12 home halts at 15"
start_node "$TMP/max1/gnoland" "$TMP/home12" "$TMP/max1.log" 500
wait_exit 120
[[ "$RC" -ne 0 ]] || fail "MAX_RULES=1 build exited 0"
grep -q "upgrade to rules_version 2 at height 15 needs a newer binary (this one supports up to 1)" "$LOG" ||
    fail "no needs-newer-binary sentence"
[[ "$(tip "$TMP/home12")" -eq 15 ]] || fail "MAX_RULES=1 build stopped at $(tip "$TMP/home12"), want 15"
[[ ! -f "$TMP/home12/snapshots/15.snap" ]] || fail "MAX_RULES=1 build wrote a snapshot at 15"

echo "[6/11] this tree continues past 15 on that home (no new snapshots, so 12 stays the newest)"
SNAP_IV=0 start_node "$GNOLAND" "$TMP/home12" "$TMP/after.log" 500
wait_height 17 "past the upgrade"
LIVE15="$(curl -sf --max-time 3 "http://127.0.0.1:$((BASE + 1))/blocks?limit=100000" | python3 -c 'import json,sys
for b in json.load(sys.stdin):
    if int(b["height"]) == 15: print(b["app_hash"].lower())')"
stop_node
[[ -n "$LIVE15" ]] || fail "no app hash for height 15 from the live node"
grep -q "loaded snapshot at height 12" "$LOG" || fail "did not load snapshot 12 after the MAX_RULES=1 stop"
! grep -q "needs a newer binary" "$LOG" || fail "this tree stopped for a newer binary"

echo "[7/11] MAX_RULES=1 build restoring that home (block store past 15) stops at the end of 15"
TIP_BEFORE="$(tip "$TMP/home12")"
SNAPS_BEFORE="$(ls "$TMP/home12/snapshots" | tr '\n' ' ')"
start_node "$TMP/max1/gnoland" "$TMP/home12" "$TMP/max1-restore.log" 500
wait_exit 120
[[ "$RC" -ne 0 ]] || fail "MAX_RULES=1 restore exited 0"
STOP="$(grep "\[upgrade\] stopping at height" "$LOG" | head -n 1)"
[[ "$STOP" == *"stopping at height 15 app_hash "* ]] || fail "restore did not stop at 15: '$STOP'"
[[ "$STOP" == *": upgrade to rules_version 2 at height 15 needs a newer binary (this one supports up to 1)" ]] ||
    fail "no needs-newer-binary sentence on restore: '$STOP'"
GOT15="$(echo "$STOP" | sed -n 's/.*app_hash \([0-9a-fA-F]*\):.*/\1/p' | tr 'A-F' 'a-f')"
[[ "$GOT15" == "$LIVE15" ]] || fail "app hash at 15 after restore $GOT15, live node $LIVE15"
[[ "$(tip "$TMP/home12")" -eq "$TIP_BEFORE" ]] || fail "block store moved: $(tip "$TMP/home12") vs $TIP_BEFORE"
[[ "$(ls "$TMP/home12/snapshots" | tr '\n' ' ')" == "$SNAPS_BEFORE" ]] || fail "MAX_RULES=1 restore changed the snapshots"

echo "[8/11] a home with stored tip > 7 and no snapshot, restarted with halt 7, stops at 7 with 7.snap"
HOME_R="$TMP/home_r"
SNAP_IV=0 start_node "$GNOLAND" "$HOME_R" "$TMP/r-fill.log" 500
wait_height 9 "fill the block store"
stop_node
TIP_R="$(tip "$HOME_R")"
[[ "$TIP_R" -gt 7 && ! -e "$HOME_R/snapshots" ]] || fail "want tip > 7 and no snapshots, got tip $TIP_R"
start_node "$GNOLAND" "$HOME_R" "$TMP/r-halt.log" 500 --halt-height 7
wait_exit 120
[[ "$RC" -eq 0 ]] || fail "halt 7 on replay exited $RC"
grep -q "reached halt height 7 at height 7;" "$LOG" || fail "replay did not stop at 7"
[[ -f "$HOME_R/snapshots/7.snap" && "$(head -n 1 "$HOME_R/snapshots/7.snap" | LC_ALL=C cut -d ' ' -f 3)" == 7 ]] ||
    fail "no halt snapshot 7.snap after replay: $(ls "$HOME_R/snapshots" 2>&1 | tr '\n' ' ')"
[[ "$(tip "$HOME_R")" -eq "$TIP_R" ]] || fail "block store moved on replay halt"
start_node "$GNOLAND" "$HOME_R" "$TMP/r-again.log" 500 --halt-height 7
wait_exit 120
[[ "$RC" -eq 0 ]] || fail "second halt-7 start exited $RC"
grep -q "loaded snapshot at height 7," "$LOG" || fail "7.snap from the replay halt did not load"
grep -q "reached halt height 7 at height 7;" "$LOG" || fail "second start did not stop at 7"

echo "[9/11] --snapshot-interval 0 with halt 4 still leaves a loadable 4.snap (live loop)"
HOME_Z="$TMP/home_z"
SNAP_IV=0 start_node "$GNOLAND" "$HOME_Z" "$TMP/z-halt.log" 500 --halt-height 4
wait_exit 120
[[ "$RC" -eq 0 ]] || fail "interval-0 halt exited $RC"
grep -q "reached halt height 4 at height 4;" "$LOG" || fail "interval-0 run did not stop at 4"
[[ -f "$HOME_Z/snapshots/4.snap" ]] || fail "interval-0 halt left no 4.snap"
SNAP_IV=0 start_node "$GNOLAND" "$HOME_Z" "$TMP/z-again.log" 500 --halt-height 4
wait_exit 120
[[ "$RC" -eq 0 ]] && grep -q "loaded snapshot at height 4," "$LOG" || fail "interval-0 4.snap did not load"

echo "[10/11] a halt snapshot that cannot be written exits non-zero"
chmod 555 "$HOME_R/snapshots"
start_node "$GNOLAND" "$HOME_R" "$TMP/r-ro.log" 500 --halt-height 8
wait_exit 120
chmod 755 "$HOME_R/snapshots"
[[ "$RC" -ne 0 ]] || fail "unwritable halt snapshot exited 0"
grep -q "halt height 8 reached but no halt snapshot: cannot write" "$LOG" || fail "no clear halt-snapshot error"
[[ ! -f "$HOME_R/snapshots/8.snap" ]] || fail "8.snap written into a read-only directory"

echo "[11/11] halt at a height that already has an interval snapshot lists it; retention keeps it"
HOME_I="$TMP/home_i"
start_node "$GNOLAND" "$HOME_I" "$TMP/i-fill.log" 3000
wait_height 12 "interval snapshots 5 and 10"
stop_node
[[ "$(tip "$HOME_I")" -eq 12 && -f "$HOME_I/snapshots/10.snap" && ! -e "$HOME_I/snapshots/halts" ]] ||
    fail "want tip 12, 10.snap and no halt list: tip $(tip "$HOME_I"), $(ls "$HOME_I/snapshots" | tr '\n' ' ')"
start_node "$GNOLAND" "$HOME_I" "$TMP/i-halt10.log" 500 --halt-height 10
wait_exit 120
[[ "$RC" -eq 0 ]] && grep -q "reached halt height 10 at height 10;" "$LOG" || fail "halt 10 on the interval snapshot"
start_node "$GNOLAND" "$HOME_I" "$TMP/i-halt31.log" 500 --halt-height 31
wait_exit 120
[[ "$RC" -eq 0 && -f "$HOME_I/snapshots/31.snap" ]] || fail "halt 31 exited $RC"
[[ -f "$HOME_I/snapshots/10.snap" ]] || fail "retention deleted halt snapshot 10.snap: $(ls "$HOME_I/snapshots" | tr '\n' ' ')"

echo "UPGRADE_SCHEDULE_PASS"
