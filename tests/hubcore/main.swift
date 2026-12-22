import Foundation

// MN1Hub の土台のうち、計算だけの部分のテスト（画面も Xcode も実機も使わない）：
// 自動の再インストールの判断（HubRenewal）、署名の確認（HubSigning、HubSigner）、設定（HubSettings）、DerivedData の覚え書き（DerivedDataIndex）。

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

// MARK: - 見分け方

test("ELF-MN1 の画面：名前で見分ける") {
    check(HubScreens.isMN1(name: "SR Display MN"), "実機の名前")
    check(!HubScreens.isMN1(name: "SONY TV") && !HubScreens.isMN1(name: "LG HDR 4K"), "同じ解像度のテレビやモニターは違う")
}

test("証明書：開発用だけを数える") {
    check(HubSigning.isDevelopment("Apple Development: someone (ABCDE12345)") && HubSigning.isDevelopment("iPhone Developer: someone"), "開発用")
    check(!HubSigning.isDevelopment("Developer ID Application: someone") && !HubSigning.isDevelopment("Apple Distribution: someone"), "配布用は数えない")
}

// MARK: - 自動の再インストールの判断

let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
let hour: TimeInterval = 3600, day: TimeInterval = 24 * 3600

func row(_ name: String, kind: HubApp.Kind = .xcodeProject, expiresIn: TimeInterval?, installed: Bool = true, running: Bool = false,
         busy: String? = nil, triedExpiryIn: TimeInterval? = nil, triedAgo: TimeInterval? = nil) -> HubRow {
    var app = HubApp(name: name, kind: kind, path: "/tmp/\(name)")
    app.renewTriedExpiry = triedExpiryIn.map { now.addingTimeInterval($0) }
    app.renewTriedAt = triedAgo.map { now.addingTimeInterval(-$0) }
    return HubRow(app: app, installed: installed, running: running, hasBridge: true, expiry: expiresIn.map { now.addingTimeInterval($0) }, busy: busy)
}

test("再インストール：期限が 2 日より近い Xcode プロジェクトのアプリだけが対象") {
    check(HubRenewal.due(in: [row("far", expiresIn: 3 * day)], now: now).isEmpty, "期限まで 3 日 → まだ")
    let near = row("near", expiresIn: 1 * day)
    check(HubRenewal.due(in: [near], now: now) == [near.id], "期限まで 1 日 → 対象")
    let expired = row("expired", expiresIn: -hour)
    check(HubRenewal.due(in: [expired], now: now) == [expired.id], "期限切れ → 対象")
    check(HubRenewal.due(in: [row("store", kind: .installed, expiresIn: hour)], now: now).isEmpty, "インストール済みのアプリ（Xcode プロジェクトでない）は対象外")
    check(HubRenewal.due(in: [row("none", expiresIn: nil)], now: now).isEmpty, "期限が分からないものは対象外")
    check(HubRenewal.due(in: [row("gone", expiresIn: hour, installed: false)], now: now).isEmpty, "入っていないものは対象外")
}

test("再インストール：使っている間は始めない。期限の近い順に調べる") {
    let a = row("a", expiresIn: 30 * hour), b = row("b", expiresIn: 5 * hour), c = row("c", expiresIn: 40 * hour)
    check(HubRenewal.due(in: [a, b, c], now: now) == [b.id, a.id, c.id], "期限の近い順")
    check(HubRenewal.due(in: [a, b, row("playing", expiresIn: 5 * day, running: true)], now: now).isEmpty, "どれかが実行中なら始めない")
    check(HubRenewal.due(in: [a, b, row("installing", expiresIn: 5 * day, busy: "インストールしています…")], now: now).isEmpty, "どれかが起動・インストールの途中なら始めない")
}

test("再インストール：同じ署名で試みるのは 1 回だけ。期限が切れても、くり返さない") {
    let tried = row("tried", expiresIn: 30 * hour, triedExpiryIn: 30 * hour, triedAgo: 2 * hour)
    check(HubRenewal.due(in: [tried], now: now).isEmpty, "同じ期限でもう試みた → 始めない")
    let expired = row("expired", expiresIn: -10 * day, triedExpiryIn: -10 * day, triedAgo: 9 * day)
    check(HubRenewal.due(in: [expired], now: now).isEmpty, "期限が切れて何日たっても、自動ではやり直さない")
    let renewed = row("renewed", expiresIn: 30 * hour, triedExpiryIn: -5 * day, triedAgo: 5 * day)
    check(HubRenewal.due(in: [renewed], now: now) == [renewed.id], "前に試みたのは別の（古い）署名 → 対象")
    let other = row("other", expiresIn: 20 * hour)
    check(HubRenewal.due(in: [tried, other], now: now) == [other.id], "試みたものがあっても、ほかの対象は残る")
    check(HubRenewal.sameExpiry(now, now.addingTimeInterval(0.4)) && !HubRenewal.sameExpiry(now, now.addingTimeInterval(2)), "同じ期限かは、1 秒より近いかで見る")
}

// MARK: - 署名の確認

let certificateA = Data("certificate A".utf8), certificateB = Data("certificate B".utf8)
let team = "ABCDE12345", bundle = "com.example.game"

func profile(expiresIn: TimeInterval, bundle: String = bundle, team: String = team, certificates: [Data] = [certificateA],
             devices: [String] = ["mac"], extra: [String: Any] = [:]) -> HubProfile {
    let entitlements = ["application-identifier": "\(team).\(bundle)", "get-task-allow": true].merging(extra) { $1 }
    let xml = try! PropertyListSerialization.data(fromPropertyList: [
        "Name": "Test", "TeamIdentifier": [team], "ExpirationDate": now.addingTimeInterval(expiresIn), "ProvisionedDevices": devices,
        "DeveloperCertificates": certificates, "Entitlements": entitlements] as [String: Any], format: .xml, options: 0)
    return HubProfile(Data([0x30, 0x82]) + xml + Data([0, 1]))!
}

func identity(_ status: HubIdentity.Status, _ certificate: Data = certificateA, team: String = team, xcode: Bool = true, codesign: Bool = true) -> HubIdentity {
    HubIdentity(certificate: certificate, teamID: team, status: status, key: HubKeyAccess(xcode: xcode, codesign: codesign))
}

/// アプリ本体とフレームワークを持つ Xcode プロジェクト（Unity の書き出しと同じ組み立て）。
func pbxproj(team: String = team, bundles: [String] = [bundle, bundle], app: String = "", project: String = "", configuration: String = "",
             extraTarget: String? = nil) -> Data {
    let configs = bundles.enumerated().map { i, id in
        "C\(i) = {isa = XCBuildConfiguration; name = N\(i); \(configuration) buildSettings = {DEVELOPMENT_TEAM = \"\(team)\"; PRODUCT_BUNDLE_IDENTIFIER = \"\(id)\"; \(app)};};"
    }.joined(separator: "\n")
    let shared = bundles.indices.map { "S\($0) = {isa = XCBuildConfiguration; name = N\($0); buildSettings = {SDKROOT = iphoneos; \(project)};};" }.joined(separator: "\n")
    return Data("""
    // !$*UTF8*$!
    { archiveVersion = 1; objectVersion = 54; objects = {
    P = {isa = PBXProject; buildConfigurationList = LP; targets = (T, F\(extraTarget == nil ? "" : ", X"));};
    LP = {isa = XCConfigurationList; buildConfigurations = (\(bundles.indices.map { "S\($0)" }.joined(separator: ", ")));};
    T = {isa = PBXNativeTarget; buildConfigurationList = LT; productType = "com.apple.product-type.application";};
    LT = {isa = XCConfigurationList; buildConfigurations = (\(bundles.indices.map { "C\($0)" }.joined(separator: ", ")));};
    F = {isa = PBXNativeTarget; buildConfigurationList = LF; productType = "com.apple.product-type.framework";};
    LF = {isa = XCConfigurationList; buildConfigurations = ();};
    \(extraTarget.map { "X = {isa = PBXNativeTarget; buildConfigurationList = LF; productType = \"\($0)\";};" } ?? "")
    \(configs)
    \(shared)
    }; rootObject = P; }
    """.utf8)
}

func decide(installed: HubProfile? = profile(expiresIn: hour), project: Data = pbxproj(), profiles: [HubProfile] = [profile(expiresIn: 6 * day)],
            identities: [HubIdentity] = [identity(.valid)]) -> HubSigning.Decision {
    HubSigning.decide(installed: installed, project: HubProjectSigning(pbxproj: project), profiles: profiles, identities: identities, now: now)
}

func stops(_ decision: HubSigning.Decision, _ words: String) -> Bool {
    if case .stop(let reason) = decision { return reason.contains(words) }
    return false
}

test("署名：材料が全部そろっているときだけ始める") {
    check(decide() == .ready, "有効な証明書と、期限の延びたプロファイルがある → 始める")
    check(decide(identities: [identity(.revoked, certificateB), identity(.valid)]) == .ready, "取り消された証明書が残っていても、使うものが有効なら始める")
    check(stops(decide(installed: nil), "読み取れません"), "インストール済みのアプリの署名が読めない → 止まる")
}

test("署名：有効な証明書が無ければ始めない") {
    check(stops(decide(identities: []), "有効な開発用の証明書"), "証明書が無い")
    check(stops(decide(identities: [identity(.revoked)]), "有効な開発用の証明書"), "取り消し済み")
    check(stops(decide(identities: [identity(.expired)]), "有効な開発用の証明書"), "期限切れ")
    check(stops(decide(identities: [identity(.unknown)]), "確認できません"), "失効を確認できない（オフラインなど）")
    check(stops(decide(identities: [identity(.valid, team: "ZZZZZ99999")]), "有効な開発用の証明書"), "別のチームの証明書")
}

test("署名：Xcode が新しい署名ファイルを作ることになるときは始めない") {
    let needsNew = "新しい署名を作る必要"
    check(stops(decide(profiles: []), needsNew), "有効な証明書があっても、プロファイルが無い")
    check(stops(decide(profiles: [profile(expiresIn: hour)]), needsNew), "いまと同じ期限のものしか無い")
    check(stops(decide(profiles: [profile(expiresIn: 1.5 * day)]), needsNew), "少し延びるだけで、すぐまた対象になる")
    check(stops(decide(profiles: [profile(expiresIn: 6 * day, bundle: "com.example.other")]), needsNew), "別のアプリ用")
    check(stops(decide(profiles: [profile(expiresIn: 6 * day, bundle: "*")]), needsNew), "ワイルドカードの App ID 用")
    check(stops(decide(profiles: [profile(expiresIn: 6 * day, certificates: [certificateB])]), needsNew), "手元の証明書が入っていない")
    check(stops(decide(profiles: [profile(expiresIn: 6 * day, certificates: [certificateB])], identities: [identity(.valid), identity(.revoked, certificateB)]), needsNew), "入っているのは取り消された証明書だけ")
    check(stops(decide(profiles: [profile(expiresIn: 6 * day, devices: ["iphone"])]), needsNew), "この Mac が入っていないかもしれない")
    check(stops(decide(profiles: [profile(expiresIn: 6 * day, extra: ["com.apple.developer.x": true])]), needsNew), "エンタイトルメントが違う")
}

test("署名：プロジェクトの設定がインストール済みのアプリと違えば始めない（新しい App ID を作らせない）") {
    let differs = "署名の設定"
    check(stops(decide(project: pbxproj(bundles: ["com.example.new", "com.example.new"])), differs), "バンドル ID が変わった")
    check(stops(decide(project: pbxproj(bundles: [bundle, "com.example.debug"])), differs), "構成ごとにバンドル ID が違う")
    check(stops(decide(project: pbxproj(bundles: ["game", "game"])), differs), "バンドル ID の終わりだけが同じ")
    check(stops(decide(project: pbxproj(team: "ZZZZZ99999")), differs), "チームが違う")
    check(stops(decide(project: pbxproj(team: "")), differs), "チームが決まっていない")
    check(stops(decide(project: pbxproj(app: "\"PRODUCT_BUNDLE_IDENTIFIER[sdk=iphoneos*]\" = \"com.example.x\";")), differs), "条件つきの設定がある")
    check(stops(decide(project: pbxproj(app: "CODE_SIGN_ENTITLEMENTS = \"a.entitlements\";")), differs), "エンタイトルメントのファイルがある")
    check(stops(decide(project: pbxproj(project: "CODE_SIGN_ENTITLEMENTS = \"a.entitlements\";")), differs), "プロジェクト全体の設定にエンタイトルメントのファイルがある")
    check(stops(decide(project: pbxproj(configuration: "baseConfigurationReference = Z;")), differs), "xcconfig を使っている")
    check(stops(decide(project: pbxproj(extraTarget: "com.apple.product-type.app-extension")), differs), "拡張機能がある")
    check(stops(decide(project: Data("broken {".utf8)), differs), "プロジェクトを読めない")
}

test("署名のコマンド：そのプロジェクトの codesign だけを見つけ、経過時間を読む") {
    let mine = "/Volumes/Work/Library/Developer/Xcode/DerivedData/Unity-iPhone-aaaa"
    let ps = """
      101       05:03 /usr/bin/codesign --force --sign ABC \(mine)/Build/Products/Game.app
      102       00:02 /usr/bin/codesign --force --sign ABC \(mine)bbbb/Build/Products/Other.app
      103 1-02:03:04 /usr/bin/codesign --force \(mine)/Build/x.framework
      104       05:03 /usr/bin/clang \(mine)/Build/a.c
      105       05:03 vim codesign \(mine)/Build/note
    """
    let found = HubSigner.parse(ps, directories: [mine])
    check(found == [.init(pid: 101, age: 303), .init(pid: 103, age: 93784)], "\(found)")
    check(HubSigner.parse(ps, directories: []).isEmpty && HubSigner.parse(ps, directories: [""]).isEmpty, "フォルダが分からなければ、何も選ばない")
    check(HubSigner.seconds("01:02:03") == 3723 && HubSigner.seconds("x") == nil && HubSigner.seconds("5") == nil, "経過時間の形")
}

test("署名のコマンド：止まって残ったものを終了させる。前からあるものと、別のプロジェクトのものには触れない") {
    let base = FileManager.default.temporaryDirectory.appendingPathComponent("mn1hub-signer-\(getpid())", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: base) }
    setenv("MN1HUB_DERIVED_DATA", base.path, 1)   // 本物の DerivedData は見ない
    let project = URL(fileURLWithPath: "/p/Game/Unity-iPhone.xcodeproj")
    for (name, workspace) in [("Game-aaaa", project.path), ("Other-bbbb", "/p/Other/Unity-iPhone.xcodeproj")] {
        let dir = base.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try PropertyListSerialization.data(fromPropertyList: ["WorkspacePath": workspace], format: .xml, options: 0).write(to: dir.appendingPathComponent("info.plist"))
    }
    // codesign と名乗って待ち続け、終了の合図（SIGTERM）を無視するプロセス
    func fake(_ name: String) throws -> Process {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", "exec -a /usr/bin/codesign /bin/bash -c 'trap \"\" TERM; while :; do sleep 1; done' \"$0\"", base.appendingPathComponent(name).path + "/Game.app"]
        try process.run()
        return process
    }
    let old = try fake("Game-aaaa")
    Thread.sleep(forTimeInterval: 4)
    let since = Date()
    let stuck = try fake("Game-aaaa"), other = try fake("Other-bbbb")
    defer { for process in [old, stuck, other] where process.isRunning { kill(process.processIdentifier, SIGKILL) } }
    Thread.sleep(forTimeInterval: 1)
    check(Set(HubSigner.running(for: project).map(\.pid)) == [old.processIdentifier, stuck.processIdentifier], "そのプロジェクトの 2 つを見つける")
    HubSigner.finishLeftovers(for: project, since: since)
    Thread.sleep(forTimeInterval: 0.5)
    check(!stuck.isRunning, "このビルドで残ったもの → 終了させる")
    check(old.isRunning, "ビルドの前からあるもの → そのまま")
    check(other.isRunning, "別のプロジェクトのもの → そのまま")
}

test("外のコマンド：終了の合図を無視する相手も、時間切れで止める") {
    let start = Date()
    let result = HubInstall.run("/bin/bash", ["-c", "trap '' TERM; while :; do :; done"], timeout: 0.5)
    check(result.status != 0 && Date().timeIntervalSince(start) < 9, "\(Date().timeIntervalSince(start)) 秒")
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

test("署名：有効な証明書があっても、鍵を使えなければ自動では始めない") {
    check(stops(decide(identities: [identity(.valid, xcode: false)]), "Xcode から使えない"), "xcodebuild が作った鍵しか無い")
    check(stops(decide(identities: [identity(.valid, codesign: false)]), "許可する操作"), "codesign が許可の画面で止まる")
    check(stops(decide(identities: [identity(.valid, xcode: false), identity(.valid, certificateB)]), "新しい署名"), "使える鍵の証明書が、プロファイルに入っていない")
}

func warns(_ identities: [HubIdentity], teams: Set<String> = [team], _ words: String) -> Bool {
    if case .newCertificate(let reason) = HubSigning.risk(teams: teams, identities: identities) { return reason.contains(words) }
    return false
}

test("手動の再インストール：新しい証明書が作られそうなときだけ知らせる") {
    check(HubSigning.risk(teams: [team], identities: [identity(.valid)]) == .none(asksForKey: false), "Xcode が使える有効な証明書がある → そのまま始める")
    check(HubSigning.risk(teams: [team], identities: [identity(.valid, codesign: false)]) == .none(asksForKey: true), "codesign だけ使えない → 始めて、許可の画面のことを知らせる")
    check(HubSigning.risk(teams: [team], identities: [identity(.valid, xcode: false), identity(.valid, certificateB)]) == .none(asksForKey: false), "使える証明書が 1 つでもあれば始める")
    check(warns([identity(.valid, xcode: false)], "Xcode からは使えません"), "xcodebuild が作った鍵しか無い")
    check(warns([identity(.valid, xcode: false), identity(.revoked, certificateB)], "Xcode からは使えません"), "Xcode が作った方は取り消し済み")
    check(warns([], "有効な開発用の証明書がありません"), "証明書が無い")
    check(warns([identity(.revoked), identity(.expired, certificateB)], "有効な開発用の証明書がありません"), "取り消し済みと期限切れだけ")
    check(warns([identity(.unknown)], "確認できませんでした"), "失効を確認できない（オフラインなど）")
    check(warns([identity(.valid, team: "ZZZZZ99999")], "有効な開発用の証明書がありません"), "別のチームの証明書だけ")
    check(warns([identity(.valid)], teams: [], "開発チームが設定されていないか"), "チームが分からない")
    check(warns([identity(.valid)], teams: [team, "ZZZZZ99999"], "開発チームが設定されていないか"), "チームが 1 つに決まらない")
}

test("鍵を使えるプログラムの一覧を読む") {
    let xcode = "/Applications/Xcode.app", signer = "/usr/bin/codesign"
    func access(_ apps: [String]?, _ partitions: [String]?) -> HubKeyAccess { HubKeyAccess(apps: apps, partitions: partitions, xcodePath: xcode) }
    check(access([xcode, signer], ["teamid:59GAB85EFG", "apple:"]) == HubKeyAccess(xcode: true, codesign: true), "Xcode が作り、許可も済んだ鍵")
    check(access([xcode, signer], ["teamid:59GAB85EFG"]) == HubKeyAccess(xcode: true, codesign: false), "Xcode が作ったばかりの鍵")
    check(access([xcode + "/Contents/Developer/usr/bin/xcodebuild", signer], ["apple:"]) == HubKeyAccess(xcode: false, codesign: true), "xcodebuild が作った鍵")
    check(access(nil, nil) == HubKeyAccess(xcode: true, codesign: true), "どのプログラムでも使える鍵")
    check(access([], []) == HubKeyAccess(xcode: false, codesign: false), "一覧が空")
    let plist = try PropertyListSerialization.data(fromPropertyList: ["Partitions": ["apple:", "teamid:X"]], format: .xml, options: 0)
    check(HubKeyAccess.partitions(plist.map { String(format: "%02x", $0) }.joined()) == ["apple:", "teamid:X"], "署名元の一覧を 16 進の文字から読む")
    check(HubKeyAccess.partitions("") == nil && HubKeyAccess.partitions("abc") == nil && HubKeyAccess.partitions("zz") == nil, "読めない一覧 → nil")
}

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
