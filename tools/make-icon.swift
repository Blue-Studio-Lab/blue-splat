// Blue Splat icon (1024x1024, opaque): deep-blue field, a constellation of soft
// gaussian splats that read as a "B"-ish cluster with a bright core and a thin highlight ring.
// Usage: swift make-icon.swift <out.png>
import Foundation
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers

let out = URL(fileURLWithPath: CommandLine.arguments.count > 1 ? CommandLine.arguments[1] : "icon.png")
let S = 1024
let cs = CGColorSpace(name: CGColorSpace.displayP3)!
let ctx = CGContext(data: nil, width: S, height: S, bitsPerComponent: 8, bytesPerRow: 0, space: cs,
                    bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
func c(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor { CGColor(colorSpace: cs, components: [r, g, b, a])! }

// Background: radial navy → near black.
let bg = CGGradient(colorsSpace: cs, colors: [c(0.07, 0.16, 0.38), c(0.02, 0.05, 0.14), c(0.01, 0.02, 0.06)] as CFArray,
                    locations: [0, 0.55, 1])!
ctx.drawRadialGradient(bg, startCenter: CGPoint(x: 560, y: 600), startRadius: 0,
                       endCenter: CGPoint(x: 512, y: 512), endRadius: 760, options: [.drawsAfterEndLocation])

// Faint plan grid (construction cue), perspective-free and subtle.
ctx.setStrokeColor(c(0.35, 0.55, 1.0, 0.07)); ctx.setLineWidth(2)
for i in stride(from: 64, to: S, by: 96) {
    ctx.move(to: CGPoint(x: i, y: 0)); ctx.addLine(to: CGPoint(x: i, y: S))
    ctx.move(to: CGPoint(x: 0, y: i)); ctx.addLine(to: CGPoint(x: S, y: i))
}
ctx.strokePath()

// Splats: anisotropic soft ellipses, additive-looking via screen blend.
struct Splat { var x, y, rx, ry, rot: CGFloat; var r, g, b, a: CGFloat }
var rng = SystemRandomNumberGenerator()
var splats: [Splat] = []
// Deterministic layout: a rounded cluster built from rings.
let center = CGPoint(x: 512, y: 520)
let palette: [(CGFloat, CGFloat, CGFloat)] = [(0.20, 0.55, 1.0), (0.35, 0.80, 1.0), (0.55, 0.45, 1.0), (0.95, 0.98, 1.0)]
var seed: UInt64 = 0x5EED_B10E
func rnd() -> CGFloat { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return CGFloat(seed >> 33) / CGFloat(1 << 31) }
for ring in 0..<5 {
    let radius = CGFloat(40 + ring * 62)
    let n = 6 + ring * 7
    for k in 0..<n {
        let t = CGFloat(k) / CGFloat(n) * 2 * .pi + rnd() * 0.4
        let jitter = (rnd() - 0.5) * 34
        let x = center.x + cos(t) * (radius + jitter) * 1.05
        let y = center.y + sin(t) * (radius + jitter) * 0.92
        let p = palette[Int(rnd() * 3)]
        let size = CGFloat(70 - ring * 9) * (0.7 + rnd() * 0.6)
        splats.append(Splat(x: x, y: y, rx: size, ry: size * (0.35 + rnd() * 0.4), rot: t + .pi / 2 + (rnd() - 0.5) * 0.6,
                            r: p.0, g: p.1, b: p.2, a: 0.55 - CGFloat(ring) * 0.07))
    }
}
// Bright core.
splats.append(Splat(x: center.x, y: center.y, rx: 150, ry: 150, rot: 0, r: 0.55, g: 0.85, b: 1.0, a: 0.75))
splats.append(Splat(x: center.x - 18, y: center.y + 22, rx: 70, ry: 70, rot: 0, r: 1, g: 1, b: 1, a: 0.85))

ctx.setBlendMode(.screen)
for s in splats {
    ctx.saveGState()
    ctx.translateBy(x: s.x, y: s.y); ctx.rotate(by: s.rot); ctx.scaleBy(x: 1, y: s.ry / s.rx)
    let g = CGGradient(colorsSpace: cs, colors: [c(s.r, s.g, s.b, s.a), c(s.r, s.g, s.b, s.a * 0.35), c(s.r, s.g, s.b, 0)] as CFArray,
                       locations: [0, 0.45, 1])!
    ctx.drawRadialGradient(g, startCenter: .zero, startRadius: 0, endCenter: .zero, endRadius: s.rx, options: [])
    ctx.restoreGState()
}

// Thin orbit highlight (a walk path around the model).
ctx.setBlendMode(.normal)
ctx.setStrokeColor(c(0.75, 0.90, 1.0, 0.55)); ctx.setLineWidth(6); ctx.setLineCap(.round)
ctx.addEllipse(in: CGRect(x: 512 - 360, y: 520 - 150, width: 720, height: 300).insetBy(dx: 0, dy: 0))
ctx.saveGState(); ctx.setLineDash(phase: 0, lengths: [2, 26]); ctx.strokePath(); ctx.restoreGState()
// Walker dot on the orbit.
ctx.setFillColor(c(1, 1, 1, 0.95)); ctx.fillEllipse(in: CGRect(x: 512 + 300 - 14, y: 520 - 84 - 14, width: 28, height: 28))
ctx.setFillColor(c(0.4, 0.8, 1.0, 0.35)); ctx.fillEllipse(in: CGRect(x: 512 + 300 - 34, y: 520 - 84 - 34, width: 68, height: 68))

let dest = CGImageDestinationCreateWithURL(out as CFURL, UTType.png.identifier as CFString, 1, nil)!
CGImageDestinationAddImage(dest, ctx.makeImage()!, nil)
CGImageDestinationFinalize(dest)
print(out.path)
