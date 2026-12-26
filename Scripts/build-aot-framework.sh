#!/bin/bash
# SPDX-License-Identifier: Apache-2.0
# Build LC32AotCode.framework offline on macOS from a decrypted ARM32 Mach-O binary.
set -euo pipefail
export LC_ALL=C

usage() {
    cat <<'EOF'
Usage: build-aot-framework.sh --input <arm32-macho> --out <LC32AotCode.framework> [options]
Options:
  --input <path>        Decrypted ARM32 or universal Mach-O executable (required)
  --out <path>          Output framework directory ending in .framework (required)
  --max-blocks <N>      Maximum basic blocks to lift (default: 65536)
  --shards <N>          Number of generated C++ shard files (default: 8)
  --fpscr-mode <hex>    Expected FPSCR mode mask (default: 0x0)
  --scan-prologues      Force second-pass ARM/Thumb prologue scanner on
  --no-scan-prologues   Disable prologue scanner
  --exact-fp            Route FP arithmetic through soft-FP runtime helper
  --dynarmic-src <dir>  Path to Dynarmic source tree (default: External/dynarmic)
  --jobs <N>            Parallel compile jobs (default: hw.ncpu)
  --verbose             Print verbose compiler progress
  --help, -h            Show this help message
EOF
}

fail() { echo "build-aot-framework: $*" >&2; exit 1; }

input=
out_fw=
max_blocks=65536
shards=8
fpscr_mode=0x0
scan_prologues=
exact_fp=0
dynarmic_src=
jobs=
verbose=0

while [ $# -gt 0 ]; do
    case "$1" in
        --input)
            [ $# -ge 2 ] && [ -n "$2" ] || { usage >&2; exit 2; }
            input=$2; shift 2 ;;
        --out)
            [ $# -ge 2 ] && [ -n "$2" ] || { usage >&2; exit 2; }
            out_fw=$2; shift 2 ;;
        --max-blocks)
            [ $# -ge 2 ] && [ -n "$2" ] || { usage >&2; exit 2; }
            max_blocks=$2; shift 2 ;;
        --shards)
            [ $# -ge 2 ] && [ -n "$2" ] || { usage >&2; exit 2; }
            shards=$2; shift 2 ;;
        --fpscr-mode)
            [ $# -ge 2 ] && [ -n "$2" ] || { usage >&2; exit 2; }
            fpscr_mode=$2; shift 2 ;;
        --scan-prologues)
            scan_prologues=on; shift ;;
        --no-scan-prologues)
            scan_prologues=off; shift ;;
        --exact-fp)
            exact_fp=1; shift ;;
        --dynarmic-src)
            [ $# -ge 2 ] && [ -n "$2" ] || { usage >&2; exit 2; }
            dynarmic_src=$2; shift 2 ;;
        --jobs)
            [ $# -ge 2 ] && [ -n "$2" ] || { usage >&2; exit 2; }
            jobs=$2; shift 2 ;;
        --verbose)
            verbose=1; shift ;;
        --help|-h)
            usage; exit 0 ;;
        *)
            usage >&2; exit 2 ;;
    esac
done

[ -n "$input" ] && [ -n "$out_fw" ] || { usage >&2; exit 2; }
[ -f "$input" ] || fail "input binary does not exist: $input"
case "$out_fw" in
    *.framework) ;;
    *) fail "--out must end in .framework: $out_fw" ;;
esac
case "$max_blocks" in
    ''|*[!0-9]*|0) fail "--max-blocks must be a positive integer" ;;
esac
case "$shards" in
    ''|*[!0-9]*|0) fail "--shards must be a positive integer" ;;
esac

[ "$(uname -s)" = "Darwin" ] || fail "macOS with Xcode Command Line Tools is required"
for tool in xcrun cmake rsync ldid patch xargs; do
    command -v "$tool" >/dev/null || fail "missing required tool: $tool"
done

repo=$(cd -- "$(dirname -- "$0")/.." && pwd -P)
if [ -z "$dynarmic_src" ]; then
    dynarmic_src="$repo/External/dynarmic"
fi
[ -f "$dynarmic_src/CMakeLists.txt" ] || fail "missing Dynarmic source tree: $dynarmic_src"

if [ -z "$jobs" ]; then
    jobs=$(sysctl -n hw.ncpu 2>/dev/null || echo 4)
fi
case "$jobs" in
    ''|*[!0-9]*|0) jobs=4 ;;
esac

out_parent=$(cd -- "$(dirname -- "$out_fw")" && pwd -P) || fail "output parent directory must exist"
out_fw="$out_parent/$(basename -- "$out_fw")"
fw_name=$(basename -- "$out_fw" .framework)
work=$(mktemp -d "${TMPDIR:-/tmp}/lc32-aot.XXXXXX")
cleanup() {
    result=$?
    trap - EXIT
    rm -rf -- "$work"
    exit "$result"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

# Copy Dynarmic into a temporary build tree and apply repo patches if not yet applied.
dyn_work="$work/dynarmic"
mkdir -p "$dyn_work"
rsync -a --exclude='.git' "$dynarmic_src/" "$dyn_work/"
if [ -d "$repo/patches/dynarmic" ]; then
    for patch_file in "$repo/patches/dynarmic/"*.patch; do
        [ -f "$patch_file" ] || continue
        if patch -d "$dyn_work" -p1 -s --dry-run -R < "$patch_file" >/dev/null 2>&1; then
            [ "$verbose" -eq 0 ] || echo "build-aot-framework: patch already applied: $(basename -- "$patch_file")"
        else
            echo "build-aot-framework: applying patch: $(basename -- "$patch_file")"
            patch -d "$dyn_work" -p1 -s --forward < "$patch_file"
        fi
    done
fi

# Build host lc32-aot compiler.
host_build="$work/host-build"
echo "build-aot-framework: building host lc32-aot tool..."
cmake -S "$repo/Tools/lc32-aot" -B "$host_build" \
    -DCMAKE_BUILD_TYPE=Release \
    -DLC32_DYNARMIC_SRC="$dyn_work" >/dev/null
cmake --build "$host_build" --target lc32-aot -j "$jobs"

# Lift ARM32 Mach-O into C++ shards.
gen_dir="$work/gen"
obj_dir="$work/obj"
mkdir -p "$gen_dir" "$obj_dir"
aot_args=(--input "$input" --out-dir "$gen_dir" --max-blocks "$max_blocks" --shards "$shards" --fpscr-mode "$fpscr_mode")
if [ "$scan_prologues" = "on" ]; then
    aot_args+=(--scan-prologues)
elif [ "$scan_prologues" = "off" ]; then
    aot_args+=(--no-scan-prologues)
fi
if [ "$exact_fp" -eq 1 ]; then
    aot_args+=(--exact-fp)
fi
if [ "$verbose" -eq 1 ]; then
    aot_args+=(--verbose)
fi
echo "build-aot-framework: lifting blocks (max=$max_blocks, shards=$shards)..."
"$host_build/lc32-aot" "${aot_args[@]}"

# Gather generated sources (bash 3.2-safe).
sources=()
for src in "$gen_dir"/aot_shard_*.cpp "$gen_dir/aot_table.cpp"; do
    [ -f "$src" ] || continue
    sources+=("$src")
done
[ ${#sources[@]} -gt 0 ] || fail "lc32-aot did not generate any source files"

clangpp=$(xcrun --sdk iphoneos --find clang++)
ios_sdk=$(xcrun --sdk iphoneos --show-sdk-path)
[ -n "$clangpp" ] && [ -n "$ios_sdk" ] || fail "unable to locate iPhoneOS SDK clang++"

echo "build-aot-framework: compiling ${#sources[@]} translation units for arm64 iOS (jobs=$jobs)..."
printf '%s\n' "${sources[@]}" | xargs -n 1 -P "$jobs" sh -c '
    clangpp=$1
    ios_sdk=$2
    inc_repo=$3
    inc_gen=$4
    obj_dir=$5
    src=$6
    base=$(basename -- "$src" .cpp)
    exec "$clangpp" -isysroot "$ios_sdk" -arch arm64 -miphoneos-version-min=15.0 \
        -O2 -std=c++17 -fPIC -fvisibility=hidden \
        -I"$inc_repo" -I"$inc_gen" \
        -c "$src" -o "$obj_dir/$base.o"
' _ "$clangpp" "$ios_sdk" "$repo/include" "$gen_dir" "$obj_dir"

objects=()
for obj in "$obj_dir"/*.o; do
    [ -f "$obj" ] || continue
    objects+=("$obj")
done
[ ${#objects[@]} -gt 0 ] || fail "no object files were compiled"

fw_stage="$work/$fw_name.framework"
mkdir -p "$fw_stage"
echo "build-aot-framework: linking $fw_name.framework..."
"$clangpp" -isysroot "$ios_sdk" -arch arm64 -miphoneos-version-min=15.0 \
    -O2 -std=c++17 -fvisibility=hidden \
    -dynamiclib -install_name "@rpath/$fw_name.framework/$fw_name" \
    -o "$fw_stage/$fw_name" \
    "${objects[@]}"

cat > "$fw_stage/Info.plist" <<EOF
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleDevelopmentRegion</key>
	<string>en</string>
	<key>CFBundleExecutable</key>
	<string>${fw_name}</string>
	<key>CFBundleIdentifier</key>
	<string>com.kdt.LiveExec32.aot</string>
	<key>CFBundleInfoDictionaryVersion</key>
	<string>6.0</string>
	<key>CFBundleName</key>
	<string>${fw_name}</string>
	<key>CFBundlePackageType</key>
	<string>FMWK</string>
	<key>CFBundleShortVersionString</key>
	<string>1.0</string>
	<key>CFBundleVersion</key>
	<string>1</string>
	<key>MinimumOSVersion</key>
	<string>15.0</string>
</dict>
</plist>
EOF

ldid -S "$fw_stage"

rm -rf -- "$out_fw"
mv -- "$fw_stage" "$out_fw"
echo "build-aot-framework: wrote $out_fw"
