// Blue Splat: how well a trained splat sits on the LiDAR surface (floaters / "smoke").
// Usage: surface-fit <seed.ply> <splats.ply> [voxel 0.03]
// A splat with opacity > 0.3 is "on surface" if a LiDAR seed point lies in its voxel or a neighbour
// (about ±1 voxel = ±3 cm at the default). Reports the off-surface share, raw and opacity-weighted.
import Foundation

struct PLY { var n = 0; var props: [(String, String)] = []; var data = Data(); var offset = 0 }

func readPLY(_ path: String) -> PLY {
    let d = try! Data(contentsOf: URL(fileURLWithPath: path))
    let end = d.range(of: Data("end_header\n".utf8))!.upperBound
    var p = PLY(); p.data = d; p.offset = end
    for line in String(decoding: d[..<end], as: UTF8.self).split(separator: "\n") {
        let w = line.split(separator: " ")
        if w.first == "element", w.count == 3, w[1] == "vertex" { p.n = Int(w[2])! }
        if w.first == "property", w.count == 3 { p.props.append((String(w[1]), String(w[2]))) }
    }
    return p
}
func size(_ t: String) -> Int { ["float": 4, "float32": 4, "uchar": 1, "uint8": 1, "double": 8, "int": 4, "uint": 4][t] ?? 4 }

func columns(_ p: PLY, _ names: [String]) -> [[Float]] {
    var off: [String: Int] = [:]; var o = 0
    for (t, n) in p.props { off[n] = o; o += size(t) }
    let stride = o
    var out = names.map { _ in [Float](repeating: 0, count: p.n) }
    p.data.withUnsafeBytes { raw in
        for i in 0..<p.n {
            let base = p.offset + i * stride
            for (k, name) in names.enumerated() {
                guard let po = off[name] else { continue }
                out[k][i] = raw.loadUnaligned(fromByteOffset: base + po, as: Float.self)
            }
        }
    }
    return out
}

let a = CommandLine.arguments
guard a.count >= 3 else { print("usage: surface-fit <seed.ply> <splats.ply> [voxel]"); exit(2) }
let vox = a.count > 3 ? Float(a[3])! : 0.03
func key(_ x: Float, _ y: Float, _ z: Float) -> Int64 {
    (Int64((x / vox).rounded(.down)) & 0x1FFFFF) | (Int64((y / vox).rounded(.down)) & 0x1FFFFF) << 21 | (Int64((z / vox).rounded(.down)) & 0x1FFFFF) << 42
}
let seed = readPLY(a[1]); let sc = columns(seed, ["x", "y", "z"])
var occ = Set<Int64>(); occ.reserveCapacity(seed.n)
for i in 0..<seed.n { occ.insert(key(sc[0][i], sc[1][i], sc[2][i])) }
let sp = readPLY(a[2]); let c = columns(sp, ["x", "y", "z", "opacity"])
var n = 0, off = 0; var w = 0.0, wOff = 0.0
for i in 0..<sp.n {
    let op = 1 / (1 + exp(-c[3][i]))
    if op < 0.3 { continue }
    n += 1; w += Double(op)
    var hit = false
    outer: for dx in -1...1 { for dy in -1...1 { for dz in -1...1 {
        if occ.contains(key(c[0][i] + Float(dx) * vox, c[1][i] + Float(dy) * vox, c[2][i] + Float(dz) * vox)) { hit = true; break outer }
    } } }
    if !hit { off += 1; wOff += Double(op) }
}
print(String(format: "%@: opaque splats %d, off-surface %.1f%% (opacity-weighted %.1f%%)",
             (a[2] as NSString).pathComponents.suffix(2).joined(separator: "/"), n, 100 * Double(off) / Double(max(n, 1)), 100 * wOff / max(w, 1e-9)))
