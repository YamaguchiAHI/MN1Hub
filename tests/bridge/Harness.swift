import Foundation

// 小さなテストの枠（Command Line Tools だけで動くように XCTest を使わない）。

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

func finishTests() -> Never {
    print("\n合格 \(passedChecks) 件、不合格 \(failedChecks.count) 件")
    for f in failedChecks { print("  - \(f)") }
    exit(failedChecks.isEmpty ? 0 : 1)
}

// MARK: - テスト用の要求の組み立て（中継アプリ本体には無い。テストの中だけで使う）

// MARK: - ソケットと時間

func connectLocal(_ port: UInt16) -> Int32 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    var yes: Int32 = 1
    setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout<Int32>.size))
    var address = sockaddr_in()
    address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    address.sin_family = sa_family_t(AF_INET)
    address.sin_port = port.bigEndian
    address.sin_addr.s_addr = inet_addr("127.0.0.1")
    let r = withUnsafePointer(to: &address) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
    }
    precondition(r == 0, "connect failed \(errno)")
    return fd
}

func sendBytes(_ fd: Int32, _ bytes: [UInt8]) {
    _ = bytes.withUnsafeBytes { SessionRelay.sendAll(fd, $0) }
}

func sendText(_ fd: Int32, _ text: String) { sendBytes(fd, Array(text.utf8)) }

/// timeout 秒のあいだに読めたバイト。count に届いたら早めに返す。
func readBytes(_ fd: Int32, timeout: TimeInterval, count: Int = Int.max) -> [UInt8] {
    var out: [UInt8] = []
    let deadline = Date().addingTimeInterval(timeout)
    var buffer = [UInt8](repeating: 0, count: 65536)
    while out.count < count {
        let remaining = deadline.timeIntervalSinceNow
        if remaining <= 0 { break }
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        let r = poll(&p, 1, Int32(max(1, remaining * 1000)))
        if r <= 0 { continue }
        let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, min($0.count, count == Int.max ? $0.count : count - out.count)) }
        if n <= 0 { break }
        out += buffer[0..<n]
    }
    return out
}

/// 1 行（改行まで）。
func readLineText(_ fd: Int32, timeout: TimeInterval = 2) -> String? {
    var bytes: [UInt8] = []
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        let b = readBytes(fd, timeout: deadline.timeIntervalSinceNow, count: 1)
        guard let byte = b.first else { return nil }
        if byte == 0x0A { return String(decoding: bytes, as: UTF8.self) }
        bytes.append(byte)
    }
    return nil
}

/// 相手が閉じたか（EOF）を timeout 秒まで待つ。
func waitForEOF(_ fd: Int32, timeout: TimeInterval) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    var buffer = [UInt8](repeating: 0, count: 4096)
    while deadline.timeIntervalSinceNow > 0 {
        var p = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        guard poll(&p, 1, 50) > 0 else { continue }
        let n = buffer.withUnsafeMutableBytes { read(fd, $0.baseAddress, $0.count) }
        if n <= 0 { return true }
    }
    return false
}

func waitUntil(_ timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(timeout)
    while Date() < deadline {
        if condition() { return true }
        usleep(10_000)
    }
    return condition()
}

// MARK: - 仮想のポート（pty）

final class FakePort {
    let master: Int32
    let slave: Int32
    let path: String

    init() {
        var m: Int32 = -1, s: Int32 = -1
        var name = [CChar](repeating: 0, count: 128)
        precondition(openpty(&m, &s, &name, nil, nil) == 0, "openpty failed")
        var tio = termios()
        tcgetattr(s, &tio)
        cfmakeraw(&tio)
        tcsetattr(s, TCSANOW, &tio)
        master = m
        slave = s
        path = String(cString: name)
    }

    func closeAll() {
        close(master)
        close(slave)
    }
}
