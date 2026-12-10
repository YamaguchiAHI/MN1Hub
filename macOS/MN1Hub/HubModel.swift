import AppKit
import Foundation

// MN1Hub の動き：中継（mn1bridge と同じもの）を中で動かし、登録したアプリを ELF-MN1 の画面で起動し、
// 署名が切れそうなアプリを入れ直す。

/// 枠なしでもキーになれるウィンドウ。キーウィンドウのある画面が、macOS の「いま使っている画面」になる（docs/HOW_IT_WORKS.md）。
final class HubKeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

/// 記録の 1 行。通し番号で見分ける（行数の上限で古い行を捨てても、新しい行だと分かるように）。
struct HubLogLine: Identifiable, Equatable {
    let id: Int
    let text: String
}

@MainActor
final class HubModel: ObservableObject {
    @Published var rows: [HubRow] = []
    @Published var deviceText = "確認中…"
    @Published var deviceOK = false
    @Published var screenText = "確認中…"
    @Published var screenOK = false
    @Published var relayText = "停止中"
    @Published var relayOK = false
    @Published var locked = false
    @Published var log: [HubLogLine] = []

    private let source = IOKitPortSource()
    private var server: RelayServer?
    private var frontWindow: NSWindow?
    private var cursorBefore: CGPoint?
    private var timer: Timer?
    private var nextLogID = 0
    /// 期限の確認（1 時間ごと）を最後にした時刻。起動の直後は、利用者が「起動」を押す間を空けて、1 分後に最初の確認をする。
    private var lastRenewCheck = Date().addingTimeInterval(-HubModel.renewCheckInterval + 60)
    private static let renewCheckInterval: TimeInterval = 3600
    /// 一覧のファイルを最後に読み書きしたときの更新日時（ほかのプロセスが書き換えたかを見る）。
    private var storeStamp: HubFile.Stamp?
    /// 進行中のインストールを中止する合図（インストールは一度に 1 つ）。
    private var installCancel: HubCancel?
    private let formatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    /// 動かし始める。最初の 1 回だけ true を返し、2 回目からは何もしない
    /// （ウィンドウが開き直されても、中継とタイマーを二重に作らず、進行中の表示も消さない）。
    @discardableResult
    func start() -> Bool {
        guard timer == nil else { return false }
        loadRows()
        startRelay()
        refresh()
        checkExpiry(renew: false)   // 期限の表示は最初から出す（入れ直しは、最初の確認で調べる）
        let timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.5   // 急がない更新なので、ほかの処理とまとめて起こしてもらう
        self.timer = timer
        // 見えていない間は更新を止めているので、見えるようになったらすぐ更新する
        NotificationCenter.default.addObserver(forName: NSWindow.didChangeOcclusionStateNotification, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isWindowVisible else { return }
                self.refresh()
            }
        }
        return true
    }

    /// 一覧をファイルから読む。
    func loadRows() {
        rows = HubStore.load().map { HubRow(app: $0) }
        storeStamp = HubFile.stamp(HubStore.file.path)
    }

    func say(_ message: String) {
        log.append(HubLogLine(id: nextLogID, text: "\(formatter.string(from: Date())) \(message)"))
        nextLogID += 1
        if log.count > 300 { log.removeFirst(log.count - 300) }
        // 標準エラーの先が閉じられていても、止まらない（書けなかったら捨てる）
        try? FileHandle.standardError.write(contentsOf: Data("\(message)\n".utf8))
    }

    // MARK: 中継

    private func startRelay() {
        let server = RelayServer(port: 47231, source: source) { [weak self] line in
            Task { @MainActor in self?.say(line) }
        }
        do {
            let port = try server.start()
            self.server = server
            relayOK = true
            relayText = "動作中（127.0.0.1:\(port)）"
        } catch {
            relayOK = false
            relayText = "起動できません（mn1bridge が同じポートを使っていないか確認してください）"
            say("中継サーバーを起動できませんでした：\(error)")
        }
    }

    func stopRelay() { server?.stop() }

    // MARK: 状態

    /// 値が変わったときだけ代入する。@Published は同じ値の代入でも画面を描き直させるので、
    /// 何も変わらない更新（待機中はほとんどがそう）で画面を描き直さないようにする。
    private func set<T: Equatable>(_ keyPath: ReferenceWritableKeyPath<HubModel, T>, _ value: T) {
        if self[keyPath: keyPath] != value { self[keyPath: keyPath] = value }
    }

    /// ウィンドウが見えているか（しまってある・ほかのウィンドウに全部隠れている間は、表示のための更新をしない）。
    private var isWindowVisible: Bool {
        NSApp.windows.contains { $0.isVisible && $0.occlusionState.contains(.visible) && !($0 is HubKeyWindow) }
    }

    /// タイマー（2 秒ごと）から呼ぶ。
    private func tick() {
        let renewDue = Date().timeIntervalSince(lastRenewCheck) > Self.renewCheckInterval
        guard isWindowVisible || renewDue else { return }
        refresh()
        if renewDue {
            lastRenewCheck = Date()
            checkExpiry(renew: true)
        }
    }

    func refresh() {
        mergeExternalChanges()
        if let device = source.currentDevice() {
            set(\.deviceOK, true)
            set(\.deviceText, "接続されています（\(device.id)）")
        } else {
            set(\.deviceOK, false)
            set(\.deviceText, "見つかりません（USB-C で接続してください）")
        }
        if let screen = HubScreens.target() {
            set(\.screenOK, true)
            set(\.screenText, "\(screen.localizedName)（3840×2160）")
        } else {
            set(\.screenOK, false)
            set(\.screenText, "3840×2160 のディスプレイが見つかりません")
        }
        set(\.locked, HubScreens.isLocked)
        if let server, relayOK {
            if server.isAccepting {
                let s = server.stats.snapshot
                set(\.relayText, "動作中　\(s.filter.hubText)")
            } else {
                set(\.relayOK, false)
                set(\.relayText, "止まりました（MN1Hub を起動し直してください）")
            }
        }

        // 1. 調べる。ここでは rows を書き換えない（調べている間に rows が変わっても、古い写しで上書きしないため）
        struct Found {
            var installed = false, hasBridge = false, running = false
            var bundleID: String?
        }
        var found: [UUID: Found] = [:]
        for row in rows {
            var f = Found()
            if let install = HubInstall.installURL(for: row.app) {
                f.installed = true
                f.hasBridge = HubInstall.hasBridge(install)
                // バンドル ID は、入っているアプリから読む（作り直して ID が変わっても、実行中かどうかを正しく見分ける）
                f.bundleID = HubInstall.bundleID(of: install)
                f.running = f.bundleID.map { !HubProcess.instances(of: $0).isEmpty } ?? false
            }
            found[row.id] = f
        }
        // 2. 反映する
        var updated = rows
        var learnedBundleID = false
        for i in updated.indices {
            guard let f = found[updated[i].id] else { continue }
            updated[i].installed = f.installed
            updated[i].hasBridge = f.hasBridge
            updated[i].running = f.running
            if let id = f.bundleID, id != updated[i].app.bundleID {
                updated[i].app.bundleID = id
                learnedBundleID = true
            }
        }
        set(\.rows, updated)
        if learnedBundleID { save() }
    }

    /// 署名の期限を調べ直す。renew が true なら、期限の近いアプリを 1 つ、自動で入れ直す（決まりは HubRenewal）。
    func checkExpiry(renew: Bool) {
        var expiries: [UUID: Date?] = [:]
        for row in rows {
            expiries[row.id] = HubInstall.installURL(for: row.app).flatMap { HubInstall.profileExpiry(of: $0) }
        }
        var updated = rows
        for i in updated.indices {
            if let expiry = expiries[updated[i].id] { updated[i].expiry = expiry }
        }
        set(\.rows, updated)
        guard renew, let id = HubRenewal.next(in: rows, now: Date()), let index = rows.firstIndex(where: { $0.id == id }),
              let expiry = rows[index].expiry else { return }
        // 同じ署名で何度も試みないよう、始める前に覚える（途中でハブを終了しても、次の起動でくり返さない）
        rows[index].app.renewTriedExpiry = expiry
        rows[index].app.renewTriedAt = Date()
        save()
        say("「\(rows[index].app.name)」の署名の期限が近いため（\(Self.days(expiry))）、再インストールします")
        startInstall(id, automatic: true)
    }

    static func days(_ date: Date) -> String {
        let left = date.timeIntervalSinceNow
        if left <= 0 { return "期限切れ" }
        let days = Int(left / 86400)
        return days >= 1 ? "あと \(days) 日" : "あと \(Int(left / 3600)) 時間"
    }

    private func save() {
        mergeExternalChanges()   // ほかのプロセスが足した登録を、上書きで消さない
        HubStore.save(rows.map(\.app))
        storeStamp = HubFile.stamp(HubStore.file.path)
    }

    /// ほかのプロセス（tools/mn1hub.sh --add など）が一覧のファイルに足した登録を取り込む。
    private func mergeExternalChanges() {
        let stamp = HubFile.stamp(HubStore.file.path)
        guard stamp != storeStamp else { return }
        storeStamp = stamp
        let added = HubStore.additions(in: HubStore.load(), notIn: rows.map(\.app))
        guard !added.isEmpty else { return }
        rows.append(contentsOf: added.map { HubRow(app: $0) })
        say("ほかから登録されたアプリを一覧に加えました：\(added.map(\.name).joined(separator: "、"))")
    }

    /// そのアプリの、いま動いているプロセス。バンドル ID は、一覧に保存した値ではなく、入っているアプリから読む
    /// （一覧のファイルが書き換えられても、関係のないアプリを終了させない）。
    private func running(_ app: HubApp) -> [NSRunningApplication] {
        guard let install = HubInstall.installURL(for: app), let id = HubInstall.bundleID(of: install) else { return [] }
        return HubProcess.instances(of: id)
    }

    // MARK: 登録

    @discardableResult
    func add(path: String) -> Bool {
        let url = URL(fileURLWithPath: path).standardizedFileURL
        var app: HubApp
        if url.pathExtension == "app" {
            guard HubInstall.innerApp(of: url) != nil else {
                say("\(url.lastPathComponent) は Mac 用のアプリのようです。登録できるのは、Mac にインストールした iPhone・iPad 用のアプリです")
                return false
            }
            app = HubApp(name: HubInstall.displayName(of: url) ?? url.deletingPathExtension().lastPathComponent, kind: .installed,
                         path: url.path, bundleID: HubInstall.bundleID(of: url))
        } else {
            app = HubApp(name: url.pathExtension == "xcodeproj" ? url.deletingLastPathComponent().lastPathComponent : url.lastPathComponent,
                         kind: .xcodeProject, path: url.path)
            guard HubInstall.xcodeproj(for: app) != nil else {
                say("\(url.path) に Xcode プロジェクト（.xcodeproj）がありません")
                return false
            }
            if let install = HubInstall.installURL(for: app) {
                app.bundleID = HubInstall.bundleID(of: install)
                app.name = HubInstall.displayName(of: install) ?? app.name
            }
        }
        mergeExternalChanges()
        if rows.contains(where: { $0.app.path == app.path }) {
            say("「\(app.name)」は登録済みです")
            return false
        }
        rows.append(HubRow(app: app))
        save()
        say("「\(app.name)」を登録しました")
        refresh()
        checkExpiry(renew: false)
        return true
    }

    func remove(_ id: UUID) {
        mergeExternalChanges()   // 先に取り込む（消したあとで取り込むと、ファイルに残っている分から、消した行が戻ってくる）
        guard let row = rows.first(where: { $0.id == id }) else { return }
        rows.removeAll { $0.id == id }
        HubStore.save(rows.map(\.app))
        storeStamp = HubFile.stamp(HubStore.file.path)
        say("「\(row.app.name)」を一覧から削除しました（アプリ本体は削除していません）")
    }

    func row(named name: String) -> HubRow? {
        rows.first { $0.app.name.caseInsensitiveCompare(name) == .orderedSame || $0.app.bundleID == name }
    }

    // MARK: 起動

    func stop(_ id: UUID) {
        guard let row = rows.first(where: { $0.id == id }) else { return }
        for app in running(row.app) { app.terminate() }
        say("「\(row.app.name)」を終了しました")
    }

    /// ELF-MN1 を使えるアプリは一度に 1 つ。ほかの登録アプリを終了させ、本体が空くのを待ってから起動する。
    func launch(_ id: UUID) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        let app = rows[index].app
        guard rows[index].busy == nil else { return }
        // インストールの途中は、Xcode がアプリを一度起動して確かめている。ここで起動すると、そのアプリを終了させてしまう
        if let other = rows.first(where: { $0.busy != nil }) {
            say("「\(other.app.name)」の処理が終わってから、もう一度「起動」を押してください"
                + (other.cancellable ? "（インストールは「中止」で止められます）" : ""))
            return
        }
        guard let install = HubInstall.installURL(for: app) else {
            say("「\(app.name)」はインストールされていません。先に「インストール」を押してください")
            return
        }
        if let expiry = rows[index].expiry, expiry <= Date() {
            say("「\(app.name)」の署名の期限が切れています。起動できないときは「再インストール」を押してください")
        }
        if HubScreens.isLocked {
            say("画面がロックされています。ロックを解除してから起動してください")
            return
        }
        guard let screen = HubScreens.target() else {
            say("ELF-MN1 のディスプレイ（3840×2160）が見つからないため、起動を中止しました")
            return
        }
        // 2 画面の形（標準）のアプリは、立体の映像を ELF-MN1 の専用のウィンドウへ自分で出すので、起動の前の準備は要らない。
        // 1 枚のウィンドウに重ねる前の形（MN1_STEREO_WINDOW=off）のアプリのときだけ、MN1HUB_FRONT=1 で、
        // 起動の前に ELF-MN1 の画面へキーウィンドウを出す
        let needsFront = ProcessInfo.processInfo.environment["MN1HUB_FRONT"] == "1"
        rows[index].busy = "起動しています…"
        Task { @MainActor in
            defer { self.setBusy(id, nil) }
            // 1. ほかの登録アプリ（同じアプリの前の起動も）を終了させる
            let others = self.rows.flatMap { self.running($0.app) }
            if !others.isEmpty {
                self.say("実行中のアプリを終了します（\(others.count) 個）")
                others.forEach { $0.terminate() }
                for _ in 0..<50 where others.contains(where: { HubProcess.isAlive($0.processIdentifier) }) { try? await Task.sleep(nanoseconds: 100_000_000) }
                others.filter { HubProcess.isAlive($0.processIdentifier) }.forEach { $0.forceTerminate() }
                try? await Task.sleep(nanoseconds: 1_500_000_000)   // 本体が空くのを待つ
            }
            // 2. （1 画面の形のときだけ）ELF-MN1 の画面にキーウィンドウを出す
            if needsFront {
                self.showFront(on: screen, name: app.name)
                try? await Task.sleep(nanoseconds: 1_500_000_000)
            }
            // 3. 起動する（Xcode は通さない）
            let configuration = NSWorkspace.OpenConfiguration()
            configuration.activates = true
            do {
                let launched = try await NSWorkspace.shared.openApplication(at: install, configuration: configuration)
                self.say("「\(app.name)」を起動しました（pid \(launched.processIdentifier)）")
                if needsFront {
                    // 4. アプリが前面に来るか、4 秒たったら、キーウィンドウを消す
                    for _ in 0..<40 where NSWorkspace.shared.frontmostApplication?.processIdentifier != launched.processIdentifier {
                        try? await Task.sleep(nanoseconds: 100_000_000)
                    }
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                }
            } catch {
                self.say("「\(app.name)」を起動できませんでした：\(error.localizedDescription)")
            }
            self.hideFront()
            self.refresh()
        }
    }

    private func setBusy(_ id: UUID, _ text: String?, cancellable: Bool = false) {
        guard let i = rows.firstIndex(where: { $0.id == id }) else { return }
        rows[i].busy = text
        rows[i].cancellable = text != nil && cancellable
    }

    private func showFront(on screen: NSScreen, name: String) {
        hideFront()
        let window = HubKeyWindow(contentRect: screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: screen)
        window.setFrame(screen.frame, display: true)
        window.backgroundColor = .black
        window.isReleasedWhenClosed = false
        let label = NSTextField(labelWithString: "\(name) を起動しています…")
        label.textColor = .gray
        label.font = .systemFont(ofSize: 18)
        label.sizeToFit()
        // ELF-MN1 の液晶に映るのは、画面の真ん中の 3 分の 1 だけ
        label.frame.origin = NSPoint(x: (screen.frame.width - label.frame.width) / 2, y: screen.frame.height / 2)
        window.contentView?.addSubview(label)
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        frontWindow = window
        // 確かめたときと同じ条件にするため、カーソルも ELF-MN1 へ移す（終わったら戻す）
        cursorBefore = CGEvent(source: nil)?.location
        let main = NSScreen.screens.first?.frame ?? .zero
        CGWarpMouseCursorPosition(CGPoint(x: screen.frame.midX, y: main.maxY - screen.frame.midY))
    }

    private func hideFront() {
        frontWindow?.close()
        frontWindow = nil
        if let p = cursorBefore { CGWarpMouseCursorPosition(p) }
        cursorBefore = nil
    }

    // MARK: 入れる・入れ直す（Xcode に一度実行させて、すぐ止める）

    func install(_ id: UUID) { startInstall(id, automatic: false) }

    /// 進行中のインストールを中止する。
    func cancelInstall(_ id: UUID) {
        guard let row = rows.first(where: { $0.id == id }), row.cancellable, let cancel = installCancel else { return }
        cancel.cancel()
        setBusy(id, "中止しています…")
        say("「\(row.app.name)」のインストールを中止します")
    }

    private func startInstall(_ id: UUID, automatic: Bool) {
        guard let index = rows.firstIndex(where: { $0.id == id }), rows[index].busy == nil else { return }
        let app = rows[index].app
        guard app.kind == .xcodeProject else {
            say("「\(app.name)」はインストール済みのアプリとして登録されています。再インストールは、インストールしたときの方法（App Store など）で行ってください")
            return
        }
        guard let project = HubInstall.xcodeproj(for: app) else {
            say("「\(app.name)」の Xcode プロジェクトが見つかりません（\(app.path)）。場所を変えたときは、一覧から削除して登録し直してください")
            return
        }
        // Xcode に実行させるのは 1 つずつ。同時に頼むと、起動したアプリどうしが ELF-MN1 の画面を取り合う
        if let other = rows.first(where: { $0.busy != nil }) {
            say("「\(other.app.name)」の処理が終わってから、もう一度押してください")
            return
        }
        let expiryBefore = rows[index].expiry
        let cancel = HubCancel()
        installCancel = cancel
        setBusy(id, "インストールしています…（Xcode がビルドします。数分かかります）", cancellable: true)
        say("「\(app.name)」をインストールします：Xcode で \(project.path) をビルドして実行します")
        // インストールの確かめで起動するアプリには、ELF-MN1 を使わせない（すぐ終了させるので、つなぐ必要が無い）
        server?.setSessionsAllowed(false)
        let name = app.name
        // Xcode を待つ間は眠って待つので、専用のスレッドで行う
        let thread = Thread {
            let result = HubXcode.installByRunning(project: project, cancel: cancel)
            DispatchQueue.main.async {
                MainActor.assumeIsolated { self.finishInstall(id, name: name, result: result, expiryBefore: expiryBefore, automatic: automatic) }
            }
        }
        thread.name = "mn1hub.install"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func finishInstall(_ id: UUID, name: String, result: Result<URL, HubError>, expiryBefore: Date?, automatic: Bool) {
        installCancel = nil
        server?.setSessionsAllowed(true)
        setBusy(id, nil)
        refresh()
        checkExpiry(renew: false)
        switch result {
        case .success(let outer):
            say("「\(name)」をインストールしました：\(outer.path)")
            if let expiryBefore, let expiry = rows.first(where: { $0.id == id })?.expiry {
                if !HubRenewal.sameExpiry(expiry, expiryBefore) {
                    say("「\(name)」の署名の期限が延びました（\(Self.days(expiry))）")
                } else if expiry.timeIntervalSinceNow < HubRenewal.renewBefore {
                    say("「\(name)」の署名の期限は変わっていません（\(Self.days(expiry))）。Xcode が新しい署名を作るのは、期限が切れたあとになることがあります")
                }
            }
            // 自動の入れ直しのあとは、ほかに対象が無いかを少し置いてから調べる
            if automatic { lastRenewCheck = Date().addingTimeInterval(-Self.renewCheckInterval + 15) }
        case .failure(let error):
            say("「\(name)」をインストールできませんでした：\(error.message)")
        }
    }
}

struct HubError: Error { let message: String }

enum HubXcode {
    /// Xcode がビルドして起動するのを待つ長さ（初回は il2cpp の変換で数分かかる）。
    static let timeout: TimeInterval = 20 * 60

    /// 書類（プロジェクト）を、場所で探す手続き。書類の並びが変わっても別のプロジェクトを指さないよう、使う直前に呼ぶ。
    private static let findDocument = """
    on findDocument(paths)
        tell application "Xcode"
            repeat with d in workspace documents
                if paths contains (path of d) then return d
            end repeat
        end tell
        return missing value
    end findDocument

    """

    /// 引数は、プロジェクトの場所（表し方の候補を全部）。プロジェクトは、先に open コマンドで開いておく。返すのは、実行の番号。
    private static let startScript = findDocument + """
    on run argv
        tell application "Xcode"
            set ws to missing value
            repeat 240 times
                set ws to my findDocument(argv)
                if ws is not missing value then
                    if loaded of ws then exit repeat
                end if
                delay 0.5
            end repeat
            if ws is missing value then error "Xcode でプロジェクトを開けませんでした"
            -- Unity が書き出したプロジェクトには、アプリのスキームのほかに、部品だけのスキームがある
            if exists scheme "Unity-iPhone" of ws then set active scheme of ws to scheme "Unity-iPhone" of ws
            set onMac to false
            repeat with d in run destinations of ws
                if name of d starts with "My Mac (Designed for" then
                    set active run destination of ws to d
                    set onMac to true
                end if
            end repeat
            if not onMac then error "実行先に「My Mac (Designed for iPad)」がありません。Mac で実行できるプロジェクトか確認してください"
            set ws to my findDocument(argv)
            if ws is missing value then error "Xcode でプロジェクトが閉じられました"
            stop ws
            delay 1
            set ws to my findDocument(argv)
            if ws is missing value then error "Xcode でプロジェクトが閉じられました"
            set r to run ws
            return id of r
        end tell
    end run
    """

    /// その実行の結果を Xcode に聞く。引数は、実行の番号と、プロジェクトの場所（表し方の候補を全部）。
    /// 返すのは「終わったか|状態|エラーの文」。別の実行の結果なら空。
    private static let resultScript = findDocument + """
    on run argv
        tell application "Xcode"
            set ws to my findDocument(rest of argv)
            if ws is missing value then return ""
            set r to last scheme action result of ws
            if (id of r) is not (item 1 of argv) then return ""
            set messages to {}
            try
                set m to error message of r
                if m is not missing value then set end of messages to m
            end try
            try
                repeat with e in build errors of r
                    if (count of messages) < 3 then set end of messages to (message of e)
                end repeat
            end try
            set AppleScript's text item delimiters to " / "
            return (completed of r as text) & "|" & (status of r as text) & "|" & (messages as text)
        end tell
    end run
    """

    private static let stopScript = findDocument + """
    on run argv
        tell application "Xcode"
            set ws to my findDocument(argv)
            if ws is not missing value then stop ws
        end tell
    end run
    """

    /// Xcode に「My Mac (Designed for iPad)」で実行させ、アプリが立ち上がったら止める。
    /// Mac 上の iOS アプリは、Xcode が専用の入れ物に包んで入れる。入れ物を自分で作ると、macOS の確認（Gatekeeper）で止まる。
    /// 眠って待つので、メインスレッドでは呼ばない。cancel が立ったら、待つのをやめて Xcode の実行を止める。
    static func installByRunning(project: URL, cancel: HubCancel = HubCancel()) -> Result<URL, HubError> {
        let cancelled = Result<URL, HubError>.failure(HubError(message: "中止しました"))
        // 前の起動が残っていたら終了させる（Xcode が入れ直せるように）。
        // 終わらなかった分は、このあと「新しく起動したもの」と見分けるために覚えておく
        var oldPIDs = Set<pid_t>()
        if let old = HubInstall.xcodeInstalls(of: project).first, let id = HubInstall.bundleID(of: old) {
            let running = HubProcess.instances(of: id)
            running.forEach { $0.terminate() }
            for _ in 0..<50 where running.contains(where: { HubProcess.isAlive($0.processIdentifier) }) { Thread.sleep(forTimeInterval: 0.1) }
            running.filter { HubProcess.isAlive($0.processIdentifier) }.forEach { $0.forceTerminate() }
            if !running.isEmpty { Thread.sleep(forTimeInterval: 1) }
            oldPIDs = Set(running.map(\.processIdentifier).filter(HubProcess.isAlive))
        }
        if cancel.isCancelled { return cancelled }

        // Xcode が教えるプロジェクトの場所は、こちらが渡した形と違うことがある（/private/tmp と /tmp、リンクを解いた形など）。
        // どの形でも見つかるよう、候補を全部渡す
        var paths: [String] = []
        for form in [project.path, project.standardizedFileURL.path, project.resolvingSymlinksInPath().path] where !paths.contains(form) {
            paths.append(form)
        }
        // プロジェクトを開くのは open コマンドに任せる（AppleScript の open は、読み込みが済むまで返らず、時間切れになることがある）
        guard HubInstall.run("/usr/bin/open", ["-g", "-a", "Xcode", project.path], timeout: 60).status == 0 else {
            return .failure(HubError(message: "Xcode でプロジェクトを開けませんでした。Xcode がインストールされているか確認してください"))
        }
        let start = HubInstall.run("/usr/bin/osascript", ["-e", startScript] + paths, timeout: 300, cancel: cancel)
        if cancel.isCancelled {
            HubInstall.run("/usr/bin/osascript", ["-e", stopScript] + paths, timeout: 30)
            return cancelled
        }
        guard start.status == 0 else {
            if start.error.contains("-1743") {
                return .failure(HubError(message: "Xcode を制御できませんでした（システム設定 → プライバシーとセキュリティ → オートメーション で、MN1Hub に Xcode の制御を許可してください）"))
            }
            let reason = start.error.trimmingCharacters(in: .whitespacesAndNewlines)
            return .failure(HubError(message: "Xcode でビルドを始められませんでした" + (reason.isEmpty ? "" : "：\(reason)")))
        }
        let actionID = String(decoding: start.data ?? Data(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        // アプリが起動するのを待つ。起動したかどうかは、プロセスで見る
        // （入れ物の更新日時は、中身が変わらない入れ直しでは変わらないことがあるので、当てにしない）
        let deadline = Date().addingTimeInterval(timeout)
        var installed: URL?
        var failure: String?
        var polls = 0
        while installed == nil, failure == nil, !cancel.isCancelled, Date() < deadline {
            Thread.sleep(forTimeInterval: 2)
            polls += 1
            let outer = HubInstall.xcodeInstalls(of: project).first
            if let outer, let id = HubInstall.bundleID(of: outer),
               HubProcess.instances(of: id).contains(where: { !oldPIDs.contains($0.processIdentifier) && HubProcess.isAlive($0.processIdentifier) }) {
                installed = outer
            } else if polls % 5 == 0, !actionID.isEmpty {
                // 10 秒ごとに、Xcode に実行の結果を聞く。ビルドに失敗していたら、待ち続けずに知らせる
                let answer = String(decoding: HubInstall.run("/usr/bin/osascript", ["-e", resultScript, actionID] + paths, timeout: 30).data ?? Data(), as: UTF8.self)
                let fields = answer.trimmingCharacters(in: .whitespacesAndNewlines)
                    .split(separator: "|", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
                guard fields.count == 3, fields[0] == "true" else { continue }
                if fields[1] == "succeeded", let outer {
                    installed = outer   // 起動して、もう終了した
                } else {
                    failure = "Xcode でのビルドか実行が失敗しました（\(fields[1])）" + (fields[2].isEmpty ? "。Xcode でエラーを確認してください" : "：\(fields[2])")
                }
            }
        }

        // Xcode の実行を止め、この処理が起動させたアプリが終了するのを見届けてから返す（Xcode が止めきれなかった分は、ここで終了させる）
        if installed != nil { Thread.sleep(forTimeInterval: 3) }
        HubInstall.run("/usr/bin/osascript", ["-e", stopScript] + paths, timeout: 30)
        if let outer = installed ?? HubInstall.xcodeInstalls(of: project).first, let id = HubInstall.bundleID(of: outer) {
            Thread.sleep(forTimeInterval: 2)
            let left = HubProcess.instances(of: id).filter { !oldPIDs.contains($0.processIdentifier) }
            left.forEach { $0.terminate() }
            for _ in 0..<60 where left.contains(where: { HubProcess.isAlive($0.processIdentifier) }) { Thread.sleep(forTimeInterval: 0.1) }
            left.filter { HubProcess.isAlive($0.processIdentifier) }.forEach { $0.forceTerminate() }
        }
        if let installed { return .success(installed) }
        if cancel.isCancelled { return cancelled }
        return .failure(HubError(message: failure ?? "\(Int(timeout / 60)) 分待っても起動しませんでした。Xcode でエラーを確認してください"))
    }
}
