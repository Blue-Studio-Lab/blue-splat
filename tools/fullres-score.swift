// Blue Splat: score renders at the photo's FULL resolution (what a phone screen shows), not at training size.
// Usage: fullres-score <evalImagesDir> <datasetImagesDir> [label]
// Each render (<stem>.png, any size) is upscaled to its photo (<stem>.jpg) size, then:
//   PSNR (RGB), SSIM (luma, 8x8, stride 4) and DETAIL = mean |gradient| of render / mean |gradient| of photo
//   (100 % = as much fine texture as the photo; blur lowers it).
import Foundation
import CoreGraphics
import ImageIO

let a = CommandLine.arguments
guard a.count >= 3 else { print("usage: fullres-score <evalImagesDir> <imagesDir> [label]"); exit(2) }
let evalDir = URL(fileURLWithPath: a[1]), imgDir = URL(fileURLWithPath: a[2]), label = a.count > 3 ? a[3] : a[1]

func load(_ u: URL) -> CGImage? { CGImageSourceCreateWithURL(u as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) } }
func rgba(_ img: CGImage, _ w: Int, _ h: Int) -> [UInt8] {
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return buf
}
func luma(_ p: [UInt8], _ n: Int) -> [Float] { (0..<n).map { 0.299 * Float(p[4 * $0]) + 0.587 * Float(p[4 * $0 + 1]) + 0.114 * Float(p[4 * $0 + 2]) } }
func grad(_ l: [Float], _ w: Int, _ h: Int) -> Double {
    var s = 0.0
    for y in 0..<(h - 1) { for x in 0..<(w - 1) { let i = y * w + x; s += Double(abs(l[i + 1] - l[i]) + abs(l[i + w] - l[i])) } }
    return s / Double((w - 1) * (h - 1))
}
func ssim(_ x: [Float], _ y: [Float], _ w: Int, _ h: Int) -> Double {
    let c1: Float = 6.5025, c2: Float = 58.5225, win = 8, nn = Float(64)
    var sum = 0.0, n = 0
    for yy in stride(from: 0, through: h - win, by: 4) {
        for xx in stride(from: 0, through: w - win, by: 4) {
            var mx: Float = 0, my: Float = 0
            for j in 0..<win { for i in 0..<win { let k = (yy + j) * w + xx + i; mx += x[k]; my += y[k] } }
            mx /= nn; my /= nn
            var vx: Float = 0, vy: Float = 0, cxy: Float = 0
            for j in 0..<win { for i in 0..<win { let k = (yy + j) * w + xx + i; let dx = x[k] - mx, dy = y[k] - my; vx += dx * dx; vy += dy * dy; cxy += dx * dy } }
            vx /= nn - 1; vy /= nn - 1; cxy /= nn - 1
            sum += Double(((2 * mx * my + c1) * (2 * cxy + c2)) / ((mx * mx + my * my + c1) * (vx + vy + c2))); n += 1
        }
    }
    return sum / Double(max(n, 1))
}

var ps: [Double] = [], ss: [Double] = [], ds: [Double] = []
var renderSize = ""
for f in ((try? FileManager.default.contentsOfDirectory(atPath: evalDir.path)) ?? []).filter({ $0.hasSuffix(".png") }).sorted() {
    let stem = (f as NSString).deletingPathExtension
    guard let r = load(evalDir.appendingPathComponent(f)), let g = load(imgDir.appendingPathComponent("\(stem).jpg")) else { continue }
    renderSize = "\(r.width)x\(r.height)"
    let w = g.width, h = g.height, n = w * h
    let pr = rgba(r, w, h), pg = rgba(g, w, h)   // render upscaled to the photo's full size
    var se = 0.0
    for k in 0..<n { for c in 0..<3 { let d = Double(pr[4 * k + c]) - Double(pg[4 * k + c]); se += d * d } }
    ps.append(10 * log10(255 * 255 / max(se / Double(n * 3), 1e-9)))
    let lr = luma(pr, n), lg = luma(pg, n)
    ss.append(ssim(lr, lg, w, h))
    ds.append(grad(lr, w, h) / max(grad(lg, w, h), 1e-9))
}
guard !ps.isEmpty else { print("no views"); exit(1) }
func mean(_ v: [Double]) -> Double { v.reduce(0, +) / Double(v.count) }
print(String(format: "%@: views %d · render %@ · full-res PSNR %.2f · SSIM %.3f · detail %.0f%%", label, ps.count, renderSize, mean(ps), mean(ss), 100 * mean(ds)))
