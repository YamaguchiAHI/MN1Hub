// MN1Bridge：Unity の iOS ビルドを「My Mac (Designed for iPad)」で ELF-MN1 に出すための、ビルド後の設定。
// docs/HOW_IT_WORKS.md・docs/UNITY.md。Sony のプラグインのファイルには手を入れない（足すのは Info.plist と Xcode の設定だけ）。
//
// - Info.plist：UIRequiresFullScreen・UISupportsTrueScreenSizeOnMac・UILaunchToFullScreenByDefaultOnMac（画素 1 対 1）
// - Xcode：アプリのターゲットで「Designed for iPhone/iPad の Mac 実行」を有効にする
// - 確認：iPad を含むビルドか、名乗りの設定ファイルが StreamingAssets にあるか
//
// EA のプロトコル（jp.co.sony.srd）は Sony のプラグインのビルド後処理が Info.plist に足す。

#if UNITY_IOS
using System.IO;
using UnityEditor;
using UnityEditor.Callbacks;
using UnityEditor.iOS.Xcode;
using UnityEngine;

namespace MN1Bridge.Editor
{
    public static class MN1BridgeBuildProcessor
    {
        // Sony のプラグインの後処理（1000）の後に動く
        [PostProcessBuild(1100)]
        public static void OnPostProcessBuild(BuildTarget target, string pathToBuiltProject)
        {
            if (target != BuildTarget.iOS)
            {
                return;
            }

            ApplyXcodeSettings(pathToBuiltProject);

            if (PlayerSettings.iOS.targetDevice == iOSTargetDevice.iPhoneOnly)
            {
                Debug.LogWarning("[MN1Bridge] Target Device が iPhone Only です。Mac では iPhone 扱いだと描画が 1334×750 に固定され、" +
                                 "立体に見えません。Player Settings → iOS → Target Device を iPhone + iPad にしてください。");
            }

            var streaming = Application.streamingAssetsPath;
            if (!File.Exists(Path.Combine(streaming, "MN1Accessory.local.json")) &&
                !File.Exists(Path.Combine(streaming, "MN1Accessory.json")))
            {
                Debug.LogWarning("[MN1Bridge] Assets/StreamingAssets に MN1Accessory.json がありません。" +
                                 "差し替え部品は仮の名乗りで動きます（tools/install_unity_plugin.sh が置きます）。");
            }

            Debug.Log("[MN1Bridge] Mac で ELF-MN1 に出すための設定を入れました：" + pathToBuiltProject);
        }

        // Info.plist と Xcode の設定だけを書き換える（Unity の実行環境に頼らないので、Unity の外でも試せる：tests/unitypost）
        internal static void ApplyXcodeSettings(string pathToBuiltProject)
        {
            var plistPath = Path.Combine(pathToBuiltProject, "Info.plist");
            var plist = new PlistDocument();
            plist.ReadFromFile(plistPath);
            var root = plist.root;
            root.SetBoolean("UIRequiresFullScreen", true);            // 画面分割・大きさ変更に対応しない（下の 2 つの前提）
            root.SetBoolean("UISupportsTrueScreenSizeOnMac", true);   // 全画面のとき、描いた 1 画素を画面の 1 画素に
            root.SetBoolean("UILaunchToFullScreenByDefaultOnMac", true);
            plist.WriteToFile(plistPath);

            var projectPath = PBXProject.GetPBXProjectPath(pathToBuiltProject);
            var project = new PBXProject();
            project.ReadFromFile(projectPath);
            var mainTarget = project.GetUnityMainTargetGuid();
            project.SetBuildProperty(mainTarget, "SUPPORTS_MAC_DESIGNED_FOR_IPHONE_IPAD", "YES");
            project.WriteToFile(projectPath);
        }
    }
}
#endif
