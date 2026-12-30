// Blue Splat Lab — live capture HUD on top of RoomPlan's own view (which stays untouched).
// Detected walls / doors / windows / furniture slide in as cards with their size and a haptic tick;
// animated counters; a coverage ring that beats with every kept frame; a Mac upload pulse; and a
// room summary when Stop builds the final model. Room updates reach us through RoomSessionProxy,
// which forwards every RoomPlan callback to the view's own delegate first.
import SwiftUI
import RoomPlan
import UIKit
import simd

struct LiveItem: Identifiable, Equatable {
    let id = UUID()
    let icon: String
    let title: String
    let detail: String
    let color: Color
}

struct RoomCounts: Equatable { var walls = 0, doors = 0, windows = 0, objects = 0 }

/// Sits between RoomCaptureSession and its original delegate (RoomCaptureView): forwards first, then tells us.
final class RoomSessionProxy: RoomCaptureSessionDelegate {
    weak var inner: RoomCaptureSessionDelegate?
    let onRoom: (CapturedRoom) -> Void
    init(inner: RoomCaptureSessionDelegate?, onRoom: @escaping (CapturedRoom) -> Void) { self.inner = inner; self.onRoom = onRoom }

    func captureSession(_ s: RoomCaptureSession, didUpdate room: CapturedRoom) { inner?.captureSession(s, didUpdate: room); onRoom(room) }
    func captureSession(_ s: RoomCaptureSession, didAdd room: CapturedRoom) { inner?.captureSession(s, didAdd: room); onRoom(room) }
    func captureSession(_ s: RoomCaptureSession, didChange room: CapturedRoom) { inner?.captureSession(s, didChange: room); onRoom(room) }
    func captureSession(_ s: RoomCaptureSession, didRemove room: CapturedRoom) { inner?.captureSession(s, didRemove: room) }
    func captureSession(_ s: RoomCaptureSession, didProvide instruction: RoomCaptureSession.Instruction) { inner?.captureSession(s, didProvide: instruction) }
    func captureSession(_ s: RoomCaptureSession, didStartWith configuration: RoomCaptureSession.Configuration) { inner?.captureSession(s, didStartWith: configuration) }
    func captureSession(_ s: RoomCaptureSession, didEndWith data: CapturedRoomData, error: Error?) { inner?.captureSession(s, didEndWith: data, error: error) }
}

/// Turns RoomPlan updates into new-item cards and counts (main thread).
final class RoomFeed: ObservableObject {
    @Published var items: [LiveItem] = []
    @Published var counts = RoomCounts()
    @Published var summary: String?
    private var seen: Set<UUID> = []
    private var lastCard = Date.distantPast
    private let light = UIImpactFeedbackGenerator(style: .light), medium = UIImpactFeedbackGenerator(style: .medium)
    private let soft = UISelectionFeedbackGenerator()

    func update(_ r: CapturedRoom) {
        DispatchQueue.main.async { [self] in
            withAnimation(.spring(response: 0.35, dampingFraction: 0.8)) {
                counts = RoomCounts(walls: r.walls.count, doors: r.doors.count, windows: r.windows.count, objects: r.objects.count)
            }
            for (i, w) in r.walls.enumerated() where seen.insert(w.identifier).inserted {
                push(LiveItem(icon: "rectangle.portrait.fill", title: "Wall \(i + 1)", detail: String(format: "%.2f m × %.2f m", w.dimensions.x, w.dimensions.y), color: .cyan), light)
            }
            for d in r.doors where seen.insert(d.identifier).inserted {
                push(LiveItem(icon: "door.left.hand.open", title: "Door", detail: String(format: "%.2f × %.2f m", d.dimensions.x, d.dimensions.y), color: .orange), medium)
            }
            for w in r.windows where seen.insert(w.identifier).inserted {
                push(LiveItem(icon: "window.vertical.closed", title: "Window", detail: String(format: "%.2f × %.2f m", w.dimensions.x, w.dimensions.y), color: .mint), medium)
            }
            for o in r.openings where seen.insert(o.identifier).inserted {
                push(LiveItem(icon: "rectangle.dashed", title: "Opening", detail: String(format: "%.2f m wide", o.dimensions.x), color: .purple), light)
            }
            for o in r.objects where seen.insert(o.identifier).inserted {
                let name = "\(o.category)".replacingOccurrences(of: "([a-z])([A-Z])", with: "$1 $2", options: .regularExpression).capitalized
                push(LiveItem(icon: "cube.fill", title: name, detail: String(format: "%.2f × %.2f × %.2f m", o.dimensions.x, o.dimensions.z, o.dimensions.y), color: .white), soft)
            }
        }
    }

    private func push(_ item: LiveItem, _ haptic: UIFeedbackGenerator) {
        // stagger bursts so each card is seen
        let delay = max(0, lastCard.timeIntervalSinceNow + 0.35)
        lastCard = Date().addingTimeInterval(delay)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [self] in
            (haptic as? UIImpactFeedbackGenerator)?.impactOccurred()
            (haptic as? UISelectionFeedbackGenerator)?.selectionChanged()
            withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) {
                items.append(item)
                if items.count > 4 { items.removeFirst() }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + 2.8) { [self] in
                withAnimation(.easeOut(duration: 0.4)) { items.removeAll { $0.id == item.id } }
            }
        }
    }

    func finished(_ m: RoomModel?) {
        guard let m else { return }
        let walls = m.walls.filter { ($0.kind ?? "wall") == "wall" }.count
        var s = "\(walls) walls"
        if let h = m.height { s += String(format: " · ceiling %.2f m", h) }
        if m.floorArea > 0 { s += String(format: " · %.1f m²", m.floorArea) }
        DispatchQueue.main.async { withAnimation(.spring(response: 0.5, dampingFraction: 0.7)) { self.summary = s } }
    }
}

struct FeedCard: View {
    let item: LiveItem
    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: item.icon).font(.system(size: 18, weight: .bold)).foregroundStyle(item.color)
                .frame(width: 36, height: 36)
                .background(item.color.opacity(0.18), in: Circle())
                .shadow(color: item.color.opacity(0.9), radius: 8)
            VStack(alignment: .leading, spacing: 1) {
                Text(item.title).font(.subheadline.bold())
                Text(item.detail).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 8).padding(.horizontal, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(item.color.opacity(0.55), lineWidth: 1.2))
        .shadow(color: .black.opacity(0.25), radius: 6, y: 3)
    }
}

struct CountPill: View {
    let icon: String, value: Int, color: Color
    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: icon).font(.caption.bold())
            Text("\(value)").font(.subheadline.bold().monospacedDigit()).contentTransition(.numericText(value: Double(value)))
        }
        .foregroundStyle(value > 0 ? color : .secondary)
        .padding(.horizontal, 10).padding(.vertical, 6)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().stroke(color.opacity(value > 0 ? 0.6 : 0.15), lineWidth: 1))
        .scaleEffect(value > 0 ? 1 : 0.96)
    }
}

/// Coverage ring: kept frames toward the target, beats on every new frame.
struct CoverageRing: View {
    let kept: Int, target: Int
    @State private var beat = false
    var body: some View {
        let p = min(1, Double(kept) / Double(target))
        ZStack {
            Circle().stroke(.white.opacity(0.12), lineWidth: 7)
            Circle().trim(from: 0, to: p)
                .stroke(AngularGradient(colors: [.blue, .cyan, .mint, .green], center: .center), style: StrokeStyle(lineWidth: 7, lineCap: .round))
                .rotationEffect(.degrees(-90))
                .shadow(color: .cyan.opacity(0.8), radius: beat ? 9 : 3)
            VStack(spacing: 0) {
                Text("\(kept)").font(.headline.monospacedDigit()).contentTransition(.numericText(value: Double(kept)))
                Text("/\(target)").font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(width: 64, height: 64)
        .scaleEffect(beat ? 1.07 : 1)
        .onChange(of: kept) { _, _ in
            withAnimation(.spring(response: 0.18, dampingFraction: 0.5)) { beat = true }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { withAnimation(.easeOut(duration: 0.3)) { beat = false } }
        }
        .animation(.spring(response: 0.4, dampingFraction: 0.8), value: p)
    }
}

/// Pulsing dot while frames go to the Mac.
struct MacPulse: View {
    let text: String
    @State private var on = false
    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(.green).frame(width: 8, height: 8)
                .shadow(color: .green, radius: on ? 6 : 1).scaleEffect(on ? 1.3 : 0.8)
            Text(text).font(.caption2.monospacedDigit()).lineLimit(1)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(.ultraThinMaterial, in: Capsule())
        .onAppear { withAnimation(.easeInOut(duration: 0.8).repeatForever(autoreverses: true)) { on = true } }
    }
}


/// Plan-view coverage map: walls coloured by how many kept frames faced them, the phone as an arrow.
/// Red = barely seen, orange = some, green = well covered; dashed orange = the quality gate asked to recapture it.
struct CoverageMap: View {
    let walls: [MapWall]
    let cam: SIMD2<Float>
    let yaw: Float
    var body: some View {
        Canvas { ctx, size in
            guard !walls.isEmpty else { return }
            var lo = cam, hi = cam
            for w in walls { lo = simd_min(lo, simd_min(w.a, w.b)); hi = simd_max(hi, simd_max(w.a, w.b)) }
            let span = max(hi.x - lo.x, hi.y - lo.y, 1), pad: CGFloat = 10
            let k = (min(size.width, size.height) - 2 * pad) / CGFloat(span)
            let mid = (lo + hi) / 2
            func pt(_ p: SIMD2<Float>) -> CGPoint {
                CGPoint(x: size.width / 2 + CGFloat(p.x - mid.x) * k, y: size.height / 2 + CGFloat(p.y - mid.y) * k)
            }
            for w in walls {
                var path = Path(); path.move(to: pt(w.a)); path.addLine(to: pt(w.b))
                let col: Color = w.views >= 15 ? .green : w.views >= 6 ? .orange : .red
                ctx.stroke(path, with: .color(col.opacity(0.35)), style: StrokeStyle(lineWidth: 9, lineCap: .round))
                ctx.stroke(path, with: .color(col), style: StrokeStyle(lineWidth: 3.5, lineCap: .round))
                if w.weak { ctx.stroke(path, with: .color(.orange), style: StrokeStyle(lineWidth: 1.5, dash: [4, 3])) }
            }
            // phone: dot + view wedge
            let c = pt(cam), r: CGFloat = 16
            var wedge = Path()
            wedge.move(to: c)
            wedge.addArc(center: c, radius: r, startAngle: .radians(Double(yaw) - 0.5), endAngle: .radians(Double(yaw) + 0.5), clockwise: false)
            wedge.closeSubpath()
            ctx.fill(wedge, with: .color(.cyan.opacity(0.45)))
            ctx.fill(Path(ellipseIn: CGRect(x: c.x - 4, y: c.y - 4, width: 8, height: 8)), with: .color(.white))
        }
        .frame(width: 132, height: 132)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 16))
        .overlay(RoundedRectangle(cornerRadius: 16).stroke(.white.opacity(0.15)))
    }
}
