#!/bin/bash
# MN1Hub（ELF-MN1 用の iOS アプリを選んで起動する Mac アプリ）をビルドする。--run を付けると続けて開く。
#   tools/mn1hub.sh                ビルドだけ（build/MN1Hub.app）
#   tools/mn1hub.sh --run [引数]   ビルドして開く（引数は MN1Hub へ。例：--launch MN1Apps）
#   tools/mn1hub.sh --check        ビルドして、状態と登録したアプリを表示する（画面なし）
# 中継は mn1bridge と同じソース（macOS/MN1Bridge）を中に組み込む。mn1bridge と同時には動かせない（同じ番号で待つ）。
# MN1HUB_APP で、作る場所を変えられる（テストは、動いているハブを置き換えないように別の場所へ作る）。
set -euo pipefail
cd "$(dirname "$0")/.."
APP="${MN1HUB_APP:-build/MN1Hub.app}"
mkdir -p "$APP/Contents/MacOS"
cp macOS/MN1Hub/Info.plist "$APP/Contents/Info.plist"
# 別の名前で作ってから置き換える（動いているハブの実行ファイルを、途中の状態で書き換えない）
swiftc -swift-version 5 -O -target arm64-apple-macos14.0 -parse-as-library \
    macOS/MN1Hub/*.swift $(ls macOS/MN1Bridge/*.swift | grep -v /main.swift) \
    -framework IOKit -framework AppKit -framework SwiftUI -o "$APP/Contents/MacOS/MN1Hub.new"
mv -f "$APP/Contents/MacOS/MN1Hub.new" "$APP/Contents/MacOS/MN1Hub"
codesign --force --sign - "$APP" 2> /dev/null
echo "$APP"
case "${1:-}" in
--run)
    shift
    if pgrep -x MN1Hub > /dev/null; then
        echo "注意: MN1Hub はすでに動いています。新しくビルドした版に替える・引数（--launch など）を渡すには、いったん終了してから実行してください" >&2
    fi
    open "$APP" --args "$@" ;;
--check|--add) exec "$APP/Contents/MacOS/MN1Hub" "$@" ;;
esac
