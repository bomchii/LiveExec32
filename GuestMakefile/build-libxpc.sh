#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd "$SCRIPT_DIR/.." && pwd)

COMMIT=${LC32_LIBXPC_COMMIT:-a6e5bb26db30cbdfb48c034e7f170bd69475cfa0}
ARCHIVE=${LC32_LIBXPC_ARCHIVE:-"$REPO_ROOT/tmp/nextbsd-userland-$COMMIT.tar.gz"}
SOURCE_URL=${LC32_LIBXPC_URL:-"https://github.com/NextBSD/nextbsd-userland/archive/$COMMIT.tar.gz"}
EXPECTED_SHA256=${LC32_LIBXPC_SHA256:-}
SDK_ROOT=${LC32_GUEST_SDK:-"$REPO_ROOT/tmp/iPhoneOS10.3.sdk"}
SYS_LIB_DIR=${LC32_SYS_LIB_DIR:-"$SDK_ROOT/usr/lib/system"}
OUTPUT=${LC32_LIBXPC_OUTPUT:-"$SCRIPT_DIR/.theos/obj/armv7s/libxpc.dylib"}
WORK_ROOT=${LC32_LIBXPC_WORK_ROOT:-"$REPO_ROOT/tmp/libxpc-$COMMIT"}
SOURCE_ROOT="$WORK_ROOT/nextbsd-userland-$COMMIT"
BUILD_ROOT="$WORK_ROOT/build"
STAGED_SRC="$BUILD_ROOT/src"
LOCK_FILE="$WORK_ROOT.lock"
COMPAT_DIR="$REPO_ROOT/GuestLibraries/xpc/compat"
COMPAT_OBJC="$REPO_ROOT/GuestLibraries/xpc/xpc_ios10_compat.m"

archive_sha256() {
    if command -v shasum >/dev/null 2>&1; then
        shasum -a 256 "$1" | awk '{ print $1 }'
    elif command -v sha256sum >/dev/null 2>&1; then
        sha256sum "$1" | awk '{ print $1 }'
    else
        echo "Neither shasum nor sha256sum is available" >&2
        return 1
    fi
}

verify_archive() {
    [ -f "$1" ] || return 1
    if [ -z "$EXPECTED_SHA256" ]; then
        gzip -t "$1" >/dev/null 2>&1
        return $?
    fi
    actual_sha256=$(archive_sha256 "$1") || return 1
    [ "$actual_sha256" = "$EXPECTED_SHA256" ]
}

validate_archive_layout() {
    expected_prefix="nextbsd-userland-$COMMIT"
    tar -tzf "$1" | awk -v prefix="$expected_prefix" '
        BEGIN { entries = 0 }
        {
            name = $0
            sub(/^\.\//, "", name)
            if (name != prefix "/" && index(name, prefix "/") != 1)
                exit 1
            count = split(name, component, "/")
            for (i = 1; i <= count; ++i)
                if (component[i] == "..")
                    exit 1
            ++entries
        }
        END { if (entries == 0) exit 1 }
    '
}

validate_source() {
    candidate=$1
    [ -f "$candidate/LICENSE" ] &&
        [ -f "$candidate/src/libxpc/xpc_internal.h" ] &&
        [ -f "$candidate/src/libxpc/xpc_type.c" ] &&
        [ -f "$candidate/src/libxpc/xpc_globals.c" ] &&
        [ -f "$candidate/src/libxpc/xpc_misc.c" ] &&
        [ -f "$candidate/src/libxpc/xpc_connection.c" ] &&
        [ -f "$candidate/src/libxpc/xpc_array.c" ] &&
        [ -f "$candidate/src/libxpc/xpc_dictionary.c" ] &&
        [ -f "$candidate/src/libxpc/subr_nvlist.c" ] &&
        [ -f "$candidate/src/libxpc/subr_nvpair.c" ] &&
        [ -f "$candidate/src/libxpc/msgio.c" ] &&
        [ -f "$candidate/src/libxpc/stubs.c" ]
}

mkdir -p "$(dirname "$ARCHIVE")" "$(dirname "$OUTPUT")"

if [ "${LC32_LIBXPC_LOCKED:-0}" != 1 ] && command -v lockf >/dev/null 2>&1; then
    LC32_LIBXPC_LOCKED=1 exec lockf -k "$LOCK_FILE" "$0"
fi

if [ ! -f "$SDK_ROOT/usr/lib/libSystem.tbd" ]; then
    echo "iOS 10.3 guest SDK is unavailable: $SDK_ROOT" >&2
    exit 1
fi

resolve_sys_lib() {
    name=$1
    if [ -f "$SYS_LIB_DIR/$name.dylib" ]; then
        printf '%s\n' "$SYS_LIB_DIR/$name.dylib"
    elif [ -f "$SYS_LIB_DIR/$name.tbd" ]; then
        printf '%s\n' "$SYS_LIB_DIR/$name.tbd"
    else
        echo "Missing system library $name (.dylib or .tbd) in $SYS_LIB_DIR" >&2
        return 1
    fi
}

nm_exported_syms() {
    case "$1" in
        *.tbd) xcrun nm -arch armv7s -gjU "$1" 2>/dev/null || true ;;
        *) xcrun nm -gjU "$1" 2>/dev/null || true ;;
    esac
}

KERNEL_LIB=$(resolve_sys_lib libsystem_kernel)
C_LIB=$(resolve_sys_lib libsystem_c)
MALLOC_LIB=$(resolve_sys_lib libsystem_malloc)
PTHREAD_LIB=$(resolve_sys_lib libsystem_pthread)
PLATFORM_LIB=$(resolve_sys_lib libsystem_platform)
BLOCKS_LIB=$(resolve_sys_lib libsystem_blocks)
DISPATCH_LIB=$(resolve_sys_lib libdispatch)
DYLD_LIB=$(resolve_sys_lib libdyld)
COMPILER_RT_LIB=$(resolve_sys_lib libcompiler_rt)

download_tmp=
stage=
output_tmp=
cleanup() {
    status=$?
    trap - EXIT HUP INT TERM
    [ -z "$download_tmp" ] || rm -f "$download_tmp"
    [ -z "$stage" ] || rm -rf "$stage"
    [ -z "$output_tmp" ] || rm -f "$output_tmp"
    exit "$status"
}
trap cleanup EXIT HUP INT TERM

if ! verify_archive "$ARCHIVE"; then
    download_tmp=$(mktemp "$(dirname "$ARCHIVE")/.nextbsd-libxpc.tar.gz.XXXXXX")
    echo "Downloading NextBSD libxpc source from $SOURCE_URL" >&2
    curl --fail --location --retry 3 --retry-delay 1 \
        --output "$download_tmp" "$SOURCE_URL"
    if ! verify_archive "$download_tmp"; then
        actual_sha256=$(archive_sha256 "$download_tmp" 2>/dev/null || echo unavailable)
        echo "NextBSD libxpc archive verification failed" >&2
        [ -z "$EXPECTED_SHA256" ] || echo "  expected: $EXPECTED_SHA256" >&2
        echo "  actual:   $actual_sha256" >&2
        exit 1
    fi
    mv -f "$download_tmp" "$ARCHIVE"
    download_tmp=
fi

if ! validate_archive_layout "$ARCHIVE"; then
    echo "Unexpected paths in NextBSD archive: $ARCHIVE" >&2
    exit 1
fi

if ! validate_source "$SOURCE_ROOT"; then
    if [ -e "$WORK_ROOT" ]; then
        echo "Existing libxpc work path is incomplete; refusing to replace it: $WORK_ROOT" >&2
        exit 1
    fi
    stage=$(mktemp -d "$(dirname "$WORK_ROOT")/.libxpc.stage.XXXXXX")
    tar -xzf "$ARCHIVE" -C "$stage" \
        "nextbsd-userland-$COMMIT/LICENSE" \
        "nextbsd-userland-$COMMIT/src/libxpc"
    if ! validate_source "$stage/nextbsd-userland-$COMMIT"; then
        echo "Extracted NextBSD libxpc source is incomplete" >&2
        exit 1
    fi
    mv "$stage" "$WORK_ROOT"
    stage=
fi

# Detect whether the target libsystem_kernel already exports
# fileport_* and bootstrap_port so we neither collide nor leave undefined refs.
KERNEL_EXPORTS=$(nm_exported_syms "$KERNEL_LIB")
STRIP_FILEPORT=0
if printf '%s\n' "$KERNEL_EXPORTS" | grep -qx '_fileport_makeport'; then
    STRIP_FILEPORT=1
fi
DEFINE_BOOTSTRAP_PORT=1
if printf '%s\n' "$KERNEL_EXPORTS" | grep -qx '_bootstrap_port'; then
    DEFINE_BOOTSTRAP_PORT=0
fi

rm -rf "$STAGED_SRC"
mkdir -p "$BUILD_ROOT"
cp -R "$SOURCE_ROOT/src/libxpc" "$STAGED_SRC"
# NextBSD bundles FreeBSD shims that lack iOS 10.3 macros / collide with SDK headers.
rm -f "$STAGED_SRC/Availability.h"
rm -rf "$STAGED_SRC/uuid"

python3 - "$STAGED_SRC" "$STRIP_FILEPORT" <<'PYEOF'
import os
import re
import sys

src = sys.argv[1]
strip_fileport = sys.argv[2] == "1"

def read_text(rel):
    with open(os.path.join(src, rel), "r", encoding="utf-8") as f:
        return f.read()

def write_text(rel, content):
    with open(os.path.join(src, rel), "w", encoding="utf-8", newline="\n") as f:
        f.write(content)

def must_replace(text, old, new, label):
    if old not in text:
        raise RuntimeError(f"libxpc patch anchor not found: {label}")
    return text.replace(old, new, 1)

# 1. xpc/xpc.h and xpc/connection.h: drop const on global xpc_object structs
#    so they reside in writable __DATA,__data and _LC32XpcPatchGlobals() can
#    populate ->isa without faulting on __TEXT,__const.
xpc_h = read_text("xpc/xpc.h")
for decl in (
    "const struct _xpc_bool_s _xpc_bool_true;",
    "const struct _xpc_bool_s _xpc_bool_false;",
):
    xpc_h = must_replace(xpc_h, decl, decl.replace("const ", "", 1), f"xpc.h:{decl}")
write_text("xpc/xpc.h", xpc_h)

conn_h = read_text("xpc/connection.h")
for decl in (
    "const struct _xpc_dictionary_s _xpc_error_connection_interrupted;",
    "const struct _xpc_dictionary_s _xpc_error_connection_invalid;",
    "const struct _xpc_dictionary_s _xpc_error_termination_imminent;",
):
    conn_h = must_replace(conn_h, decl, decl.replace("const ", "", 1), f"connection.h:{decl}")
write_text("xpc/connection.h", conn_h)

# 2. xpc_internal.h: guard bsm/audit.h, define TAILQ_FOREACH_SAFE & FreeBSD
#    helpers, declare _LC32XpcClassForType, and insert void *isa at offset 0.
int_h = read_text("xpc_internal.h")
int_h = must_replace(
    int_h,
    "#include <bsm/audit.h>",
    """#if __has_include(<bsm/audit.h>)
#include <bsm/audit.h>
#else
typedef uint32_t au_asid_t;
#endif""",
    "xpc_internal.h:bsm/audit.h",
)
int_h = must_replace(
    int_h,
    "#include <sys/queue.h>",
    """#include <sys/queue.h>
#ifndef TAILQ_FOREACH_SAFE
#define TAILQ_FOREACH_SAFE(var, head, field, tvar) \\
	for ((var) = TAILQ_FIRST((head)); \\
	     (var) && ((tvar) = TAILQ_NEXT((var), field), 1); \\
	     (var) = (tvar))
#endif
#ifndef __DECONST
#define __DECONST(type, var) ((type)(uintptr_t)(const void *)(var))
#endif
#ifndef nitems
#define nitems(x) (sizeof((x)) / sizeof((x)[0]))
#endif
#ifndef _ALIGN
#define _ALIGN(p) (((uintptr_t)(p) + 7U) & ~7U)
#endif
extern void *_LC32XpcClassForType(uint8_t type);""",
    "xpc_internal.h:queue+compat",
)
int_h = must_replace(
    int_h,
    "#include <sys/types.h>",
    "#include <sys/types.h>\n#include <stdio.h>\n#include <stdlib.h>\n#include <string.h>",
    "xpc_internal.h:stdio+stdlib+string",
)
int_h = must_replace(
    int_h,
    "struct xpc_object {\n",
    "struct xpc_object {\n\tvoid *\t\t\tisa;\n",
    "xpc_internal.h:struct xpc_object isa",
)
write_text("xpc_internal.h", int_h)

# 3. xpc_type.c: real immutable _XPC_GLOBAL bool singletons, isa init on
#    creation, singleton xpc_bool_create(), and valid returns for empty stubs.
type_c = read_text("xpc_type.c")
type_c = must_replace(
    type_c,
    "#include <sys/types.h>",
    "#include <sys/types.h>\n#include <time.h>",
    "xpc_type.c:time.h",
)
type_c = must_replace(
    type_c,
    """struct _xpc_bool_s {
};

typedef const struct _xpc_bool_s xb;

xb _xpc_bool_true;
xb _xpc_bool_false;""",
    """struct _xpc_bool_s {
	struct xpc_object xo;
};

struct _xpc_bool_s _xpc_bool_true = {
	.xo = {
		.isa = NULL,
		.xo_xpc_type = _XPC_TYPE_BOOL,
		.xo_flags = _XPC_GLOBAL,
		.xo_refcnt = 1,
		.xo_size = 1,
		.xo_u = { .b = true },
	},
};

struct _xpc_bool_s _xpc_bool_false = {
	.xo = {
		.isa = NULL,
		.xo_xpc_type = _XPC_TYPE_BOOL,
		.xo_flags = _XPC_GLOBAL,
		.xo_refcnt = 1,
		.xo_size = 1,
		.xo_u = { .b = false },
	},
};""",
    "xpc_type.c:bool singletons",
)
type_c = must_replace(
    type_c,
    "\txo->xo_size = size;\n",
    "\txo->isa = _LC32XpcClassForType((uint8_t)type);\n\txo->xo_size = size;\n",
    "xpc_type.c:xo->isa init",
)
type_c = must_replace(
    type_c,
    """xpc_object_t
xpc_bool_create(bool value)
{
	xpc_u val;

	val.b = value;
	return _xpc_prim_create(_XPC_TYPE_BOOL, val, 1);
}""",
    """xpc_object_t
xpc_bool_create(bool value)
{
	return (value ? XPC_BOOL_TRUE : XPC_BOOL_FALSE);
}""",
    "xpc_type.c:xpc_bool_create",
)
type_c = must_replace(
    type_c,
    """xpc_object_t
xpc_date_create_from_current(void)
{

}""",
    """xpc_object_t
xpc_date_create_from_current(void)
{
	return xpc_date_create((int64_t)time(NULL) * 1000000000LL);
}""",
    "xpc_type.c:xpc_date_create_from_current",
)
type_c = must_replace(
    type_c,
    """xpc_object_t
xpc_data_create_with_dispatch_data(dispatch_data_t ddata)
{

}""",
    """xpc_object_t
xpc_data_create_with_dispatch_data(dispatch_data_t ddata)
{
	const void *buf = NULL;
	size_t size = 0;
	dispatch_data_t map;
	xpc_object_t res;

	if (ddata == NULL)
		return NULL;
	map = dispatch_data_create_map(ddata, &buf, &size);
	if (map == NULL)
		return NULL;
	res = _xpc_data_create_copy(buf, size);
	dispatch_release(map);
	return res;
}""",
    "xpc_type.c:xpc_data_create_with_dispatch_data",
)
write_text("xpc_type.c", type_c)

# 4. xpc_globals.c: writable _XPC_GLOBAL objects + _LC32XpcPatchGlobals().
glob_c = read_text("xpc_globals.c")
glob_c = must_replace(
    glob_c,
    "const struct _xpc_dictionary_s name = {\t\t\t\t\t\\",
    "struct _xpc_dictionary_s name = {\t\t\t\t\t\\",
    "xpc_globals.c:mutable global error",
)
glob_c = must_replace(
    glob_c,
    "static const struct xpc_object _xpc_activity_check_in =",
    "static struct xpc_object _xpc_activity_check_in =",
    "xpc_globals.c:mutable check_in",
)
glob_c += """
__attribute__((visibility("default")))
void _LC32XpcPatchGlobals(void)
{
	void *bool_cls = _LC32XpcClassForType(_XPC_TYPE_BOOL);
	void *err_cls = _LC32XpcClassForType(_XPC_TYPE_ERROR);
	void *str_cls = _LC32XpcClassForType(_XPC_TYPE_STRING);

	((struct xpc_object *)&_xpc_bool_true)->isa = bool_cls;
	((struct xpc_object *)&_xpc_bool_false)->isa = bool_cls;
	_xpc_error_connection_interrupted.xo.isa = err_cls;
	_xpc_error_connection_interrupted.value.isa = str_cls;
	_xpc_error_connection_invalid.xo.isa = err_cls;
	_xpc_error_connection_invalid.value.isa = str_cls;
	_xpc_error_termination_imminent.xo.isa = err_cls;
	_xpc_error_termination_imminent.value.isa = str_cls;
	_xpc_activity_check_in.isa = str_cls;
}
"""
write_text("xpc_globals.c", glob_c)

# 5. xpc_misc.c: fix fetch-add refcount check (> 0 leaked every object!) and
#    route syslog() to stderr to avoid a libsystem_asl cycle.
misc_c = read_text("xpc_misc.c")
misc_c = must_replace(
    misc_c,
    "#include <syslog.h>",
    """#include <stdarg.h>
#include <stdio.h>
#ifndef LOG_ERR
#define LOG_ERR 3
#endif
#ifndef LOG_WARNING
#define LOG_WARNING 4
#endif
#ifndef LOG_INFO
#define LOG_INFO 6
#endif
#ifndef LOG_DEBUG
#define LOG_DEBUG 7
#endif
static void _lc32_xpc_syslog(int pri, const char *fmt, ...) {
    (void)pri;
    va_list ap;
    va_start(ap, fmt);
    vfprintf(stderr, fmt, ap);
    fputc('\\n', stderr);
    va_end(ap);
}
#define syslog _lc32_xpc_syslog""",
    "xpc_misc.c:syslog->stderr",
)
misc_c = must_replace(
    misc_c,
    "if (atomic_fetchadd_int(&xo->xo_refcnt, -1) > 0)",
    "if (atomic_fetchadd_int(&xo->xo_refcnt, -1) > 1)",
    "xpc_misc.c:xpc_release refcnt",
)
write_text("xpc_misc.c", misc_c)

# 6. xpc_array.c: increment xo->xo_size in xpc_array_append_value.
arr_c = read_text("xpc_array.c")
arr_c = must_replace(
    arr_c,
    "\tTAILQ_INSERT_TAIL(arr, (struct xpc_object *)value, xo_link);\n\txpc_retain(value);",
    "\tTAILQ_INSERT_TAIL(arr, (struct xpc_object *)value, xo_link);\n\txo->xo_size++;\n\txpc_retain(value);",
    "xpc_array.c:xo_size++",
)
write_text("xpc_array.c", arr_c)

# 7. xpc_dictionary.c: return MACH_PORT_NULL from disabled body.
dict_c = read_text("xpc_dictionary.c")
dict_c = must_replace(
    dict_c,
    "#endif\n}\n\nvoid\nxpc_dictionary_set_value",
    "#endif\n\treturn MACH_PORT_NULL;\n}\n\nvoid\nxpc_dictionary_set_value",
    "xpc_dictionary.c:copy_mach_send return",
)
write_text("xpc_dictionary.c", dict_c)

# 8. xpc_connection.c: guard <servers/bootstrap.h>, strip /tmp/xpc_seh.log
#    debug spam, and return NULL from empty xpc_endpoint_create.
conn_c = read_text("xpc_connection.c")
conn_c = must_replace(
    conn_c,
    "#include <servers/bootstrap.h>",
    """#if __has_include(<servers/bootstrap.h>)
#include <servers/bootstrap.h>
#else
extern mach_port_t bootstrap_port;
extern kern_return_t bootstrap_check_in(mach_port_t bp, const char *service_name, mach_port_t *sp);
extern kern_return_t bootstrap_look_up(mach_port_t bp, const char *service_name, mach_port_t *sp);
#endif""",
    "xpc_connection.c:servers/bootstrap.h",
)
conn_c = re.sub(
    r'\n[ \t]*\{\s*FILE\s+\*_d\s*=\s*fopen\("/tmp/xpc_seh\.log".*?fclose\(_d\);\s*\}\s*\}',
    "",
    conn_c,
    flags=re.S,
)
conn_c = must_replace(
    conn_c,
    """xpc_endpoint_t
xpc_endpoint_create(xpc_connection_t connection)
{

}""",
    """xpc_endpoint_t
xpc_endpoint_create(xpc_connection_t connection)
{
	(void)connection;
	return NULL;
}""",
    "xpc_connection.c:xpc_endpoint_create",
)
write_text("xpc_connection.c", conn_c)

# 9. msgio.c: ensure MCLBYTES exists and FD_CLOEXEC fallback is active.
msgio_c = read_text("msgio.c")
msgio_c = must_replace(
    msgio_c,
    "#ifdef __linux__",
    """#ifndef MCLBYTES
#define MCLBYTES 2048
#endif
#ifndef SOCK_CLOEXEC
#define SOCK_CLOEXEC 0
#endif

#ifdef __linux__""",
    "msgio.c:MCLBYTES+SOCK_CLOEXEC",
)
write_text("msgio.c", msgio_c)

# 10. stubs.c: drop duplicate fileport_* stubs if libsystem_kernel.tbd has them.
if strip_fileport:
    stubs_c = read_text("stubs.c")
    stubs_c, n1 = re.subn(
        r"\nint\nfileport_makeport\([^)]*\)\n\{.*?\n\}\n",
        "\n",
        stubs_c,
        count=1,
        flags=re.S,
    )
    stubs_c, n2 = re.subn(
        r"\nint\nfileport_makefd\([^)]*\)\n\{.*?\n\}\n",
        "\n",
        stubs_c,
        count=1,
        flags=re.S,
    )
    if n1 != 1 or n2 != 1:
        raise RuntimeError(f"libxpc patch failed removing fileport stubs: n1={n1} n2={n2}")
    write_text("stubs.c", stubs_c)

# 11. subr_nvlist.c / subr_nvpair.c: ensure FreeBSD compatibility macros exist.
for rel in ("subr_nvlist.c", "subr_nvpair.c"):
    txt = read_text(rel)
    hdr = """#ifndef __FBSDID
#define __FBSDID(x)
#endif
#ifndef __DECONST
#define __DECONST(type, var) ((type)(uintptr_t)(const void *)(var))
#endif
#ifndef nitems
#define nitems(x) (sizeof((x)) / sizeof((x)[0]))
#endif
#ifndef __packed
#define __packed __attribute__((__packed__))
#endif
"""
    write_text(rel, hdr + txt)
PYEOF

CC=$(xcrun --find clang)

COMMON_CFLAGS="
    -arch armv7s
    -isysroot $SDK_ROOT
    -miphoneos-version-min=10.3
    -Os
    -fPIC
    -Wno-deprecated-declarations
    -DOS_OBJECT_USE_OBJC=0
    -D_VA_LIST_DECLARED=1
    -fblocks
    -I$COMPAT_DIR
    -I$STAGED_SRC
"

compile_c() {
    src_file=$1
    obj_file=$2
    shift 2
    # shellcheck disable=SC2086
    "$CC" $COMMON_CFLAGS -D'__FBSDID(x)=' "$@" -c "$src_file" -o "$obj_file"
}

# Private nvlist fork and msgio must stay hidden to avoid colliding with system libs.
compile_c "$STAGED_SRC/subr_nvlist.c" "$BUILD_ROOT/subr_nvlist.o" -fvisibility=hidden
compile_c "$STAGED_SRC/subr_nvpair.c" "$BUILD_ROOT/subr_nvpair.o" -fvisibility=hidden
compile_c "$STAGED_SRC/msgio.c"       "$BUILD_ROOT/msgio.o"       -fvisibility=hidden

compile_c "$STAGED_SRC/xpc_array.c"      "$BUILD_ROOT/xpc_array.o"
compile_c "$STAGED_SRC/xpc_connection.c" "$BUILD_ROOT/xpc_connection.o"
compile_c "$STAGED_SRC/xpc_dictionary.c" "$BUILD_ROOT/xpc_dictionary.o"
compile_c "$STAGED_SRC/xpc_globals.c"    "$BUILD_ROOT/xpc_globals.o"
compile_c "$STAGED_SRC/xpc_misc.c"       "$BUILD_ROOT/xpc_misc.o"
compile_c "$STAGED_SRC/xpc_type.c"       "$BUILD_ROOT/xpc_type.o"
compile_c "$STAGED_SRC/stubs.c"          "$BUILD_ROOT/stubs.o"

COMPAT_EXTRA_CFLAGS="-fno-objc-arc"
if [ "$DEFINE_BOOTSTRAP_PORT" = 1 ]; then
    COMPAT_EXTRA_CFLAGS="$COMPAT_EXTRA_CFLAGS -DLC32_DEFINE_BOOTSTRAP_PORT=1"
fi
# shellcheck disable=SC2086
"$CC" $COMMON_CFLAGS $COMPAT_EXTRA_CFLAGS -c "$COMPAT_OBJC" -o "$BUILD_ROOT/xpc_ios10_compat.o"

output_tmp=$(mktemp "$(dirname "$OUTPUT")/.libxpc.dylib.XXXXXX")
"$CC" -arch armv7s -isysroot "$SDK_ROOT" -miphoneos-version-min=10.3 \
    --ld-path="$REPO_ROOT/Scripts/guest-ld" \
    -dynamiclib -nodefaultlibs \
    -Wl,-install_name,/usr/lib/system/libxpc.dylib \
    -Wl,-compatibility_version,1 \
    -Wl,-current_version,972.70.1 \
    -Wl,-umbrella,System \
    -Wl,-upward-lobjc \
    "$BUILD_ROOT/subr_nvlist.o" \
    "$BUILD_ROOT/subr_nvpair.o" \
    "$BUILD_ROOT/msgio.o" \
    "$BUILD_ROOT/xpc_array.o" \
    "$BUILD_ROOT/xpc_connection.o" \
    "$BUILD_ROOT/xpc_dictionary.o" \
    "$BUILD_ROOT/xpc_globals.o" \
    "$BUILD_ROOT/xpc_misc.o" \
    "$BUILD_ROOT/xpc_type.o" \
    "$BUILD_ROOT/stubs.o" \
    "$BUILD_ROOT/xpc_ios10_compat.o" \
    "$KERNEL_LIB" \
    "$C_LIB" \
    "$MALLOC_LIB" \
    "$PTHREAD_LIB" \
    "$PLATFORM_LIB" \
    "$BLOCKS_LIB" \
    "$DISPATCH_LIB" \
    "$DYLD_LIB" \
    "$COMPILER_RT_LIB" \
    -o "$output_tmp"
linked_deps=$(otool -L "$output_tmp" | awk 'NR > 2 { print $1 }')
if printf '%s\n' "$linked_deps" | grep -Eq '(/libSystem\.B\.dylib|/libxpc\.dylib)$'; then
    echo "libxpc.dylib unexpectedly links against libSystem.B.dylib or libxpc.dylib:" >&2
    printf '%s\n' "$linked_deps" >&2
    exit 1
fi
chmod 0755 "$output_tmp"
mv -f "$output_tmp" "$OUTPUT"
output_tmp=

install -m 0644 "$SOURCE_ROOT/LICENSE" "$(dirname "$OUTPUT")/libxpc.LICENSE"

echo "Built NextBSD libxpc ($COMMIT) for the armv7s guest: $OUTPUT" >&2
