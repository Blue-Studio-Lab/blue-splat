// Blue Splat: PSNR of held-out renders vs real frames + side-by-side sheet.
// Usage: swift psnr.swift <evalImagesDir> <framesDir> <outSheet.jpg>
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let a = CommandLine.arguments
guard a.count >= 4 else { print("usage: psnr.swift <evalDir> <framesDir> <sheet.jpg>"); exit(2) }
let evalDir = URL(fileURLWithPath: a[1]), framesDir = URL(fileURLWithPath: a[2]), sheetURL = URL(fileURLWithPath: a[3])

func load(_ u: URL) -> CGImage? {
    guard let s = CGImageSourceCreateWithURL(u as CFURL, nil) else { return nil }
    return CGImageSourceCreateImageAtIndex(s, 0, nil)
}
func pixels(_ img: CGImage, _ w: Int, _ h: Int) -> [UInt8] {
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return buf
}

let files = (try FileManager.default.contentsOfDirectory(atPath: evalDir.path)).filter { $0.hasSuffix(".png") }.sorted()
var psnrs: [(String, Double)] = []
var pairs: [(CGImage, CGImage)] = []
for f in files {
    let stem = (f as NSString).deletingPathExtension
    guard let r = load(evalDir.appendingPathComponent(f)),
          let g = load(framesDir.appendingPathComponent(stem + ".jpg")) else { continue }
    let w = r.width, h = r.height
    let pr = pixels(r, w, h), pg = pixels(g, w, h)
    var se = 0.0, n = 0.0
    for i in stride(from: 0, to: pr.count, by: 4) {
        for c in 0..<3 { let d = Double(pr[i + c]) - Double(pg[i + c]); se += d * d; n += 1 }
    }
    let mse = se / n
    psnrs.append((stem, mse == 0 ? 99 : 10 * log10(255 * 255 / mse)))
    if pairs.count < 6 && psnrs.count % max(1, files.count / 6) == 1 { pairs.append((g, r)) }
}
let vals = psnrs.map { $0.1 }.sorted()
func pct(_ p: Double) -> Double { vals[min(vals.count - 1, Int(Double(vals.count - 1) * p))] }
let mean = vals.reduce(0, +) / Double(vals.count)
print(String(format: "views=%d PSNR mean=%.2f p10=%.2f median=%.2f p90=%.2f dB", vals.count, mean, pct(0.1), pct(0.5), pct(0.9)))
let worst = psnrs.sorted { $0.1 < $1.1 }.prefix(3).map { "\($0.0)=\(String(format: "%.1f", $0.1))" }
print("worst:", worst.joined(separator: " "))

// Sheet: rows of [real | splat], 480x360 each.
let cw = 480, ch = 360, rows = pairs.count
let ctx = CGContext(data: nil, width: cw * 2, height: ch * rows, bitsPerComponent: 8, bytesPerRow: 0,
                    space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
ctx.interpolationQuality = .high
for (i, p) in pairs.enumerated() {
    let y = ch * (rows - 1 - i)
    ctx.draw(p.0, in: CGRect(x: 0, y: y, width: cw, height: ch))
    ctx.draw(p.1, in: CGRect(x: cw, y: y, width: cw, height: ch))
}
let dest = CGImageDestinationCreateWithURL(sheetURL as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, [kCGImageDestinationLossyCompressionQuality: 0.85] as CFDictionary)
CGImageDestinationFinalize(dest)
print("sheet:", sheetURL.path)
