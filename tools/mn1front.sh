#!/bin/bash
# mn1front（ELF-MN1 の画面を前面にして、iOS アプリをそこで起動させる補助）をビルドする。引数があればそのまま渡して起動する。
#   tools/mn1front.sh --list
#   tools/mn1front.sh --until <アプリの実行ファイル名かバンドル ID>
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
if [ ! -x build/mn1front ] || [ macOS/MN1Front/main.swift -nt build/mn1front ]; then
    swiftc -O -target arm64-apple-macos14.0 macOS/MN1Front/main.swift -framework AppKit -o build/mn1front
fi
[ $# -gt 0 ] && exec build/mn1front "$@"
echo build/mn1front
