import Foundation

// 中継のテスト：塊のまとめ方、ポートが壊れたときの終わり方、pty の仮想ポートでの全体。

/// メモリ上の仮想のポート。決めた塊を 1 回の読み取りで 1 塊ずつ返す。
final class MemoryPort: CommandPort {
    enum Mode { case normal, readError, gone }
    private let lock = NSLock()
    private var chunks: [[UInt8]]
    private(set) var writes: [[UInt8]] = []
    var mode = Mode.normal
    var failWrites = false
    var jitter = true

    init(chunks: [[UInt8]] = []) { self.chunks = chunks }

    var written: [[UInt8]] { lock.withLock { writes } }

    func read(into buffer: UnsafeMutableRawBufferPointer) -> Int {
        let next: [UInt8]? = lock.withLock {
            switch mode {
            case .readError: return nil
            case .gone: return []
            case .normal: return chunks.isEmpty ? nil : chunks.removeFirst()
            }
        }
        switch (mode, next) {
        case (.readError, _): errno = EIO; return -1
        case (.gone, _): return 0
        case (_, let chunk?):
            if jitter && Bool.random() { usleep(UInt32.random(in: 0...300)) }
            chunk.withUnsafeBytes { buffer.copyMemory(from: $0) }
            return chunk.count
        default:
            usleep(20_000)  // 何も来ない（本物は 100 ms 待って 0 を返す）
            return 0
        }
    }

    func write(_ packet: AllowedPacket) throws {
        if failWrites { throw SerialPortError(path: "memory", step: "write", code: EIO) }
        lock.withLock { writes.append(packet.bytes) }
    }
}

/// 中継を別スレッドで走らせ、終わった理由を待てるようにする。
final class RelayRun {
    let relay: SessionRelay
    private let done = DispatchSemaphore(value: 0)
    private var reason: SessionRelay.EndReason?

    init(socket: Int32, command: CommandPort, notify: ReadablePort, stats: RelayStats = RelayStats()) {
        relay = SessionRelay(socket: socket, command: command, notify: notify, stats: stats)
        Thread { self.reason = self.relay.run(); self.done.signal() }.start()
    }

    func wait(_ timeout: TimeInterval) -> SessionRelay.EndReason? {
        done.wait(timeout: .now() + timeout) == .success ? reason : nil
    }
}

func socketPair() -> (relay: Int32, app: Int32) {
    var fds: [Int32] = [0, 0]
    precondition(socketpair(AF_UNIX, SOCK_STREAM, 0, &fds) == 0)
    var yes: Int32 = 1
    for fd in fds { setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size)) }
    return (fds[0], fds[1])
}

func runRelayTests() {
    test("2 本のポートの塊は途中で混ざらず、ポートごとの順も保たれる（各 400 塊、小さなバッファ）") {
        func chunks(port: UInt8) -> [[UInt8]] {
            (0..<400).map { seq in
                let tag = 0xA0 | port
                let length = Int.random(in: 1...200)
                return [tag, UInt8(seq >> 8), UInt8(seq & 0xFF), UInt8(length)] + [UInt8](repeating: tag, count: length)
            }
        }
        let command = MemoryPort(chunks: chunks(port: 1))
        let notify = MemoryPort(chunks: chunks(port: 2))
        let (relaySide, appSide) = socketPair()
        var small: Int32 = 2048
        setsockopt(relaySide, SOL_SOCKET, SO_SNDBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(appSide, SOL_SOCKET, SO_RCVBUF, &small, socklen_t(MemoryLayout<Int32>.size))
        let stats = RelayStats()
        let run = RelayRun(socket: relaySide, command: command, notify: notify, stats: stats)

        var buffer: [UInt8] = []
        var expected: [UInt8: Int] = [1: 0, 2: 0]
        var broken = false
        let deadline = Date().addingTimeInterval(20)
        while expected[1]! + expected[2]! < 800 && !broken && Date() < deadline {
            buffer += readBytes(appSide, timeout: 0.05, count: 97)  // 少しずつ読む
            while buffer.count >= 4 {
                let tag = buffer[0], length = Int(buffer[3])
                guard tag == 0xA1 || tag == 0xA2 else { broken = true; break }
                guard buffer.count >= 4 + length else { break }
                let port = tag & 0x0F
                let seq = Int(buffer[1]) << 8 | Int(buffer[2])
                if seq != expected[port]! || buffer[4..<(4 + length)].contains(where: { $0 != tag }) { broken = true; break }
                expected[port]! += 1
                buffer.removeFirst(4 + length)
            }
        }
        check(!broken, "塊が混ざっていない")
        check(expected[1] == 400 && expected[2] == 400, "全部届いた（コマンド用 \(expected[1]!)、通知用 \(expected[2]!)）")
        let s = stats.snapshot
        check(s.responseChunks == 400 && s.notifyChunks == 400, "塊の数（\(s.responseChunks)、\(s.notifyChunks)）")
        close(appSide)
        check(run.wait(3) == .appClosed, "アプリが閉じると終わる")
        close(relaySide)
    }

    test(UpstreamGate.inspects ? "アプリからのバイト列は、上りの関門を通ったものだけがコマンド用ポートへ届く"
                               : "アプリからのバイト列は、中身を変えずにそのままコマンド用ポートへ届く") {
        let command = MemoryPort(), notify = MemoryPort()
        let (relaySide, appSide) = socketPair()
        let stats = RelayStats()
        let run = RelayRun(socket: relaySide, command: command, notify: notify, stats: stats)
        let a = Samples.allowed[0], b = Samples.blocked, c = Samples.allowed[1]
        let sent = a + b + Samples.junk + c
        sendBytes(appSide, sent)
        if UpstreamGate.inspects {
            check(waitUntil(2) { command.written.count == 2 }, "2 個届く")
            check(command.written == [a, c], "a と c だけ")
            usleep(100_000)
            let s = stats.snapshot.filter
            check(s.passedPackets == 2 && s.blockedPackets == 1 && s.discardedBytes == 2, "数 \(s)")
            sendBytes(appSide, Array(a[0..<4]))  // 途中で終わる要求
            usleep(50_000)
            close(appSide)
            check(run.wait(3) == .appClosed, "アプリが切断")
            check(stats.snapshot.filter.discardedBytes == 6, "途中の 4 バイトを終わりに捨てた（\(stats.snapshot.filter.discardedBytes)）")
            check(command.written.count == 2, "中継アプリは自分からは何も書かない")
        } else {
            check(waitUntil(2) { command.written.joined().count == sent.count }, "全部届く")
            check(Array(command.written.joined()) == sent, "送ったバイト列のまま")
            close(appSide)
            check(run.wait(3) == .appClosed, "アプリが切断")
            check(Array(command.written.joined()) == sent, "中継アプリは自分からは何も書かない")
        }
        close(relaySide)
    }

    test("ポートが壊れたら、理由を残して終わり、アプリには終わりが届く") {
        let cases: [(String, (MemoryPort, MemoryPort) -> Void, SessionRelay.EndReason)] = [
            ("通知用ポートの読み取りエラー", { _, n in n.mode = .readError }, .notifyPortGone),
            ("通知用ポートが 0 バイトを返し続ける", { _, n in n.mode = .gone }, .notifyPortGone),
            ("コマンド用ポートが 0 バイトを返し続ける", { c, _ in c.mode = .gone }, .commandPortGone),
            ("コマンド用ポートの読み取りエラー", { c, _ in c.mode = .readError }, .commandPortGone),
        ]
        for (name, breakPort, want) in cases {
            let command = MemoryPort(), notify = MemoryPort()
            let (relaySide, appSide) = socketPair()
            let run = RelayRun(socket: relaySide, command: command, notify: notify)
            usleep(50_000)
            breakPort(command, notify)
            let got = run.wait(3)
            check(got == want, "\(name)：\(got?.rawValue ?? "終わらない")")
            check(waitForEOF(appSide, timeout: 1), "\(name)：アプリ側に終わりが届く")
            close(appSide)
            close(relaySide)
        }
        let command = MemoryPort(), notify = MemoryPort()
        command.failWrites = true
        let (relaySide, appSide) = socketPair()
        let run = RelayRun(socket: relaySide, command: command, notify: notify)
        sendBytes(appSide, Samples.allowed[0])
        check(run.wait(3) == .writeFailed, "本体へ書けなかった")
        close(appSide)
        close(relaySide)
    }

    test("ふだんの 0 バイト（100 ms 待ち）では外れたことにならない") {
        let command = MemoryPort(), notify = MemoryPort()
        let (relaySide, appSide) = socketPair()
        let run = RelayRun(socket: relaySide, command: command, notify: notify)
        check(run.wait(0.6) == nil, "0.6 秒たっても続いている")
        close(appSide)
        check(run.wait(3) == .appClosed, "アプリが切断で終わる")
        close(relaySide)
    }

    runEndToEndTest()
    runPeerTest()
    runClientLimitTest()
    runSessionsAllowedTest()
}

// MARK: - 全体（pty の仮想ポート 2 つ＋ports-file、本物の待ち受け）

final class LogRecorder {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) { lock.withLock { lines.append(line) } }
    func contains(_ text: String) -> Bool { lock.withLock { lines.contains { $0.contains(text) } } }
    var all: [String] { lock.withLock { lines } }
}

func runClientLimitTest() {
    test("接続の数の上限：上限を超えた接続は ERR full、空けばまた受け付ける") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mn1bridge-limit-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let portsFile = dir.appendingPathComponent("ports")
        try "".write(to: portsFile, atomically: true, encoding: .utf8)
        let server = RelayServer(port: 0, source: PortsFilePortSource(path: portsFile.path), log: { _ in }, admit: { _ in true })
        let port = try server.start()
        defer { server.stop() }

        var watchers: [Int32] = []
        for _ in 0..<RelayServer.maxClients {
            let fd = connectLocal(port)
            sendText(fd, "MN1BRIDGE/1 WATCH\n")
            watchers.append(fd)
        }
        check(watchers.allSatisfy { readLineText($0) == "ABSENT" }, "上限までの \(RelayServer.maxClients) 本は受け付ける")

        let extra = connectLocal(port)
        check(readLineText(extra) == "ERR full", "上限を超えた 1 本は、あいさつの前に ERR full")
        check(waitForEOF(extra, timeout: 2), "そのまま閉じられる")
        close(extra)

        close(watchers.removeLast())
        var again: String?
        _ = waitUntil(2) {
            let fd = connectLocal(port)
            defer { close(fd) }
            sendText(fd, "MN1BRIDGE/1 WATCH\n")
            again = readLineText(fd)
            return again == "ABSENT"
        }
        check(again == "ABSENT", "1 本閉じると、また受け付ける")
        watchers.forEach { close($0) }
    }
}

func runSessionsAllowedTest() {
    test("新しい中継を止めている間は ERR busy、戻すと受け付ける。受け付けの状態が分かる") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mn1bridge-allowed-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let portsFile = dir.appendingPathComponent("ports")
        let commandPort = FakePort(), notifyPort = FakePort()
        defer { commandPort.closeAll(); notifyPort.closeAll() }
        try "id=pty-test\ncommand=\(commandPort.path)\nnotify=\(notifyPort.path)\n".write(to: portsFile, atomically: true, encoding: .utf8)
        let server = RelayServer(port: 0, source: PortsFilePortSource(path: portsFile.path), log: { _ in }, admit: { _ in true })
        check(!server.isAccepting, "始める前は、受け付けていない")
        let port = try server.start()
        check(server.isAccepting, "始めたら、受け付けている")

        func session() -> (fd: Int32, reply: String?) {
            let fd = connectLocal(port)
            sendText(fd, "MN1BRIDGE/1 SESSION jp.co.sony.srd\n")
            return (fd, readLineText(fd))
        }
        server.setSessionsAllowed(false)
        let refused = session()
        check(refused.reply == "ERR busy", "止めている間の SESSION → ERR busy（\(refused.reply ?? "返事なし")）")
        close(refused.fd)
        check(readBytes(commandPort.master, timeout: 0.2).isEmpty, "止めている間は、ポートを開かず、本体へ何も届かない")
        let watch = connectLocal(port)
        sendText(watch, "MN1BRIDGE/1 WATCH\n")
        check(readLineText(watch) == "PRESENT pty-test", "止めている間も、本体の有無は知らせる")
        close(watch)

        server.setSessionsAllowed(true)
        let accepted = session()
        check(accepted.reply == "OK", "戻したあとの SESSION → OK（\(accepted.reply ?? "返事なし")）")
        close(accepted.fd)

        server.stop()
        check(waitUntil(2) { !server.isAccepting }, "止めたら、受け付けていない")
    }
}

func runEndToEndTest() {
    test("全体：あいさつ、本体の有無、中継、busy、つなぎ直し、抜き差し、ERR open") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mn1bridge-test-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let portsFile = dir.appendingPathComponent("ports")
        try "".write(to: portsFile, atomically: true, encoding: .utf8)

        let logs = LogRecorder()
        let server = RelayServer(port: 0, source: PortsFilePortSource(path: portsFile.path), log: logs.append, admit: { _ in true })
        let port = try server.start()
        defer { server.stop() }
        let hello = "MN1BRIDGE/1"

        func ask(_ line: String) -> String? {
            let fd = connectLocal(port)
            defer { close(fd) }
            sendText(fd, line + "\n")
            return readLineText(fd)
        }

        let watch = connectLocal(port)
        defer { close(watch) }
        sendText(watch, "\(hello) WATCH\n")
        check(readLineText(watch) == "ABSENT", "見張り：最初は ABSENT")
        check(ask("\(hello) SESSION jp.co.sony.srd") == "ERR nodevice", "本体が無いと ERR nodevice")

        var commandPort = FakePort(), notifyPort = FakePort()
        func plugIn() throws {
            try "id=pty-test\ncommand=\(commandPort.path)\nnotify=\(notifyPort.path)\n".write(to: portsFile, atomically: true, encoding: .utf8)
        }
        try plugIn()
        check(readLineText(watch, timeout: 2) == "PRESENT pty-test", "見張り：差すと PRESENT")

        check(ask("HELLO") == "ERR hello", "あいさつが変 → ERR hello")
        check(ask("\(hello) SESSION") == "ERR hello", "プロトコルが無い → ERR hello")
        check(ask("MN1BRIDGE/2 WATCH") == "ERR hello", "版が違う → ERR hello")
        check(ask("\(hello) SESSION com.example.other") == "ERR protocol", "知らないプロトコル → ERR protocol")

        // 中継 1 回目
        let app = connectLocal(port)
        sendText(app, "\(hello) SESSION jp.co.sony.srd\n")
        check(readLineText(app) == "OK", "SESSION → OK")
        check(readBytes(commandPort.master, timeout: 0.3).isEmpty, "中継アプリは自分からは何も送らない")

        let a = Samples.allowed[0], b = Samples.blocked, c = Samples.allowed[2], d = Samples.allowed[3]
        sendBytes(app, a + b + Samples.junk + c)
        for byte in d { sendBytes(app, [byte]); usleep(2_000) }  // 1 バイトずつ
        let expected = UpstreamGate.inspects ? a + c + d : a + b + Samples.junk + c + d
        let toDevice = readBytes(commandPort.master, timeout: 2, count: expected.count)
        check(toDevice == expected, UpstreamGate.inspects ? "本体側に届いたのは a・c・d だけ（\(toDevice.count) B）"
                                                          : "本体側に、送ったバイト列のまま届く（\(toDevice.count) B）")
        check(readBytes(commandPort.master, timeout: 0.2).isEmpty, "ほかには何も届かない")

        let response: [UInt8] = (0..<12).map { UInt8($0 * 7) }
        _ = response.withUnsafeBytes { write(commandPort.master, $0.baseAddress, $0.count) }
        check(readBytes(app, timeout: 2, count: response.count) == response, "コマンド用ポートの返答がそのまま届く")

        var notifications: [UInt8] = []
        for i in 0..<50 {
            let chunk = [UInt8](repeating: UInt8(i), count: 40)
            notifications += chunk
            _ = chunk.withUnsafeBytes { write(notifyPort.master, $0.baseAddress, $0.count) }
            usleep(2_000)
        }
        check(readBytes(app, timeout: 3, count: notifications.count) == notifications, "通知 50 個（2000 B）がそのまま順に届く")

        check(ask("\(hello) SESSION jp.co.sony.srd") == "ERR busy", "中継中の 2 つ目 → ERR busy")

        close(app)
        check(waitUntil(2) { logs.contains("中継を終えました：アプリが切断") }, "アプリが閉じると中継が終わる")
        let s = server.stats.snapshot.filter
        if UpstreamGate.inspects {
            check(s.passedPackets == 3 && s.blockedPackets == 1 && s.discardedBytes == 2, "数 \(s)")
        } else {
            check(s.passedBytes == expected.count && s.blockedPackets == 0 && s.discardedBytes == 0, "数 \(s)")
        }
        check(logs.contains(s.summary), "ログには数だけ出る")

        // つなぎ直し（前の後片付けが終わるまで busy のことがあるので、差し替え部品と同じく少し待ってやり直す）
        var app2: Int32 = -1
        for _ in 0..<20 {
            let fd = connectLocal(port)
            sendText(fd, "\(hello) SESSION jp.co.sony.srd\n")
            if readLineText(fd) == "OK" { app2 = fd; break }
            close(fd)
            usleep(50_000)
        }
        check(app2 >= 0, "つなぎ直せる")
        let e = Samples.allowed[4]
        sendBytes(app2, e)
        check(readBytes(commandPort.master, timeout: 2, count: e.count) == e, "つなぎ直したあとも届く")

        // 抜く：通知用ポートの相手を消し、ports-file も空にする
        notifyPort.closeAll()
        try "".write(to: portsFile, atomically: true, encoding: .utf8)
        check(waitForEOF(app2, timeout: 2), "本体が外れるとアプリ側の接続が終わる")
        check(waitUntil(2) { logs.contains("通知用ポートの相手が消えた") }, "理由が残る")
        check(readLineText(watch, timeout: 2) == "ABSENT", "見張り：抜くと ABSENT")
        close(app2)
        check(ask("\(hello) SESSION jp.co.sony.srd") == "ERR nodevice", "抜いたあとは ERR nodevice")

        // 差し直す
        commandPort.closeAll()
        commandPort = FakePort()
        notifyPort = FakePort()
        try plugIn()
        check(readLineText(watch, timeout: 2) == "PRESENT pty-test", "見張り：差し直すと PRESENT")
        let app3 = connectLocal(port)
        sendText(app3, "\(hello) SESSION jp.co.sony.srd\n")
        check(readLineText(app3) == "OK", "差し直したあと SESSION → OK")
        close(app3)
        _ = waitUntil(2) { logs.all.filter { $0.contains("中継を終えました") }.count >= 3 }

        // ポートを開けない
        try "id=broken\ncommand=/dev/mn1bridge-no-such-port\nnotify=/dev/mn1bridge-no-such-port2\n"
            .write(to: portsFile, atomically: true, encoding: .utf8)
        _ = readLineText(watch, timeout: 2)  // PRESENT broken
        check(ask("\(hello) SESSION jp.co.sony.srd") == "ERR open", "ポートを開けない → ERR open")

        commandPort.closeAll()
        notifyPort.closeAll()
    }
}

func runPeerTest() {
    test("つないできた相手：MN1Bridge を組み込んだアプリでなければ ERR peer。相手のプロセスが分かる") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("mn1bridge-peer-\(getpid())")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let portsFile = dir.appendingPathComponent("ports")
        try "".write(to: portsFile, atomically: true, encoding: .utf8)

        // 既定の決め方では、このテストのプロセス（アプリではない）は断られる
        let logs = LogRecorder()
        let strict = RelayServer(port: 0, source: PortsFilePortSource(path: portsFile.path), log: logs.append)
        let strictPort = try strict.start()
        let fd = connectLocal(strictPort)
        sendText(fd, "MN1BRIDGE/1 WATCH\n")
        check(readLineText(fd) == "ERR peer", "アプリ以外 → ERR peer")
        check(waitForEOF(fd, timeout: 2), "そのまま閉じられる")
        close(fd)
        check(waitUntil(2) { logs.contains("MN1Bridge を組み込んだアプリ以外からの接続を断りました（pid \(getpid())") }, "断ったことと相手がログに残る")
        let fd2 = connectLocal(strictPort)
        check(readLineText(fd2) == "ERR peer", "2 回目も断る")
        close(fd2)
        usleep(100_000)
        check(logs.all.filter { $0.contains("接続を断りました") }.count == 1, "同じ相手のことは 1 回だけ書く")
        strict.stop()

        // 相手のプロセス番号が正しく分かる
        let seen = LogRecorder()
        let open = RelayServer(port: 0, source: PortsFilePortSource(path: portsFile.path), log: { _ in },
                               admit: { pid in seen.append("\(pid.map(String.init) ?? "nil")"); return true })
        let openPort = try open.start()
        let fd3 = connectLocal(openPort)
        sendText(fd3, "MN1BRIDGE/1 WATCH\n")
        check(readLineText(fd3) == "ABSENT", "受け付ける決め方なら、ふつうに返事がある")
        check(seen.all == ["\(getpid())"], "相手のプロセス番号（\(seen.all)）")
        close(fd3)
        open.stop()

        // アプリの見分け方
        let app = dir.appendingPathComponent("Sample.app")
        try FileManager.default.createDirectory(at: app.appendingPathComponent("Data/Raw"), withIntermediateDirectories: true)
        let executable = app.appendingPathComponent("Sample").path
        check(!PeerCheck.isBridgeApp(executable: executable), "設定ファイルの無いアプリは違う")
        try "{}".write(to: app.appendingPathComponent("Data/Raw/MN1Accessory.json"), atomically: true, encoding: .utf8)
        check(PeerCheck.isBridgeApp(executable: executable), "Data/Raw に設定ファイルがあれば MN1Bridge を組み込んだアプリ")
        check(!PeerCheck.isBridgeApp(executable: dir.appendingPathComponent("tool").path), ".app の外の実行ファイルは違う")
    }
}
