# 最初に読むガイド

Mac に接続した ELF-MN1 で、自分の Unity アプリを立体表示するまでの全体像を説明します。AI エージェントに作業させる場合は、リポジトリ直下の [AGENTS.md](../AGENTS.md) を読ませてください。

- [1. MN1Hub が必要な理由](#1-mn1hub-が必要な理由)
- [2. 構成](#2-構成)
- [3. 全体の流れ](#3-全体の流れ)
- [4. 必要なもの](#4-必要なもの)
- [5. Unity アプリに追加するファイル](#5-unity-アプリに追加するファイル)
- [6. Unity アプリを作るときの注意](#6-unity-アプリを作るときの注意)
- [7. MN1Hub を使うときの注意](#7-mn1hub-を使うときの注意)
- [8. 起動時の処理の流れ](#8-起動時の処理の流れ)

## 1. MN1Hub が必要な理由

Sony の公式プラグイン（v3.0.0）に含まれるランタイムは Windows 用、iOS 用、Android 用の 3 種類で、Mac 用はありません。一方、Apple シリコン搭載の Mac は iPhone・iPad 用のアプリをそのまま実行できるので、MN1Hub は iOS 向けにビルドした Unity アプリを Mac 上で実行して、ELF-MN1 に立体映像を表示します。

ただし、何も手を加えずに実行すると、次の 2 か所で動作が止まります。

![何も手を加えずに Mac で実行すると、通信と映像の 2 か所で止まる](img/why.svg)

- ① 通信：iPhone・iPad では、Sony のランタイムが External Accessory フレームワークを使って ELF-MN1 と通信します。Mac ではこのフレームワークが動作しないため、ELF-MN1 は接続されていないと判定されます。
- ② 映像：iPhone・iPad では ELF-MN1 が 2 台目のディスプレイとして認識され、Unity がそこに立体映像を表示します。Mac ではアプリから見えるディスプレイが 1 台だけなので、立体映像の表示先がありません。

iOS アプリには Mac の USB ポートを直接開く手段もないため、① はアプリの中だけでは解決できず、USB ポートを開く Mac アプリが別に必要です。その Mac アプリが MN1Hub です。

## 2. 構成

アプリに組み込むプラグイン MN1Bridge と、Mac アプリ MN1Hub の 2 つで構成します。

![MN1Bridge と MN1Hub を加えた構成](img/architecture.svg)

- MN1Bridge はアプリの中（Unity プロジェクトの `Assets/MN1Bridge`）で動作します。① External Accessory の API を置き換えて、ELF-MN1 との通信を MN1Hub に転送し、② 仮想の外部ディスプレイを追加して、Unity がそこに描画する立体映像を ELF-MN1 の画面に作った専用のウィンドウに表示します。
- 中継サーバーは MN1Hub の中で動作し、MN1Bridge を組み込んだアプリからの接続だけを受け付けます。アプリから届いたデータは中身を変えずに ELF-MN1 の USB ポートに転送し、自分からコマンドを送ることはありません。
- MN1Hub はアプリの登録、Mac へのインストール、起動、切り替えも行い、署名の有効期限を表示します。

表示は Windows で使うときと同じ 2 画面構成です。

![2 画面構成](img/two-screens.svg)

> [!NOTE]
> MN1Bridge は Mac 上で実行したときだけ動作し、同じアプリを iPhone・iPad で実行したときは何もしません。

## 3. 全体の流れ

![準備から起動までの 7 つの手順](img/flow.svg)

手順 3〜5 の詳細は [UNITY.md](UNITY.md)、手順 6・7 と署名の期限の詳細は [HUB.md](HUB.md)、内部の仕組みは [HOW_IT_WORKS.md](HOW_IT_WORKS.md) にあります。初めて試すときは、キューブのサンプルを使うと手順 3〜5 をコマンド 1 つで実行できます（[README](../README.md) の「使い方」）。

## 4. 必要なもの

- Apple シリコン搭載の Mac：Intel 搭載の Mac では iOS アプリを実行できません。
- ELF-MN1：USB-C で Mac に直接接続します。Mac からは 3840×2160・60 Hz のディスプレイと USB 機器の両方として認識されます。
- Xcode と Apple ID：Xcode の「設定」→「Apple Accounts」で Apple ID を追加します。無料のアカウントでも使えますが、署名の期限が 7 日になります（7 章）。
- Unity と iOS Build Support：6000.0.68f1 以降が必要で、動作を確認したバージョンは 6000.0.85f2 と 6000.3.27f1 です。
- Rosetta 2：Unity エディターの一部が Intel 用のプログラムなので必要です。`softwareupdate --install-rosetta` でインストールします。
- Sony の srdisplay-unity-plugin：Sony の開発者サイトで利用条件に同意して入手します。このリポジトリには含まれていません。

次の操作は自動化できないため、AI エージェントに作業させる場合でも人が行ってください。

- Apple ID と Unity アカウントへのサインイン、利用条件への同意
- macOS が表示する許可ダイアログへの応答（MN1Hub に Xcode の制御を許可するかどうか、など）
- 画面ロックの解除（ロック中は ELF-MN1 をディスプレイとして使えません）
- 立体に見えるかどうかの目視確認

## 5. Unity アプリに追加するファイル

`tools/install_unity_plugin.sh <Unity プロジェクトのフォルダ>` を実行すると、次のファイルがまとめて追加されます。

```
Assets/
├ SRDisplayUnityPlugin/                 Sony のプラグイン（自分でインポートする。変更しない）
├ MN1Bridge/                            このリポジトリのファイル
│  ├ Plugins/iOS/MN1EABridge.h, .m      通信の転送と仮想ディスプレイ（MN1Bridge の本体）
│  ├ Plugins/iOS/MN1UnityKeyboard.mm    キーの押下と解放を Unity に正しく伝える
│  ├ Runtime/MN1AutoConnect.cs          Mac で起動したときに自動で接続する
│  ├ Editor/MN1BridgeBuildProcessor.cs  ビルド時に Info.plist と Xcode の設定を追加する
│  └ Editor/MN1BridgeCLI.cs             コマンドラインからビルドするための処理
└ StreamingAssets/MN1Accessory.json     MN1Bridge の設定ファイル（アクセサリ情報、接続先のポートなど）
```

次のものが足りないと、それぞれ右の症状が出ます。

| 必要なもの | 不足しているときの症状 |
|---|---|
| シーンに配置した Sony の `PortraitSRDisplayManager` の Prefab | 立体映像が生成されない |
| `MN1EABridge` | ELF-MN1 が見つからない |
| `MN1AutoConnect` | Sony のモバイル用サンプルのように、接続ボタンを押すまで接続しない |
| `MN1UnityKeyboard` | キーを短く 1 回押しただけでも、0.5 秒間押し続けたものとして扱われる |
| ビルド時に追加される設定（Info.plist の 3 項目と、Mac で実行するための Xcode の設定） | Mac で起動できない。または映像がぼやける |
| Player Settings の Target Device が「iPhone + iPad」 | 「iPhone」だけにすると、描画サイズが小さく固定されて立体に見えない |

ビルドした Xcode プロジェクトにこれらが含まれているかどうかは、`tools/check_unity_xcode.sh` で確認できます。

> [!NOTE]
> `tools/unity_ios.sh build` でビルドすると、Target Device と Target minimum iOS Version は自動で設定されます。

## 6. Unity アプリを作るときの注意

### 画面の使い方

- 立体映像は Display 1（ELF-MN1）に、設定やメニューは Display 0（メインディスプレイ）に表示します。ELF-MN1 側のウィンドウはマウス操作を受け付けないため、ボタンなどの操作する UI は Display 0 に配置してください。Display 0 に設定画面を表示する例は、付属のキューブのサンプル（`Unity/CubeSample`）にあります。
- 立体表示する空間の大きさは、Sony の Prefab の `SRDViewSpaceScale` で指定します（Sony のサンプルでは 40）。
- 画面から手前に大きく飛び出すオブジェクトは二重に見えやすく、目が疲れます。画面の位置に近いほど見やすくなります。

> [!NOTE]
> ELF-MN1 は Mac から 3840×2160 のディスプレイとして認識されますが、実際に映像が映るのは画面中央の縦長の領域（横方向 1380〜2459 の 1080 ピクセル）だけです。スクリーンショットで表示を確認するときは、この領域を見てください。

### ビルド設定

- Windows 専用の処理（ウィンドウサイズの変更など）は、`Application.platform` で分岐して、iOS では実行しないようにしてください。
- 実行時に `AddComponent` で `MeshCollider` などのコンポーネントを追加している場合は、Player Settings の Strip Engine Code をオフにしてください。オンのままだと、シーンに配置していないコンポーネントがビルドから除外され、実行時に「class doesn't exist」というエラーになります。
- iOS 向けのビルドはフレームレートを指定しないと 30 fps に制限されます。`Application.targetFrameRate` が未設定の場合は、Mac 上では `MN1AutoConnect` が 60 に設定します。
- TextMeshPro を使う場合は、TMP Essential Resources をインポートしないと文字が表示されません。
- アセットを Git LFS で管理している場合は、ビルドの前に `git lfs pull` で実体を取得してください。

### 入力と音声

- キーボードで操作できます。ゲームパッドは動作を確認していません。
- 音声は Mac の出力デバイスから再生されます。
- 起動時の動作を切り替えたい場合は、環境変数を使ってください（`open --env 名前=値 <アプリ>`）。

> [!NOTE]
> `open --args` で渡した引数は、Unity の `GetCommandLineArgs` からは取得できません（Unity 6000.3.27f1 で確認）。

### プロジェクトを公開するときの注意

- `MN1Accessory.local.json` を作成した場合は、ELF-MN1 のシリアル番号を含むので、公開するファイルから除外してください。
- Sony のプラグインを含めて公開できるかどうかは、Sony の利用条件を確認してください。
- 公開するのはプロジェクトのファイルだけにして、ビルドしたアプリ（`.app`）は配らないでください。無料の Apple ID で署名したアプリの使い道は、Apple の規約で、自分の開発とテスト、または個人的な非商用の使用に限られます。

## 7. MN1Hub を使うときの注意

- 中継サーバーは MN1Hub の中で動作しているので、アプリの実行中に MN1Hub を終了すると通信が切れます。MN1Hub を起動し直すと、アプリは自動で接続し直します。
- 中継サーバーは同時に 1 つしか起動できません。コマンド版の `mn1bridge` は MN1Hub と同じポートを使うので、どちらか一方だけを起動してください。
- ELF-MN1 を使えるアプリは同時に 1 つなので、「起動」を押すと、MN1Hub は登録済みのほかのアプリを終了してから選んだアプリを起動します。
- 「インストール」または「再インストール」を押すと、インストールのために Xcode のウィンドウが開きます。初回は、MN1Hub が Xcode を制御することの許可を macOS が求めます。インストール中はほかのアプリの起動とインストールはできず、インストールは「中止」で中止できます。
- アプリの署名の期限は MN1Hub の一覧に表示されます。無料の Apple ID で署名したアプリは期限が 7 日しかないため、期限まで 2 日を切ると MN1Hub が自動で再インストールします。
- Mac の画面がロックされている間は、アプリを起動できません。
- ELF-MN1 をメインディスプレイに設定する必要はありません。ELF-MN1 の画面にほかのウィンドウを置くと、立体映像に重なって表示されます。
- 起動してから数秒間は ELF-MN1 に接続されておらず、Sony のランタイムの初期化が時間内に終わらなかった場合は自動で再接続します。
- ELF-MN1 に何も映らない場合は、USB-C ケーブルを挿し直し、それでも映らなければアプリを起動し直してください。
- MN1Bridge は ELF-MN1 の画面を起動時に特定するので、アプリを起動したあとで ELF-MN1 をディスプレイとして接続した場合は、アプリを起動し直してください。

### ELF-MN1 本体に届くもの

ELF-MN1 本体に届くのは、MN1Bridge を組み込んだアプリの中で、Sony のランタイムが送ったデータだけです。中継サーバーは中身を変えずに転送するので、調べる目的で ELF-MN1 にコマンドを送るなど、Sony のランタイム以外からデータを送らないでください。

## 8. 起動時の処理の流れ

![起動してから立体映像が表示されるまでの処理](img/startup.svg)

正常に起動すると、アプリのログに次の行がこの順で出力されます。ログの確認方法は [UNITY.md](UNITY.md) の「うまく動かないとき」にあります。

1. `EA を差し替えました`
2. `本体がつながりました`
3. `立体の映像を、ELF-MN1 のウィンドウへ出しました`
4. `[MN1AutoConnect] ELF-MN1 につながりました`
