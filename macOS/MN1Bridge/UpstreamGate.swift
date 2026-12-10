// 中継の上り（アプリ→ELF-MN1）：アプリから届いたバイト列を、中身を見ずにそのままコマンド用ポートへ渡す。
// MN1Hub は通信の中身を解釈しない。ELF-MN1 に届くのは、アプリの中の Sony のランタイムが送ったものだけで、
// 中継は MN1Bridge を組み込んだアプリからの接続だけを受け付ける（PeerCheck）。数えるのは、渡した回数とバイト数だけ。

/// コマンド用ポートへ書いてよいバイト列。初期化子はこのファイルの中（UpstreamGate）からしか呼べない。
struct AllowedPacket {
    let bytes: [UInt8]
    fileprivate init(_ bytes: [UInt8]) { self.bytes = bytes }
}

struct FilterCounts: Equatable {
    var passedPackets = 0
    var passedBytes = 0
    var blockedPackets = 0
    var discardedBytes = 0
}

struct UpstreamGate {
    /// 中身を見て止めることがあるか。この版では止めない。
    static let inspects = false

    private(set) var counts = FilterCounts()

    /// 届いたバイト列を、そのまま 1 つの塊として返す。
    mutating func feed<S: Sequence>(_ bytes: S) -> [AllowedPacket] where S.Element == UInt8 {
        let chunk = Array(bytes)
        guard !chunk.isEmpty else { return [] }
        counts.passedPackets += 1
        counts.passedBytes += chunk.count
        return [AllowedPacket(chunk)]
    }

    /// セッションの終わり。持ち越しは無いので、何もしない。
    mutating func finish() {}
}

extension FilterCounts {
    var summary: String { "送った \(passedPackets) 回（\(passedBytes) B）" }
    /// MN1Hub の「中継サーバー」の欄に出す数。
    var hubText: String { "送信 \(passedBytes) バイト" }
}
