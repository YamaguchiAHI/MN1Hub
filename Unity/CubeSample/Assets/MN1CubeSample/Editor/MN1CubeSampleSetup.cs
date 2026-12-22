// キューブのサンプルのシーンを作る（メニュー：MN1 Cube Sample > Create Scene）。
// シーンのファイルは置かず、ここで作る：Sony のプラグインの Prefab（PortraitSRDisplayManager）を使うが、
// Sony のファイルはこのリポジトリに入れられないため。先に Sony の unitypackage をインポートしておく。
// コマンドから：Unity -batchmode -quit -projectPath <プロジェクト> -executeMethod MN1CubeSample.Editor.Setup.CreateScene
using UnityEditor;
using UnityEditor.SceneManagement;
using UnityEngine;

namespace MN1CubeSample.Editor
{
    public static class Setup
    {
        public const string Folder = "Assets/MN1CubeSample";
        public const string ScenePath = Folder + "/Cube.unity";
        /// ELF-MN1 の「窓」の大きさ。Sony のモバイル用サンプルと同じ 40（この大きさのとき、1 辺 1 の箱が画面の幅の 3 分の 1 ほどに見える）。
        const float ViewSpaceScale = 40f;
        // 箱の大きさ（設定画面の「大きさ」が 1.00 倍のとき）。1.2 と 0.45 を基にした 0.7 倍
        const float BoxSize = 0.7f;
        const string ManagerPrefab = "Assets/SRDisplayUnityPlugin/Runtime/Prefabs/PortraitSRDisplayManager.prefab";

        [MenuItem("MN1 Cube Sample/Create Scene")]
        public static void CreateScene()
        {
            var prefab = AssetDatabase.LoadAssetAtPath<GameObject>(ManagerPrefab);
            if (prefab == null)
            {
                Debug.LogError("[MN1CubeSample] " + ManagerPrefab + " がありません。先に Sony の srdisplay-unity-plugin の unitypackage をインポートしてください");
                if (Application.isBatchMode) EditorApplication.Exit(2);
                return;
            }

            // メニューから実行したときは、前に作ったシーンを上書きしてよいかを確かめる
            if (!Application.isBatchMode && System.IO.File.Exists(ScenePath) &&
                !EditorUtility.DisplayDialog("MN1CubeSample", ScenePath + " と素材を作り直します。変更した内容は失われます。", "作り直す", "キャンセル")) return;

            // メニューから実行したときは、開いているシーンの保存を先に確かめる（新しいシーンに替えるので、保存していない変更が消える）
            if (!Application.isBatchMode && !EditorSceneManager.SaveCurrentModifiedScenesIfUserWantsTo()) return;
            var scene = EditorSceneManager.NewScene(NewSceneSetup.EmptyScene, NewSceneMode.Single);

            // ELF-MN1 の「窓」
            var manager = (GameObject)PrefabUtility.InstantiatePrefab(prefab);
            manager.name = "PortraitSRDisplayManager";
            manager.transform.position = Vector3.zero;
            // 大きさは Transform ではなく、マネージャーの SRDViewSpaceScale で決まる（Transform の大きさは、実行時にこの値で上書きされる）。
            // Sony の型を直接は使わず、名前で探して入れる（プラグインが無いときにも、このファイルがコンパイルできるように）
            var scaled = false;
            foreach (var component in manager.GetComponents<MonoBehaviour>())
            {
                var property = component != null ? component.GetType().GetProperty("SRDViewSpaceScale") : null;
                if (property == null || !property.CanWrite) continue;
                property.SetValue(component, ViewSpaceScale);
                EditorUtility.SetDirty(component);
                PrefabUtility.RecordPrefabInstancePropertyModifications(component);
                scaled = true;
            }
            if (!scaled) Debug.LogWarning("[MN1CubeSample] SRDViewSpaceScale を持つ部品が見つかりません。箱が見えないかもしれません");
            manager.transform.localScale = Vector3.one * ViewSpaceScale;

            var lightObject = new GameObject("Directional Light");
            var light = lightObject.AddComponent<Light>();
            light.type = LightType.Directional;
            light.intensity = 1.2f;
            // 影（シャドウマップ）は使わない。箱どうしは影を落とし合わない配置なので、影の効果は「自分の面に落ちる影」だけになる。
            // その影は、モバイル向けの既定の品質（解像度 1024・距離 50・ぼかしなし）では粗く、箱が回る途中で面の縁に
            // ギザギザの模様として出る。面の明暗は光の向きで決まるので、影を切っても見た目は変わらない
            light.shadows = LightShadows.None;
            lightObject.transform.rotation = Quaternion.Euler(50f, -30f, 0f);

            var cube = MakeBox("Cube", new Vector3(0f, 2.7f, 0.8f), BoxSize * 1.2f, new Color(0.20f, 0.62f, 0.95f));
            cube.AddComponent<MN1SpinCube>();
            // 奥行きが分かるように、小さい箱を手前と奥に 1 つずつ
            var near = MakeBox("Small Cube (near)", new Vector3(-0.85f, 1.35f, 0.5f), BoxSize * 0.45f, new Color(0.98f, 0.55f, 0.20f));
            near.AddComponent<MN1SpinCube>().DegreesPerSecond = new Vector3(0f, -70f, 25f);
            var far = MakeBox("Small Cube (far)", new Vector3(0.9f, 3.9f, 1.8f), BoxSize * 0.45f, new Color(0.45f, 0.85f, 0.45f));
            far.AddComponent<MN1SpinCube>().DegreesPerSecond = new Vector3(30f, 55f, 0f);

            // 設定画面（Display 0 に表示する。UI は実行時にコードで組み立てる）
            new GameObject("Settings").AddComponent<MN1CubeSettings>();

            EditorSceneManager.SaveScene(scene, ScenePath);
            AssetDatabase.SaveAssets();
            Debug.Log("[MN1CubeSample] シーンを作りました：" + ScenePath);
        }

        static GameObject MakeBox(string name, Vector3 position, float size, Color color)
        {
            var box = GameObject.CreatePrimitive(PrimitiveType.Cube);
            box.name = name;
            Object.DestroyImmediate(box.GetComponent<Collider>());
            box.transform.position = position;
            box.transform.localScale = Vector3.one * size;
            var shader = Shader.Find("Universal Render Pipeline/Lit") ?? Shader.Find("Standard");
            var material = new Material(shader) { color = color };
            AssetDatabase.CreateAsset(material, Folder + "/" + name.Replace(" ", "").Replace("(", "").Replace(")", "") + ".mat");
            box.GetComponent<Renderer>().sharedMaterial = material;
            return box;
        }
    }
}
