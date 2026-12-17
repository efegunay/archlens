#!/bin/sh
# How many steps of Claude's cached flows a map ticks. Asks Claude nothing.
# scripts/measure-ticks.sh <graph.json from `archlens scan`> <reading.json>... [--list]
# shortcut: takes the matching rules from the branch ai-levels, use this branch's own once it is merged.
set -e
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
for file in Reading Comparison; do git -C "$here" show "ai-levels:Sources/ArchLensCore/$file.swift" > "$work/$file.swift"; done
swiftc -suppress-warnings -O -swift-version 6 -enable-bare-slash-regex -parse-as-library -package-name ArchLens -o "$work/measure" "$here"/Sources/ArchLensCore/*.swift "$work/Reading.swift" "$work/Comparison.swift" "$here/scripts/measure-ticks.swift"
"$work/measure" "$@"
