#!/bin/bash
# MN1Hub の土台のうち、計算だけの部分のテスト（自動の再インストールの判断、署名の確認、DerivedData の覚え書き）。画面も Xcode も実機も使わない。
#   tests/hubcore/run.sh
set -euo pipefail
cd "$(dirname "$0")/../.."
mkdir -p build
swiftc -swift-version 5 -Onone -target arm64-apple-macos14.0 \
    macOS/MN1Hub/HubCore.swift macOS/MN1Hub/HubRenewal.swift macOS/MN1Hub/HubSigning.swift tests/hubcore/main.swift -framework AppKit -o build/mn1hub-core-tests
build/mn1hub-core-tests
