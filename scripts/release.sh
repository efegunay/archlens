#!/bin/sh
# Builds dist/archlens-<version>-arm64.tar.gz for the Homebrew formula and prints its sha256.
#     scripts/release.sh 0.1.0
set -eu
cd "$(dirname "$0")/.."
name="archlens-${1:?version}-arm64"
swift build -c release --product archlens
rm -rf "dist/$name" && mkdir -p "dist/$name"
cp "$(swift build -c release --show-bin-path)/archlens" LICENSE "dist/$name/"
binary="dist/$name/archlens"
strip "$binary"
# The path of this Mac's Xcode is of no use on another one.
otool -l "$binary" | awk '/ path .*\.xctoolchain/ { print $2 }' | while read -r path; do install_name_tool -delete_rpath "$path" "$binary"; done
codesign --force --sign - "$binary"
for license in Sources/TreeSitterPython/LICENSE .build/checkouts/*/LICENSE*; do printf '\n==== %s\n\n' "$license"; cat "$license"; done > "dist/$name/THIRD-PARTY-LICENSES"
tar -czf "dist/$name.tar.gz" -C "dist/$name" .
shasum -a 256 "dist/$name.tar.gz"
