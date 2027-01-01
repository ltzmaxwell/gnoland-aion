#!/usr/bin/env bash
# P2b Verification Gate: Multi-Machine Testnet Launch Kit, Grafana/Prometheus 23/23 Live Metric Coverage,
# Sentry Private-Peer Isolation, gnoweb Read-Only Explorer & Live Reconnect/Fault Soak.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/bin"
AIONC="${AIONC:-aionc}"
GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"
GNOKEY="${AION_GNOKEY:-$ROOT/bin/gnokey}"
GNOWEB="${AION_GNOWEB:-$ROOT/bin/gnoweb}"
KIT="$ROOT/scripts/testnet_launch_kit.sh"

for pair in \
  "apps/gnoland/main.ao:$GNOLAND" \
  "apps/gnokey/main.ao:$GNOKEY" \
  "apps/gnoweb/main.ao:$GNOWEB"; do
  src="${pair%%:*}"
  out="${pair##*:}"
  if [ ! -x "$out" ]; then
    echo "[build] $src -> $out"
    (cd "$ROOT" && "$AIONC" build --c-src apps/gnoland/net_sigpipe.c "$src" -o "$out")
  fi
done

TMPDIR="$(mktemp -d /tmp/p2b_launch_kit.XXXXXX)"
PIDS=()
SIGNER0_PID=""
SENTRY0_PID=""

cleanup() {
  for p in "${PIDS[@]+"${PIDS[@]}"}"; do
    kill -9 "$p" 2>/dev/null || true
  done
  [ -n "$SIGNER0_PID" ] && kill -9 "$SIGNER0_PID" 2>/dev/null || true
  [ -n "$SENTRY0_PID" ] && kill -9 "$SENTRY0_PID" 2>/dev/null || true
  rm -rf "$TMPDIR"
}
trap cleanup EXIT

GOV_ADDR="$("$GNOKEY" addr gov p2b-gov-seed | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
ALICE_SEED="p2b-alice-seed"
ALICE_ADDR="$("$GNOKEY" addr alice "$ALICE_SEED" | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[ -n "$GOV_ADDR" ] && [ -n "$ALICE_ADDR" ] || { echo "FAIL deriving test addresses"; exit 1; }

echo "=== [P2b 1/4] Multi-host bundle generation, verify-bundle & negative security guards ==="
MH_DIR="$TMPDIR/multihost_bundle"
AION_GNOLAND="$GNOLAND" AION_GNOWEB="$GNOWEB" "$KIT" init-bundle \
  --mode multi-host \
  --out "$MH_DIR" \
  --chain-id "aion-testnet-1" \
  --genesis-time "2026-06-01T00:00:00Z" \
  --val-hosts "10.0.1.11,10.0.1.12,10.0.1.13,10.0.1.14" \
  --signer-hosts "10.0.2.11,10.0.2.12,10.0.2.13,10.0.2.14" \
  --sentry-hosts "203.0.113.11,203.0.113.12" \
  --seed-hosts "203.0.113.21" \
  --gov-authority "$GOV_ADDR" \
  --balance "${ALICE_ADDR}=1000000000ugnot" >/dev/null

AION_GNOLAND="$GNOLAND" AION_GNOWEB="$GNOWEB" "$KIT" verify-bundle "$MH_DIR" >/dev/null

# Negative guard 1: reject public signer IP
if AION_GNOLAND="$GNOLAND" "$KIT" init-bundle --mode multi-host --out "$TMPDIR/bad_pub_signer" --chain-id bad-1 \
  --val-hosts "10.0.1.11,10.0.1.12,10.0.1.13,10.0.1.14" \
  --signer-hosts "8.8.8.8,10.0.2.12,10.0.2.13,10.0.2.14" \
  --sentry-hosts "203.0.113.11,203.0.113.12" --seed-hosts "203.0.113.21" \
  --gov-authority "$GOV_ADDR" >/dev/null 2>&1; then
  echo "FAIL: public signer IP was not rejected"; exit 1
fi

# Negative guard 2: reject 0.0.0.0, cloud IMDS 169.254.169.254 & 100.100.100.200, TEST-NET 192.0.2.1, and 127.0.0.1 in multi-host
for bad_ip in 0.0.0.0 169.254.169.254 100.100.100.200 192.0.2.1 127.0.0.1; do
  if AION_GNOLAND="$GNOLAND" "$KIT" init-bundle --mode multi-host --out "$TMPDIR/bad_ip_$bad_ip" --chain-id bad-ip \
    --val-hosts "10.0.1.11,10.0.1.12,10.0.1.13,10.0.1.14" \
    --signer-hosts "$bad_ip,10.0.2.12,10.0.2.13,10.0.2.14" \
    --sentry-hosts "203.0.113.11,203.0.113.12" --seed-hosts "203.0.113.21" \
    --gov-authority "$GOV_ADDR" >/dev/null 2>&1; then
    echo "FAIL: forbidden signer IP $bad_ip was not rejected in multi-host"; exit 1
  fi
done

# Negative guard 3: reject missing --gov-authority in multi-host
if AION_GNOLAND="$GNOLAND" "$KIT" init-bundle --mode multi-host --out "$TMPDIR/bad_nogov" --chain-id bad-3 \
  --val-hosts "10.0.1.11,10.0.1.12,10.0.1.13,10.0.1.14" \
  --signer-hosts "10.0.2.11,10.0.2.12,10.0.2.13,10.0.2.14" \
  --sentry-hosts "203.0.113.11,203.0.113.12" --seed-hosts "203.0.113.21" >/dev/null 2>&1; then
  echo "FAIL: missing --gov-authority in multi-host was not rejected"; exit 1
fi

# Negative guard 4: reject single sentry (<2) in multi-host
if AION_GNOLAND="$GNOLAND" "$KIT" init-bundle --mode multi-host --out "$TMPDIR/bad_1sentry" --chain-id bad-4 \
  --val-hosts "10.0.1.11,10.0.1.12,10.0.1.13,10.0.1.14" \
  --signer-hosts "10.0.2.11,10.0.2.12,10.0.2.13,10.0.2.14" \
  --sentry-hosts "203.0.113.11" --seed-hosts "203.0.113.21" \
  --gov-authority "$GOV_ADDR" >/dev/null 2>&1; then
  echo "FAIL: single sentry in multi-host was not rejected"; exit 1
fi

# Negative guard 5: refuse overwriting existing non-empty --out directory (protects priv_validator_state.json!)
if AION_GNOLAND="$GNOLAND" "$KIT" init-bundle --mode local-rehearsal --out "$MH_DIR" --chain-id bad-overwrite >/dev/null 2>&1; then
  echo "FAIL: overwriting non-empty bundle directory was not rejected"; exit 1
fi

# Negative guard 6: refuse --out inside git working tree
if AION_GNOLAND="$GNOLAND" "$KIT" init-bundle --mode local-rehearsal --out "$ROOT/.p2b_forbidden_git_bundle" --chain-id bad-git >/dev/null 2>&1; then
  rm -rf "$ROOT/.p2b_forbidden_git_bundle"
  echo "FAIL: bundle inside git repo was not rejected"; exit 1
fi

# Negative guard 7: verify-bundle catches tampered genesis.json
cp -R "$MH_DIR" "$TMPDIR/tampered_bundle"
echo " " >> "$TMPDIR/tampered_bundle/shared/genesis.json"
if AION_GNOLAND="$GNOLAND" "$KIT" verify-bundle "$TMPDIR/tampered_bundle" >/dev/null 2>&1; then
  echo "FAIL: verify-bundle did not catch tampered genesis.json"; exit 1
fi

# Negative guard 8: verify-bundle catches leaked validator ID in shared/peers.json (even if manifest re-hashed!)
cp -R "$MH_DIR" "$TMPDIR/leaked_bundle"
python3 - "$TMPDIR/leaked_bundle" <<'PY'
import hashlib, json, os, sys
bdir = sys.argv[1]
topo = json.load(open(os.path.join(bdir, "topology.private.json")))
vnid = topo["validators"][0]["node_id"]
pp = os.path.join(bdir, "shared", "peers.json")
with open(pp, "a") as f:
    f.write(f"// leak {vnid}\n")
# Re-hash manifest entry so only the privacy check can catch it
mp = os.path.join(bdir, "shared", "manifest.sha256")
lines = []
for ln in open(mp):
    sha, rel = ln.strip().split("  ", 1)
    if rel == "shared/peers.json":
        sha = hashlib.sha256(open(pp, "rb").read()).hexdigest()
    lines.append(f"{sha}  {rel}\n")
open(mp, "w").writelines(lines)
PY
if AION_GNOLAND="$GNOLAND" "$KIT" verify-bundle "$TMPDIR/leaked_bundle" >/dev/null 2>&1; then
  echo "FAIL: verify-bundle did not catch validator node_id leak in shared/peers.json"; exit 1
fi
echo "  [OK] Multi-host bundle verified & all 8 negative security guards passed!"

echo "=== [P2b 2/4] Decentralized public-key-only assemble-genesis ceremony ==="
PUB_ARGS=()
for i in 0 1 2 3; do
  pk="$("$GNOLAND" signer init --home "$TMPDIR/op_signer_$i" | sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p')"
  PUB_ARGS+=(--validator "opval$i=${pk}:10")
done
AION_GNOLAND="$GNOLAND" "$KIT" assemble-genesis \
  --chain-id "aion-ceremony-1" \
  --genesis-time "2026-06-01T00:00:00Z" \
  --out "$TMPDIR/ceremony_genesis.json" \
  --gov-authority "$GOV_ADDR" \
  --valset-timelock 100 \
  --upgrade-min-lead 1000 \
  "${PUB_ARGS[@]}" >/dev/null
[ -s "$TMPDIR/ceremony_genesis.json" ] && [ -s "$TMPDIR/ceremony_genesis.json.sha256" ] || {
  echo "FAIL: assemble-genesis output missing"; exit 1
}
echo "  [OK] Public-key-only assemble-genesis ceremony verified!"

echo "=== [P2b 3/4] Live 12-process topology (4 signers + 4 vals + 2 sentries + 1 seed + gnoweb) + 23/23 metrics ==="
BUNDLE="$TMPDIR/rehearsal"
CHAIN_ID="p2b-rehearsal-1"
AION_GNOLAND="$GNOLAND" AION_GNOWEB="$GNOWEB" "$KIT" init-bundle \
  --mode local-rehearsal \
  --out "$BUNDLE" \
  --chain-id "$CHAIN_ID" \
  --genesis-time "2026-01-01T00:00:00Z" \
  --validators 4 \
  --sentries 2 \
  --seeds 1 \
  --gov-authority "$GOV_ADDR" \
  --valset-timelock 10 \
  --upgrade-min-lead 20 \
  --block-ms 250 \
  --balance "${ALICE_ADDR}=1000000000ugnot" >/dev/null

AION_GNOLAND="$GNOLAND" AION_GNOWEB="$GNOWEB" "$KIT" verify-bundle "$BUNDLE" >/dev/null

# Read allocated ports from topology.private.json
eval "$(python3 - "$BUNDLE/topology.private.json" <<'PY'
import json, sys
t = json.load(open(sys.argv[1]))
for i, v in enumerate(t["validators"]):
    print(f"VAL{i}_RPC={v['rpc_port']}")
    print(f"VAL{i}_NID={v['node_id']}")
for i, s in enumerate(t["signers"]):
    print(f"VAL{i}_ADDR={s['validator_address']}")
for j, sn in enumerate(t["sentries"]):
    print(f"SENTRY{j}_RPC={sn['rpc_port']}")
    print(f"SENTRY{j}_NID={sn['node_id']}")
print(f"SEED0_RPC={t['seeds'][0]['rpc_port']}")
print(f"WEB_PORT={t['explorer']['gnoweb_port']}")
PY
)"

# Boot all 4 remote signers FIRST via their exact generated start.sh
"$BUNDLE/signers/signer0/start.sh" >"$TMPDIR/signer0.log" 2>&1 &
SIGNER0_PID=$!
for i in 1 2 3; do
  "$BUNDLE/signers/signer$i/start.sh" >"$TMPDIR/signer$i.log" 2>&1 &
  PIDS+=($!)
done
for i in 0 1 2 3; do
  for _ in $(seq 1 40); do
    grep -q "AION_SIGNER.*READY" "$TMPDIR/signer$i.log" 2>/dev/null && break
    sleep 0.1
  done
  grep -q "AION_SIGNER.*READY" "$TMPDIR/signer$i.log" 2>/dev/null || { echo "FAIL signer$i not ready"; cat "$TMPDIR/signer$i.log"; exit 1; }
done

# Boot all 4 validators, 2 sentries, 1 seed, and gnoweb via their EXACT generated start.sh scripts!
for i in 0 1 2 3; do
  "$BUNDLE/validators/val$i/start.sh" >"$TMPDIR/val$i.log" 2>&1 &
  PIDS+=($!)
done
"$BUNDLE/sentries/sentry0/start.sh" >"$TMPDIR/sentry0.log" 2>&1 &
SENTRY0_PID=$!
"$BUNDLE/sentries/sentry1/start.sh" >"$TMPDIR/sentry1.log" 2>&1 &
PIDS+=($!)
"$BUNDLE/seeds/seed0/start.sh" >"$TMPDIR/seed0.log" 2>&1 &
PIDS+=($!)
"$BUNDLE/explorer/gnoweb/start.sh" >"$TMPDIR/gnoweb.log" 2>&1 &
PIDS+=($!)

rpc_height() {
  (curl -sf --max-time 2 "http://127.0.0.1:$1/status" || true) | python3 -c 'import json,sys
try:
    d=json.load(sys.stdin); r=d.get("result",d)
    print(int(r["sync_info"]["latest_block_height"]))
except Exception:
    print(0)'
}

wait_height() {
  local port="$1" want="$2" secs="${3:-60}"
  local tries=$(( secs * 4 ))
  for _ in $(seq 1 "$tries"); do
    local h
    h="$(rpc_height "$port")"
    if [ "$h" -ge "$want" ]; then return 0; fi
    sleep 0.25
  done
  echo "FAIL timeout waiting for port $port height >= $want (got $(rpc_height "$port"))" >&2
  for f in "$TMPDIR"/*.log; do echo "--- $(basename "$f") ---" >&2; tail -n 10 "$f" >&2 || true; done
  exit 1
}

wait_height "$VAL0_RPC" 5 60
wait_height "$SENTRY0_RPC" 5 60
wait_height "$SENTRY1_RPC" 5 60
wait_height "$SEED0_RPC" 5 60

# Verify all 4 validators have aionland_signer_connected == 1 and ZERO local priv_validator_key.json
for i in 0 1 2 3; do
  [ ! -e "$BUNDLE/validators/val$i/secrets/priv_validator_key.json" ] || { echo "FAIL val$i has local key!"; exit 1; }
  eval "rp=\$VAL${i}_RPC"
  curl -sf "http://127.0.0.1:$rp/metrics" | grep -q "^aionland_signer_connected 1$" || {
    echo "FAIL val$i remote signer not connected!"; exit 1
  }
done

# Verify Seed privacy AND BOTH Sentries' /net_info (GET + JSON-RPC POST) redact 100% of private validator IDs/monikers
# while proving non-vacuity (n_peers >= 5 total connected incl. validators, and >= 1 public peer listed)!
python3 - "$SEED0_RPC" "$SENTRY0_RPC" "$SENTRY1_RPC" "$BUNDLE/seeds/seed0" "$SENTRY0_NID,$SENTRY1_NID" "$VAL0_NID,$VAL1_NID,$VAL2_NID,$VAL3_NID" <<'PY'
import json, os, sys, urllib.request
seed_rpc, sentry0_rpc, sentry1_rpc, seed_home, sentry_csv, val_csv = sys.argv[1:7]
sentries = set(sentry_csv.split(","))
vals = set(val_csv.split(","))
net = urllib.request.urlopen(f"http://127.0.0.1:{seed_rpc}/net_info").read().decode()
assert any(sn in net for sn in sentries), f"seed0 has no sentry peer in /net_info (test would be vacuous): {net}"
for vn in vals:
    assert vn not in net, f"PRIVACY LEAK: validator {vn} found in seed0 /net_info!"
ab = os.path.join(seed_home, "data", "addrbook.json")
if os.path.isfile(ab):
    ab_txt = open(ab).read()
    for vn in vals:
        assert vn not in ab_txt, f"PRIVACY LEAK: validator {vn} found in seed0 addrbook.json!"

# P0 defense-in-depth check on BOTH sentry0 and sentry1:
for sname, srpc in (("sentry0", sentry0_rpc), ("sentry1", sentry1_rpc)):
    s_get = urllib.request.urlopen(f"http://127.0.0.1:{srpc}/net_info").read().decode()
    jreq = urllib.request.Request(
        f"http://127.0.0.1:{srpc}/",
        data=b'{"jsonrpc":"2.0","id":1,"method":"net_info","params":{}}',
        headers={"Content-Type": "application/json"},
        method="POST",
    )
    s_post = urllib.request.urlopen(jreq).read().decode()
    for label, body in ((f"{sname} GET /net_info", s_get), (f"{sname} JSON-RPC POST / net_info", s_post)):
        obj = json.loads(body)
        res = obj.get("result", obj)
        n_peers = int(res.get("n_peers", 0))
        pub_peers = res.get("peers", [])
        assert n_peers >= 5, f"{label} expected >= 5 total connected peers (4 vals + public peers), got {n_peers}"
        assert len(pub_peers) >= 1, f"{label} expected >= 1 public peer listed (non-vacuous check), got {pub_peers}"
        assert len(pub_peers) <= n_peers - 4, f"{label} did not redact all 4 private validators: total={n_peers} pub={len(pub_peers)}"
        for vn in vals:
            assert vn not in body, f"PRIVACY LEAK in {label}: validator {vn} leaked: {body}"
        for m in ("\"val0\"", "\"val1\"", "\"val2\"", "\"val3\""):
            assert m not in body, f"PRIVACY LEAK in {label}: validator moniker {m} leaked: {body}"
print("  [OK] Seed0 peered with sentries & BOTH Sentry0+Sentry1 GET+POST /net_info prove non-vacuous redaction of all 4 private validators!")
PY

# Deploy loop-verified realm through SENTRY 0 RPC -> verify live gnoweb explorer & 403 on custodial POST!
tx_out="$("$GNOKEY" maketx addpkg --remote "http://127.0.0.1:$SENTRY0_RPC" --broadcast \
  "$ALICE_SEED" "$CHAIN_ID" "gno.land/r/p2b/vaultloop" \
  "$ROOT/packages/gnovm/tests/gnoprove/verified_vault_loop.gno" 2>&1)"
echo "$tx_out" | grep -q '"error":null' || { echo "FAIL deploy via sentry0: $tx_out"; exit 1; }
H_DEP="$(rpc_height "$SENTRY0_RPC")"
wait_height "$SENTRY0_RPC" "$(( H_DEP + 3 ))" 30

python3 - "$WEB_PORT" <<'PY'
import sys, urllib.error, urllib.parse, urllib.request
port = sys.argv[1]
def get(p): return urllib.request.urlopen(f"http://127.0.0.1:{port}{p}").read().decode()

h_exp = get("/explorer")
assert "Explorer" in h_exp, "explorer page failed"
h_st = get("/status")
assert "Chain Status" in h_st, "status page failed"
h_rlm = get("/r/p2b/vaultloop")
assert "gnoprove verified (17 clauses)" in h_rlm and 'data-gnoprove-cert="sha256:' in h_rlm, "missing gnoprove badge on sentry-backed gnoweb"

# Custodial dev-key POST MUST be 403 Forbidden (production --dev-mode OFF!)
try:
    req = urllib.request.Request(f"http://127.0.0.1:{port}/action/faucet", data=b"to=g1test", method="POST")
    urllib.request.urlopen(req)
    raise AssertionError("FAIL: custodial /action/faucet was NOT blocked!")
except urllib.error.HTTPError as e:
    assert e.code == 403, f"expected 403 Forbidden, got {e.code}"
print("  [OK] Sentry-backed gnoweb serves /explorer, /status, /r/p2b/vaultloop badge & blocks custodial POST (403)!")
PY

# 100% Live Prometheus /metrics vs deploy/grafana-dashboard.json & deploy/alerts.yml cross-check!
curl -sf "http://127.0.0.1:$VAL0_RPC/metrics" > "$TMPDIR/val0.metrics"
python3 - "$TMPDIR/val0.metrics" "$ROOT/deploy/grafana-dashboard.json" "$ROOT/deploy/alerts.yml" <<'PY'
import json, re, sys
metrics_raw = open(sys.argv[1]).read()
dash = json.load(open(sys.argv[2]))
alerts_raw = open(sys.argv[3]).read()

live_types = {}
for ln in metrics_raw.splitlines():
    m = re.match(r"^# TYPE ([a-zA-Z_:][a-zA-Z0-9_:]*) (gauge|counter)$", ln)
    if m:
        live_types[m.group(1)] = m.group(2)
assert len(live_types) == 23, f"expected 23 live metrics on remote-signer validator, got {len(live_types)}: {sorted(live_types)}"

METRIC_RE = re.compile(r"\b((?:tendermint|aionland)_[a-zA-Z0-9_]+)\b")
RATE_RE = re.compile(r"\b(?:rate|increase)\(\s*((?:tendermint|aionland)_[a-zA-Z0-9_]+)")

dash_metrics = set()
for panel in dash.get("panels", []):
    for tgt in panel.get("targets", []):
        expr = tgt.get("expr", "")
        for m in METRIC_RE.findall(expr):
            assert m in live_types, f"dashboard references unknown metric {m!r} in expr {expr!r}"
            dash_metrics.add(m)
        for m in RATE_RE.findall(expr):
            assert live_types[m] == "counter" and m.endswith("_total"), f"rate/increase used on non-counter {m!r}"

missing_from_dash = set(live_types.keys()) - dash_metrics
assert not missing_from_dash, f"dashboard missing live metrics: {sorted(missing_from_dash)}"

alert_metrics = set()
for ln in alerts_raw.splitlines():
    if "expr:" in ln:
        for m in METRIC_RE.findall(ln):
            assert m in live_types, f"alerts.yml references unknown metric {m!r} in {ln!r}"
            alert_metrics.add(m)
print(f"  [OK] 100% live metric audit passed: dashboard covers {len(dash_metrics)}/23 live metrics, alerts cover {len(alert_metrics)}/23 live metrics!")
PY

if command -v promtool >/dev/null 2>&1; then
  promtool check rules "$ROOT/deploy/alerts.yml" >/dev/null
  echo "  [OK] promtool check rules deploy/alerts.yml passed!"
fi

echo "=== [P2b 4/4] Live Reconnect & Fault Soak (kill -9 sentry0 + restart; kill -9 signer0 + 3/4 quorum + restart) ==="
# 4a. Kill sentry0, verify chain keeps advancing via validators + sentry1, restart sentry0, verify catchup + gnoweb!
H_PRE_SN="$(rpc_height "$SENTRY0_RPC")"
kill -9 "$SENTRY0_PID" 2>/dev/null || true
wait "$SENTRY0_PID" 2>/dev/null || true
SENTRY0_PID=""
wait_height "$SENTRY1_RPC" "$(( H_PRE_SN + 4 ))" 30
"$BUNDLE/sentries/sentry0/start.sh" >>"$TMPDIR/sentry0.log" 2>&1 &
SENTRY0_PID=$!
wait_height "$SENTRY0_RPC" "$(( H_PRE_SN + 6 ))" 45
curl -sf "http://127.0.0.1:$WEB_PORT/r/p2b/vaultloop" | grep -q "gnoprove verified (17 clauses)" || {
  echo "FAIL: gnoweb failed to serve after sentry0 restart"; exit 1
}
echo "  [OK] sentry0 kill -9 -> sentry1 continuity -> sentry0 restart & gnoweb recovery verified!"

# 4b. Kill signer0, verify val0 stays alive (signer_connected=0) while 3/4 quorum keeps producing blocks,
#     then restart signer0 and verify val0 reconnects (signer_connected=1) and resumes signing commits!
H_PRE_SG="$(rpc_height "$VAL1_RPC")"
kill -9 "$SIGNER0_PID" 2>/dev/null || true
wait "$SIGNER0_PID" 2>/dev/null || true
SIGNER0_PID=""
wait_height "$VAL1_RPC" "$(( H_PRE_SG + 5 ))" 30
curl -sf "http://127.0.0.1:$VAL0_RPC/metrics" | grep -q "^aionland_signer_connected 0$" || {
  echo "FAIL: val0 did not report aionland_signer_connected=0 after signer0 kill"; exit 1
}

"$BUNDLE/signers/signer0/start.sh" >>"$TMPDIR/signer0.log" 2>&1 &
SIGNER0_PID=$!
RECONN=0
for _ in $(seq 1 80); do
  if curl -sf "http://127.0.0.1:$VAL0_RPC/metrics" | grep -q "^aionland_signer_connected 1$"; then
    RECONN=1
    break
  fi
  sleep 0.25
done
[ "$RECONN" = "1" ] || { echo "FAIL: val0 did not reconnect to restarted signer0"; tail -n 20 "$TMPDIR/val0.log" "$TMPDIR/signer0.log"; exit 1; }
H_POST_SG="$(rpc_height "$VAL0_RPC")"
wait_height "$VAL0_RPC" "$(( H_POST_SG + 4 ))" 30

# Confirm val0 actually signed a recent block after reconnect!
python3 - "$VAL0_RPC" "$(( H_POST_SG + 3 ))" "$VAL0_ADDR" <<'PY'
import json, sys, urllib.request
rpc, h, want = sys.argv[1], int(sys.argv[2]), sys.argv[3]
found = False
for bh in range(h, h + 3):
    try:
        d = json.loads(urllib.request.urlopen(f"http://127.0.0.1:{rpc}/block?height={bh}").read())
        pcs = d.get("result", d)["block"]["last_commit"]["precommits"]
        if any(pc and pc.get("validator_address") == want and pc.get("signature") for pc in pcs):
            found = True
            break
    except Exception:
        pass
assert found, f"val0 ({want}) signature not found in commits around height {h} after signer0 reconnect"
print(f"  [OK] signer0 kill -9 -> 3/4 quorum continuity -> signer0 restart & val0 signing resumed around height {h}!")
PY

echo "P2B_LAUNCH_KIT_PASS"
