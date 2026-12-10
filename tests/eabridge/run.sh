#!/bin/bash
# 差し替え部品のテスト：Mac の普通のコマンドとしてビルドし、本物の中継アプリを pty の仮想ポートにつないで動かす。
# 実機は使わない。
#   tests/eabridge/run.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
tools/mn1bridge.sh > /dev/null
WORK=$(mktemp -d)
# 終わりに、残った中継アプリを必ず消す
trap 'pkill -f "build/mn1bridge --port .* --ports-file $WORK" 2>/dev/null || true; rm -rf "$WORK"' EXIT

# 中継アプリは MN1Bridge を組み込んだアプリからの接続だけを受け付けるので、本物のアプリと同じく、
# 設定ファイル（MN1Accessory.json）のある .app の中に実行ファイルを作る
APP=build/EABridgeTests.app
mkdir -p "$APP"
cp iOS/EABridge/MN1Accessory.json "$APP/MN1Accessory.json"
clang -fobjc-arc -Wall -Wextra -Wno-unused-parameter -target arm64-apple-macos14.0 \
    iOS/EABridge/MN1EABridge.m tests/eabridge/main.m \
    -framework Foundation -framework ExternalAccessory \
    -sectcreate __TEXT __info_plist tests/eabridge/Info.plist \
    -o "$APP/eabridge-tests"
"$APP/eabridge-tests" "$PWD/build/mn1bridge" "$WORK"
