import CoreGraphics
import Foundation
// 指定のプロセスが画面に出しているウィンドウの位置と大きさを出す（tests/mn1front/run.sh）
// 画面がロック中なら最初に "locked" を出す（ロック画面の上では、ウィンドウが縮めて見え、位置が変わる）
if let d = CGSessionCopyCurrentDictionary() as? [String: Any], (d["CGSSessionScreenIsLocked"] as? Bool) == true { print("locked") }
let pid = Int32(CommandLine.arguments[1])!
let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
for w in list where (w[kCGWindowOwnerPID as String] as? Int32) == pid {
    if let b = w[kCGWindowBounds as String] as? [String: Any] {
        print("\(b["X"]!) \(b["Y"]!) \(b["Width"]!) \(b["Height"]!)")
    }
}
