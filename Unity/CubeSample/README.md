# キューブのサンプル

ELF-MN1 に回転するキューブを立体表示し、メインディスプレイのウィンドウに設定画面を表示するサンプルです。立体映像を Display 1、操作する UI を Display 0 に出す 2 画面構成のアプリを作るときの参考にしてください。

Sony のファイルは含まれていません。シーンは各自でインポートした Sony のプラグインの Prefab（`PortraitSRDisplayManager`）を使ってスクリプトが生成します。

## 内容

| ファイル | 内容 |
|---|---|
| `Assets/MN1CubeSample/Scripts/MN1SpinCube.cs` | キューブを回転させます |
| `Assets/MN1CubeSample/Scripts/MN1CubeSettings.cs` | Display 0 用のカメラと Canvas を作成し、設定パネルとプレビューを表示します |
| `Assets/MN1CubeSample/Editor/MN1CubeSampleSetup.cs` | シーン（`Assets/MN1CubeSample/Cube.unity`）を生成します |

メインディスプレイには、左側に設定パネル、右側にプレビューが表示されます。

![キューブのサンプルの設定画面](../../docs/img/cube-sample.png)

設定画面では、立体視のオン・オフ、回転の速さ、キューブの大きさ、中央のキューブの色、回転の停止と再開を変更できます。立体視は V キー、回転の停止と再開はスペースキーでも切り替えられます。変更した値は保存され、次回の起動時に復元されます。

立体視をオフにすると、視点の位置に合わせた描画は続けたまま、ELF-MN1 に平面の映像が表示されます。Sony のプラグインは変更せず、左目のカメラが描画した画像を合成の前に右目用の画像にコピーして実現しているため、URP（Universal Render Pipeline）を使うプロジェクトでだけ使えます（`MN1CubeSettings.cs` の「立体視のオン・オフ」）。

> [!NOTE]
> 設定画面の UI は実行時にスクリプトが uGUI で組み立てるので、Prefab やフォントのアセットは必要ありません。設定パネルがウィンドウに入りきらないときは、マウスのホイールでスクロールできます。画像は ELF-MN1 を接続していないときのものです。

## ビルド

コマンドでまとめて行う方法と、Unity エディターで 1 つずつ行う方法があり、どちらでも同じプロジェクトができます。

### コマンドで行う

リポジトリのルートで次のコマンドを実行すると、Unity プロジェクトの作成、Sony のプラグインのインポート、MN1Bridge の追加、シーンの生成、iOS 向けのビルドまでを行います。起動の方法は [docs/HUB.md](../../docs/HUB.md) にあります。

```bash
SRD_PACKAGE=~/Downloads/srdisplay-unity-plugin_v3.0.0.xxxxx.unitypackage TEAM=XXXXXXXXXX \
  tools/cube_sample.sh ~/UnityProjects/MN1Cube ~/UnityProjects/MN1Cube-iOS
```

### Unity エディターで行う

必要なもの（Unity のバージョン、iOS Build Support、Xcode など）は、[docs/UNITY.md](../../docs/UNITY.md) の「1. 準備」にあります。

#### 1. プロジェクトを作成する

Unity Hub の「New project」で、URP を使うテンプレート（Universal 3D など）を選んでプロジェクトを作成します。

#### 2. プラットフォームを iOS に切り替える

「File」→「Build Profiles」の Platforms の一覧で iOS を選び、「Switch Platform」を押します。iOS に「Active」と表示されれば切り替わっています。

![Build Profiles で iOS に切り替えたところ](../../docs/img/unity-build-profiles.png)

#### 3. Sony の SDK をインポートする

Sony の SDK（`srdisplay-unity-plugin_v3.0.0.xxxxx.unitypackage`）は、Sony の開発者サイトで利用条件に同意して入手します。

1. 「Assets」→「Import Package」→「Custom Package…」で、入手した unitypackage を選びます。
2. 表示された一覧のチェックをすべて入れたまま、「Import」を押します。

   ![Sony の unitypackage をインポートするときの一覧。赤い枠が Import ボタン](../../docs/img/unity-import-package.png)

インポートが終わると `Assets/SRDisplayUnityPlugin` フォルダができ、iOS 用のランタイムは `Assets/SRDisplayUnityPlugin/Plugins/iOS/libsmall_srd_runtime.a` に入ります。Sony のファイルは変更しないでください。

#### 4. 入力の設定を変える

「Edit」→「Project Settings」→「Player」の iOS タブを開き、「Other Settings」の Active Input Handling を「Both」にします。変更すると、Unity エディターの再起動を求められます。

![Active Input Handling を Both にしたところ](../../docs/img/unity-player-input.png)

> [!NOTE]
> Sony のサンプルは古い入力の仕組み（Input Manager）を使います。Unity 6 の URP テンプレートの初期値は新しい入力の仕組み（Input System）だけなので、変更しないと実行中にエラーが出続けます。

#### 5. MN1Bridge を追加する

リポジトリのルートで次のコマンドを実行します。シーンへの配置は必要ありません。追加されるファイルは [docs/UNITY.md](../../docs/UNITY.md) の「3. MN1Bridge の追加」にあります。

```bash
tools/install_unity_plugin.sh ~/UnityProjects/MN1Cube
```

#### 6. サンプルのスクリプトを追加する

このフォルダの `Assets/MN1CubeSample` を、Unity プロジェクトの `Assets` フォルダにコピーします。Finder から Unity の Project ウィンドウにドラッグしても構いません。

#### 7. シーンを生成する

Unity のメニューから「MN1 Cube Sample」→「Create Scene」を選ぶと、`Assets/MN1CubeSample/Cube.unity` が作成されて開きます。シーンには、Sony の `PortraitSRDisplayManager`（Prefab）、ライト、中央のキューブと小さなキューブ 2 つ、設定画面を作る `Settings` が入ります。

![生成されたシーンの Hierarchy](../../docs/img/unity-hierarchy.png)

キューブの色のマテリアルも同じフォルダに作成されます。

![MN1CubeSample フォルダの中身](../../docs/img/unity-cube-files.png)

立体表示する空間の大きさは、`PortraitSRDisplayManager` の Inspector にある SRD View Space Scale（40）で決まります。

![PortraitSRDisplayManager の Inspector。赤い枠が Scale と SRD View Space Scale](../../docs/img/unity-cube-manager.png)

> [!NOTE]
> Transform の Scale も 40 になっていますが、実行時に SRD View Space Scale の値で上書きされます。Console に「Sony の srdisplay-unity-plugin の unitypackage をインポートしてください」と表示された場合は、手順 3 からやり直してください。

#### 8. ビルドするシーンを設定する

「File」→「Build Profiles」の Scene List を、`MN1CubeSample/Cube` だけにチェックが入った状態にします。シーンの追加と削除は「Open Scene List」から行い、最初から入っている `Scenes/SampleScene` は外します。

![Scene List に Cube を設定したところ。赤い枠が Scene List と Build ボタン](../../docs/img/unity-cube-scenelist.png)

#### 9. Player Settings を設定する

[docs/UNITY.md](../../docs/UNITY.md) の「2. Unity プロジェクトの設定」の手順 4 のとおり、Signing Team ID と Automatically Sign、Target Device、Target minimum iOS Version を設定します。

#### 10. ビルドする

Build Profiles の「Build」を押して出力先のフォルダ（`~/UnityProjects/MN1Cube-iOS` など）を選び、Xcode プロジェクトが出力されたら次のコマンドでチェックします。

```bash
tools/check_unity_xcode.sh ~/UnityProjects/MN1Cube-iOS
```

起動するには、出力先のフォルダを MN1Hub に追加し、「インストール」、「起動」の順に押します。詳しくは [docs/HUB.md](../../docs/HUB.md) を参照してください。

## 既存のプロジェクトで使う

Sony のプラグインをインポート済みのプロジェクトでは、「Unity エディターで行う」の手順 6〜8 を行います。MN1Bridge を追加していない場合は、手順 5 も行ってください。
