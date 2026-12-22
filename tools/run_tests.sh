#!/bin/bash
# テストを全部走らせる（実機は使わない。仮想のポートは pty とメモリ上の代役）。
#   tools/run_tests.sh            中継アプリ・差し替え部品
#   MN1_FRONT_TEST=1 を付けると、mn1front のテスト（画面に黒いウィンドウが数秒出る）も走らせる
#   MN1_SIMULATOR=1 を付けると、外部ディスプレイ用のウィンドウを移す処理のテスト（iOS シミュレーター、1〜2 分）も走らせる
set -uo pipefail
cd "$(dirname "$0")/.."
status=0
echo "### 中継アプリ"
tests/bridge/run.sh | grep -E '^(✓|✗|  ✗|合格|  - )' || status=1
echo "### 差し替え部品"
tests/eabridge/run.sh 2>/dev/null | grep -E '^(==|  ✗|  （|合格)' || { echo "  ✗ 差し替え部品のテストが通らない（詳しくは tests/eabridge/run.sh）"; status=1; }
echo "### Unity 用の部品（Unity 6000.3.27f1 のコンパイラと iOS の雛形。無ければ飛ばす）"
tests/unitypost/run.sh | grep -E '^(✓|  ✗|合格|Unity)' || status=1
if [ -n "${MN1_FRONT_TEST:-}" ]; then
    # 画面に黒い全画面のウィンドウが数秒出るので、頼まれたときだけ（MN1_FRONT_TEST=1）。mn1front は、1 画面の形のときだけ使う補助
    echo "### mn1front（ELF-MN1 の代わりに別の画面へ数秒だけ黒いウィンドウ）"
    tests/mn1front/run.sh | grep -E '^(✓|  ✗|  - |合格)' || status=1
fi
echo "### MN1Hub の土台（登録、入っている場所・差し替え部品の調べ方。画面なし）"
tests/hub/run.sh | grep -E '^(✓|  ✗|合格)' || status=1
echo "### MN1Hub の計算の部分（自動の再インストールの判断、署名の確認、Xcode のビルドの置き場所の覚え書き）"
tests/hubcore/run.sh | grep -E '^(✓|✗|  ✗|合格|  - )' || status=1
echo "### MN1Hub の再インストール（新しい証明書が作られそうなら、始めずに聞く。Xcode は動かさない）"
tests/hubinstall/run.sh | grep -E '^(  ✗|合格)' || status=1
echo "### Sony の SDK がリポジトリに入っていないこと"
tests/nosdk/run.sh || status=1
if [ -n "${MN1_SIMULATOR:-}" ]; then
    echo "### ウィンドウを移す処理（iOS シミュレーター）"
    tests/screenredirect/run.sh 2>/dev/null | grep -E '^(==|✓|  ✗|合格)' || status=1
fi
exit $status
