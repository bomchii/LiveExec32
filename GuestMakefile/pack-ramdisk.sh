#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd "$SCRIPT_DIR/.." && pwd)

RAMDISK_ROOT=${RAMDISK_ROOT:-"$REPO_ROOT/Resources/RootFS"}
IOS_SYSTEM_ROOT=${IOS_SYSTEM_ROOT:-}
FRAMEWORK_INFO_ROOT=${FRAMEWORK_INFO_ROOT:-"$SCRIPT_DIR/FrameworkInfoPlists"}
BUILD_ROOT=${BUILD_ROOT:-"$SCRIPT_DIR/.theos/obj/armv7s"}

# The guest root is the iOS 10.3.3 restore ramdisk.  If it has not been set
# up yet, download and extract it from the IPSW, then copy it into place
# with rsync -aH.  (7z would break the HFS symlinks and dylib hardlink
# pairs that the guest dyld relies on.)  This only runs once, before the
# first pack.
RAMDISK_IPSW_URL=${RAMDISK_IPSW_URL:-"http://appldnld.apple.com/ios10.3.3/091-23384-20170719-CA966D80-6977-11E7-9F96-3E9100BA0AE3/iPhone_4.0_32bit_10.3.3_14G60_Restore.ipsw"}
RAMDISK_IPSW_COMPONENT=${RAMDISK_IPSW_COMPONENT:-"058-75249-062.dmg"}
RAMDISK_IPSW_COMPONENT_SHA256=${RAMDISK_IPSW_COMPONENT_SHA256:-"d50dff8eae1a17cc91369929fdea4dc0cdf815c6b8e11f5809cc16629f3f1a44"}
RAMDISK_IMAGE_SHA256=${RAMDISK_IMAGE_SHA256:-"3564d16366b053503107288be6cb335b2283cf14838ab64a88017c17a2a6a1bc"}
RAMDISK_SETUP_DIR=${RAMDISK_SETUP_DIR:-"$REPO_ROOT/tmp/ipsw"}

RAMDISK_ROOT=$(python3 -c \
    'import os, sys; print(os.path.realpath(sys.argv[1]))' "$RAMDISK_ROOT")
case "$RAMDISK_ROOT" in
    /|/Applications|/Library|/System|/Users|/bin|/private|/private/tmp|/sbin|/tmp|/usr|/var)
        echo "Refusing unsafe RAMDISK_ROOT: $RAMDISK_ROOT" >&2
        exit 1
        ;;
esac
case "$REPO_ROOT/" in
    "$RAMDISK_ROOT"/*)
        echo "RAMDISK_ROOT must not contain the repository: $RAMDISK_ROOT" >&2
        exit 1
        ;;
esac

file_sha256() {
    shasum -a 256 "$1" | awk '{ print $1 }'
}

verify_sha256() {
    [ -f "$1" ] && [ "$(file_sha256 "$1")" = "$2" ]
}

setup_ramdisk() {
    echo "Setting up guest ramdisk at $RAMDISK_ROOT" >&2
    mkdir -p "$RAMDISK_SETUP_DIR" "$(dirname "$RAMDISK_ROOT")"
    encrypted_image="$RAMDISK_SETUP_DIR/$RAMDISK_IPSW_COMPONENT"
    decrypted_image="$RAMDISK_SETUP_DIR/ramdisk.dmg"

    if ! verify_sha256 "$decrypted_image" "$RAMDISK_IMAGE_SHA256"; then
        rm -f "$decrypted_image"
        if ! verify_sha256 "$encrypted_image" "$RAMDISK_IPSW_COMPONENT_SHA256"; then
            rm -f "$encrypted_image"
            echo "Downloading $RAMDISK_IPSW_COMPONENT from the iOS 10.3.3 IPSW" >&2
            download_attempt=1
            while :; do
                download_dir=$(mktemp -d "$RAMDISK_SETUP_DIR/.download.XXXXXX")
                if (cd "$download_dir" && pzb -g "$RAMDISK_IPSW_COMPONENT" "$RAMDISK_IPSW_URL") \
                        && verify_sha256 "$download_dir/$RAMDISK_IPSW_COMPONENT" \
                            "$RAMDISK_IPSW_COMPONENT_SHA256"; then
                    mv "$download_dir/$RAMDISK_IPSW_COMPONENT" "$encrypted_image"
                    rm -rf "$download_dir"
                    break
                fi
                rm -rf "$download_dir"
                download_attempt=$((download_attempt + 1))
                if [ "$download_attempt" -gt 3 ]; then
                    echo "Failed to download $RAMDISK_IPSW_COMPONENT" >&2
                    exit 1
                fi
                echo "Download failed; retrying ($download_attempt/3)" >&2
                sleep 2
            done
        fi

        echo "Extracting ramdisk image from Img3" >&2
        python3 "$SCRIPT_DIR/extract-img3.py" \
            "$encrypted_image" "$decrypted_image"
        if ! verify_sha256 "$decrypted_image" "$RAMDISK_IMAGE_SHA256"; then
            echo "Extracted ramdisk image checksum mismatch" >&2
            exit 1
        fi
    fi

    mount_point=$(mktemp -d "$RAMDISK_ROOT.attach.XXXXXX")
    cleanup() {
        hdiutil detach "$mount_point" >/dev/null 2>&1 || true
        rm -rf "$mount_point"
    }
    trap cleanup EXIT HUP INT TERM

    echo "Mounting decrypted ramdisk" >&2
    hdiutil attach -nobrowse -readonly "$decrypted_image" -mountpoint "$mount_point" >/dev/null

    mkdir -p "$RAMDISK_ROOT"
    # -a preserves symlinks and permissions; -H preserves the dylib hardlink
    # pairs.  The HFS image's root-owned .Trashes directory is unreadable to
    # a normal user, so exclude it (and the HFS+ private data dir) outright.
    rsync -aH \
        --exclude='.Trashes' \
        --exclude='.HFS+ Private Directory Data' \
        --exclude='System/Library/AppleUSBDevice' \
        --exclude='System/Library/CoreServices/DumpPanic' \
        --exclude='System/Library/CoreServices/ReportCrash' \
        --exclude='System/Library/Extensions/*' \
        --exclude='System/Library/Filesystems/*' \
        --exclude='System/Library/Frameworks/*' \
        --exclude='System/Library/LaunchDaemons/*' \
        --exclude='System/Library/Lockdown' \
        --exclude='System/Library/PrivateFrameworks/*' \
        --exclude='usr/lib/updaters' \
        --exclude='usr/lib/IOABPLib.dylib' \
        --exclude='usr/lib/libamsupport.dylib' \
        --exclude='usr/lib/libauthinstall.dylib' \
        --exclude='usr/lib/libARI.dylib' \
        --exclude='usr/lib/libATCommandStudioDynamic.dylib' \
        --exclude='usr/lib/libBasebandUSB.dylib' \
        --exclude='usr/lib/libBBUpdaterDynamic.dylib' \
        --exclude='usr/lib/libCRFSuite.dylib' \
        --exclude='usr/lib/libFDR.dylib' \
        --exclude='usr/lib/libH5Dynamic.dylib' \
        --exclude='usr/lib/libIOAccessoryManager.dylib' \
        --exclude='usr/lib/libKTLDynamic.dylib' \
        --exclude='usr/lib/libmav_ipc_router_dynamic.dylib' \
        --exclude='usr/lib/libPCITransport.dylib' \
        --exclude='usr/lib/libQMIParserDynamic.dylib' \
        --exclude='usr/lib/libReverseProxyDevice.dylib' \
        --exclude='usr/lib/libTelephony*.dylib' \
        --exclude='usr/lib/libTiSerialFlasher.dylib' \
        --exclude='usr/local' \
        --exclude='usr/share/progressui' \
        --exclude='usr/standalone' \
        --exclude='usr/bin/*' \
        --exclude='usr/sbin/*' \
        --exclude='usr/libexec/*' \
        --exclude='bin/*' \
        --exclude='sbin/*' \
        --exclude='mnt*' \
        "$mount_point/" "$RAMDISK_ROOT/"
    hdiutil detach "$mount_point" >/dev/null
    rm -rf "$mount_point"
    trap - EXIT HUP INT TERM

    if [ ! -d "$RAMDISK_ROOT/System/Library" ]; then
        echo "Ramdisk setup failed: missing System/Library in $RAMDISK_ROOT" >&2
        exit 1
    fi
}

make_ramdisk_writable() {
    # The restore image intentionally contains 0444/0555 entries.  rsync -aH
    # preserves those modes, and the openrsync shipped by macOS does not apply
    # relative --chmod expressions reliably.  Add only owner-write permission
    # after copying: this keeps executable and special bits intact, does not
    # follow symlinks, and also repairs RootFS trees created by older runs.
    find "$RAMDISK_ROOT" -xdev \( -type f -o -type d \) \
        ! -perm -u+w -exec chmod u+w {} +

    read_only_path=$(find "$RAMDISK_ROOT" -xdev \( -type f -o -type d \) \
        ! -perm -u+w -print -quit)
    if [ -n "$read_only_path" ]; then
        echo "Ramdisk path remains read-only: $read_only_path" >&2
        exit 1
    fi
}

if [ ! -d "$RAMDISK_ROOT/System/Library" ]; then
    setup_ramdisk
fi
make_ramdisk_writable
if [ -n "$IOS_SYSTEM_ROOT" ] && [ ! -d "$IOS_SYSTEM_ROOT/System/Library" ]; then
    echo "iOS system root is unavailable: $IOS_SYSTEM_ROOT" >&2
    exit 1
fi

# Build, audit, and install NextBSD libxpc.dylib against the real ramdisk
# /usr/lib/system/*.dylib siblings before overwriting stock libxpc.dylib.
LC32_USE_NEXTBSD_LIBXPC=${LC32_USE_NEXTBSD_LIBXPC:-1}
libxpc_source="$BUILD_ROOT/libxpc.dylib"
libxpc_license_source="$BUILD_ROOT/libxpc.LICENSE"
libxpc_destination="$RAMDISK_ROOT/usr/lib/system/libxpc.dylib"
if [ "$LC32_USE_NEXTBSD_LIBXPC" = 1 ]; then
    stock_libxpc="$RAMDISK_SETUP_DIR/stock-libxpc.dylib"
    if [ ! -f "$stock_libxpc" ]; then
        if [ ! -f "$libxpc_destination" ]; then
            echo "Missing stock ramdisk libxpc.dylib: $libxpc_destination" >&2
            exit 1
        fi
        mkdir -p "$RAMDISK_SETUP_DIR"
        cp -p "$libxpc_destination" "$stock_libxpc"
    fi
    LC32_GUEST_SDK="$REPO_ROOT/tmp/iPhoneOS10.3.sdk" \
    LC32_SYS_LIB_DIR="$RAMDISK_ROOT/usr/lib/system" \
    LC32_LIBXPC_OUTPUT="$libxpc_source" \
    /bin/sh "$SCRIPT_DIR/build-libxpc.sh"
    if [ ! -f "$libxpc_source" ]; then
        echo "Missing built guest library: $libxpc_source" >&2
        exit 1
    fi
    if ! file "$libxpc_source" | grep -q 'arm_v7s'; then
        echo "Guest libxpc is not armv7s: $libxpc_source" >&2
        exit 1
    fi
    libxpc_id=$(otool -D "$libxpc_source" | tail -n 1)
    if [ "$libxpc_id" != /usr/lib/system/libxpc.dylib ]; then
        echo "Unexpected guest libxpc install name: $libxpc_id" >&2
        exit 1
    fi
    if [ -f "$REPO_ROOT/test/xpc_symbols.sh" ]; then
        LC32_ROOTFS="$RAMDISK_ROOT" sh "$REPO_ROOT/test/xpc_symbols.sh" "$libxpc_source" "$stock_libxpc"
    fi
    install -d -m 0755 "$(dirname "$libxpc_destination")"
    install -m 0755 "$libxpc_source" "$libxpc_destination"
    if [ -f "$libxpc_license_source" ]; then
        install -d -m 0755 "$RAMDISK_ROOT/usr/local/OpenSourceLicenses"
        install -m 0644 "$libxpc_license_source" \
            "$RAMDISK_ROOT/usr/local/OpenSourceLicenses/libxpc.txt"
    fi
fi

framework_count=0
framework_names=
for source_dir in \
    "$REPO_ROOT"/GuestFrameworks/* \
    "$REPO_ROOT"/GuestFrameworks/.generated/*; do
    [ -d "$source_dir" ] || continue
    framework_name=${source_dir##*/}
    case " $framework_names " in
        *" $framework_name "*) continue ;;
    esac
    framework_names="$framework_names $framework_name"
done

ensure_compatibility_symlink() {
    link_path=$1
    link_target=$2
    if [ -L "$link_path" ]; then
        if [ "$(readlink "$link_path")" != "$link_target" ]; then
            echo "Unexpected compatibility symlink: $link_path" >&2
            exit 1
        fi
    elif [ -e "$link_path" ]; then
        echo "Refusing to replace non-symlink path: $link_path" >&2
        exit 1
    else
        ln -s "$link_target" "$link_path"
    fi
}

for framework_name in $framework_names; do
    source_dir="$REPO_ROOT/GuestFrameworks/$framework_name"
    if [ ! -d "$source_dir" ]; then
        source_dir="$REPO_ROOT/GuestFrameworks/.generated/$framework_name"
    fi
    source_binary="$BUILD_ROOT/$framework_name.framework/$framework_name"

    relative_binary=""
    case "$framework_name" in
        AVFAudio)
            relative_bundle=System/Library/Frameworks/AVFAudio.framework
            ;;
        FileProvider)
            relative_bundle=System/Library/PrivateFrameworks/FileProvider.framework
            ;;
        IOKit)
            relative_bundle=System/Library/Frameworks/IOKit.framework
            relative_binary="$relative_bundle/Versions/A/$framework_name"
            ;;
        LC32)
            relative_bundle=System/Library/Frameworks/LC32.framework
            ;;
        *)
            relative_bundle="System/Library/Frameworks/$framework_name.framework"
            ;;
    esac
    if [ -z "$relative_binary" ]; then
        relative_binary="$relative_bundle/$framework_name"
    fi

    if [ "$framework_name" = LC32 ]; then
        source_plist="$REPO_ROOT/GuestFrameworks/LC32/Info.plist"
    elif [ -n "$IOS_SYSTEM_ROOT" ]; then
        source_plist="$IOS_SYSTEM_ROOT/$relative_bundle/Info.plist"
        if [ "$framework_name" = AVFAudio ] && [ ! -f "$source_plist" ]; then
            source_plist="$IOS_SYSTEM_ROOT/System/Library/Frameworks/AVFoundation.framework/Frameworks/AVFAudio.framework/Info.plist"
        fi
    else
        source_plist="$FRAMEWORK_INFO_ROOT/$framework_name.plist"
    fi

    expected_id="/$relative_binary"
    destination_bundle="$RAMDISK_ROOT/$relative_bundle"
    destination_binary="$RAMDISK_ROOT/$relative_binary"

    if [ ! -f "$source_binary" ]; then
        echo "Missing built framework: $source_binary" >&2
        exit 1
    fi
    if [ ! -f "$source_plist" ]; then
        echo "Missing framework metadata: $source_plist" >&2
        exit 1
    fi
    if ! file "$source_binary" | grep -q 'arm_v7s'; then
        echo "Framework is not armv7s: $source_binary" >&2
        exit 1
    fi
    actual_id=$(otool -D "$source_binary" | tail -n 1)
    if [ "$actual_id" != "$expected_id" ]; then
        echo "Unexpected install name for $framework_name: $actual_id" >&2
        echo "Expected: $expected_id" >&2
        exit 1
    fi

    install -d -m 0755 "$destination_bundle" "$(dirname "$destination_binary")"
    if [ "$source_plist" != "$destination_bundle/Info.plist" ]; then
        install -m 0644 "$source_plist" "$destination_bundle/Info.plist"
    fi
    install -m 0755 "$source_binary" "$destination_binary"
    if ! cmp -s "$source_binary" "$destination_binary"; then
        echo "Installed framework differs from build: $framework_name" >&2
        exit 1
    fi

    framework_count=$((framework_count + 1))
done

iokit_bundle="$RAMDISK_ROOT/System/Library/Frameworks/IOKit.framework"
if [ -f "$iokit_bundle/Versions/A/IOKit" ]; then
    ensure_compatibility_symlink "$iokit_bundle/Versions/Current" A
    ensure_compatibility_symlink "$iokit_bundle/IOKit" Versions/A/IOKit
fi

avfaudio_link="$RAMDISK_ROOT/System/Library/Frameworks/AVFoundation.framework/libAVFAudio.dylib"
avfaudio_target=Frameworks/AVFAudio.framework/AVFAudio
avfaudio_compat_bundle="$RAMDISK_ROOT/System/Library/Frameworks/AVFoundation.framework/Frameworks/AVFAudio.framework"
avfaudio_source="$BUILD_ROOT/AVFAudio.framework/AVFAudio"
install -d -m 0755 "$avfaudio_compat_bundle"
install -m 0755 "$avfaudio_source" "$avfaudio_compat_bundle/AVFAudio"
if [ -L "$avfaudio_link" ]; then
    if [ "$(readlink "$avfaudio_link")" != "$avfaudio_target" ]; then
        echo "Unexpected AVFAudio compatibility symlink: $avfaudio_link" >&2
        exit 1
    fi
elif [ -e "$avfaudio_link" ]; then
    echo "Refusing to replace non-symlink path: $avfaudio_link" >&2
    exit 1
else
    ln -s "$avfaudio_target" "$avfaudio_link"
fi

libiconv_source="$BUILD_ROOT/libiconv.2.dylib"
libiconv_destination="$RAMDISK_ROOT/usr/lib/libiconv.2.dylib"
charset_alias_source="$BUILD_ROOT/charset.alias"
libiconv_license_source="$BUILD_ROOT/libiconv.LICENSE"
if [ ! -f "$libiconv_source" ]; then
    echo "Missing built guest library: $libiconv_source" >&2
    exit 1
fi
if [ ! -f "$charset_alias_source" ]; then
    echo "Missing built guest library data: $charset_alias_source" >&2
    exit 1
fi
if [ ! -f "$libiconv_license_source" ]; then
    echo "Missing guest libiconv license: $libiconv_license_source" >&2
    exit 1
fi
if ! file "$libiconv_source" | grep -q 'arm_v7s'; then
    echo "Guest libiconv is not armv7s: $libiconv_source" >&2
    exit 1
fi
libiconv_id=$(otool -D "$libiconv_source" | tail -n 1)
if [ "$libiconv_id" != /usr/lib/libiconv.2.dylib ]; then
    echo "Unexpected guest libiconv install name: $libiconv_id" >&2
    exit 1
fi

install -d -m 0755 "$RAMDISK_ROOT/usr/lib"
install -m 0755 "$libiconv_source" "$libiconv_destination"
install -m 0644 "$charset_alias_source" "$RAMDISK_ROOT/usr/lib/charset.alias"
install -d -m 0755 "$RAMDISK_ROOT/usr/local/OpenSourceLicenses"
install -m 0644 "$libiconv_license_source" \
    "$RAMDISK_ROOT/usr/local/OpenSourceLicenses/libiconv.txt"

ensure_compatibility_symlink \
    "$RAMDISK_ROOT/usr/lib/libiconv.2.4.0.dylib" libiconv.2.dylib
ensure_compatibility_symlink \
    "$RAMDISK_ROOT/usr/lib/libiconv.dylib" libiconv.2.4.0.dylib

# Emit /usr/lib/libcharset.1.dylib re-exporting /usr/lib/libiconv.2.dylib
# (build-libiconv.sh already compiles localcharset.c into libiconv.2.dylib).
libcharset_destination="$RAMDISK_ROOT/usr/lib/libcharset.1.dylib"
charset_sdk="${LC32_GUEST_SDK:-$REPO_ROOT/tmp/iPhoneOS10.3.sdk}"
if [ ! -d "$charset_sdk" ] && command -v xcrun >/dev/null 2>&1; then
    charset_sdk=$(xcrun --sdk iphoneos --show-sdk-path 2>/dev/null || true)
fi
if [ -n "$charset_sdk" ] && [ -d "$charset_sdk" ] && command -v xcrun >/dev/null 2>&1; then
    charset_cc=$(xcrun --find clang)
    charset_stub_dir=$(mktemp -d "${TMPDIR:-/tmp}/lc32-libcharset.XXXXXX")
    printf 'typedef int lc32_libcharset_reexport_unused;\n' > "$charset_stub_dir/stub.c"
    "$charset_cc" -arch armv7s -isysroot "$charset_sdk" \
        -miphoneos-version-min=10.3 -dynamiclib \
        -compatibility_version 2.0.0 -current_version 2.0.0 \
        -Wl,-install_name,/usr/lib/libcharset.1.dylib \
        -Wl,-reexport_library,"$libiconv_source" \
        -o "$charset_stub_dir/libcharset.1.dylib" \
        "$charset_stub_dir/stub.c"
    if ! file "$charset_stub_dir/libcharset.1.dylib" | grep -q 'arm_v7s'; then
        rm -rf "$charset_stub_dir"
        echo "Guest libcharset.1.dylib is not armv7s" >&2
        exit 1
    fi
    charset_id=$(otool -D "$charset_stub_dir/libcharset.1.dylib" | tail -n 1)
    if [ "$charset_id" != /usr/lib/libcharset.1.dylib ]; then
        rm -rf "$charset_stub_dir"
        echo "Unexpected guest libcharset install name: $charset_id" >&2
        exit 1
    fi
    install -m 0755 "$charset_stub_dir/libcharset.1.dylib" "$libcharset_destination"
    rm -rf "$charset_stub_dir"
    ensure_compatibility_symlink \
        "$RAMDISK_ROOT/usr/lib/libcharset.dylib" libcharset.1.dylib
fi

# Invert libstdc++.6.dylib / libstdc++.6.0.9.dylib so the primary LC_ID_DYLIB
# path holds the real armv7s Mach-O binary rather than a ZIP symlink that
# sideloaders/unzippers may flatten into a 21-byte text file (#58, #86).
libstdcxx_primary="$RAMDISK_ROOT/usr/lib/libstdc++.6.dylib"
libstdcxx_versioned="$RAMDISK_ROOT/usr/lib/libstdc++.6.0.9.dylib"
if [ -L "$libstdcxx_primary" ] && [ -f "$libstdcxx_versioned" ] && [ ! -L "$libstdcxx_versioned" ]; then
    tmp_stdcxx="$RAMDISK_ROOT/usr/lib/.libstdc++.6.dylib.real.$$"
    mv "$libstdcxx_versioned" "$tmp_stdcxx"
    rm -f "$libstdcxx_primary"
    mv "$tmp_stdcxx" "$libstdcxx_primary"
    ln -s libstdc++.6.dylib "$libstdcxx_versioned"
fi
if [ -f "$libstdcxx_primary" ] && [ ! -L "$libstdcxx_primary" ]; then
    if ! file "$libstdcxx_primary" | grep -q 'arm_v7s'; then
        echo "Guest libstdc++.6.dylib is not armv7s: $libstdcxx_primary" >&2
        exit 1
    fi
    libstdcxx_id=$(otool -D "$libstdcxx_primary" | tail -n 1)
    if [ "$libstdcxx_id" != /usr/lib/libstdc++.6.dylib ]; then
        echo "Unexpected guest libstdc++.6.dylib install name: $libstdcxx_id" >&2
        exit 1
    fi
    if [ ! -e "$RAMDISK_ROOT/usr/lib/libstdc++.dylib" ] && [ ! -L "$RAMDISK_ROOT/usr/lib/libstdc++.dylib" ]; then
        ln -s libstdc++.6.dylib "$RAMDISK_ROOT/usr/lib/libstdc++.dylib"
    fi
fi

# Verify Mbed TLS symbols are hidden inside Security.framework and install license.
security_binary="$BUILD_ROOT/Security.framework/Security"
if [ -f "$security_binary" ]; then
    if xcrun nm -gjU "$security_binary" | grep -Eq '^_(mbedtls|psa)_'; then
        echo "Security.framework leaked internal mbedtls/psa symbols" >&2
        exit 1
    fi
    if [ -f "$REPO_ROOT/test/security_symbols.sh" ]; then
        sh "$REPO_ROOT/test/security_symbols.sh" "$security_binary"
    fi
fi
mbedtls_license_source="$BUILD_ROOT/mbedtls.LICENSE"
if [ -f "$mbedtls_license_source" ]; then
    install -m 0644 "$mbedtls_license_source" \
        "$RAMDISK_ROOT/usr/local/OpenSourceLicenses/mbedtls.txt"
fi

echo "Installed and verified $framework_count guest frameworks, libiconv, libstdc++.6.dylib, mbedtls & libxpc in $RAMDISK_ROOT"
