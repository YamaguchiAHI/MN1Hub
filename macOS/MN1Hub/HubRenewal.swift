import Foundation

// 署名の期限が近いアプリを、自動で再インストールするかどうかの判断（計算だけ。画面も Xcode も使わない）。
//
// 自動の再インストールは、利用者がオンにしたときだけ動く（HubSettings。初期状態はオフ）。
// 再インストールは、Xcode にアプリをビルドさせて一度起動させる。数分かかり、起動したアプリは ELF-MN1 の画面にも出る。
// そこで、次の決まりで、頼まれていない再インストールが続かないようにする。
//   - 登録したアプリのどれかが実行中か、起動・インストールの途中なら、始めない
//   - 1 回に始めるのは 1 つ（期限の近い順）
//   - 同じ署名で試みるのは 1 回だけ。失敗しても、期限が切れても、自動ではくり返さない
//   - Xcode が証明書や署名ファイルを新しく作らずに済むと確かめられたときだけ始める（HubSigning）

enum HubRenewal {
    /// 署名の期限がこれより近くなったら、対象にする。
    static let renewBefore: TimeInterval = 2 * 24 * 3600

    /// いま再インストールの対象になるアプリ（期限の近い順）。どれかを使っている間は空。
    static func due(in rows: [HubRow], now: Date) -> [UUID] {
        guard !rows.contains(where: { $0.running || $0.busy != nil }) else { return [] }
        return rows.filter { isDue($0, now: now) }
            .sorted { ($0.expiry ?? .distantFuture) < ($1.expiry ?? .distantFuture) }.map(\.id)
    }

    static func isDue(_ row: HubRow, now: Date) -> Bool {
        guard isNear(row, now: now) else { return false }
        return row.app.renewTriedExpiry == nil || !sameExpiry(row.app.renewTriedExpiry, row.expiry)
    }

    /// 期限が近いか、切れているか（Xcode から入れ直せるアプリだけ）。
    static func isNear(_ row: HubRow, now: Date) -> Bool {
        guard row.app.kind == .xcodeProject, row.installed, let expiry = row.expiry else { return false }
        return expiry.timeIntervalSince(now) < renewBefore
    }

    /// 同じ署名の期限か（保存と読み直しで、秒より下がずれても同じとみなす）。
    static func sameExpiry(_ a: Date?, _ b: Date?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return abs(a.timeIntervalSince(b)) < 1
    }
}
