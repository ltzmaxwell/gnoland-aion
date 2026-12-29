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
"$AIONC" check "${SIGN_FLAGS[@]}" --emit-cert "$CERTS/avl.cert.json" "$STDLIB/avl" >/dev/null
"$AIONC" check "${SIGN_FLAGS[@]}" --emit-cert "$CERTS/binary.cert.json" "$STDLIB/binary" >/dev/null
"$AIONC" check "${SIGN_FLAGS[@]}" --emit-cert "$CERTS/crypto.cert.json" "$STDLIB/crypto" >/dev/null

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

echo "========================================================================="
echo " TM2 1:1 Pure-Aion Full Verification Gate (Phases 1-5 + Legacy Facade)"
echo "========================================================================="

# -------------------------------------------------------------------------
verify_shell_pkg() {
    local pkg_dir="$1"
    local cert_out="$2"
    shift 2
    local dep_flags=("$@")

    echo "--- Verifying $pkg_dir (production daemon shell) ---"
    local check_out
    check_out="$("$AIONC" check --report "${PUB_FLAGS[@]}" "${SIGN_FLAGS[@]}" "${dep_flags[@]}" --emit-cert "$cert_out" "$pkg_dir")"
    echo "  check: $check_out"
    if [[ "$check_out" != *"status=proven"* ]] || [[ "$check_out" != *"unknown=0"* ]]; then
        echo "FAIL: $pkg_dir did not achieve status=proven unknown=0!" >&2
        exit 1
    fi
    local test_out
    test_out="$("$AIONC" test "${PUB_FLAGS[@]}" "${dep_flags[@]}" "$pkg_dir")"
    echo "  test:  $test_out"
    if [[ "$test_out" != *"0 leaks"* ]]; then
        echo "FAIL: $pkg_dir reported memory leaks!" >&2
        exit 1
    fi
}

# Phase 1: Foundation, Wire & Crypto (9 packages)
# -------------------------------------------------------------------------
verify_pkg packages/tm2/pkg/overflow "$CERTS/tm2_overflow.cert.json" yes
verify_pkg packages/tm2/pkg/amino    "$CERTS/tm2_amino.cert.json"    yes
verify_pkg packages/tm2/pkg/bitarray "$CERTS/tm2_bitarray.cert.json" yes \
    --dep-cert "$CERTS/tm2_amino.cert.json"
verify_pkg packages/tm2/pkg/bech32   "$CERTS/tm2_bech32.cert.json"   yes
verify_pkg packages/tm2/pkg/crypto/tmhash "$CERTS/tm2_tmhash.cert.json" yes

verify_pkg packages/tm2/pkg/crypto/merkle "$CERTS/tm2_merkle.cert.json" yes \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json"

verify_pkg packages/tm2/pkg/crypto "$CERTS/tm2_crypto.cert.json" yes \
    --gno-fns "address_len_valid,Ed25519PubkeyLenValid,Ed25519SigLenValid,Secp256k1PubkeyLenValid,multisig_threshold_valid,MultisigQuorumMet,secp256k1_privkey_len_valid,secp256k1_sig_len_valid,Ripemd160LenValid" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json"

verify_pkg packages/tm2/pkg/crypto/hd "$CERTS/tm2_hd.cert.json" yes \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json"

verify_pkg packages/tm2/pkg/std "$CERTS/tm2_std.cert.json" yes \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json"

# -------------------------------------------------------------------------
# Phase 2: Storage & State Layer (4 packages: db, iavl, bptree, store)
# -------------------------------------------------------------------------
verify_pkg packages/tm2/pkg/db "$CERTS/tm2_db.cert.json" yes \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json"

verify_pkg packages/tm2/pkg/iavl "$CERTS/tm2_iavl.cert.json" yes \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_db.cert.json"

verify_pkg packages/tm2/pkg/bptree "$CERTS/tm2_bptree.cert.json" yes \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json"

verify_pkg packages/tm2/pkg/store "$CERTS/tm2_store.cert.json" yes \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_db.cert.json" \
    --dep-cert "$CERTS/tm2_iavl.cert.json" \
    --dep-cert "$CERTS/tm2_bptree.cert.json"

# -------------------------------------------------------------------------
# Phase 3: BFT Core & Consensus Engine (8 packages)
# -------------------------------------------------------------------------
verify_pkg packages/tm2/pkg/bft/abci "$CERTS/tm2_abci.cert.json" yes \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json"

verify_shell_pkg packages/tm2/pkg/bft/types "$CERTS/tm2_bft_types.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json"

verify_shell_pkg packages/tm2/pkg/bft/privval "$CERTS/tm2_privval.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json" \
    --dep-cert "$CERTS/tm2_bft_types.cert.json"

verify_pkg packages/tm2/pkg/bft/wal "$CERTS/tm2_wal.cert.json" yes

verify_pkg packages/tm2/pkg/bft/blockstore "$CERTS/tm2_blockstore.cert.json" yes \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json" \
    --dep-cert "$CERTS/tm2_bft_types.cert.json"

verify_pkg packages/tm2/pkg/bft/mempool "$CERTS/tm2_mempool.cert.json" yes \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json"

verify_shell_pkg packages/tm2/pkg/bft/state "$CERTS/tm2_bft_state.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json" \
    --dep-cert "$CERTS/tm2_bft_types.cert.json"

verify_shell_pkg packages/tm2/pkg/bft/consensus "$CERTS/tm2_consensus.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json" \
    --dep-cert "$CERTS/tm2_bft_types.cert.json" \
    --dep-cert "$CERTS/tm2_privval.cert.json" \
    --dep-cert "$CERTS/tm2_wal.cert.json" \
    --dep-cert "$CERTS/tm2_blockstore.cert.json" \
    --dep-cert "$CERTS/tm2_bft_state.cert.json"

# -------------------------------------------------------------------------
# Phase 4: TM2 SDK + GnoVM Keeper (BaseApp, Auth, Bank, Params, GnoVM)
# -------------------------------------------------------------------------
verify_shell_pkg packages/tm2/pkg/sdk "$CERTS/tm2_sdk.cert.json" \
    --dep-cert "$CERTS/avl.cert.json" \
    --dep-cert "$CERTS/gnovm.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_std.cert.json" \
    --dep-cert "$CERTS/tm2_db.cert.json" \
    --dep-cert "$CERTS/tm2_iavl.cert.json" \
    --dep-cert "$CERTS/tm2_bptree.cert.json" \
    --dep-cert "$CERTS/tm2_store.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json"

# -------------------------------------------------------------------------
# Phase 5: P2P, Fast-Sync Blockchain, JSON-RPC 2.0 & Full TM2 Node (4 packages)
# -------------------------------------------------------------------------
verify_shell_pkg packages/tm2/pkg/p2p "$CERTS/tm2_p2p.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json"

verify_shell_pkg packages/tm2/pkg/bft/blockchain "$CERTS/tm2_blockchain.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_p2p.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json" \
    --dep-cert "$CERTS/tm2_bft_types.cert.json" \
    --dep-cert "$CERTS/tm2_blockstore.cert.json" \
    --dep-cert "$CERTS/tm2_bft_state.cert.json"

verify_shell_pkg packages/tm2/pkg/bft/rpc "$CERTS/tm2_rpc.cert.json" \
    --dep-cert "$CERTS/avl.cert.json" \
    --dep-cert "$CERTS/gnovm.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_std.cert.json" \
    --dep-cert "$CERTS/tm2_db.cert.json" \
    --dep-cert "$CERTS/tm2_iavl.cert.json" \
    --dep-cert "$CERTS/tm2_bptree.cert.json" \
    --dep-cert "$CERTS/tm2_store.cert.json" \
    --dep-cert "$CERTS/tm2_p2p.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json" \
    --dep-cert "$CERTS/tm2_sdk.cert.json" \
    --dep-cert "$CERTS/tm2_bft_types.cert.json" \
    --dep-cert "$CERTS/tm2_blockstore.cert.json" \
    --dep-cert "$CERTS/tm2_mempool.cert.json" \
    --dep-cert "$CERTS/tm2_bft_state.cert.json"

verify_shell_pkg packages/tm2/pkg/bft/node "$CERTS/tm2_node.cert.json" \
    --dep-cert "$CERTS/avl.cert.json" \
    --dep-cert "$CERTS/gnovm.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_std.cert.json" \
    --dep-cert "$CERTS/tm2_db.cert.json" \
    --dep-cert "$CERTS/tm2_iavl.cert.json" \
    --dep-cert "$CERTS/tm2_bptree.cert.json" \
    --dep-cert "$CERTS/tm2_store.cert.json" \
    --dep-cert "$CERTS/tm2_p2p.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json" \
    --dep-cert "$CERTS/tm2_sdk.cert.json" \
    --dep-cert "$CERTS/tm2_bft_types.cert.json" \
    --dep-cert "$CERTS/tm2_privval.cert.json" \
    --dep-cert "$CERTS/tm2_wal.cert.json" \
    --dep-cert "$CERTS/tm2_blockstore.cert.json" \
    --dep-cert "$CERTS/tm2_mempool.cert.json" \
    --dep-cert "$CERTS/tm2_bft_state.cert.json" \
    --dep-cert "$CERTS/tm2_consensus.cert.json" \
    --dep-cert "$CERTS/tm2_blockchain.cert.json" \
    --dep-cert "$CERTS/tm2_rpc.cert.json"

# -------------------------------------------------------------------------
# Production Daemon Shell: Persistent Storage, Live TCP/HTTP NetNode & tm2d CLI
# -------------------------------------------------------------------------

verify_shell_pkg packages/tm2/pkg/storage "$CERTS/tm2_storage.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_hd.cert.json" \
    --dep-cert "$CERTS/tm2_db.cert.json" \
    --dep-cert "$CERTS/tm2_p2p.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json" \
    --dep-cert "$CERTS/tm2_bft_types.cert.json" \
    --dep-cert "$CERTS/tm2_privval.cert.json" \
    --dep-cert "$CERTS/tm2_wal.cert.json" \
    --dep-cert "$CERTS/tm2_blockstore.cert.json" \
    --dep-cert "$CERTS/tm2_bft_state.cert.json" \
    --dep-cert "$CERTS/tm2_blockchain.cert.json"

verify_shell_pkg packages/tm2/pkg/netnode "$CERTS/tm2_netnode.cert.json" \
    --dep-cert "$CERTS/avl.cert.json" \
    --dep-cert "$CERTS/gnovm.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_hd.cert.json" \
    --dep-cert "$CERTS/tm2_std.cert.json" \
    --dep-cert "$CERTS/tm2_db.cert.json" \
    --dep-cert "$CERTS/tm2_iavl.cert.json" \
    --dep-cert "$CERTS/tm2_bptree.cert.json" \
    --dep-cert "$CERTS/tm2_store.cert.json" \
    --dep-cert "$CERTS/tm2_p2p.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json" \
    --dep-cert "$CERTS/tm2_sdk.cert.json" \
    --dep-cert "$CERTS/tm2_bft_types.cert.json" \
    --dep-cert "$CERTS/tm2_privval.cert.json" \
    --dep-cert "$CERTS/tm2_wal.cert.json" \
    --dep-cert "$CERTS/tm2_blockstore.cert.json" \
    --dep-cert "$CERTS/tm2_mempool.cert.json" \
    --dep-cert "$CERTS/tm2_bft_state.cert.json" \
    --dep-cert "$CERTS/tm2_consensus.cert.json" \
    --dep-cert "$CERTS/tm2_blockchain.cert.json" \
    --dep-cert "$CERTS/tm2_rpc.cert.json" \
    --dep-cert "$CERTS/tm2_node.cert.json" \
    --dep-cert "$CERTS/tm2_storage.cert.json"

echo "--- Building standalone bin/tm2d daemon binary ---"
"$AIONC" build "${PUB_FLAGS[@]}" \
    --dep-cert "$CERTS/avl.cert.json" \
    --dep-cert "$CERTS/gnovm.cert.json" \
    --dep-cert "$CERTS/binary.cert.json" \
    --dep-cert "$CERTS/tm2_overflow.cert.json" \
    --dep-cert "$CERTS/tm2_bitarray.cert.json" \
    --dep-cert "$CERTS/tm2_bech32.cert.json" \
    --dep-cert "$CERTS/tm2_amino.cert.json" \
    --dep-cert "$CERTS/tm2_tmhash.cert.json" \
    --dep-cert "$CERTS/tm2_merkle.cert.json" \
    --dep-cert "$CERTS/tm2_crypto.cert.json" \
    --dep-cert "$CERTS/tm2_hd.cert.json" \
    --dep-cert "$CERTS/tm2_std.cert.json" \
    --dep-cert "$CERTS/tm2_db.cert.json" \
    --dep-cert "$CERTS/tm2_iavl.cert.json" \
    --dep-cert "$CERTS/tm2_bptree.cert.json" \
    --dep-cert "$CERTS/tm2_store.cert.json" \
    --dep-cert "$CERTS/tm2_p2p.cert.json" \
    --dep-cert "$CERTS/tm2_abci.cert.json" \
    --dep-cert "$CERTS/tm2_sdk.cert.json" \
    --dep-cert "$CERTS/tm2_bft_types.cert.json" \
    --dep-cert "$CERTS/tm2_privval.cert.json" \
    --dep-cert "$CERTS/tm2_wal.cert.json" \
    --dep-cert "$CERTS/tm2_blockstore.cert.json" \
    --dep-cert "$CERTS/tm2_mempool.cert.json" \
    --dep-cert "$CERTS/tm2_bft_state.cert.json" \
    --dep-cert "$CERTS/tm2_consensus.cert.json" \
    --dep-cert "$CERTS/tm2_blockchain.cert.json" \
    --dep-cert "$CERTS/tm2_rpc.cert.json" \
    --dep-cert "$CERTS/tm2_node.cert.json" \
    --dep-cert "$CERTS/tm2_storage.cert.json" \
    --dep-cert "$CERTS/tm2_netnode.cert.json" \
    -o bin/tm2d packages/tm2/cmd/tm2d
echo "  build: bin/tm2d OK"

# -------------------------------------------------------------------------
# Existing packages/tm2 Facade (zero regressions)
# -------------------------------------------------------------------------
echo "--- Verifying packages/tm2 (existing facade) ---"
facade_out="$("$AIONC" check --report "${PUB_FLAGS[@]}" "${SIGN_FLAGS[@]}" --dep-cert "$CERTS/avl.cert.json" --dep-cert "$CERTS/binary.cert.json" --dep-cert "$CERTS/crypto.cert.json" --emit-cert "$CERTS/tm2.cert.json" packages/tm2)"
echo "  check: $facade_out"
if [[ "$facade_out" != *"status=proven"* ]] || [[ "$facade_out" != *"unknown=0"* ]]; then
    echo "FAIL: packages/tm2 facade did not achieve status=proven unknown=0!" >&2
    exit 1
fi

# -------------------------------------------------------------------------
# Live Multi-Process 5-Node TCP Cluster + Optional Upstream Go Interop Gate
# -------------------------------------------------------------------------
bash scripts/verify_tm2_cluster.sh

echo "========================================================================="
echo "OK: ALL 29 TM2 packages + bin/tm2d + 5-process live cluster passed!"
echo "========================================================================="
