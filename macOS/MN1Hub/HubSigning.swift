import AppKit
import Security

// 自動の再インストールを始めてよいかを、署名の面から確かめる（調べるだけ。証明書、鍵、署名ファイルを作ったり変えたりしない）。
//
// Xcode の自動署名は、使える署名が Mac に無いと、Apple のサーバーに新しい証明書や App ID、プロビジョニングプロファイルを作らせる。
// 無料のアカウントでは、新しい証明書ができると前の証明書が取り消され、それで署名したほかのアプリが開けなくなる。
// 有効な証明書がキーチェーンにあるだけでは足りない。証明書の秘密鍵には、使ってよいプログラムの一覧が付いていて、xcodebuild（コマンド）が
// 作った鍵の一覧には Xcode 本体が入っていない。その鍵しか無いと、Xcode 本体は新しい証明書を作ると見られる（実際に起きた）。
// - 手動の再インストール：Xcode 本体が使える有効な鍵が無ければ、始める前に知らせて、利用者に選んでもらう（risk）
// - 自動の再インストール：それに加えて、Xcode が何も作らずに済む材料が全部そろっているとき、つまり、同じアプリ用の、期限の延びた
//   プロファイルがすでに Mac にあるときだけ始める（decide）

/// プロビジョニングプロファイルの中身のうち、確かめるのに使う部分。
struct HubProfile {
    var name: String
    var teamID: String
    /// application-identifier（チーム ID とバンドル ID）。
    var appID: String
    var expires: Date
    var devices: Set<String>
    var certificates: [Data]
    var entitlements: NSDictionary

    init?(_ data: Data) {
        guard let xml = HubInstall.embeddedPlist(in: data),
              let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any],
              let team = (plist["TeamIdentifier"] as? [String])?.first,
              let expires = plist["ExpirationDate"] as? Date,
              let entitlements = plist["Entitlements"] as? [String: Any],
              let appID = entitlements["application-identifier"] as? String else { return nil }
        self.name = plist["Name"] as? String ?? ""
        self.teamID = team
        self.appID = appID
        self.expires = expires
        self.devices = Set(plist["ProvisionedDevices"] as? [String] ?? [])
        self.certificates = plist["DeveloperCertificates"] as? [Data] ?? []
        self.entitlements = entitlements as NSDictionary
    }
}

/// キーチェーンにある、秘密鍵とそろった署名用の証明書。
struct HubIdentity {
    enum Status { case valid, revoked, expired, unknown }
    var certificate: Data
    var teamID: String
    var status: Status
    var key = HubKeyAccess(xcode: true, codesign: true)
}

/// 秘密鍵を、許可の画面を出さずに使えるプログラム。
struct HubKeyAccess: Equatable {
    /// Xcode 本体。
    var xcode: Bool
    /// 署名のコマンド（codesign）。使えないと、キーチェーンの許可の画面が出て、答えるまで署名が止まる。
    var codesign: Bool

    /// apps は鍵を使ってよいプログラムの場所（nil は、どれでもよい）、partitions はプログラムの署名元の一覧（nil は、決まりが無い）。
    init(apps: [String]?, partitions: [String]?, xcodePath: String) {
        xcode = apps?.contains(xcodePath) ?? true
        codesign = (apps?.contains("/usr/bin/codesign") ?? true)
            && (partitions.map { $0.contains("apple:") || $0.contains("apple-tool:") } ?? true)
    }

    init(xcode: Bool, codesign: Bool) {
        self.xcode = xcode
        self.codesign = codesign
    }

    /// 署名元の一覧は、プロパティリストを 16 進の文字にした形で入っている。
    static func partitions(_ hex: String) -> [String]? {
        let digits = Array(hex.utf8)
        guard digits.count % 2 == 0, !digits.isEmpty else { return nil }
        var data = Data()
        for i in stride(from: 0, to: digits.count, by: 2) {
            guard let byte = UInt8(String(decoding: digits[i...(i + 1)], as: UTF8.self), radix: 16) else { return nil }
            data.append(byte)
        }
        return (try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])?["Partitions"] as? [String]
    }
}

/// Xcode プロジェクトの、アプリ本体の署名の設定。
struct HubProjectSigning: Equatable {
    var teamIDs: Set<String>
    var bundleIDs: Set<String>
    /// 拡張機能（アプリとは別の App ID が要る）が入っているか。
    var hasExtensions: Bool
    /// エンタイトルメントのファイルを指定しているか。
    var hasEntitlementsFile: Bool

    /// project.pbxproj から読む。読めないか、アプリ本体のターゲットが 1 つに決まらなければ nil。
    init?(pbxproj data: Data) {
        guard let root = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let objects = root["objects"] as? [String: [String: Any]],
              let projectID = root["rootObject"] as? String, let project = objects[projectID] else { return nil }
        func configurations(_ owner: [String: Any]) -> [String: [String: Any]] {
            let list = (owner["buildConfigurationList"] as? String).flatMap { objects[$0] }
            var result: [String: [String: Any]] = [:]
            for id in list?["buildConfigurations"] as? [String] ?? [] {
                guard let object = objects[id], let name = object["name"] as? String else { continue }
                // 設定が別のファイル（xcconfig）にもあると、ここだけでは値が決まらない
                result[name] = object["baseConfigurationReference"] == nil ? object["buildSettings"] as? [String: Any] ?? [:] : ["": ""]
            }
            return result
        }
        let targets = (project["targets"] as? [String] ?? []).compactMap { objects[$0] }
        let types = targets.map { $0["productType"] as? String ?? "" }
        let apps = zip(targets, types).filter { $0.1 == "com.apple.product-type.application" }.map(\.0)
        guard apps.count == 1 else { return nil }
        let shared = configurations(project), own = configurations(apps[0])
        guard !own.isEmpty, !(Array(shared.values) + Array(own.values)).contains(where: { $0[""] != nil }) else { return nil }
        var teams = Set<String>(), bundles = Set<String>(), entitlements = false
        for (name, settings) in own {
            func value(_ key: String) -> String {
                // 条件つきの設定（KEY[sdk=…]）があると、どの値が使われるか決まらないので、読めないものとして扱う
                let all = [settings, shared[name] ?? [:]]
                if all.contains(where: { $0.keys.contains { $0.hasPrefix(key + "[") } }) { return "" }
                return all.compactMap { $0[key] as? String }.first ?? ""
            }
            teams.insert(value("DEVELOPMENT_TEAM"))
            bundles.insert(value("PRODUCT_BUNDLE_IDENTIFIER"))
            if [settings, shared[name] ?? [:]].contains(where: { $0.keys.contains { $0.hasPrefix("CODE_SIGN_ENTITLEMENTS") && ($0.hasSuffix("]") || !value($0).isEmpty) } }) {
                entitlements = true
            }
        }
        self.teamIDs = teams
        self.bundleIDs = bundles
        self.hasExtensions = types.contains { $0.contains("app-extension") || $0.contains("extensionkit-extension") || $0.contains("watch") }
        self.hasEntitlementsFile = entitlements
    }
}

enum HubSigning {
    enum Decision: Equatable {
        case ready
        case stop(String)
    }

    /// 手動の再インストールで、Xcode が新しい証明書を作りそうか（計算だけ）。
    enum Risk: Equatable {
        /// Xcode 本体が使える有効な証明書がある。asksForKey は、署名のときにキーチェーンの許可の画面が出そうか。
        case none(asksForKey: Bool)
        /// 作りそうか、確かめられない。文は利用者に見せる理由。
        case newCertificate(String)
    }

    /// teams は、プロジェクトのチーム ID（決まらなければ、インストール済みのアプリのもの）。
    static func risk(teams: Set<String>, identities: [HubIdentity]) -> Risk {
        guard teams.count == 1, let team = teams.first, !team.isEmpty else {
            return .newCertificate("Xcode プロジェクトに開発チームが設定されていないか、1 つに決まらないため、使われる証明書を確認できませんでした。")
        }
        let mine = identities.filter { $0.teamID == team }
        let valid = mine.filter { $0.status == .valid }
        let usable = valid.filter(\.key.xcode)
        if !usable.isEmpty { return .none(asksForKey: !usable.contains(where: \.key.codesign)) }
        if !valid.isEmpty {
            return .newCertificate("有効な証明書はありますが、Xcode 以外のプログラム（xcodebuild など）が作ったもので、Xcode からは使えません。")
        }
        if mine.contains(where: { $0.status == .unknown }) {
            return .newCertificate("証明書が取り消されていないことを、Apple のサーバーで確認できませんでした。")
        }
        return .newCertificate("この Mac に、有効な開発用の証明書がありません。")
    }

    /// 自動で再インストールを始めてよいか（計算だけ）。理由が 1 つでも欠けていれば始めない。
    static func decide(installed: HubProfile?, project: HubProjectSigning?, profiles: [HubProfile], identities: [HubIdentity], now: Date) -> Decision {
        guard let installed else { return .stop("インストール済みのアプリの署名を読み取れませんでした") }
        let mine = identities.filter { $0.teamID == installed.teamID }
        let working = mine.filter { $0.status == .valid }
        if working.isEmpty {
            return .stop(mine.contains { $0.status == .unknown }
                ? "証明書が取り消されていないことを確認できませんでした"
                : "有効な開発用の証明書がキーチェーンにありません")
        }
        // 自動のときは、許可の画面に答える人がいないので、codesign も使えるものに限る
        let valid = working.filter { $0.key.xcode && $0.key.codesign }
        if valid.isEmpty {
            return .stop(working.contains(where: \.key.xcode)
                ? "署名のときに、キーチェーンの鍵の使用を許可する操作が必要です"
                : "有効な証明書を Xcode から使えないため、新しい証明書が作られるおそれがあります")
        }
        guard let project, project.teamIDs == [installed.teamID],
              project.bundleIDs.count == 1, let bundle = project.bundleIDs.first, installed.appID.hasSuffix("." + bundle),
              installed.appID.count == bundle.count + 11, !project.hasExtensions, !project.hasEntitlementsFile else {
            return .stop("Xcode プロジェクトの署名の設定が、インストール済みのアプリと同じであることを確認できませんでした")
        }
        let usable = profiles.contains { profile in
            profile.teamID == installed.teamID && profile.appID == installed.appID
                && profile.expires > installed.expires && profile.expires.timeIntervalSince(now) > HubRenewal.renewBefore
                && !installed.devices.isEmpty && profile.devices.isSuperset(of: installed.devices)
                && profile.entitlements == installed.entitlements
                && valid.contains { profile.certificates.contains($0.certificate) }
        }
        return usable ? .ready : .stop("期限を延ばすには、Xcode が新しい署名を作る必要があります")
    }

    // MARK: この Mac を調べる

    /// Mac にあるものを調べて判断する。証明書の失効の確認で Apple のサーバーに問い合わせるので、メインスレッドでは呼ばない。
    static func inspect(project: URL, install: URL, now: Date = Date()) -> Decision {
        let installed = HubInstall.innerApp(of: install)
            .flatMap { try? Data(contentsOf: $0.appendingPathComponent("embedded.mobileprovision")) }.flatMap(HubProfile.init)
        let settings = (try? Data(contentsOf: project.appendingPathComponent("project.pbxproj"))).flatMap(HubProjectSigning.init(pbxproj:))
        return decide(installed: installed, project: settings, profiles: localProfiles(), identities: identities(), now: now)
    }

    /// Mac にあるものを調べて、手動の再インストールで新しい証明書が作られそうかを見る。通信を待つので、メインスレッドでは呼ばない。
    static func inspectRisk(project: URL, install: URL?) -> Risk {
        risk(teams: teams(project: project, install: install), identities: identities())
    }

    /// 署名に使われるチーム ID。プロジェクトから読めなければ、インストール済みのアプリのもの。
    private static func teams(project: URL, install: URL?) -> Set<String> {
        let settings = (try? Data(contentsOf: project.appendingPathComponent("project.pbxproj"))).flatMap(HubProjectSigning.init(pbxproj:))
        let teams = (settings?.teamIDs ?? []).subtracting([""])
        return teams.isEmpty ? Set([install.flatMap(teamID(of:))].compactMap { $0 }) : teams
    }

    /// teams が 1 つに決まるときだけ、そのチーム ID。
    static func team(project: URL, install: URL?) -> String? {
        let found = teams(project: project, install: install)
        return found.count == 1 ? found.first : nil
    }

    static func teamID(of install: URL) -> String? {
        HubInstall.innerApp(of: install)
            .flatMap { try? Data(contentsOf: $0.appendingPathComponent("embedded.mobileprovision")) }.flatMap(HubProfile.init)?.teamID
    }

    static func localProfiles() -> [HubProfile] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return ["Library/Developer/Xcode/UserData/Provisioning Profiles", "Library/MobileDevice/Provisioning Profiles"].flatMap { path in
            ((try? FileManager.default.contentsOfDirectory(at: home.appendingPathComponent(path), includingPropertiesForKeys: nil)) ?? [])
                .filter { $0.pathExtension == "mobileprovision" }
                .compactMap { try? Data(contentsOf: $0) }.compactMap(HubProfile.init)
        }
    }

    /// キーチェーンの、秘密鍵とそろった証明書（鍵そのものは使わないので、macOS の許可の画面は出ない）。
    private static func keychainIdentities() -> [(certificate: SecCertificate, key: SecKey?)] {
        var result: CFTypeRef?
        let query: [CFString: Any] = [kSecClass: kSecClassIdentity, kSecMatchLimit: kSecMatchLimitAll, kSecReturnRef: true]
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess, let found = result as? [SecIdentity] else { return [] }
        return found.compactMap { identity in
            var certificate: SecCertificate?
            guard SecIdentityCopyCertificate(identity, &certificate) == errSecSuccess, let certificate else { return nil }
            // Developer ID や配布用の証明書は、このインストールには使われない
            var name: CFString?
            guard SecCertificateCopyCommonName(certificate, &name) == errSecSuccess, isDevelopment(name as String? ?? "") else { return nil }
            var key: SecKey?
            return (certificate, SecIdentityCopyPrivateKey(identity, &key) == errSecSuccess ? key : nil)
        }
    }

    /// iOS アプリの開発用の証明書の名前か。
    static func isDevelopment(_ name: String) -> Bool { name.hasPrefix("Apple Development:") || name.hasPrefix("iPhone Developer:") }

    /// 鍵を使ってよいプログラムの一覧を読む（鍵の中身は読まないので、許可の画面は出ない）。読めなければ、使えないものとして扱う。
    private static func access(of key: SecKey?) -> HubKeyAccess {
        let closed = HubKeyAccess(xcode: false, codesign: false)
        var access: SecAccess?
        // ファイル型のキーチェーンの鍵は SecKeychainItem でもある。そうでない鍵では、エラーが返る
        guard let key, SecKeychainItemCopyAccess(unsafeBitCast(key, to: SecKeychainItem.self), &access) == errSecSuccess, let access else { return closed }
        var list: CFArray?
        guard SecAccessCopyACLList(access, &list) == errSecSuccess, let entries = list as? [SecACL] else { return closed }
        var apps: [String]? = [], partitions: [String]?
        for entry in entries {
            var trusted: CFArray?, note: CFString?, prompt = SecKeychainPromptSelector()
            guard SecACLCopyContents(entry, &trusted, &note, &prompt) == errSecSuccess else { continue }
            let uses = SecACLCopyAuthorizations(entry) as? [String] ?? []
            if uses.contains(kSecACLAuthorizationSign as String) {
                guard let trusted = trusted as? [SecTrustedApplication] else { apps = nil; continue }   // nil は、どのプログラムでもよい
                apps?.append(contentsOf: trusted.compactMap { app in
                    var data: CFData?
                    guard SecTrustedApplicationCopyData(app, &data) == errSecSuccess, let data = data as Data? else { return nil }
                    return String(decoding: data.prefix { $0 != 0 }, as: UTF8.self)
                })
            } else if uses.contains(kSecACLAuthorizationPartitionID as String) {
                partitions = HubKeyAccess.partitions(note as String? ?? "") ?? []
            }
        }
        return HubKeyAccess(apps: apps, partitions: partitions, xcodePath: xcodePath)
    }

    /// 再インストールで使う Xcode の場所。
    private static var xcodePath: String {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.dt.Xcode")?.path ?? "/Applications/Xcode.app"
    }

    static func identities() -> [HubIdentity] {
        keychainIdentities().compactMap { certificate, key in
            guard let team = teamID(of: certificate) else { return nil }
            return HubIdentity(certificate: SecCertificateCopyData(certificate) as Data, teamID: team, status: status(of: certificate), key: access(of: key))
        }
    }

    /// そのチームの証明書（増えたかどうかを比べるためのもの。失効は調べない）。
    static func certificates(team: String) -> Set<Data> {
        Set(keychainIdentities().filter { teamID(of: $0.certificate) == team }.map { SecCertificateCopyData($0.certificate) as Data })
    }

    /// Apple の開発用の証明書では、組織の部署（OU）がチーム ID。
    private static func teamID(of certificate: SecCertificate) -> String? {
        let values = SecCertificateCopyValues(certificate, [kSecOIDX509V1SubjectName] as CFArray, nil) as? [CFString: [CFString: Any]]
        let subject = values?[kSecOIDX509V1SubjectName]?[kSecPropertyKeyValue] as? [[CFString: Any]]
        return subject?.first { ($0[kSecPropertyKeyLabel] as? String) == (kSecOIDOrganizationalUnitName as String) }?[kSecPropertyKeyValue] as? String
    }

    /// 期限と失効を調べる。「取り消されていない」という返事を Apple のサーバーから得られたときだけ valid。
    private static func status(of certificate: SecCertificate) -> HubIdentity.Status {
        let flags = kSecRevocationOCSPMethod | kSecRevocationRequirePositiveResponse
        guard let revocation = SecPolicyCreateRevocation(CFOptionFlags(flags)) else { return .unknown }
        var trust: SecTrust?
        guard SecTrustCreateWithCertificates(certificate, [SecPolicyCreateBasicX509(), revocation] as CFArray, &trust) == errSecSuccess,
              let trust else { return .unknown }
        var error: CFError?
        if SecTrustEvaluateWithError(trust, &error) { return .valid }
        switch error.map({ OSStatus(CFErrorGetCode($0)) }) {
        case errSecCertificateRevoked: return .revoked
        case errSecCertificateExpired: return .expired
        default: return .unknown
        }
    }
}

/// Xcode のビルドの中の、署名のコマンド（codesign）。鍵の使用の許可を待って止まることがあり、Xcode を止めても残ることがある。
enum HubSigner {
    struct Process: Equatable {
        let pid: pid_t
        /// 動き始めてからの秒数。
        let age: Int
    }

    /// `ps -axo pid=,etime=,command=` の結果から、そのフォルダのどれかを扱っている codesign を選ぶ。
    static func parse(_ ps: String, directories: [String]) -> [Process] {
        ps.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3, let pid = pid_t(fields[0]), let age = seconds(fields[1]) else { return nil }
            let command = fields[2]
            guard command.hasPrefix("/usr/bin/codesign ") || command.hasPrefix("codesign "),
                  directories.contains(where: { !$0.isEmpty && command.contains($0 + "/") }) else { return nil }
            return Process(pid: pid, age: age)
        }
    }

    /// ps の経過時間（[[日-]時:]分:秒）を秒にする。
    static func seconds(_ text: Substring) -> Int? {
        let days = text.split(separator: "-")
        guard let clock = days.last, days.count <= 2 else { return nil }
        let parts = clock.split(separator: ":").map { Int($0) }
        guard (2...3).contains(parts.count), !parts.contains(nil) else { return nil }
        let time = parts.compactMap { $0 }.reduce(0) { $0 * 60 + $1 }
        guard days.count == 2 else { return time }
        return Int(days[0]).map { $0 * 86400 + time }
    }

    /// そのプロジェクトのために動いている codesign。
    static func running(for project: URL) -> [Process] {
        let directories = DerivedDataIndex.index(forProject: project).directories(forProject: project.resolvingSymlinksInPath().path)
            .flatMap { [$0.path, $0.resolvingSymlinksInPath().path] }   // コマンドの引数は、リンクを解いた形のこともある
        guard !directories.isEmpty else { return [] }
        let output = HubInstall.run("/bin/ps", ["-axwwo", "pid=,etime=,command="], timeout: 10)
        return parse(String(decoding: output.data ?? Data(), as: UTF8.self), directories: directories)
    }

    /// since よりあとに動き始めた、そのプロジェクトの codesign が終わるのを待ち、終わらなければ終了させる。
    static func finishLeftovers(for project: URL, since: Date) {
        func left() -> [Process] { running(for: project).filter { Double($0.age) <= Date().timeIntervalSince(since) + 1 } }
        for (signal, wait) in [(nil, 10), (SIGTERM, 3), (SIGKILL, 1)] as [(Int32?, Int)] {
            for process in left() { if let signal { kill(process.pid, signal) } }
            for _ in 0..<wait {
                if left().isEmpty { return }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }
}
