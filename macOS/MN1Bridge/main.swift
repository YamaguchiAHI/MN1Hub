import Foundation

// mn1bridge：Mac 上の iOS アプリ（EA の差し替え部品）と ELF-MN1 の USB ポートの間の中継アプリ。
// 自分からは何も送らない。本体へ書くのは、上りの関門（UpstreamGate）を通ったものだけ。中身は記録しない。

let usage = """
使い方: mn1bridge [--port 番号] [--quiet] [--ports-file ファイル]
  --port        待ち受ける番号（127.0.0.1 だけ。標準 47231）
  --quiet       5 秒ごとの数を出さない
  --ports-file  テスト用。仮想のポートの場所を書いたファイル（id= / command= / notify=）
"""

var port: UInt16 = 47231
var quiet = false
var portsFile: String?
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--port":
        guard let value = arguments.next().flatMap(UInt16.init) else { print(usage); exit(2) }
        port = value
    case "--quiet": quiet = true
    case "--ports-file":
        guard let value = arguments.next() else { print(usage); exit(2) }
        portsFile = value
    case "-h", "--help": print(usage); exit(0)
    default: print(usage); exit(2)
    }
}

signal(SIGPIPE, SIG_IGN)
setvbuf(stdout, nil, _IOLBF, 0)

let timeFormatter = DateFormatter()
timeFormatter.dateFormat = "HH:mm:ss"
func log(_ message: String) {
    print("\(timeFormatter.string(from: Date())) \(message)")
}

let source: PortSource = portsFile.map { PortsFilePortSource(path: $0) } ?? IOKitPortSource()
let server = RelayServer(port: port, source: source, log: log)
let actualPort: UInt16
do {
    actualPort = try server.start()
} catch {
    log("127.0.0.1:\(port) で待ち受けられませんでした：\(error)")
    exit(1)
}
log("mn1bridge：127.0.0.1:\(actualPort) で待っています" + (portsFile.map { "（仮想のポート：\($0)）" } ?? ""))

let ticker = DispatchSource.makeTimerSource(queue: .main)
var last = server.stats.snapshot
ticker.schedule(deadline: .now() + 5, repeating: 5)
ticker.setEventHandler {
    let now = server.stats.snapshot
    if !quiet && now != last { log("この 5 秒：\((now - last).summary)") }
    last = now
}
ticker.resume()

signal(SIGINT, SIG_IGN)
signal(SIGTERM, SIG_IGN)
var signalSources: [DispatchSourceSignal] = []
for number in [SIGINT, SIGTERM] {
    let s = DispatchSource.makeSignalSource(signal: number, queue: .main)
    s.setEventHandler {
        server.stop()
        let total = server.stats.snapshot
        log("終了します。合計：中継 \(total.sessions) 回、\(total.summary)")
        exit(0)
    }
    s.resume()
    signalSources.append(s)
}

dispatchMain()
