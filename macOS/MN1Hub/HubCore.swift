import AppKit
import Foundation

// MN1Hub の土台（画面なしでも使える部分）：登録したアプリの一覧、入っている場所と署名の期限の調べ方。
//
// 登録できるアプリは 2 種類。
//   - xcodeProject：Unity などが書き出した Xcode プロジェクト。Xcode に一度実行させて入れる。
//     入った場所は、Xcode の DerivedData の中の …/.XCInstall/<名前>.app（外側の入れ物）で、ここを open すると起動する。
//     署名（無料の Apple ID なら 7 日で切れる）の期限が来たら、同じ方法で入れ直す。
//   - installed：すでに Mac に入っている iOS アプリ（App Store などから入れたもの）。場所を覚えるだけ。
// どちらも、アプリに差し替え部品（MN1Bridge）が入っていないと ELF-MN1 にはつながらない。

struct HubApp: Codable, Identifiable, Equatable {
    enum Kind: String, Codable { case xcodeProject, installed }
    var id = UUID()
    var name: String
    var kind: Kind
    /// xcodeProject：.xcodeproj か、それを含むフォルダ。installed：外側の .app。
    var path: String
    var bundleID: String?
    /// 自動の入れ直しを最後に試みたときの、署名の期限と時刻。同じ署名で何度も試みないための覚え書き（HubRenewal）。
    var renewTriedExpiry: Date?
    var renewTriedAt: Date?
}

/// 一覧の 1 行：登録したアプリと、いまの状態。
struct HubRow: Identifiable, Equatable {
    var app: HubApp
    var installed = false
    var running = false
    var hasBridge = false
    var expiry: Date?
    var busy: String?          // 「インストールしています…」など
    var cancellable = false    // 進行中の処理を中止できるか（インストール中だけ）
    var notice: String?        // 利用者に知らせること（期限が近い、自動の再インストールを見送った理由）
    var id: UUID { app.id }
}

/// 途中でやめる合図（別のスレッドから立てて、待っている側が見る）。
final class HubCancel: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

/// ファイルの更新日時（変わったかどうかを見るためのもの。stat を 1 回呼ぶだけ）。
enum HubFile {
    struct Stamp: Equatable {
        let seconds: Int
        let nanoseconds: Int
    }

    static func stamp(_ path: String) -> Stamp? {
        var info = stat()
        guard stat(path, &info) == 0 else { return nil }
        return Stamp(seconds: info.st_mtimespec.tv_sec, nanoseconds: info.st_mtimespec.tv_nsec)
    }
}

enum HubStore {
    static var directory: URL {
        // テスト用：MN1HUB_DIR で置き場所を変えられる
        if let custom = ProcessInfo.processInfo.environment["MN1HUB_DIR"], !custom.isEmpty { return URL(fileURLWithPath: custom, isDirectory: true) }
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("MN1Hub", isDirectory: true)
    }
    static var file: URL { directory.appendingPathComponent("apps.json") }

    /// 読めなかった行があったか。そのまま保存すると失われるので、保存の前に元のファイルの写しを残す。
    private(set) static var lostOnLoad = false

    private struct Entry: Decodable {
        let app: HubApp?
        init(from decoder: Decoder) throws { app = try? HubApp(from: decoder) }
    }

    /// 1 行ずつ読む。読めない行（手で直して壊れた行、新しい版が足した種類など）は飛ばして、ほかの行を残す。
    static func decode(_ data: Data) -> (apps: [HubApp], lost: Bool) {
        if data.isEmpty { return ([], false) }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else { return ([], true) }
        return (entries.compactMap(\.app), entries.contains { $0.app == nil })
    }

    static func load() -> [HubApp] {
        guard let data = try? Data(contentsOf: file) else {
            // ファイルはあるのに読めないとき（アクセス権など）は、空の一覧で上書きしないよう覚えておく
            lostOnLoad = FileManager.default.fileExists(atPath: file.path)
            return []
        }
        let result = decode(data)
        lostOnLoad = result.lost
        return result.apps
    }

    /// ほかのプロセス（tools/mn1hub.sh --add など）が一覧のファイルに足した登録のうち、いまの一覧に無いもの。
    static func additions(in loaded: [HubApp], notIn current: [HubApp]) -> [HubApp] {
        loaded.filter { app in !current.contains { $0.id == app.id || $0.path == app.path } }
    }

    /// 保存できたら true。
    @discardableResult
    static func save(_ apps: [HubApp]) -> Bool {
        let fm = FileManager.default
        // 一覧にはアプリの場所（ホームフォルダの下のパス）が入るので、ほかのユーザーからは読めないようにする
        try? fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if lostOnLoad {
            // 読めなかった行のあるファイルは、上書きの前に写しを残す（登録を黙って失わない）
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyyMMdd-HHmmss"
            let copy = directory.appendingPathComponent("apps.json.unreadable-\(stamp.string(from: Date()))")
            guard (try? fm.copyItem(at: file, to: copy)) != nil else { return false }   // 写しを残せないなら、上書きしない
            try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: copy.path)
            lostOnLoad = false
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(apps), (try? data.write(to: file, options: .atomic)) != nil else { return false }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        return true
    }
}

/// 設定（settings.json）。読めないときは初期状態に戻す。
struct HubSettings: Codable, Equatable {
    /// 期限の近いアプリを自動で再インストールするか。利用者が注意を読んでオンにしたときだけ true になる。
    var automaticReinstall = false

    static var file: URL { HubStore.directory.appendingPathComponent("settings.json") }

    static func load() -> HubSettings {
        (try? Data(contentsOf: file)).flatMap { try? JSONDecoder().decode(HubSettings.self, from: $0) } ?? HubSettings()
    }

    /// 保存できたら true。
    @discardableResult
    func save() -> Bool {
        let fm = FileManager.default
        try? fm.createDirectory(at: HubStore.directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let data = try? JSONEncoder().encode(self), (try? data.write(to: Self.file, options: .atomic)) != nil else { return false }
        try? fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: Self.file.path)
        return true
    }
}

/// DerivedData の中の、どのフォルダがどのプロジェクトのものかの覚え書き。
/// 状態の更新（2 秒ごと）のたびに全部のフォルダの info.plist を読み直さないためのもの。
/// フォルダとプロジェクトの対応は変わらないので、一度読めたフォルダは読み直さない。
final class DerivedDataIndex {
    /// Xcode の既定の置き場所。
    static let defaultRoot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Developer/Xcode/DerivedData", isDirectory: true)

    /// Xcode の設定（Settings ▸ Locations ▸ Derived Data）で置き場所を変えてある場合の値。変えていなければ nil。起動時に 1 回読む。
    static let xcodeCustomLocation: String? = {
        let value = UserDefaults(suiteName: "com.apple.dt.Xcode")?.string(forKey: "IDECustomDerivedDataLocation")
        return (value?.isEmpty ?? true) ? nil : value
    }()

    /// テスト用：MN1HUB_DERIVED_DATA で、調べる場所を変えられる。
    private static let testRoot: String? = {
        let value = ProcessInfo.processInfo.environment["MN1HUB_DERIVED_DATA"]
        return (value?.isEmpty ?? true) ? nil : value
    }()

    /// そのプロジェクトのビルドの置き場所。custom（Xcode の設定の値）が絶対パスならそこ、
    /// 相対パスならプロジェクトのあるフォルダから見た場所、無ければ既定の場所。
    static func root(forProject project: URL, custom: String?) -> URL {
        guard let custom, !custom.isEmpty else { return defaultRoot }
        let expanded = (custom as NSString).expandingTildeInPath
        if expanded.hasPrefix("/") { return URL(fileURLWithPath: expanded, isDirectory: true) }
        return project.deletingLastPathComponent().appendingPathComponent(expanded, isDirectory: true).standardizedFileURL
    }

    private static let registryLock = NSLock()
    private static var registry: [String: DerivedDataIndex] = [:]

    /// そのプロジェクトのビルドの置き場所の覚え書き（置き場所ごとに 1 つ）。
    static func index(forProject project: URL) -> DerivedDataIndex {
        let root = testRoot.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? Self.root(forProject: project, custom: xcodeCustomLocation)
        return registryLock.withLock {
            if let known = registry[root.path] { return known }
            let made = DerivedDataIndex(root: root)
            registry[root.path] = made
            return made
        }
    }

    private let root: URL
    /// info.plist をまだ読めていないフォルダを、読み直す間隔。
    private let retryInterval: TimeInterval
    private let lock = NSLock()

    init(root: URL, retryInterval: TimeInterval = 10) {
        self.root = root
        self.retryInterval = retryInterval
    }
    private var listedAt: HubFile.Stamp?
    private var unread: [URL] = []                  // info.plist をまだ読めていないフォルダ
    private var unreadCheckedAt = Date.distantPast
    private var projectOf: [String: String] = [:]   // フォルダの場所 → プロジェクトの場所（リンクを解いたもの）
    private var byProject: [String: [URL]] = [:]    // プロジェクトの場所 → フォルダ

    /// そのプロジェクトのために Xcode が作ったフォルダ。
    func directories(forProject project: String) -> [URL] {
        let fm = FileManager.default
        // フォルダが増減すると、DerivedData 自身の更新日時が変わる
        let modified = HubFile.stamp(root.path)
        return lock.withLock {
            let now = Date()
            if modified == nil || modified != listedAt {
                listedAt = modified
                let all = ((try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [])
                    .filter { $0.pathExtension != "noindex" }   // ModuleCache.noindex など、プロジェクトのものでないフォルダ
                let alive = Set(all.map(\.path))
                projectOf = projectOf.filter { alive.contains($0.key) }
                unread = all.filter { projectOf[$0.path] == nil }
                unreadCheckedAt = .distantPast
                rebuild()
            }
            // info.plist は、フォルダができた少し後に書かれる。読めなかったフォルダは、間を置いてもう一度読む
            if !unread.isEmpty, now.timeIntervalSince(unreadCheckedAt) >= retryInterval {
                unreadCheckedAt = now
                let before = unread.count
                unread.removeAll { dir in
                    guard let info = NSDictionary(contentsOf: dir.appendingPathComponent("info.plist")),
                          let workspace = info["WorkspacePath"] as? String else { return false }
                    projectOf[dir.path] = URL(fileURLWithPath: workspace).resolvingSymlinksInPath().path
                    return true
                }
                if unread.count != before { rebuild() }
            }
            return byProject[project] ?? []
        }
    }

    private func rebuild() {
        byProject = Dictionary(grouping: projectOf.keys.sorted(), by: { projectOf[$0]! })
            .mapValues { $0.map { URL(fileURLWithPath: $0, isDirectory: true) } }
    }
}

enum HubInstall {
    /// 登録した場所から .xcodeproj を探す（Unity の書き出しなら Unity-iPhone.xcodeproj）。
    static func xcodeproj(for app: HubApp) -> URL? {
        guard app.kind == .xcodeProject else { return nil }
        let url = URL(fileURLWithPath: app.path)
        if url.pathExtension == "xcodeproj" { return FileManager.default.fileExists(atPath: url.path) ? url : nil }
        let unity = url.appendingPathComponent("Unity-iPhone.xcodeproj")
        if FileManager.default.fileExists(atPath: unity.path) { return unity }
        let found = (try? FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil))?
            .filter { $0.pathExtension == "xcodeproj" }.sorted { $0.path < $1.path }
        return found?.first
    }

    /// 入っている場所（外側の .app）。まだ入っていなければ nil。
    static func installURL(for app: HubApp) -> URL? {
        switch app.kind {
        case .installed:
            // iOS アプリの入れ物（Wrapper の形）だけを扱う。一覧のファイルが書き換えられても、Mac 用のアプリは起動しない
            let url = URL(fileURLWithPath: app.path)
            return innerApp(of: url) != nil ? url : nil
        case .xcodeProject:
            guard let project = xcodeproj(for: app) else { return nil }
            return xcodeInstalls(of: project).first
        }
    }

    /// Xcode がそのプロジェクトのために入れたもの（新しい順）。
    /// DerivedData/<名前-乱数>/info.plist の WorkspacePath がプロジェクトの場所で、入れ物は Build/Products/*/.XCInstall/*.app。
    static func xcodeInstalls(of project: URL) -> [URL] {
        let fm = FileManager.default
        let want = project.resolvingSymlinksInPath().path
        var found: [(URL, Date)] = []
        for dir in DerivedDataIndex.index(forProject: project).directories(forProject: want) {
            let products = dir.appendingPathComponent("Build/Products")
            for config in (try? fm.contentsOfDirectory(at: products, includingPropertiesForKeys: nil)) ?? [] {
                let installs = config.appendingPathComponent(".XCInstall")
                for outer in (try? fm.contentsOfDirectory(at: installs, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
                where outer.pathExtension == "app" && innerApp(of: outer) != nil {
                    let date = (try? outer.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                    found.append((outer, date))
                }
            }
        }
        return found.sorted { $0.1 > $1.1 }.map(\.0)
    }

    /// 外側の入れ物の中の、本物の .app（Wrapper/<名前>.app）。iOS アプリの入れ物の形をしているものだけを返す：
    /// 外側が Mac 用のアプリ（Contents がある）でなく、中のアプリが iOS 向けであること。
    static func innerApp(of outer: URL) -> URL? {
        let fm = FileManager.default
        guard !fm.fileExists(atPath: outer.appendingPathComponent("Contents").path),
              let inner = (try? fm.contentsOfDirectory(at: outer.appendingPathComponent("Wrapper"), includingPropertiesForKeys: nil))?
                  .first(where: { $0.pathExtension == "app" }),
              isIOSApp(plist(ofInner: inner)) else { return nil }
        return inner
    }

    /// Info.plist が iOS 向けのアプリのものか。
    static func isIOSApp(_ info: [String: Any]?) -> Bool {
        guard let info else { return false }
        if let platforms = info["CFBundleSupportedPlatforms"] as? [String] { return platforms.contains("iPhoneOS") }
        return (info["DTPlatformName"] as? String) == "iphoneos"
    }

    /// Info.plist の覚え書き。ファイルの更新日時が変わるまで使い回す（状態の更新のたびに読み直さない）。
    private final class PlistCache: @unchecked Sendable {
        private let lock = NSLock()
        private var entries: [String: (stamp: HubFile.Stamp, info: [String: Any]?)] = [:]

        func info(at url: URL) -> [String: Any]? {
            guard let stamp = HubFile.stamp(url.path) else { return nil }
            return lock.withLock {
                if let known = entries[url.path], known.stamp == stamp { return known.info }
                let info = NSDictionary(contentsOf: url) as? [String: Any]
                entries[url.path] = (stamp, info)
                return info
            }
        }
    }

    private static let plists = PlistCache()

    private static func plist(ofInner inner: URL) -> [String: Any]? { plists.info(at: inner.appendingPathComponent("Info.plist")) }

    static func infoPlist(of outer: URL) -> [String: Any]? { innerApp(of: outer).flatMap(plist(ofInner:)) }

    static func bundleID(of outer: URL) -> String? { infoPlist(of: outer)?["CFBundleIdentifier"] as? String }

    static func displayName(of outer: URL) -> String? {
        let info = infoPlist(of: outer)
        return (info?["CFBundleDisplayName"] as? String) ?? (info?["CFBundleName"] as? String)
    }

    /// 差し替え部品が入っているか（名乗りの設定ファイルがあるかで見る）。
    static func hasBridge(_ outer: URL) -> Bool {
        guard let inner = innerApp(of: outer) else { return false }
        for sub in ["Data/Raw/MN1Accessory.json", "MN1Accessory.json"]
        where FileManager.default.fileExists(atPath: inner.appendingPathComponent(sub).path) { return true }
        return false
    }

    /// 署名（プロビジョニングプロファイル）の期限。ストアから入れたアプリには無い（nil）。
    static func profileExpiry(of outer: URL) -> Date? {
        guard let inner = innerApp(of: outer) else { return nil }
        let profile = inner.appendingPathComponent("embedded.mobileprovision")
        guard let data = try? Data(contentsOf: profile) else { return nil }
        // プロファイルは、署名の入れ物（CMS）の中に plist がそのまま入っている。期限を表示に使うだけなので、
        // plist の部分を直接読む（security コマンドを起動すると 1 個につき約 90 ms かかり、その間は画面が止まる）
        if let date = expiry(inPlist: embeddedPlist(in: data)) { return date }
        return expiry(inPlist: run("/usr/bin/security", ["cms", "-D", "-i", profile.path]).data)
    }

    static func embeddedPlist(in data: Data) -> Data? {
        guard let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8), in: start.upperBound..<data.endIndex) else { return nil }
        return data.subdata(in: start.lowerBound..<end.upperBound)
    }

    private static func expiry(inPlist data: Data?) -> Date? {
        guard let data, let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any] else { return nil }
        return plist["ExpirationDate"] as? Date
    }

    /// 外のコマンドを動かして、終わるまで待つ。data は標準出力、error はエラー出力。
    /// timeout を過ぎるか、cancel が立ったら、相手を終了させる（返事を待ち続けない）。
    @discardableResult
    static func run(_ tool: String, _ arguments: [String], timeout: TimeInterval? = nil, cancel: HubCancel? = nil) -> (status: Int32, data: Data?, error: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: tool)
        process.arguments = arguments
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return (-1, nil, error.localizedDescription) }
        if timeout != nil || cancel != nil {
            let deadline = timeout.map { Date().addingTimeInterval($0) }
            DispatchQueue.global(qos: .utility).async {
                while process.isRunning {
                    if cancel?.isCancelled == true || deadline.map({ Date() >= $0 }) == true {
                        process.terminate()
                        // 終了の合図を無視する相手を、いつまでも待たない
                        let limit = Date().addingTimeInterval(5)
                        while process.isRunning, Date() < limit { usleep(100_000) }
                        if process.isRunning { kill(process.processIdentifier, SIGKILL) }
                        break
                    }
                    usleep(100_000)
                }
            }
        }
        // 2 本のパイプは同時に読む（片方を読み終えるまでもう片方を放っておくと、そちらがいっぱいになったとき相手が止まる）
        let errorBox = DataBox()
        let reading = DispatchGroup()
        DispatchQueue.global(qos: .utility).async(group: reading) { errorBox.data = err.fileHandleForReading.readDataToEndOfFile() }
        let data = out.fileHandleForReading.readDataToEndOfFile()
        reading.wait()
        process.waitUntilExit()
        return (process.terminationStatus, data, String(decoding: errorBox.data, as: UTF8.self))
    }

    private final class DataBox: @unchecked Sendable { var data = Data() }
}

/// 実行中のアプリの調べ方。
/// NSWorkspace.runningApplications の一覧と NSRunningApplication.isTerminated は、メインの実行ループが回ったときにしか
/// 更新されない（ウィンドウが隠れている間は、数秒遅れることもある）。起動と終了を待つ所では、その場で調べ直すこちらを使う。
enum HubProcess {
    static func instances(of bundleID: String) -> [NSRunningApplication] {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
    }

    static func isAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 || errno == EPERM }
}

enum HubScreens {
    struct Target {
        let screen: NSScreen
        /// 名前から、ELF-MN1 と確かめられたか。false は、解像度だけが同じ画面（ふつうの 4K モニターかもしれない）。
        let confirmed: Bool
    }

    /// 名前で見分ける。EDID の製造元（Sony）だけでは、Sony のテレビやモニターと区別できない。
    static func isMN1(name: String) -> Bool {
        ["SR Display", "ELF-MN"].contains { name.localizedCaseInsensitiveContains($0) }
    }

    /// ELF-MN1 の画面：メインディスプレイでない、3840×2160 画素の画面。ELF-MN1 と確かめられたものを優先する。
    static func target() -> Target? {
        let candidates = NSScreen.screens.dropFirst().filter { screen in
            let size = screen.convertRectToBacking(screen.frame).size
            return Int(size.width.rounded()) == 3840 && Int(size.height.rounded()) == 2160
        }
        let known = candidates.first { isMN1(name: $0.localizedName) }
        return (known ?? candidates.first).map { Target(screen: $0, confirmed: known != nil) }
    }

    static var isLocked: Bool {
        // 試すとき用：MN1HUB_ALLOW_LOCKED=1 で、ロック中でも起動の手順を進める（ELF-MN1 の大きさでは開かない）
        if ProcessInfo.processInfo.environment["MN1HUB_ALLOW_LOCKED"] == "1" { return false }
        let info = CGSessionCopyCurrentDictionary() as? [String: Any]
        return (info?["CGSSessionScreenIsLocked"] as? Bool) == true
    }
}
