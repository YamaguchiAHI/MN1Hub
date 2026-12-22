# MN1Hub

MN1Hub は Mac で ELF-MN1（Sony の Spatial Reality Display）の立体表示を使えるようにするツールです。iOS 向けにビルドした Unity アプリを Apple シリコン搭載の Mac 上で実行し、ELF-MN1 に立体映像を表示します。

Sony の公式プラグインと iOS 用ランタイムは改変せずにそのまま使い、このリポジトリには含めていないため、プラグインは各自で入手してください（詳しくは「Sony のソフトウェアの扱い」）。

> [!IMPORTANT]
> Sony とも Apple とも関係のない非公式のツールです。動作は保証しません。

紹介記事：[【ELF-MN1】MacでELF-MN1を使う「MN1Hub」](https://akemorisoft.com/blog/2026-12-10-mn1hub/)

## 構成

Sony の公式プラグインには Mac 用のランタイムがありませんが、Apple シリコン搭載の Mac は iPhone・iPad 用のアプリをそのまま実行できます。ただし、Mac 上で動く iOS アプリからは外部アクセサリも外部ディスプレイも見えないため、そのままでは ELF-MN1 に接続できません。この 2 点を、このリポジトリの 2 つの部品で補います。

![MN1Bridge と MN1Hub を加えた構成](docs/img/architecture.svg)

- MN1Bridge：Unity アプリに組み込むプラグインです。ELF-MN1 との通信を MN1Hub に転送し、立体映像を ELF-MN1 の画面に表示します。Mac 上で実行したときだけ動作します。
- MN1Hub：アプリからの通信を ELF-MN1 の USB ポートに中継する Mac アプリです。アプリの登録、インストール、起動、切り替えも行います。

図を使った詳しい説明は [docs/GUIDE.md](docs/GUIDE.md) にあります。

## ドキュメント

| ドキュメント | 内容 |
|---|---|
| [docs/GUIDE.md](docs/GUIDE.md) | 最初に読むガイド。MN1Hub が必要な理由、全体の流れ、必要な部品、注意点 |
| [docs/UNITY.md](docs/UNITY.md) | Unity アプリに MN1Bridge を組み込む手順と、うまく動かないときの確認点 |
| [docs/HUB.md](docs/HUB.md) | MN1Hub の使い方 |
| [docs/HOW_IT_WORKS.md](docs/HOW_IT_WORKS.md) | 内部の仕組み |
| [Unity/CubeSample/README.md](Unity/CubeSample/README.md) | キューブのサンプルの内容と、Unity エディターで作る手順 |
| [AGENTS.md](AGENTS.md) | AI エージェントに作業させるときの指示書 |
| [docs/MN1Hub-docs.pdf](docs/MN1Hub-docs.pdf) | 上のドキュメントとライセンスを 1 つにまとめた PDF |

## 必要なもの

- Apple シリコン搭載の Mac と、USB-C で接続した ELF-MN1
- Xcode と、Xcode に登録した Apple ID（無料のアカウントでも使えます）
- Unity 6000.0.68f1 以降、iOS Build Support、Rosetta 2
- Sony の srdisplay-unity-plugin（unitypackage）。Sony の開発者サイトで利用条件に同意して入手します

## 使い方

付属のキューブのサンプルを、ELF-MN1 に表示するまでの手順です。サンプルは ELF-MN1 に回転するキューブを立体表示し、メインディスプレイのウィンドウに設定画面を表示します。

### 1. MN1Hub をビルドして起動する

```bash
tools/mn1hub.sh --run
```

### 2. キューブのサンプルをビルドする

`SRD_PACKAGE` に入手した unitypackage のパスを、`TEAM` に Apple の開発チーム ID（10 文字）を指定して、次のコマンドを実行します。Unity のプロジェクトを作成して Sony のプラグインをインポートし、回転するキューブのシーンを作って、iOS 用の Xcode プロジェクトを出力します。

```bash
SRD_PACKAGE=~/Downloads/srdisplay-unity-plugin_v3.0.0.xxxxx.unitypackage TEAM=XXXXXXXXXX \
  tools/cube_sample.sh ~/UnityProjects/MN1Cube ~/UnityProjects/MN1Cube-iOS
```

同じことを Unity エディターで 1 つずつ行う手順は、[Unity/CubeSample/README.md](Unity/CubeSample/README.md) の「Unity エディターで行う」にあります。

### 3. MN1Hub に登録して起動する

1. MN1Hub の「アプリを追加…」を押し、出力先のフォルダ（`~/UnityProjects/MN1Cube-iOS`）を選びます。
2. 「インストール」を押すと、Xcode がアプリをビルドして Mac にインストールします。この Mac で初めて署名するときは、新しい証明書が作られることの確認が表示されます。同じ Apple ID で署名したアプリをほかに使っていなければ、「続ける」を押してください。
3. 「起動」を押すと、立体映像が ELF-MN1 に、次のような設定画面がメインディスプレイのウィンドウに表示されます。

![キューブのサンプルの設定画面](docs/img/cube-sample.png)

自分の Unity アプリに MN1Bridge を組み込む手順は、[docs/UNITY.md](docs/UNITY.md) にあります。

## フォルダ構成

| パス | 内容 |
|---|---|
| `macOS/MN1Hub/` | MN1Hub（SwiftUI の Mac アプリ） |
| `macOS/MN1Bridge/` | 中継サーバー。MN1Hub に組み込まれ、単体のコマンド `mn1bridge` としても使えます |
| `macOS/MN1Front/` | `mn1front`。1 画面表示モードで起動するときの補助コマンドで、通常は使いません |
| `iOS/EABridge/` | MN1Bridge の本体（Objective-C） |
| `Unity/MN1Bridge/` | Unity プロジェクトに追加するファイル |
| `Unity/CubeSample/` | 設定画面付きのキューブのサンプル（スクリプトのみ。シーンは `tools/cube_sample.sh` が生成します） |
| `tools/` | ビルド、チェック、起動、テスト用のスクリプト |
| `tests/` | テスト（実機は不要） |

## ELF-MN1 本体の保護

MN1Hub の中継サーバーは、ELF-MN1 に Sony のランタイム以外からのデータが届かないように作られています。

- 中継サーバーが自分からコマンドを送ることはありません。
- 受け付けるのは、MN1Bridge を組み込んだアプリからの接続だけです。接続してきたプロセスを確かめ、それ以外の接続は断ります。
- アプリから届いたデータは、中身を解釈せず、変えずにそのまま ELF-MN1 に転送します。
- 通信の内容は記録せず、記録するのは転送したバイト数だけです。

## 外部との通信

MN1Hub と MN1Bridge は、利用状況の収集や送信を行いません。インターネットに接続するのは、次の証明書の確認のときだけです。

- アプリと MN1Hub の間は同じ Mac の中の TCP（127.0.0.1:47231）、MN1Hub と ELF-MN1 の間は USB で通信します。
- MN1Hub は、アプリのインストールや自動の再インストールを始める前と `--check` の実行時に、Mac にある開発用の証明書が取り消されていないかを Apple のサーバーに問い合わせます。確認は macOS の証明書検証機能で行います。
- 中継サーバーは 127.0.0.1 だけで待ち受けるので、ほかの機器からは接続できません。
- MN1Bridge の接続先は同じ Mac（127.0.0.0/8）に限られ、設定ファイルにほかの機器のアドレスを書いても接続しません。
- アプリのインストールに使う Xcode は、署名のために Apple のサーバーと通信します。

## Sony のソフトウェアの扱い

MN1Hub と MN1Bridge は、Sony の公式プラグインと iOS 用ランタイムを改変せずにそのまま使います。Sony のソフトウェアの逆アセンブルや逆コンパイルは行っておらず、それによって得たコードや情報もこのリポジトリには含まれていません。

- Sony のプラグインとランタイムのファイルは変更せず、このリポジトリにも含めていません。プラグインは、Sony の開発者サイトで利用条件に同意して各自で入手してください。
- MN1Bridge が実行時に置き換えるのは、Apple が公開している External Accessory フレームワークの API と、Unity が出力したアプリ側のコードのメソッドだけです。Sony のランタイムのコードには手を加えません。
- Sony のランタイムと ELF-MN1 の間のデータは、中身を解釈せず、変えずにそのまま中継します。MN1Hub と MN1Bridge は ELF-MN1 との通信の中身を扱わず、ELF-MN1 に自分からコマンドを送ることもありません。

Sony の使用許諾契約の条件は、入手するときに各自で確認してください。

## 制限事項

- 接続できるのは、MN1Bridge を組み込んでビルドしたアプリだけです。App Store で配布されている他社のアプリは使えません。
- MN1Bridge を組み込んだアプリは、App Store、TestFlight、Ad Hoc では配布できません。Apple の規約では、これらの方法で配布するアプリは公開されている API を Apple の定めた方法でしか使えず、MN1Bridge はこの条件を満たしていません。
- 無料の Apple ID で署名したアプリの使い道は、Apple の規約で、自分の開発とテスト、または個人的な非商用の使用に限られます。ビルドしたアプリ（`.app`）をほかの人に配ることもできません。
- アプリのインストールには Xcode を使うので、インストール中は Xcode のウィンドウが開きます。
- 無料の Apple ID で署名したアプリは、7 日ごとに再インストールが必要です。再インストールで Xcode が新しい証明書を作成すると、同じ Apple ID で署名したほかのアプリ（iPhone や iPad のアプリを含む）が開けなくなることがあります。自動の再インストールは初期状態ではオフです（[docs/HUB.md](docs/HUB.md) の「署名の有効期限」）。
- Mac の画面がロックされている間は、アプリを起動できません。
- アプリを起動したあとで ELF-MN1 をディスプレイとして接続した場合は、アプリを起動し直す必要があります。
- ゲームパッドでの操作は動作を確認していません。
- Mac 上の iOS アプリ向けの Info.plist 設定（`UIRequiresFullScreen` など）に依存しているので、今後の macOS や iOS で動作しなくなる可能性があります。

> [!NOTE]
> MN1Bridge は Mac 上で実行したときだけ動作し、同じアプリを iPhone・iPad で実行したときは何もしません。

## 動作確認環境

- Mac mini（M4）、MacBook Pro（M1）、macOS 26、Xcode 27
- Unity 6000.0.85f2、6000.3.27f1
- Sony srdisplay-unity-plugin v3.0.0
- ELF-MN1 の実機

## テスト

```bash
tools/run_tests.sh
```

## ライセンス

このリポジトリのコードとドキュメントは MIT ライセンスで公開しています。条文は [LICENSE](LICENSE) にあります。

Sony のプラグインと iOS 用ランタイムはこのライセンスの対象外で、Sony の使用許諾契約に従います。

> [!NOTE]
> Sony、ELF-MN1、Spatial Reality Display、Apple、Mac、macOS、iOS、iPhone、iPad、Xcode、App Store、Unity など、このリポジトリに記載されている会社名と製品名は、各社の商標または登録商標です。本文では ™ と ® を省略しています。
