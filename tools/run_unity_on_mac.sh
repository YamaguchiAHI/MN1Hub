#!/bin/bash
# Unity が書き出した iOS の Xcode プロジェクトを「My Mac (Designed for iPad)」にインストールして起動する（docs/UNITY.md）。
#   tools/run_unity_on_mac.sh <書き出した Xcode プロジェクトのフォルダ>
# 先に別のターミナルで中継アプリを起動しておく：tools/mn1bridge.sh --run
#
# 要るもの：Xcode に Apple ID でサインイン済みで、プロジェクトに開発チームが設定してあること（tools/unity_ios.sh build に TEAM=… を付けるか、Xcode で選ぶ）。
# ビルドとインストールは、MN1Hub の「再インストール」と同じ処理で行う。xcodebuild は使わない：xcodebuild と Xcode 本体は証明書の鍵を
# 共有できないことがあり、混ぜて使うと、無料の Apple ID では証明書が作り直されて、ほかのアプリが開けなくなるおそれがある（docs/HUB.md）。
# 新しい証明書が作られるおそれがあるときは、始める前に聞く。
# MN1_FRONT=on を付けると、起動の前に ELF-MN1 の画面を前面にする補助（mn1front）を使う（1 画面の形のときだけ要る）。
set -euo pipefail
cd "$(dirname "$0")/.."
DIR="$(cd "${1:?使い方: tools/run_unity_on_mac.sh <Unity が書き出した Xcode プロジェクトのフォルダ>}" && pwd)"
[ -d "$DIR/Unity-iPhone.xcodeproj" ] || { echo "エラー: $DIR/Unity-iPhone.xcodeproj がありません" >&2; exit 1; }

[ -z "${TEAM:-}" ] || echo "注意: TEAM は使いません。Xcode プロジェクトに設定してある開発チームで署名します" >&2
tools/check_unity_xcode.sh "$DIR" || echo "注意: 点検で不合格がありました（上の ✗）。このまま進めますが、立体に見えないかもしれません" >&2
nc -z 127.0.0.1 47231 2>/dev/null || echo "注意: 中継アプリが起動していません。別のターミナルで tools/mn1bridge.sh --run を実行してください" >&2

# 1. インストールする（動いている MN1Hub を置き換えないよう、別の場所に作ったものを使う）
export MN1HUB_APP="${MN1HUB_APP:-build/MN1Hub-cli.app}"
tools/mn1hub.sh > /dev/null 2>&1 || { echo "エラー: MN1Hub をビルドできませんでした（tools/mn1hub.sh）" >&2; exit 1; }
HUB="$MN1HUB_APP/Contents/MacOS/MN1Hub"
status=0
APP=$("$HUB" --install-project "$DIR") || status=$?
if [ $status = 3 ]; then
    [ -t 0 ] || { echo "インストールを始めませんでした。証明書は変わっていません" >&2; exit 3; }
    read -r -p "続けますか？ [y/N] " answer
    case "$answer" in
    y | Y | yes) ;;
    *) echo "インストールを取りやめました。証明書は変わっていません" >&2; exit 3 ;;
    esac
    status=0
    APP=$("$HUB" --install-project "$DIR" --allow-new-certificate) || status=$?
fi
[ $status = 0 ] && [ -d "$APP" ] || exit 1
echo "インストールしました: $APP"
INFO=$(ls -d "$APP"/Wrapper/*.app/Info.plist | head -1)
BUNDLE_ID=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$INFO" 2>/dev/null || true)
NAME=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$INFO" 2>/dev/null || basename "$APP" .app)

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
        trap 'kill "$FRONT_PID" 2>/dev/null || true' EXIT   # 途中で失敗しても、前面とカーソルを取ったまま残さない
        sleep 2.5
    else
        echo "注意: ELF-MN1 の画面が見つからないので、mn1front は使いません（立体には見えません）" >&2
    fi
fi
# 調べるときは、MN1_UNITY_LOG=all（アプリの Debug.Log を全部システムログへ）や MN1_DEBUG=1（部品の調べる用の記録）を付けて呼ぶと、アプリへ渡す
ENVS=()
[ -n "${MN1_UNITY_LOG:-}" ] && ENVS+=(--env "MN1_UNITY_LOG=$MN1_UNITY_LOG")
[ -n "${MN1_DEBUG:-}" ] && ENVS+=(--env "MN1_DEBUG=$MN1_DEBUG")
open ${ENVS[@]+"${ENVS[@]}"} "$APP"
[ -n "$FRONT_PID" ] && wait "$FRONT_PID" || true
echo "起動しました。ログ：log show --last 2m --predicate 'process == \"$NAME\" AND eventMessage CONTAINS \"MN1\"'"
echo "同じビルドをもう一度起動するだけなら：open \"$APP\"（または MN1Hub から）"
