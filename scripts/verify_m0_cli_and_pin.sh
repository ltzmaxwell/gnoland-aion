#!/usr/bin/env bash
# M0 Gate: Compiler Pin Integrity, Strict CLI Flag Parsing & Production Foreign-App-Hash Lockdown.
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

AION_ROOT="${AION_ROOT:-../aion}"
AIONC="${AIONC:-$AION_ROOT/bin/aionc}"
GNOLAND="${AION_GNOLAND:-$ROOT/bin/gnoland}"

fail() {
    echo "FAIL: $*" >&2
    exit 1
}

[ -x "$GNOLAND" ] || fail "missing $GNOLAND (build via scripts/verify_aionland.sh first)"

echo "=== [M0 1/4] Positive compiler pin check ==="
AION_ROOT="$AION_ROOT" AIONC="$AIONC" bash scripts/check_aion_pin.sh

echo "=== [M0 2/4] Negative compiler pin checks (throwaway repos) ==="
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# 2a. Non-git AION_ROOT must fail
mkdir -p "$TMP/nongit"
if out="$(AION_ROOT="$TMP/nongit" bash scripts/check_aion_pin.sh --source-only 2>&1)"; then
    fail "check_aion_pin accepted non-git directory"
fi
printf '%s' "$out" | grep -Fq "not a git repository" || fail "unexpected non-git error: $out"

# 2b. Missing or invalid AION_PIN file must fail
echo "not-a-sha" > "$TMP/bad_pin"
if out="$(AION_PIN_FILE="$TMP/bad_pin" AION_ROOT="$AION_ROOT" bash scripts/check_aion_pin.sh --source-only 2>&1)"; then
    fail "check_aion_pin accepted invalid AION_PIN"
fi
printf '%s' "$out" | grep -Fq "invalid AION_PIN" || fail "unexpected invalid pin error: $out"

# 2c. Wrong HEAD commit must fail
git init -q "$TMP/wrong_repo"
git -C "$TMP/wrong_repo" config user.email "test@example.com"
git -C "$TMP/wrong_repo" config user.name "test"
echo "hi" > "$TMP/wrong_repo/f.txt"
git -C "$TMP/wrong_repo" add f.txt
git -C "$TMP/wrong_repo" commit -q -m "dummy"
if out="$(AION_ROOT="$TMP/wrong_repo" bash scripts/check_aion_pin.sh --source-only 2>&1)"; then
    fail "check_aion_pin accepted wrong commit"
fi
printf '%s' "$out" | grep -Fq "pin mismatch" || fail "unexpected wrong commit error: $out"

# 2d. AION_ALLOW_UNPINNED=1 must be forbidden when CI is set
if out="$(CI=1 AION_ALLOW_UNPINNED=1 AION_ROOT="$TMP/wrong_repo" bash scripts/check_aion_pin.sh --source-only 2>&1)"; then
    fail "check_aion_pin allowed AION_ALLOW_UNPINNED=1 under CI=1"
fi
printf '%s' "$out" | grep -Fq "forbidden when CI is set" || fail "unexpected CI override error: $out"

# 2e. Stale aionc binary with wrong embedded commit or -dirty suffix must fail
cat > "$TMP/fake_aionc" <<'EOF'
#!/usr/bin/env sh
echo "aionc v0.1.0-dev (spec v0.1-core, commit 0000000, built test)"
EOF
chmod +x "$TMP/fake_aionc"
if out="$(AION_ROOT="$AION_ROOT" AIONC="$TMP/fake_aionc" bash scripts/check_aion_pin.sh 2>&1)"; then
    fail "check_aion_pin accepted stale aionc binary"
fi
printf '%s' "$out" | grep -Fq "stale or mismatched aionc binary" || fail "unexpected stale binary error: $out"

PIN_SHORT="$(tr -d ' \t\r\n' < "$ROOT/AION_PIN" | cut -c1-7)"
cat > "$TMP/dirty_aionc" <<EOF
#!/usr/bin/env sh
echo "aionc v0.1.0-dev (spec v0.1-core, commit ${PIN_SHORT}-dirty, built test)"
EOF
chmod +x "$TMP/dirty_aionc"
if out="$(AION_ROOT="$AION_ROOT" AIONC="$TMP/dirty_aionc" bash scripts/check_aion_pin.sh 2>&1)"; then
    fail "check_aion_pin accepted dirty aionc binary"
fi
printf '%s' "$out" | grep -Fq "stale or mismatched aionc binary" || fail "unexpected dirty binary error: $out"

echo "=== [M0 3/4] Strict CLI flag parsing checks ==="
# --help exits 0
"$GNOLAND" --help >/dev/null || fail "gnoland --help did not exit 0"
"$GNOLAND" start --help >/dev/null || fail "gnoland start --help did not exit 0"
"$GNOLAND" consensus-val --help >/dev/null || fail "gnoland consensus-val --help did not exit 0"

# Unknown subcommand exits 1
if out="$("$GNOLAND" bogus-cmd 2>&1)"; then
    fail "gnoland accepted unknown subcommand"
fi
printf '%s' "$out" | grep -Fq "unknown command" || fail "unexpected unknown cmd output: $out"

# Unknown flags on start, consensus-val, p2p-bridge, bench-storage, config, snapshot list must exit 1
for sub in "start --bogus-flag" "consensus-val --bogus-flag" "p2p-bridge --bogus-flag" "bench-storage --bogus-flag" "config init --bogus-flag" "snapshot list --bogus-flag"; do
    # shellcheck disable=SC2086
    if out="$("$GNOLAND" $sub 2>&1)"; then
        fail "gnoland $sub unexpectedly exited 0"
    fi
    printf '%s' "$out" | grep -Fq "unknown option" || fail "gnoland $sub unexpected msg: $out"
done

# Missing, empty, single-dash, or non-integer flag values must exit 1
for sub in "start --p2p-port" "start --rpc-port --smoke" "start --data-dir -genesis" "consensus-val --genesis" "consensus-val --p2p-port --allow-shutdown" "bench-storage --accounts"; do
    # shellcheck disable=SC2086
    if out="$("$GNOLAND" $sub 2>&1)"; then
        fail "gnoland $sub unexpectedly exited 0 on missing value"
    fi
    printf '%s' "$out" | grep -Fq "missing value" || fail "gnoland $sub unexpected missing-value msg: $out"
done

if out="$("$GNOLAND" start --data-dir "" 2>&1)"; then
    fail "gnoland start --data-dir '' unexpectedly exited 0"
fi
printf '%s' "$out" | grep -Fq "empty value" || fail "unexpected empty value msg: $out"

for sub in "start --val-index abc" "start --val-index -1" "consensus-val --p2p-port xyz"; do
    # shellcheck disable=SC2086
    if out="$("$GNOLAND" $sub 2>&1)"; then
        fail "gnoland $sub unexpectedly exited 0 on invalid integer"
    fi
    printf '%s' "$out" | grep -Eq "invalid non-negative integer|missing value" || fail "gnoland $sub unexpected int msg: $out"
done

for sub in "start --rpc-port 70000" "start --p2p-port 0" "consensus-val --rpc-port 70000" "consensus-val --p2p-port 70000"; do
    # shellcheck disable=SC2086
    if out="$("$GNOLAND" $sub 2>&1)"; then
        fail "gnoland $sub unexpectedly exited 0 on out-of-range port"
    fi
    printf '%s' "$out" | grep -Fq "out of range" || fail "gnoland $sub unexpected port range msg: $out"
done

for sub in "start --val-count 0 --smoke" "start --val-index 4 --val-count 4 --smoke"; do
    # shellcheck disable=SC2086
    if out="$("$GNOLAND" $sub 2>&1)"; then
        fail "gnoland $sub unexpectedly exited 0 on invalid val bounds"
    fi
    printf '%s' "$out" | grep -Fq "invalid val_index or val_count" || fail "gnoland $sub unexpected val bounds msg: $out"
done

if out="$("$GNOLAND" snapshot verify foo.snap extra-arg 2>&1)"; then
    fail "gnoland snapshot verify accepted extra argument"
fi
printf '%s' "$out" | grep -Fq "expected exactly 1" || fail "unexpected snapshot verify extra-arg msg: $out"

echo "=== [M0 4/4] Production lockdown of --allow-foreign-app-hash ==="
# 4a. Without --unsafe-test-only must exit 1
if out="$("$GNOLAND" consensus-val --allow-foreign-app-hash 2>&1)"; then
    fail "consensus-val allowed --allow-foreign-app-hash without --unsafe-test-only"
fi
printf '%s' "$out" | grep -Fq "forbidden in production" || fail "unexpected msg: $out"

# 4b. --unsafe-test-only alone must exit 1
if out="$("$GNOLAND" consensus-val --unsafe-test-only 2>&1)"; then
    fail "consensus-val allowed --unsafe-test-only alone"
fi
printf '%s' "$out" | grep -Fq "only valid together" || fail "unexpected msg: $out"

# Create a minimal valid priv_validator_key + genesis for production chain_id refusal & taint-marker tests.
"$GNOLAND" secrets init --data-dir "$TMP/sec" >/dev/null
VAL_ADDR="$("$GNOLAND" secrets get --data-dir "$TMP/sec" | sed -E 's/.*validator_address=([^ ]+).*/\1/')"
PUB_B64="$(python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); print(d["pub_key"]["value"])' "$TMP/sec/priv_validator_key.json")"

cat > "$TMP/prod_genesis.json" <<EOF
{
  "genesis_time": "2026-01-01T00:00:00Z",
  "chain_id": "aion-mainnet-1",
  "consensus_params": {},
  "validators": [{"address": "$VAL_ADDR", "pub_key": {"@type": "/tm.PubKeyEd25519", "value": "$PUB_B64"}, "power": "10", "name": "v0"}],
  "app_state": {"balances": []}
}
EOF

# 4c. Non-test chain_id must be refused even when BOTH flags are passed!
if out="$("$GNOLAND" consensus-val --genesis "$TMP/prod_genesis.json" --priv-val-key "$TMP/sec/priv_validator_key.json" --p2p-port 39991 --data-dir "$TMP/prod_data" --allow-foreign-app-hash --unsafe-test-only 2>&1)"; then
    fail "consensus-val allowed --allow-foreign-app-hash on production chain_id aion-mainnet-1"
fi
printf '%s' "$out" | grep -Fq "refused for non-test chain_id=aion-mainnet-1" || fail "unexpected prod chain_id msg: $out"
[ ! -f "$TMP/prod_data/UNSAFE_FOREIGN_APP_HASH.marker" ] || fail "taint marker written on refused prod start"

# 4c-bis. Test chain_id without --data-dir must also be refused so taint marker is always recorded!
cat > "$TMP/dev_genesis.json" <<EOF
{
  "genesis_time": "2026-01-01T00:00:00Z",
  "chain_id": "dev",
  "consensus_params": {},
  "validators": [{"address": "$VAL_ADDR", "pub_key": {"@type": "/tm.PubKeyEd25519", "value": "$PUB_B64"}, "power": "10", "name": "v0"}],
  "app_state": {"balances": []}
}
EOF
if out="$("$GNOLAND" consensus-val --genesis "$TMP/dev_genesis.json" --priv-val-key "$TMP/sec/priv_validator_key.json" --p2p-port 39993 --allow-foreign-app-hash --unsafe-test-only 2>&1)"; then
    fail "consensus-val allowed --allow-foreign-app-hash without --data-dir"
fi
printf '%s' "$out" | grep -Fq "requires --data-dir" || fail "unexpected missing data-dir msg: $out"

# 4d. Pre-tainted data-dir must refuse normal start across consensus-val, start, and snapshot list!
mkdir -p "$TMP/tainted_data"
echo "unsafe_foreign_app_hash chain_id=dev" > "$TMP/tainted_data/UNSAFE_FOREIGN_APP_HASH.marker"
if out="$("$GNOLAND" consensus-val --genesis "$TMP/prod_genesis.json" --priv-val-key "$TMP/sec/priv_validator_key.json" --p2p-port 39992 --data-dir "$TMP/tainted_data" 2>&1)"; then
    fail "consensus-val allowed normal start on tainted data-dir"
fi
printf '%s' "$out" | grep -Fq "previously tainted by --allow-foreign-app-hash" || fail "unexpected taint msg: $out"

if out="$("$GNOLAND" start --data-dir "$TMP/tainted_data" --smoke 2>&1)"; then
    fail "start allowed start on tainted data-dir"
fi
printf '%s' "$out" | grep -Fq "previously tainted by --allow-foreign-app-hash" || fail "unexpected start taint msg: $out"

if out="$("$GNOLAND" snapshot list --data-dir "$TMP/tainted_data" 2>&1)"; then
    fail "snapshot list allowed listing on tainted data-dir"
fi
printf '%s' "$out" | grep -Fq "previously tainted by --allow-foreign-app-hash" || fail "unexpected snapshot list taint msg: $out"

echo "M0_CLI_AND_PIN_PASS"
