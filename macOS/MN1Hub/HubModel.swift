import AppKit
import Foundation

// MN1Hub の動き：中継（mn1bridge と同じもの）を中で動かし、登録したアプリを ELF-MN1 の画面で起動し、
// 署名が切れそうなアプリを知らせる（利用者がオンにしたときだけ、自動で再インストールする）。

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
    /// 期限の近いアプリを自動で再インストールするか（初期状態はオフ。変えるのは setAutomaticReinstall）。
    @Published private(set) var automaticReinstall = false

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
    /// 進行中のインストールを止め終えたら呼ぶ（MN1Hub を終了するとき）。
    private var whenInstallStops: (() -> Void)?
    /// 始めると新しい証明書が作られそうなので、利用者の返事を待っている再インストール。
    @Published var pendingInstall: HubPendingInstall?
    /// 自動の再インストールを始めてよいかを調べている途中か。
    private var inspecting = false
    /// ログに出した知らせ（1 時間ごとの確認で、同じ文をくり返さない）。
    private var saidNotices: [UUID: String] = [:]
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
        automaticReinstall = HubSettings.load().automaticReinstall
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
        if let target = HubScreens.target() {
            set(\.screenOK, target.confirmed)
            set(\.screenText, "\(target.screen.localizedName)（3840×2160）" + (target.confirmed ? "" : "：ELF-MN1 か確認できません"))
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

    /// 署名の期限を調べ直し、期限の近いアプリを知らせる。
    /// renew が true で、自動の再インストールがオンなら、始められるアプリを 1 つ再インストールする（決まりは HubRenewal と HubSigning）。
    func checkExpiry(renew: Bool) {
        var expiries: [UUID: Date?] = [:]
        for row in rows {
            expiries[row.id] = HubInstall.installURL(for: row.app).flatMap { HubInstall.profileExpiry(of: $0) }
        }
        let now = Date()
        var updated = rows
        for i in updated.indices {
            if let expiry = expiries[updated[i].id], !HubRenewal.sameExpiry(expiry, updated[i].expiry) {
                updated[i].expiry = expiry
                updated[i].notice = nil
            }
            if !HubRenewal.isNear(updated[i], now: now) {
                updated[i].notice = nil
            } else if updated[i].notice == nil {
                updated[i].notice = "署名を更新するには「再インストール」を押してください"
            }
        }
        set(\.rows, updated)
        guard renew, automaticReinstall else { return }
        inspectForRenewal()
    }

    /// 期限の近いアプリを順に調べ、Xcode が証明書や署名ファイルを新しく作らずに済むものがあれば、1 つだけ再インストールする。
    private func inspectForRenewal() {
        // 画面のロック中は、鍵の使用の許可を求められても答えられないので始めない
        guard !inspecting, pendingInstall == nil, !HubScreens.isLocked else { return }
        let targets = HubRenewal.due(in: rows, now: Date()).compactMap { id -> (id: UUID, project: URL, install: URL)? in
            guard let app = rows.first(where: { $0.id == id })?.app,
                  let project = HubInstall.xcodeproj(for: app), let install = HubInstall.installURL(for: app) else { return nil }
            return (id, project, install)
        }
        guard !targets.isEmpty else { return }
        inspecting = true
        // 証明書の失効の確認で通信を待つので、メインスレッドでは行わない
        DispatchQueue.global(qos: .utility).async {
            var stopped: [(UUID, String)] = []
            var ready: UUID?
            for target in targets {
                switch HubSigning.inspect(project: target.project, install: target.install) {
                case .ready: ready = target.id
                case .stop(let reason): stopped.append((target.id, reason))
                }
                if ready != nil { break }
            }
            DispatchQueue.main.async { [stopped, ready] in
                MainActor.assumeIsolated { self.finishInspection(ready: ready, stopped: stopped) }
            }
        }
    }

    private func finishInspection(ready: UUID?, stopped: [(UUID, String)]) {
        inspecting = false
        guard automaticReinstall else { return }
        refresh()   // 調べている間に起動したアプリを見落とさない（ウィンドウが隠れている間は、ふだんの更新が止まっている）
        for (id, reason) in stopped { notify(id, "自動の再インストールを見送りました：\(reason)") }
        // 調べている間に、アプリの起動やインストールが始まっていたら見送る
        guard let id = ready, pendingInstall == nil, !HubScreens.isLocked, HubRenewal.due(in: rows, now: Date()).contains(id),
              let index = rows.firstIndex(where: { $0.id == id }), let expiry = rows[index].expiry else { return }
        // 同じ署名で何度も試みないよう、始める前に覚える（途中で MN1Hub を終了しても、次の起動でくり返さない）
        rows[index].app.renewTriedExpiry = expiry
        rows[index].app.renewTriedAt = Date()
        guard save() else { return }   // 覚えられないと、次の起動でくり返してしまう
        say("「\(rows[index].app.name)」の署名の期限が近いため（\(Self.days(expiry))）、再インストールします")
        startInstall(id, automatic: true)
    }

    /// 一覧の行とログの両方で知らせる。
    private func notify(_ id: UUID, _ text: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        if rows[index].notice != text { rows[index].notice = text }
        if saidNotices[id] != text {
            saidNotices[id] = text
            say("「\(rows[index].app.name)」：\(text)")
        }
    }

    /// 自動の再インストールのオンとオフ。オンにするのは、画面で注意を見せて、利用者が選んだあとだけ。
    func setAutomaticReinstall(_ on: Bool) {
        guard on != automaticReinstall else { return }
        guard HubSettings(automaticReinstall: on).save() else {
            if !on { automaticReinstall = false }
            say("設定を保存できませんでした（\(HubSettings.file.path)）")
            return
        }
        automaticReinstall = on
        say("自動の再インストールを\(on ? "オン" : "オフ")にしました")
        for i in rows.indices { rows[i].notice = nil }   // 前の設定のときの知らせを消して、付け直す
        checkExpiry(renew: on)
    }

    static func days(_ date: Date) -> String {
        let left = date.timeIntervalSinceNow
        if left <= 0 { return "期限切れ" }
        let days = Int(left / 86400)
        return days >= 1 ? "あと \(days) 日" : "あと \(Int(left / 3600)) 時間"
    }

    @discardableResult
    private func save() -> Bool {
        mergeExternalChanges()   // ほかのプロセスが足した登録を、上書きで消さない
        return write()
    }

    /// 一覧をファイルに書く。書けなければ知らせる（次に起動したときに、登録が消えていることになるので）。
    private func write() -> Bool {
        let saved = HubStore.save(rows.map(\.app))
        storeStamp = HubFile.stamp(HubStore.file.path)
        if !saved { say("登録の一覧を保存できませんでした（\(HubStore.file.path)）。MN1Hub を終了すると、いまの変更は失われます") }
        return saved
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
        let saved = save()
        if saved { say("「\(app.name)」を登録しました") }
        refresh()
        checkExpiry(renew: false)
        return saved
    }

    func remove(_ id: UUID) {
        mergeExternalChanges()   // 先に取り込む（消したあとで取り込むと、ファイルに残っている分から、消した行が戻ってくる）
        guard let row = rows.first(where: { $0.id == id }) else { return }
        // 処理中の行を消すと、Xcode の処理だけが残り、中止もできなくなる
        guard row.busy == nil else {
            say("「\(row.app.name)」の処理が終わってから削除してください" + (row.cancellable ? "（インストールは「中止」で止められます）" : ""))
            return
        }
        rows.removeAll { $0.id == id }
        guard write() else { return }
        say("「\(row.app.name)」を一覧から削除しました（アプリ本体は削除していません）")
    }

    func row(named name: String) -> HubRow? {
        rows.first { $0.app.name.caseInsensitiveCompare(name) == .orderedSame || $0.app.bundleID == name }
    }

    // MARK: 起動

    func stop(_ id: UUID) {
        guard let row = rows.first(where: { $0.id == id }), row.busy == nil else { return }
        let apps = running(row.app)
        apps.forEach { $0.terminate() }
        setBusy(id, "終了しています…")
        Task { @MainActor in
            // 終わったのを見届けてから知らせる。保存の確認などで残っているアプリを、ここで強制的に終わらせることはしない
            for _ in 0..<100 where apps.contains(where: { HubProcess.isAlive($0.processIdentifier) }) { try? await Task.sleep(nanoseconds: 100_000_000) }
            let left = apps.contains { HubProcess.isAlive($0.processIdentifier) }
            self.setBusy(id, nil)
            self.say(left ? "「\(row.app.name)」がまだ終了していません。アプリの画面を確認してください" : "「\(row.app.name)」を終了しました")
            self.refresh()
        }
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
        guard let target = HubScreens.target() else {
            say("ELF-MN1 のディスプレイ（3840×2160）が見つからないため、起動を中止しました")
            return
        }
        let screen = target.screen
        if !target.confirmed {
            // 解像度だけが同じ画面しか無い。本体もつながっていなければ、ふつうの 4K モニターとみなして始めない
            guard source.currentDevice() != nil else {
                say("ELF-MN1 が見つからないため、起動を中止しました（\(screen.localizedName) は 3840×2160 ですが、ELF-MN1 か確認できません）")
                return
            }
            say("\(screen.localizedName) を ELF-MN1 の画面とみなして起動します")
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
                for _ in 0..<100 where others.contains(where: { HubProcess.isAlive($0.processIdentifier) }) { try? await Task.sleep(nanoseconds: 100_000_000) }
                // 終わらないアプリを強制終了はしない（保存していない内容が失われるかもしれない）。利用者に任せて、起動をやめる
                let left = others.filter { HubProcess.isAlive($0.processIdentifier) }
                if !left.isEmpty {
                    self.say("「\(left.map { $0.localizedName ?? "pid \($0.processIdentifier)" }.joined(separator: "」「"))」が終了しないため、「\(app.name)」の起動を中止しました。そのアプリを終了してから、もう一度「起動」を押してください")
                    self.refresh()
                    return
                }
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

    /// 手動のインストール。先に証明書を調べ、新しい証明書が作られそうなら、始めずに利用者に聞く。
    func install(_ id: UUID) {
        guard pendingInstall == nil, let (app, project) = installTarget(id) else { return }
        let install = HubInstall.installURL(for: app)
        setBusy(id, "証明書を確認しています…")
        // 証明書の失効の確認で通信を待つので、メインスレッドでは行わない
        DispatchQueue.global(qos: .userInitiated).async {
            let risk = HubSigning.inspectRisk(project: project, install: install)
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.setBusy(id, nil)
                    switch risk {
                    case .none(let asksForKey):
                        if asksForKey {
                            self.say("署名のときに、キーチェーンの鍵の使用を許可する画面が出ることがあります。Mac のパスワードを入力して「常に許可」を押してください。押すまで署名は進みません")
                        }
                        self.startInstall(id, automatic: false)
                    case .newCertificate(let reason):
                        self.say("「\(app.name)」のインストールを始める前に確認します：\(reason)")
                        self.pendingInstall = HubPendingInstall(id: id, name: app.name, reason: reason)
                    }
                }
            }
        }
    }

    /// 新しい証明書が作られるおそれがあることを見せたあとの、利用者の返事。
    func answerPendingInstall(_ pending: HubPendingInstall, start: Bool) {
        pendingInstall = nil
        if start {
            startInstall(pending.id, automatic: false)
        } else {
            say("「\(pending.name)」のインストールを取りやめました。証明書は変わっていません")
        }
    }

    /// 進行中のインストールを中止する。
    func cancelInstall(_ id: UUID) {
        guard let row = rows.first(where: { $0.id == id }), row.cancellable, let cancel = installCancel else { return }
        cancel.cancel()
        setBusy(id, "中止しています…")
        say("「\(row.app.name)」のインストールを中止します")
    }

    /// MN1Hub を終了する前に、進行中のインストールを止める。止めるものがあれば true を返し、止め終えたら done を呼ぶ。
    /// 止めずに終了すると、Xcode のビルドと署名の処理が残る。
    func stopInstall(whenDone done: @escaping () -> Void) -> Bool {
        guard let cancel = installCancel else { return false }
        whenInstallStops = done
        cancel.cancel()
        say("インストールを中止してから終了します")
        return true
    }

    /// インストールできる状態なら、アプリと Xcode プロジェクトを返す。できなければ、理由をログに出す。
    private func installTarget(_ id: UUID) -> (HubApp, URL)? {
        guard let row = rows.first(where: { $0.id == id }), row.busy == nil else { return nil }
        let app = row.app
        guard app.kind == .xcodeProject else {
            say("「\(app.name)」はインストール済みのアプリとして登録されています。再インストールは、インストールしたときの方法（App Store など）で行ってください")
            return nil
        }
        guard let project = HubInstall.xcodeproj(for: app) else {
            say("「\(app.name)」の Xcode プロジェクトが見つかりません（\(app.path)）。場所を変えたときは、一覧から削除して登録し直してください")
            return nil
        }
        // Xcode に実行させるのは 1 つずつ。同時に頼むと、起動したアプリどうしが ELF-MN1 の画面を取り合う
        if let other = rows.first(where: { $0.busy != nil }) {
            say("「\(other.app.name)」の処理が終わってから、もう一度押してください")
            return nil
        }
        return (app, project)
    }

    private func startInstall(_ id: UUID, automatic: Bool) {
        guard let (app, project) = installTarget(id) else { return }
        let expiryBefore = rows.first { $0.id == id }?.expiry
        let cancel = HubCancel()
        installCancel = cancel
        setBusy(id, "インストールしています…（Xcode がビルドします。数分かかります）", cancellable: true)
        say("「\(app.name)」をインストールします：Xcode で \(project.path) をビルドして実行します")
        // インストールの確かめで起動するアプリには、ELF-MN1 を使わせない（すぐ終了させるので、つなぐ必要が無い）
        server?.setSessionsAllowed(false)
        let name = app.name
        // 初めてのインストールではアプリがまだ無いので、チームはプロジェクトからも読む
        let team = HubSigning.team(project: project, install: HubInstall.installURL(for: app))
        // Xcode を待つ間は眠って待つので、専用のスレッドで行う
        let thread = Thread {
            let before = team.map(HubSigning.certificates(team:)) ?? []
            let result = HubXcode.installByRunning(project: project, quitRunning: !automatic, cancel: cancel)
            let newCertificate = team.map { !HubSigning.certificates(team: $0).subtracting(before).isEmpty } ?? false
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.finishInstall(id, name: name, result: result, expiryBefore: expiryBefore, automatic: automatic, newCertificate: newCertificate)
                }
            }
        }
        thread.name = "mn1hub.install"
        thread.qualityOfService = .utility
        thread.start()
    }

    private func finishInstall(_ id: UUID, name: String, result: Result<URL, HubError>, expiryBefore: Date?, automatic: Bool,
                               newCertificate: Bool) {
        installCancel = nil
        defer {
            whenInstallStops?()
            whenInstallStops = nil
        }
        server?.setSessionsAllowed(true)
        setBusy(id, nil)
        refresh()
        checkExpiry(renew: false)
        if newCertificate {
            say("Xcode が新しい証明書を作成しました。無料の Apple ID では前の証明書が取り消され、同じ Apple ID で署名したほかのアプリが開けなくなることがあります。開けないアプリは再インストールしてください")
            if automatic { setAutomaticReinstall(false) }
        }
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
            if automatic { notify(id, "自動の再インストールに失敗しました。自動ではやり直しません。「再インストール」を押してください") }
        }
    }
}

/// 利用者の返事を待っている再インストール。
struct HubPendingInstall {
    let id: UUID
    let name: String
    let reason: String
}

struct HubError: Error { let message: String }

enum HubXcode {
    /// Xcode がビルドして起動するのを待つ長さ（初回は il2cpp の変換で数分かかる）。
    static let timeout: TimeInterval = 20 * 60
    /// 1 つの署名のコマンド（codesign）が終わるのを待つ長さ。通常は数秒で終わる。
    static let signingTimeout = 5 * 60
    /// Xcode がプロジェクトを開いて、ビルドを始めるのを待つ長さ。
    private static let startTimeout: TimeInterval = 300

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

    /// 利用者が Xcode でこのプロジェクトを実行・ビルドしている最中か。最中なら「busy」を返す（Xcode が起動していなければ、起動させずに終わる）。
    /// まだ一度も実行していないプロジェクトでは結果を読めないので、そのエラーは無視する。返事が無い（-1712）、許可が無い（-1743）は、エラーのまま返す。
    private static let busyScript = findDocument + """
    on run argv
        if application "Xcode" is not running then return ""
        tell application "Xcode"
            set ws to my findDocument(argv)
            if ws is missing value then return ""
            try
                if completed of (last scheme action result of ws) is false then return "busy"
            on error reasonText number reasonNumber
                if reasonNumber is -1712 or reasonNumber is -1743 then error reasonText number reasonNumber
            end try
        end tell
        return ""
    end run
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

    /// 利用者が Xcode でこのプロジェクトを使っている最中などで、インストールを始められない理由。始めてよければ nil。
    /// 確かめられなかったときも始めない（始めると、利用者の実行やビルドを止めてしまうかもしれない）。
    static func blocked(status: Int32, output: String, error: String) -> String? {
        if error.contains("-1743") { return permissionMessage }
        if status != 0 { return "Xcode で実行中かビルド中かを確認できませんでした。Xcode に確認の画面が出ていないか確認してから、もう一度インストールしてください" }
        return output.trimmingCharacters(in: .whitespacesAndNewlines) == "busy"
            ? "このプロジェクトは、Xcode で実行中かビルド中です。Xcode で停止してから、もう一度インストールしてください" : nil
    }

    /// Xcode に渡す AppleScript の全部（テストで、文法の誤りが無いかを確かめる）。
    static let scripts = [busyScript, startScript, resultScript, stopScript]

    private static let permissionMessage = "Xcode を制御できませんでした（システム設定 → プライバシーとセキュリティ → オートメーション で、MN1Hub（コマンドで実行したときはターミナル）に Xcode の制御を許可してください）"

    /// Xcode に「My Mac (Designed for iPad)」で実行させ、アプリが立ち上がったら止める。
    /// Mac 上の iOS アプリは、Xcode が専用の入れ物に包んで入れる。入れ物を自分で作ると、macOS の確認（Gatekeeper）で止まる。
    /// 眠って待つので、メインスレッドでは呼ばない。cancel が立ったら、待つのをやめて Xcode の実行を止める。
    /// quitRunning が false のとき（自動の再インストール）は、そのアプリが使われていたら、終了させずにやめる。
    static func installByRunning(project: URL, quitRunning: Bool = true, cancel: HubCancel = HubCancel()) -> Result<URL, HubError> {
        let cancelled = Result<URL, HubError>.failure(HubError(message: "中止しました"))
        // Xcode が教えるプロジェクトの場所は、こちらが渡した形と違うことがある（/private/tmp と /tmp、リンクを解いた形など）。
        // どの形でも見つかるよう、候補を全部渡す
        var paths: [String] = []
        for form in [project.path, project.standardizedFileURL.path, project.resolvingSymlinksInPath().path] where !paths.contains(form) {
            paths.append(form)
        }
        // 利用者が Xcode で使っている最中なら、その実行を止めてしまわないよう、始めない。
        // 初めてのときは、ここで Xcode の制御を許可するかを macOS が聞くので、答える時間を取る
        let state = HubInstall.run("/usr/bin/osascript", ["-e", busyScript] + paths, timeout: 120, cancel: cancel)
        if !cancel.isCancelled,
           let reason = blocked(status: state.status, output: String(decoding: state.data ?? Data(), as: UTF8.self), error: state.error) {
            return .failure(HubError(message: reason))
        }
        if cancel.isCancelled { return cancelled }   // すでに中止していたら、実行中のアプリも終了させない
        // 前の起動が残っていたら終了させる（Xcode が入れ直せるように）。
        // 終わらないアプリを強制終了はしない（保存していない内容が失われるかもしれない）
        if let old = HubInstall.xcodeInstalls(of: project).first, let id = HubInstall.bundleID(of: old) {
            let running = HubProcess.instances(of: id).filter { HubProcess.isAlive($0.processIdentifier) }
            if !running.isEmpty, !quitRunning { return .failure(HubError(message: "アプリが使われています")) }
            running.forEach { $0.terminate() }
            for _ in 0..<100 where running.contains(where: { HubProcess.isAlive($0.processIdentifier) }) { Thread.sleep(forTimeInterval: 0.1) }
            guard !running.contains(where: { HubProcess.isAlive($0.processIdentifier) }) else {
                return .failure(HubError(message: "実行中のアプリが終了しません。アプリを終了してから、もう一度インストールしてください"))
            }
            if !running.isEmpty { Thread.sleep(forTimeInterval: 1) }
        }
        if cancel.isCancelled { return cancelled }

        // プロジェクトを開くのは open コマンドに任せる（AppleScript の open は、読み込みが済むまで返らず、時間切れになることがある）
        guard HubInstall.run("/usr/bin/open", ["-g", "-a", "Xcode", project.path], timeout: 60).status == 0 else {
            return .failure(HubError(message: "Xcode でプロジェクトを開けませんでした。Xcode がインストールされているか確認してください"))
        }
        let began = Date()
        /// Xcode の実行を止め、署名のコマンドが残っていたら終了させる。
        func stopXcode() {
            HubInstall.run("/usr/bin/osascript", ["-e", stopScript] + paths, timeout: 30)
            HubSigner.finishLeftovers(for: project, since: began)
        }
        let start = HubInstall.run("/usr/bin/osascript", ["-e", startScript] + paths, timeout: startTimeout, cancel: cancel)
        if cancel.isCancelled {
            stopXcode()
            return cancelled
        }
        if start.status != 0, Date().timeIntervalSince(began) >= startTimeout {
            // 返事が無いだけで、Xcode がこのあとビルドを始めることがある
            stopXcode()
            return .failure(HubError(message: "\(Int(startTimeout / 60)) 分待っても Xcode がビルドを始めませんでした。Xcode に確認の画面が出ていないか確認してください"))
        }
        guard start.status == 0 else {
            if start.error.contains("-1743") {
                return .failure(HubError(message: permissionMessage))
            }
            // エラーが返っても、Xcode がこのあとビルドを始めることがある（AppleScript の時間切れなど）
            stopXcode()
            // 「1061:1133: execution error: 理由 (-2700)」から、理由だけを取り出す
            let reason = start.error.replacingOccurrences(of: #"^\d+:\d+: execution error: | \(-2700\)\s*$"#, with: "", options: .regularExpression)
                .trimmingCharacters(in: .whitespacesAndNewlines)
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
               HubProcess.instances(of: id).contains(where: { HubProcess.isAlive($0.processIdentifier) }) {
                installed = outer
            } else if polls % 5 == 0, HubSigner.running(for: project).contains(where: { $0.age >= signingTimeout && Double($0.age) <= Date().timeIntervalSince(began) + 1 }) {
                failure = "署名の処理（codesign）が \(signingTimeout / 60) 分たっても終わらないため、中止しました。キーチェーンの鍵の使用を許可する画面が出ていないか確認してください"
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
        stopXcode()
        if let outer = installed ?? HubInstall.xcodeInstalls(of: project).first, let id = HubInstall.bundleID(of: outer) {
            Thread.sleep(forTimeInterval: 2)
            let left = HubProcess.instances(of: id)
            left.forEach { $0.terminate() }
            for _ in 0..<60 where left.contains(where: { HubProcess.isAlive($0.processIdentifier) }) { Thread.sleep(forTimeInterval: 0.1) }
            left.filter { HubProcess.isAlive($0.processIdentifier) }.forEach { $0.forceTerminate() }
        }
        if let installed { return .success(installed) }
        if cancel.isCancelled { return cancelled }
        return .failure(HubError(message: failure ?? "\(Int(timeout / 60)) 分待っても起動しませんでした。Xcode でエラーを確認してください"))
    }
}
