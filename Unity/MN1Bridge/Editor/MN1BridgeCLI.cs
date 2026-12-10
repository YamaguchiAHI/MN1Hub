// MN1Bridge：コマンドから iOS の Xcode プロジェクトを書き出す入口（tools/unity_ios.sh が使う。docs/UNITY.md）。
//
//   Unity -batchmode -quit -projectPath <P> -buildTarget iOS \
//         -executeMethod MN1Bridge.Editor.MN1BridgeCLI.BuildIOS -mn1Out <書き出し先> [-mn1Scene <シーン>] [-mn1Team <Team ID>] [-mn1BundleId <ID>]
//
// シーンを指定しなければ、Sony のモバイル用サンプル（Samples/Mobile/1_SimpleSample）のシーンを使う。
// Sony のプラグインのファイルには手を入れない（変えるのはこのプロジェクトの Player Settings だけ）。

using System;
using System.Linq;
using UnityEditor;
using UnityEditor.Build;
using UnityEditor.Build.Reporting;
using UnityEngine;

namespace MN1Bridge.Editor
{
    public static class MN1BridgeCLI
    {
        const string DefaultSceneFolder = "Assets/SRDisplayUnityPlugin/Samples/Mobile/1_SimpleSample";

        static string Arg(string name)
        {
            var args = Environment.GetCommandLineArgs();
            var i = Array.IndexOf(args, name);
            return i >= 0 && i + 1 < args.Length ? args[i + 1] : null;
        }

        public static void BuildIOS()
        {
            var output = Arg("-mn1Out");
            if (string.IsNullOrEmpty(output))
            {
                Debug.LogError("[MN1Bridge] -mn1Out（書き出し先）がありません");
                EditorApplication.Exit(2);
                return;
            }

            var scene = Arg("-mn1Scene");
            if (string.IsNullOrEmpty(scene) && string.IsNullOrEmpty(Arg("-mn1Scenes")))
            {
                scene = AssetDatabase.FindAssets("t:Scene", new[] { DefaultSceneFolder })
                    .Select(AssetDatabase.GUIDToAssetPath).OrderBy(p => p).FirstOrDefault();
            }
            if (string.IsNullOrEmpty(scene) && string.IsNullOrEmpty(Arg("-mn1Scenes")))
            {
                Debug.LogError("[MN1Bridge] シーンが見つかりません（Sony のプラグインが入っていない？）。-mn1Scene で指定してください");
                EditorApplication.Exit(2);
                return;
            }

            // Mac では iPad 扱いにしないと描画が 1334×750 に固定される（HOW_IT_WORKS.md）
            PlayerSettings.iOS.targetDevice = iOSTargetDevice.iPhoneAndiPad;
            // SDK の iOS 用ランタイムは iOS 26.5 向けにビルドされている（HOW_IT_WORKS.md）
            PlayerSettings.iOS.targetOSVersionString = "26.5";
            var bundleId = Arg("-mn1BundleId");
            if (!string.IsNullOrEmpty(bundleId))
            {
                PlayerSettings.SetApplicationIdentifier(NamedBuildTarget.iOS, bundleId);
            }
            var team = Arg("-mn1Team");
            if (!string.IsNullOrEmpty(team))
            {
                PlayerSettings.iOS.appleDeveloperTeamID = team;
                PlayerSettings.iOS.appleEnableAutomaticSigning = true;
            }

            // 複数のシーンを入れるとき：-mn1Scenes A.unity,B.unity,…（最初のシーンから始まる）
            var sceneList = new[] { scene };
            var many = Arg("-mn1Scenes");
            if (!string.IsNullOrEmpty(many))
            {
                sceneList = many.Split(',').Select(x => x.Trim()).Where(x => x.Length > 0).ToArray();
                foreach (var one in sceneList)
                {
                    if (!System.IO.File.Exists(one))
                    {
                        Debug.LogError($"[MN1Bridge] シーンがありません：{one}");
                        EditorApplication.Exit(2);
                        return;
                    }
                }
                scene = string.Join("、", sceneList);
            }
            var product = Arg("-mn1ProductName");
            if (!string.IsNullOrEmpty(product)) PlayerSettings.productName = product;

            Debug.Log($"[MN1Bridge] iOS の Xcode プロジェクトを書き出します：シーン {scene} → {output}");
            var report = BuildPipeline.BuildPlayer(new BuildPlayerOptions
            {
                scenes = sceneList,
                locationPathName = output,
                target = BuildTarget.iOS,
                targetGroup = BuildTargetGroup.iOS,
                options = BuildOptions.None,
            });
            var ok = report.summary.result == BuildResult.Succeeded;
            Debug.Log($"[MN1Bridge] 書き出し：{report.summary.result}（警告 {report.summary.totalWarnings}、エラー {report.summary.totalErrors}）");
            EditorApplication.Exit(ok ? 0 : 1);
        }
    }
}
