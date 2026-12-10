#!/bin/bash
# Unity のプロジェクトに、Mac で ELF-MN1 に出すための部品（MN1Bridge）を入れる（docs/UNITY.md）。
#   tools/install_unity_plugin.sh <Unity のプロジェクトのフォルダ>
# 入れるもの：Assets/MN1Bridge/（EA の差し替え部品とビルド後の設定）、Assets/StreamingAssets/MN1Accessory.json（無ければ）
# Sony のプラグイン（Assets/SRDisplayUnityPlugin）には触れない。何度実行してもよい（MN1Bridge を最新にする）。
set -euo pipefail
cd "$(dirname "$0")/.."
PROJECT="${1:?使い方: tools/install_unity_plugin.sh <Unity のプロジェクトのフォルダ>}"
[ -d "$PROJECT/Assets" ] && [ -d "$PROJECT/ProjectSettings" ] || { echo "エラー: Unity のプロジェクトではありません（Assets と ProjectSettings が無い）: $PROJECT" >&2; exit 1; }
if [ ! -f "$PROJECT/Assets/SRDisplayUnityPlugin/Plugins/iOS/libsmall_srd_runtime.a" ]; then
    echo "注意: Sony のプラグイン（srdisplay-unity-plugin の unitypackage）がまだ入っていないようです。先に Unity でインポートしてください" >&2
fi
DEST="$PROJECT/Assets/MN1Bridge"
mkdir -p "$DEST/Editor" "$DEST/Runtime" "$DEST/Plugins/iOS"
cp Unity/MN1Bridge/Editor/*.cs "$DEST/Editor/"
cp Unity/MN1Bridge/Runtime/*.cs "$DEST/Runtime/"   # MN1AutoConnect：Mac で起動したら ELF-MN1 へ自動で接続する
cp Unity/MN1Bridge/Plugins/iOS/MN1EABridge.m.meta Unity/MN1Bridge/Plugins/iOS/MN1EABridge.h.meta "$DEST/Plugins/iOS/"
cp iOS/EABridge/MN1EABridge.m iOS/EABridge/MN1EABridge.h "$DEST/Plugins/iOS/"
# Unity のアプリ専用：Mac で、キーボードの「押した／離した」をそのまま Unity に渡す（Unity の中の関数を直接呼ぶので、Unity のビルドにだけ入れる）
cp Unity/MN1Bridge/Plugins/iOS/MN1UnityKeyboard.mm Unity/MN1Bridge/Plugins/iOS/MN1UnityKeyboard.mm.meta "$DEST/Plugins/iOS/"
echo "入れました: $DEST"

STREAMING="$PROJECT/Assets/StreamingAssets"
mkdir -p "$STREAMING"
if [ ! -f "$STREAMING/MN1Accessory.json" ]; then
    cp iOS/EABridge/MN1Accessory.json "$STREAMING/"
    echo "名乗りの設定ファイル（仮の値）を置きました: $STREAMING/MN1Accessory.json"
fi
if [ -f iOS/EABridge/MN1Accessory.local.json ] && [ ! -f "$STREAMING/MN1Accessory.local.json" ]; then
    cp iOS/EABridge/MN1Accessory.local.json "$STREAMING/"
    echo "本物の名乗り（MN1Accessory.local.json）も置きました。シリアル番号を含むので、このプロジェクトを共有するときは外してください"
fi
echo "次：Unity で Build Settings を iOS にして Build → tools/check_unity_xcode.sh <書き出した Xcode プロジェクトのフォルダ>"
