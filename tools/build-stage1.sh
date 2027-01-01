#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Build CDN boot content separately from the installer app.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
out_dir=${1:-"$root/releases/boot"}
case "$out_dir" in /*) ;; *) out_dir="$root/$out_dir" ;; esac
stage1_work=$(mktemp -d)
trap 'rm -rf "$stage1_work"' EXIT HUP INT TERM
if [ -n "${GRAVITON_STAGE1:-}" ]; then
    # Supplied qualified raw binary already includes its branding.
    cp "$GRAVITON_STAGE1" "$stage1_work/graviton.bin"
else
    test -f bootloader/Makefile
    make -C bootloader RELEASE=1 CHAINLOADING=1 NO_DISPLAY=1 -j4
    make -C bootloader RELEASE=1 CHAINLOADING=1 NO_DISPLAY=1 -j4
    if [ -f bootloader/build/graviton.bin ]; then
        cp bootloader/build/graviton.bin "$stage1_work/graviton.bin"
    else
        cp bootloader/build/m1n1.bin "$stage1_work/graviton.bin"
    fi
    sh tools/append-boot-logo.sh "$stage1_work/graviton.bin" artwork
fi
test -s "$stage1_work/graviton.bin"
macho_tool=${GRAVITON_MACHO_TOOL:-}
if [ -z "$macho_tool" ]; then
    for candidate in "$root/bootloader/tools/macho.py" "$root/../bootloader/tools/macho.py"; do
        if [ -f "$candidate" ]; then
            macho_tool=$candidate
            break
        fi
    done
fi
test -n "$macho_tool" && test -f "$macho_tool"
mkdir -p "$out_dir"
raw_name="graviton.bin"
cp "$stage1_work/graviton.bin" "$out_dir/$raw_name"
chmod 644 "$out_dir/$raw_name"
gzip -n -9 -c "$out_dir/$raw_name" > "$out_dir/$raw_name.gz"
chmod 644 "$out_dir/$raw_name.gz"
(cd "$out_dir" && /usr/bin/shasum -a 256 "$raw_name" > "$raw_name.sha256")
(cd "$out_dir" && /usr/bin/shasum -a 256 "$raw_name.gz" > "$raw_name.gz.sha256")

name="graviton.macho"
python3 "$macho_tool" --exec-size 128M "$stage1_work/graviton.bin" "$out_dir/$name"
chmod 644 "$out_dir/$name"
gzip -n -9 -c "$out_dir/$name" > "$out_dir/$name.gz"
chmod 644 "$out_dir/$name.gz"
(cd "$out_dir" && /usr/bin/shasum -a 256 "$name" > "$name.sha256")
(cd "$out_dir" && /usr/bin/shasum -a 256 "$name.gz" > "$name.gz.sha256")
echo "Prepared $out_dir/$raw_name (+ .gz/.sha256) and $out_dir/$name.gz (+ .sha256) for CDN upload"
