#!/bin/bash
# Unity が書き出した iOS の Xcode プロジェクトを点検する（docs/UNITY.md）。何も書き換えない。
#   tools/check_unity_xcode.sh <書き出した Xcode プロジェクトのフォルダ（Unity-iPhone.xcodeproj がある所）>
#
# 見るもの：
# 1. Info.plist：画素 1 対 1 の 3 つの設定、EA のプロトコル、シーンの設定（iOS 27 の SDK では必須）
# 2. Xcode の設定：差し替え部品が ARC で入っているか、Sony の iOS 用ランタイムがあるか、iPad を含むか、Mac で動かせるか
# 3. Unity の外部ディスプレイの作り（Classes/Unity/DisplayManager.mm。Unity のコードで、Sony のファイルではない）：
#    差し替え部品がウィンドウを移せるのは、Unity 6 の「sceneForScreen: でシーンを探す」作りと、
#    古い Unity の「setScreen: に画面を渡す」作り（HOW_IT_WORKS.md）。どちらでもない版なら、今の差し替えでは移せない。
set -uo pipefail
DIR="${1:?使い方: tools/check_unity_xcode.sh <Unity が書き出した Xcode プロジェクトのフォルダ>}"
PBX="$DIR/Unity-iPhone.xcodeproj/project.pbxproj"
PLIST="$DIR/Info.plist"
DM="$DIR/Classes/Unity/DisplayManager.mm"
[ -f "$PBX" ] || { echo "エラー: $PBX がありません" >&2; exit 1; }
ok=0; ng=0
pass() { echo "✓ $1"; ok=$((ok + 1)); }
fail() { echo "  ✗ $1"; ng=$((ng + 1)); }
note() { echo "  - $1"; }
plist_true() { /usr/libexec/PlistBuddy -c "Print :$1" "$PLIST" 2>/dev/null | grep -q true; }

echo "== Info.plist"
for key in UIRequiresFullScreen UISupportsTrueScreenSizeOnMac UILaunchToFullScreenByDefaultOnMac; do
    plist_true "$key" && pass "$key = YES" || fail "$key が YES でない（Assets/MN1Bridge が入っていないか、ビルド後の処理が動いていない）"
done
/usr/libexec/PlistBuddy -c "Print :UISupportedExternalAccessoryProtocols" "$PLIST" 2>/dev/null | grep -q jp.co.sony.srd \
    && pass "EA のプロトコル jp.co.sony.srd" || fail "UISupportedExternalAccessoryProtocols に jp.co.sony.srd が無い（Sony のプラグインが入っていない？）"
/usr/libexec/PlistBuddy -c "Print :UIApplicationSceneManifest" "$PLIST" > /dev/null 2>&1 \
    && pass "シーンの設定（UIApplicationSceneManifest）あり" \
    || fail "シーンの設定が無い。iOS 27 の SDK でビルドすると起動しない（Unity 6000.0.68f1・6000.3.8f1 以降が必要）"

echo "== Xcode の設定"
grep -q 'MN1EABridge.m' "$PBX" && pass "差し替え部品（MN1EABridge.m）が入っている" || fail "MN1EABridge.m が無い（tools/install_unity_plugin.sh）"
grep 'MN1EABridge.m in Sources' "$PBX" | grep -q 'fobjc-arc' && pass "MN1EABridge.m は -fobjc-arc 付き" \
    || { grep -q 'CLANG_ENABLE_OBJC_ARC = YES' "$PBX" && note "MN1EABridge.m に -fobjc-arc が見えないが、プロジェクト全体が ARC（ビルドで確かめる）" \
         || fail "MN1EABridge.m に -fobjc-arc が付いていない（.meta が入っていない？）"; }
find "$DIR" -name 'libsmall_srd_runtime.a' -print -quit | grep -q . && pass "Sony の iOS 用ランタイムがある" || fail "libsmall_srd_runtime.a が無い"
grep -q 'TARGETED_DEVICE_FAMILY = "1,2"' "$PBX" && pass "iPhone と iPad の両方（Mac では iPad 扱いにできる）" \
    || fail "iPad を含まない（Player Settings → iOS → Target Device を iPhone + iPad に）"
grep -q 'SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD = YES' "$PBX" && pass "Mac（Designed for iPad）で動かせる設定" \
    || fail "SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD が YES でない"

echo "== Unity の外部ディスプレイの作り（$DM）"
if [ ! -f "$DM" ]; then
    fail "DisplayManager.mm が見つからない"
else
    has() { grep -Eq "$1" "$DM"; }
    has '\.screen *= *_screen|setScreen:' && SETSCREEN=1 || SETSCREEN=0
    has 'sceneForScreen:' && SCENELOOKUP=1 || SCENELOOKUP=0
    has 'initWithWindowScene' && note "ウィンドウを initWithWindowScene: で作る所がある"
    has 'UISceneAccessory|registerSceneAccessory' && note "シーンのアクセサリ（iOS 27 の外部ディスプレイの新しい出し方）を使う所がある"
    has 'ExternalDisplayNonInteractive|windowExternalDisplay' && note "外部ディスプレイの役割のシーンを扱う所がある"
    has 'UIScreenDidConnectNotification' && note "UIScreen のつながった通知を見ている（仮想の画面が Display.displays に入る）"
    has '\[UIScreen screens\]|UIScreen\.screens' && note "UIScreen.screens を読む（仮想の画面が Display.displays に入る）"
    if [ $SCENELOOKUP = 1 ]; then
        pass "Unity 6 の作り（DisplayConnection の sceneForScreen: でシーンを探す）→ 差し替え部品がそこでアプリのシーンを返して移す（6000.0.85f2・6000.3.27f1 で確認した形）"
    elif [ $SETSCREEN = 1 ]; then
        pass "古い Unity の作り（外部ディスプレイ用のウィンドウに setScreen: で画面を渡す）→ 差し替え部品がアプリのウィンドウへ移す"
    else
        fail "sceneForScreen: も setScreen: も無い → 今の差し替えではウィンドウを移せない。この版の DisplayManager.mm の作りに合わせる必要がある"
    fi
    echo "  （createView の周り）"
    grep -n -A14 'createView:' "$DM" | grep -E 'UIWindow|screen|Scene|View alloc|contentScaleFactor|makeKey|hidden' | head -14 | sed 's/^/    /'
fi

echo "合格 $ok 件、不合格 $ng 件"
[ $ng = 0 ]
