import Foundation

// MN1Hub の土台のうち、計算だけの部分のテスト（画面も Xcode も実機も使わない）：
// 自動の入れ直しの判断（HubRenewal）と、DerivedData の覚え書き（DerivedDataIndex）。

var passedChecks = 0
var failedChecks: [String] = []
var currentTest = ""

func check(_ condition: Bool, _ message: @autoclosure () -> String, line: Int = #line) {
    if condition {
        passedChecks += 1
    } else {
        failedChecks.append("\(currentTest): \(message()) (line \(line))")
        print("  ✗ \(message()) (line \(line))")
    }
}

func test(_ name: String, _ body: () throws -> Void) {
    currentTest = name
    let before = failedChecks.count
    do { try body() } catch { failedChecks.append("\(name): 例外 \(error)"); print("  ✗ 例外 \(error)") }
    print((failedChecks.count == before ? "✓ " : "✗ ") + name)
}

// MARK: - 自動の入れ直しの判断

let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
let hour: TimeInterval = 3600, day: TimeInterval = 24 * 3600

func row(_ name: String, kind: HubApp.Kind = .xcodeProject, expiresIn: TimeInterval?, installed: Bool = true, running: Bool = false,
         busy: String? = nil, triedExpiryIn: TimeInterval? = nil, triedAgo: TimeInterval? = nil) -> HubRow {
    var app = HubApp(name: name, kind: kind, path: "/tmp/\(name)")
    app.renewTriedExpiry = triedExpiryIn.map { now.addingTimeInterval($0) }
    app.renewTriedAt = triedAgo.map { now.addingTimeInterval(-$0) }
    return HubRow(app: app, installed: installed, running: running, hasBridge: true, expiry: expiresIn.map { now.addingTimeInterval($0) }, busy: busy)
}

test("入れ直し：期限が 2 日より近い Xcode プロジェクトのアプリだけが対象") {
    check(HubRenewal.next(in: [row("far", expiresIn: 3 * day)], now: now) == nil, "期限まで 3 日 → まだ")
    let near = row("near", expiresIn: 1 * day)
    check(HubRenewal.next(in: [near], now: now) == near.id, "期限まで 1 日 → 入れ直す")
    let expired = row("expired", expiresIn: -hour)
    check(HubRenewal.next(in: [expired], now: now) == expired.id, "期限切れ → 入れ直す")
    check(HubRenewal.next(in: [row("store", kind: .installed, expiresIn: hour)], now: now) == nil, "入れてあるアプリ（Xcode プロジェクトでない）は対象外")
    check(HubRenewal.next(in: [row("none", expiresIn: nil)], now: now) == nil, "期限が分からないものは対象外")
    check(HubRenewal.next(in: [row("gone", expiresIn: hour, installed: false)], now: now) == nil, "入っていないものは対象外")
}

test("入れ直し：使っている間は始めない。始めるのは 1 つ、期限の近い順") {
    let a = row("a", expiresIn: 30 * hour), b = row("b", expiresIn: 5 * hour), c = row("c", expiresIn: 40 * hour)
    check(HubRenewal.next(in: [a, b, c], now: now) == b.id, "期限のいちばん近いものを選ぶ")
    check(HubRenewal.next(in: [a, b, row("playing", expiresIn: 5 * day, running: true)], now: now) == nil, "どれかが実行中なら始めない")
    check(HubRenewal.next(in: [a, b, row("installing", expiresIn: 5 * day, busy: "インストールしています…")], now: now) == nil, "どれかが起動・インストールの途中なら始めない")
    check(HubRenewal.next(in: [row("self", expiresIn: hour, running: true)], now: now) == nil, "自分が実行中でも始めない")
}

test("入れ直し：同じ署名で試みるのは 1 回。期限が切れたあとは、間を置いて試みる") {
    let tried = row("tried", expiresIn: 30 * hour, triedExpiryIn: 30 * hour, triedAgo: 2 * hour)
    check(HubRenewal.next(in: [tried], now: now) == nil, "同じ期限でもう試みた（期限の前）→ 待つ")
    let stillTried = row("tried", expiresIn: 30 * hour, triedExpiryIn: 30 * hour, triedAgo: 40 * hour)
    check(HubRenewal.next(in: [stillTried], now: now) == nil, "何時間たっても、期限の前はもう試みない")
    let renewed = row("renewed", expiresIn: 30 * hour, triedExpiryIn: -5 * day, triedAgo: 5 * day)
    check(HubRenewal.next(in: [renewed], now: now) == renewed.id, "前に試みたのは別の（古い）署名 → 入れ直す")
    let expiredSoon = row("expired", expiresIn: -hour, triedExpiryIn: -hour, triedAgo: 2 * hour)
    check(HubRenewal.next(in: [expiredSoon], now: now) == nil, "期限切れ、2 時間前に試みた → まだ待つ")
    let expiredLater = row("expired", expiresIn: -hour, triedExpiryIn: -hour, triedAgo: 7 * hour)
    check(HubRenewal.next(in: [expiredLater], now: now) == expiredLater.id, "期限切れ、7 時間前に試みた → もう一度")
    let other = row("other", expiresIn: 20 * hour)
    check(HubRenewal.next(in: [tried, other], now: now) == other.id, "待っているものがあっても、ほかの対象は入れ直す")
    check(HubRenewal.sameExpiry(now, now.addingTimeInterval(0.4)) && !HubRenewal.sameExpiry(now, now.addingTimeInterval(2)), "同じ期限かは、1 秒より近いかで見る")
}

// MARK: - 一覧のファイル

test("一覧：読めない行は飛ばして、ほかの行を残す。読めない行があったことが分かる") {
    let good = HubApp(name: "Good", kind: .xcodeProject, path: "/p/Good")
    let goodJSON = String(decoding: try JSONEncoder().encode(good), as: UTF8.self)
    let both = HubStore.decode(Data("[\(goodJSON), {\"id\":\"x\",\"name\":\"Bad\",\"kind\":\"futureKind\",\"path\":\"/p/Bad\"}]".utf8))
    check(both.apps == [good] && both.lost, "知らない種類の行は飛ばし、読める行は残す")
    let clean = HubStore.decode(Data("[\(goodJSON)]".utf8))
    check(clean.apps == [good] && !clean.lost, "全部読めれば、失ったものは無い")
    let garbage = HubStore.decode(Data("これは JSON ではない".utf8))
    check(garbage.apps.isEmpty && garbage.lost, "形の違うファイルは空になるが、失ったことが分かる")
    let empty = HubStore.decode(Data())
    check(empty.apps.isEmpty && !empty.lost, "空のファイルは、失ったものが無い扱い")
    var tried = good
    tried.renewTriedExpiry = now
    tried.renewTriedAt = now.addingTimeInterval(-60)
    let again = HubStore.decode(try JSONEncoder().encode([tried]))
    check(again.apps.first.map { HubRenewal.sameExpiry($0.renewTriedExpiry, now) } == true, "入れ直しの覚え書きは、保存して読み直しても同じ期限と分かる")
}

test("一覧：ほかから足された登録だけを取り込む") {
    let a = HubApp(name: "A", kind: .xcodeProject, path: "/p/A"), b = HubApp(name: "B", kind: .xcodeProject, path: "/p/B")
    var samePath = HubApp(name: "A2", kind: .xcodeProject, path: "/p/A")
    samePath.bundleID = "x"
    check(HubStore.additions(in: [a, b], notIn: [a]) == [b], "いまの一覧に無いものだけ")
    check(HubStore.additions(in: [samePath], notIn: [a]).isEmpty, "同じ場所のものは、番号が違っても足さない")
    check(HubStore.additions(in: [], notIn: [a]).isEmpty, "ファイルから消えていても、いまの一覧は減らさない")
}

test("iOS アプリの見分け方、Xcode のビルドの置き場所の決め方") {
    check(HubInstall.isIOSApp(["CFBundleSupportedPlatforms": ["iPhoneOS"]]), "対応プラットフォームが iPhoneOS → iOS アプリ")
    check(!HubInstall.isIOSApp(["CFBundleSupportedPlatforms": ["MacOSX"]]), "MacOSX だけ → iOS アプリでない")
    check(HubInstall.isIOSApp(["DTPlatformName": "iphoneos"]), "対応プラットフォームの欄が無ければ、ビルドの対象で見る")
    check(!HubInstall.isIOSApp(["CFBundleIdentifier": "x"]) && !HubInstall.isIOSApp(nil), "どちらも無い・読めない → iOS アプリでない")

    let project = URL(fileURLWithPath: "/Volumes/Work/Games/Game-iOS/Unity-iPhone.xcodeproj")
    check(DerivedDataIndex.root(forProject: project, custom: nil) == DerivedDataIndex.defaultRoot, "設定が無ければ、既定の場所")
    check(DerivedDataIndex.root(forProject: project, custom: "/Volumes/SSD/DerivedData").path == "/Volumes/SSD/DerivedData", "絶対パスの設定 → その場所")
    check(DerivedDataIndex.root(forProject: project, custom: "~/Build").path == NSHomeDirectory() + "/Build", "~ で始まる設定 → ホームフォルダの下")
    check(DerivedDataIndex.root(forProject: project, custom: "DerivedData").path == "/Volumes/Work/Games/Game-iOS/DerivedData", "相対パスの設定 → プロジェクトのあるフォルダから見た場所")
}

// MARK: - DerivedData の覚え書き

let fm = FileManager.default
let work = fm.temporaryDirectory.appendingPathComponent("mn1hub-core-\(getpid())", isDirectory: true)

func makeBuildFolder(_ root: URL, _ name: String, workspace: String?) throws -> URL {
    let dir = root.appendingPathComponent(name, isDirectory: true)
    try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    if let workspace { try writeInfo(dir, workspace: workspace) }
    return dir
}

func writeInfo(_ dir: URL, workspace: String) throws {
    let data = try PropertyListSerialization.data(fromPropertyList: ["WorkspacePath": workspace, "LastAccessedDate": Date()], format: .binary, options: 0)
    try data.write(to: dir.appendingPathComponent("info.plist"))
}

func names(_ urls: [URL]) -> [String] { urls.map(\.lastPathComponent).sorted() }

test("DerivedData：プロジェクトごとのフォルダを見つける。増えたら見つけ、消えたら外す") {
    let root = work.appendingPathComponent("DerivedData-a", isDirectory: true)
    let index = DerivedDataIndex(root: root, retryInterval: 0)
    check(index.directories(forProject: "/p/Game/Unity-iPhone.xcodeproj").isEmpty, "DerivedData が無い → 空")

    _ = try makeBuildFolder(root, "Unity-iPhone-aaaa", workspace: "/p/Game/Unity-iPhone.xcodeproj")
    _ = try makeBuildFolder(root, "Unity-iPhone-bbbb", workspace: "/p/Other/Unity-iPhone.xcodeproj")
    _ = try makeBuildFolder(root, "ModuleCache.noindex", workspace: "/p/Game/Unity-iPhone.xcodeproj")
    check(names(index.directories(forProject: "/p/Game/Unity-iPhone.xcodeproj")) == ["Unity-iPhone-aaaa"], "同じ名前のプロジェクトでも、場所で見分ける")
    check(names(index.directories(forProject: "/p/Other/Unity-iPhone.xcodeproj")) == ["Unity-iPhone-bbbb"], "もう一方も見つける")
    check(index.directories(forProject: "/p/None/Unity-iPhone.xcodeproj").isEmpty, "関係ないプロジェクト → 空")

    usleep(20_000)   // フォルダの更新日時が変わるのを確かにする
    _ = try makeBuildFolder(root, "Unity-iPhone-cccc", workspace: "/p/Game/Unity-iPhone.xcodeproj")
    check(names(index.directories(forProject: "/p/Game/Unity-iPhone.xcodeproj")) == ["Unity-iPhone-aaaa", "Unity-iPhone-cccc"], "あとから増えたフォルダも見つける")

    usleep(20_000)
    try fm.removeItem(at: root.appendingPathComponent("Unity-iPhone-aaaa"))
    check(names(index.directories(forProject: "/p/Game/Unity-iPhone.xcodeproj")) == ["Unity-iPhone-cccc"], "消えたフォルダは外す")
}

test("DerivedData：info.plist があとから書かれたフォルダは、読み直して見つける") {
    let root = work.appendingPathComponent("DerivedData-b", isDirectory: true)
    let late = try makeBuildFolder(root, "Unity-iPhone-late", workspace: nil)
    let quick = DerivedDataIndex(root: root, retryInterval: 0)
    check(quick.directories(forProject: "/p/Late/Unity-iPhone.xcodeproj").isEmpty, "info.plist がまだ無い → 空")
    let slow = DerivedDataIndex(root: root, retryInterval: 3600)
    check(slow.directories(forProject: "/p/Late/Unity-iPhone.xcodeproj").isEmpty, "（間隔の長い方も、最初は空）")
    try writeInfo(late, workspace: "/p/Late/Unity-iPhone.xcodeproj")   // フォルダの中に書くだけなので、DerivedData 自身の更新日時は変わらない
    check(names(quick.directories(forProject: "/p/Late/Unity-iPhone.xcodeproj")) == ["Unity-iPhone-late"], "読み直すと見つかる")
    check(slow.directories(forProject: "/p/Late/Unity-iPhone.xcodeproj").isEmpty, "読み直す間隔の前は、読み直さない（毎回は読まない）")
}

try? fm.removeItem(at: work)
print("\n合格 \(passedChecks) 件、不合格 \(failedChecks.count) 件")
for f in failedChecks { print("  - \(f)") }
exit(failedChecks.isEmpty ? 0 : 1)
