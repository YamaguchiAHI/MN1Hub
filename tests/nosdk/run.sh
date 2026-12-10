#!/bin/bash
# Sony の SDK のファイルがリポジトリに入っていないことを確かめる。
# git の管理下にあるファイル（git の外では、すべてのファイル）を調べる。
set -uo pipefail
cd "$(dirname "$0")/../.."
if git rev-parse --is-inside-work-tree > /dev/null 2>&1; then
    files=$(git ls-files)
else
    files=$(find . -type f -not -path "./build/*" -not -path "./.git/*" | sed 's|^\./||')
fi
ok=0; ng=0
pass() { echo "✓ $1"; ok=$((ok + 1)); }
fail() { echo "✗ $1"; ng=$((ng + 1)); }

bad=$(echo "$files" | grep -E '(^|/)SRDisplayUnityPlugin(/|\.meta$)|\.(unitypackage|msi|apk|a|aar|dll)$|\.xcframework/' || true)
[ -z "$bad" ] && pass "Sony のプラグイン・ランタイム・インストーラーのファイルが無い" || { fail "Sony の SDK のファイルがある："; echo "$bad" | sed 's/^/    /'; }

owner="Sony"" Corporation"   # この行自体が引っかからないよう、つなげて作る
hits=$(echo "$files" | while read -r f; do [ -f "$f" ] && grep -IlE "Copyright.*$owner" "$f"; done || true)
[ -z "$hits" ] && pass "Sony の著作権表示のあるファイルが無い" || { fail "Sony の著作権表示のあるファイルがある："; echo "$hits" | sed 's/^/    /'; }

echo "合格 $ok 件、不合格 $ng 件"
[ "$ng" = 0 ]
