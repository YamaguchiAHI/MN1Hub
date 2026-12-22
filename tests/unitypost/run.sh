#!/bin/bash
# Unity 用の部品（Unity/MN1Bridge/Editor/*.cs）のテスト。Unity のサインインもライセンスも要らない。
# 1. Unity に付いている C# のコンパイラで、iOS 向けとそれ以外の両方でコンパイルが通るか
# 2. ビルド後の処理の Xcode 部分を、Unity に入っている iOS の雛形（Trampoline）の写しに当てて、
#    Info.plist の 3 つの設定と Mac で動かす設定が入るか、2 回当てても壊れないか、Xcode が読めるか
#   UNITY_VERSION=6000.3.27f1 tests/unitypost/run.sh
set -uo pipefail
cd "$(dirname "$0")/../.."
V="${UNITY_VERSION:-6000.3.27f1}"
E="/Applications/Unity/Hub/Editor/$V"
U="$E/Unity.app/Contents"
# Unity 6000.3 では、コンパイラと参照の置き場所が Contents/Resources/Scripting の下に移った
[ -d "$U/Resources/Scripting/NetCoreRuntime" ] && U="$U/Resources/Scripting"
XCODE_DLL="$E/PlaybackEngines/iOSSupport/UnityEditor.iOS.Extensions.Xcode.dll"
T="$E/PlaybackEngines/iOSSupport/Trampoline"
[ -x "$U/NetCoreRuntime/dotnet" ] && [ -f "$XCODE_DLL" ] || { echo "Unity $V（iOS Build Support 付き）がありません。飛ばします"; exit 0; }
DOTNET="$U/NetCoreRuntime/dotnet"; CSC="$U/DotNetSdkRoslyn/csc.dll"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
ok=0; ng=0
pass() { echo "✓ $1"; ok=$((ok + 1)); }
fail() { echo "  ✗ $1"; ng=$((ng + 1)); }

REFS=()
for f in "$U"/Managed/UnityEngine/*.dll; do REFS+=("-r:$f"); done
REFS+=("-r:$U/NetStandard/ref/2.1.0/netstandard.dll" "-r:$XCODE_DLL")
csc() { "$DOTNET" "$CSC" -nologo -noconfig -nostdlib -langversion:9.0 -nowarn:1701,1702 "$@"; }

echo "== コンパイル（Unity $V の C# コンパイラ）"
for defs in "UNITY_EDITOR;UNITY_IOS" "UNITY_EDITOR"; do
    mkdir -p "$W/$defs"
    if out=$(csc -target:library -define:"$defs" -out:"$W/$defs/MN1Bridge.Editor.dll" "${REFS[@]}" Unity/MN1Bridge/Editor/*.cs 2>&1); then
        [ -z "$out" ] && pass "$defs：エラーも警告も無し" || { pass "$defs：通った（警告あり）"; echo "$out" | sed 's/^/    /'; }
    else
        fail "$defs：コンパイルできない"; echo "$out" | sed 's/^/    /'
    fi
done
DLL="$W/UNITY_EDITOR;UNITY_IOS/MN1Bridge.Editor.dll"

echo "== ビルド後の処理（Xcode の部分）を Unity の iOS の雛形の写しに当てる"
P="$W/export"; mkdir -p "$P/Classes/Unity"
cp "$T/Info.plist" "$P/"; cp -R "$T/Unity-iPhone.xcodeproj" "$P/"; cp "$T/Classes/Unity/DisplayManager.mm" "$P/Classes/Unity/"
csc -target:exe -r:"$U/NetStandard/ref/2.1.0/netstandard.dll" -out:"$W/Harness.dll" tests/unitypost/Harness.cs > "$W/harness.log" 2>&1 || { fail "試験用の小さなプログラムをコンパイルできない"; cat "$W/harness.log"; }
RT=$(ls "$(dirname "$DOTNET")/shared/Microsoft.NETCore.App/")
printf '{"runtimeOptions":{"tfm":"net6.0","framework":{"name":"Microsoft.NETCore.App","version":"%s"}}}' "$RT" > "$W/Harness.runtimeconfig.json"
cp "$XCODE_DLL" "$W/"
apply() { (cd "$W" && "$DOTNET" Harness.dll "$DLL" "$P"); }
for round in 1 2; do
    if apply > "$W/apply.log" 2>&1; then pass "$round 回目：例外なく終わった"; else fail "$round 回目：失敗"; sed 's/^/    /' "$W/apply.log"; fi
done
for key in UIRequiresFullScreen UISupportsTrueScreenSizeOnMac UILaunchToFullScreenByDefaultOnMac; do
    [ "$(/usr/libexec/PlistBuddy -c "Print :$key" "$P/Info.plist" 2>/dev/null)" = true ] && pass "Info.plist：$key = YES" || fail "Info.plist：$key が YES でない"
done
/usr/libexec/PlistBuddy -c "Print :UIApplicationSceneManifest" "$P/Info.plist" > /dev/null 2>&1 && pass "Info.plist：雛形のシーンの設定が残っている" || fail "Info.plist：シーンの設定が消えた"
PBX="$P/Unity-iPhone.xcodeproj/project.pbxproj"
n=$(grep -c 'SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD = YES' "$PBX")
# アプリのターゲット（Unity-iPhone）の Debug・Release・ReleaseForProfiling・ReleaseForRunning に 1 つずつ。2 回当てても増えない
[ "$n" -ge 1 ] && pass "Xcode：SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD = YES が $n 個（アプリのターゲットの各構成）" || fail "Xcode：SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD が無い"
apply > /dev/null 2>&1
[ "$n" -ge 1 ] && [ "$(grep -c 'SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD = YES' "$PBX")" = "$n" ] && pass "3 回当てても数が変わらない" || fail "当てるたびに増える"
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
# 場所を指定しないと、実行のたびに ~/Library/Developer/Xcode/DerivedData に空のフォルダが増える（指定には -scheme が要る）
if xcodebuild -list -scheme Unity-iPhone -derivedDataPath "$W/DerivedData" -project "$P/Unity-iPhone.xcodeproj" > "$W/list.log" 2>&1; then
    grep -q 'Unity-iPhone' "$W/list.log" && pass "Xcode が書き換えた後のプロジェクトを読める（xcodebuild -list）" || fail "xcodebuild -list にターゲットが出ない"
else
    fail "Xcode が書き換えた後のプロジェクトを読めない"; sed 's/^/    /' "$W/list.log" | head
fi
echo "== 点検の道具（tools/check_unity_xcode.sh）：この部品が入れる項目だけ見る"
CHK=$(tools/check_unity_xcode.sh "$P" 2>&1)
for item in "UIRequiresFullScreen = YES" "UISupportsTrueScreenSizeOnMac = YES" "UILaunchToFullScreenByDefaultOnMac = YES" "シーンの設定" "Mac（Designed for iPad）で動かせる設定" "Unity 6 の作り"; do
    echo "$CHK" | grep -q "^✓ .*$item" && pass "点検：$item" || fail "点検：$item が合格にならない"
done
echo "== 部品をプロジェクトに入れる（tools/install_unity_plugin.sh）"
Q="$W/proj"; mkdir -p "$Q/Assets/SRDisplayUnityPlugin/Plugins/iOS" "$Q/ProjectSettings"
echo sony > "$Q/Assets/SRDisplayUnityPlugin/Plugins/iOS/libsmall_srd_runtime.a"   # 置き物（中身は無関係な 1 行）
before=$(cd "$Q/Assets/SRDisplayUnityPlugin" && find . -type f -exec shasum {} + | sort)
for round in 1 2; do tools/install_unity_plugin.sh "$Q" > "$W/install.log" 2>&1 || { fail "$round 回目に失敗"; sed 's/^/    /' "$W/install.log"; }; done
for f in Editor/MN1BridgeBuildProcessor.cs Editor/MN1BridgeCLI.cs Plugins/iOS/MN1EABridge.m Plugins/iOS/MN1EABridge.h Plugins/iOS/MN1EABridge.m.meta Plugins/iOS/MN1EABridge.h.meta; do
    [ -f "$Q/Assets/MN1Bridge/$f" ] && pass "Assets/MN1Bridge/$f がある" || fail "Assets/MN1Bridge/$f が無い"
done
[ -f "$Q/Assets/StreamingAssets/MN1Accessory.json" ] && pass "StreamingAssets に名乗りの設定ファイル" || fail "StreamingAssets に MN1Accessory.json が無い"
[ "$(cd "$Q/Assets/SRDisplayUnityPlugin" && find . -type f -exec shasum {} + | sort)" = "$before" ] && pass "Sony のプラグインのフォルダは変わらない（2 回入れても）" || fail "Sony のプラグインのフォルダが変わった"
grep -q 'fobjc-arc' "$Q/Assets/MN1Bridge/Plugins/iOS/MN1EABridge.m.meta" && pass ".meta に -fobjc-arc" || fail ".meta に -fobjc-arc が無い"
echo "合格 $ok 件、不合格 $ng 件"
[ $ng = 0 ]
