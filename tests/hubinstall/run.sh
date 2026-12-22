#!/bin/bash
# 手動の再インストールで、新しい証明書が作られそうなときに、Xcode を動かさずに利用者の返事を待つことのテスト。
#   tests/hubinstall/run.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p build
swiftc -swift-version 5 -Onone -suppress-warnings -target arm64-apple-macos14.0 \
    $(ls macOS/MN1Hub/*.swift | grep -v /HubApp.swift) $(ls macOS/MN1Bridge/*.swift | grep -v /main.swift) tests/hubinstall/main.swift \
    -framework IOKit -framework AppKit -framework SwiftUI -o build/mn1hub-install-tests
# 利用者の本物の登録一覧と設定に触れないよう、テスト用の場所を使う
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
MN1HUB_DIR="$W/hub" MN1HUB_DERIVED_DATA="$W/DerivedData" build/mn1hub-install-tests
