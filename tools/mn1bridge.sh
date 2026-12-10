#!/bin/bash
# 中継アプリ mn1bridge をビルドする（Command Line Tools だけで足りる）。--run を付けると続けて起動する。
#
#   tools/mn1bridge.sh               ビルドだけ（build/mn1bridge）
#   tools/mn1bridge.sh --run [引数]  ビルドして起動（引数は mn1bridge へ。例：--quiet）
set -euo pipefail
cd "$(dirname "$0")/.."

mkdir -p build
swiftc -swift-version 5 -O -target arm64-apple-macos14.0 \
    macOS/MN1Bridge/*.swift -framework IOKit -o build/mn1bridge
echo "build/mn1bridge"

if [ "${1:-}" = --run ]; then
    shift
    exec build/mn1bridge "$@"
fi
