#!/usr/bin/env bash
# Export Ed25519-signed Aion proof certificates (`aion/cert/v1`) for aion.land's
# three top-level packages (`packages/tm2` facade, `packages/gnovm`, `packages/aionland`
# facade; the 41 production subpackages are verified individually by verify_tm2.sh and
# verify_aionland.sh), verify every certificate offline, test fail-closed tamper/rogue-key
# rejection, and emit GnoSight-ready JSON bundles (`ltzmaxwell/gnosight`).
# Note: when --sign-key/--pub-key are omitted, a fresh ephemeral Ed25519 keypair is
# generated per run (pass persistent release keys for production attestation).
#
# Usage:
#   bash scripts/export_gnosight_certs.sh [--out-dir <dir>] [--sign-key <key> --pub-key <pub>]
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

AION_ROOT="${AION_ROOT:-../aion}"
AIONC="${AIONC:-$AION_ROOT/bin/aionc}"
STDLIB="${STDLIB:-$AION_ROOT/src/stdlib}"

OUT_DIR="$ROOT/bin/gnosight-certs"
SIGN_KEY=""
PUB_KEY=""

while [ $# -gt 0 ]; do
    case "$1" in
        --out-dir)
            OUT_DIR="$2"
            shift 2
            ;;
        --sign-key)
            SIGN_KEY="$2"
            shift 2
            ;;
        --pub-key)
            PUB_KEY="$2"
            shift 2
            ;;
        -h|--help)
            echo "usage: $0 [--out-dir <dir>] [--sign-key <key> --pub-key <pub>]"
            exit 0
            ;;
        *)
            echo "unknown option: $1" >&2
            exit 2
            ;;
    esac
done

if [ ! -x "$AIONC" ]; then
    echo "error: missing $AIONC (set AION_ROOT or build ../aion first)" >&2
    exit 1
fi

TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/aionland_gnosight_certs.XXXXXX")"
trap 'rm -rf "$TMP_DIR"' EXIT

mkdir -p "$OUT_DIR"

if [ -z "$SIGN_KEY" ] || [ -z "$PUB_KEY" ]; then
    "$AIONC" cert keygen -o "$TMP_DIR/aionland_signer" >/dev/null
    SIGN_KEY="$TMP_DIR/aionland_signer.key"
    PUB_KEY="$TMP_DIR/aionland_signer.pub"
fi
"$AIONC" cert keygen -o "$TMP_DIR/rogue_signer" >/dev/null
ROGUE_PUB="$TMP_DIR/rogue_signer.pub"
cp "$PUB_KEY" "$OUT_DIR/aionland_signer.pub"

echo "=== [1/4] Certify & Ed25519-sign stdlib prerequisites (avl, binary, crypto) ==="
"$AIONC" check --emit-cert "$TMP_DIR/avl.cert.json" --sign-cert "$SIGN_KEY" "$STDLIB/avl" >/dev/null
"$AIONC" check --emit-cert "$TMP_DIR/binary.cert.json" --sign-cert "$SIGN_KEY" "$STDLIB/binary" >/dev/null
"$AIONC" check --emit-cert "$TMP_DIR/crypto.cert.json" --sign-cert "$SIGN_KEY" "$STDLIB/crypto" >/dev/null

echo "=== [2/4] Prove, Ed25519-sign & offline-verify core blockchain packages ==="
# 1. packages/tm2 (BFT2 quorum intersection, WAL bounds, IAVL monotonicity, Amino bounds)
TM2_REP="$("$AIONC" check --report \
    --pubkey "$PUB_KEY" \
    --dep-cert "$TMP_DIR/avl.cert.json" \
    --dep-cert "$TMP_DIR/binary.cert.json" \
    --dep-cert "$TMP_DIR/crypto.cert.json" \
    --emit-cert "$TMP_DIR/tm2.cert.json" \
    --sign-cert "$SIGN_KEY" \
    "$ROOT/packages/tm2")"
echo "  tm2:      $TM2_REP"
echo "$TM2_REP" | grep -q "status=proven"
echo "$TM2_REP" | grep -q "unknown=0"
"$AIONC" verify-cert --offline --pubkey "$PUB_KEY" \
    --dep-cert "$TMP_DIR/avl.cert.json" \
    --dep-cert "$TMP_DIR/binary.cert.json" \
    --dep-cert "$TMP_DIR/crypto.cert.json" \
    "$ROOT/packages/tm2" "$TMP_DIR/tm2.cert.json"

# 2. packages/gnovm (Interrealm #6495/#6580 boundaries, gas monotonicity, OOG rollback, gnoprove)
GNOVM_REP="$("$AIONC" check --report \
    --pubkey "$PUB_KEY" \
    --dep-cert "$TMP_DIR/avl.cert.json" \
    --emit-cert "$TMP_DIR/gnovm.cert.json" \
    --sign-cert "$SIGN_KEY" \
    "$ROOT/packages/gnovm")"
echo "  gnovm:    $GNOVM_REP"
echo "$GNOVM_REP" | grep -q "status=proven"
echo "$GNOVM_REP" | grep -q "unknown=0"
"$AIONC" verify-cert --offline --pubkey "$PUB_KEY" \
    --dep-cert "$TMP_DIR/avl.cert.json" \
    "$ROOT/packages/gnovm" "$TMP_DIR/gnovm.cert.json"

# 3. packages/aionland (Bank coin conservation, sequence monotonicity, Amino MsgSend/AddPackage/Call)
SDK_REP="$("$AIONC" check --report \
    --pubkey "$PUB_KEY" \
    --dep-cert "$TMP_DIR/avl.cert.json" \
    --dep-cert "$TMP_DIR/binary.cert.json" \
    --dep-cert "$TMP_DIR/crypto.cert.json" \
    --dep-cert "$TMP_DIR/tm2.cert.json" \
    --dep-cert "$TMP_DIR/gnovm.cert.json" \
    --emit-cert "$TMP_DIR/aionland.cert.json" \
    --sign-cert "$SIGN_KEY" \
    "$ROOT/packages/aionland")"
echo "  aionland: $SDK_REP"
echo "$SDK_REP" | grep -q "status=proven"
echo "$SDK_REP" | grep -q "unknown=0"
"$AIONC" verify-cert --offline --pubkey "$PUB_KEY" \
    --dep-cert "$TMP_DIR/avl.cert.json" \
    --dep-cert "$TMP_DIR/binary.cert.json" \
    --dep-cert "$TMP_DIR/crypto.cert.json" \
    --dep-cert "$TMP_DIR/tm2.cert.json" \
    --dep-cert "$TMP_DIR/gnovm.cert.json" \
    "$ROOT/packages/aionland" "$TMP_DIR/aionland.cert.json"

echo "=== [3/4] Fail-closed supply-chain negative checks (rogue key & tampered cert) ==="
set +e
ROGUE_OUT="$("$AIONC" cert export-gnosight --pkg-path gno.land/p/aionland/tm2 --pubkey "$ROGUE_PUB" "$TMP_DIR/tm2.cert.json" 2>&1)"
ROGUE_RC=$?
set -e
if [ "$ROGUE_RC" -eq 0 ] || ! echo "$ROGUE_OUT" | grep -q "E306_CERT_SIGNATURE_INVALID"; then
    echo "FAIL: expected E306_CERT_SIGNATURE_INVALID for rogue pubkey, got rc=$ROGUE_RC out=$ROGUE_OUT" >&2
    exit 1
fi
echo "  PASS rogue Ed25519 pubkey rejected (E306_CERT_SIGNATURE_INVALID)"

python3 -c 'import sys; s=open(sys.argv[1]).read().replace("\"proven\"", "\"unknown\"", 1); open(sys.argv[2], "w").write(s)' \
    "$TMP_DIR/tm2.cert.json" "$TMP_DIR/tm2.tampered.cert.json"
set +e
TAMP_OUT="$("$AIONC" cert export-gnosight --pkg-path gno.land/p/aionland/tm2 --pubkey "$PUB_KEY" "$TMP_DIR/tm2.tampered.cert.json" 2>&1)"
TAMP_RC=$?
set -e
if [ "$TAMP_RC" -eq 0 ] || ! echo "$TAMP_OUT" | grep -qE "E304_CERT_INVALID|E306_CERT_SIGNATURE_INVALID"; then
    echo "FAIL: expected E304_CERT_INVALID/E306_CERT_SIGNATURE_INVALID for tampered cert, got rc=$TAMP_RC out=$TAMP_OUT" >&2
    exit 1
fi
echo "  PASS tampered cert rejected ($(echo "$TAMP_OUT" | grep -oE 'E30[46]_CERT_[A-Z_]+' | head -n 1))"

echo "=== [4/4] Export GnoSight aion/cert/v1 bundles -> $OUT_DIR ==="
"$AIONC" cert export-gnosight --pkg-path gno.land/p/aionland/tm2 --pubkey "$PUB_KEY" -o "$OUT_DIR/tm2.gnosight.json" "$TMP_DIR/tm2.cert.json"
"$AIONC" cert export-gnosight --pkg-path gno.land/p/aionland/gnovm --pubkey "$PUB_KEY" -o "$OUT_DIR/gnovm.gnosight.json" "$TMP_DIR/gnovm.cert.json"
"$AIONC" cert export-gnosight --pkg-path gno.land/r/aionland/sdk --pubkey "$PUB_KEY" -o "$OUT_DIR/aionland.gnosight.json" "$TMP_DIR/aionland.cert.json"

cp "$ROOT/packages/tm2/bft_consensus.ao" "$OUT_DIR/tm2.ao"
cp "$ROOT/packages/gnovm/callstart.ao" "$OUT_DIR/gnovm.ao"
cp "$ROOT/packages/aionland/sdk.ao" "$OUT_DIR/aionland.ao"

python3 - "$OUT_DIR" <<'PY'
import json, os, sys
out_dir = sys.argv[1]
files = ["tm2.gnosight.json", "gnovm.gnosight.json", "aionland.gnosight.json"]
print(f"\n  {'Package':<30s} {'Verdict':<8s} {'Proved':>6s} {'NotCov':>6s} {'Assumed':>7s} {'Ed25519':<10s} {'Payload'}")
print(f"  {'-'*30} {'-'*8} {'-'*6} {'-'*6} {'-'*7} {'-'*10} {'-'*7}")
total_p = 0
for fn in files:
    d = json.load(open(os.path.join(out_dir, fn)))
    assert d["schema"] == "aion/cert/v1"
    assert d["attestation"]["verified"] is True
    assert d["attestation"].get("signed_payload", "").startswith("aion-cert-sig-v2\n")
    r = d["result"]
    assert len(r["proved"]) > 0 and len(r["refused"]) == 0 and len(r["assumed"]) == 0
    total_p += len(r["proved"])
    print(f"  {d['package']['path']:<30s} {r['verdict']:<8s} {len(r['proved']):>6d} {len(r['notCovered']):>6d} {len(r['assumed']):>7d} {'VERIFIED':<10s} YES")
print(f"\n  Total: {total_p} statically proven obligations across 3 top-level packages (gnovm + tm2/aionland facades; Ed25519-signed; PARTIAL reflects runtime-checked helpers honestly).")
print(f"  Inspect live in GnoSight (https://github.com/ltzmaxwell/gnosight):")
print(f"    ./bin/gnosight-server --aion-certs-dir {out_dir}")
PY
echo "=== AION.LAND GNOSIGHT PROOF SUPPLY CHAIN EXPORT PASSED ==="
