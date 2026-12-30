// Blue Splat — functional room model from the LiDAR seed (ARKit world: metres, +Y up = gravity).
// Idea from wesbos/3d-model-anything (MIT): geometry is measurement evidence; build editable,
// measurable walls first. Here it is automatic, no agent: floor and ceiling from the height
// histogram, wall direction by a Manhattan search, wall planes from histogram peaks, wall
// segments split at gaps. Shared by the app (after Stop) and the Mac CLI (tools/room-extract).
import Foundation
import simd

struct RoomWall: Codable {             // a, b = [x, z]
    var a: [Float]; var b: [Float]; var length: Float
    var kind: String? = nil              // wall | door | window | opening (RoomPlan)
    var bottom: Float? = nil
    var height: Float? = nil
}
struct RoomObject: Codable { var category: String; var footprint: [[Float]]; var bottom: Float; var height: Float }
struct RoomModel: Codable {
    var floorY: Float
    var ceilingY: Float?
    var height: Float?
    var floorArea: Float          // m², occupied 10 cm cells at floor level
    var angle: Float              // wall direction (radians) in the XZ plane
    var walls: [RoomWall]
    var points: Int
    var version = 1
    var source: String? = "lidar"
    var objects: [RoomObject]? = nil
}

enum RoomExtract {
    static func run(_ pts: [SIMD3<Float>]) -> RoomModel? {
        guard pts.count > 2000 else { return nil }
        // 1. floor / ceiling: 2 cm height histogram; floor = strongest peak in the lowest 35 %,
        //    ceiling = strongest peak in the highest 35 % (only if it is a real surface).
        let ys = pts.map(\.y)
        let lo = ys.min()!, hi = ys.max()!, bin: Float = 0.02
        let nb = max(1, Int((hi - lo) / bin) + 1)
        var hist = [Int](repeating: 0, count: nb)
        for y in ys { hist[min(nb - 1, Int((y - lo) / bin))] += 1 }
        func peak(_ r: Range<Int>) -> (Int, Int) { var best = (r.lowerBound, -1); for i in r where hist[i] > best.1 { best = (i, hist[i]) }; return best }
        let cut = Int(Double(nb) * 0.35)
        let (fi, _) = peak(0..<max(1, cut))
        let floorY = lo + (Float(fi) + 0.5) * bin
        let (ci, cc) = peak(max(0, nb - cut)..<nb)
        let ceilingY: Float? = (cc > pts.count / 100 && Float(ci - fi) * bin > 1.8) ? lo + (Float(ci) + 0.5) * bin : nil
        let top = min(ceilingY ?? (floorY + 2.5), hi) - 0.25   // no ceiling seen: assume a standard storey

        // 2. wall band: points well above the floor and below the ceiling
        let bandAll = pts.filter { $0.y > floorY + 0.3 && $0.y < top }
        guard bandAll.count > 1000 else { return nil }
        // wall columns: 5 cm floor cells with LiDAR points over >= 60 % of the band height
        // (10 cm slices). Cabinets, tables and stair risers fill only part of the height.
        let slices = max(1, min(63, Int((top - floorY - 0.3) / 0.1)))
        func cell(_ p: SIMD3<Float>) -> Int64 { Int64((p.x / 0.05).rounded(.down)) << 32 | (Int64((p.z / 0.05).rounded(.down)) & 0xffffffff) }
        var fill: [Int64: UInt64] = [:]
        for p in bandAll { fill[cell(p), default: 0] |= 1 << UInt64(min(slices - 1, Int((p.y - floorY - 0.3) / 0.1))) }
        let need = max(3, Int(Double(slices) * 0.6))
        let band = bandAll.filter { (fill[cell($0)]?.nonzeroBitCount ?? 0) >= need }
        guard band.count > 500 else { return nil }
        let stepB = max(1, band.count / 60_000)
        let sample = stride(from: 0, to: band.count, by: stepB).map { band[$0] }

        // 3. Manhattan direction: rotation whose x/z histograms are sharpest
        func sharpness(_ th: Float) -> Double {
            let c = cos(th), s = sin(th), b: Float = 0.03
            var hx: [Int: Int] = [:], hz: [Int: Int] = [:]
            for p in sample {
                hx[Int(((c * p.x + s * p.z) / b).rounded(.down)), default: 0] += 1
                hz[Int(((-s * p.x + c * p.z) / b).rounded(.down)), default: 0] += 1
            }
            return hx.values.reduce(0.0) { $0 + Double($1 * $1) } + hz.values.reduce(0.0) { $0 + Double($1 * $1) }
        }
        var bestTh: Float = 0, bestS = -1.0
        for k in 0..<90 { let th = Float(k) * .pi / 180; let s = sharpness(th); if s > bestS { bestS = s; bestTh = th } }
        for k in -10...10 { let th = bestTh + Float(k) * 0.1 * .pi / 180; let s = sharpness(th); if s > bestS { bestS = s; bestTh = th } }
        let c = cos(bestTh), s = sin(bestTh)
        let rot = band.map { SIMD3<Float>(c * $0.x + s * $0.z, -s * $0.x + c * $0.z, $0.y) }   // (u, v, y)
        let minSpan = min(1.3, (top - floorY - 0.3) * 0.6)   // a wall covers most of the band height

        // 4. wall planes = peaks of the u and v histograms (2 cm), then segments along the other axis
        var walls: [RoomWall] = []
        func planes(_ coord: (SIMD3<Float>) -> Float, _ along: (SIMD3<Float>) -> Float, _ toWorld: (Float, Float) -> [Float]) {
            let b: Float = 0.02
            var h: [Int: Int] = [:]
            for p in rot { h[Int((coord(p) / b).rounded(.down)), default: 0] += 1 }
            let minCount = max(60, rot.count / 300)
            let keys = h.keys.sorted()
            var peaks: [Int] = []
            for k in keys {
                let v = h[k]!
                guard v >= minCount else { continue }
                let isMax = (-7...7).allSatisfy { d in d == 0 || (h[k + d] ?? 0) <= v }
                if isMax, peaks.last.map({ k - $0 > 7 }) ?? true { peaks.append(k) }
            }
            for k in peaks {
                let at = (Float(k) + 0.5) * b
                let onPlane = rot.filter { abs(coord($0) - at) < 0.04 }.sorted { along($0) < along($1) }
                guard onPlane.count > 100 else { continue }
                var seg: [SIMD3<Float>] = [onPlane[0]]
                func close() {
                    guard let f = seg.first, let l = seg.last else { return }
                    let start = along(f), end = along(l), len = end - start
                    let ys = seg.map(\.z).sorted()
                    let span = ys[Int(Float(ys.count - 1) * 0.95)] - ys[Int(Float(ys.count - 1) * 0.05)]
                    // keep real walls: long, dense, and tall (cabinet fronts and stair risers are short)
                    if len >= 0.4, Float(seg.count) / len > 60, span >= minSpan * 0.8 {
                        walls.append(RoomWall(a: toWorld(at, start), b: toWorld(at, end), length: len))
                    }
                }
                for p in onPlane.dropFirst() {
                    if along(p) - along(seg.last!) > 0.35 { close(); seg = [] }
                    seg.append(p)
                }
                close()
            }
        }
        // (u, v) -> world: x = c*u - s*v, z = s*u + c*v
        planes({ $0.x }, { $0.y }) { u, v in [c * u - s * v, s * u + c * v] }
        planes({ $0.y }, { $0.x }) { v, u in [c * u - s * v, s * u + c * v] }

        // 5. floor area from occupied 10 cm cells near the floor
        var cells = Set<Int64>()
        for p in pts where abs(p.y - floorY) < 0.05 {
            cells.insert(Int64((p.x / 0.1).rounded(.down)) << 32 | (Int64((p.z / 0.1).rounded(.down)) & 0xffffffff))
        }
        return RoomModel(floorY: floorY, ceilingY: ceilingY, height: ceilingY.map { $0 - floorY },
                         floorArea: Float(cells.count) * 0.01, angle: bestTh,
                         walls: walls.sorted { $0.length > $1.length }, points: pts.count)
    }

    /// Reads x, y, z (float) from a binary little-endian PLY such as the LiDAR seed.
    static func points(ply url: URL) -> [SIMD3<Float>] {
        guard let d = try? Data(contentsOf: url), let r = d.range(of: Data("end_header\n".utf8)) else { return [] }
        var n = 0, stride = 0, off: [String: Int] = [:]
        for line in String(decoding: d[..<r.upperBound], as: UTF8.self).split(separator: "\n") {
            let w = line.split(separator: " ")
            if w.first == "element", w.count == 3, w[1] == "vertex" { n = Int(w[2]) ?? 0 }
            if w.first == "property", w.count == 3 { off[String(w[2])] = stride; stride += (w[1] == "uchar" || w[1] == "uint8") ? 1 : 4 }
        }
        guard let ox = off["x"], let oy = off["y"], let oz = off["z"], stride > 0 else { return [] }
        let base = r.upperBound
        return d.withUnsafeBytes { raw in
            (0..<n).map { i in
                let b = base + i * stride
                return SIMD3(raw.loadUnaligned(fromByteOffset: b + ox, as: Float.self),
                             raw.loadUnaligned(fromByteOffset: b + oy, as: Float.self),
                             raw.loadUnaligned(fromByteOffset: b + oz, as: Float.self))
            }
        }
    }
}
