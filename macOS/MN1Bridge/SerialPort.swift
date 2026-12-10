import Darwin

// ELF-MN1 の CDC-ACM ポート 1 本。排他で開き、生モード 8N1。DTR と RTS をオンにする（線の状態で、送るデータではない）。
// 書き込みは AllowedPacket（上りの関門 UpstreamGate が作ったもの）しか受け付けない。生のバイトを書く口は無い。

struct SerialPortError: Error, CustomStringConvertible {
    let path: String
    let step: String
    let code: Int32
    var description: String { "\(path): \(step) (\(String(cString: strerror(code))))" }
}

final class SerialPort {
    let path: String
    let fd: Int32
    /// DTR / RTS を立てられたか（仮想のポート pty では立てられない）。
    private(set) var modemLinesSet = false

    // Darwin の ioctl 番号（<sys/ttycom.h>。Swift には関数形式のマクロが入らないので値で書く）。
    private static let TIOCEXCL: UInt = 0x2000_740D  // _IO('t', 13)
    private static let TIOCMBIS: UInt = 0x8004_746C  // _IOW('t', 108, int)
    private static let TIOCM_DTR: Int32 = 0x002
    private static let TIOCM_RTS: Int32 = 0x004

    init(path: String) throws {
        self.path = path
        let fd = Darwin.open(path, O_RDWR | O_NOCTTY | O_NONBLOCK)
        guard fd >= 0 else { throw SerialPortError(path: path, step: "open", code: errno) }
        func fail(_ step: String) -> SerialPortError {
            let e = SerialPortError(path: path, step: step, code: errno)
            Darwin.close(fd)
            return e
        }
        // 排他：ELF-MN1 を使うほかのアプリと同時に読まない。
        guard ioctl(fd, Self.TIOCEXCL) == 0 else { throw fail("TIOCEXCL") }
        var tio = termios()
        guard tcgetattr(fd, &tio) == 0 else { throw fail("tcgetattr") }
        cfmakeraw(&tio)
        cfsetspeed(&tio, speed_t(B115200))
        tio.c_cflag &= ~tcflag_t(CSIZE | PARENB | CSTOPB | CRTSCTS)
        tio.c_cflag |= tcflag_t(CS8 | CLOCAL | CREAD)
        withUnsafeMutableBytes(of: &tio.c_cc) { cc in
            cc[Int(VMIN)] = 0
            cc[Int(VTIME)] = 1  // 読み取りは 100 ms で戻る（止める合図を見るため）
        }
        guard tcsetattr(fd, TCSANOW, &tio) == 0 else { throw fail("tcsetattr") }
        _ = fcntl(fd, F_SETFL, fcntl(fd, F_GETFL) & ~O_NONBLOCK)
        var lines = Self.TIOCM_DTR | Self.TIOCM_RTS
        modemLinesSet = ioctl(fd, Self.TIOCMBIS, &lines) == 0
        tcflush(fd, TCIOFLUSH)
        self.fd = fd
    }

    /// 上りの関門を通ったバイト列を書く。全部書き切るまで繰り返す。
    func write(_ packet: AllowedPacket) throws {
        try packet.bytes.withUnsafeBytes { raw in
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
                if n > 0 { offset += n; continue }
                if n < 0 && (errno == EINTR || errno == EAGAIN) { continue }
                throw SerialPortError(path: path, step: "write", code: n < 0 ? errno : EIO)
            }
        }
    }

    /// 最大 buffer.count バイト読む。0 は 100 ms のあいだ何も来なかった（または相手が消えた）。
    func read(into buffer: UnsafeMutableRawBufferPointer) -> Int {
        Darwin.read(fd, buffer.baseAddress, buffer.count)
    }

    func close() {
        Darwin.close(fd)
    }
}
