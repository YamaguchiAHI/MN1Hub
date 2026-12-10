#!/bin/bash
# 配る形にまとめる：build/release/ に zip を 2 つ作る（作るだけ。公開もアップロードもしない）。
#   tools/package_release.sh
#   MN1Hub-<版>.zip           MN1Hub.app と LICENSE（その場だけの署名。Apple の公証は受けていない）
#   MN1Bridge-Unity-<版>.zip  Unity のプロジェクトの Assets に重ねる部品（Assets/MN1Bridge（LICENSE を含む）、Assets/StreamingAssets/MN1Accessory.json）
# 版は macOS/MN1Hub/Info.plist の CFBundleShortVersionString。
set -euo pipefail
cd "$(dirname "$0")/.."
VERSION=$(/usr/libexec/PlistBuddy -c "Print :CFBundleShortVersionString" macOS/MN1Hub/Info.plist)
OUT=build/release
rm -rf "$OUT"
mkdir -p "$OUT"

# MIT の条文は、どちらの zip にも入れる（公開用のツリーでは直下、この作業場では public/ にある）
LICENSE_FILE=LICENSE
[ -f "$LICENSE_FILE" ] || LICENSE_FILE=public/LICENSE

tools/mn1hub.sh > /dev/null
HUBSTAGE=$(mktemp -d)
STAGE=$(mktemp -d)
trap 'rm -rf "$STAGE" "$HUBSTAGE"' EXIT
ditto build/MN1Hub.app "$HUBSTAGE/MN1Hub.app"
cp "$LICENSE_FILE" "$HUBSTAGE/LICENSE"
ditto -c -k --norsrc --noextattr "$HUBSTAGE" "$OUT/MN1Hub-$VERSION.zip"

# Unity 用：tools/install_unity_plugin.sh と同じ中身を、空のプロジェクトの形に入れてから固める
mkdir -p "$STAGE/Assets" "$STAGE/ProjectSettings"
tools/install_unity_plugin.sh "$STAGE" > /dev/null 2>&1
rm -f "$STAGE/Assets/StreamingAssets/"*.local.json   # 本物の名乗り（シリアル番号を含む）は配らない
if grep -rIl '"placeholder" *: *false' "$STAGE/Assets" > /dev/null 2>&1; then
    echo "エラー: 仮でない名乗りが入っています。配る形にしません" >&2; exit 1
fi
cp "$LICENSE_FILE" "$STAGE/Assets/MN1Bridge/LICENSE"
(cd "$STAGE" && zip -qr -X "$OLDPWD/$OUT/MN1Bridge-Unity-$VERSION.zip" Assets)

echo "作りました（公開はしていません）："
for f in "$OUT"/*.zip; do
    echo "  $f  $(du -h "$f" | cut -f1)  sha256=$(shasum -a 256 "$f" | cut -d' ' -f1)"
done
echo "注意：MN1Hub.app は公証を受けていません。ダウンロードした Mac では、初回に macOS が開くのを止めます。"
