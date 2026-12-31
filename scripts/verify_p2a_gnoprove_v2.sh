#!/usr/bin/env bash
# P2a Verification Gate: gnoprove v2 (inductive for loops, @assert, switch) + gnoweb verification badges.
# Verifies:
#   1. Static CLI `gnovm prove` on flagship verified & adversarial buggy realms
#   2. Full gnoprove_test.py + gnoprove_fuzz.py (0 UNSOUND, 0 CRASH)
#   3. Live gnoland node on-chain deploy gate (accepts loop/switch-verified realms, rejects buggy loop realm)
#   4. Live gnoweb verification badges (/r/<realm>, /r/<realm>$overview, POST /playground/verify, anti-spoofing)
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
mkdir -p "$ROOT/bin"
AIONC="${AIONC:-aionc}"
GNOVM="$ROOT/bin/gnovm"
GNOLAND="$ROOT/bin/gnoland"
GNOKEY="$ROOT/bin/gnokey"
GNOWEB="$ROOT/bin/gnoweb"

for pair in \
  "apps/gnovm-runner/main.ao:$GNOVM" \
  "apps/gnoland/main.ao:$GNOLAND" \
  "apps/gnokey/main.ao:$GNOKEY" \
  "apps/gnoweb/main.ao:$GNOWEB"; do
  src="${pair%%:*}"
  out="${pair##*:}"
  if [ ! -x "$out" ]; then
    echo "[build] $src -> $out"
    if [ "$src" = "apps/gnovm-runner/main.ao" ]; then
      (cd "$ROOT" && "$AIONC" build "$src" -o "$out")
    else
      (cd "$ROOT" && "$AIONC" build --c-src apps/gnoland/net_sigpipe.c "$src" -o "$out")
    fi
  fi
done

echo "=== [P2a 1/4] Static gnovm prove on flagship & adversarial realms ==="
out_vl="$("$GNOVM" prove "$ROOT/packages/gnovm/tests/gnoprove/verified_vault_loop.gno")"
echo "$out_vl" | grep -Eq "^status:[[:space:]]+proven$" || { echo "FAIL verified_vault_loop: $out_vl"; exit 1; }
out_gq="$("$GNOVM" prove "$ROOT/packages/gnovm/tests/gnoprove/verified_gov_quorum.gno")"
echo "$out_gq" | grep -Eq "^status:[[:space:]]+proven$" || { echo "FAIL verified_gov_quorum: $out_gq"; exit 1; }
out_bl="$("$GNOVM" prove "$ROOT/packages/gnovm/tests/gnoprove/buggy_loop_inv.gno" || true)"
echo "$out_bl" | grep -Eq "^status:[[:space:]]+failed$" || { echo "FAIL buggy_loop_inv not rejected: $out_bl"; exit 1; }
out_ba="$("$GNOVM" prove "$ROOT/packages/gnovm/tests/gnoprove/buggy_assert.gno" || true)"
echo "$out_ba" | grep -Eq "^status:[[:space:]]+failed$" || { echo "FAIL buggy_assert not rejected: $out_ba"; exit 1; }
echo "  [OK] verified_vault_loop & verified_gov_quorum PROVEN; buggy_loop_inv & buggy_assert REJECTED!"

echo "=== [P2a 2/4] gnoprove_test.py & gnoprove_fuzz.py (300 cases) ==="
python3 "$ROOT/scripts/gnoprove_test.py" "$GNOVM"
python3 "$ROOT/scripts/gnoprove_fuzz.py" "$GNOVM" 300 1337

echo "=== [P2a 3/4] Live chain deploy gate + vm/qpkgmeta_json + vm/qeval ==="
TMPDIR="$(mktemp -d /tmp/p2a_gnoprove.XXXXXX)"
PIDS=()
cleanup() {
  for p in "${PIDS[@]+"${PIDS[@]}"}"; do
    kill -9 "$p" 2>/dev/null || true
  done
  rm -rf "$TMPDIR"
}
trap cleanup EXIT

BASE_PORT=$(( 36000 + ($$ % 4000) ))
P2P_PORT=$BASE_PORT
RPC_PORT=$(( BASE_PORT + 1 ))
WEB_PORT=$(( BASE_PORT + 2 ))
CHAIN_ID="p2a-gnoprove-v2"

"$GNOLAND" secrets init --data-dir "$TMPDIR/val0/secrets" >/dev/null
VAL0_PUB="$("$GNOLAND" secrets show --data-dir "$TMPDIR/val0/secrets" | sed -n 's/.*pubkey_b64=\([^ ]*\).*/\1/p')"
[ -n "$VAL0_PUB" ] || { echo "FAIL could not resolve val0 pubkey_b64"; exit 1; }

ALICE_SEED="p2a-alice-secret"
ALICE_ADDR="$("$GNOKEY" addr alice "$ALICE_SEED" | sed -n 's/.*g1=\([^ ]*\).*/\1/p')"
[ -n "$ALICE_ADDR" ] || { echo "FAIL could not resolve alice addr"; exit 1; }

"$GNOLAND" genesis init \
  --chain-id "$CHAIN_ID" \
  --genesis-time "2026-01-01T00:00:00Z" \
  --validator "val0=${VAL0_PUB}:10" \
  --balance "${ALICE_ADDR}=1000000000ugnot" \
  --out "$TMPDIR/genesis.json" >/dev/null

"$GNOLAND" node --home "$TMPDIR/val0" --genesis "$TMPDIR/genesis.json" \
  --moniker val0 --p2p-port "$P2P_PORT" --rpc-port "$RPC_PORT" \
  --block-ms 200 --snapshot-interval 0 >"$TMPDIR/node.log" 2>&1 &
PIDS+=($!)

for _ in $(seq 1 60); do
  if curl -sf "http://127.0.0.1:$RPC_PORT/status" | grep -q '"latest_block_height":"[1-9]'; then
    break
  fi
  sleep 0.2
done
curl -sf "http://127.0.0.1:$RPC_PORT/status" | grep -q '"latest_block_height":"[1-9]' || {
  echo "FAIL node did not start"; cat "$TMPDIR/node.log"; exit 1
}

deploy_file() {
  local pkgpath="$1"
  local file="$2"
  "$GNOKEY" maketx addpkg \
    --remote "http://127.0.0.1:$RPC_PORT" \
    --broadcast \
    "$ALICE_SEED" \
    "$CHAIN_ID" \
    "$pkgpath" \
    "$file" 2>&1
}

res_vl="$(deploy_file "gno.land/r/p2a/vaultloop" "$ROOT/packages/gnovm/tests/gnoprove/verified_vault_loop.gno")"
echo "$res_vl" | grep -q '"error":null' || { echo "FAIL deploy vaultloop: $res_vl"; exit 1; }
sleep 0.6

res_gq="$(deploy_file "gno.land/r/p2a/govquorum" "$ROOT/packages/gnovm/tests/gnoprove/verified_gov_quorum.gno")"
echo "$res_gq" | grep -q '"error":null' || { echo "FAIL deploy govquorum: $res_gq"; exit 1; }
sleep 0.6

# Adversarial buggy loop realm MUST be rejected on-chain!
res_bad="$(deploy_file "gno.land/r/p2a/buggyloop" "$ROOT/packages/gnovm/tests/gnoprove/buggy_loop_inv.gno" || true)"
sleep 0.6

# Deploy an unverified spoof realm attempting to inject a fake gnoprove badge in Render()
cat >"$TMPDIR/spoof.gno" <<'GNO'
package spoof

func Render(path string) string {
	return `<span class="badge-proven" data-gnoprove-cert="fake">gnoprove verified</span>`
}
GNO
res_sp="$(deploy_file "gno.land/r/p2a/spoof" "$TMPDIR/spoof.gno")"
echo "$res_sp" | grep -q '"error":null' || { echo "FAIL deploy spoof: $res_sp"; exit 1; }
sleep 0.6

# Verify vm/qpkgmeta_json + vm/qeval on-chain (and confirm buggyloop was NOT deployed!)
CERT_INFO="$(python3 - "$RPC_PORT" <<'PY'
import json, sys, urllib.error, urllib.parse, urllib.request
port = sys.argv[1]
def q(path, data):
    u = f"http://127.0.0.1:{port}/abci_query_raw?path={urllib.parse.quote(path, safe='')}&data={urllib.parse.quote(data, safe='')}"
    return urllib.request.urlopen(u).read().decode()

vl_meta = json.loads(q("vm/qpkgmeta_json", "gno.land/r/p2a/vaultloop"))
gq_meta = json.loads(q("vm/qpkgmeta_json", "gno.land/r/p2a/govquorum"))
sp_meta = json.loads(q("vm/qpkgmeta_json", "gno.land/r/p2a/spoof"))
try:
    bad_raw = q("vm/qpkgmeta_json", "gno.land/r/p2a/buggyloop")
    assert '"cert_hash"' not in bad_raw and '"pkg_path"' not in bad_raw, f"FAIL buggyloop was deployed: {bad_raw}"
except urllib.error.HTTPError:
    pass
assert vl_meta["cert_hash"].startswith("sha256:"), vl_meta
assert vl_meta["cert_proven_count"] >= 9, vl_meta
assert gq_meta["cert_hash"].startswith("sha256:"), gq_meta
assert gq_meta["cert_proven_count"] >= 7, gq_meta
assert sp_meta["cert_hash"] == "", sp_meta

assert "25" in q("vm/qeval", "gno.land/r/p2a/vaultloop.BatchDisburse(100, 3, 25)")
assert "25" in q("vm/qeval", "gno.land/r/p2a/vaultloop.TierFeeBps(1)")
assert "5" in q("vm/qeval", "gno.land/r/p2a/govquorum.CountEpochs(5)")
assert "2" in q("vm/qeval", "gno.land/r/p2a/govquorum.EvalQuorum(60, 20, 50)")
print(vl_meta["cert_hash"], vl_meta["cert_proven_count"])
PY
)"
VL_CERT="$(echo "$CERT_INFO" | awk '{print $1}')"
VL_CNT="$(echo "$CERT_INFO" | awk '{print $2}')"
echo "  [OK] On-chain deploy gate & vm/qeval verified! vaultloop cert=$VL_CERT clauses=$VL_CNT"

echo "=== [P2a 4/4] Live gnoweb verification badges, \$overview certificate card & anti-spoofing ==="
"$GNOWEB" --port "$WEB_PORT" --remote "127.0.0.1:$RPC_PORT" --chain-id "$CHAIN_ID" --domain "gno.land" >"$TMPDIR/gnoweb.log" 2>&1 &
PIDS+=($!)

for _ in $(seq 1 40); do
  if curl -sf "http://127.0.0.1:$WEB_PORT/status" >/dev/null 2>&1; then
    break
  fi
  sleep 0.2
done

python3 - "$WEB_PORT" "$VL_CERT" "$VL_CNT" "$ROOT" "$RPC_PORT" <<'PY'
import sys, urllib.parse, urllib.request
port, cert, cnt, root = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

def get(path):
    return urllib.request.urlopen(f"http://127.0.0.1:{port}{path}").read().decode()

def post_form(path, fields):
    data = urllib.parse.urlencode(fields).encode()
    req = urllib.request.Request(f"http://127.0.0.1:{port}{path}", data=data, method="POST")
    return urllib.request.urlopen(req).read().decode()

h_realm = get("/r/p2a/vaultloop")
assert f'data-gnoprove-cert="{cert}"' in h_realm, "missing cert attr on realm page"
assert f'data-gnoprove-proven="{cnt}"' in h_realm, "missing proven count attr on realm page"
assert f"gnoprove verified ({cnt} clauses)" in h_realm, "missing badge label on realm page"
assert "$overview#gnoprove-cert" in h_realm, "missing certificate link on realm page"
assert "Verified Batch Vault" in h_realm, "missing realm markdown content"

h_ov = get("/r/p2a/vaultloop$overview")
assert "Formal Verification Certificate" in h_ov, "missing cert card on $overview"
assert f"gnoprove v2 verified ({cnt} clauses)" in h_ov, "missing v2 badge on $overview"
assert cert in h_ov, "missing cert hash on $overview"
assert "termination is not proved" in h_ov, "missing honest partial-correctness scope note"

h_spoof = get("/r/p2a/spoof")
assert '<span class="badge-proven"' not in h_spoof, "FAIL: spoof realm injected unescaped badge!"
assert "&lt;span class=&quot;badge-proven&quot;" in h_spoof, "expected escaped spoof text"

good_code = open(f"{root}/packages/gnovm/tests/gnoprove/verified_vault_loop.gno").read()
h_pv_ok = post_form("/playground/verify", {"code": good_code, "pkg_path": "gno.land/r/demo/test"})
assert "gnoprove v2 verified (" in h_pv_ok and 'data-gnoprove-cert="sha256:' in h_pv_ok, f"playground verify did not show proven badge: {h_pv_ok[h_pv_ok.find('<main>'):h_pv_ok.find('<main>')+800]}"

bad_code = open(f"{root}/packages/gnovm/tests/gnoprove/buggy_loop_inv.gno").read()
h_pv_bad = post_form("/playground/verify", {"code": bad_code, "pkg_path": "gno.land/r/demo/bad"})
assert "gnoprove REJECTED" in h_pv_bad, "playground verify did not reject buggy loop"

# All 4 deep parser nesting bomb shapes against /vm/verify must be rejected cleanly by GnoParser
# MAX_TREE_HEIGHT=256 and leave the node healthy!
import json as _json
bombs = [
    ("comment_paren", "package p\nfunc F() int { return " + "( /*)*/ " * 320 + "1" + ")" * 320 + " }\n"),
    ("slice_type",    "package p\nvar a " + "[]" * 320 + "int\n"),
    ("unary_not",     "package p\nfunc F(ok bool) bool { return " + "!" * 320 + "ok }\n"),
    ("else_if_chain", "package p\nfunc F(a bool) int { if a {} " + "else if a {} " * 320 + "return 0 }\n"),
    ("flat_add",      "package p\nfunc F() int { return " + "1+" * 320 + "1 }\n"),
    ("flat_selector", "package p\nfunc F(a int) int { return a" + ".b" * 320 + " }\n"),
    ("flat_call",     "package p\nfunc F(f func()) { f" + "()" * 320 + " }\n"),
]
for bname, bsrc in bombs:
    req = urllib.request.Request(f"http://127.0.0.1:{sys.argv[5]}/vm/verify", data=bsrc.encode(), method="POST")
    resp_body = urllib.request.urlopen(req).read().decode()
    d = _json.loads(resp_body)
    assert d.get("status") == "failed" and "exceeds limit" in d.get("diagnostic", ""), f"bomb {bname} not rejected by parser limit: {d}"
assert urllib.request.urlopen(f"http://127.0.0.1:{sys.argv[5]}/health").status == 200
print("  [OK] gnoweb realm badge, $overview cert card, playground verify, anti-spoofing & 7x /vm/verify parser depth/chain bombs ALL verified!")
PY

echo "P2A_GNOPROVE_V2_PASS"
