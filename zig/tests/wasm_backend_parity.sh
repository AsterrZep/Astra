#!/usr/bin/env bash
# Wasm-backend differential parity (DEC-044): every case through the zig VM
# (reference) and through the freestanding Wasm backend
# (--emit-wasm -> WASI preview1 module -> Node WASI via demo/wasi_run.mjs);
# stdout, stderr and the exit code must match byte-for-byte.
#
#   ./zig/tests/wasm_backend_parity.sh     # exit 1 on divergence or skip
#
# Requires the compiler built with -Dwasm (zig build -Dwasm) and Node >= 22.
# No clang, wasm-ld or WASI sysroot: the backend writes the module itself.
#
# This is a second, independent Wasm route. The LLVM wasm32-wasi route keeps
# its own gate (llvm_wasm.sh).
#
# The backend covers a subset (scalars, strings, arrays, structs, control
# flow). A case outside it is rejected at compile time with exit 5 ("not
# supported by the Wasm backend"). Such a case must be listed in EXCLUDE with
# its reason. Any other skip is a failure: coverage must never shrink silently.
set -u

here=$(cd "$(dirname "$0")" && pwd)
zigdir=$(cd "$here/.." && pwd)
root=$(cd "$zigdir/.." && pwd)
ASTRA_ZIG="${ASTRA_ZIG:-$zigdir/zig-out/bin/astra-zig}"
WASI_RUNNER="$root/demo/wasi_run.mjs"
NODE="${ASTRA_WASM_NODE:-node}"

die() { echo "wasm_backend_parity: $*" >&2; exit 2; }

[ -x "$ASTRA_ZIG" ] || die "missing $ASTRA_ZIG (build with 'zig build -Dwasm')"
command -v "$NODE" >/dev/null 2>&1 || die "$NODE not found (install node >= 22 or set ASTRA_WASM_NODE)"
NODE_MAJOR=$("$NODE" -p 'process.versions.node.split(".")[0]' 2>/dev/null || echo 0)
case "$NODE_MAJOR" in (''|*[!0-9]*) NODE_MAJOR=0;; esac
[ "$NODE_MAJOR" -ge 22 ] || die "$NODE is v$NODE_MAJOR; the gate needs >= 22"

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

# Fail fast if the binary lacks the backend.
"$ASTRA_ZIG" --emit-wasm "$zigdir/tests/llvm/fib.astra" >/dev/null 2>"$work/probe.err"
if [ $? = 2 ] && grep -q "requires the compiler to be built with" "$work/probe.err"; then
    cat "$work/probe.err" >&2
    die "build the compiler with 'zig build -Dwasm' first"
fi
rm -f "$zigdir/tests/llvm/fib.wasm"

# Snapshot the inputs: emitting writes a .wasm next to each .astra.
mkdir -p "$work/conf" "$work/llvm" "$work/cg"
cp -r "$root/seed/tests/conformance/." "$work/conf/"
cp -r "$zigdir/tests/llvm/." "$work/llvm/"
cp "$root"/seed/tests/codegen/*.astra "$work/cg/" 2>/dev/null || true

# Cases deliberately outside the backend's subset, one per line:
#   <rel path>  <reason>
# The reasons are the known gaps recorded in DEC-044.
EXCLUDE_FILE="$here/wasm_backend/exclude.txt"
EXCLUDE=""
[ -f "$EXCLUDE_FILE" ] && EXCLUDE=$(grep -v '^#' "$EXCLUDE_FILE" | awk 'NF {print $1}')

total=0
skip=0
excl=0
fail=0

while IFS= read -r f; do
    case "$f" in
        "$work/conf"/*) rel=${f#"$work/conf/"} ;;
        "$work/cg"/*) rel="codegen/${f#"$work/cg/"}" ;;
        *) rel="llvm/${f#"$work/llvm/"}" ;;
    esac
    total=$((total + 1))

    if printf '%s\n' "$EXCLUDE" | grep -qxF "$rel"; then
        excl=$((excl + 1))
        continue
    fi

    extra=""
    if grep -qE '^(import|from|use) ' "$f"; then
        extra="--single-file"
    fi

    # Reference: zig VM. stdin pinned empty, same as the other parity gates.
    "$ASTRA_ZIG" $extra "$f" </dev/null >"$work/vm.out" 2>"$work/vm.err"
    vm_rc=$?

    # Step 1: emit the module. Exit 5 = outside the subset.
    base=${f%.astra}
    "$ASTRA_ZIG" --emit-wasm $extra "$f" >"$work/emit.out" 2>"$work/emit.err"
    emit_rc=$?
    if [ "$emit_rc" = 5 ]; then
        echo "skip $rel ($(sed -n 's/.*error: \([A-Za-z]*\): not supported.*/\1/p' "$work/emit.err"))"
        skip=$((skip + 1))
        continue
    elif [ "$emit_rc" != 0 ]; then
        # A program the VM rejects at compile time must be rejected here too.
        if [ "$vm_rc" != 0 ] && [ ! -s "$work/vm.out" ] && [ "$emit_rc" = "$vm_rc" ]; then
            echo "ok   $rel (compile error in both)"
            continue
        fi
        echo "FAIL $rel: --emit-wasm exit $emit_rc"
        sed 's/^/    /' "$work/emit.err"
        fail=$((fail + 1))
        continue
    fi

    # Step 2: run under Node WASI and compare. --no-warnings keeps Node's
    # experimental-WASI note off stderr.
    "$NODE" --no-warnings "$WASI_RUNNER" "$base.wasm" \
        </dev/null >"$work/wasm.out" 2>"$work/wasm.err"
    wasm_rc=$?

    bad=0
    [ "$vm_rc" != "$wasm_rc" ] && bad=1
    cmp -s "$work/vm.out" "$work/wasm.out" || bad=1
    cmp -s "$work/vm.err" "$work/wasm.err" || bad=1

    if [ "$bad" = 1 ]; then
        echo "FAIL $rel (rc vm=$vm_rc wasm=$wasm_rc)"
        diff "$work/vm.out" "$work/wasm.out" | head -10 | sed 's/^/    out: /'
        diff "$work/vm.err" "$work/wasm.err" | head -10 | sed 's/^/    err: /'
        fail=$((fail + 1))
    else
        echo "ok   $rel"
    fi
done < <(
    find "$work/conf" -name '*.astra' ! -path '*/ui/*' | sort
    find "$work/llvm" -name '*.astra' | sort
    find "$work/cg" -name '*.astra' | sort
)

echo "----"
echo "wasm_backend_parity: total=$total ok=$((total - skip - excl - fail)) skip=$skip excl=$excl fail=$fail"
if [ "$skip" -gt 0 ]; then
    echo "wasm_backend_parity: FAIL — $skip case(s) skipped: coverage shrank." >&2
    echo "  Fix the emitter, or (only for a case deliberately outside the subset)" >&2
    echo "  add it to zig/tests/wasm_backend/exclude.txt with a reason." >&2
    exit 1
fi
[ "$fail" -eq 0 ]
