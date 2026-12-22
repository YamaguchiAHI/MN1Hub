#!/bin/bash
# キューブのサンプル（Unity/CubeSample）を、iOS の Xcode プロジェクトまで作る。
#   tools/cube_sample.sh <Unity のプロジェクトを作る場所> <書き出し先>
#   例：SRD_PACKAGE=~/Downloads/srdisplay-unity-plugin_v3.0.0.xxxxx.unitypackage TEAM=XXXXXXXXXX \
#         tools/cube_sample.sh ~/UnityProjects/MN1Cube ~/UnityProjects/MN1Cube-iOS
# することは 4 つ：
#   1. URP のプロジェクトを作り、Sony の unitypackage（自分で入手したもの。SRD_PACKAGE）をインポートし、MN1Bridge を入れる
#   2. Unity/CubeSample/Assets/MN1CubeSample を写す
#   3. シーンを作る（Sony の Prefab を使うので、シーンのファイルは置かずに、その場で作る）
#   4. iOS 向けに書き出して点検する
# 続けて Mac で動かすには：tools/mn1hub.sh --run で開いて書き出し先を追加するか、tools/run_unity_on_mac.sh <書き出し先>
set -euo pipefail
cd "$(dirname "$0")/.."
PROJECT="${1:?使い方: tools/cube_sample.sh <Unity のプロジェクトを作る場所> <書き出し先>}"
OUT="${2:?書き出し先を指定してください}"
# サンプルと関係の無いプロジェクトには入れない（アプリの名前やバンドル ID、入力の設定も変えるため）
if [ -d "$PROJECT/ProjectSettings" ] && [ ! -d "$PROJECT/Assets/MN1CubeSample" ]; then
    echo "エラー: $PROJECT は既にある別のプロジェクトです。サンプルは新しい場所に作ってください（設定を書き換えるため）" >&2
    exit 1
fi
# 途中で失敗しても、同じ場所でやり直せるように、ここで新しく作ったプロジェクトには印（サンプルのフォルダ）を付ける
[ -d "$PROJECT/ProjectSettings" ] || trap '[ ! -d "$PROJECT/ProjectSettings" ] || mkdir -p "$PROJECT/Assets/MN1CubeSample"' EXIT
tools/unity_ios.sh create "$PROJECT"
mkdir -p "$PROJECT/Assets"
# 前に作ったサンプルは、書き換えられているかもしれないので、作り直す前に、プロジェクトの中（Assets の外）へ写しを残す
if [ -n "$(ls -A "$PROJECT/Assets/MN1CubeSample" 2>/dev/null)" ]; then
    backup="$PROJECT/MN1CubeSample-backup/$(date +%Y%m%d-%H%M%S)"
    mkdir -p "$backup"
    cp -R "$PROJECT/Assets/MN1CubeSample" "$backup/"
    echo "前のサンプルの写しを残しました: $backup/MN1CubeSample"
fi
rm -rf "$PROJECT/Assets/MN1CubeSample/Scripts" "$PROJECT/Assets/MN1CubeSample/Editor"
mkdir -p "$PROJECT/Assets/MN1CubeSample"
cp -R Unity/CubeSample/Assets/MN1CubeSample/Scripts Unity/CubeSample/Assets/MN1CubeSample/Editor "$PROJECT/Assets/MN1CubeSample/"
tools/unity_ios.sh exec "$PROJECT" MN1CubeSample.Editor.Setup.CreateScene
[ -f "$PROJECT/Assets/MN1CubeSample/Cube.unity" ] || { echo "エラー: シーンを作れませんでした（build/unity-exec.log）" >&2; exit 1; }
MN1_SCENE=Assets/MN1CubeSample/Cube.unity PRODUCT_NAME="${PRODUCT_NAME:-MN1Cube}" BUNDLE_ID="${BUNDLE_ID:-local.mn1bridge.mn1cube}" \
    tools/unity_ios.sh build "$PROJECT" "$OUT"
