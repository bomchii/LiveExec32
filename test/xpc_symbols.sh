#!/bin/sh
set -eu
export LC_ALL=C

SCRIPT_DIR=$(CDPATH= cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd "$SCRIPT_DIR/.." && pwd)
LIBXPC=${1:-"$REPO_ROOT/GuestMakefile/.theos/obj/armv7s/libxpc.dylib"}
SDK_ROOT=${LC32_GUEST_SDK:-${SDKROOT:-"$REPO_ROOT/tmp/iPhoneOS10.3.sdk"}}
ROOTFS=${LC32_ROOTFS:-"$REPO_ROOT/RootFS"}
STOCK_XPC=${2:-${LC32_STOCK_LIBXPC:-"$ROOTFS/usr/lib/system/libxpc.dylib"}}
if [ ! -f "$STOCK_XPC" ] && [ -z "${2:-}" ] && [ -z "${LC32_STOCK_LIBXPC:-}" ]; then
    STOCK_XPC="$SDK_ROOT/usr/lib/system/libxpc.tbd"
fi

if [ ! -f "$LIBXPC" ]; then
    echo "Built libxpc.dylib is missing: $LIBXPC" >&2
    exit 1
fi
if [ ! -f "$STOCK_XPC" ]; then
    echo "Stock iOS 10.3 libxpc is missing: $STOCK_XPC" >&2
    exit 1
fi

nm_syms() {
    flags=$1
    target=$2
    case "$target" in
        *.tbd) xcrun nm -arch armv7s "$flags" "$target" ;;
        *) xcrun nm "$flags" "$target" ;;
    esac
}

TEMP_ROOT=$(mktemp -d "${TMPDIR:-/private/tmp}/lc32-xpc-symbols.XXXXXX")
trap 'rm -rf "$TEMP_ROOT"' EXIT HUP INT TERM

nm_syms -gjU "$LIBXPC" | LC_ALL=C sort -u > "$TEMP_ROOT/actual"
nm_syms -gjU "$STOCK_XPC" | LC_ALL=C sort -u > "$TEMP_ROOT/stock"

# Check required ObjC runtime classes and core initializer/entry points.
cat > "$TEMP_ROOT/core_required" <<'EOF'
_OBJC_CLASS_$_OS_os_transaction
_OBJC_CLASS_$_OS_xpc_activity
_OBJC_CLASS_$_OS_xpc_array
_OBJC_CLASS_$_OS_xpc_bool
_OBJC_CLASS_$_OS_xpc_bundle
_OBJC_CLASS_$_OS_xpc_connection
_OBJC_CLASS_$_OS_xpc_data
_OBJC_CLASS_$_OS_xpc_date
_OBJC_CLASS_$_OS_xpc_dictionary
_OBJC_CLASS_$_OS_xpc_double
_OBJC_CLASS_$_OS_xpc_endpoint
_OBJC_CLASS_$_OS_xpc_error
_OBJC_CLASS_$_OS_xpc_fd
_OBJC_CLASS_$_OS_xpc_int64
_OBJC_CLASS_$_OS_xpc_mach_recv
_OBJC_CLASS_$_OS_xpc_mach_send
_OBJC_CLASS_$_OS_xpc_null
_OBJC_CLASS_$_OS_xpc_object
_OBJC_CLASS_$_OS_xpc_pipe
_OBJC_CLASS_$_OS_xpc_pointer
_OBJC_CLASS_$_OS_xpc_serializer
_OBJC_CLASS_$_OS_xpc_service
_OBJC_CLASS_$_OS_xpc_shmem
_OBJC_CLASS_$_OS_xpc_string
_OBJC_CLASS_$_OS_xpc_uint64
_OBJC_CLASS_$_OS_xpc_uuid
__libxpc_initializer
_bootstrap_check_in
_bootstrap_look_up
_os_system_version_get_current_version
_os_transaction_copy_description
_os_transaction_create
_xpc_array_create
_xpc_atfork_child
_xpc_atfork_parent
_xpc_atfork_prepare
_xpc_bool_create
_xpc_dictionary_create
__xpc_error_connection_interrupted
__xpc_error_connection_invalid
__xpc_error_termination_imminent
EOF
LC_ALL=C sort -u "$TEMP_ROOT/core_required" -o "$TEMP_ROOT/core_required"
comm -23 "$TEMP_ROOT/core_required" "$TEMP_ROOT/actual" > "$TEMP_ROOT/core_missing"
if [ -s "$TEMP_ROOT/core_missing" ]; then
    echo "libxpc.dylib is missing core class/runtime symbols:" >&2
    sed 's/^/  /' "$TEMP_ROOT/core_missing" >&2
    echo "Diagnostics: actual_count=$(awk 'END { print NR + 0 }' "$TEMP_ROOT/actual")" >&2
    grep -E '^(__libxpc_initializer|_xpc_array_create|_xpc_error_connection_invalid)$' "$TEMP_ROOT/actual" | sed 's/^/  in-actual: /' >&2 || true
    xcrun nm -gU "$LIBXPC" | grep -E '(__libxpc_initializer|_xpc_array_create|_xpc_error_connection_invalid)$' | sed 's/^/  nm-gU: /' >&2 || true
    exit 1
fi

# Verify 100% coverage of undefined symbols imported by libSystem.B.dylib and
# RootFS/usr/lib/system/*.dylib that stock libxpc.dylib exported.
if [ ! -f "$ROOTFS/usr/lib/libSystem.B.dylib" ]; then
    echo "RootFS libSystem.B.dylib is missing: $ROOTFS/usr/lib/libSystem.B.dylib" >&2
    exit 1
fi

: > "$TEMP_ROOT/imported_raw"
nm_syms -ju "$ROOTFS/usr/lib/libSystem.B.dylib" >> "$TEMP_ROOT/imported_raw" 2>/dev/null || true
for dylib in "$ROOTFS/usr/lib/system/"*.dylib; do
    [ -f "$dylib" ] || continue
    base=$(basename "$dylib")
    [ "$base" = "libxpc.dylib" ] && continue
    nm_syms -ju "$dylib" >> "$TEMP_ROOT/imported_raw" 2>/dev/null || true
done
LC_ALL=C sort -u "$TEMP_ROOT/imported_raw" > "$TEMP_ROOT/imported"

comm -12 "$TEMP_ROOT/imported" "$TEMP_ROOT/stock" > "$TEMP_ROOT/required"
comm -23 "$TEMP_ROOT/required" "$TEMP_ROOT/actual" > "$TEMP_ROOT/missing"

required_count=$(awk 'END { print NR + 0 }' "$TEMP_ROOT/required")
if [ -s "$TEMP_ROOT/missing" ]; then
    missing_count=$(awk 'END { print NR + 0 }' "$TEMP_ROOT/missing")
    echo "libxpc.dylib is missing $missing_count/$required_count stock symbols imported by libSystem:" >&2
    sed 's/^/  /' "$TEMP_ROOT/missing" >&2
    exit 1
fi

echo "libxpc symbol audit: PASS ($required_count/$required_count libSystem-imported stock symbols + core classes)"
