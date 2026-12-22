import AppKit
import SwiftUI
import UniformTypeIdentifiers

// MN1Hub：Mac で ELF-MN1 用の iOS アプリを選んで起動するアプリ。
//   - 中継を中で動かす。ターミナルは要らない
//   - 起動の前に ELF-MN1 の画面を「いま使っている画面」にして、Xcode を通さずに起動する
//   - 署名の期限が近いアプリを知らせる（設定をオンにすると、条件がそろったときだけ自動で再インストールする）
// コマンドからも使える：
//   MN1Hub --check                 状態と登録したアプリを表示して終わる（画面なし）
//   MN1Hub --add <場所>            登録して終わる（Xcode プロジェクトのフォルダか、入れてある .app）
//   MN1Hub --launch <名前>         起動したら、そのアプリを起動する
//   MN1Hub --install <名前>        起動したら、そのアプリを入れ直す
//   MN1Hub --install-project <場所> [--allow-new-certificate]
//                                  画面を出さずに Xcode でインストールし、インストール先を標準出力に書いて終わる（tools/run_unity_on_mac.sh 用）。
//                                  新しい証明書が作られるおそれがあるときは、何もせずに終了コード 3 で終わる

@main
enum HubMain {
    static func main() {
        // 相手のいなくなったパイプやソケットへ書いても、プロセスごと終わらないようにする
        signal(SIGPIPE, SIG_IGN)
        let arguments = CommandLine.arguments
        if arguments.contains("--check") {
            check()
            exit(0)
        }
        if let i = arguments.firstIndex(of: "--add"), i + 1 < arguments.count {
            let added = MainActor.assumeIsolated { () -> Bool in
                let model = HubModel()
                model.loadRows()
                return model.add(path: arguments[i + 1])
            }
            exit(added ? 0 : 1)
        }
        if let i = arguments.firstIndex(of: "--install-project"), i + 1 < arguments.count {
            installProject(arguments[i + 1], allowNewCertificate: arguments.contains("--allow-new-certificate"))
        }
        if let i = arguments.firstIndex(of: "--snapshot"), i + 1 < arguments.count {
            MainActor.assumeIsolated { snapshot(to: arguments[i + 1]) }
            exit(0)
        }
        HubUI.main()
    }

    /// 画面のようすを画像にする（見た目の確かめ用。ウィンドウは出さず、中継も始めない）。
    @MainActor
    static func snapshot(to path: String) {
        _ = NSApplication.shared
        let model = HubModel()
        model.loadRows()
        model.refresh()
        model.checkExpiry(renew: false)
        model.relayText = "（スナップショット用：中継サーバーは起動していません）"
        model.say("スナップショットを保存しました")
        let view = NSHostingView(rootView: HubView(model: model).frame(width: 700, height: 660).background(Color(nsColor: .windowBackgroundColor)))
        view.frame = NSRect(x: 0, y: 0, width: 700, height: 660)
        let window = NSWindow(contentRect: view.frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        view.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(1.0))
        guard let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
        view.cacheDisplay(in: view.bounds, to: rep)
        try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: path))
    }

    /// 画面を出さずに、Xcode でインストールする。手動の「再インストール」と同じ確認と処理を使う。
    static func installProject(_ path: String, allowNewCertificate: Bool) -> Never {
        func say(_ text: String) { try? FileHandle.standardError.write(contentsOf: Data((text + "\n").utf8)) }
        let app = HubApp(name: "", kind: .xcodeProject, path: URL(fileURLWithPath: path).standardizedFileURL.path)
        guard let project = HubInstall.xcodeproj(for: app) else {
            say("エラー: \(path) に Xcode プロジェクト（.xcodeproj）がありません")
            exit(1)
        }
        let cancel = HubCancel()
        // 途中で Ctrl-C を押したり、ターミナルのウィンドウを閉じたりしたら、Xcode のビルドを止めてから終わる
        let signals = [SIGINT, SIGTERM, SIGHUP].map { number in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler { say("中止しています…"); cancel.cancel() }
            source.resume()
            return source
        }
        Thread {
            switch HubSigning.inspectRisk(project: project, install: HubInstall.installURL(for: app)) {
            case .newCertificate(let reason) where !allowNewCertificate:
                say("確認: \(reason)\n続けると、Xcode が新しい証明書を作ることがあります。無料の Apple ID では前の証明書が取り消され、同じ Apple ID で署名したほかのアプリ（iPhone のアプリも含む）が、インストールし直すまで開けなくなります。")
                exit(3)
            case .none(asksForKey: true):
                say("署名のときに、キーチェーンの鍵の使用を許可する画面が出ることがあります。Mac のパスワードを入力して「常に許可」を押してください")
            default: break
            }
            say("Xcode でビルドしてインストールします（初回は数分かかります）…")
            let team = HubSigning.team(project: project, install: HubInstall.installURL(for: app))
            let before = team.map(HubSigning.certificates(team:)) ?? []
            let result = HubXcode.installByRunning(project: project, cancel: cancel)
            if let team, !HubSigning.certificates(team: team).subtracting(before).isEmpty {
                say("注意: Xcode が新しい証明書を作成しました。同じ Apple ID で署名したほかのアプリが開けないときは、再インストールしてください")
            }
            switch result {
            case .success(let outer):
                print(outer.path)
                exit(0)
            case .failure(let error):
                say("エラー: \(error.message)")
                exit(1)
            }
        }.start()
        withExtendedLifetime(signals) { RunLoop.main.run() }
        exit(1)
    }

    static func check() {
        let device = IOKitPortSource().currentDevice()
        print("ELF-MN1（USB）：\(device.map { "接続されています（\($0.id)）" } ?? "見つかりません")")
        print("ELF-MN1（ディスプレイ）：\(HubScreens.target().map { $0.screen.localizedName + ($0.confirmed ? "" : "（ELF-MN1 か確認できません）") } ?? "見つかりません")")
        print("画面のロック：\(HubScreens.isLocked ? "ロック中" : "なし")")
        for identity in HubSigning.identities() {
            let status = ["有効", "取り消し済み", "期限切れ", "失効を確認できません"][[.valid, .revoked, .expired, .unknown].firstIndex(of: identity.status) ?? 3]
            print("開発用の証明書：\(status)、Xcode から\(identity.key.xcode ? "使えます" : "使えません")\(identity.key.codesign ? "" : "、署名のときに鍵の許可が必要です")")
        }
        let apps = HubStore.load()
        print("自動の再インストール：\(HubSettings.load().automaticReinstall ? "オン" : "オフ")")
        print("登録済みのアプリ：\(apps.count) 個（\(HubStore.file.path)）")
        let dates = DateFormatter()
        dates.dateFormat = "yyyy-MM-dd HH:mm"
        for app in apps {
            let install = HubInstall.installURL(for: app)
            let expiry = install.flatMap { HubInstall.profileExpiry(of: $0) }
            print("- \(app.name)［\(app.kind == .xcodeProject ? "Xcode プロジェクト" : "インストール済みのアプリ")］\(app.bundleID ?? "バンドル ID 不明")")
            print("    パス：\(app.path)")
            print("    インストール先：\(install?.path ?? "未インストール")")
            if let install { print("    MN1Bridge：\(HubInstall.hasBridge(install) ? "あり" : "見つかりません")") }
            if app.kind == .xcodeProject, let project = HubInstall.xcodeproj(for: app) {
                switch HubSigning.inspectRisk(project: project, install: install) {
                case .none(let asksForKey): print("    再インストール：いまの証明書を使えます\(asksForKey ? "（キーチェーンの許可の画面が出ることがあります）" : "")")
                case .newCertificate(let reason): print("    再インストール：新しい証明書が作られるおそれがあります。\(reason)")
                }
            }
            if let expiry { print("    署名の期限：\(dates.string(from: expiry))（\(MainActor.assumeIsolated { HubModel.days(expiry) })）") }
        }
    }
}

final class HubDelegate: NSObject, NSApplicationDelegate {
    var model: HubModel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }

    /// インストールの途中なら、Xcode を止めてから終了する。止まらないときも、90 秒で終了する。
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        var replied = false
        func reply() {
            guard !replied else { return }
            replied = true
            sender.reply(toApplicationShouldTerminate: true)
        }
        // done は、あとでメインの実行ループから呼ばれる（ここで返す前には呼ばれない）
        guard MainActor.assumeIsolated({ model?.stopInstall(whenDone: reply) }) == true else { return .terminateNow }
        let timer = Timer(timeInterval: 90, repeats: false) { _ in reply() }
        RunLoop.main.add(timer, forMode: .common)
        return .terminateLater
    }

    func applicationWillTerminate(_ notification: Notification) {
        MainActor.assumeIsolated { model?.stopRelay() }
    }
}

struct HubUI: App {
    @NSApplicationDelegateAdaptor(HubDelegate.self) var delegate
    @StateObject private var model = HubModel()

    var body: some Scene {
        // ウィンドウは 1 枚だけ（Window）。WindowGroup だと「新規ウィンドウ」で 2 枚目が開き、中継やタイマーを二重に始めてしまう
        Window("MN1Hub", id: "main") {
            HubView(model: model)
                .frame(minWidth: 620, minHeight: 580)
                .onAppear {
                    delegate.model = model
                    // 始めるのも、起動時の引数（--launch など）を実行するのも、最初の 1 回だけ
                    if model.start() { runArguments() }
                }
        }
        .commands { CommandGroup(replacing: .newItem) {} }
    }

    /// --launch <名前>、--install <名前>
    private func runArguments() {
        let arguments = CommandLine.arguments
        for (flag, action) in [("--install", model.install), ("--launch", model.launch)] as [(String, (UUID) -> Void)] {
            guard let i = arguments.firstIndex(of: flag), i + 1 < arguments.count else { continue }
            if let row = model.row(named: arguments[i + 1]) {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1) { action(row.id) }
            } else {
                model.say("「\(arguments[i + 1])」という名前のアプリは登録されていません")
            }
        }
    }
}

struct HubView: View {
    @ObservedObject var model: HubModel
    @State private var dropTargeted = false
    @State private var confirmingAutomatic = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            GroupBox("接続状態") {
                VStack(alignment: .leading, spacing: 6) {
                    status("ELF-MN1（USB）", model.deviceText, model.deviceOK)
                    status("ELF-MN1（ディスプレイ）", model.screenText, model.screenOK)
                    status("中継サーバー", model.relayText, model.relayOK)
                    if model.locked { status("画面のロック", "ロック中はアプリを起動できません。ロックを解除してください", false) }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(4)
            }

            HStack {
                Text("アプリ").font(.headline)
                Spacer()
                Button("アプリを追加…") { choose() }
            }

            if model.rows.isEmpty {
                Text("アプリが登録されていません。\nUnity が出力した Xcode プロジェクトのフォルダか、Mac にインストール済みの iPhone・iPad 用アプリを追加してください。\nこのウィンドウにドラッグしても追加できます。")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else {
                List(model.rows) { row in AppRow(row: row, model: model) }
                    .frame(minHeight: 180)
            }

            VStack(alignment: .leading, spacing: 2) {
                Toggle("署名の期限が近いアプリを自動で再インストールする", isOn: Binding(
                    get: { model.automaticReinstall },
                    set: { on in if on { confirmingAutomatic = true } else { model.setAutomaticReinstall(false) } }))
                Text("無料の Apple ID では、再インストールで新しい証明書が作られ、同じ Apple ID で署名したほかのアプリが開けなくなることがあります。")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            .alert("自動の再インストールをオンにしますか？", isPresented: $confirmingAutomatic) {
                Button("オンにする") { model.setAutomaticReinstall(true) }
                Button("キャンセル", role: .cancel) {}
            } message: {
                Text("無料の Apple ID では、アプリを作り直すと新しい証明書ができ、同じ Apple ID で署名したほかのアプリ（iPhone のアプリも含む）が開けなくなることがあります。\n\nMN1Hub は、有効な証明書と、期限の延びた署名ファイルがこの Mac にすでにあるときだけ、自動で再インストールします。そろっていないときは再インストールせずに、一覧でお知らせします。\n\n再インストールのときは、Xcode が開いてビルドし、アプリが一度起動してすぐに終了します。")
            }

            GroupBox("ログ") {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(model.log) { line in
                                Text(line.text).font(.system(size: 11, design: .monospaced)).textSelection(.enabled).id(line.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(height: 110)
                    // 最後の行の番号で見る（行数は上限の 300 に達すると変わらなくなるので、行数では新しい行に気づけない）
                    .onChange(of: model.log.last?.id) { _, last in
                        if let last { proxy.scrollTo(last, anchor: .bottom) }
                    }
                }
            }
        }
        .padding(16)
        .overlay(RoundedRectangle(cornerRadius: 8).stroke(Color.accentColor, lineWidth: dropTargeted ? 3 : 0).padding(4))
        .alert("新しい証明書が作られるおそれがあります", isPresented: Binding(get: { model.pendingInstall != nil }, set: { _ in }),
               presenting: model.pendingInstall) { pending in
            Button("キャンセル", role: .cancel) { model.answerPendingInstall(pending, start: false) }
            Button("続ける", role: .destructive) { model.answerPendingInstall(pending, start: true) }
        } message: { pending in
            Text("\(pending.reason)\n\n「\(pending.name)」のインストールを続けると、Xcode が新しい証明書を作ることがあります。無料の Apple ID では前の証明書が取り消され、同じ Apple ID で署名したほかのアプリ（iPhone のアプリも含む）が、インストールし直すまで開けなくなります。")
        }
        .onDrop(of: [.fileURL], isTargeted: $dropTargeted) { providers in
            for provider in providers {
                _ = provider.loadObject(ofClass: URL.self) { url, _ in
                    guard let url else { return }
                    Task { @MainActor in model.add(path: url.path) }
                }
            }
            return true
        }
    }

    private func status(_ title: String, _ text: String, _ ok: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Image(systemName: ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                .foregroundStyle(ok ? Color.green : Color.orange)
            Text(title).frame(width: 150, alignment: .leading)
            Text(text).foregroundStyle(.secondary)
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.title = "アプリを追加"
        panel.message = "Unity が出力した Xcode プロジェクトのフォルダか、Mac にインストール済みの iPhone・iPad 用アプリを選んでください"
        panel.canChooseDirectories = true
        panel.canChooseFiles = true
        panel.allowedContentTypes = [.folder, .applicationBundle, UTType(filenameExtension: "xcodeproj") ?? .package]
        panel.treatsFilePackagesAsDirectories = false
        if panel.runModal() == .OK, let url = panel.url { model.add(path: url.path) }
    }
}

struct AppRow: View {
    let row: HubRow
    @ObservedObject var model: HubModel

    var body: some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(row.app.name).font(.body.weight(.semibold))
                    if row.running { Text("実行中").font(.caption).padding(.horizontal, 6).background(Color.green.opacity(0.25), in: Capsule()) }
                }
                Text(detail).font(.caption).foregroundStyle(.secondary).lineLimit(2)
                if let notice = row.notice, row.busy == nil {
                    Text(notice).font(.caption).foregroundStyle(.orange).lineLimit(3)
                }
            }
            Spacer()
            if let busy = row.busy {
                ProgressView().controlSize(.small)
                Text(busy).font(.caption).foregroundStyle(.secondary).frame(maxWidth: 180, alignment: .leading)
                if row.cancellable {
                    Button("中止") { model.cancelInstall(row.id) }
                }
            } else {
                if row.app.kind == .xcodeProject {
                    Button(row.installed ? "再インストール" : "インストール") { model.install(row.id) }
                }
                if row.running {
                    Button("終了") { model.stop(row.id) }
                }
                Button("起動") { model.launch(row.id) }
                    .buttonStyle(.borderedProminent)
                    .disabled(!row.installed)
            }
        }
        .padding(.vertical, 4)
        .contextMenu {
            Button("一覧から削除") { model.remove(row.id) }
            Button("Finder で表示") { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: row.app.path)]) }
        }
    }

    private var detail: String {
        var parts: [String] = [row.app.kind == .xcodeProject ? "Xcode プロジェクト" : "インストール済みのアプリ"]
        if !row.installed {
            parts.append("未インストール")
        } else {
            if !row.hasBridge { parts.append("MN1Bridge が見つかりません（ELF-MN1 に接続できない可能性があります）") }
            if let expiry = row.expiry { parts.append("署名の期限：\(HubModel.days(expiry))") }
        }
        return parts.joined(separator: "・")
    }
}
