#!/usr/bin/env bash
# Enforce exact pinned Aion compiler commit & binary provenance.
# Fails closed on missing AION_PIN, non-git AION_ROOT, wrong commit, dirty tree,
# or stale aionc binary whose embedded commit does not match AION_PIN.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PIN_FILE="${AION_PIN_FILE:-$ROOT_DIR/AION_PIN}"
AION_ROOT="${AION_ROOT:-$ROOT_DIR/../aion}"
AIONC="${AIONC:-$AION_ROOT/bin/aionc}"
CHECK_BINARY=1
CHECK_MAIN_ANCESTOR=0

for arg in "$@"; do
    case "$arg" in
        --source-only) CHECK_BINARY=0 ;;
        --check-main-ancestor) CHECK_MAIN_ANCESTOR=1 ;;
        *)
            echo "check_aion_pin.sh: unknown option: $arg" >&2
            exit 2
            ;;
    esac
done

if [ -n "${CI:-}" ] && [ "${AION_ALLOW_UNPINNED:-0}" = "1" ]; then
    echo "ERROR: AION_ALLOW_UNPINNED=1 is forbidden when CI is set" >&2
    exit 1
fi

if [ ! -f "$PIN_FILE" ]; then
    echo "ERROR: missing pin file $PIN_FILE" >&2
    exit 1
fi

EXPECTED_PIN="$(tr -d ' \t\r\n' < "$PIN_FILE")"
if ! printf '%s' "$EXPECTED_PIN" | grep -Eq '^[0-9a-f]{40}$'; then
    echo "ERROR: invalid AION_PIN '$EXPECTED_PIN' (must be 40 lowercase hex chars)" >&2
    exit 1
fi

if [ "${AION_ALLOW_UNPINNED:-0}" = "1" ]; then
    echo "WARN: AION_ALLOW_UNPINNED=1 (local override; pin=$EXPECTED_PIN)" >&2
    exit 0
fi

if [ ! -d "$AION_ROOT" ]; then
    echo "ERROR: AION_ROOT directory not found: $AION_ROOT" >&2
    exit 1
fi

AION_ABS="$(cd "$AION_ROOT" && pwd -P)"
TOPLEVEL="$(git -C "$AION_ABS" rev-parse --show-toplevel 2>/dev/null)" || {
    echo "ERROR: AION_ROOT is not a git repository: $AION_ABS" >&2
    exit 1
}
TOPLEVEL_ABS="$(cd "$TOPLEVEL" && pwd -P)"
if [ "$TOPLEVEL_ABS" != "$AION_ABS" ]; then
    echo "ERROR: AION_ROOT ($AION_ABS) is not the git repository top-level ($TOPLEVEL_ABS)" >&2
    exit 1
fi

ACTUAL_HEAD="$(git -C "$AION_ABS" rev-parse HEAD 2>/dev/null)" || {
    echo "ERROR: failed to read git HEAD in $AION_ABS" >&2
    exit 1
}
if [ "$ACTUAL_HEAD" != "$EXPECTED_PIN" ]; then
    echo "ERROR: Aion compiler pin mismatch!" >&2
    echo "  expected (AION_PIN): $EXPECTED_PIN" >&2
    echo "  actual   ($AION_ABS): $ACTUAL_HEAD" >&2
    echo "  fix: checkout $EXPECTED_PIN in a dedicated AION_ROOT checkout" >&2
    exit 1
fi

DIRTY="$(git -C "$AION_ABS" status --porcelain 2>/dev/null)" || {
    echo "ERROR: failed to check git status in $AION_ABS" >&2
    exit 1
}
if [ -n "$DIRTY" ]; then
    echo "ERROR: AION_ROOT ($AION_ABS) has uncommitted changes; pinned builds require a clean tree" >&2
    exit 1
fi

if [ "$CHECK_MAIN_ANCESTOR" = "1" ]; then
    if ! git -C "$AION_ABS" merge-base --is-ancestor "$EXPECTED_PIN" origin/main 2>/dev/null; then
        echo "ERROR: pinned commit $EXPECTED_PIN is not an ancestor of origin/main in $AION_ABS" >&2
        exit 1
    fi
fi

if [ "$CHECK_BINARY" = "1" ]; then
    if [ -f "$ROOT_DIR/aion.mod" ]; then
        LLM_REL="$(sed -n 's/^replace[[:space:]]\{1,\}aion\/llm[[:space:]]*=>[[:space:]]*//p' "$ROOT_DIR/aion.mod" | head -n 1 | tr -d '\r')"
        if [ -n "$LLM_REL" ]; then
            if [ ! -d "$ROOT_DIR/$LLM_REL" ]; then
                echo "ERROR: aion.mod replace target for aion/llm not found: $ROOT_DIR/$LLM_REL (expected $AION_ABS/packages/llm)" >&2
                exit 1
            fi
            LLM_ABS="$(cd "$ROOT_DIR/$LLM_REL" && pwd -P)"
            if [ "$LLM_ABS" != "$AION_ABS/packages/llm" ]; then
                echo "ERROR: aion.mod replace target ($LLM_ABS) does not match pinned AION_ROOT ($AION_ABS/packages/llm)" >&2
                exit 1
            fi
        fi
    fi
    if [ ! -x "$AIONC" ]; then
        echo "ERROR: aionc binary not found or not executable: $AIONC (run make -C $AION_ABS aionc)" >&2
        exit 1
    fi
    VER_OUT="$("$AIONC" version 2>&1)" || {
        echo "ERROR: failed to run '$AIONC version': $VER_OUT" >&2
        exit 1
    }
    SHORT_PIN="${EXPECTED_PIN:0:7}"
    if ! printf '%s' "$VER_OUT" | grep -Eq "commit ${SHORT_PIN}([,)[:space:]]|\$)" || printf '%s' "$VER_OUT" | grep -Fq -- "-dirty"; then
        echo "ERROR: stale or mismatched aionc binary at $AIONC!" >&2
        echo "  expected commit prefix: commit $SHORT_PIN (clean)" >&2
        echo "  actual version output:  $VER_OUT" >&2
        echo "  fix: rebuild with 'make -C $AION_ABS aionc'" >&2
        exit 1
    fi
fi
