import AppKit

// 手動の再インストールの流れのテスト：新しい証明書が作られそうなときは、Xcode を動かさずに利用者の返事を待つ。
// この Mac に無い架空の開発チームのプロジェクトを使うので、必ず警告になる。キーチェーンは読むだけ。Xcode も実機も使わない。
//   tests/hubinstall/run.sh

var failures = 0, passed = 0
func check(_ ok: Bool, _ message: String) {
    if ok { passed += 1 } else { failures += 1; print("  ✗ \(message)") }
}

@MainActor func wait(_ seconds: TimeInterval, until done: @MainActor () -> Bool) {
    let end = Date().addingTimeInterval(seconds)
    while !done(), Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
}

MainActor.assumeIsolated {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("mn1hub-install-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: folder) }
    let project = folder.appendingPathComponent("Unity-iPhone.xcodeproj")
    try! FileManager.default.createDirectory(at: project, withIntermediateDirectories: true)
    try! Data("""
    { archiveVersion = 1; objectVersion = 54; objects = {
    P = {isa = PBXProject; buildConfigurationList = LP; targets = (T);};
    LP = {isa = XCConfigurationList; buildConfigurations = ();};
    T = {isa = PBXNativeTarget; buildConfigurationList = LT; productType = "com.apple.product-type.application";};
    LT = {isa = XCConfigurationList; buildConfigurations = (C);};
    C = {isa = XCBuildConfiguration; name = Release; buildSettings = {DEVELOPMENT_TEAM = "ZZZZZ99999"; PRODUCT_BUNDLE_IDENTIFIER = "com.example.none";};};
    }; rootObject = P; }
    """.utf8).write(to: project.appendingPathComponent("project.pbxproj"))

    let model = HubModel()
    let app = HubApp(name: "テスト", kind: .xcodeProject, path: folder.path)
    model.rows = [HubRow(app: app)]
    @MainActor func started() -> Bool { model.log.contains { $0.text.contains("をインストールします") } }

    model.install(app.id)
    check(model.rows[0].busy != nil, "調べている間は、処理中と表示する")
    model.install(app.id)   // 調べている途中で、もう一度押した
    wait(60) { model.pendingInstall != nil || started() }
    check(model.pendingInstall?.id == app.id, "新しい証明書が作られそうなら、返事を待つ")
    check(model.pendingInstall?.reason.contains("有効な開発用の証明書がありません") == true, "理由が付いている")
    check(!started() && model.rows[0].busy == nil, "返事の前には、ビルドを始めない")

    model.install(app.id)   // 返事を待っている間に、もう一度押した
    check(!started() && model.rows[0].busy == nil, "返事を待っている間は、押しても始めない")

    if let pending = model.pendingInstall { model.answerPendingInstall(pending, start: false) }
    wait(1) { started() }
    check(model.pendingInstall == nil && !started(), "「キャンセル」なら、ビルドを始めない")
    check(model.log.contains { $0.text.contains("取りやめました") }, "取りやめたことをログに出す")

    model.rows[0].busy = "インストールしています…"
    model.remove(app.id)
    check(model.rows.count == 1, "処理中の行は、一覧から削除しない")
    model.rows[0].busy = nil

    // Xcode に渡す AppleScript に、文法の誤りが無い（コンパイルだけ。実行はしない。Xcode の用語を使うので Xcode が要る）
    if NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode") != nil {
        for (i, script) in HubXcode.scripts.enumerated() {
            let result = HubInstall.run("/usr/bin/osacompile", ["-o", folder.appendingPathComponent("\(i).scpt").path, "-e", script], timeout: 60)
            check(result.status == 0, "AppleScript \(i + 1) の文法：\(result.error)")
        }
    }

    // Xcode に聞いた結果：使っている最中か、確かめられないときは始めない
    check(HubXcode.blocked(status: 0, output: "\n", error: "") == nil, "使っていなければ始める")
    check(HubXcode.blocked(status: 0, output: "busy\n", error: "")?.contains("実行中かビルド中です") == true, "使っている最中なら始めない")
    check(HubXcode.blocked(status: 15, output: "", error: "")?.contains("確認できませんでした") == true, "返事が無いまま時間切れになったら始めない")
    check(HubXcode.blocked(status: 1, output: "", error: "execution error: (-1743)")?.contains("オートメーション") == true, "許可が無ければ、許可のしかたを知らせる")
}
print("合格 \(passed) 件、不合格 \(failures) 件")
exit(failures == 0 ? 0 : 1)
