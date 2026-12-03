#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
xcrun swiftc -swift-version 5 -target "$(uname -m)-apple-macosx14.0" -parse-as-library Sources/SwarSaathi/TanpuraPlayer.swift Tests/TanpuraPlaybackCheck.swift -o "$tmp/tanpura"
"$tmp/tanpura"
