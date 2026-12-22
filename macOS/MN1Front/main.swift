import AppKit

// mn1front：Mac 上の iOS アプリを ELF-MN1 の画面で起動させるための補助（docs/HOW_IT_WORKS.md）。
//
// Mac 上の iOS アプリの描画の大きさは、起動したときにアクティブだった画面で決まる（後から移しても変わらない）。
// そこで、起動の間だけ ELF-MN1 の画面に黒い全画面のウィンドウを出して前面に保ち、指定のアプリが起動したら消える。
// ELF-MN1 本体とは通信しない（画面を探して、ウィンドウを出すだけ）。
//
//   mn1front --until <アプリの実行ファイル名かバンドル ID> [--timeout 秒]   そのアプリのプロセスが現れて 3 秒たったら終わる
//   mn1front --list                                              画面の一覧と、ELF-MN1 と判断した画面を出す
//
// 試験用：環境変数 MN1FRONT_SCREEN=<画面の名前の一部> を付けると、ELF-MN1 の代わりにその画面を使う（tests/mn1front）。

struct ScreenInfo {
    let screen: NSScreen
    let id: CGDirectDisplayID
    let pixels: (Int, Int)
    let looksLikeMN1: Bool
}

func screens() -> [ScreenInfo] {
    NSScreen.screens.compactMap { screen in
        guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else { return nil }
        let id = CGDirectDisplayID(number.uint32Value)
        let mode = CGDisplayCopyDisplayMode(id)
        let name = screen.localizedName
        // 見分け方：名前（実機は「SR Display MN」）。製造者だけでは、Sony のテレビやモニターと区別できない
        let mn1 = name.localizedCaseInsensitiveContains("SR Display") || name.localizedCaseInsensitiveContains("ELF-MN")
        return ScreenInfo(screen: screen, id: id, pixels: (mode?.pixelWidth ?? 0, mode?.pixelHeight ?? 0), looksLikeMN1: mn1)
    }
}

func say(_ text: String) {
    FileHandle.standardError.write((text + "\n").data(using: .utf8)!)
}

let args = CommandLine.arguments
func value(after flag: String) -> String? {
    guard let i = args.firstIndex(of: flag), i + 1 < args.count else { return nil }
    return args[i + 1]
}

let all = screens()
if args.contains("--list") {
    for s in all {
        print("\(s.looksLikeMN1 ? "ELF-MN1 → " : "          ")\(s.screen.localizedName)  \(s.pixels.0)×\(s.pixels.1) 画素  \(Int(s.screen.frame.width))×\(Int(s.screen.frame.height)) pt")
    }
    exit(0)
}
guard let process = value(after: "--until") else {
    say("使い方: mn1front --until <アプリの実行ファイル名かバンドル ID> [--timeout 秒] | mn1front --list")
    exit(2)
}
let timeout = Double(value(after: "--timeout") ?? "") ?? 120
let testScreen = ProcessInfo.processInfo.environment["MN1FRONT_SCREEN"].flatMap { $0.isEmpty ? nil : $0 }
let found = testScreen.map { name in all.first { $0.screen.localizedName.localizedCaseInsensitiveContains(name) } } ?? all.first(where: \.looksLikeMN1)
guard let target = found else {
    say(testScreen.map { "mn1front: 画面「\($0)」が見つかりません（mn1front --list で一覧）" } ?? "mn1front: ELF-MN1 の画面が見つかりません（mn1front --list で一覧）")
    exit(1)
}
if testScreen != nil {
    say("mn1front: 試験：ELF-MN1 の代わりに「\(target.screen.localizedName)」を使います")
} else if target.pixels != (3840, 2160) {
    say("mn1front: 注意：ELF-MN1 の画面が \(target.pixels.0)×\(target.pixels.1) 画素です。3840×2160 でないと立体に見えません（システム設定 → ディスプレイで、ELF-MN1 を 3840×2160 画素（「1920×1080」の高解像度）にしてください）")
}

let app = NSApplication.shared
app.setActivationPolicy(.regular)
// 枠なしのウィンドウは、そのままではキーウィンドウになれない。キーにならないと、macOS は ELF-MN1 を
// 「いま使っている画面」と見なさず、iOS アプリは描画の大きさをほかの画面に合わせて起動してしまう（2026-11-22）
final class KeyWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
    // 待っている間はカーソルとキー入力を取り続けるので、Esc かクリックでいつでもやめられるようにする
    override func cancelOperation(_ sender: Any?) { finish(1) }
    override func keyDown(with event: NSEvent) { if event.keyCode == 53 { finish(1) } }
    override func mouseDown(with event: NSEvent) { finish(1) }
}
let window = KeyWindow(contentRect: target.screen.frame, styleMask: [.borderless], backing: .buffered, defer: false, screen: target.screen)
window.setFrame(target.screen.frame, display: true)
window.backgroundColor = .black
window.isReleasedWhenClosed = false
let label = NSTextField(labelWithString: "ELF-MN1 の画面で \(process) の起動を待っています…（Esc キーかクリックで中止）")
label.textColor = .gray
label.font = .systemFont(ofSize: 18)
label.sizeToFit()
label.frame.origin = NSPoint(x: 40, y: 40)
window.contentView?.addSubview(label)
window.makeKeyAndOrderFront(nil)
app.activate(ignoringOtherApps: true)
// Mac 上の iOS アプリは、マウスカーソルのある画面に開く（2026-11-22、前面のウィンドウだけでは PX278 に開き、
// カーソルを ELF-MN1 に移すと 3840×2160 で開いた）。メインディスプレイは変えない。カーソルを動かすのに許可は要らない
let cursorAtStart = CGEvent(source: nil)?.location   // 終わるときにカーソルを元の場所へ戻す
@MainActor func finish(_ code: Int32) -> Never {
    window.close()
    if let p = cursorAtStart { CGWarpMouseCursorPosition(p) }
    exit(code)
}
func warpToTarget() {
    let main = NSScreen.screens.first?.frame ?? .zero   // CG 座標は左上が原点（メインディスプレイの左上）
    let f = target.screen.frame
    CGWarpMouseCursorPosition(CGPoint(x: f.midX, y: main.maxY - f.midY))
}
warpToTarget()
say("mn1front: ELF-MN1 の画面（\(target.screen.localizedName)）を前面にしました。\(process) の起動を待ちます")

func running(_ name: String) -> Bool {
    NSWorkspace.shared.runningApplications.contains { $0.executableURL?.lastPathComponent == name || $0.bundleIdentifier == name }
}

func isFrontmost(_ name: String) -> Bool {
    guard let front = NSWorkspace.shared.frontmostApplication else { return false }
    return front.executableURL?.lastPathComponent == name || front.bundleIdentifier == name
}

let start = Date()
var seenAt: Date?
var frontAt: Date?
Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { _ in
    if seenAt == nil, running(process) {
        seenAt = Date()
        say("mn1front: \(process) が起動しました。前面に来るまで ELF-MN1 の画面を保ちます")
    }
    if frontAt == nil, seenAt != nil, isFrontmost(process) {
        frontAt = Date()
        say("mn1front: \(process) が前面に来ました。1 秒後に消えます")
    }
    if frontAt == nil, !app.isActive, !isFrontmost(process) {
        // Xcode（実行・デバッガー）などが前面に出たら取り返す。アプリのウィンドウはアクティブな画面に作られるので、
        // プロセスが見えた後も、アプリ自身が前面に来るまで続ける（2026-11-22、見えた直後にやめると PX278 に開いた）
        app.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
    }
    if frontAt == nil, let cursor = CGEvent(source: nil)?.location {
        let main = NSScreen.screens.first?.frame ?? .zero
        let f = target.screen.frame
        let onTarget = CGRect(x: f.minX, y: main.maxY - f.maxY, width: f.width, height: f.height).contains(cursor)
        if !onTarget { warpToTarget() }   // アプリが前面に来るまで、カーソルを ELF-MN1 に置いておく
    }
    if let frontAt, Date().timeIntervalSince(frontAt) > 1 { finish(0) }
    if let seenAt, frontAt == nil, Date().timeIntervalSince(seenAt) > 4 {
        say("mn1front: \(process) が前面に来ないまま 4 秒たったので終わります")
        finish(0)
    }
    if Date().timeIntervalSince(start) > timeout {
        say("mn1front: \(Int(timeout)) 秒たっても \(process) が起動しないので終わります")
        finish(1)
    }
}
app.run()
