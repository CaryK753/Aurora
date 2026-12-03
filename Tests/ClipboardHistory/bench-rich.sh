#!/bin/bash
# Run on macOS in a logged-in GUI session. Output: one JSON sample per real commit.
set -euo pipefail
cd "$(dirname "$0")/../.."
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
mkdir "$tmp/home"
swiftc -O -parse-as-library -swift-version 5 \
    Sources/Aurora/Core/{BackgroundSnapshot,ClipboardService,ClipboardHistoryStore,ClipboardCapture,ClipboardParagraphHTML}.swift \
    Sources/Aurora/Debug.swift Tests/ClipboardHistory/{shims,bench-rich}.swift -lsqlite3 -o "$tmp/probe"
HOME="$tmp/home" CFFIXED_USER_HOME="$tmp/home" "$tmp/probe" "${1:-12}" "$tmp/home"
