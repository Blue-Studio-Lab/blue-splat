// Blue Splat Lab — in-app capture: ARKit poses + full-res frames + LiDAR depth -> Brush dataset.
// Writes Documents/<cap-…>/ = images/*.jpg, depth/*.f16, init.ply (3 cm LiDAR seed),
// transforms.json (+ transforms_val.json, 1 in 10).
// ARKit camera +X right, +Y up, looks -Z; images in sensor orientation.
// Quality choices: exposure + white balance locked while recording, keyframes only when the phone
// moved enough and slowly enough (no motion blur), at most 3 frames in flight.
import SwiftUI
import ARKit
import SceneKit
import CoreImage
import simd
import RoomPlan
import Combine

final class Capture: NSObject, ObservableObject, RoomCaptureViewDelegate {
    @Published var recording = false
    @Published var saving = false
    @Published var kept = 0
    @Published var voxels = 0
    @Published var hint = "Point at the room, then Start"
    @Published var locked = false
    let feed = RoomFeed()
    private var roomProxy: RoomSessionProxy?
    /// Recapture: add frames to an existing capture after ARKit relocalizes on its saved world map.
    let appendTo: URL?
    @Published var relocalized = true
    @Published var seedReady = true
    @Published var refineBlocked: String?          // refine cannot continue safely (map or files unreadable)
    private var sawRelocalizing = false
    private var mapLoaded = false
    private var baseIndex = 0
    private var feedSink: AnyCancellable?
    /// Plan-view coverage: walls (RoomPlan live, or room.json when refining) and the views each one got.
    @Published var mapWalls: [MapWall] = []
    @Published var camXZ = SIMD2<Float>(0, 0)
    @Published var camYaw: Float = 0
    private var lastMapTick: TimeInterval = 0

    let session = ARSession()
    /// RoomPlan (walls, doors, windows, furniture) runs on the same ARSession as our frames.
    let useRoomPlan: Bool
    private(set) var roomView: RoomCaptureView?
    private var roomWait: ((CapturedRoom?) -> Void)?
    private var link: CADisplayLink?
    private var lastTs: TimeInterval = -1
    private var running = false

    init(appendTo: URL? = nil) {
        self.appendTo = appendTo
        self.useRoomPlan = appendTo == nil && RoomCaptureSession.isSupported
        super.init()
        feedSink = feed.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }   // HUD redraws on feed changes
        if let appendTo {
            relocalized = false
            seedReady = false
            hint = "Point at an area you already scanned…"
            loadMapWalls(appendTo)
        }
    }
    required init?(coder: NSCoder) { appendTo = nil; useRoomPlan = RoomCaptureSession.isSupported; super.init() }   // RoomCaptureViewDelegate requires NSCoding
    func encode(with coder: NSCoder) {}
    static let maxFrames = 900
    static let voxel = 0.03

    private let q = DispatchQueue(label: "bluesplat.capture", qos: .userInitiated)
    private let ci = CIContext(options: [.cacheIntermediates: false])
    private var dir: URL!
    private var name = ""
    var capName: String { name }
    private var inflight = 0
    private var lastKept: simd_float4x4?
    private var lastKeptTime: TimeInterval = 0
    private var prev: (simd_float4x4, TimeInterval)?
    // touched only on q
    private var frames: [[String: Any]] = []
    private struct Acc { var x = 0.0, y = 0.0, z = 0.0, r = 0.0, g = 0.0, b = 0.0, n = 0 }
    private var grid: [Int64: Acc] = [:]

    func makeRoomView() -> RoomCaptureView {
        let v = RoomCaptureView(frame: .zero, arSession: session)
        v.delegate = self
        roomView = v
        return v
    }

    func run() {
        guard !running else { return }
        running = true
        if useRoomPlan, let v = roomView {
            var cfg = RoomCaptureSession.Configuration()
            cfg.isCoachingEnabled = true
            // live HUD: forward RoomPlan's callbacks to the view's own delegate, then to our feed
            if roomProxy == nil {
                let p = RoomSessionProxy(inner: v.captureSession.delegate) { [weak self] room in
                    self?.feed.update(room)
                    DispatchQueue.main.async { self?.updateMapWalls(room) }
                }
                v.captureSession.delegate = p
                roomProxy = p
            }
            v.captureSession.run(configuration: cfg)
        } else {
            let c = ARWorldTrackingConfiguration()
            if ARWorldTrackingConfiguration.supportsFrameSemantics(.sceneDepth) { c.frameSemantics = [.sceneDepth] }
            c.isAutoFocusEnabled = true
            if let appendTo {
                guard let d = try? Data(contentsOf: appendTo.appendingPathComponent("worldmap.arworldmap")),
                      let map = try? NSKeyedUnarchiver.unarchivedObject(ofClass: ARWorldMap.self, from: d) else {
                    refineBlocked = "The saved scan map can't be read, so new photos would not line up. This capture can't be refined."
                    hint = refineBlocked!; running = false
                    return
                }
                c.initialWorldMap = map
                mapLoaded = true
                // the earlier LiDAR seed loads in the background while ARKit relocalizes
                q.async { [self] in
                    grid = [:]
                    let n = loadSeed(appendTo.appendingPathComponent("init.ply"))
                    let hasSeed = FileManager.default.fileExists(atPath: appendTo.appendingPathComponent("init.ply").path)
                    DispatchQueue.main.async {
                        if hasSeed && n == 0 { self.refineBlocked = "The earlier LiDAR points can't be read. This capture can't be refined safely."; self.hint = self.refineBlocked! }
                        else { self.seedReady = true }
                    }
                }
            }
            session.run(c, options: [.resetTracking, .removeExistingAnchors])
        }
        // Frames are pulled from the shared session (RoomPlan owns its delegate).
        if link == nil {
            let l = CADisplayLink(target: self, selector: #selector(tick))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
            l.add(to: .main, forMode: .common)
            link = l
        }
    }

    @objc private func tick() {
        guard let f = session.currentFrame, f.timestamp != lastTs else { return }
        lastTs = f.timestamp
        handle(f)
    }

    func pause() {
        link?.invalidate(); link = nil
        if running, let v = roomView { v.captureSession.stop() } else { session.pause() }
        running = false
    }

    // RoomCaptureViewDelegate: after stop, RoomPlan builds the final room, shows it, hands it to us.
    func captureView(shouldPresent roomDataForProcessing: CapturedRoomData, error: Error?) -> Bool { true }
    func captureView(didPresent processedResult: CapturedRoom, error: Error?) { deliverRoom(error == nil ? processedResult : nil) }
    private func deliverRoom(_ r: CapturedRoom?) { guard let w = roomWait else { return }; roomWait = nil; w(r) }

    private func lockCamera(_ on: Bool) {
        guard let dev = ARWorldTrackingConfiguration.configurableCaptureDeviceForPrimaryCamera,
              (try? dev.lockForConfiguration()) != nil else { return }
        if on {
            if dev.isExposureModeSupported(.locked) { dev.exposureMode = .locked }
            if dev.isWhiteBalanceModeSupported(.locked) { dev.whiteBalanceMode = .locked }
        } else {
            if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
            if dev.isWhiteBalanceModeSupported(.continuousAutoWhiteBalance) { dev.whiteBalanceMode = .continuousAutoWhiteBalance }
        }
        dev.unlockForConfiguration()
        locked = on
    }

    func start() {
        guard relocalized, seedReady, refineBlocked == nil else { return }
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        if let appendTo {
            dir = appendTo; name = appendTo.lastPathComponent
            // continue numbering after the existing frames; keep the existing LiDAR seed in the grid
            let imgs = (try? FileManager.default.contentsOfDirectory(atPath: appendTo.appendingPathComponent("images").path)) ?? []
            baseIndex = (imgs.compactMap { Int($0.prefix(5)) }.max() ?? -1) + 1
            q.sync { frames = [] }   // the earlier seed is already in the grid (loaded while relocalizing)
        } else {
            let fmt = DateFormatter(); fmt.dateFormat = "yyyyMMdd-HHmm"
            name = "cap-" + fmt.string(from: Date())
            dir = docs.appendingPathComponent(name)
            baseIndex = 0
            q.sync { frames = []; grid = [:] }
        }
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("images"), withIntermediateDirectories: true)
        try? FileManager.default.createDirectory(at: dir.appendingPathComponent("depth"), withIntermediateDirectories: true)
        kept = 0; voxels = 0; lastKept = nil; lastKeptTime = 0
        lockCamera(true)
        recording = true
        hint = "Walk slowly, keep the phone steady"
    }

    /// Stops recording and writes the dataset; `done` gets its folder (nil if too few frames).
    func stop(done: @escaping (URL?) -> Void) {
        guard recording else { return }
        recording = false; saving = true; hint = "Saving…"
        lockCamera(false)
        link?.invalidate(); link = nil
        let dir = self.dir!
        let write: (CapturedRoom?) -> Void = { [self] room in
            q.async { [self] in
                let ok = frames.count >= (appendTo == nil ? 20 : 5)
                if ok {
                    writeDataset(dir)
                    if refineWriteFailed {
                        DispatchQueue.main.async { self.saving = false; self.hint = "Earlier capture files are unreadable — nothing was changed" }
                        return
                    }
                    if appendTo == nil { writeRoom(room, dir) }   // a refine keeps the RoomPlan room of the first pass
                    // frames are already on their way; add the dataset files and let the Mac start
                    let cap = dir.lastPathComponent
                    let extra = MacLink.files(dir).filter { !$0.1.hasPrefix("images/") && !$0.1.hasPrefix("depth/") }
                    MacLink.shared.forget(cap: cap, remotes: extra.map { $0.1 })
                    for (local, remote, z) in extra { MacLink.shared.enqueue(cap: cap, local: local, remote: remote, deflate: z) }
                    MacLink.shared.finish(cap: cap)
                }
                DispatchQueue.main.async { self.saving = false; done(ok ? dir : nil) }
            }
        }
        // runs once the world map is saved (or after the timeout)
        func finishStop() {
            if running, let v = roomView {
                hint = "Saving… building the room model"
                roomWait = write
                v.captureSession.stop()
                running = false
                DispatchQueue.main.asyncAfter(deadline: .now() + 20) { [weak self] in self?.deliverRoom(nil) }   // never hang
            } else {
                running = false
                session.pause(); write(nil)
            }
        }
        // save the ARKit world map first (a later Refine relocalizes on it), then stop
        var proceeded = false
        func proceed() { if !proceeded { proceeded = true; finishStop() } }
        session.getCurrentWorldMap { map, _ in
            if let map, let d = try? NSKeyedArchiver.archivedData(withRootObject: map, requiringSecureCoding: true) {
                try? d.write(to: dir.appendingPathComponent("worldmap.arworldmap"), options: .atomic)
            }
            DispatchQueue.main.async { proceed() }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { proceed() }   // never hang on the map
    }

    /// room.json for the viewer: RoomPlan when it found walls, else our LiDAR extractor.
    private func writeRoom(_ room: CapturedRoom?, _ dir: URL) {
        var model: RoomModel?
        if let room, !room.walls.isEmpty {
            if let d = try? JSONEncoder().encode(room) { try? d.write(to: dir.appendingPathComponent("roomplan.json")) }
            try? room.export(to: dir.appendingPathComponent("structure.usdz"), exportOptions: .parametric)
            model = RoomModel.from(room)
        }
        if model == nil { model = RoomExtract.run(RoomExtract.points(ply: dir.appendingPathComponent("init.ply"))) }
        if let m = model, let d = try? JSONEncoder().encode(m) { try? d.write(to: dir.appendingPathComponent("room.json")) }
        feed.finished(model)
    }

    // MARK: keyframes

    private static func angle(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        let ra = simd_float3x3(columns: (simd_make_float3(a.columns.0), simd_make_float3(a.columns.1), simd_make_float3(a.columns.2)))
        let rb = simd_float3x3(columns: (simd_make_float3(b.columns.0), simd_make_float3(b.columns.1), simd_make_float3(b.columns.2)))
        let r = ra.transpose * rb
        return acos(max(-1, min(1, (r[0][0] + r[1][1] + r[2][2] - 1) / 2)))
    }

    private static func dist(_ a: simd_float4x4, _ b: simd_float4x4) -> Float {
        simd_distance(simd_make_float3(a.columns.3), simd_make_float3(b.columns.3))
    }

    private func handle(_ frame: ARFrame) {
        let pose = frame.camera.transform, t = frame.timestamp
        defer { prev = (pose, t) }
        if t - lastMapTick > 0.1 {   // plan-view position for the coverage map, 10 Hz
            lastMapTick = t
            camXZ = SIMD2(pose.columns.3.x, pose.columns.3.z)
            camYaw = atan2(-pose.columns.2.z, -pose.columns.2.x)
        }
        if !relocalized {
            guard refineBlocked == nil, mapLoaded else { return }
            switch frame.camera.trackingState {
            case .limited(.relocalizing): sawRelocalizing = true; hint = "Point at an area you already scanned…"
            case .normal where sawRelocalizing: relocalized = true; hint = "Found your earlier scan. Tap Start"
            default: hint = "Point at an area you already scanned…"
            }
            return
        }
        guard recording else { return }
        switch ProcessInfo.processInfo.thermalState {
        case .critical: hint = "Phone too hot — saving now"; stop(done: onAutoStop ?? { _ in }); return
        case .serious: hint = "Phone is hot — finish this area and Stop"
        default: break
        }
        guard case .normal = frame.camera.trackingState else { hint = "Tracking weak — slow down, aim at detail"; return }
        var fast = false
        if let (pp, pt) = prev, t > pt {
            let dt = Float(t - pt)
            fast = Self.angle(pp, pose) / dt > 0.6 || Self.dist(pp, pose) / dt > 0.5
        }
        if fast { hint = "Slower — frames would blur"; return }
        if ProcessInfo.processInfo.thermalState != .serious { hint = locked ? "Good. Cover every wall, floor and ceiling" : "Good" }
        if let lk = lastKept {
            let moved = Self.dist(lk, pose) > 0.07 || Self.angle(lk, pose) > 0.105  // 7 cm or 6°
            if !moved || t - lastKeptTime < 0.15 { return }
        }
        guard inflight < 3 else { return }
        let depth = frame.sceneDepth ?? frame.smoothedSceneDepth
        inflight += 1
        lastKept = pose; lastKeptTime = t
        let idx = baseIndex + kept; kept += 1
        countCoverage(pose)
        let img = frame.capturedImage, K = frame.camera.intrinsics, res = frame.camera.imageResolution
        let dmap = depth?.depthMap, cmap = depth?.confidenceMap
        q.async { [self] in
            process(idx: idx, img: img, K: K, res: res, pose: pose, dmap: dmap, cmap: cmap)
            DispatchQueue.main.async {
                self.inflight -= 1
                self.voxels = self.gridCount
                if self.kept >= Self.maxFrames { self.stop(done: self.onAutoStop ?? { _ in }) }
            }
        }
    }

    var onAutoStop: ((URL?) -> Void)?
    private var refineWriteFailed = false

    /// Refine: seed the voxel grid with the earlier LiDAR points (each counts once). Call on q.
    @discardableResult
    private func loadSeed(_ url: URL) -> Int {
        let vox = Self.voxel
        let pts = loadSeedImpl(url)
        defer { gridCount = grid.count }
        for (x, y, z, r, g, b) in pts {
            let k = Int64((x / vox).rounded(.down)) & 0x1FFFFF | (Int64((y / vox).rounded(.down)) & 0x1FFFFF) << 21
                | (Int64((z / vox).rounded(.down)) & 0x1FFFFF) << 42
            grid[k] = Acc(x: x, y: y, z: z, r: r, g: g, b: b, n: 1)
        }
        return pts.count
    }
    private var gridCount = 0

    // MARK: per-frame work (on q)

    private func process(idx: Int, img: CVPixelBuffer, K: simd_float3x3, res: CGSize, pose: simd_float4x4,
                         dmap: CVPixelBuffer?, cmap: CVPixelBuffer?) {
        let file = String(format: "%05d", idx)
        if let jpg = ci.jpegRepresentation(of: CIImage(cvPixelBuffer: img), colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                           options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92]) {
            try? jpg.write(to: dir.appendingPathComponent("images/\(file).jpg"))
            MacLink.shared.enqueue(cap: name, local: dir.appendingPathComponent("images/\(file).jpg"), remote: "images/\(file).jpg")
        } else { return }

        let W = Double(res.width), H = Double(res.height)
        let fx = Double(K[0][0]), fy = Double(K[1][1]), cx = Double(K[2][0]), cy = Double(K[2][1])
        let rows = (0..<4).map { r in (0..<4).map { c in Double(pose[c][r]) } }
        frames.append(["file_path": "images/\(file).jpg",
                       "transform_matrix": rows, "fl_x": fx, "fl_y": fy, "cx": cx, "cy": cy, "w": Int(W), "h": Int(H)])
        guard let dmap else { return }   // no LiDAR depth this frame: photo + pose only
        frames[frames.count - 1]["depth_path"] = "depth/\(file).f16"

        CVPixelBufferLockBaseAddress(dmap, .readOnly); CVPixelBufferLockBaseAddress(img, .readOnly)
        if let c = cmap { CVPixelBufferLockBaseAddress(c, .readOnly) }
        defer {
            CVPixelBufferUnlockBaseAddress(dmap, .readOnly); CVPixelBufferUnlockBaseAddress(img, .readOnly)
            if let c = cmap { CVPixelBufferUnlockBaseAddress(c, .readOnly) }
        }
        let dw = CVPixelBufferGetWidth(dmap), dh = CVPixelBufferGetHeight(dmap)
        let drow = CVPixelBufferGetBytesPerRow(dmap) / 4
        let dp = CVPixelBufferGetBaseAddress(dmap)!.assumingMemoryBound(to: Float32.self)
        let cp = cmap.map { CVPixelBufferGetBaseAddress($0)!.assumingMemoryBound(to: UInt8.self) }
        let crow = cmap.map { CVPixelBufferGetBytesPerRow($0) } ?? 0

        // depth as Float16, row-major dw x dh, same orientation as the JPEG (for depth supervision later)
        var f16 = [Float16](repeating: 0, count: dw * dh)
        for v in 0..<dh { for u in 0..<dw { f16[v * dw + u] = Float16(dp[v * drow + u]) } }
        f16.withUnsafeBytes { try? Data($0).write(to: dir.appendingPathComponent("depth/\(file).f16")) }
        MacLink.shared.enqueue(cap: name, local: dir.appendingPathComponent("depth/\(file).f16"), remote: "depth/\(file).f16z", deflate: true)
        frames[frames.count - 1]["depth_w"] = dw
        frames[frames.count - 1]["depth_h"] = dh

        // colour from the YCbCr 4:2:0 full-range image (BT.601)
        let yP = CVPixelBufferGetBaseAddressOfPlane(img, 0)!.assumingMemoryBound(to: UInt8.self)
        let cP = CVPixelBufferGetBaseAddressOfPlane(img, 1)!.assumingMemoryBound(to: UInt8.self)
        let yRow = CVPixelBufferGetBytesPerRowOfPlane(img, 0), cRow = CVPixelBufferGetBytesPerRowOfPlane(img, 1)
        let iw = CVPixelBufferGetWidth(img), ih = CVPixelBufferGetHeight(img)
        let sx = Double(dw) / W, sy = Double(dh) / H
        let dfx = fx * sx, dfy = fy * sy, dcx = cx * sx, dcy = cy * sy
        let m = pose, vox = Self.voxel
        for v in 0..<dh {
            for u in 0..<dw {
                let d = Double(dp[v * drow + u])
                if !(d > 0.15 && d < 5.0) { continue }
                if let cp, cp[v * crow + u] < 2 { continue }  // ARConfidenceLevel.high only
                let X = (Double(u) + 0.5 - dcx) / dfx * d, Y = -((Double(v) + 0.5 - dcy) / dfy) * d, Z = -d
                let wx = Double(m[0][0]) * X + Double(m[1][0]) * Y + Double(m[2][0]) * Z + Double(m[3][0])
                let wy = Double(m[0][1]) * X + Double(m[1][1]) * Y + Double(m[2][1]) * Z + Double(m[3][1])
                let wz = Double(m[0][2]) * X + Double(m[1][2]) * Y + Double(m[2][2]) * Z + Double(m[3][2])
                let px = min(iw - 1, Int((Double(u) + 0.5) / sx)), py = min(ih - 1, Int((Double(v) + 0.5) / sy))
                let Yv = Double(yP[py * yRow + px])
                let cix = (py / 2) * cRow + (px / 2) * 2
                let cb = Double(cP[cix]) - 128, cr = Double(cP[cix + 1]) - 128
                let r = Yv + 1.402 * cr, g = Yv - 0.344136 * cb - 0.714136 * cr, b = Yv + 1.772 * cb
                let k = Int64((wx / vox).rounded(.down)) & 0x1FFFFF | (Int64((wy / vox).rounded(.down)) & 0x1FFFFF) << 21
                    | (Int64((wz / vox).rounded(.down)) & 0x1FFFFF) << 42
                var a = grid[k] ?? Acc()
                a.x += wx; a.y += wy; a.z += wz
                a.r += max(0, min(255, r)); a.g += max(0, min(255, g)); a.b += max(0, min(255, b)); a.n += 1
                grid[k] = a
            }
        }
        let n = grid.count
        DispatchQueue.main.async { self.gridCount = n }
    }

    // MARK: dataset (on q)

    private func writeDataset(_ dir: URL) {
        var train: [[String: Any]] = [], val: [[String: Any]] = []
        if appendTo != nil {
            // keep a copy of what this refine replaces (never delete)
            let fm = FileManager.default
            let backup = dir.appendingPathComponent("refine-backup-\(Int(Date().timeIntervalSince1970))")
            try? fm.createDirectory(at: backup, withIntermediateDirectories: true)
            for f in ["transforms.json", "transforms_val.json", "init.ply", "capture.json"] where fm.fileExists(atPath: dir.appendingPathComponent(f).path) {
                try? fm.copyItem(at: dir.appendingPathComponent(f), to: backup.appendingPathComponent(f))
            }
            for (f, into) in [("transforms.json", 0), ("transforms_val.json", 1)] {
                let url = dir.appendingPathComponent(f)
                guard fm.fileExists(atPath: url.path) else { continue }
                guard let d = try? Data(contentsOf: url),
                      let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let fr = j["frames"] as? [[String: Any]] else {
                    refineWriteFailed = true; return   // an earlier frame list is unreadable: write nothing
                }
                if into == 0 { train += fr } else { val += fr }
            }
        }
        var ply = Data("ply\nformat binary_little_endian 1.0\ncomment Blue Splat in-app LiDAR seed, ARKit metres, voxel \(Self.voxel)\nelement vertex \(grid.count)\nproperty float x\nproperty float y\nproperty float z\nproperty uchar red\nproperty uchar green\nproperty uchar blue\nend_header\n".utf8)
        ply.reserveCapacity(ply.count + grid.count * 15)
        for a in grid.values {
            let n = Double(a.n)
            for v in [Float(a.x / n), Float(a.y / n), Float(a.z / n)] { var le = v.bitPattern.littleEndian; withUnsafeBytes(of: &le) { ply.append(contentsOf: $0) } }
            ply.append(UInt8(a.r / n)); ply.append(UInt8(a.g / n)); ply.append(UInt8(a.b / n))
        }
        try? ply.write(to: dir.appendingPathComponent("init.ply"), options: .atomic)
        for f in frames {
            let n = Int(((f["file_path"] as? String ?? "") as NSString).lastPathComponent.prefix(5)) ?? 0
            if n % 10 == 9 { val.append(f) } else { train.append(f) }
        }
        func write(_ fs: [[String: Any]], _ name: String) {
            var o: [String: Any] = ["camera_model": "PERSPECTIVE", "frames": fs]
            if !grid.isEmpty { o["ply_file_path"] = "init.ply" }
            if let d = try? JSONSerialization.data(withJSONObject: o) { try? d.write(to: dir.appendingPathComponent(name), options: .atomic) }
        }
        write(train, "transforms.json")
        if !val.isEmpty { write(val, "transforms_val.json") }
        let meta: [String: Any] = ["source": "Blue Splat Lab capture", "frames": train.count + val.count, "voxels": grid.count, "refined": appendTo != nil,
                                   "voxel_m": Self.voxel, "exposure_locked": true, "created": ISO8601DateFormatter().string(from: Date())]
        if let d = try? JSONSerialization.data(withJSONObject: meta) { try? d.write(to: dir.appendingPathComponent("capture.json")) }
        grid = [:]; frames = []
    }
}

struct RoomPreview: UIViewRepresentable {
    let cap: Capture
    func makeUIView(context: Context) -> RoomCaptureView {
        let v = cap.makeRoomView()
        DispatchQueue.main.async { cap.run() }
        return v
    }
    func updateUIView(_ v: RoomCaptureView, context: Context) {}
}

struct ARPreview: UIViewRepresentable {
    let session: ARSession
    func makeUIView(context: Context) -> ARSCNView {
        let v = ARSCNView(); v.session = session; v.automaticallyUpdatesLighting = false
        v.debugOptions = [.showFeaturePoints]
        return v
    }
    func updateUIView(_ v: ARSCNView, context: Context) {}
}

/// Start / Stop. On Stop the dataset is written and handed back; the caller trains it.
struct CaptureScreen: View {
    @StateObject var cap: Capture
    @ObservedObject var mac = MacLink.shared
    var feed: RoomFeed { cap.feed }
    init(appendTo: URL? = nil, onDataset: @escaping (URL) -> Void) {
        _cap = StateObject(wrappedValue: Capture(appendTo: appendTo))   // autoclosure: built once per screen
        self.onDataset = onDataset
    }
    @Environment(\.dismiss) var dismiss
    let onDataset: (URL) -> Void

    var body: some View {
        ZStack {
            if cap.useRoomPlan { RoomPreview(cap: cap).ignoresSafeArea() } else { ARPreview(session: cap.session).ignoresSafeArea() }
            VStack {
                HStack {
                    Button { cap.pause(); dismiss() } label: { Image(systemName: "xmark").font(.title2.bold()).padding(12) }
                        .background(.ultraThinMaterial, in: Circle()).disabled(cap.recording || cap.saving)
                    Spacer()
                    if cap.useRoomPlan { Label("RoomPlan", systemImage: "square.split.bottomrightquarter").font(.caption.bold()).padding(8).background(.ultraThinMaterial, in: Capsule()) }
                    if cap.locked { Label("AE/WB locked", systemImage: "lock.fill").font(.caption.bold()).padding(8).background(.ultraThinMaterial, in: Capsule()) }
                }.padding()
                // detections slide in from the right; plan-view coverage on the left
                HStack(alignment: .top) {
                    if !cap.mapWalls.isEmpty { CoverageMap(walls: cap.mapWalls, cam: cap.camXZ, yaw: cap.camYaw).transition(.opacity) }
                    Spacer()
                    VStack(alignment: .trailing, spacing: 8) {
                        ForEach(feed.items) { FeedCard(item: $0).transition(.move(edge: .trailing).combined(with: .opacity).combined(with: .scale(scale: 0.85))) }
                    }
                }.padding(.horizontal)
                Spacer()
                if let s = feed.summary {
                    Label(s, systemImage: "checkmark.seal.fill").font(.headline).foregroundStyle(.green)
                        .padding(12).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 14))
                        .transition(.scale.combined(with: .opacity))
                }
                HStack(alignment: .center, spacing: 12) {
                    CoverageRing(kept: cap.kept, target: 400)
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(spacing: 6) {
                            CountPill(icon: "rectangle.portrait.fill", value: feed.counts.walls, color: .cyan)
                            CountPill(icon: "door.left.hand.open", value: feed.counts.doors, color: .orange)
                            CountPill(icon: "window.vertical.closed", value: feed.counts.windows, color: .mint)
                            CountPill(icon: "cube.fill", value: feed.counts.objects, color: .white)
                        }
                        Text(cap.hint).font(.subheadline.weight(.semibold)).lineLimit(2)
                        if cap.appendTo != nil && !cap.mapWalls.isEmpty {
                            Text("Refining: make the red and dashed walls green").font(.caption).foregroundStyle(.orange)
                        }
                        HStack(spacing: 8) {
                            Text("\(cap.voxels / 1000)K LiDAR points").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                            if cap.recording, mac.enabled, let line = mac.lines[cap.capName] { MacPulse(text: line.replacingOccurrences(of: "Mac: ", with: "Mac ")) }
                        }
                    }
                }
                .padding(12).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18))
                .padding(.horizontal)
                Button {
                    if cap.recording { cap.stop(done: finish) } else { cap.start() }
                } label: {
                    Text(cap.saving ? "Saving…" : cap.recording ? "Stop" : "Start")
                        .font(.title2.bold()).frame(width: 220, height: 64)
                        .background(cap.recording ? Color.red : Color.blue, in: Capsule()).foregroundStyle(.white)
                }.disabled(cap.saving || !cap.relocalized || !cap.seedReady || cap.refineBlocked != nil)
                .opacity(cap.relocalized && cap.seedReady && cap.refineBlocked == nil ? 1 : 0.5).padding(.bottom, 30)
            }
        }
        .animation(.spring(response: 0.45, dampingFraction: 0.75), value: feed.items)
        .onAppear { cap.onAutoStop = finish; if !cap.useRoomPlan { cap.run() } }
        .onDisappear { cap.pause() }
    }

    func finish(_ url: URL?) {
        if let url { onDataset(url); dismiss() } else { cap.hint = "Too few frames — try again"; cap.run() }
    }
}


extension RoomModel {
    /// RoomPlan's parametric room -> the viewer's room.json (walls, doors, windows, openings as
    /// segments with height; objects as footprints). RoomPlan works in the same ARKit world frame.
    static func from(_ r: CapturedRoom) -> RoomModel {
        func seg(_ s: CapturedRoom.Surface, _ kind: String) -> RoomWall {
            let t = s.transform, c = t.columns.3, ax = t.columns.0, w = s.dimensions.x, h = s.dimensions.y
            return RoomWall(a: [c.x - ax.x * w / 2, c.z - ax.z * w / 2], b: [c.x + ax.x * w / 2, c.z + ax.z * w / 2],
                            length: w, kind: kind, bottom: c.y - h / 2, height: h)
        }
        let walls = r.walls.map { seg($0, "wall") } + r.doors.map { seg($0, "door") }
            + r.windows.map { seg($0, "window") } + r.openings.map { seg($0, "opening") }
        let floorY = r.floors.first.map { $0.transform.columns.3.y }
            ?? (r.walls.map { $0.transform.columns.3.y - $0.dimensions.y / 2 }.min() ?? 0)
        let height = r.walls.map(\.dimensions.y).max()
        var area: Float = 0
        for f in r.floors {
            let p = f.polygonCorners
            if p.count >= 3 {
                var cr = SIMD3<Float>(repeating: 0)
                for i in 0..<p.count { cr += simd_cross(p[i], p[(i + 1) % p.count]) }
                area += simd_length(cr) / 2
            } else { area += f.dimensions.x * f.dimensions.y }
        }
        let objects = r.objects.map { o -> RoomObject in
            let t = o.transform, c = t.columns.3, ax = t.columns.0, az = t.columns.2, d = o.dimensions
            let fp = [(-1, -1), (1, -1), (1, 1), (-1, 1)].map { (sx: Int, sz: Int) -> [Float] in
                [c.x + ax.x * d.x / 2 * Float(sx) + az.x * d.z / 2 * Float(sz), c.z + ax.z * d.x / 2 * Float(sx) + az.z * d.z / 2 * Float(sz)]
            }
            return RoomObject(category: "\(o.category)", footprint: fp, bottom: c.y - d.y / 2, height: d.y)
        }
        return RoomModel(floorY: floorY, ceilingY: height.map { floorY + $0 }, height: height, floorArea: area,
                         angle: 0, walls: walls, points: 0, source: "roomplan", objects: objects)
    }
}


/// One wall in the plan-view coverage map (x/z metres) and how many kept frames looked at it.
struct MapWall: Identifiable, Equatable {
    let id: String
    let a: SIMD2<Float>
    let b: SIMD2<Float>
    var views: Int
    var weak: Bool
}

extension Capture {
    /// Refine: walls from room.json, weak walls from the Mac's quality gate, views counted from the earlier frames.
    func loadMapWalls(_ capDir: URL) {
        guard let d = try? Data(contentsOf: capDir.appendingPathComponent("room.json")),
              let room = try? JSONDecoder().decode(RoomModel.self, from: d) else { return }
        let docs = capDir.deletingLastPathComponent()
        var weak = Set<Int>()
        if let q = try? Data(contentsOf: docs.appendingPathComponent("out-\(capDir.lastPathComponent)-7000-mac/model.bsz.json")),
           let m = try? JSONSerialization.jsonObject(with: q) as? [String: Any],
           let qual = m["quality"] as? [String: Any], let zones = qual["weakZones"] as? [[String: Any]] {
            for z in zones { if let w = z["wall"] as? Int { weak.insert(w) } }
        }
        mapWalls = room.walls.enumerated().compactMap { i, w in
            (w.kind ?? "wall") == "wall" ? MapWall(id: "w\(i)", a: SIMD2(w.a[0], w.a[1]), b: SIMD2(w.b[0], w.b[1]), views: 0, weak: weak.contains(i)) : nil
        }
        // views already in the capture
        for f in ["transforms.json", "transforms_val.json"] {
            guard let d = try? Data(contentsOf: capDir.appendingPathComponent(f)),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any], let fr = j["frames"] as? [[String: Any]] else { continue }
            for x in fr {
                guard let m = x["transform_matrix"] as? [[Double]], m.count == 4 else { continue }
                countCoverage(pos: SIMD2(Float(m[0][3]), Float(m[2][3])), fwd: SIMD2(Float(-m[0][2]), Float(-m[2][2])))
            }
        }
    }

    /// Live RoomPlan walls (keeps the view counts of walls it already knew).
    func updateMapWalls(_ r: CapturedRoom) {
        let old = Dictionary(uniqueKeysWithValues: mapWalls.map { ($0.id, $0.views) })
        mapWalls = r.walls.map { w in
            let t = w.transform, c = t.columns.3, ax = t.columns.0, hw = w.dimensions.x / 2
            let id = w.identifier.uuidString
            return MapWall(id: id, a: SIMD2(c.x - ax.x * hw, c.z - ax.z * hw), b: SIMD2(c.x + ax.x * hw, c.z + ax.z * hw), views: old[id] ?? 0, weak: false)
        }
    }

    func countCoverage(_ pose: simd_float4x4) {
        countCoverage(pos: SIMD2(pose.columns.3.x, pose.columns.3.z), fwd: SIMD2(-pose.columns.2.x, -pose.columns.2.z))
    }

    /// The wall the camera faces in plan view gets one more view.
    func countCoverage(pos: SIMD2<Float>, fwd: SIMD2<Float>) {
        let l = simd_length(fwd); guard l > 0.2 else { return }   // looking at floor or ceiling
        let d = fwd / l
        var best: (Int, Float)?
        for (i, w) in mapWalls.enumerated() {
            let e = w.b - w.a
            let den = d.x * e.y - d.y * e.x; if abs(den) < 1e-6 { continue }
            let t = ((w.a.x - pos.x) * e.y - (w.a.y - pos.y) * e.x) / den
            let u = ((w.a.x - pos.x) * d.y - (w.a.y - pos.y) * d.x) / den
            if t > 0.1, u >= 0, u <= 1, t < (best?.1 ?? .infinity) { best = (i, t) }
        }
        if let (i, _) = best { mapWalls[i].views += 1 }
    }

    /// Refine: start from the existing LiDAR seed (x y z float, r g b uchar), on q.
    fileprivate func loadSeedImpl(_ url: URL) -> [(Double, Double, Double, Double, Double, Double)] {
        guard let d = try? Data(contentsOf: url), let r = d.range(of: Data("end_header\n".utf8)) else { return [] }
        let head = String(decoding: d[..<r.upperBound], as: UTF8.self)
        guard head.contains("property uchar red"), let n = head.split(separator: "\n").first(where: { $0.hasPrefix("element vertex") })
            .flatMap({ Int($0.split(separator: " ").last ?? "") }) else { return [] }
        let base = r.upperBound, stride = 15
        guard d.count >= base + n * stride else { return [] }
        return d.withUnsafeBytes { raw in
            (0..<n).map { i in
                let o = base + i * stride
                return (Double(raw.loadUnaligned(fromByteOffset: o, as: Float.self)), Double(raw.loadUnaligned(fromByteOffset: o + 4, as: Float.self)),
                        Double(raw.loadUnaligned(fromByteOffset: o + 8, as: Float.self)),
                        Double(raw[o + 12]), Double(raw[o + 13]), Double(raw[o + 14]))
            }
        }
    }
}
