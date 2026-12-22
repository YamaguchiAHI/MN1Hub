#!/bin/bash
# Unity をコマンドだけで動かして、ELF-MN1 用の iOS の Xcode プロジェクトを作る（docs/UNITY.md「コマンドだけで進める」）。
#
#   tools/unity_ios.sh doctor                      Unity CLI・エディター・サインイン・ライセンスの状態
#   tools/unity_ios.sh create <プロジェクトのフォルダ>   URP のプロジェクトを作り、Sony のプラグインと MN1Bridge を入れる
#   tools/unity_ios.sh build <プロジェクト> <書き出し先>  iOS の Xcode プロジェクトを書き出し、tools/check_unity_xcode.sh で点検
#
# 環境変数：UNITY_VERSION（既定 6000.3.27f1）、SRD_PACKAGE（Sony の unitypackage）、TEAM（署名の Team ID）、
#          MN1_SCENES（複数のシーンをカンマ区切りで）、PRODUCT_NAME（アプリの名前）、
#          MN1_SCENE（書き出すシーン。既定は Sony のモバイル用サンプル 1_SimpleSample）、BUNDLE_ID
# エディターをバッチモードで動かすには、Unity のアカウントでサインインし、ライセンスを有効にしてある必要がある
# （サインインと利用条件への同意は、利用者が自分で行う：unity auth login → unity license activate）。
set -euo pipefail
cd "$(dirname "$0")/.."
ROOT="$PWD"
UNITY_CLI="${UNITY_CLI:-$(command -v unity || echo "$HOME/.unity/bin/unity")}"
UNITY_VERSION="${UNITY_VERSION:-6000.3.27f1}"
SRD_PACKAGE="${SRD_PACKAGE:-}"   # Sony の unitypackage（各自で入手したもの）
export UNITY_NO_BANNER=1 UNITY_NO_PAGER=1

editor_bin() {
    local dir
    dir=$("$UNITY_CLI" editors path "$UNITY_VERSION" 2>/dev/null | tail -1 | awk -F'\t' '{print $NF}') || true
    [ -n "$dir" ] && [ -x "$dir/Unity.app/Contents/MacOS/Unity" ] && { echo "$dir/Unity.app/Contents/MacOS/Unity"; return; }
    [ -x "/Applications/Unity/Hub/Editor/$UNITY_VERSION/Unity.app/Contents/MacOS/Unity" ] \
        && { echo "/Applications/Unity/Hub/Editor/$UNITY_VERSION/Unity.app/Contents/MacOS/Unity"; return; }
    echo "エラー: Unity $UNITY_VERSION が見つかりません（unity install $UNITY_VERSION -a arm64 -m ios）" >&2
    exit 1
}

# エディターをバッチモードで動かす。ログは build/unity-<名前>.log
batch() {
    local name="$1"; shift
    mkdir -p "$ROOT/build"
    local log="$ROOT/build/unity-$name.log"
    echo "Unity（バッチモード）：$name … ログ $log"
    if ! "$(editor_bin)" -batchmode -quit -logFile "$log" "$@"; then
        echo "エラー: Unity が失敗しました。ログの最後：" >&2
        grep -E 'error|Error|License|license|Exception' "$log" | tail -15 >&2 || tail -20 "$log" >&2
        exit 1
    fi
}

case "${1:-}" in
doctor)
    echo "Unity CLI: $("$UNITY_CLI" --version 2>/dev/null | tail -1)（$UNITY_CLI）"
    echo "エディター: $(editor_bin 2>&1)"
    "$UNITY_CLI" editors -i 2>/dev/null | sed 's/^/  /' || true
    echo "サインイン:"; "$UNITY_CLI" auth status 2>&1 | sed 's/^/  /' || true
    echo "ライセンス:"; "$UNITY_CLI" license status 2>&1 | sed 's/^/  /' || true
    echo "Sony の unitypackage: $([ -f "$SRD_PACKAGE" ] && echo "あり（$SRD_PACKAGE）" || echo "無し（SRD_PACKAGE で指定）")"
    echo "Xcode: $(DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer xcodebuild -version 2>/dev/null | head -1 || echo 無し)"
    # My Mac で動かすには、開発用の署名が要る（Xcode → 設定 → Apple Accounts で Apple ID を足すと作られる。無料のアカウントでよい）
    # find-identity -v は、取り消された証明書も「有効」に数えるので、印（CSSMERR_…）の付いたものを除く
    n=$(security find-identity -v -p codesigning 2>/dev/null | grep 'Apple Development' | grep -vc 'CSSMERR_' || true)
    echo "開発用の署名: $([ "$n" -gt 0 ] && echo "あり（$n 個）" || echo "無し（Xcode → 設定 → Apple Accounts で Apple ID を足す。tools/run_unity_on_mac.sh に要る）")"
    lock=$(swift -e 'import CoreGraphics; print(((CGSessionCopyCurrentDictionary() as? [String: Any])?["CGSSessionScreenIsLocked"] as? Bool) == true)' 2>/dev/null || true)
    [ "$lock" = true ] && echo "画面: ロック中（Mac で iOS アプリを起動して確かめるのは、ロックを解いてから）"
    ;;
create)
    PROJECT="${2:?使い方: tools/unity_ios.sh create <プロジェクトのフォルダ>}"
    [ -f "$SRD_PACKAGE" ] || { echo "エラー: Sony の unitypackage がありません：$SRD_PACKAGE（SRD_PACKAGE で指定）" >&2; exit 1; }
    if [ ! -d "$PROJECT/ProjectSettings" ]; then
        mkdir -p "$(dirname "$PROJECT")"
        PROJECT="$(cd "$(dirname "$PROJECT")" && pwd)/$(basename "$PROJECT")"
        # エディターに付いている URP のテンプレート（com.unity.template.urp-blank）から、エディター自身に作らせる。
        # Unity CLI 1.0.1 の projects create は、「done」と表示してもフォルダを作らないことがあった。
        BIN="$(editor_bin)"
        TEMPLATE=$(ls "$(dirname "$(dirname "$BIN")")"/Resources/PackageManager/ProjectTemplates/com.unity.template.3d-cross-platform-*.tgz 2>/dev/null | tail -1 || true)
        if [ -n "$TEMPLATE" ] && tar -xzOf "$TEMPLATE" package/package.json 2>/dev/null | grep -q '"com.unity.template.urp-blank"'; then
            batch create -createProject "$PROJECT" -cloneFromTemplate "$TEMPLATE"
        else
            "$UNITY_CLI" projects create "$(basename "$PROJECT")" --output-dir "$(dirname "$PROJECT")" \
                --editor-version "$UNITY_VERSION" --template 3d --bare --no-cloud -a arm64 --non-interactive
        fi
        [ -d "$PROJECT/ProjectSettings" ] || { echo "エラー: プロジェクトができませんでした：$PROJECT" >&2; exit 1; }
    fi
    PROJECT="$(cd "$PROJECT" && pwd)"
    if [ ! -f "$PROJECT/Assets/SRDisplayUnityPlugin/Plugins/iOS/libsmall_srd_runtime.a" ]; then
        # Sony の unitypackage をそのままインポートする（中身には手を入れない）
        batch import -projectPath "$PROJECT" -buildTarget iOS -importPackage "$SRD_PACKAGE"
    fi
    # Sony のサンプルの UI は TextMeshPro。その基本素材（Unity 付属の TMP Essential Resources）が無いとボタンの文字が出ない（2026-11-22）
    if [ ! -d "$PROJECT/Assets/TextMesh Pro" ]; then
        TMP_PKG=$(ls "$PROJECT"/Library/PackageCache/com.unity.ugui@*/"Package Resources/TMP Essential Resources.unitypackage" 2>/dev/null | head -1 || true)
        if [ -n "$TMP_PKG" ]; then
            batch tmp -projectPath "$PROJECT" -buildTarget iOS -importPackage "$TMP_PKG"
        else
            echo "注意: TMP Essential Resources が見つかりません。Unity で Window → TextMeshPro → Import TMP Essential Resources を実行してください" >&2
        fi
    fi
    # Sony のサンプルは UnityEngine.Input（古い入力）を使う。Unity 6 の URP テンプレートは Input System だけなので、
    # そのままだと毎フレーム InvalidOperationException が出る（2026-11-22）。Active Input Handling を Both（2）にする
    if grep -q '^  activeInputHandler: [01]$' "$PROJECT/ProjectSettings/ProjectSettings.asset"; then
        sed -i '' 's/^  activeInputHandler: [01]$/  activeInputHandler: 2/' "$PROJECT/ProjectSettings/ProjectSettings.asset"
        echo "Player Settings の Active Input Handling を Both に変えました（Sony のサンプルに必要）"
    fi
    tools/install_unity_plugin.sh "$PROJECT"
    echo "できました：$PROJECT（次：tools/unity_ios.sh build $PROJECT <書き出し先>）"
    ;;
build)
    PROJECT="$(cd "${2:?使い方: tools/unity_ios.sh build <プロジェクト> <書き出し先>}" && pwd)"
    OUT="${3:?書き出し先を指定してください}"
    mkdir -p "$(dirname "$OUT")"
    OUT="$(cd "$(dirname "$OUT")" && pwd)/$(basename "$OUT")"
    tools/install_unity_plugin.sh "$PROJECT" > /dev/null   # MN1Bridge を最新にする
    args=(-projectPath "$PROJECT" -buildTarget iOS -executeMethod MN1Bridge.Editor.MN1BridgeCLI.BuildIOS -mn1Out "$OUT")
    [ -n "${MN1_SCENE:-}" ] && args+=(-mn1Scene "$MN1_SCENE")
    [ -n "${MN1_SCENES:-}" ] && args+=(-mn1Scenes "$MN1_SCENES")          # 複数のシーン（カンマ区切り、最初から始まる）
    [ -n "${PRODUCT_NAME:-}" ] && args+=(-mn1ProductName "$PRODUCT_NAME")  # アプリの名前を変えるとき
    [ -n "${TEAM:-}" ] && args+=(-mn1Team "$TEAM")
    [ -n "${BUNDLE_ID:-}" ] && args+=(-mn1BundleId "$BUNDLE_ID")
    batch build "${args[@]}"
    echo "書き出しました：$OUT"
    tools/check_unity_xcode.sh "$OUT"
    ;;
exec)
    # エディターの中のメソッドを 1 つ呼ぶ：tools/unity_ios.sh exec <プロジェクト> <型.メソッド>
    PROJECT="$(cd "${2:?使い方: tools/unity_ios.sh exec <プロジェクト> <型.メソッド>}" && pwd)"
    batch exec -projectPath "$PROJECT" -buildTarget iOS -executeMethod "${3:?メソッドを指定してください}"
    ;;
*)
    sed -n '2,13p' "$0" | sed 's/^# \{0,1\}//'
    exit 2
    ;;
esac
