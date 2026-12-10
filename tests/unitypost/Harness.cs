// MN1BridgeBuildProcessor の Xcode 部分（ApplyXcodeSettings）を Unity の外で動かす（tests/unitypost/run.sh）。
// Unity の実行環境（Debug.Log や PlayerSettings）には触れない部分だけを呼ぶ。
using System;
using System.Reflection;

static class Harness
{
    static int Main(string[] args)
    {
        var asm = Assembly.LoadFrom(args[0]);
        var type = asm.GetType("MN1Bridge.Editor.MN1BridgeBuildProcessor", true);
        var method = type.GetMethod("ApplyXcodeSettings", BindingFlags.NonPublic | BindingFlags.Static);
        if (method == null) { Console.Error.WriteLine("ApplyXcodeSettings がありません"); return 2; }
        method.Invoke(null, new object[] { args[1] });
        return 0;
    }
}
