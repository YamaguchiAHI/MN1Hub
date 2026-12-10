#!/bin/bash
# Unity が書き出した iOS の Xcode プロジェクトを「My Mac (Designed for iPad)」向けに署名してビルドし、
# ELF-MN1 の画面がアクティブな状態で起動する（docs/UNITY.md）。
#   tools/run_unity_on_mac.sh <書き出した Xcode プロジェクトのフォルダ>
# 先に別のターミナルで中継アプリを起動しておく：tools/mn1bridge.sh --run
#
# 要るもの：Xcode に Apple ID でサインイン済み。Team は自動で探す（TEAM=XXXXXXXXXX でも渡せる）。
# MN1_FRONT=on を付けると、起動の前に ELF-MN1 の画面を前面にする補助（mn1front）を使う（1 画面の形のときだけ要る）。
set -euo pipefail
cd "$(dirname "$0")/.."
DIR="$(cd "${1:?使い方: tools/run_unity_on_mac.sh <Unity が書き出した Xcode プロジェクトのフォルダ>}" && pwd)"
PROJECT="$DIR/Unity-iPhone.xcodeproj"
[ -d "$PROJECT" ] || { echo "エラー: $PROJECT がありません" >&2; exit 1; }
export DEVELOPER_DIR="${DEVELOPER_DIR:-/Applications/Xcode.app/Contents/Developer}"
[ -d "$DEVELOPER_DIR" ] || { echo "エラー: Xcode がありません（$DEVELOPER_DIR）" >&2; exit 1; }

tools/check_unity_xcode.sh "$DIR" || echo "注意: 点検で不合格がありました（上の ✗）。このまま進めますが、立体に見えないかもしれません" >&2
nc -z 127.0.0.1 47231 2>/dev/null || echo "注意: 中継アプリが起動していません。別のターミナルで tools/mn1bridge.sh --run を実行してください" >&2

TEAM="${TEAM:-}"
[ -z "$TEAM" ] && [ -f iOS/DEVELOPMENT_TEAM.local ] && TEAM=$(tr -d '[:space:]' < iOS/DEVELOPMENT_TEAM.local)
if [ -z "$TEAM" ]; then
    TEAM=$(security find-certificate -a -c "Apple Development" -p 2>/dev/null \
        | openssl x509 -noout -subject 2>/dev/null | sed -n 's/.*OU *= *\([A-Z0-9]\{10\}\).*/\1/p' | head -1 || true)
fi
[ -n "$TEAM" ] || { echo "エラー: Team が分かりません。Xcode で Unity-iPhone の Signing & Capabilities で Team を選ぶか、TEAM=… で渡してください" >&2; exit 1; }
echo "Team: $TEAM"

DERIVED="$DIR/build/mn1-mac"
xcodebuild -project "$PROJECT" -scheme Unity-iPhone -configuration Debug \
    -destination "platform=macOS,arch=arm64,variant=Designed for iPad" -derivedDataPath "$DERIVED" \
    -allowProvisioningUpdates DEVELOPMENT_TEAM="$TEAM" build -quiet
BUILT=$(find "$DERIVED/Build/Products" -maxdepth 2 -name '*.app' -path '*Debug-iphoneos*' | head -1)
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$BUILT/Info.plist" 2>/dev/null || true)
echo "ビルドしました: $BUILT（$BUNDLE_ID）"

WRAPPER_FILE="$DIR/build/mn1-wrapper.path"

# 1. 入れる：Mac 上の iOS アプリは、Xcode が専用の入れ物（Wrapper）に包んで入れる。一度 Xcode から実行して入れ、すぐ止める。
#    （入れ物の場所は実行のたびに変わるので、動いているプロセスから読んで覚える）
install_with_xcode() {
    pkill -x "$(basename "$BUILT" .app)" 2>/dev/null || true
    open -g -a "$(dirname "$(dirname "$DEVELOPER_DIR")")" "$PROJECT"
    # 同じ名前（Unity-iPhone.xcodeproj）のプロジェクトがほかにも開いていることがあるので、パスで選ぶ
    osascript - "$PROJECT" <<'OSA'
on run argv
    set projectPath to item 1 of argv
    tell application "Xcode"
        set ws to missing value
        repeat 120 times
            repeat with d in workspace documents
                if path of d is projectPath then set ws to d
            end repeat
            if ws is not missing value then
                if loaded of ws then exit repeat
            end if
            delay 0.5
        end repeat
        set active scheme of ws to scheme "Unity-iPhone" of ws
        repeat with d in run destinations of ws
            if name of d starts with "My Mac (Designed for" then set active run destination of ws to d
        end repeat
        stop ws
        delay 1
        run ws
    end tell
end run
OSA
    local name pid=""
    name="$(basename "$BUILT" .app)"
    # Xcode は実行用にもう一度ビルドする（初回は il2cpp の変換で数分かかる）
    echo "Xcode が実行用にビルドして起動するのを待っています（初回は数分）…"
    for _ in $(seq 1 900); do pid=$(pgrep -x "$name" | head -1 || true); [ -n "$pid" ] && break; sleep 1; done
    [ -n "$pid" ] || { echo "エラー: Xcode から起動できませんでした（Xcode の画面を確かめてください）" >&2; exit 1; }
    sleep 3
    # 動いている場所は、起動のたびに macOS が作る一時的な見せ場所（…/X/<ID>/d/Wrapper/<名前>.app）で、終了すると消える。
    # その元（Xcode が入れた …/.XCInstall/<名前>.app）をマウントの一覧から調べて覚える。ここを open すれば、いつでも起動できる
    local shown point source
    shown=$(ps -o comm= -p "$pid" | sed -E 's#(\.app)/.*#\1#')
    point=$(echo "$shown" | sed -E 's#/d/Wrapper/[^/]+\.app$##')
    source=$(mount | sed -n "s# on $point (.*##p" | head -1)
    if [ -n "$source" ] && [ -d "$(dirname "$source")" ]; then
        dirname "$source" > "$WRAPPER_FILE"
    else
        echo "$shown" > "$WRAPPER_FILE"
    fi
    osascript -e 'on run argv' -e 'tell application "Xcode"' -e 'repeat with d in workspace documents' \
        -e 'if path of d is (item 1 of argv) then stop d' -e 'end repeat' -e 'end tell' -e 'end run' "$PROJECT" > /dev/null 2>&1 || true
    sleep 2
    pkill -x "$name" 2>/dev/null || true
    sleep 1
    echo "入れました: $(cat "$WRAPPER_FILE")"
}
install_with_xcode
WRAPPER="$(cat "$WRAPPER_FILE")"
[ -d "$WRAPPER" ] || { echo "エラー: 入れ物が見つかりません：$WRAPPER" >&2; exit 1; }

# 2. 起動する：Xcode を通さずに、入れた場所を直接開く。
#    アプリの中の部品が、立体の映像を ELF-MN1 の専用のウィンドウへ出し、アプリのウィンドウ（設定などの画面）を
#    メインディスプレイに置き、自動で接続する（2 画面。docs/HOW_IT_WORKS.md）。
#    1 枚のウィンドウに重ねる前の形（アプリの環境変数 MN1_STEREO_WINDOW=off）で使うときだけ、MN1_FRONT=on を付ける：
#    mn1front が、起動の前に ELF-MN1 の画面へキーウィンドウを出す。
FRONT_PID=
if [ "${MN1_FRONT:-}" = on ] && [ -n "$BUNDLE_ID" ]; then
    if tools/mn1front.sh --list | grep -q '^ELF-MN1'; then
        tools/mn1front.sh --until "$BUNDLE_ID" --timeout 60 &
        FRONT_PID=$!
        sleep 2.5
    else
        echo "注意: ELF-MN1 の画面が見つからないので、mn1front は使いません（立体には見えません）" >&2
    fi
fi
# 調べるときは、MN1_UNITY_LOG=all（アプリの Debug.Log を全部システムログへ）や MN1_DEBUG=1（部品の調べる用の記録）を付けて呼ぶと、アプリへ渡す
ENVS=()
[ -n "${MN1_UNITY_LOG:-}" ] && ENVS+=(--env "MN1_UNITY_LOG=$MN1_UNITY_LOG")
[ -n "${MN1_DEBUG:-}" ] && ENVS+=(--env "MN1_DEBUG=$MN1_DEBUG")
open ${ENVS[@]+"${ENVS[@]}"} "$WRAPPER"
[ -n "$FRONT_PID" ] && wait "$FRONT_PID" || true
echo "起動しました。ログ：log show --last 2m --predicate 'process == \"$(basename "$BUILT" .app)\" AND eventMessage CONTAINS \"MN1\"'"
echo "同じビルドをもう一度起動するだけなら：open \"$WRAPPER\"（または MN1Hub から）"
