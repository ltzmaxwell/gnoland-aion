#!/usr/bin/env bash
set -euo pipefail

# Local-safe e2e gate for Prometheus /metrics exposition (18 series, Prometheus 0.0.4,
# live race-free RPC counters, snapshot counters, and uptime).

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"

GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
BASE="${METRICS_PORT_BASE:-47200}"
P2P_PORT="$BASE"
RPC_PORT="$((BASE + 1))"
CHAIN="aion-metrics"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/aion_metrics.XXXXXX")"
NODE_PID=""

cleanup() {
    if [[ -n "$NODE_PID" ]]; then
        kill -TERM "$NODE_PID" 2>/dev/null || true
        wait "$NODE_PID" 2>/dev/null || true
    fi
    rm -rf "$TMP"
}
trap cleanup EXIT

fail() {
    echo "FAIL: $1" >&2
    if [[ -f "$TMP/node.log" ]]; then
        echo "--- node.log ---" >&2
        tail -n 25 "$TMP/node.log" | cut -c1-300 >&2 || true
    fi
    exit 1
}

[[ -x "$GNOLAND" && -x "$GNOKEY" ]] || fail "build bin/gnoland and bin/gnokey first"

echo "[1/4] start local validator (--snapshot-interval 5) & initial /metrics scrape"
"$GNOLAND" start --chain-id "$CHAIN" --val-count 1 --val-index 0 \
    --snapshot-interval 5 --block-ms 250 \
    --rpc-port "$RPC_PORT" --p2p-port "$P2P_PORT" --peers "$P2P_PORT" \
    --data-dir "$TMP/node" >>"$TMP/node.log" 2>&1 &
NODE_PID=$!

for _ in $(seq 1 160); do
    if curl -sf --max-time 2 "http://127.0.0.1:$RPC_PORT/health" >/dev/null 2>&1; then
        break
    fi
    if ! kill -0 "$NODE_PID" 2>/dev/null; then
        fail "validator exited before /health became ready"
    fi
    sleep 0.2
done
curl -sf --max-time 2 "http://127.0.0.1:$RPC_PORT/health" >/dev/null 2>&1 || fail "RPC never became ready"

scrape_metrics() {
    local out_hdr="$1" out_body="$2"
    curl -sS --max-time 4 -D "$out_hdr" -o "$out_body" "http://127.0.0.1:$RPC_PORT/metrics" || fail "GET /metrics failed"
}

scrape_metrics "$TMP/h1.txt" "$TMP/m1.txt"

echo "[2/4] send tx via gnokey & wait past height 6 (snapshot at height 5)"
BOB="$("$GNOKEY" addr bob aion-dev-bob | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[[ -n "$BOB" ]] || fail "failed to derive bob address"
tx_out="$("$GNOKEY" maketx send \
    --remote "http://127.0.0.1:$RPC_PORT" --broadcast \
    aion-dev-alice "$CHAIN" "$BOB" 25ugnot 2>&1)" || fail "gnokey send failed: $tx_out"

for _ in $(seq 1 200); do
    cur_h="$(curl -sf --max-time 2 "http://127.0.0.1:$RPC_PORT/status" | python3 -c 'import json,sys; print(int(json.load(sys.stdin)["result"]["sync_info"]["latest_block_height"]))' 2>/dev/null || echo 0)"
    if [[ "$cur_h" -ge 6 ]]; then
        break
    fi
    if ! kill -0 "$NODE_PID" 2>/dev/null; then
        fail "validator exited while waiting for height 6"
    fi
    sleep 0.25
done
[[ "${cur_h:-0}" -ge 6 ]] || fail "validator did not reach height 6 (at ${cur_h:-0})"

echo "[3/4] trigger 4xx RPC errors (malformed HTTP + forbidden /shutdown) & scrape twice"
python3 - "$RPC_PORT" <<'PY'
import socket, sys
port = int(sys.argv[1])
# 1) Malformed HTTP request (Transfer-Encoding rejected with 400 by read_http_full)
s = socket.create_connection(("127.0.0.1", port), timeout=4)
s.sendall(b"POST / HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n")
resp = s.recv(4096)
s.close()
assert b"400 Bad Request" in resp, f"expected 400 Bad Request, got {resp!r}"
# 2) Forbidden /shutdown without --allow-shutdown (403 on slow path)
s2 = socket.create_connection(("127.0.0.1", port), timeout=4)
s2.sendall(b"GET /shutdown HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n")
resp2 = s2.recv(4096)
s2.close()
assert b"403 Forbidden" in resp2, f"expected 403 Forbidden, got {resp2!r}"
PY

scrape_metrics "$TMP/h2.txt" "$TMP/m2.txt"
scrape_metrics "$TMP/h3.txt" "$TMP/m3.txt"

echo "[4/4] validate strict Prometheus 0.0.4 schema & counter invariants"
python3 - "$TMP/h1.txt" "$TMP/m1.txt" "$TMP/h2.txt" "$TMP/m2.txt" "$TMP/h3.txt" "$TMP/m3.txt" <<'PY'
import re, sys

EXPECTED_TYPES = {
    "tendermint_consensus_height": "gauge",
    "tendermint_consensus_round": "gauge",
    "tendermint_consensus_validators": "gauge",
    "tendermint_p2p_peers": "gauge",
    "tendermint_mempool_size": "gauge",
    "tendermint_mempool_bytes": "gauge",
    "aionland_blocks_committed_total": "counter",
    "aionland_txs_delivered_total": "counter",
    "aionland_evidence_detected_total": "counter",
    "aionland_vm_packages_active": "gauge",
    "aionland_rules_version": "gauge",
    "aionland_upgrade_scheduled_height": "gauge",
    "aionland_valset_pending_count": "gauge",
    "aionland_snapshot_latest_height": "gauge",
    "aionland_snapshots_written_total": "counter",
    "aionland_disk_save_errors_total": "counter",
    "aionland_rpc_requests_total": "counter",
    "aionland_rpc_errors_total": "counter",
    "aionland_uptime_seconds": "gauge",
}

def parse_scrape(hdr_path, body_path):
    hdr = open(hdr_path, "r", encoding="utf-8").read()
    lines_h = hdr.splitlines()
    assert lines_h and "200 OK" in lines_h[0], f"bad status line: {lines_h[:1]}"
    ct = [l for l in lines_h if l.lower().startswith("content-type:")]
    assert ct and "text/plain; version=0.0.4" in ct[0].lower(), f"bad content-type: {ct}"

    raw = open(body_path, "r", encoding="utf-8").read()
    assert raw.endswith("\n"), "Prometheus body must end with newline"
    assert "gnoland_block_height" not in raw, "legacy gnoland_block_height leaked"
    assert "gnoland_total_txs" not in raw, "legacy gnoland_total_txs leaked"

    helps = {}
    types = {}
    vals = {}
    for ln in raw.splitlines():
        if not ln:
            continue
        if ln.startswith("# HELP "):
            m = re.match(r"^# HELP ([a-zA-Z_:][a-zA-Z0-9_:]*) (.+)$", ln)
            assert m, f"bad HELP line: {ln!r}"
            assert m.group(1) not in helps, f"duplicate HELP: {m.group(1)}"
            helps[m.group(1)] = m.group(2)
        elif ln.startswith("# TYPE "):
            m = re.match(r"^# TYPE ([a-zA-Z_:][a-zA-Z0-9_:]*) (gauge|counter)$", ln)
            assert m, f"bad TYPE line: {ln!r}"
            assert m.group(1) not in types, f"duplicate TYPE: {m.group(1)}"
            types[m.group(1)] = m.group(2)
        elif ln.startswith("#"):
            raise AssertionError(f"unexpected comment line: {ln!r}")
        else:
            m = re.match(r"^([a-zA-Z_:][a-zA-Z0-9_:]*) (-?[0-9]+)$", ln)
            assert m, f"bad sample line: {ln!r}"
            assert m.group(1) not in vals, f"duplicate sample: {m.group(1)}"
            vals[m.group(1)] = int(m.group(2))

    assert set(helps.keys()) == set(EXPECTED_TYPES.keys()), f"HELP mismatch: {set(helps) ^ set(EXPECTED_TYPES)}"
    assert types == EXPECTED_TYPES, f"TYPE mismatch: {types}"
    assert set(vals.keys()) == set(EXPECTED_TYPES.keys()), f"SAMPLE mismatch: {set(vals) ^ set(EXPECTED_TYPES)}"
    return vals

m1 = parse_scrape(sys.argv[1], sys.argv[2])
m2 = parse_scrape(sys.argv[3], sys.argv[4])
m3 = parse_scrape(sys.argv[5], sys.argv[6])

assert m3["tendermint_consensus_height"] >= 6, f"height={m3['tendermint_consensus_height']}"
assert m3["aionland_blocks_committed_total"] == m3["tendermint_consensus_height"]
assert m3["tendermint_consensus_validators"] == 1
assert m3["tendermint_consensus_round"] >= 0
assert m3["tendermint_p2p_peers"] >= 0
assert m3["tendermint_mempool_size"] >= 0
assert m3["tendermint_mempool_bytes"] >= 0
assert m3["aionland_txs_delivered_total"] >= 1, f"txs={m3['aionland_txs_delivered_total']}"
assert m3["aionland_vm_packages_active"] >= 1, f"pkgs={m3['aionland_vm_packages_active']}"
assert m3["aionland_snapshot_latest_height"] >= 5, f"snap_h={m3['aionland_snapshot_latest_height']}"
assert m3["aionland_snapshots_written_total"] >= 1, f"snap_w={m3['aionland_snapshots_written_total']}"
assert m3["aionland_rules_version"] >= 1, f"rules={m3['aionland_rules_version']}"
assert m3["aionland_upgrade_scheduled_height"] == 0, f"upgrade={m3['aionland_upgrade_scheduled_height']}"
assert m3["aionland_disk_save_errors_total"] == 0, f"disk_errs={m3['aionland_disk_save_errors_total']}"
assert m1["aionland_rpc_requests_total"] >= 1
assert m1["aionland_rpc_requests_total"] < m2["aionland_rpc_requests_total"] < m3["aionland_rpc_requests_total"], (
    f"rpc_requests did not strictly increase: {m1['aionland_rpc_requests_total']} -> {m2['aionland_rpc_requests_total']} -> {m3['aionland_rpc_requests_total']}"
)
assert m3["aionland_rpc_errors_total"] >= 2, f"rpc_errors={m3['aionland_rpc_errors_total']}"
assert 0 <= m1["aionland_uptime_seconds"] <= m2["aionland_uptime_seconds"] <= m3["aionland_uptime_seconds"]

print(
    f"  metrics ok: 18/18 series height={m3['tendermint_consensus_height']} "
    f"txs={m3['aionland_txs_delivered_total']} snap_h={m3['aionland_snapshot_latest_height']} "
    f"snap_w={m3['aionland_snapshots_written_total']} "
    f"rpc_reqs={m1['aionland_rpc_requests_total']}->{m2['aionland_rpc_requests_total']}->{m3['aionland_rpc_requests_total']} "
    f"rpc_errs={m3['aionland_rpc_errors_total']} uptime={m3['aionland_uptime_seconds']}s"
)
PY

echo "METRICS_VERIFY_PASS"
