#!/bin/bash
# 外部ディスプレイ用のウィンドウを移す処理（docs/HOW_IT_WORKS.md）のテスト。iOS シミュレーター（iPad）で動かす。
# 実機は使わない。本体の有無はテスト用の中継アプリ（fake_relay.py）が知らせる。
#   tests/screenredirect/run.sh            （シミュレーターは名前 "iPad Air 11-inch (M4)"。MN1_TEST_DEVICE で変えられる）
set -euo pipefail
cd "$(dirname "$0")/../.."
export DEVELOPER_DIR=${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}
DEVICE_NAME=${MN1_TEST_DEVICE:-"iPad Air 11-inch (M4)"}
PORT=${MN1_TEST_PORT:-47299}
WORK=$(mktemp -d)
APP="$WORK/ScreenRedirectTests.app"
BUNDLE_ID=local.mn1.screenredirect-tests

UDID=$(xcrun simctl list devices available | grep -F "$DEVICE_NAME (" | head -1 | sed -E 's/.*\(([0-9A-F-]{36})\).*/\1/')
[ -n "$UDID" ] || { echo "シミュレーター「$DEVICE_NAME」がありません"; exit 1; }
BOOTED_HERE=0
if ! xcrun simctl list devices | grep -F "$UDID" | grep -q Booted; then
    xcrun simctl boot "$UDID"
    BOOTED_HERE=1
fi
RELAY_PID=
cleanup() {
    [ -n "$RELAY_PID" ] && kill "$RELAY_PID" 2>/dev/null || true
    xcrun simctl terminate "$UDID" "$BUNDLE_ID" 2>/dev/null || true
    xcrun simctl uninstall "$UDID" "$BUNDLE_ID" 2>/dev/null || true
    [ "$BOOTED_HERE" = 1 ] && xcrun simctl shutdown "$UDID" 2>/dev/null || true
    [ -n "${MN1_TEST_KEEP:-}" ] && cp -R "$WORK" build/screenredirect-work; rm -rf "$WORK"
}
trap cleanup EXIT

# ビルド（シミュレーター向けの普通のアプリ。署名は簡易署名）
SDK=$(xcrun --sdk iphonesimulator --show-sdk-path)
mkdir -p "$APP" build
xcrun --sdk iphonesimulator clang -fobjc-arc -Wall -Wextra -Wno-unused-parameter \
    -target arm64-apple-ios26.5-simulator -isysroot "$SDK" -I iOS/EABridge -Wno-deprecated-declarations \
    iOS/EABridge/MN1EABridge.m tests/screenredirect/main.m \
    -framework UIKit -framework CoreGraphics -framework ExternalAccessory -framework Metal -framework QuartzCore \
    -o "$APP/ScreenRedirectTests"
cp tests/screenredirect/Info.plist "$APP/Info.plist"
codesign -s - --force "$APP" > /dev/null 2>&1
xcrun swiftc -O tests/screenredirect/pixel.swift -o build/screenredirect-pixel 2> /dev/null

python3 -I tests/screenredirect/fake_relay.py "$PORT" > "$WORK/relay.log" 2>&1 &
RELAY_PID=$!
for _ in $(seq 50); do grep -q ready "$WORK/relay.log" 2>/dev/null && break; sleep 0.1; done

xcrun simctl install "$UDID" "$APP"
status=0
for combo in match:unity6 match:legacy mismatch:unity6 off:unity6; do
    mode=${combo%%:*}
    flow=${combo##*:}
    LOG="$WORK/$mode-$flow.log"
    redirect=on
    [ "$mode" = off ] && redirect=off
    SIMCTL_CHILD_MN1_TEST_MODE=$mode SIMCTL_CHILD_MN1_TEST_FLOW=$flow SIMCTL_CHILD_MN1_TEST_PORT=$PORT SIMCTL_CHILD_MN1_SCREEN_REDIRECT=$redirect \
        xcrun simctl launch --console-pty --terminate-running-process "$UDID" "$BUNDLE_ID" > "$LOG" 2>&1 &
    LAUNCH_PID=$!
    shot_done=0
    for _ in $(seq 200); do
        if [ $shot_done = 0 ] && grep -q '^SCREENSHOT' "$LOG"; then
            sleep 1
            xcrun simctl io "$UDID" screenshot "$WORK/$mode-$flow.png" > /dev/null 2>&1
            # 移したウィンドウ（緑）が、アプリ本来のウィンドウ（赤）を画面いっぱいに覆っているか
            if build/screenredirect-pixel "$WORK/$mode-$flow.png" | awk '{ if (!($4 > 200 && $3 < 60 && $5 < 60)) bad=1 } END { exit bad }'; then
                echo "✓ 画面の取り込み：移したウィンドウの映像が、画面いっぱいに出ている（5 点とも緑）" >> "$WORK/$mode-$flow.shot"
            else
                echo "  ✗ 画面の取り込み：移したウィンドウの映像が見えない" >> "$WORK/$mode-$flow.shot"
                build/screenredirect-pixel "$WORK/$mode-$flow.png" >> "$WORK/$mode-$flow.shot"
                status=1
            fi
            mkdir -p build && cp "$WORK/$mode-$flow.png" build/screenredirect-$mode-$flow.png
            shot_done=1
        fi
        grep -q '^合格' "$LOG" && break
        sleep 0.1
    done
    sleep 0.5
    kill "$LAUNCH_PID" 2>/dev/null || true
    grep -E '^(==|✓|  ✗|  |合格)' "$LOG" | grep -v '^\s*$' || true
    [ -f "$WORK/$mode-$flow.shot" ] && cat "$WORK/$mode-$flow.shot"
    grep -q '^合格 [0-9]* 件、不合格 0 件' "$LOG" || { echo "  ✗ モード $mode（$flow）が合格しなかった"; grep '\[MN1EABridge\]' "$LOG" | tail -5; status=1; }
    echo "  （差し替え部品のログ）"; grep -o '\[MN1EABridge\].*' "$LOG" | sed 's/^/    /' | grep -E 'ウィンドウ|仮想の外部|注意：アプリの画面|Unity の外部' || true
done
exit $status
