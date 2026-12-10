// スクリーンショットの決まった点の色を出す（テスト用）。  pixel <png> → 各点の "x y r g b"
import CoreGraphics
import Foundation
import ImageIO

let url = URL(fileURLWithPath: CommandLine.arguments[1])
guard let src = CGImageSourceCreateWithURL(url as CFURL, nil), let image = CGImageSourceCreateImageAtIndex(src, 0, nil) else {
    print("読めません"); exit(1)
}
let w = image.width, h = image.height
var data = [UInt8](repeating: 0, count: w * h * 4)
let ctx = CGContext(data: &data, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                    space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
for (fx, fy) in [(0.5, 0.5), (0.1, 0.15), (0.9, 0.15), (0.1, 0.9), (0.9, 0.9)] {
    let x = Int(Double(w) * fx), y = Int(Double(h) * fy)
    let i = (y * w + x) * 4
    print(x, y, data[i], data[i + 1], data[i + 2])
}
