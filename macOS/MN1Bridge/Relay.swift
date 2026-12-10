import Foundation

// 中継：127.0.0.1 だけで待ち受け、MN1Bridge を組み込んだアプリからの接続だけを受け付ける（PeerCheck）。
// 最初の 1 行（あいさつ）で WATCH か SESSION かを決める。
// SESSION では、アプリ→本体は上りの関門（UpstreamGate）を通ったものをコマンド用ポートへ、
// 本体→アプリは 2 本のポートから読んだ塊を、中身を見ずに塊ごと 1 本のソケットへまとめる。

// MARK: - ポートの抽象（本番は SerialPort、テストはメモリ上の代役）

protocol ReadablePort: AnyObject {
    /// 0 は「しばらく何も来なかった」。0 が 5 ms 以内に 50 回続いたら、相手が消えたとみなす。
    func read(into buffer: UnsafeMutableRawBufferPointer) -> Int
}

protocol CommandPort: ReadablePort {
    func write(_ packet: AllowedPacket) throws
}

extension SerialPort: CommandPort {}

// MARK: - 数

final class RelayStats {
    struct Snapshot: Equatable {
        var filter = FilterCounts()
        var responseChunks = 0, responseBytes = 0  // コマンド用ポートから来た塊
        var notifyChunks = 0, notifyBytes = 0      // 通知用ポートから来た塊
        var sessions = 0
    }

    private let lock = NSLock()
    private var value = Snapshot()

    var snapshot: Snapshot { lock.withLock { value } }

    func update(_ change: (inout Snapshot) -> Void) { lock.withLock { change(&value) } }

    func add(_ delta: FilterCounts) {
        update {
            $0.filter.passedPackets += delta.passedPackets
            $0.filter.passedBytes += delta.passedBytes
            $0.filter.blockedPackets += delta.blockedPackets
            $0.filter.discardedBytes += delta.discardedBytes
        }
    }
}

extension FilterCounts {
    static func - (a: FilterCounts, b: FilterCounts) -> FilterCounts {
        FilterCounts(passedPackets: a.passedPackets - b.passedPackets, passedBytes: a.passedBytes - b.passedBytes,
                     blockedPackets: a.blockedPackets - b.blockedPackets, discardedBytes: a.discardedBytes - b.discardedBytes)
    }
}

extension RelayStats.Snapshot {
    var summary: String {
        "\(filter.summary)、返答 \(responseChunks) 塊、通知 \(notifyChunks) 塊"
    }

    static func - (a: Self, b: Self) -> Self {
        Self(filter: a.filter - b.filter, responseChunks: a.responseChunks - b.responseChunks,
             responseBytes: a.responseBytes - b.responseBytes, notifyChunks: a.notifyChunks - b.notifyChunks,
             notifyBytes: a.notifyBytes - b.notifyBytes, sessions: a.sessions - b.sessions)
    }
}

// MARK: - 1 本の中継

final class SessionRelay {
    enum EndReason: String {
        case appClosed = "アプリが切断"
        case commandPortGone = "コマンド用ポートの相手が消えた"
        case notifyPortGone = "通知用ポートの相手が消えた"
        case writeFailed = "本体へ書けなかった"
        case sendFailed = "アプリへ送れなかった"
        case stopped = "中継アプリを止めた"
    }

    static let chunkSize = 64 * 1024
    static let zeroReadsForGone = 50
    static let zeroReadWindow: TimeInterval = 0.005

    private let socket: Int32
    private let command: CommandPort
    private let notify: ReadablePort
    private let stats: RelayStats
    private let lock = NSLock()
    private let sendLock = NSLock()
    private var stopping = false
    private var reason: EndReason?

    init(socket: Int32, command: CommandPort, notify: ReadablePort, stats: RelayStats) {
        self.socket = socket
        self.command = command
        self.notify = notify
        self.stats = stats
    }

    private var isStopping: Bool { lock.withLock { stopping } }

    /// 止める（最初の理由だけを残す）。ソケットを shutdown して、上りの読み取りを起こす。
    func end(_ why: EndReason) {
        lock.withLock {
            if reason == nil { reason = why }
            stopping = true
        }
        shutdown(socket, SHUT_RDWR)
    }

    /// 3 本のスレッドが全部終わるまで待つ。ポートとソケットは呼んだ側が、このあとで閉じる。
    func run() -> EndReason {
        let group = DispatchGroup()
        func spawn(_ name: String, _ body: @escaping () -> Void) {
            group.enter()
            let thread = Thread { body(); group.leave() }
            thread.name = name
            thread.qualityOfService = .userInteractive
            thread.start()
        }
        spawn("mn1bridge.up") { self.upstream() }
        spawn("mn1bridge.down.command") { self.downstream(self.command, gone: .commandPortGone, isNotify: false) }
        spawn("mn1bridge.down.notify") { self.downstream(self.notify, gone: .notifyPortGone, isNotify: true) }
        group.wait()
        return lock.withLock { reason ?? .stopped }
    }

    /// アプリ→上りの関門→コマンド用ポート。
    private func upstream() {
        var filter = UpstreamGate()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while !isStopping {
            let n = buffer.withUnsafeMutableBytes { recv(socket, $0.baseAddress, $0.count, 0) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { end(.appClosed); break }
            let before = filter.counts
            let packets = filter.feed(buffer[0..<n])
            stats.add(filter.counts - before)
            do {
                for packet in packets { try command.write(packet) }
            } catch {
                end(.writeFailed)
                break
            }
        }
        let before = filter.counts
        filter.finish()
        stats.add(filter.counts - before)
    }

    /// ポート→アプリ。読んだ塊を丸ごと、ロックを取って送る（もう一方のポートの塊が途中に入らない）。
    private func downstream(_ port: ReadablePort, gone: EndReason, isNotify: Bool) {
        let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: Self.chunkSize, alignment: 16)
        defer { buffer.deallocate() }
        var zeroReads = 0
        var zeroStart = Date()
        while !isStopping {
            let n = port.read(into: buffer)
            if n > 0 {
                zeroReads = 0
                let sent = sendLock.withLock { Self.sendAll(socket, UnsafeRawBufferPointer(rebasing: buffer[0..<n])) }
                guard sent else { end(.sendFailed); break }
                stats.update {
                    if isNotify { $0.notifyChunks += 1; $0.notifyBytes += n } else { $0.responseChunks += 1; $0.responseBytes += n }
                }
            } else if n == 0 {
                // ふだんは 100 ms 待ってから 0 が返る。すぐに 0 が続くのは、相手が消えたとき。
                let now = Date()
                if zeroReads == 0 || now.timeIntervalSince(zeroStart) > Self.zeroReadWindow {
                    zeroReads = 0
                    zeroStart = now
                }
                zeroReads += 1
                if zeroReads >= Self.zeroReadsForGone { end(gone); break }
            } else if errno != EINTR && errno != EAGAIN {
                end(gone)
                break
            }
        }
    }

    static func sendAll(_ socket: Int32, _ bytes: UnsafeRawBufferPointer) -> Bool {
        var offset = 0
        while offset < bytes.count {
            let n = send(socket, bytes.baseAddress! + offset, bytes.count - offset, 0)
            if n > 0 { offset += n; continue }
            if n < 0 && errno == EINTR { continue }
            return false
        }
        return true
    }
}

// MARK: - 待ち受け

final class RelayServer {
    static let protocolString = "jp.co.sony.srd"
    static let helloPrefix = "MN1BRIDGE/1"
    /// 同時に受け付ける接続の数。ふつうは見張り 1 本と中継 1 本。
    /// 上限が無いと、同じ Mac の別のプロセスが接続を開き続けるだけで、スレッドを際限なく増やせる。
    static let maxClients = 16

    let stats = RelayStats()
    private let requestedPort: UInt16
    private let source: PortSource
    private let log: (String) -> Void
    private let openPort: (String) throws -> SerialPort
    private let admit: (pid_t?) -> Bool
    private let lock = NSLock()
    private var refusedPIDs: Set<pid_t> = []
    private var listener: Int32 = -1
    private var watchers: [Int32] = []
    private var clients = 0
    private var device: DevicePorts?
    private var sessionActive = false
    private var sessionsAllowed = true
    private var accepting = false
    private var currentRelay: SessionRelay?
    private var running = false

    /// `admit` は、つないできた相手のプロセス番号（分からなければ nil）を受け付けるかを決める。
    /// 既定では、MN1Bridge を組み込んだアプリだけを受け付ける。
    init(port: UInt16, source: PortSource, log: @escaping (String) -> Void,
         openPort: @escaping (String) throws -> SerialPort = { try SerialPort(path: $0) },
         admit: @escaping (pid_t?) -> Bool = PeerCheck.admitsBridgeApps) {
        requestedPort = port
        self.source = source
        self.log = log
        self.openPort = openPort
        self.admit = admit
    }

    /// 待ち受けを始め、実際の番号を返す（0 を渡すと空いている番号）。
    func start() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_port = requestedPort.bigEndian
        address.sin_addr.s_addr = inet_addr("127.0.0.1")  // ほかの機械からはつながらない
        let bound = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0, listen(fd, 8) == 0 else {
            let code = errno
            close(fd)
            throw POSIXError(.init(rawValue: code) ?? .EIO)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
        }
        lock.withLock {
            listener = fd
            running = true
            accepting = true
            device = source.currentDevice()
        }
        logDevice(device)
        Thread { self.acceptLoop() }.start()
        Thread { self.pollDevice() }.start()
        return UInt16(bigEndian: actual.sin_port)
    }

    /// 中継中なら止め、待ち受けを閉じる。
    func stop() {
        let relay = lock.withLock { () -> SessionRelay? in
            running = false
            if listener >= 0 { shutdown(listener, SHUT_RDWR); close(listener); listener = -1 }
            for watcher in watchers { shutdown(watcher, SHUT_RDWR) }
            return currentRelay
        }
        relay?.end(.stopped)
        // 中継のスレッドが閉じ終わるのを少し待つ
        for _ in 0..<40 where lock.withLock({ sessionActive }) { usleep(25_000) }
    }

    private var isRunning: Bool { lock.withLock { running } }

    /// 接続を受け付けているか（受け付けを続けられなくなったら false。待ち受けは開いたままでも、返事ができない）。
    var isAccepting: Bool { lock.withLock { accepting } }

    /// 新しい中継（SESSION）を受け付けるか。false の間は「ERR busy」を返す（進行中の中継は続ける）。
    /// ハブがアプリをインストールしている間、確かめのために起動したアプリに本体を使わせないためのもの。
    func setSessionsAllowed(_ allowed: Bool) { lock.withLock { sessionsAllowed = allowed } }

    private func logDevice(_ device: DevicePorts?) {
        if let device {
            log("本体：あり（\(device.id)、コマンド用 \(device.command)、通知用 \(device.notify)）")
        } else {
            log("本体：なし")
        }
    }

    // 250 ms ごとにポートを探し、変わったら見張りに知らせる。
    private func pollDevice() {
        while isRunning {
            usleep(250_000)
            let now = source.currentDevice()
            let changed = lock.withLock { () -> Bool in
                guard now != device else { return false }
                device = now
                for watcher in watchers where !Self.sendLine(watcher, Self.presenceLine(now)) { shutdown(watcher, SHUT_RDWR) }
                return true
            }
            if changed { logDevice(now) }
        }
    }

    private static func presenceLine(_ device: DevicePorts?) -> String {
        device.map { "PRESENT \($0.id)" } ?? "ABSENT"
    }

    private func acceptLoop() {
        var warned = false
        defer { lock.withLock { accepting = false } }
        while isRunning {
            let fd = lock.withLock { listener }
            guard fd >= 0 else { break }
            let client = accept(fd, nil, nil)
            if client < 0 {
                let code = errno
                if code == EINTR || code == ECONNABORTED { continue }
                guard isRunning else { break }   // stop() が待ち受けを閉じた
                if [EMFILE, ENFILE, ENOBUFS, ENOMEM].contains(code) {
                    // 一時的に受け付けられない（開いているファイルが多すぎる、など）。黙って終わらず、少し待って続ける
                    if !warned { log("注意：接続を受け付けられません（\(String(cString: strerror(code)))）。少し待って続けます") }
                    warned = true
                    usleep(200_000)
                    continue
                }
                log("接続の受け付けを続けられません（\(String(cString: strerror(code)))）。中継を止めます")
                break
            }
            warned = false
            var yes: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
            // 小さい塊（頭の位置の通知は 1 秒に約 180 個）を、ためずにすぐ送る。
            // これが無いと、TCP が小さい送信をまとめようとして（Nagle）、通知が数十ミリ秒おきの束になって届く
            setsockopt(client, IPPROTO_TCP, TCP_NODELAY, &yes, socklen_t(MemoryLayout<Int32>.size))
            let admitted = lock.withLock { () -> Bool in
                guard clients < Self.maxClients else { return false }
                clients += 1
                return true
            }
            guard admitted else { reject(client, "full"); continue }
            Thread {
                self.handle(client)
                self.lock.withLock { self.clients -= 1 }
            }.start()
        }
    }

    private func handle(_ client: Int32) {
        let peer = PeerCheck.peerPID(of: client)
        guard admit(peer) else {
            // 同じ相手について何度も書かない
            let first = lock.withLock { peer.map { refusedPIDs.count < 256 && refusedPIDs.insert($0).inserted } ?? true }
            if first {
                let who = peer.map { "pid \($0)、\(PeerCheck.executablePath($0) ?? "場所不明")" } ?? "相手のプロセス不明"
                log("MN1Bridge を組み込んだアプリ以外からの接続を断りました（\(who)）")
            }
            reject(client, "peer")
            return
        }
        Self.setReceiveTimeout(client, seconds: 5)
        guard let hello = Self.readLine(client) else { close(client); return }
        let words = hello.split(separator: " ").map(String.init)
        guard words.first == Self.helloPrefix, words.count >= 2 else { reject(client, "hello"); return }
        switch (words[1], words.count) {
        case ("WATCH", 2): watch(client)
        case ("SESSION", 3): session(client, protocolString: words[2])
        default: reject(client, "hello")
        }
    }

    private func reject(_ client: Int32, _ code: String) {
        _ = Self.sendLine(client, "ERR \(code)")
        close(client)
    }

    private func watch(_ client: Int32) {
        Self.setReceiveTimeout(client, seconds: 0)
        // 本体の有無を知らせる 1 行は、ロックを持ったまま送る。相手が読まないまま詰まっても、ここで止まり続けないようにする
        var limit = timeval(tv_sec: 2, tv_usec: 0)
        setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        lock.withLock {
            watchers.append(client)
            _ = Self.sendLine(client, Self.presenceLine(device))
        }
        // 相手が閉じるまで待つ（送ってきたものは読み捨てる）
        var scratch = [UInt8](repeating: 0, count: 256)
        while true {
            let n = scratch.withUnsafeMutableBytes { recv(client, $0.baseAddress, $0.count, 0) }
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
        }
        lock.withLock { watchers.removeAll { $0 == client } }
        close(client)
    }

    private func session(_ client: Int32, protocolString: String) {
        guard protocolString == Self.protocolString else { reject(client, "protocol"); return }
        guard let ports = source.currentDevice() else { reject(client, "nodevice"); return }
        let claimed = lock.withLock { () -> Bool in
            guard sessionsAllowed, !sessionActive else { return false }
            sessionActive = true
            return true
        }
        guard claimed else { reject(client, "busy"); return }
        defer { lock.withLock { sessionActive = false } }

        let command: SerialPort, notify: SerialPort
        do {
            command = try openPort(ports.command)
            do { notify = try openPort(ports.notify) } catch { command.close(); throw error }
        } catch {
            log("ポートを開けませんでした：\(error)")
            reject(client, "open")
            return
        }
        Self.setReceiveTimeout(client, seconds: 0)
        guard Self.sendLine(client, "OK") else {
            command.close(); notify.close(); close(client)
            return
        }
        if !command.modemLinesSet || !notify.modemLinesSet { log("注意：DTR / RTS を立てられませんでした（仮想のポートなら問題なし）") }

        let relay = SessionRelay(socket: client, command: command, notify: notify, stats: stats)
        stats.update { $0.sessions += 1 }
        let before = stats.snapshot
        lock.withLock { currentRelay = relay }
        log("中継を始めました（\(ports.id)）")
        // 中継の間は、このプロセスを省電力の対象（App Nap）にしない。ハブのウィンドウがアプリの陰に隠れると macOS は
        // プロセスの優先度とタイマーの細かさを落とすので、頭の位置の通知（1 秒に約 180 個）の届き方が揺れる
        let activity = ProcessInfo.processInfo.beginActivity(options: [.userInitiatedAllowingIdleSystemSleep, .latencyCritical],
                                                             reason: "ELF-MN1 との通信を中継しています")
        let reason = relay.run()
        ProcessInfo.processInfo.endActivity(activity)
        lock.withLock { currentRelay = nil }
        // 3 本のスレッドが全部終わってから閉じる
        command.close()
        notify.close()
        close(client)
        log("中継を終えました：\(reason.rawValue)（\((stats.snapshot - before).summary)）")
    }

    // MARK: 行の読み書き

    /// あいさつの 1 行。1 バイトずつ読み、後ろのバイトを先に読みすぎない。
    static func readLine(_ fd: Int32, limit: Int = 200) -> String? {
        var bytes: [UInt8] = []
        var byte: UInt8 = 0
        while bytes.count < limit {
            let n = recv(fd, &byte, 1, 0)
            if n < 0 && errno == EINTR { continue }
            guard n == 1 else { return nil }
            if byte == 0x0A {
                if bytes.last == 0x0D { bytes.removeLast() }
                return String(decoding: bytes, as: UTF8.self)
            }
            bytes.append(byte)
        }
        return nil
    }

    @discardableResult
    static func sendLine(_ fd: Int32, _ line: String) -> Bool {
        let data = Array((line + "\n").utf8)
        return data.withUnsafeBytes { SessionRelay.sendAll(fd, $0) }
    }

    static func setReceiveTimeout(_ fd: Int32, seconds: Int) {
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    }
}
