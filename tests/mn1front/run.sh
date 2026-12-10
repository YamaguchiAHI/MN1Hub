#!/bin/bash
# mn1front（ELF-MN1 の画面を前面にして iOS アプリを起動させる補助）のテスト。ELF-MN1 は使わない。
# ELF-MN1 の代わりに、つながっている別の画面（MN1FRONT_SCREEN）に数秒だけ黒い全画面のウィンドウを出す。
#   tests/mn1front/run.sh
set -uo pipefail
cd "$(dirname "$0")/../.."
tools/mn1front.sh > /dev/null || { echo "  ✗ mn1front をビルドできない"; exit 1; }
B=build/mn1front
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
swiftc -O tests/mn1front/windows.swift -o "$W/windows" 2>/dev/null || { echo "  ✗ windows.swift をビルドできない"; exit 1; }
ok=0; ng=0
pass() { echo "✓ $1"; ok=$((ok + 1)); }
fail() { echo "  ✗ $1"; ng=$((ng + 1)); }

LIST=$("$B" --list); echo "$LIST" | sed 's/^/    /'
[ -n "$LIST" ] && pass "--list で画面の一覧が出る" || fail "--list で何も出ない"
if echo "$LIST" | grep -q '^ELF-MN1'; then
    echo "  - ELF-MN1 がつながっているので、「見つからない」の確かめは飛ばします"
else
    "$B" --until com.apple.finder --timeout 2 2> "$W/none.log"; rc=$?
    [ $rc = 1 ] && grep -q 'ELF-MN1 の画面が見つかりません' "$W/none.log" && pass "ELF-MN1 が無いと、ウィンドウを出さずに 1 で終わる" || fail "ELF-MN1 が無いときの終わり方が違う（$rc）"
fi
MN1FRONT_SCREEN=__no_such_screen__ "$B" --until com.apple.finder --timeout 2 2> /dev/null; rc=$?
[ $rc = 1 ] && pass "指定の画面が無いと、ほかの画面に逃げずに 1 で終わる" || fail "指定の画面が無いときに $rc で終わった"

# 試験に使う画面：ELF-MN1 でない最初の画面（名前と、ポイントでの位置・大きさ）
read -r NAME X Y WPT HPT < <(swift -e '
import AppKit
let main = NSScreen.screens[0].frame
for s in NSScreen.screens where !s.localizedName.localizedCaseInsensitiveContains("SR Display") && !s.localizedName.localizedCaseInsensitiveContains("ELF-MN") {
    let f = s.frame
    // CGWindow の座標（左上が原点）に直す
    print(s.localizedName.replacingOccurrences(of: " ", with: "\u{1}"), Int(f.minX), Int(main.maxY - f.maxY), Int(f.width), Int(f.height)); break
}' 2>/dev/null)
NAME=${NAME//$'\x01'/ }
[ -n "${NAME:-}" ] || { echo "  - ELF-MN1 でない画面が無いので、ウィンドウの確かめは飛ばします"; echo "合格 $ok 件、不合格 $ng 件"; [ $ng = 0 ]; exit; }
echo "  - 試験に使う画面：$NAME（${WPT}×${HPT} pt、左上 $X,$Y）"

# 起動済みのアプリ（Finder）を待たせる：すぐ「起動した」と分かり、3 秒後に消える
start=$(date +%s)
MN1FRONT_SCREEN="$NAME" "$B" --until com.apple.finder --timeout 20 2> "$W/found.log" & pid=$!
sleep 1.5
"$W/windows" $pid > "$W/win.txt"
wait $pid; rc=$?; took=$(( $(date +%s) - start ))
[ $rc = 0 ] && pass "待つアプリが起動済みなら 0 で終わる（${took} 秒）" || { fail "待つアプリが起動済みなのに $rc で終わった"; sed 's/^/    /' "$W/found.log"; }
[ "$took" -ge 3 ] && [ "$took" -le 8 ] && pass "起動を見てから 3 秒ほどで消える" || fail "消えるまで ${took} 秒かかった"
if grep -q '^locked' "$W/win.txt"; then
    # ロック画面の上では、ウィンドウが画面の中央に縮めて見える。中央にあって、縦横の比が画面と同じかだけ見る
    read -r wx wy ww wh < <(grep -v '^locked' "$W/win.txt" | head -1)
    if [ -n "${ww:-}" ] && [ $(( wx * 2 + ww )) = $(( X * 2 + WPT )) ] && [ $(( ww * HPT )) = $(( wh * WPT )) ]; then
        pass "黒いウィンドウを出していた（画面がロック中なので、中央・縦横の比だけ確かめた：${ww}×${wh}）"
    else
        fail "ウィンドウが画面と合わない（ロック中）"; sed 's/^/    /' "$W/win.txt"
    fi
    echo "  - 画面がロック中です。画面いっぱいかどうかは、ロックを解いてからもう一度走らせると確かめられます"
else
    grep -q "^$X $Y $WPT $HPT\$" "$W/win.txt" && pass "その画面いっぱいに黒いウィンドウを出していた" || { fail "ウィンドウの位置・大きさが画面と違う"; sed 's/^/    /' "$W/win.txt"; }
fi
kill -0 $pid 2>/dev/null && fail "終わった後もプロセスが残っている" || pass "終わった後にウィンドウもプロセスも残らない"

# 起動しないアプリを待たせる：時間切れで 1 で終わる
start=$(date +%s)
MN1FRONT_SCREEN="$NAME" "$B" --until jp.example.never --timeout 2 2> "$W/timeout.log"; rc=$?; took=$(( $(date +%s) - start ))
[ $rc = 1 ] && grep -q '起動しないので終わります' "$W/timeout.log" && [ "$took" -le 5 ] && pass "待つアプリが起動しなければ、時間切れで 1 で終わる（${took} 秒）" || fail "時間切れの終わり方が違う（$rc、${took} 秒）"
echo "合格 $ok 件、不合格 $ng 件"
[ $ng = 0 ]
