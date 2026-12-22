#!/bin/bash
# MN1Hub の土台のテスト（画面なし。実機も Xcode も使わない）：登録、入っている場所・差し替え部品・署名の期限の調べ方。
#   tests/hub/run.sh
set -uo pipefail
cd "$(dirname "$0")/../.."
# 動いているハブ（build/MN1Hub.app）を置き換えないよう、テスト用は別の場所に作る
export MN1HUB_APP=build/MN1Hub-test.app
tools/mn1hub.sh > /dev/null 2>&1 || { echo "  ✗ MN1Hub をビルドできない"; echo "合格 0 件、不合格 1 件"; exit 1; }
H="$MN1HUB_APP/Contents/MacOS/MN1Hub"
W=$(mktemp -d); trap 'rm -rf "$W"' EXIT
export MN1HUB_DIR="$W/hub"
export MN1HUB_DERIVED_DATA="$W/DerivedData"   # Xcode のビルドの置き場所も、テスト用の場所にする（本物は見ない）
ok=0; ng=0
pass() { echo "✓ $1"; ok=$((ok + 1)); }
fail() { echo "  ✗ $1"; ng=$((ng + 1)); }

out=$("$H" --check 2>&1); rc=$?
[ $rc = 0 ] && echo "$out" | grep -q '登録済みのアプリ：0 個' && pass "登録が無いとき、0 個と表示する" || fail "--check の表示が違う（$rc）"

# 自動の再インストール：初期状態はオフ。利用者がオンにした設定だけを読む
echo "$out" | grep -q '自動の再インストール：オフ' && pass "自動の再インストールは、初期状態でオフ" || fail "自動の再インストールが、初期状態でオフでない"
mkdir -p "$MN1HUB_DIR"
echo '{"automaticReinstall":true}' > "$MN1HUB_DIR/settings.json"
"$H" --check 2>&1 | grep -q '自動の再インストール：オン' && pass "オンにした設定を読む" || fail "オンにした設定を読めない"
echo '{"automaticReinstall":' > "$MN1HUB_DIR/settings.json"
"$H" --check 2>&1 | grep -q '自動の再インストール：オフ' && pass "設定のファイルが壊れていたら、オフにする" || fail "壊れた設定でオンになる"
rm "$MN1HUB_DIR/settings.json"

# Xcode プロジェクトのフォルダ（中身は空の .xcodeproj）
mkdir -p "$W/Game-iOS/Unity-iPhone.xcodeproj"
"$H" --add "$W/Game-iOS" > /dev/null 2>&1 && pass "Xcode プロジェクトのフォルダを登録できる" || fail "フォルダを登録できない"
"$H" --add "$W/Game-iOS" > /dev/null 2>&1 && fail "同じものを 2 度登録できてしまう" || pass "同じものは 2 度登録しない"
mkdir -p "$W/Empty"
"$H" --add "$W/Empty" > /dev/null 2>&1 && fail ".xcodeproj の無いフォルダを登録できてしまう" || pass ".xcodeproj の無いフォルダは断る"
out=$("$H" --check 2>&1)
echo "$out" | grep -q 'Game-iOS［Xcode プロジェクト］' && echo "$out" | grep -q '未インストール' && pass "インストールしていないプロジェクトは「未インストール」" || fail "入っていないときの表示が違う"

# Xcode がインストールした場所を、DerivedData から見つける（プロジェクトの場所で見分ける）
make_derived() {  # フォルダの名前、プロジェクトの場所、アプリの名前、バンドル ID
    local d="$MN1HUB_DERIVED_DATA/$1" inner
    inner="$d/Build/Products/ReleaseForRunning-iphoneos/.XCInstall/$3.app/Wrapper/$3.app"
    mkdir -p "$inner"
    cat > "$d/info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>WorkspacePath</key><string>$2</string>
</dict></plist>
PLIST
    cat > "$inner/Info.plist" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>$4</string>
<key>CFBundleName</key><string>$3</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
</dict></plist>
PLIST
}
mkdir -p "$MN1HUB_DERIVED_DATA/ModuleCache.noindex"
make_derived Unity-iPhone-other "$W/Other-iOS/Unity-iPhone.xcodeproj" Other com.example.other
out=$("$H" --check 2>&1)
echo "$out" | grep -q 'インストール先：未インストール' && pass "同じ名前の別のプロジェクトのビルドは、自分のものと取り違えない" || fail "別のプロジェクトのビルドを、自分のものとして扱っている"
make_derived Unity-iPhone-game "$W/Game-iOS/Unity-iPhone.xcodeproj" Game com.example.game
out=$("$H" --check 2>&1)
echo "$out" | grep -q 'インストール先：.*/Unity-iPhone-game/Build/Products/ReleaseForRunning-iphoneos/.XCInstall/Game.app' \
    && pass "Xcode がインストールした場所を見つける" || { fail "インストールした場所が見つからない"; echo "$out" | sed 's/^/    /'; }

# 入れてあるアプリ（App Store から入れた iOS アプリと同じ形：Wrapper と WrappedBundle）
A="$W/Apps/Demo.app"; mkdir -p "$A/Wrapper/Demo.app/Data/Raw"
ln -s Wrapper/Demo.app "$A/WrappedBundle"
cat > "$A/Wrapper/Demo.app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.demo</string>
<key>CFBundleDisplayName</key><string>デモ</string>
<key>CFBundleSupportedPlatforms</key><array><string>iPhoneOS</string></array>
</dict></plist>
PLIST
"$H" --add "$A" > /dev/null 2>&1 && pass "入れてあるアプリ（Wrapper の形）を登録できる" || fail "入れてあるアプリを登録できない"
out=$("$H" --check 2>&1)
echo "$out" | grep -q 'デモ［インストール済みのアプリ］com.example.demo' && pass "名前とバンドル ID を読める" || { fail "名前かバンドル ID が違う"; echo "$out" | sed 's/^/    /'; }
echo "$out" | grep -A3 'デモ' | grep -q 'MN1Bridge：見つかりません' && pass "差し替え部品が無いと分かる" || fail "差し替え部品の判定が違う（無い場合）"
echo '{}' > "$A/Wrapper/Demo.app/Data/Raw/MN1Accessory.json"
"$H" --check 2>&1 | grep -A3 'デモ' | grep -q 'MN1Bridge：あり' && pass "差し替え部品があると分かる" || fail "差し替え部品の判定が違う（ある場合）"
mkdir -p "$W/Mac.app/Contents/MacOS"
"$H" --add "$W/Mac.app" > /dev/null 2>&1 && fail "Mac 用のアプリを登録できてしまう" || pass "Mac 用のアプリ（Wrapper の無い .app）は断る"
"$H" --add "$W/Nowhere/Unity-iPhone.xcodeproj" > /dev/null 2>&1 && fail "無い .xcodeproj を登録できてしまう" || pass "場所に無い .xcodeproj は断る"
# 入れ物の形はしているが、中身が Mac 用のアプリ
M="$W/Apps/FakeWrapper.app"; mkdir -p "$M/Wrapper/Inner.app"
cat > "$M/Wrapper/Inner.app/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleIdentifier</key><string>com.example.macinner</string>
<key>CFBundleSupportedPlatforms</key><array><string>MacOSX</string></array>
</dict></plist>
PLIST
"$H" --add "$M" > /dev/null 2>&1 && fail "中身が Mac 用のアプリの入れ物を登録できてしまう" || pass "中身が iOS アプリでない入れ物は断る"
# Mac 用のアプリに Wrapper フォルダを足しただけのもの
N="$W/Apps/MacWithWrapper.app"; mkdir -p "$N/Contents/MacOS" "$N/Wrapper"; cp -R "$A/Wrapper/Demo.app" "$N/Wrapper/Demo.app"
"$H" --add "$N" > /dev/null 2>&1 && fail "Mac 用のアプリ（Contents あり）に Wrapper を足したものを登録できてしまう" || pass "Mac 用のアプリに Wrapper を足したものは断る"
[ "$(grep -c '"name"' "$MN1HUB_DIR/apps.json")" = 2 ] && pass "一覧は apps.json に 2 件" || fail "apps.json の件数が違う"

[ "$(stat -f %Lp "$MN1HUB_DIR/apps.json")" = 600 ] && pass "一覧のファイルは、本人だけが読める（600）" || fail "apps.json の権限が違う（$(stat -f %Lp "$MN1HUB_DIR/apps.json")）"

# 署名の期限：プロファイル（署名の入れ物の中に plist がそのまま入っている）から直接読む
{ printf '\x30\x82\x01\x00binary-header'; cat <<'PLIST'; printf 'binary-trailer\x00\x01'; } > "$A/Wrapper/Demo.app/embedded.mobileprovision"
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>ExpirationDate</key><date>2031-02-03T04:05:06Z</date>
</dict></plist>
PLIST
"$H" --check 2>&1 | grep -A4 'デモ' | grep -q '署名の期限：2031-02-0' && pass "署名の期限をプロファイルから読める" || { fail "署名の期限を読めない"; "$H" --check 2>&1 | sed 's/^/    /'; }

# 一覧のファイルが書き換えられて、iOS アプリの入れ物でないものを指していても、入っているものとして扱わない
rm -rf "$A/Wrapper"
"$H" --check 2>&1 | grep -A3 'デモ' | grep -q 'インストール先：未インストール' && pass "入れ物の形でなくなったアプリは「未インストール」（起動しない）" || fail "入れ物でないものを、入っているものとして扱っている"

# 読めない行のある一覧：読める行は残し、上書きの前に写しを残す
python3 -I - "$MN1HUB_DIR/apps.json" <<'PY'
import json, sys
p = sys.argv[1]
apps = json.load(open(p, encoding="utf-8"))
apps.append({"id": "not-a-uuid", "name": "Future", "kind": "futureKind", "path": "/nowhere"})
json.dump(apps, open(p, "w", encoding="utf-8"), ensure_ascii=False)
PY
out=$("$H" --check 2>&1)
echo "$out" | grep -q '登録済みのアプリ：2 個' && pass "読めない行があっても、読める 2 件は表示する" || { fail "読めない行で一覧が空になった"; echo "$out" | head -3 | sed 's/^/    /'; }
mkdir -p "$W/Third-iOS/Unity-iPhone.xcodeproj"
"$H" --add "$W/Third-iOS" > /dev/null 2>&1
[ "$(grep -c '"name"' "$MN1HUB_DIR/apps.json")" = 3 ] && pass "そのあと登録しても、読めていた 2 件は残る（3 件）" || fail "登録で、読めていた行が失われた"
ls "$MN1HUB_DIR"/apps.json.unreadable-* > /dev/null 2>&1 && grep -q futureKind "$MN1HUB_DIR"/apps.json.unreadable-* \
    && pass "読めなかった行のあるファイルは、上書きの前に写しを残す" || fail "読めなかった行の写しが残っていない"

# ファイルはあるのに読めないとき（アクセス権など）：空の一覧で上書きしない。登録できなかったことを知らせる
before=$(cat "$MN1HUB_DIR/apps.json")
mkdir -p "$W/Fourth-iOS/Unity-iPhone.xcodeproj"
chmod 000 "$MN1HUB_DIR/apps.json"
"$H" --add "$W/Fourth-iOS" > /dev/null 2>&1; rc=$?
chmod 600 "$MN1HUB_DIR/apps.json"
[ "$(cat "$MN1HUB_DIR/apps.json")" = "$before" ] && pass "一覧のファイルを読めないとき、上書きしない" || fail "読めなかった一覧を上書きした"
[ $rc != 0 ] && pass "一覧を保存できなければ、登録は失敗で終わる" || fail "保存できないのに、登録できたことになっている"

# 画面なしのインストール（tools/run_unity_on_mac.sh 用）：証明書の心配があるときは、Xcode を動かさずに 3 で終わる
mkdir -p "$W/Team-iOS/Unity-iPhone.xcodeproj"
cat > "$W/Team-iOS/Unity-iPhone.xcodeproj/project.pbxproj" <<'PBX'
{ archiveVersion = 1; objectVersion = 54; objects = {
P = {isa = PBXProject; buildConfigurationList = LP; targets = (T);};
LP = {isa = XCConfigurationList; buildConfigurations = ();};
T = {isa = PBXNativeTarget; buildConfigurationList = LT; productType = "com.apple.product-type.application";};
LT = {isa = XCConfigurationList; buildConfigurations = (C);};
C = {isa = XCBuildConfiguration; name = Release; buildSettings = {DEVELOPMENT_TEAM = "ZZZZZ99999"; PRODUCT_BUNDLE_IDENTIFIER = "com.example.none";};};
}; rootObject = P; }
PBX
err=$("$H" --install-project "$W/Team-iOS" 2>&1 > "$W/install.out"); rc=$?
[ $rc = 3 ] && [ ! -s "$W/install.out" ] && pass "証明書が作られるおそれがあれば、--install-project は始めずに 3 で終わる" || fail "--install-project の終わり方が違う（$rc）"
echo "$err" | grep -q '有効な開発用の証明書がありません' && ! echo "$err" | grep -q 'ビルドしてインストールします' \
    && pass "理由を表示し、ビルドは始めない" || fail "理由が出ないか、ビルドを始めている"
"$H" --install-project "$W/Empty" > /dev/null 2>&1; [ $? = 1 ] && pass "Xcode プロジェクトの無いフォルダは 1 で終わる" || fail "Xcode プロジェクトの無いフォルダを受け付けた"

# キューブのサンプル：関係の無い Unity プロジェクトには入れない（設定を変えてしまうため）
mkdir -p "$W/Mine/ProjectSettings"; echo 'activeInputHandler: 1' > "$W/Mine/ProjectSettings/ProjectSettings.asset"
tools/cube_sample.sh "$W/Mine" "$W/Mine-iOS" > /dev/null 2>&1; rc=$?
[ $rc = 1 ] && [ ! -d "$W/Mine/Assets" ] && grep -q 'activeInputHandler: 1' "$W/Mine/ProjectSettings/ProjectSettings.asset" \
    && pass "既にある別の Unity プロジェクトには、サンプルを入れない" || fail "別の Unity プロジェクトを書き換えた（$rc）"

echo "合格 $ok 件、不合格 $ng 件"
[ $ng = 0 ]
