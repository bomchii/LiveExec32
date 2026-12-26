#!/bin/bash
#
# Copyright (c) LiveExec32 contributors.
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
#
# Repackage a rootless LiveExec32 .deb (iphoneos-arm64) as a RootHide .deb
# (iphoneos-arm64e) by stripping the var/jb/ prefix, rewriting /var/jb/
# Mach-O install names, dylib links, and LC_RPATH entries to
# @loader_path/.jbroot/..., and re-signing modified binaries ad-hoc with ldid.

set -euo pipefail
shopt -s nullglob

script_dir=$(cd "$(dirname "$0")" && pwd)
repo_root=$(cd "$script_dir/.." && pwd)

if (( $# > 1 )); then
    echo "Usage: $0 [path/to/package_iphoneos-arm64.deb]" >&2
    exit 2
fi

if (( $# == 1 )); then
    input_deb=$1
else
    candidates=(packages/*_iphoneos-arm64.deb)
    if (( ${#candidates[@]} != 1 )); then
        echo "package-roothide-deb.sh: expected exactly 1 packages/*_iphoneos-arm64.deb, found ${#candidates[@]}" >&2
        exit 2
    fi
    input_deb=${candidates[0]}
fi

if [[ ! -f "$input_deb" ]]; then
    echo "package-roothide-deb.sh: input package not found: $input_deb" >&2
    exit 2
fi
if [[ "$input_deb" != *.deb ]]; then
    echo "package-roothide-deb.sh: input file must end with .deb: $input_deb" >&2
    exit 2
fi

case "$input_deb" in
    *_iphoneos-arm64.deb)
        output_deb="${input_deb%_iphoneos-arm64.deb}_iphoneos-arm64e.deb"
        ;;
    *_iphoneos-arm.deb)
        output_deb="${input_deb%_iphoneos-arm.deb}_iphoneos-arm64e.deb"
        ;;
    *)
        output_deb="${input_deb%.deb}_iphoneos-arm64e.deb"
        ;;
esac

work_root=$(mktemp -d "${TMPDIR:-/tmp}/liveexec32-roothide.XXXXXX")
cleanup() {
    chmod -RN "$work_root" 2>/dev/null || true
    rm -rf -- "$work_root"
}
trap cleanup EXIT HUP INT TERM

extract_dir="$work_root/extract"
staging="$work_root/staging"
verify_dir="$work_root/verify"
mkdir -p "$extract_dir" "$staging/DEBIAN" "$verify_dir"

extract_deb() {
    local deb_path=$1
    local out_extract=$2
    local out_staging=$3

    mkdir -p "$out_extract" "$out_staging/DEBIAN"
    if command -v ar >/dev/null 2>&1; then
        (cd "$out_extract" && ar x "$deb_path")
        local control_tars=("$out_extract"/control.tar*)
        local data_tars=("$out_extract"/data.tar*)
        if (( ${#control_tars[@]} != 1 || ${#data_tars[@]} != 1 )); then
            echo "package-roothide-deb.sh: unexpected deb archive layout in $deb_path" >&2
            exit 1
        fi
        tar -xf "${control_tars[0]}" -C "$out_staging/DEBIAN"
        tar -xf "${data_tars[0]}" -C "$out_staging"
    elif command -v dpkg-deb >/dev/null 2>&1; then
        dpkg-deb -R "$deb_path" "$out_staging"
    else
        echo "package-roothide-deb.sh: neither ar nor dpkg-deb is available" >&2
        exit 1
    fi
}

abs_input_deb=$(cd "$(dirname "$input_deb")" && pwd)/$(basename "$input_deb")
extract_deb "$abs_input_deb" "$extract_dir" "$staging"

# Strip the rootless var/jb/ prefix into the package root.
if [[ -d "$staging/var/jb" ]]; then
    if command -v rsync >/dev/null 2>&1; then
        rsync -a "$staging/var/jb/" "$staging/"
    else
        cp -a "$staging/var/jb/." "$staging/"
    fi
    rm -rf "$staging/var/jb"
    rmdir "$staging/var" 2>/dev/null || true
fi

if [[ -e "$staging/var/jb" ]]; then
    echo "package-roothide-deb.sh: var/jb still present after stripping" >&2
    exit 1
fi

find "$staging" -type f -name .DS_Store -delete

# Rewrite Mach-O load commands referencing /var/jb/... to @loader_path/.jbroot/...
entitlements_file="$repo_root/entitlements.plist"
ent_tmp="$work_root/entitlements.tmp.plist"

is_macho() {
    local target=$1
    local desc
    desc=$(file -b "$target" 2>/dev/null || true)
    [[ "$desc" == *Mach-O* ]]
}

rewrite_macho_binary() {
    local binary=$1
    local rel_path=${binary#"$staging"/}

    local rpaths=()
    local line
    while IFS= read -r line; do
        [[ -n "$line" ]] && rpaths+=("$line")
    done < <(
        otool -l "$binary" 2>/dev/null | awk '
            $1 == "cmd" && $2 == "LC_RPATH" { in_rpath = 1; next }
            in_rpath && $1 == "path" {
                sub(/^[[:space:]]*path[[:space:]]+/, "")
                sub(/[[:space:]]+\(offset[[:space:]]+[0-9]+\)$/, "")
                if (!seen[$0]++) print
                in_rpath = 0
                next
            }
            $1 == "cmd" { in_rpath = 0 }
        '
    )

    local install_id
    install_id=$(otool -D "$binary" 2>/dev/null | awk 'NR == 2 { print; exit }')

    local linked_dylibs=()
    while IFS= read -r line; do
        [[ -n "$line" ]] && linked_dylibs+=("$line")
    done < <(
        otool -L "$binary" 2>/dev/null | awk '
            /^[[:space:]]/ {
                sub(/^[[:space:]]+/, "")
                sub(/[[:space:]]+\(compatibility version.*$/, "")
                if (!seen[$0]++) print
            }
        '
    )

    local int_args=()
    if [[ "$install_id" == /var/jb/* ]]; then
        local new_id="@loader_path/.jbroot/${install_id#/var/jb/}"
        int_args+=(-id "$new_id")
    fi

    local dylib
    for dylib in "${linked_dylibs[@]+"${linked_dylibs[@]}"}"; do
        if [[ "$dylib" == "$install_id" ]]; then
            continue
        fi
        if [[ "$dylib" == /var/jb/* ]]; then
            local new_dylib="@loader_path/.jbroot/${dylib#/var/jb/}"
            int_args+=(-change "$dylib" "$new_dylib")
        fi
    done

    local existing_rpath
    local has_rpath
    local rp
    local target_rp
    local added_rpaths=()
    for rp in "${rpaths[@]+"${rpaths[@]}"}"; do
        if [[ "$rp" != /var/jb/* ]]; then
            continue
        fi
        target_rp="@loader_path/.jbroot/${rp#/var/jb/}"
        has_rpath=0
        for existing_rpath in "${rpaths[@]+"${rpaths[@]}"}" "${added_rpaths[@]+"${added_rpaths[@]}"}"; do
            if [[ "$existing_rpath" == "$target_rp" ]]; then
                has_rpath=1
                break
            fi
        done
        if (( has_rpath )); then
            int_args+=(-delete_rpath "$rp")
        else
            int_args+=(-rpath "$rp" "$target_rp")
            added_rpaths+=("$target_rp")
        fi
    done

    if (( ${#int_args[@]} == 0 )); then
        return 0
    fi

    rm -f "$ent_tmp"
    local has_existing_ent=0
    if command -v ldid >/dev/null 2>&1; then
        if ldid -e "$binary" > "$ent_tmp" 2>/dev/null && [[ -s "$ent_tmp" ]]; then
            has_existing_ent=1
        fi
    fi

    install_name_tool "${int_args[@]}" "$binary"

    if command -v ldid >/dev/null 2>&1; then
        if [[ "$rel_path" == "Applications/LiveExec32.app/LiveExec32" && -f "$entitlements_file" ]]; then
            ldid "-S$entitlements_file" "$binary"
        elif (( has_existing_ent )); then
            ldid "-S$ent_tmp" "$binary"
        else
            ldid -S "$binary"
        fi
    else
        echo "package-roothide-deb.sh: ldid is required to re-sign modified Mach-O: $rel_path" >&2
        exit 1
    fi
}

while IFS= read -r -d '' candidate; do
    if is_macho "$candidate"; then
        rewrite_macho_binary "$candidate"
    fi
done < <(find "$staging" -path "$staging/DEBIAN" -prune -o -type f -print0)

# Update control Architecture to iphoneos-arm64e.
control_file="$staging/DEBIAN/control"
if [[ ! -f "$control_file" ]]; then
    echo "package-roothide-deb.sh: missing DEBIAN/control in extracted package" >&2
    exit 1
fi
control_tmp="$work_root/control.tmp"
awk '
    /^Architecture:[[:space:]]*(iphoneos-arm64|iphoneos-arm)[[:space:]]*$/ {
        print "Architecture: iphoneos-arm64e"
        next
    }
    { print }
' "$control_file" > "$control_tmp"
mv "$control_tmp" "$control_file"

if ! grep -q '^Architecture: iphoneos-arm64e$' "$control_file"; then
    echo "package-roothide-deb.sh: failed to update Architecture to iphoneos-arm64e" >&2
    exit 1
fi

# Repack into the RootHide .deb.
mkdir -p "$(dirname "$output_deb")"
rm -f "$output_deb"
abs_output_deb=$(cd "$(dirname "$output_deb")" && pwd)/$(basename "$output_deb")

if [[ -n "${THEOS:-}" && -x "$THEOS/bin/dm.pl" && -x "$repo_root/Scripts/dm-clean.sh" ]]; then
    "$repo_root/Scripts/dm-clean.sh" -b "$staging" "$abs_output_deb"
elif command -v dpkg-deb >/dev/null 2>&1; then
    dpkg-deb --build --root-owner-group "$staging" "$abs_output_deb"
else
    echo "package-roothide-deb.sh: neither Theos dm.pl nor dpkg-deb is available to repack" >&2
    exit 1
fi

# Self-verify output package.
if [[ ! -s "$abs_output_deb" ]]; then
    echo "package-roothide-deb.sh: output package was not created or is empty: $output_deb" >&2
    exit 1
fi

verify_extract="$verify_dir/extract"
verify_ctrl="$verify_dir/ctrl"
mkdir -p "$verify_extract" "$verify_ctrl"

if command -v ar >/dev/null 2>&1; then
    (cd "$verify_extract" && ar x "$abs_output_deb")
    v_control_tars=("$verify_extract"/control.tar*)
    v_data_tars=("$verify_extract"/data.tar*)
    if (( ${#v_control_tars[@]} != 1 || ${#v_data_tars[@]} != 1 )); then
        echo "package-roothide-deb.sh: verification failed: malformed output deb" >&2
        exit 1
    fi
    tar -xf "${v_control_tars[0]}" -C "$verify_ctrl"
    if ! grep -q '^Architecture: iphoneos-arm64e$' "$verify_ctrl/control"; then
        echo "package-roothide-deb.sh: verification failed: Architecture is not iphoneos-arm64e" >&2
        exit 1
    fi
    if tar -tf "${v_data_tars[0]}" | grep -Eq '(^|\./)var/jb(/|$)'; then
        echo "package-roothide-deb.sh: verification failed: output deb still contains var/jb paths" >&2
        exit 1
    fi
elif command -v dpkg-deb >/dev/null 2>&1; then
    if ! dpkg-deb -f "$abs_output_deb" Architecture | grep -qx 'iphoneos-arm64e'; then
        echo "package-roothide-deb.sh: verification failed: Architecture is not iphoneos-arm64e" >&2
        exit 1
    fi
    if dpkg-deb -c "$abs_output_deb" | awk '{print $NF}' | grep -Eq '(^|\./)var/jb(/|$)'; then
        echo "package-roothide-deb.sh: verification failed: output deb still contains var/jb paths" >&2
        exit 1
    fi
fi

echo "package-roothide-deb.sh: created and verified $output_deb"
