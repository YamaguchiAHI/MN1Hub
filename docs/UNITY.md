# MN1Bridge（Unity）の使い方

Sony の公式プラグイン（srdisplay-unity-plugin v3.0.0）を使った Unity アプリに MN1Bridge を組み込み、Mac に接続した ELF-MN1 で立体表示するまでの手順です。Sony のプラグインとランタイムは変更しません。全体像は先に [GUIDE.md](GUIDE.md) で確認してください。

## 1. 準備

- Apple シリコン搭載の Mac と、USB-C で直接接続した ELF-MN1
- Xcode
  - 「設定」→「Apple Accounts」で Apple ID を追加すると、Mac 上でアプリを実行するための開発用の証明書が作成されます。無料のアカウントでも使えますが、署名の期限が 7 日になります（[HUB.md](HUB.md) の「署名の有効期限」）。
- Unity 6000.0.68f1 以降（6000.3 系は 6000.3.8f1 以降）と iOS Build Support
  - Xcode 27 でビルドする iOS アプリは UIScene を使った構成でないと起動せず、Unity がこの構成に対応したのが上記のバージョンです。
  - Unity Hub で Unity アカウントにサインインし、ライセンスを有効にしておきます。
- Rosetta 2（`softwareupdate --install-rosetta` でインストール）
  - Unity エディターの一部が Intel 用のプログラムなので必要です。インストールされていないと、エディターは起動直後に「Rosetta 2 isn't installed」と表示して終了します。
- Sony の srdisplay-unity-plugin（unitypackage）
- このリポジトリ

準備ができているかどうかは、次のコマンドで確認できます。

```bash
tools/unity_ios.sh doctor
```

## 2. Unity プロジェクトの設定

1. URP のプロジェクトを作成し、Sony の unitypackage をインポートします。
2. シーンに `PortraitSRDisplayManager` の Prefab を配置します。

   ![Hierarchy に配置した PortraitSRDisplayManager](img/unity-hierarchy.png)

3. Build Profiles（Unity 6 より前のバージョンでは Build Settings）で、プラットフォームを iOS に切り替えます。iOS に「Active」と表示されれば切り替わっています。

   ![Build Profiles で iOS に切り替えたところ](img/unity-build-profiles.png)

4. Player Settings の iOS タブを開き、「Other Settings」で次の 3 点を設定します。
   - Identification：Signing Team ID に Apple の開発チーム ID を入力し、Automatically Sign を有効にします。
   - Configuration：Target Device を「iPhone + iPad」にします。「iPhone」だけにすると、Mac 上では描画サイズが 1334×750 に固定されて立体に見えません。
   - Configuration：Target minimum iOS Version を「26.5」にします。Sony の iOS 用ランタイムが iOS 26.5 向けにビルドされているためです。

   ![Player Settings の iOS タブ。赤い枠が設定する項目](img/unity-player-ios.png)

> [!NOTE]
> 1 と 2 の詳細は、Sony のドキュメントの「Unity のセットアップ」と「クイックスタート」にあります。画像の Signing Team ID とバンドル ID は例です。

## 3. MN1Bridge の追加

次のコマンドで、MN1Bridge のファイルを Unity プロジェクトに追加します。Sony のプラグインのフォルダは変更しません。何度実行しても構わず、実行するたびに MN1Bridge が最新の内容に更新されます。

```bash
tools/install_unity_plugin.sh <Unity プロジェクトのフォルダ>
```

![MN1Bridge を追加したあとの Project ウィンドウ](img/unity-mn1bridge-files.png)

| ファイル | 役割 |
|---|---|
| `Assets/MN1Bridge/Plugins/iOS/MN1EABridge.h`、`.m` | MN1Bridge の本体。ELF-MN1 との通信を MN1Hub に転送し、立体映像を ELF-MN1 の画面に表示します |
| `Assets/MN1Bridge/Plugins/iOS/MN1UnityKeyboard.mm` | キーの押下と解放を Unity に伝えます。Unity の iOS 版はキーの解放を検出できず、押下の 0.5 秒後に解放されたものとして扱うためです |
| `Assets/MN1Bridge/Runtime/MN1AutoConnect.cs` | 起動後に ELF-MN1 へ自動で接続し、ELF-MN1 が一度見えなくなっても、再び見えたときに接続し直します。MN1Bridge のログと Unity の警告・エラーは、`[Unity]` を付けて macOS のシステムログに出力します |
| `Assets/MN1Bridge/Editor/MN1BridgeBuildProcessor.cs` | ビルド時に、Info.plist の 3 項目と、Mac で実行するための Xcode の設定を追加します |
| `Assets/MN1Bridge/Editor/MN1BridgeCLI.cs` | コマンドラインからビルドするための処理です |
| `Assets/StreamingAssets/MN1Accessory.json` | MN1Bridge の設定ファイルです |

シーンへの配置やコンポーネントの追加は必要ありません。`MN1AutoConnect` は最初のシーンを読み込んだあとに自分で GameObject を作成してシーンを切り替えても残り、`MN1EABridge.m` と `MN1UnityKeyboard.mm` はアプリの起動時に自動で組み込まれます。これらは Mac 上で実行したときだけ動作し、iPhone・iPad では何もしません。

ただし、`MN1BridgeBuildProcessor.cs` が Info.plist に追加する `UIRequiresFullScreen` は、iOS 向けのすべてのビルドに入ります。iPad では、画面分割（Split View）などの対象から外れることがあります。iPad でも配布するアプリでは、必要に応じて Mac 用とビルドを分けてください。

### MN1Accessory.json

アプリに通知する ELF-MN1 のアクセサリ情報（名前、モデル番号、シリアル番号など）と、中継サーバーの接続先が書かれています。シリアル番号などは仮の値ですが、そのままで ELF-MN1 に接続できます。実機の値を使いたい場合は、同じ形式の `MN1Accessory.local.json` を同じフォルダに作成すると、こちらが優先して読み込まれます。

> [!NOTE]
> 仮の値のままだと、起動時のログに「名乗りが仮の値です」と出力されますが、動作に影響はありません。

## 4. ビルドとチェック

Unity で Build を実行して Xcode プロジェクトを出力し、次のコマンドで出力内容をチェックします。

```bash
tools/check_unity_xcode.sh <出力先のフォルダ>
```

チェックするのは次の 3 つです。

- Info.plist の設定
- Xcode の設定（MN1Bridge と Sony の iOS 用ランタイムが含まれているか、iPad が対象に含まれているか）
- Unity が外部ディスプレイにウィンドウを作成する処理（`Classes/Unity/DisplayManager.mm`）

3 つ目の結果に「sceneForScreen: も setScreen: も無い」と表示された場合は、その Unity のバージョンに MN1Bridge が対応していないため、先の手順には進めません。

## 5. 起動

[MN1Hub](HUB.md) を使うのが簡単です。`tools/mn1hub.sh --run` で MN1Hub を起動し、出力先のフォルダを追加して、「インストール」、「起動」の順に押します。

MN1Hub を使わずにコマンドラインから起動する場合は、次の手順で行います。

1. ELF-MN1 を使うほかのアプリを終了します。
2. 別のターミナルで中継サーバーを起動し、「本体：あり」と表示されることを確認します。

   ```bash
   tools/mn1bridge.sh --run
   ```

3. アプリをビルドして起動します。

   ```bash
   tools/run_unity_on_mac.sh <出力先のフォルダ>
   ```

`tools/run_unity_on_mac.sh` は、MN1Hub の「再インストール」と同じ処理で、Xcode にアプリをビルドさせて一度実行し、Mac にインストールしたらすぐに停止します。続けて、インストールされたアプリを `open` コマンドで起動します。Xcode プロジェクトに開発チームが設定されている必要があります。新しい開発用の証明書が作成されるおそれがあるときは、ビルドを始める前に確認します（[HUB.md](HUB.md) の「署名の有効期限」）。起動すると、立体映像が ELF-MN1 の画面に、アプリのウィンドウがメインディスプレイに表示され、ELF-MN1 に自動で接続します。同じビルドをもう一度起動するためのコマンドは、スクリプトの最後に表示されます。

> [!IMPORTANT]
> Mac の画面がロックされていると、ELF-MN1 をディスプレイとして使えないため起動できません。ロックを解除してから実行してください。

## コマンドラインだけで行う方法

手順 2〜4 は Unity エディターの画面を開かずにコマンドで実行することもできます。

```bash
# URP のプロジェクトを作成し、Sony のプラグインと MN1Bridge を追加する
SRD_PACKAGE=<Sony の unitypackage> tools/unity_ios.sh create ~/UnityProjects/MyApp

# iOS 向けにビルドしてチェックする
TEAM=XXXXXXXXXX BUNDLE_ID=com.example.myapp tools/unity_ios.sh build ~/UnityProjects/MyApp ~/UnityProjects/MyApp-iOS

# 起動する（先に中継サーバーか MN1Hub を起動しておく）
tools/run_unity_on_mac.sh ~/UnityProjects/MyApp-iOS
```

`build` は、Player Settings の Target Device を「iPhone + iPad」に、対象の iOS バージョンを 26.5 に設定してからビルドします。`TEAM`、`BUNDLE_ID`、`PRODUCT_NAME` を指定したときは、その値も Player Settings に設定します。これらの設定は Unity プロジェクトに残ります。`tools/unity_ios.sh` で使える環境変数は次のとおりです。

| 環境変数 | 内容 |
|---|---|
| `UNITY_VERSION` | 使用する Unity のバージョン。既定値は 6000.3.27f1 |
| `SRD_PACKAGE` | Sony の unitypackage のパス |
| `TEAM` | Apple の開発チーム ID。指定すると、Team ID と自動署名が設定されます |
| `BUNDLE_ID` | アプリのバンドル ID |
| `PRODUCT_NAME` | アプリの名前 |
| `MN1_SCENE` | ビルドするシーン。指定しない場合は、Sony のモバイル用サンプル（`Samples/Mobile/1_SimpleSample`）をビルドします |
| `MN1_SCENES` | 複数のシーンをビルドする場合に、カンマ区切りで指定します |

> [!NOTE]
> Unity エディターをコマンドラインから実行するには、Unity アカウントへのサインインとライセンスの有効化が必要です。どちらもブラウザでの操作が必要なので、事前に済ませておいてください。

## キューブのサンプル

`Unity/CubeSample` は、ELF-MN1 に回転するキューブを立体表示し、メインディスプレイのウィンドウに設定画面を表示する 2 画面構成のサンプルです。内容とビルドの方法は [Unity/CubeSample/README.md](../Unity/CubeSample/README.md) にあります。

自分のアプリに設定画面を追加するときは、`Assets/MN1CubeSample/Scripts/MN1CubeSettings.cs` を参考にしてください。このスクリプトは Display 0 用のカメラと Canvas を作成し、Canvas の `targetDisplay` を 0 にして、UI をメインディスプレイ側のウィンドウに表示しています。

## うまく動かないとき

アプリのログは macOS のシステムログに出力されるので、次のコマンドで `[MN1EABridge]` と `[Unity]` で始まる行を確認します。`[Unity]` が付く行は、MN1Bridge のログと Unity の警告・エラーを MN1Bridge が出力し直したものです。アプリが `Debug.Log` で出力したログも見たい場合は、環境変数 `MN1_UNITY_LOG=all` を指定して起動してください。

```bash
/usr/bin/log show --last 2m --info --predicate 'process == "<アプリ名>" AND (eventMessage CONTAINS "[MN1" OR eventMessage CONTAINS "[Unity]")'
```

> [!NOTE]
> Unity 自身もシステムログにログを出力しますが、日本語は文字化けします（Unity 6000.3.27f1 で確認）。

| 症状 | 原因と対処 |
|---|---|
| Unity エディターがすぐに終了する。「Rosetta 2 isn't installed」と表示される | Rosetta 2 がインストールされていません。手順 1 を確認してください |
| ログに「本体がつながりました」が出ない | 中継サーバーが起動していないか、ほかのアプリが ELF-MN1 のポートを使っています |
| `[Unity] Error: USB permission denied` | Sony のランタイムの初期化が 5 秒以内に終わらなかったため、`MN1AutoConnect` が 6 回まで自動で再接続します。解消しない場合は、MN1Hub（または中継サーバー）を再起動してください |
| Sony のプラグインが「Device not found」というエラーを出す | Unity が仮想ディスプレイを認識していません。手順 4 のチェック結果に「UIScreen.screens を読む」と「UIScreen のつながった通知を見ている」が表示されているか確認してください |
| 映像が画面の左上 4 分の 1 にしか表示されない | MN1Bridge が古い可能性があります。手順 3 のコマンドをもう一度実行し、Unity でビルドし直してください |
| 立体映像がぼやける。二重に見える | 映像がピクセル等倍で表示されていません。手順 4 のチェックで Info.plist の 3 項目が YES になっているか、ELF-MN1 の解像度が 3840×2160 になっているかを確認してください |
| キーを短く 1 回押しただけなのに、大きく動く | `MN1UnityKeyboard.mm` が含まれていません。手順 3 のコマンドを実行し、Unity でビルドし直してください |
| 実行中に「class … doesn't exist」というエラーで止まる | Player Settings の Strip Engine Code がオンになっているので、オフにしてください |
| ELF-MN1 の画面上でクリックできない | 立体映像のウィンドウはマウス操作を受け付けない仕様です。操作する UI は Display 0 に配置してください |

## 動作を切り替える環境変数

問題を切り分けるときは、環境変数で MN1Bridge の動作を切り替えられます。環境変数は `open --env 名前=値 <アプリ>` か Xcode のスキームで指定します。

| 環境変数 | 効果 |
|---|---|
| `MN1_EA_BRIDGE=off` | MN1Bridge を無効にします |
| `MN1_SCREEN_REDIRECT=off` | 立体映像を ELF-MN1 の画面のウィンドウに移動しません。映像の出力先を切り分けるときに使います |
| `MN1_AUTO_CONNECT=off` | 自動で接続しません |
| `MN1_KEYBOARD=off` | キーボードの処理を Unity 標準の動作に戻します |
| `MN1_STEREO_WINDOW=off` | 立体映像と設定画面を 1 つのウィンドウに重ねて表示する、1 画面表示モードにします |
| `MN1_DISPLAY_SYNC=on` | 映像を表示するときに垂直同期を待ちます。操作に対する表示の遅れは大きくなります |
| `MN1_FRAME_SYNC=off` | Unity のフレーム更新のタイミングを、ELF-MN1 の画面に合わせません |
| `MN1_DRAWABLE_TRACE=1` | 描画バッファーの取得にかかった時間を、5 秒ごとにログに出力します |
| `MN1_UNITY_LOG=all` | アプリが `Debug.Log` で出力したログも、すべて `[Unity]` を付けてシステムログに出力します。`off` を指定すると、`[Unity]` を付けた出力を行いません |
| `MN1_DEBUG=1` | ウィンドウの構成、接続している入力機器の名前、起動後に最初に押したいくつかのキーなど、調査用のログを出力します |
