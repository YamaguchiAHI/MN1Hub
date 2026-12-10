#!/bin/bash
# 中継アプリのテスト（実機は使わない。仮想のポートは pty とメモリ上の代役）。
#   tests/bridge/run.sh
# 中継アプリの main.swift 以外と、テストのファイルをまとめてビルドして走らせる。
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p build
SOURCES=()
for f in macOS/MN1Bridge/*.swift; do [ "$(basename "$f")" = main.swift ] || SOURCES+=("$f"); done
swiftc -swift-version 5 -Onone -target arm64-apple-macos14.0 \
    "${SOURCES[@]}" tests/bridge/*.swift -framework IOKit -o build/mn1bridge-tests
build/mn1bridge-tests
