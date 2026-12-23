#!/bin/sh
# SPDX-License-Identifier: GPL-2.0-only
# Build CDN boot content separately from the installer app.
set -eu
cd "$(dirname "$0")/.."
root=$PWD
output=${1:-"$root/releases/boot/graviton.macho"}
case "$output" in /*) ;; *) output="$root/$output" ;; esac
stage1_work=$(mktemp -d)
trap 'rm -rf "$stage1_work"' EXIT HUP INT TERM
if [ -n "${GRAVITON_STAGE1:-}" ]; then
    # Supplied qualified binaries already include their branding.
    cp "$GRAVITON_STAGE1" "$stage1_work/graviton.macho"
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
    python3 bootloader/tools/macho.py "$stage1_work/graviton.bin" "$stage1_work/graviton.macho"
fi
test -s "$stage1_work/graviton.macho"
mkdir -p "$(dirname "$output")"
cp "$stage1_work/graviton.macho" "$output"
chmod 644 "$output"
(cd "$(dirname "$output")" && /usr/bin/shasum -a 256 "$(basename "$output")") > "$output.sha256"
echo "Prepared $output and $output.sha256 for CDN upload"
