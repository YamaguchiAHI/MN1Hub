// Mac（My Mac (Designed for iPad)）で動かしたとき、起動後に ELF-MN1 へ自動で接続する（docs/UNITY.md）。
// Sony のモバイル用サンプルは「Connect to Spatial Reality Display」ボタンを押すまで接続しない。
// Mac ではボタンを押す人がいないことが多いので、そのボタンと同じ処理（AppController.OnConnectToSRDButtonCliked）を呼ぶ。
// AppController が無いシーンでは PortraitSRDManager.ConnectAsync() を呼ぶ。
// 接続したあとで ELF-MN1 が見えなくなったら（ケーブルを抜いた、MN1Hub を終了した）、また見えるのを待って、つなぎ直す。
// Sony のファイルには手を入れず、型とメソッドは名前で探して呼ぶ（リフレクション）。
// 止めるとき：Xcode のスキームの環境変数で MN1_AUTO_CONNECT=off。iPhone・iPad では何もしない（Mac 以外で試すときは MN1_AUTO_CONNECT=on）。
// ログ：MN1Bridge 自身の記録と、警告・エラーを、[Unity] を付けてシステムログへ出す（Unity 自身が出す行は、日本語が文字化けする）。
//       アプリの Debug.Log も全部 [Unity] 付きで出すときは MN1_UNITY_LOG=all、出さないときは off。
#if UNITY_IOS && !UNITY_EDITOR
using System;
using System.Collections;
using System.Collections.Generic;
using System.Reflection;
using UnityEngine;

namespace MN1Bridge
{
    public sealed class MN1AutoConnect : MonoBehaviour
    {
        const float WaitDeviceSeconds = 30f;
        const int MaxAttempts = 6;
        static bool _done;
        static bool _logAll;
        // 名前で探した型の覚え書き。接続を待つ間は 0.5 秒ごとに調べるので、毎回すべての型を走査しない
        static readonly Dictionary<string, Type> _types = new Dictionary<string, Type>();
        static PropertyInfo _deviceCount;   // Sony の SRDApplicationContext.ConnectedDeviceCount（一度探したら覚える）
        static bool _deviceCountSearched;

        [System.Runtime.InteropServices.DllImport("__Internal")]
        static extern void MN1EABridgeUnityLog(string message);

        [System.Runtime.InteropServices.DllImport("__Internal")]
        [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.I1)]
        static extern bool MN1EABridgeIsInstalled();

        [System.Runtime.InteropServices.DllImport("__Internal")]
        [return: System.Runtime.InteropServices.MarshalAs(System.Runtime.InteropServices.UnmanagedType.I1)]
        static extern bool MN1EABridgeIsHostReady();

        [RuntimeInitializeOnLoadMethod(RuntimeInitializeLoadType.AfterSceneLoad)]
        static void Boot()
        {
            var env = Environment.GetEnvironmentVariable("MN1_AUTO_CONNECT") ?? "";
            // Mac 上の iOS アプリかは、差し替え部品が入ったかで見る（部品は isiOSAppOnMac のときだけ入る）。
            // SystemInfo.deviceModel は Mac 上でも iPad の機種名を返すことがあるので使わない
            bool onMac;
            try { onMac = MN1EABridgeIsInstalled(); } catch { onMac = false; }
            var logMode = Environment.GetEnvironmentVariable("MN1_UNITY_LOG") ?? "";
            _logAll = logMode == "all";
            if (onMac && logMode != "off")
            {
                // Unity のログを、読める形でシステムログにも出す（差し替え部品の MN1EABridgeUnityLog）。
                // Unity 自身もログをシステムログへ出すが、日本語が文字化けして、log show で確かめにくい。
                // 全部を 2 重に出さないよう、既定では MN1Bridge 自身の記録（[MN1 で始まる行）と、警告・エラーだけにする
                Application.logMessageReceivedThreaded += (message, stack, type) =>
                {
                    if (type == LogType.Log && !_logAll && !(message != null && message.StartsWith("[MN1", StringComparison.Ordinal))) return;
                    try { MN1EABridgeUnityLog(type == LogType.Log ? message : $"{type}: {message}"); } catch { }
                };
            }
            if (onMac && Application.targetFrameRate <= 0)
            {
                // iOS 向けのビルドは、目標のフレームレートを決めないと 30 fps に抑えられる（Unity の既定）。
                // アプリが自分で決めていなければ、ELF-MN1 の 60 Hz に合わせる（Sony のモバイル用サンプルは自分で 60 にしている）
                Application.targetFrameRate = 60;
            }
            if (env == "off" || (!onMac && env != "on"))
            {
                Debug.Log($"[MN1AutoConnect] 自動接続はしません（deviceModel={SystemInfo.deviceModel}, MN1_AUTO_CONNECT={env}）");
                return;
            }
            var go = new GameObject("MN1AutoConnect") { hideFlags = HideFlags.HideAndDontSave };
            DontDestroyOnLoad(go);
            go.AddComponent<MN1AutoConnect>();
        }

        static Type FindType(string fullOrShortName)
        {
            if (_types.TryGetValue(fullOrShortName, out var known)) return known;
            Type found = null;
            foreach (var asm in AppDomain.CurrentDomain.GetAssemblies())
            {
                Type[] types;
                try { types = asm.GetTypes(); } catch (ReflectionTypeLoadException e) { types = e.Types; }
                foreach (var t in types)
                    if (t != null && (t.FullName == fullOrShortName || t.Name == fullOrShortName)) { found = t; break; }
                if (found != null) break;
            }
            _types[fullOrShortName] = found;   // 無かったことも覚える（型は起動後に増えない）
            return found;
        }

        /// 見えている ELF-MN1 の数。Sony のプラグインが無くて調べられないときは -1。
        static int ConnectedDeviceCount()
        {
            if (!_deviceCountSearched)
            {
                _deviceCountSearched = true;
                var ctx = FindType("SRD.Core.SRDApplicationContext") ?? FindType("SRDApplicationContext");
                _deviceCount = ctx?.GetProperty("ConnectedDeviceCount", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Static);
            }
            if (_deviceCount == null) return -1;
            try { return Convert.ToInt32(_deviceCount.GetValue(null)); } catch { return -1; }
        }

        static bool HostReady()
        {
            try { return MN1EABridgeIsHostReady(); } catch { return true; }
        }

        // 調べるとき（MN1_UNITY_LOG=all）だけ：接続のしばらく後に、Unity が何をどの画面へ描いているかを残す（立体の映像が出ないときの手がかり）
        IEnumerator DumpLater()
        {
            yield return new WaitForSecondsRealtime(6f);
            var sb = new System.Text.StringBuilder();
            for (int i = 0; i < Display.displays.Length; i++)
            {
                var d = Display.displays[i];
                sb.Append($" 画面[{i}] active={d.active} system={d.systemWidth}×{d.systemHeight} rendering={d.renderingWidth}×{d.renderingHeight};");
            }
            foreach (var c in FindObjectsByType<Camera>(FindObjectsInactive.Include, FindObjectsSortMode.None))
                sb.Append($" カメラ「{c.name}」display={c.targetDisplay} enabled={c.isActiveAndEnabled} target={(c.targetTexture ? c.targetTexture.width + "×" + c.targetTexture.height : "画面")};");
            foreach (var c in FindObjectsByType<Canvas>(FindObjectsInactive.Include, FindObjectsSortMode.None))
                if (c.isRootCanvas) sb.Append($" Canvas「{c.name}」mode={c.renderMode} display={c.targetDisplay} enabled={c.isActiveAndEnabled} pixelRect={c.pixelRect} renderingDisplaySize={c.renderingDisplaySize} scale={c.scaleFactor};");
            foreach (var r in FindObjectsByType<UnityEngine.UI.RawImage>(FindObjectsInactive.Include, FindObjectsSortMode.None))
            {
                var corners = new Vector3[4];
                r.rectTransform.GetWorldCorners(corners);
                sb.Append($" RawImage「{r.name}」canvas=「{(r.canvas ? r.canvas.name : "-")}」tex={(r.texture ? r.texture.width + "×" + r.texture.height : "無し")} 角={corners[0]}〜{corners[2]} 回転={r.rectTransform.eulerAngles};");
            }
            sb.Append($" Screen={Screen.width}×{Screen.height} orientation={Screen.orientation};");
            Debug.Log("[MN1AutoConnect] 描画のようす:" + sb);
        }

        IEnumerator Start()
        {
            if (_done) yield break;
            _done = true;
            var poll = new WaitForSecondsRealtime(0.5f);
            while (true)
            {
                // 1. 本体が見えるまで待つ（差し替え部品が中継アプリにつながり、Sony のランタイムがアクセサリを見つけるまで）
                var t0 = Time.realtimeSinceStartup;
                var warned = false;
                int count;
                while ((count = ConnectedDeviceCount()) < 1)
                {
                    if (!warned && Time.realtimeSinceStartup - t0 > WaitDeviceSeconds)
                    {
                        if (count < 0)
                        {
                            Debug.LogWarning("[MN1AutoConnect] Sony のプラグイン（SRDApplicationContext）が見つからないので、自動接続しません");
                            yield break;
                        }
                        warned = true;
                        Debug.LogWarning($"[MN1AutoConnect] {WaitDeviceSeconds} 秒待っても ELF-MN1 が見えません。見えたら接続します");
                    }
                    yield return poll;
                }
                yield return new WaitForSecondsRealtime(1f);   // サンプルの Start（ボタンの準備）が済むのを待つ

                // 2. アプリの画面の準備ができるまで待つ（1 画面の形では、アプリの画面が ELF-MN1 と同じ画素数になるまで）。
                //    先に接続すると、立体の映像のウィンドウが別の大きさで作られ、画素が 1 対 1 にならない
                var waited = 0f;
                while (!HostReady())
                {
                    if (waited % 10f < 0.5f)
                        Debug.Log("[MN1AutoConnect] アプリの画面が ELF-MN1 の大きさになるのを待っています（ELF-MN1 の画面で全画面にすると接続します）");
                    yield return poll;
                    waited += 0.5f;
                }
                yield return new WaitForSecondsRealtime(1f);
                Debug.Log($"[MN1AutoConnect] アプリの画面が ELF-MN1 の大きさになりました（Display 0 = {Display.displays[0].systemWidth}×{Display.displays[0].systemHeight}、Display.displays = {Display.displays.Length} 個）");

                // 3. 接続する。Sony のランタイムは、初期化が 5 秒で終わらないと「USB permission denied」で諦めることがある
                //    （2026-11-22、起動し直した直後に時々起きた）。つながるまで、間を置いて何度かやり直す
                for (int attempt = 1; attempt <= MaxAttempts; attempt++)
                {
                    if (IsConnected() || ConnectedDeviceCount() < 1) break;   // 途中で本体が見えなくなったら、1 へ戻る
                    Debug.Log($"[MN1AutoConnect] ELF-MN1 へ接続します（{attempt} 回目）");
                    if (!InvokeConnect()) break;
                    var t = Time.realtimeSinceStartup;
                    while (!IsConnected() && Time.realtimeSinceStartup - t < 12f)
                        yield return poll;
                }
                var connected = IsConnected();
                Debug.Log(connected ? "[MN1AutoConnect] ELF-MN1 につながりました" : "[MN1AutoConnect] ELF-MN1 につながりませんでした（Connect ボタンでやり直せます）");
                if (connected && _logAll) StartCoroutine(DumpLater());

                // 4. 本体が見えている間は、何もしない。見えなくなったら（ケーブルを抜いた、MN1Hub を終了した）、1 へ戻り、
                //    また見えたときにつなぎ直す。本体が見えたまま切れたとき（アプリの画面から切断した、など）は、つなぎ直さない
                while (ConnectedDeviceCount() >= 1)
                    yield return poll;
                Debug.Log("[MN1AutoConnect] ELF-MN1 が見えなくなりました。見えたら、つなぎ直します");
            }
        }

        static Type ManagerType() => FindType("SRD.Core.PortraitSRDManager") ?? FindType("PortraitSRDManager");

        static bool IsConnected()
        {
            var mgrType = ManagerType();
            if (mgrType == null) return false;
            foreach (var mgr in FindObjectsByType(mgrType, FindObjectsInactive.Include, FindObjectsSortMode.None))
            {
                var p = mgrType.GetProperty("IsConnectionActive", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance);
                try { if (p != null && (bool)p.GetValue(mgr)) return true; } catch { }
            }
            return false;
        }

        // Connect ボタンと同じ処理（AppController.OnConnectToSRDButtonCliked）。無ければ PortraitSRDManager.ConnectAsync()
        static bool InvokeConnect()
        {
            var appType = FindType("AppController");
            var app = appType != null ? FindFirstObjectByType(appType) : null;
            var m = appType?.GetMethod("OnConnectToSRDButtonCliked", BindingFlags.Public | BindingFlags.NonPublic | BindingFlags.Instance);
            if (app != null && m != null)
            {
                m.Invoke(app, null);
                return true;
            }
            var mgrType = ManagerType();
            UnityEngine.Object mgr = null;
            if (mgrType != null)
                foreach (var o in FindObjectsByType(mgrType, FindObjectsInactive.Include, FindObjectsSortMode.None)) { mgr = o; break; }
            var connect = mgrType?.GetMethod("ConnectAsync", BindingFlags.Public | BindingFlags.Instance, null, Type.EmptyTypes, null);
            if (mgr != null && connect != null)
            {
                connect.Invoke(mgr, null);
                return true;
            }
            Debug.LogWarning("[MN1AutoConnect] AppController も PortraitSRDManager も見つからないので、自動接続しません");
            return false;
        }
    }
}
#endif
