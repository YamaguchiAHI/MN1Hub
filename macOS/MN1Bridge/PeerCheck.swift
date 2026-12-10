import Darwin
import Foundation

// 中継につないできた相手が、MN1Bridge を組み込んだアプリかどうかを確かめる。
// 中継は 127.0.0.1 で待ち受けるので、同じ Mac のプロセスならどれでもつなげる。
// つないできたソケットの持ち主のプロセスを探し、その実行ファイルが MN1Bridge の設定ファイル
// （MN1Accessory.json）を持つアプリの中にあるときだけ受け付ける。通信の中身は見ない。

enum PeerCheck {
    /// 受け付けたソケット `socket`（127.0.0.1 どうし）の相手のプロセス番号。見つからなければ nil。
    static func peerPID(of socket: Int32) -> pid_t? {
        guard let ours = port(socket, peer: false), let theirs = port(socket, peer: true) else { return nil }
        let me = getpid()
        for pid in allPIDs() where pid != me {
            if owns(pid, localPort: theirs, remotePort: ours) { return pid }
        }
        // 同じプロセスの中からつないだとき（テストなど）
        return owns(me, localPort: theirs, remotePort: ours) ? me : nil
    }

    /// プロセスの実行ファイルの場所。
    static func executablePath(_ pid: pid_t) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let n = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard n > 0 else { return nil }
        return String(cString: buffer)
    }

    /// 実行ファイルが、MN1Bridge を組み込んだアプリ（.app）の中にあるか。
    /// Unity のアプリでは設定ファイルは Data/Raw に、それ以外のアプリでは .app の直下に置かれる。
    static func isBridgeApp(executable path: String) -> Bool {
        var url = URL(fileURLWithPath: path).deletingLastPathComponent()
        while url.path != "/" && url.pathExtension != "app" { url = url.deletingLastPathComponent() }
        guard url.pathExtension == "app" else { return false }
        return ["Data/Raw/MN1Accessory.json", "MN1Accessory.json"].contains {
            FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path)
        }
    }

    /// 既定の決め方：相手が MN1Bridge を組み込んだアプリのときだけ受け付ける。
    static func admitsBridgeApps(_ pid: pid_t?) -> Bool {
        guard let pid, let path = executablePath(pid) else { return false }
        return isBridgeApp(executable: path)
    }

    // MARK: - 中身

    /// ソケットの自分側（peer: false）か相手側（peer: true）のポート番号（ホストの並び）。
    private static func port(_ socket: Int32, peer: Bool) -> UInt16? {
        var address = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let r = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                peer ? getpeername(socket, $0, &length) : getsockname(socket, $0, &length)
            }
        }
        guard r == 0, address.sin_family == sa_family_t(AF_INET) else { return nil }
        return UInt16(bigEndian: address.sin_port)
    }

    private static func allPIDs() -> [pid_t] {
        let count = proc_listallpids(nil, 0)
        guard count > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        let n = pids.withUnsafeMutableBufferPointer {
            proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size))
        }
        return Array(pids.prefix(max(0, Int(n))))
    }

    /// プロセス `pid` が、自分側 `localPort`・相手側 `remotePort` の TCP ソケットを持っているか。
    private static func owns(_ pid: pid_t, localPort: UInt16, remotePort: UInt16) -> Bool {
        let size = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard size > 0 else { return false }
        let stride = MemoryLayout<proc_fdinfo>.stride
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: Int(size) / stride + 8)
        let filled = fds.withUnsafeMutableBytes { proc_pidinfo(pid, PROC_PIDLISTFDS, 0, $0.baseAddress, Int32($0.count)) }
        guard filled > 0 else { return false }
        for fd in fds.prefix(Int(filled) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            let got = proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, Int32(MemoryLayout<socket_fdinfo>.size))
            guard got == Int32(MemoryLayout<socket_fdinfo>.size), info.psi.soi_kind == Int32(SOCKINFO_TCP) else { continue }
            let ini = info.psi.soi_proto.pri_tcp.tcpsi_ini
            // ポート番号はネットワークの並びで入っている
            let local = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_lport))
            let remote = UInt16(bigEndian: UInt16(truncatingIfNeeded: ini.insi_fport))
            if local == localPort && remote == remotePort { return true }
        }
        return false
    }
}
