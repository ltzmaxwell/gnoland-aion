#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
cd "$ROOT"

AION_ROOT="${AION_ROOT:-../aion}"
AIONC="${AIONC:-$AION_ROOT/bin/aionc}"
STDLIB="${STDLIB:-$AION_ROOT/src/stdlib}"
AION_ROOT="$AION_ROOT" AIONC="$AIONC" bash "$ROOT/scripts/check_aion_pin.sh"
CERTS="./bin/.certs"
mkdir -p "$CERTS"
if [ ! -f "$CERTS/ci.key" ]; then
    "$AIONC" cert keygen -o "$CERTS/ci" >/dev/null
fi
SIGN_FLAGS=(--sign-cert "$CERTS/ci.key")
PUB_FLAGS=(--pubkey "$CERTS/ci.pub")

# Helper: checks a package with --report + --emit-cert, asserts status=proven & unknown=0,
# verifies clean Tier-2 gnoprove lowering via emit-gno, and runs aionc test asserting 0 leaks.
verify_pkg() {
    local pkg_dir="$1"
    local cert_out="$2"
    local run_tests="$3"
    shift 3
    local gno_fns=""
    if [ "$#" -ge 2 ] && [ "$1" = "--gno-fns" ]; then
        gno_fns="$2"
        shift 2
    fi
    local dep_flags=("$@")

    echo "--- Verifying $pkg_dir ---"
    local check_out
    if [ "${#dep_flags[@]}" -gt 0 ]; then
        check_out="$("$AIONC" check --report "${PUB_FLAGS[@]}" "${SIGN_FLAGS[@]}" "${dep_flags[@]}" --emit-cert "$cert_out" "$pkg_dir")"
    else
        check_out="$("$AIONC" check --report "${SIGN_FLAGS[@]}" --emit-cert "$cert_out" "$pkg_dir")"
    fi
    echo "  check: $check_out"
    if [[ "$check_out" != *"status=proven"* ]] || [[ "$check_out" != *"unknown=0"* ]]; then
        echo "FAIL: $pkg_dir did not achieve status=proven unknown=0!" >&2
        exit 1
    fi

    local gno_flags=()
    if [ -n "$gno_fns" ]; then
        gno_flags+=(--gnoprove-fn "$gno_fns")
    fi
    if [ "${#dep_flags[@]}" -gt 0 ]; then
        "$AIONC" emit-gno "${PUB_FLAGS[@]}" ${gno_flags[@]+"${gno_flags[@]}"} "${dep_flags[@]}" "$pkg_dir" >/dev/null
    else
        "$AIONC" emit-gno ${gno_flags[@]+"${gno_flags[@]}"} "$pkg_dir" >/dev/null
    fi
    echo "  emit-gno: OK"

    if [ "$run_tests" = "yes" ]; then
        local test_out
        if [ "${#dep_flags[@]}" -gt 0 ]; then
            test_out="$("$AIONC" test "${PUB_FLAGS[@]}" "${dep_flags[@]}" "$pkg_dir")"
        else
            test_out="$("$AIONC" test "$pkg_dir")"
        fi
        echo "  test:  $test_out"
        if [[ "$test_out" != *"0 leaks"* ]]; then
            echo "FAIL: $pkg_dir reported memory leaks!" >&2
            exit 1
        fi
    fi
}

verify_shell_pkg() {
    local pkg_dir="$1"
    local cert_out="$2"
    shift 2
    local dep_flags=("$@")

    echo "--- Verifying $pkg_dir (native shell) ---"
    local check_out
    if [ "${#dep_flags[@]}" -gt 0 ]; then
        check_out="$("$AIONC" check --report "${PUB_FLAGS[@]}" "${SIGN_FLAGS[@]}" "${dep_flags[@]}" --emit-cert "$cert_out" "$pkg_dir")"
    else
        check_out="$("$AIONC" check --report "${SIGN_FLAGS[@]}" --emit-cert "$cert_out" "$pkg_dir")"
    fi
    echo "  check: $check_out"
    if [[ "$check_out" != *"status=proven"* ]] || [[ "$check_out" != *"unknown=0"* ]]; then
        echo "FAIL: $pkg_dir did not achieve status=proven unknown=0!" >&2
        exit 1
    fi
    local test_out
    if [ "${#dep_flags[@]}" -gt 0 ]; then
        test_out="$("$AIONC" test "${PUB_FLAGS[@]}" "${dep_flags[@]}" "$pkg_dir")"
    else
        test_out="$("$AIONC" test "$pkg_dir")"
    fi
    echo "  test:  $test_out"
    if [[ "$test_out" != *"0 leaks"* ]]; then
        echo "FAIL: $pkg_dir reported memory leaks!" >&2
        exit 1
    fi
}

echo "========================================================================="
echo " Aion.land (1:1 gno.land) Pure-Aion Full Verification Gate (Phases 1-5)"
echo "========================================================================="

echo "--- Verifying packages/gnovm cert freshness & transitive proof reachability ---"
if [ ! -f "$CERTS/gnovm.cert.json" ] || [ ! -f "$CERTS/avl.cert.json" ]; then
    echo "FAIL: $CERTS/gnovm.cert.json missing — run 'make gnovm' first" >&2
    exit 1
fi
"$AIONC" verify-cert --dep-cert "$CERTS/avl.cert.json" packages/gnovm "$CERTS/gnovm.cert.json"
python3 scripts/proof_use.py --self-test --strict "$CERTS/gnovm.cert.json"

TM2_SDK_DEPS=(
    --dep-cert "$CERTS/avl.cert.json"
    --dep-cert "$CERTS/binary.cert.json"
    --dep-cert "$CERTS/crypto.cert.json"
    --dep-cert "$CERTS/gnovm.cert.json"
    --dep-cert "$CERTS/tm2_overflow.cert.json"
    --dep-cert "$CERTS/tm2_bitarray.cert.json"
    --dep-cert "$CERTS/tm2_bech32.cert.json"
    --dep-cert "$CERTS/tm2_amino.cert.json"
    --dep-cert "$CERTS/tm2_tmhash.cert.json"
    --dep-cert "$CERTS/tm2_merkle.cert.json"
    --dep-cert "$CERTS/tm2_crypto.cert.json"
    --dep-cert "$CERTS/tm2_hd.cert.json"
    --dep-cert "$CERTS/tm2_std.cert.json"
    --dep-cert "$CERTS/tm2_db.cert.json"
    --dep-cert "$CERTS/tm2_iavl.cert.json"
    --dep-cert "$CERTS/tm2_bptree.cert.json"
    --dep-cert "$CERTS/tm2_store.cert.json"
    --dep-cert "$CERTS/tm2_abci.cert.json"
    --dep-cert "$CERTS/tm2_sdk.cert.json"
)

TM2_FULL_DEPS=(
    "${TM2_SDK_DEPS[@]}"
    --dep-cert "$CERTS/tm2_p2p.cert.json"
    --dep-cert "$CERTS/tm2_bft_types.cert.json"
    --dep-cert "$CERTS/tm2_privval.cert.json"
    --dep-cert "$CERTS/tm2_wal.cert.json"
    --dep-cert "$CERTS/tm2_blockstore.cert.json"
    --dep-cert "$CERTS/tm2_mempool.cert.json"
    --dep-cert "$CERTS/tm2_bft_state.cert.json"
    --dep-cert "$CERTS/tm2_consensus.cert.json"
    --dep-cert "$CERTS/tm2_blockchain.cert.json"
    --dep-cert "$CERTS/tm2_rpc.cert.json"
)

# -------------------------------------------------------------------------
# Phase 1: Denom, Logging, Upgrades Ledger & VM SDK (4 packages)
# -------------------------------------------------------------------------
verify_pkg packages/aionland/pkg/gnoland/ugnot "$CERTS/al_ugnot.cert.json"    yes
verify_pkg packages/aionland/pkg/log           "$CERTS/al_log.cert.json"      yes
verify_pkg packages/aionland/pkg/upgrades      "$CERTS/al_upgrades.cert.json" yes
verify_shell_pkg packages/aionland/pkg/sdk/vm  "$CERTS/al_sdk_vm.cert.json" \
    "${TM2_SDK_DEPS[@]}" \
    --dep-cert "$CERTS/al_ugnot.cert.json"

# -------------------------------------------------------------------------
# Phase 2: Full GnoLand App, Genesis & Node (1 package)
# -------------------------------------------------------------------------
verify_shell_pkg packages/aionland/pkg/gnoland "$CERTS/al_gnoland.cert.json" \
    "${TM2_FULL_DEPS[@]}" \
    --dep-cert "$CERTS/al_ugnot.cert.json" \
    --dep-cert "$CERTS/al_log.cert.json" \
    --dep-cert "$CERTS/al_upgrades.cert.json" \
    --dep-cert "$CERTS/al_sdk_vm.cert.json"

# -------------------------------------------------------------------------
# Phase 3: GnoClient & KeysCLI (2 packages)
# -------------------------------------------------------------------------
verify_shell_pkg packages/aionland/pkg/gnoclient "$CERTS/al_gnoclient.cert.json" \
    "${TM2_FULL_DEPS[@]}" \
    --dep-cert "$CERTS/al_ugnot.cert.json" \
    --dep-cert "$CERTS/al_log.cert.json" \
    --dep-cert "$CERTS/al_upgrades.cert.json" \
    --dep-cert "$CERTS/al_sdk_vm.cert.json" \
    --dep-cert "$CERTS/al_gnoland.cert.json"

verify_shell_pkg packages/aionland/pkg/keyscli "$CERTS/al_keyscli.cert.json" \
    "${TM2_FULL_DEPS[@]}" \
    --dep-cert "$CERTS/al_ugnot.cert.json" \
    --dep-cert "$CERTS/al_log.cert.json" \
    --dep-cert "$CERTS/al_upgrades.cert.json" \
    --dep-cert "$CERTS/al_sdk_vm.cert.json" \
    --dep-cert "$CERTS/al_gnoland.cert.json" \
    --dep-cert "$CERTS/al_gnoclient.cert.json"

# -------------------------------------------------------------------------
# Phase 4: Full GnoWeb / AionWeb Server Stack (5 packages)
# -------------------------------------------------------------------------
verify_pkg packages/aionland/pkg/gnoweb/weburl     "$CERTS/al_gnoweb_weburl.cert.json"     yes
verify_pkg packages/aionland/pkg/gnoweb/markdown   "$CERTS/al_gnoweb_markdown.cert.json"   yes
verify_pkg packages/aionland/pkg/gnoweb/components "$CERTS/al_gnoweb_components.cert.json" yes \
    --dep-cert "$CERTS/al_gnoweb_markdown.cert.json"

verify_shell_pkg packages/aionland/pkg/gnoweb/indexer "$CERTS/al_gnoweb_indexer.cert.json" \
    "${TM2_FULL_DEPS[@]}" \
    --dep-cert "$CERTS/al_ugnot.cert.json" \
    --dep-cert "$CERTS/al_log.cert.json" \
    --dep-cert "$CERTS/al_upgrades.cert.json" \
    --dep-cert "$CERTS/al_sdk_vm.cert.json" \
    --dep-cert "$CERTS/al_gnoland.cert.json"

verify_shell_pkg packages/aionland/pkg/gnoweb "$CERTS/al_gnoweb.cert.json" \
    "${TM2_FULL_DEPS[@]}" \
    --dep-cert "$CERTS/al_ugnot.cert.json" \
    --dep-cert "$CERTS/al_log.cert.json" \
    --dep-cert "$CERTS/al_upgrades.cert.json" \
    --dep-cert "$CERTS/al_sdk_vm.cert.json" \
    --dep-cert "$CERTS/al_gnoland.cert.json" \
    --dep-cert "$CERTS/al_gnoclient.cert.json" \
    --dep-cert "$CERTS/al_gnoweb_weburl.cert.json" \
    --dep-cert "$CERTS/al_gnoweb_markdown.cert.json" \
    --dep-cert "$CERTS/al_gnoweb_components.cert.json" \
    --dep-cert "$CERTS/al_gnoweb_indexer.cert.json"

# -------------------------------------------------------------------------
# Phase 5: End-to-End Integration Suite (1 package)
# -------------------------------------------------------------------------
verify_shell_pkg packages/aionland/pkg/integration "$CERTS/al_integration.cert.json" \
    "${TM2_FULL_DEPS[@]}" \
    --dep-cert "$CERTS/al_ugnot.cert.json" \
    --dep-cert "$CERTS/al_log.cert.json" \
    --dep-cert "$CERTS/al_upgrades.cert.json" \
    --dep-cert "$CERTS/al_sdk_vm.cert.json" \
    --dep-cert "$CERTS/al_gnoland.cert.json" \
    --dep-cert "$CERTS/al_gnoclient.cert.json" \
    --dep-cert "$CERTS/al_keyscli.cert.json" \
    --dep-cert "$CERTS/al_gnoweb_weburl.cert.json" \
    --dep-cert "$CERTS/al_gnoweb_markdown.cert.json" \
    --dep-cert "$CERTS/al_gnoweb_components.cert.json" \
    --dep-cert "$CERTS/al_gnoweb_indexer.cert.json" \
    --dep-cert "$CERTS/al_gnoweb.cert.json"

# -------------------------------------------------------------------------
# CLI Binaries (apps/gnoland, apps/gnokey, apps/gnoweb) Build + Smoke Tests
# -------------------------------------------------------------------------
ALL_AL_DEPS=(
    "${TM2_FULL_DEPS[@]}"
    --dep-cert "$CERTS/tm2_node.cert.json"
    --dep-cert "$CERTS/tm2_storage.cert.json"
    --dep-cert "$CERTS/tm2_netnode.cert.json"
    --dep-cert "$CERTS/al_ugnot.cert.json"
    --dep-cert "$CERTS/al_log.cert.json"
    --dep-cert "$CERTS/al_upgrades.cert.json"
    --dep-cert "$CERTS/al_sdk_vm.cert.json"
    --dep-cert "$CERTS/al_gnoland.cert.json"
    --dep-cert "$CERTS/al_gnoclient.cert.json"
    --dep-cert "$CERTS/al_keyscli.cert.json"
    --dep-cert "$CERTS/al_gnoweb_weburl.cert.json"
    --dep-cert "$CERTS/al_gnoweb_markdown.cert.json"
    --dep-cert "$CERTS/al_gnoweb_components.cert.json"
    --dep-cert "$CERTS/al_gnoweb_indexer.cert.json"
    --dep-cert "$CERTS/al_gnoweb.cert.json"
)

echo "--- Verifying packages/llm (Verifiable AI Judge Engine) ---"
"$AIONC" check --strict-caps "${SIGN_FLAGS[@]}" --emit-cert "$CERTS/nn.cert.json" "$AION_ROOT/packages/nn" >/dev/null
"$AIONC" check --strict-caps "${SIGN_FLAGS[@]}" --emit-cert "$CERTS/errors.cert.json" "$STDLIB/errors" >/dev/null
"$AIONC" check --strict-caps "${SIGN_FLAGS[@]}" --emit-cert "$CERTS/utf8.cert.json" "$STDLIB/utf8" >/dev/null
"$AIONC" check --strict-caps "${PUB_FLAGS[@]}" "${SIGN_FLAGS[@]}" --dep-cert "$CERTS/errors.cert.json" --dep-cert "$CERTS/utf8.cert.json" --emit-cert "$CERTS/json.cert.json" "$STDLIB/encoding/json" >/dev/null
llm_check_out="$("$AIONC" check --strict-caps --report "${PUB_FLAGS[@]}" "${SIGN_FLAGS[@]}" --dep-cert "$CERTS/nn.cert.json" --dep-cert "$CERTS/errors.cert.json" --dep-cert "$CERTS/utf8.cert.json" --dep-cert "$CERTS/json.cert.json" --emit-cert "$CERTS/llm.cert.json" "$AION_ROOT/packages/llm")"
echo "  check: $llm_check_out"
if [[ "$llm_check_out" != *"status=proven"* ]] || [[ "$llm_check_out" != *"unknown=0"* ]]; then
    echo "FAIL: packages/llm did not achieve status=proven unknown=0!" >&2
    exit 1
fi

echo "--- Building & Smoke-Testing CLI Binaries (gnoland, gnokey, gnoweb) ---"
"$AIONC" build "${PUB_FLAGS[@]}" "${ALL_AL_DEPS[@]}" \
    --dep-cert "$CERTS/nn.cert.json" \
    --dep-cert "$CERTS/errors.cert.json" \
    --dep-cert "$CERTS/utf8.cert.json" \
    --dep-cert "$CERTS/json.cert.json" \
    --dep-cert "$CERTS/llm.cert.json" \
    --c-src apps/gnoland/net_sigpipe.c \
    -o ./bin/gnoland apps/gnoland/main.ao
"$AIONC" build "${PUB_FLAGS[@]}" "${ALL_AL_DEPS[@]}" --c-src apps/gnoland/net_sigpipe.c -o ./bin/gnokey  apps/gnokey/main.ao
"$AIONC" build "${PUB_FLAGS[@]}" "${ALL_AL_DEPS[@]}" --c-src apps/gnoland/net_sigpipe.c -o ./bin/gnoweb  apps/gnoweb/main.ao

gnoland_out="$(./bin/gnoland start --chain-id aionland-smoke --smoke)"
echo "  gnoland: $gnoland_out"
[[ "$gnoland_out" == *"gnoland_smoke_ok"* ]] || { echo "FAIL: gnoland smoke"; exit 1; }
AION_GNOLAND=./bin/gnoland bash scripts/consensus_disk_error_test.sh

gnokey_out="$(./bin/gnokey addr alice test-seed && ./bin/gnokey cla sign test-seed "Aion CLA v1")"
echo "  gnokey:  $gnokey_out"
[[ "$gnokey_out" == *"verified=1"* ]] || { echo "FAIL: gnokey smoke"; exit 1; }

(
    sec_tmp="$(mktemp -d "${TMPDIR:-/tmp}/aion_secrets_smoke.XXXXXX")"
    trap 'rm -rf "$sec_tmp"' EXIT
    s1="$(./bin/gnoland secrets init --data-dir "$sec_tmp/v1")"
    s2="$(./bin/gnoland secrets init --data-dir "$sec_tmp/v2")"
    a1="$(echo "$s1" | sed -n 's/.*validator_address=\([^ ]*\).*/\1/p')"
    a2="$(echo "$s2" | sed -n 's/.*validator_address=\([^ ]*\).*/\1/p')"
    n1="$(echo "$s1" | sed -n 's/.*node_id=\([^ ]*\).*/\1/p')"
    n2="$(echo "$s2" | sed -n 's/.*node_id=\([^ ]*\).*/\1/p')"
    [[ -n "$a1" && -n "$a2" && "$a1" != "$a2" && "$n1" != "$n2" ]] || { echo "FAIL: secrets init CSPRNG collision"; exit 1; }
    ! ./bin/gnoland secrets init --data-dir "$sec_tmp/v1" >/dev/null 2>&1 || { echo "FAIL: secrets init overwrote without --force"; exit 1; }
    ! ./bin/gnoland secrets init --data-dir --force >/dev/null 2>&1 || { echo "FAIL: secrets init accepted --force as --data-dir"; exit 1; }
    cp -R "$sec_tmp/v1" "$sec_tmp/active_val"
    printf '{"height":"5","round":"0","step":3}\n' > "$sec_tmp/active_val/priv_validator_state.json"
    ! ./bin/gnoland secrets init --force --data-dir "$sec_tmp/active_val" >/dev/null 2>&1 || { echo "FAIL: secrets init --force overwrote height>0 priv_validator_state.json"; exit 1; }
    mkdir -p "$sec_tmp/cons_home/secrets"
    cp -R "$sec_tmp/v1/." "$sec_tmp/cons_home/secrets/"
    printf '{"height":"7","round":"0","step":3}\n' > "$sec_tmp/cons_home/priv_validator_state.json"
    ! ./bin/gnoland secrets init --force --data-dir "$sec_tmp/cons_home/secrets" >/dev/null 2>&1 || { echo "FAIL: secrets init --force overwrote active parent consensus-val home"; exit 1; }
    ! (cd "$sec_tmp/cons_home" && "$OLDPWD/bin/gnoland" secrets init --force --data-dir secrets >/dev/null 2>&1) || { echo "FAIL: secrets init --force bypassed via relative secrets"; exit 1; }
    ! (cd "$sec_tmp/cons_home" && "$OLDPWD/bin/gnoland" secrets init --force --data-dir secrets/. >/dev/null 2>&1) || { echo "FAIL: secrets init --force bypassed via secrets/."; exit 1; }
    g1="$(./bin/gnoland secrets get --data-dir "$sec_tmp/v1")"
    [[ "$g1" == *"validator_address=$a1"* && "$g1" == *"node_id=$n1"* ]] || { echo "FAIL: secrets get mismatch: $g1"; exit 1; }
    v1="$(./bin/gnoland secrets verify --data-dir "$sec_tmp/v1")"
    [[ "$v1" == *"secrets_ok address=$a1"* && "$v1" == *"files=3"* ]] || { echo "FAIL: secrets verify failed: $v1"; exit 1; }
    ! ./bin/gnoland secrets verify >/dev/null 2>&1 || { echo "FAIL: secrets verify accepted missing args"; exit 1; }
    cp -R "$sec_tmp/v1" "$sec_tmp/bad_dup_key"
    python3 -c 'import sys; p=sys.argv[1]; s=open(p).read().replace("\"priv_key\":", "\"priv_key\":{},\"priv_key\":", 1); open(p,"w").write(s)' "$sec_tmp/bad_dup_key/priv_validator_key.json"
    ! ./bin/gnoland secrets verify --data-dir "$sec_tmp/bad_dup_key" >/dev/null 2>&1 || { echo "FAIL: secrets verify accepted duplicate priv_key"; exit 1; }
    cp -R "$sec_tmp/v1" "$sec_tmp/bad_uesc_key"
    python3 -c 'import sys; p=sys.argv[1]; s=open(p).read().strip()[:-1] + ",\"\\u0070riv_key\":{\"value\":\"evil\"}}\n"; open(p,"w").write(s)' "$sec_tmp/bad_uesc_key/priv_validator_key.json"
    ! ./bin/gnoland secrets verify --data-dir "$sec_tmp/bad_uesc_key" >/dev/null 2>&1 || { echo "FAIL: secrets verify accepted unicode-escaped duplicate priv_key"; exit 1; }
    cp -R "$sec_tmp/v1" "$sec_tmp/bad_bracket"
    python3 -c 'import sys; p=sys.argv[1]; s=open(p).read().replace("{", "{\"x\":[},", 1); open(p,"w").write(s)' "$sec_tmp/bad_bracket/priv_validator_key.json"
    ! ./bin/gnoland secrets verify --data-dir "$sec_tmp/bad_bracket" >/dev/null 2>&1 || { echo "FAIL: secrets verify accepted mismatched brackets"; exit 1; }
    cp -R "$sec_tmp/v1" "$sec_tmp/bad_nested_key"
    python3 -c 'import sys; p=sys.argv[1]; s=open(p).read().replace("{", "{\"wrapper\":{\"priv_key\":{\"value\":\"dead\"}},", 1); open(p,"w").write(s)' "$sec_tmp/bad_nested_key/priv_validator_key.json"
    ./bin/gnoland secrets verify --data-dir "$sec_tmp/bad_nested_key" >/dev/null 2>&1 || { echo "FAIL: secrets verify failed on nested unrelated priv_key"; exit 1; }
    cp -R "$sec_tmp/v1" "$sec_tmp/bad_addr"
    python3 -c 'import sys; p=sys.argv[1]; s=open(p).read().replace(sys.argv[2], "g100000000000000000000000000000000000000"); open(p,"w").write(s)' "$sec_tmp/bad_addr/priv_validator_key.json" "$a1"
    ! ./bin/gnoland secrets verify --data-dir "$sec_tmp/bad_addr" >/dev/null 2>&1 || { echo "FAIL: secrets verify accepted tampered address"; exit 1; }
    cp -R "$sec_tmp/v1" "$sec_tmp/missing_state"
    rm -f "$sec_tmp/missing_state/priv_validator_state.json"
    ! ./bin/gnoland secrets verify --data-dir "$sec_tmp/missing_state" >/dev/null 2>&1 || { echo "FAIL: secrets verify accepted missing priv_validator_state.json"; exit 1; }
    mnem="$(./bin/gnokey generate)"
    ka="$(./bin/gnokey add op1 --home "$sec_tmp/ks1" --mnemonic "$mnem" --password "OpTestPass!2026")"
    kaddr="$(echo "$ka" | sed -n 's/.*address=\([^ ]*\).*/\1/p')"
    [[ -n "$kaddr" ]] || { echo "FAIL: gnokey add failed: $ka"; exit 1; }
    ! ./bin/gnokey export op1 --home "$sec_tmp/ks1" --password "WrongPass" --out "$sec_tmp/bad.armor" >/dev/null 2>&1 || { echo "FAIL: gnokey export accepted wrong password"; exit 1; }
    ./bin/gnokey export op1 --home "$sec_tmp/ks1" --password "OpTestPass!2026" --out "$sec_tmp/op1.armor" >/dev/null
    ! ./bin/gnokey import op2 "$sec_tmp/op1.armor" --home "$sec_tmp/ks2" --password "WrongPass" >/dev/null 2>&1 || { echo "FAIL: gnokey import accepted wrong password"; exit 1; }
    ki="$(./bin/gnokey import op2 "$sec_tmp/op1.armor" --home "$sec_tmp/ks2" --password "OpTestPass!2026")"
    [[ "$ki" == *"address=$kaddr"* ]] || { echo "FAIL: gnokey import address mismatch: $ki"; exit 1; }
    echo "  secrets+keystore: OK (CSPRNG, overwrite guard, verify fail-closed, gnokey add/export/import)"
)

gnoweb_out="$(./bin/gnoweb --chain-id aionland-smoke --smoke)"
echo "  gnoweb:  $gnoweb_out"
[[ "$gnoweb_out" == *"gnoweb_smoke_ok home_status=200"* ]] || { echo "FAIL: gnoweb smoke"; exit 1; }

# -------------------------------------------------------------------------
# Existing packages/aionland Legacy Facade (zero regressions)
# -------------------------------------------------------------------------
echo "--- Verifying packages/aionland (existing facade) ---"
facade_out="$("$AIONC" check --report "${PUB_FLAGS[@]}" "${SIGN_FLAGS[@]}" \
    --dep-cert "$CERTS/avl.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/crypto.cert.json" \
    --dep-cert "$CERTS/tm2.cert.json" \
    --dep-cert "$CERTS/gnovm.cert.json" \
    --emit-cert "$CERTS/aionland.cert.json" \
    packages/aionland)"
echo "  check: $facade_out"
if [[ "$facade_out" != *"status=proven"* ]] || [[ "$facade_out" != *"unknown=0"* ]]; then
    echo "FAIL: packages/aionland facade did not achieve status=proven unknown=0!" >&2
    exit 1
fi

echo "========================================================================="
echo "OK: ALL 14 Aion.land packages (13 pkg/* + facade) & 3 CLIs PASSED!"
echo "========================================================================="
