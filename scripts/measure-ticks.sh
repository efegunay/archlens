#!/bin/sh
# How many steps of Claude's cached flows a map ticks. Asks Claude nothing.
# scripts/measure-ticks.sh <graph.json from `archlens scan`> <reading.json>... [--list]
set -e
here=$(cd "$(dirname "$0")/.." && pwd)
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

swiftc -suppress-warnings -O -swift-version 6 -enable-bare-slash-regex -parse-as-library -package-name ArchLens -o "$work/measure" "$here"/Sources/ArchLensCore/*.swift "$here/scripts/measure-ticks.swift"
"$work/measure" "$@"
