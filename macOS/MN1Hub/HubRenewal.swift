import Foundation

// 署名の期限が近いアプリを、自動で入れ直すかどうかの判断（計算だけ。画面も Xcode も使わない）。
//
// 入れ直しは、Xcode にアプリをビルドさせて一度起動させる。数分かかり、起動したアプリは ELF-MN1 の画面にも出る。
// そこで、次の決まりで、頼まれていない入れ直しが続かないようにする。
//   - 登録したアプリのどれかが実行中か、起動・インストールの途中なら、始めない
//   - 1 回に始めるのは 1 つ（期限の近い順）
//   - 同じ署名で試みるのは 1 回。入れ直しても期限が延びなかったら（Xcode は、期限の前の署名を作り直さないことがある）、
//     期限が切れるまで待つ。切れたあとは、うまくいくまで、間を置いて試みる

enum HubRenewal {
    /// 署名の期限がこれより近くなったら、入れ直す。
    static let renewBefore: TimeInterval = 2 * 24 * 3600
    /// 期限が切れたあとの入れ直しがうまくいかなかったとき、次に試みるまでの間隔。
    static let retryInterval: TimeInterval = 6 * 3600

    /// いま自動で入れ直すアプリ。無ければ nil。
    static func next(in rows: [HubRow], now: Date) -> UUID? {
        guard !rows.contains(where: { $0.running || $0.busy != nil }) else { return nil }
        let due = rows.filter { isDue($0, now: now) }
        return due.min { ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture) }?.id
    }

    static func isDue(_ row: HubRow, now: Date) -> Bool {
        guard row.app.kind == .xcodeProject, row.installed, let expiry = row.expiry,
              expiry.timeIntervalSince(now) < renewBefore else { return false }
        // この署名では、まだ試みていない
        guard let tried = row.app.renewTriedExpiry, sameExpiry(tried, expiry) else { return true }
        // もう試みた：期限の前は待つ。切れたあとは、間を置いて試みる
        guard expiry <= now else { return false }
        return now.timeIntervalSince(row.app.renewTriedAt ?? .distantPast) >= retryInterval
    }

    /// 同じ署名の期限か（保存と読み直しで、秒より下がずれても同じとみなす）。
    static func sameExpiry(_ a: Date?, _ b: Date?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return abs(a.timeIntervalSince(b)) < 1
    }
}
