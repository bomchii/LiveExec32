#!/bin/sh
set -eu

SCRIPT_DIR=$(CDPATH= cd "$(dirname "$0")" && pwd)
REPO_ROOT=$(CDPATH= cd "$SCRIPT_DIR/.." && pwd)

VERSION=${LC32_MBEDTLS_VERSION:-3.6.8}
ARCHIVE=${LC32_MBEDTLS_ARCHIVE:-"$REPO_ROOT/tmp/mbedtls-$VERSION.tar.bz2"}
SOURCE_URL=${LC32_MBEDTLS_URL:-"https://github.com/Mbed-TLS/mbedtls/releases/download/mbedtls-$VERSION/mbedtls-$VERSION.tar.bz2"}
EXPECTED_SHA256=${LC32_MBEDTLS_SHA256:-bc54b818e87f49c0b3281dd85d24adaede0e63b4e822e3fbd49c005a38b9595b}
SDK_ROOT=${LC32_GUEST_SDK:-"$REPO_ROOT/tmp/iPhoneOS10.3.sdk"}
OUTPUT=${LC32_MBEDTLS_OUTPUT:-"$SCRIPT_DIR/.theos/obj/armv7s/libmbedtls_lc32.a"}
WORK_ROOT=${LC32_MBEDTLS_WORK_ROOT:-"$REPO_ROOT/tmp/mbedtls-$VERSION"}
SOURCE_ROOT="$WORK_ROOT/mbedtls-$VERSION"
BUILD_ROOT="$WORK_ROOT/build"
LOCK_FILE="$WORK_ROOT.lock"
CONFIG_HEADER="$REPO_ROOT/GuestFrameworks/Security/lc32_mbedtls_config.h"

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
    actual_sha256=$(archive_sha256 "$1") || return 1
    [ "$actual_sha256" = "$EXPECTED_SHA256" ]
}

validate_archive_layout() {
    expected_prefix="mbedtls-$VERSION"
    tar -tjf "$1" | awk -v prefix="$expected_prefix" '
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
    [ -f "$candidate/library/ssl_tls.c" ] &&
        [ -f "$candidate/library/ssl_tls12_client.c" ] &&
        [ -f "$candidate/library/ssl_tls13_client.c" ] &&
        [ -f "$candidate/library/psa_crypto.c" ] &&
        [ -f "$candidate/library/x509_crt.c" ] &&
        [ -f "$candidate/include/mbedtls/ssl.h" ] &&
        [ -f "$candidate/include/psa/crypto.h" ] &&
        [ -f "$candidate/LICENSE" ]
}

mkdir -p "$(dirname "$ARCHIVE")" "$(dirname "$OUTPUT")"

# Keep extraction and compilation atomic when guest targets build in parallel.
if [ "${LC32_MBEDTLS_LOCKED:-0}" != 1 ] && command -v lockf >/dev/null 2>&1; then
    LC32_MBEDTLS_LOCKED=1 exec lockf -k "$LOCK_FILE" "$0"
fi

if [ ! -f "$SDK_ROOT/usr/lib/libSystem.tbd" ]; then
    echo "iOS 10.3 guest SDK is unavailable: $SDK_ROOT" >&2
    exit 1
fi

if [ ! -f "$CONFIG_HEADER" ]; then
    echo "Mbed TLS config header is unavailable: $CONFIG_HEADER" >&2
    exit 1
fi

download_tmp=
stage=
output_tmp=
include_tmp=
license_tmp=
cleanup() {
    status=$?
    trap - EXIT HUP INT TERM
    [ -z "$download_tmp" ] || rm -f "$download_tmp"
    [ -z "$stage" ] || rm -rf "$stage"
    [ -z "$output_tmp" ] || rm -f "$output_tmp"
    [ -z "$include_tmp" ] || rm -rf "$include_tmp"
    [ -z "$license_tmp" ] || rm -f "$license_tmp"
    exit "$status"
}
trap cleanup EXIT HUP INT TERM

if ! verify_archive "$ARCHIVE"; then
    download_tmp=$(mktemp "$(dirname "$ARCHIVE")/.mbedtls.tar.bz2.XXXXXX")
    echo "Downloading Mbed TLS $VERSION source from $SOURCE_URL" >&2
    curl --fail --location --retry 3 --retry-delay 1 \
        --output "$download_tmp" "$SOURCE_URL"
    if ! verify_archive "$download_tmp"; then
        actual_sha256=$(archive_sha256 "$download_tmp" 2>/dev/null || echo unavailable)
        echo "Mbed TLS $VERSION checksum mismatch" >&2
        echo "  expected: $EXPECTED_SHA256" >&2
        echo "  actual:   $actual_sha256" >&2
        exit 1
    fi
    mv -f "$download_tmp" "$ARCHIVE"
    download_tmp=
fi

if ! validate_archive_layout "$ARCHIVE"; then
    echo "Unexpected paths in Mbed TLS $VERSION archive: $ARCHIVE" >&2
    exit 1
fi

if ! validate_source "$SOURCE_ROOT"; then
    if [ -e "$WORK_ROOT" ]; then
        echo "Existing Mbed TLS work path is incomplete; refusing to replace it: $WORK_ROOT" >&2
        exit 1
    fi
    stage=$(mktemp -d "$(dirname "$WORK_ROOT")/.mbedtls.stage.XXXXXX")
    tar -xjf "$ARCHIVE" -C "$stage"
    if ! validate_source "$stage/mbedtls-$VERSION"; then
        echo "Extracted Mbed TLS $VERSION source is incomplete" >&2
        exit 1
    fi
    mv "$stage" "$WORK_ROOT"
    stage=
fi

rm -rf "$BUILD_ROOT"
mkdir -p "$BUILD_ROOT"

CC=$(xcrun --find clang)
AR=$(xcrun --find ar)
RANLIB=$(xcrun --find ranlib)

# Core crypto, PSA Crypto, X.509 parsing, and TLS 1.2 + TLS 1.3 sources from
# mbedtls-3.6.8/library/. Excludes net_sockets.c, entropy_poll.c, filesystem
# storage backends, and x86/ARMv8 asm sources.
MBEDTLS_SOURCES="
    aes.c
    asn1parse.c
    asn1write.c
    base64.c
    bignum.c
    bignum_core.c
    bignum_mod.c
    bignum_mod_raw.c
    block_cipher.c
    ccm.c
    chacha20.c
    chachapoly.c
    cipher.c
    cipher_wrap.c
    cmac.c
    constant_time.c
    ctr_drbg.c
    ecdh.c
    ecdsa.c
    ecp.c
    ecp_curves.c
    entropy.c
    gcm.c
    hkdf.c
    hmac_drbg.c
    md.c
    oid.c
    pem.c
    pk.c
    pk_ecc.c
    pk_wrap.c
    pkparse.c
    pkwrite.c
    platform.c
    platform_util.c
    poly1305.c
    rsa.c
    rsa_alt_helpers.c
    sha1.c
    sha256.c
    sha512.c
    threading.c
    psa_crypto.c
    psa_crypto_aead.c
    psa_crypto_cipher.c
    psa_crypto_client.c
    psa_crypto_driver_wrappers_no_static.c
    psa_crypto_ecp.c
    psa_crypto_ffdh.c
    psa_crypto_hash.c
    psa_crypto_mac.c
    psa_crypto_pake.c
    psa_crypto_random.c
    psa_crypto_rsa.c
    psa_crypto_slot_management.c
    psa_util.c
    x509.c
    x509_crl.c
    x509_crt.c
    mps_reader.c
    ssl_ciphersuites.c
    ssl_client.c
    ssl_msg.c
    ssl_tls.c
    ssl_tls12_client.c
    ssl_tls12_server.c
    ssl_tls13_client.c
    ssl_tls13_generic.c
    ssl_tls13_keys.c
    ssl_tls13_server.c
"

objs=
for src in $MBEDTLS_SOURCES; do
    src_path="$SOURCE_ROOT/library/$src"
    if [ ! -f "$src_path" ]; then
        echo "Missing Mbed TLS source file: $src_path" >&2
        exit 1
    fi
    obj_path="$BUILD_ROOT/${src%.c}.o"
    "$CC" -arch armv7s -isysroot "$SDK_ROOT" \
        -miphoneos-version-min=10.3 -Os -fPIC -fvisibility=hidden \
        -ffunction-sections -fdata-sections -std=c99 \
        -DMBEDTLS_CONFIG_FILE='"lc32_mbedtls_config.h"' \
        -I"$REPO_ROOT/GuestFrameworks/Security" \
        -I"$SOURCE_ROOT/include" \
        -I"$SOURCE_ROOT/library" \
        -c "$src_path" -o "$obj_path"
    objs="$objs $obj_path"
done

out_dir=$(dirname "$OUTPUT")
output_tmp=$(mktemp "$out_dir/.libmbedtls_lc32.a.XXXXXX")
rm -f "$output_tmp"
# shellcheck disable=SC2086
"$AR" -rcs "$output_tmp" $objs
"$RANLIB" "$output_tmp"
chmod 0644 "$output_tmp"
mv -f "$output_tmp" "$OUTPUT"
output_tmp=

include_dir="$out_dir/mbedtls-include"
include_tmp=$(mktemp -d "$out_dir/.mbedtls-include.XXXXXX")
cp -R "$SOURCE_ROOT/include/mbedtls" "$include_tmp/mbedtls"
cp -R "$SOURCE_ROOT/include/psa" "$include_tmp/psa"
chmod -R a+rX "$include_tmp"
rm -rf "$include_dir"
mv "$include_tmp" "$include_dir"
include_tmp=

license_tmp=$(mktemp "$out_dir/.mbedtls.LICENSE.XXXXXX")
cp "$SOURCE_ROOT/LICENSE" "$license_tmp"
chmod 0644 "$license_tmp"
mv -f "$license_tmp" "$out_dir/mbedtls.LICENSE"
license_tmp=

echo "Built Mbed TLS $VERSION static library for the armv7s guest: $OUTPUT" >&2
