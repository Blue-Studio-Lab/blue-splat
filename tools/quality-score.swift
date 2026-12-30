// Blue Splat quality gate: scores a trained model on control views it never saw, as delivered.
// Usage: quality-score <evalImagesDir> <datasetDir> <out.json>
//   evalImagesDir: Brush renders of the control views (<stem>.png)
//   datasetDir:    capture folder with images/<stem>.jpg, transforms_val.json (control poses), room.json (optional)
// Per view: PSNR (RGB) and SSIM (luma, 8x8 windows, stride 4). Verdict thresholds are targets, not proofs:
//   photo: mean PSNR >= 30 and SSIM >= 0.95 · good: >= 26 and >= 0.88 · otherwise recapture.
// Weak views (PSNR < 24 or the worst 15 %) are traced to the wall they faced (room.json) so the app can say
// where to recapture.
import Foundation
import CoreGraphics
import ImageIO

let a = CommandLine.arguments
guard a.count >= 4 else { print("usage: quality-score <evalImagesDir> <datasetDir> <out.json>"); exit(2) }
let evalDir = URL(fileURLWithPath: a[1]), ds = URL(fileURLWithPath: a[2]), outURL = URL(fileURLWithPath: a[3])

func load(_ u: URL) -> CGImage? { CGImageSourceCreateWithURL(u as CFURL, nil).flatMap { CGImageSourceCreateImageAtIndex($0, 0, nil) } }
func rgba(_ img: CGImage, _ w: Int, _ h: Int) -> [UInt8] {
    var buf = [UInt8](repeating: 0, count: w * h * 4)
    let ctx = CGContext(data: &buf, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    ctx.interpolationQuality = .high
    ctx.draw(img, in: CGRect(x: 0, y: 0, width: w, height: h))
    return buf
}

func ssim(_ x: [Float], _ y: [Float], _ w: Int, _ h: Int) -> Double {
    let c1: Float = (0.01 * 255) * (0.01 * 255), c2: Float = (0.03 * 255) * (0.03 * 255), win = 8
    var sum = 0.0, n = 0
    var yy = 0
    while yy + win <= h {
        var xx = 0
        while xx + win <= w {
            var mx: Float = 0, my: Float = 0
            for j in 0..<win { for i in 0..<win { let k = (yy + j) * w + xx + i; mx += x[k]; my += y[k] } }
            let nn = Float(win * win); mx /= nn; my /= nn
            var vx: Float = 0, vy: Float = 0, cxy: Float = 0
            for j in 0..<win { for i in 0..<win { let k = (yy + j) * w + xx + i; let dx = x[k] - mx, dy = y[k] - my; vx += dx * dx; vy += dy * dy; cxy += dx * dy } }
            vx /= nn - 1; vy /= nn - 1; cxy /= nn - 1
            sum += Double(((2 * mx * my + c1) * (2 * cxy + c2)) / ((mx * mx + my * my + c1) * (vx + vy + c2)))
            n += 1
            xx += 4
        }
        yy += 4
    }
    return n > 0 ? sum / Double(n) : 0
}

// control poses (camera-to-world, row-major) by image stem
var poses: [String: [[Double]]] = [:]
if let d = try? Data(contentsOf: ds.appendingPathComponent("transforms_val.json")),
   let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let fr = j["frames"] as? [[String: Any]] {
    for f in fr { if let p = f["file_path"] as? String, let m = f["transform_matrix"] as? [[Double]] {
        poses[((p as NSString).lastPathComponent as NSString).deletingPathExtension] = m } }
}
struct Wall { let a: (Double, Double); let b: (Double, Double); let length: Double; let kind: String }
var walls: [Wall] = []
if let d = try? Data(contentsOf: ds.appendingPathComponent("room.json")),
   let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let ws = j["walls"] as? [[String: Any]] {
    for w in ws { if let pa = w["a"] as? [Double], let pb = w["b"] as? [Double] {
        walls.append(Wall(a: (pa[0], pa[1]), b: (pb[0], pb[1]), length: w["length"] as? Double ?? 0, kind: w["kind"] as? String ?? "wall")) } }
}
/// index of the first wall hit by the camera's forward ray in plan view (XZ), and the distance
func facedWall(_ m: [[Double]]) -> (Int, Double)? {
    let px = m[0][3], pz = m[2][3], fx = -m[0][2], fz = -m[2][2]
    let fl = (fx * fx + fz * fz).squareRoot(); guard fl > 0.2 else { return nil }   // looking at floor/ceiling
    let dx = fx / fl, dz = fz / fl
    var best: (Int, Double)?
    for (i, w) in walls.enumerated() where w.kind == "wall" {
        let ex = w.b.0 - w.a.0, ez = w.b.1 - w.a.1
        let den = dx * ez - dz * ex; if abs(den) < 1e-9 { continue }
        let t = ((w.a.0 - px) * ez - (w.a.1 - pz) * ex) / den      // along the ray
        let u = ((w.a.0 - px) * dz - (w.a.1 - pz) * dx) / den      // along the wall
        if t > 0.1, u >= 0, u <= 1, t < (best?.1 ?? .infinity) { best = (i, t) }
    }
    return best
}

struct View { let frame: String; let psnr: Double; let ssim: Double }
var views: [View] = []
let files = ((try? FileManager.default.contentsOfDirectory(atPath: evalDir.path)) ?? []).filter { $0.hasSuffix(".png") }.sorted()
for f in files {
    let stem = (f as NSString).deletingPathExtension
    guard let r = load(evalDir.appendingPathComponent(f)), let g = load(ds.appendingPathComponent("images/\(stem).jpg")) else { continue }
    let w = r.width, h = r.height
    let pr = rgba(r, w, h), pg = rgba(g, w, h)
    var se = 0.0
    var lr = [Float](repeating: 0, count: w * h), lg = lr
    for k in 0..<(w * h) {
        for c in 0..<3 { let d = Double(pr[4 * k + c]) - Double(pg[4 * k + c]); se += d * d }
        lr[k] = 0.299 * Float(pr[4 * k]) + 0.587 * Float(pr[4 * k + 1]) + 0.114 * Float(pr[4 * k + 2])
        lg[k] = 0.299 * Float(pg[4 * k]) + 0.587 * Float(pg[4 * k + 1]) + 0.114 * Float(pg[4 * k + 2])
    }
    let mse = se / Double(w * h * 3)
    views.append(View(frame: stem, psnr: mse == 0 ? 99 : 10 * log10(255 * 255 / mse), ssim: ssim(lr, lg, w, h)))
}
guard !views.isEmpty else { print("no control views"); exit(1) }
let ps = views.map(\.psnr).sorted(), mP = ps.reduce(0, +) / Double(ps.count)
let mS = views.map(\.ssim).reduce(0, +) / Double(views.count)
func pct(_ v: [Double], _ p: Double) -> Double { v[min(v.count - 1, Int(Double(v.count - 1) * p))] }
let verdict = (mP >= 30 && mS >= 0.95) ? "photo" : (mP >= 26 && mS >= 0.88) ? "good" : "recapture"

// weak zones: views below 24 dB or in the worst 15 %, grouped by the wall they faced
let cut = max(24.0, pct(ps, 0.15))
var zones: [Int: [String]] = [:]; var unplaced: [String] = []
for v in views where v.psnr <= cut {
    if let m = poses[v.frame], let (wi, _) = facedWall(m) { zones[wi, default: []].append(v.frame) } else { unplaced.append(v.frame) }
}
let zoneList: [[String: Any]] = zones.sorted { $0.value.count > $1.value.count }.map { (wi, fr) in
    let w = walls[wi]
    return ["wall": wi, "wallLength": (w.length * 100).rounded() / 100, "center": [(w.a.0 + w.b.0) / 2, (w.a.1 + w.b.1) / 2], "views": fr]
}
let out: [String: Any] = [
    "views": views.count, "psnr": ["mean": mP, "p10": pct(ps, 0.1), "median": pct(ps, 0.5)], "ssim": mS,
    "verdict": verdict, "targets": ["photo": "psnr>=30 & ssim>=0.95", "good": "psnr>=26 & ssim>=0.88"],
    "weakZones": zoneList, "weakUnplaced": unplaced,
    "perView": views.map { ["frame": $0.frame, "psnr": ($0.psnr * 100).rounded() / 100, "ssim": ($0.ssim * 1000).rounded() / 1000] },
    "metricNote": "held-out control views, rendered as delivered (DC colour); LPIPS not computed yet",
]
try JSONSerialization.data(withJSONObject: out, options: [.prettyPrinted, .sortedKeys]).write(to: outURL)
print(String(format: "views %d · PSNR %.2f (p10 %.2f) · SSIM %.3f · %@ · weak zones %d", views.count, mP, pct(ps, 0.1), mS, verdict, zoneList.count))
