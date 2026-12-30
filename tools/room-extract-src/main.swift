// CLI: room-extract <seed.ply> <room.json>   (build: see tools/build-room-extract.sh)
import Foundation
let a = CommandLine.arguments
guard a.count >= 3 else { print("usage: room-extract <seed.ply> <room.json>"); exit(2) }
let t0 = Date()
let pts = RoomExtract.points(ply: URL(fileURLWithPath: a[1]))
guard let room = RoomExtract.run(pts) else { print("no room found (\(pts.count) points)"); exit(1) }
let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
try enc.encode(room).write(to: URL(fileURLWithPath: a[2]))
print(String(format: "points %d, floor y %.2f, ceiling %@, height %@, floor %.1f m², walls %d (longest %.2f m), %.2fs",
             pts.count, room.floorY, room.ceilingY.map { String(format: "%.2f", $0) } ?? "—",
             room.height.map { String(format: "%.2f m", $0) } ?? "—", room.floorArea, room.walls.count,
             room.walls.first?.length ?? 0, Date().timeIntervalSince(t0)))

// optional top view: room-extract <seed> <room.json> <top.svg>
if a.count > 3 {
    let xs = pts.map(\.x), zs = pts.map(\.z)
    let x0 = xs.min()!, z0 = zs.min()!, sc: Float = 100, W = (xs.max()! - x0) * sc, H = (zs.max()! - z0) * sc
    var svg = "<svg xmlns='http://www.w3.org/2000/svg' width='\(Int(W))' height='\(Int(H))' style='background:#fff'>"
    for (i, p) in pts.enumerated() where i % 8 == 0 && p.y > room.floorY + 0.3 {
        svg += "<circle cx='\((p.x - x0) * sc)' cy='\((p.z - z0) * sc)' r='0.8' fill='#9aa'/>"
    }
    for w in room.walls {
        svg += "<line x1='\((w.a[0] - x0) * sc)' y1='\((w.a[1] - z0) * sc)' x2='\((w.b[0] - x0) * sc)' y2='\((w.b[1] - z0) * sc)' stroke='#e11' stroke-width='4'/>"
        svg += "<text x='\(((w.a[0] + w.b[0]) / 2 - x0) * sc)' y='\(((w.a[1] + w.b[1]) / 2 - z0) * sc)' font-size='22' fill='#05c'>\(String(format: "%.2f", w.length))</text>"
    }
    try (svg + "</svg>").write(toFile: a[3], atomically: true, encoding: .utf8)
}
