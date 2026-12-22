# AGENTS.md

このリポジトリで作業する AI エージェント向けの指示書です。人間さん向けの説明と図は [docs/GUIDE.md](docs/GUIDE.md) にあります。

## 1. 概要

- このリポジトリの目的は、Mac で ELF-MN1（Sony の Spatial Reality Display）の立体表示を使えるようにすることです。
- Sony のプラグインには Mac 用のランタイムがないため、iOS 向けにビルドした Unity アプリを Apple シリコン搭載の Mac 上で実行します（My Mac (Designed for iPad)）。
- Mac 上の iOS アプリからは外部アクセサリと外部ディスプレイが見えません。この 2 点を次の 2 つの部品で補います。
  - MN1Bridge はアプリに組み込むプラグインです。ELF-MN1 との通信を 127.0.0.1:47231 に転送します。また、仮想の外部ディスプレイを追加し、そこに描画された立体映像を ELF-MN1 の画面のウィンドウに表示します。
  - MN1Hub は Mac アプリです。中継サーバーが、MN1Bridge を組み込んだアプリからの通信を、中身を変えずに ELF-MN1 の USB ポートに転送します。アプリの登録、インストール、起動も行います。

```
Unity アプリ（iOS ビルド、Mac 上で実行）──TCP 127.0.0.1:47231──▶ MN1Hub の中継サーバー ──▶ ELF-MN1（USB）
   ├ Display 0：アプリのウィンドウ（設定画面など）→ メインディスプレイ
   └ Display 1：立体映像 → ELF-MN1 の画面のウィンドウ（3840×2160 ピクセル）
```

## 2. 守ること

1. Sony のファイルを変更しないでください。リポジトリにも追加しないでください。対象はプラグイン、ランタイム（`.a`、`.dll`、`.aar`）、シェーダー、サンプルのシーン、`.unitypackage` です。
2. ELF-MN1 には、アプリの中の Sony のランタイムが送るもの以外を送らないでください。
   - 動作を調べる目的で ELF-MN1 にコマンドを送らないでください。
   - 中継サーバーを経由せずにシリアルポートを開いて書き込まないでください。
   - 中継サーバーが、MN1Bridge を組み込んだアプリ以外からの接続を受け付けるようにする変更（`macOS/MN1Bridge/PeerCheck.swift`）をしないでください。
3. 新しい証明書が作られるおそれのあるインストールを、利用者に確認せずに始めないでください。
   - `tools/run_unity_on_mac.sh` が終了コード 3 で終わったら、表示された理由を利用者に伝えて、続けるかどうかの判断を求めてください。
   - `--allow-new-certificate` は、利用者が続けると答えたときだけ付けてください。無料の Apple ID では、新しい証明書が作られると、前の証明書で署名したほかのアプリが開けなくなります。
   - 署名付きのビルドに `xcodebuild` を使わないでください。理由は [docs/HUB.md](docs/HUB.md) の「証明書を使えるプログラム」にあります。
4. コミットと push は利用者に依頼されたときだけ行ってください。
5. 個人を特定できる情報をリポジトリに追加しないでください。対象は `MN1Accessory.local.json`（シリアル番号を含む）、Apple の開発チーム ID、ユーザー名を含むパス（`/Users/…`）です。
6. ELF-MN1 をメインディスプレイに設定しないでください。ELF-MN1 の画面にほかのウィンドウを残さないでください。
7. 作業の完了を報告する前に、6 章の方法で動作を確認してください。確認できなかった項目は確認できなかったと報告してください。

## 3. 利用者に依頼する操作

次の操作はエージェントが実行できません。実行を試みずに、利用者に依頼してください。

| 操作 | 利用者に伝える内容 |
|---|---|
| Xcode への Apple ID の登録 | Xcode の「設定」→「Apple Accounts」で追加する |
| Unity アカウントへのサインインとライセンスの有効化 | `unity auth login`、`unity license activate` の順に実行する。ブラウザが開き、利用条件への同意を求められる |
| Rosetta 2 のインストール | `softwareupdate --install-rosetta` を実行する。使用許諾への同意を求められる |
| 新しい証明書を作ってよいかの判断 | 同じ Apple ID で署名したほかのアプリ（iPhone のアプリも含む）が開けなくなってもよいか |
| macOS の許可ダイアログへの応答 | MN1Hub による Xcode の制御、画面収録など |
| 画面ロックの解除 | ロック中は ELF-MN1 がディスプレイとして使えず、アプリの起動もスクリーンショットの取得もできない |
| パスワードの入力 | すべての場面 |
| 立体に見えるか、音が聞こえるかの確認 | ログとスクリーンショットでは判断できない |

## 4. フォルダ構成

| パス | 内容 | 変更するときの注意 |
|---|---|---|
| `macOS/MN1Hub/` | MN1Hub（SwiftUI）。`HubCore.swift` は登録とインストール先の検索、`HubModel.swift` は中継、起動、再インストール、`HubRenewal.swift` と `HubSigning.swift` は自動の再インストールの判断と証明書の確認、`HubApp.swift` は画面とコマンドライン引数 | |
| `macOS/MN1Bridge/` | 中継サーバー。MN1Hub に組み込まれる。単体のコマンド `mn1bridge` にもなる | `PeerCheck.swift`（接続相手の確認）は 2 章の 2 を参照 |
| `macOS/MN1Front/` | `mn1front`。1 画面表示モードのときだけ使う | 通常は使わない |
| `iOS/EABridge/` | MN1Bridge の本体（`MN1EABridge.m`、`.h`）と設定ファイル（`MN1Accessory.json`） | Unity 以外のアプリにも組み込めるように、Unity 内部の関数を呼び出さない |
| `Unity/MN1Bridge/` | Unity プロジェクトに追加するファイル（`Editor`、`Runtime`、`Plugins/iOS`） | `MN1EABridge.m`、`.h` の実体は `iOS/EABridge` にある。ここには `.meta` だけを置く |
| `Unity/CubeSample/` | 設定画面付きのキューブのサンプル（スクリプトのみ） | シーンは `tools/cube_sample.sh` が生成する。Sony の Prefab を含むシーンファイルを追加しない |
| `tools/` | ビルド、チェック、起動、テスト用のスクリプト | |
| `tests/` | 実機を使わないテスト | 変更したら `tools/run_tests.sh` を実行する |
| `docs/` | `GUIDE.md`（全体像）、`UNITY.md`（MN1Bridge（Unity）の使い方）、`HUB.md`（MN1Hub の使い方）、`HOW_IT_WORKS.md`（内部の仕組み） | |

## 5. コマンド

```bash
tools/run_tests.sh                    # すべてのテストを実行する（実機は不要）
tools/mn1hub.sh                       # MN1Hub をビルドする（build/MN1Hub.app）
tools/mn1hub.sh --run                 # ビルドして起動する（--launch <名前> を付けるとアプリも起動する）
tools/mn1hub.sh --check               # ELF-MN1 の状態と登録済みのアプリを表示する（ウィンドウは開かない）
tools/unity_ios.sh doctor             # Unity、サインイン、ライセンス、署名、画面ロックの状態を表示する
tools/install_unity_plugin.sh <Unity プロジェクト>      # MN1Bridge を追加する（再実行すると最新の内容に更新される）
TEAM=XXXXXXXXXX BUNDLE_ID=com.example.app tools/unity_ios.sh build <Unity プロジェクト> <出力先>   # iOS 向けにビルドしてチェックする
tools/check_unity_xcode.sh <出力先>                      # ビルド結果のチェックだけを実行する
tools/run_unity_on_mac.sh <出力先>                       # Xcode でビルドしてインストールし、起動する（新しい証明書が作られるおそれがあるときは、始めずに終了コード 3 で終わる）
```

`tools/unity_ios.sh` の環境変数は [docs/UNITY.md](docs/UNITY.md) の「コマンドラインだけで行う方法」にあります。

## 6. 動作の確認方法

### ログ

zsh では `log` が組み込みコマンドのため、`/usr/bin/log` と指定してください。

```bash
/usr/bin/log show --last 3m --info --style compact \
  --predicate 'process == "<アプリ名>" AND (eventMessage CONTAINS "[MN1" OR eventMessage CONTAINS "[Unity]")'
```

`[Unity]` が付く行は、MN1Bridge が出力し直したものです（MN1Bridge のログと Unity の警告・エラー）。Unity 自身が出力する行は、日本語が文字化けします。アプリが `Debug.Log` で出力したログも `[Unity]` を付けて確認する場合は、`open --env MN1_UNITY_LOG=all <アプリ>` で起動してください。

正常に起動すると、次の行がこの順で出力されます。

1. `[MN1EABridge] EA を差し替えました`
2. `[MN1EABridge] 本体がつながりました`
3. `[MN1EABridge] 2 画面：立体の映像を、ELF-MN1 のウィンドウへ出しました（… 描画先 3840×2160 画素）`
4. `[Unity] [MN1AutoConnect] ELF-MN1 につながりました`

### スクリーンショット

- `screencapture -x -D <番号> out.png` で ELF-MN1 の画面を取得します。番号はディスプレイの構成によって変わります。解像度が 3840×2160 の画像が ELF-MN1 です。
- ELF-MN1 のパネルに実際に映るのは、画面中央の領域（横方向 1380〜2459、縦方向 0〜2159）だけです。映像がこの領域全体に正しい向きで表示されていることを確認してください。
- 次の状態は失敗です。映像が左上 4 分の 1 にしか表示されていない。映像が 90 度回転している。映像が中央の領域からずれている。
- 立体映像は左右の目に見せる画像を細かく交互に並べたものです。スクリーンショットで二重や縞模様に見えるのは正常です。
- 起動から数秒間は ELF-MN1 に接続されていません。接続前のスクリーンショットは判断に使わないでください。
- Unity のバージョンを変更した場合は、スクリーンショットでの確認をやり直してください。バージョンによって描画バッファーの確保方法が異なります。

### 報告

ログとスクリーンショットで確認した項目と、人が見たり聞いたりしないと判断できない項目（立体に見えるか、音声、操作感）を分けて報告してください。

## 7. Unity アプリを対応させる手順

1. Sony のプラグインがインポートされているか確認します（`Assets/SRDisplayUnityPlugin/Plugins/iOS/libsmall_srd_runtime.a`）。インポートされていなければ、利用者に入手を依頼します。
2. シーンに `PortraitSRDisplayManager` の Prefab が配置されているか確認します。
3. `tools/install_unity_plugin.sh <Unity プロジェクト>` を実行します。
4. プロジェクトの次の点を確認します。
   - Windows 専用の処理（user32 の呼び出し、ウィンドウサイズの変更など）が `Application.platform` で分岐されているか。
   - 実行時に `AddComponent` でエンジンのコンポーネントを追加している場合、`ProjectSettings` が `stripEngineCode: 0` になっているか。
   - TextMeshPro を使っている場合、TMP Essential Resources がインポートされているか。
   - Git LFS で管理しているアセットの実体が取得されているか。内容が数行のテキストであれば、取得されていません。
   - 操作する UI が Display 0 に配置されているか。ELF-MN1 側のウィンドウはマウス操作を受け付けません。
5. `tools/unity_ios.sh build` を実行します。Target Device（iPhone + iPad）、対象の iOS バージョン、署名は、このコマンドがビルドのたびに設定します。
6. チェックの結果を確認します。「sceneForScreen: も setScreen: も無い」と表示された場合は作業を止め、出力を添えて利用者に報告します。
7. `tools/run_unity_on_mac.sh <出力先>` を実行します。または、MN1Hub に出力先を追加し、「インストール」、「起動」の順に押すよう利用者に依頼します。
8. 6 章の方法で確認します。

## 8. よくある問題

| 症状 | 原因と対処 |
|---|---|
| 追加した `.m` や `.mm` が反映されない | ネイティブのソースファイルを追加した場合は、Unity でビルドし直す必要があります。Xcode でのビルドだけでは反映されません |
| `open` で起動したアプリのパスが、あとで存在しなくなる | macOS は、起動のたびにアプリを一時的なパスにマウントします。起動には `…/DerivedData/<プロジェクト>/Build/Products/<構成>/.XCInstall/<アプリ名>.app` を使ってください。このパスは `tools/run_unity_on_mac.sh` の実行時に表示されます。MN1Hub に登録したアプリなら `tools/mn1hub.sh --check` でも確認できます |
| 手作業で作成したバンドルが起動しない | Gatekeeper が起動を止めています。インストールは Xcode で行ってください |
| 映像が左上 4 分の 1 にしか表示されない | Unity 6000.3 は、ビューを受け取った時点の `drawableSize` で描画バッファーを確保します。MN1Bridge はその時点で `drawableSize` を設定しています。この処理の順序を変えないでください |
| 映像が表示されない。オブジェクトが見えない | 立体表示する空間の大きさは、Transform ではなく `SRDViewSpaceScale` で決まります。Sony のサンプルでは 40 です |
| `USB permission denied` | Sony のランタイムの初期化が 5 秒以内に終わりませんでした。`MN1AutoConnect` が 6 回まで自動で再接続します |
| キーを短く 1 回押しただけなのに、大きく動く | Unity の iOS 版はキーの解放を検出できず、押下の 0.5 秒後に解放されたものとして扱います。`MN1UnityKeyboard.mm` がこれを修正します。ビルドに含まれているか確認してください |
| 操作してから表示に反映されるまでが遅い | Unity のフレーム更新が、メインディスプレイのリフレッシュレートに合っています。MN1Bridge は ELF-MN1（60 Hz）に合わせ直します。ログに「刻みを…合わせました」が出力されているか確認してください |
| `class 'MeshCollider' doesn't exist` | Strip Engine Code がオンになっています。7 章の 4 を参照してください |
| `open --args` で指定した引数が反映されない | `open --args` で渡した引数は Unity の `GetCommandLineArgs` からは取得できません（Unity 6000.3.27f1 で確認）。`open --env 名前=値` で環境変数を指定してください |
| アプリを起動できない。スクリーンショットを取得できない | 画面がロックされている可能性があります。`caffeinate` では解除できません。利用者に解除を依頼してください |
| ELF-MN1 に何も映らない | Mac がディスプレイとして認識していても、映らないことがあります。利用者に USB-C ケーブルの挿し直しを依頼してください。挿し直したあとは、アプリを起動し直します |

## 9. 環境変数

アプリの環境変数は [docs/UNITY.md](docs/UNITY.md) の「動作を切り替える環境変数」にあります。MN1Hub の環境変数は次のとおりです。

| 環境変数 | 効果 |
|---|---|
| `MN1HUB_DIR` | 登録情報の保存先を変更します（テスト用） |
| `MN1HUB_FRONT=1` | アプリを起動する前に、ELF-MN1 の画面にキーウィンドウを表示します（1 画面表示モードのアプリ用） |
| `MN1HUB_ALLOW_LOCKED=1` | 画面がロックされていても起動を試みます（テスト用） |

`mn1front` のテストは画面に黒いウィンドウを表示するため、環境変数 `MN1_FRONT_TEST=1` を指定したときだけ実行されます。

## 10. 変更したあとに行うこと

- `tools/run_tests.sh` を実行し、すべてのテストに合格することを確認します。
- 動作が変わった場合は、`docs/` の該当するドキュメントと `CHANGELOG.md` を更新します。
