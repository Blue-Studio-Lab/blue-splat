// Blue Splat Lab — spike B1: does Brush (Rust/wgpu/Metal) train a room capture on the iPhone?
// Separate test app; not on the App Store. Dataset goes into Documents/<name>/ (transforms.json + images/).
import SwiftUI
import UIKit
import Darwin
import Metal

@main
struct BlueSplatLabApp: App {
    var body: some Scene { WindowGroup { LabView() } }
}

final class Run: ObservableObject {
    @Published var status = "Idle"
    @Published var iter: UInt32 = 0
    @Published var elapsed: Double = 0
    @Published var msPerStep: Double = 0
    @Published var footprintMB: Double = 0
    @Published var peakMB: Double = 0
    @Published var thermal = ProcessInfo.processInfo.thermalState
    @Published var running = false
    @Published var log: [String] = []
    @Published var guardNote = "—"

    var start = Date()
    var firstStepAt: Date?
    var firstStepIter: UInt32 = 0
    var samples: [[String: Any]] = []
    var thermalMax = ProcessInfo.ThermalState.nominal
    var timer: Timer?
    var runMaxSplats: UInt32 = 0
    var runEvalEvery: UInt32 = 0

    static func footprint() -> Double {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        return kr == KERN_SUCCESS ? Double(info.phys_footprint) / 1_048_576 : 0
    }

    func say(_ s: String) {
        print("[BlueSplatLab] \(s)"); fflush(stdout)
        DispatchQueue.main.async { self.log.insert(s, at: 0) }
    }

    func train(dataset: URL, steps: UInt32, res: UInt32, maxSplats: UInt32 = 400_000, evalEvery: UInt32 = 0) {
        guard !running else { return }
        runMaxSplats = maxSplats; runEvalEvery = evalEvery
        running = true; iter = 0; status = "Starting"; peakMB = 0; samples = []
        firstStepAt = nil; thermalMax = ProcessInfo.processInfo.thermalState
        start = Date()
        UIApplication.shared.isIdleTimerDisabled = true
        UIDevice.current.isBatteryMonitoringEnabled = true
        Guardian.shared.reset()
        Guardian.shared.onNote = { [weak self] s in DispatchQueue.main.async { self?.guardNote = s; self?.say("guardian: \(s)") } }
        let out = dataset.deletingLastPathComponent().appendingPathComponent("out-\(dataset.lastPathComponent)-\(steps)-\(res)")
        try? FileManager.default.removeItem(at: out.appendingPathComponent("result.json"))
        try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        say("dataset \(dataset.lastPathComponent) steps \(steps) res \(res) maxSplats \(maxSplats) eval \(evalEvery)")
        if let dev = MTLCreateSystemDefaultDevice() {
            say(String(format: "gpu %@ maxWorkingSet %.0fMB, app available %.0fMB", dev.name, Double(dev.recommendedMaxWorkingSetSize) / 1_048_576, Double(os_proc_available_memory()) / 1_048_576))
        }

        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.elapsed = Date().timeIntervalSince(self.start)
            self.footprintMB = Run.footprint()
            self.peakMB = max(self.peakMB, self.footprintMB)
            self.thermal = ProcessInfo.processInfo.thermalState
            Guardian.shared.batteryLevel = UIDevice.current.batteryLevel
            Guardian.shared.charging = [.charging, .full].contains(UIDevice.current.batteryState)
            if self.thermal.rawValue > self.thermalMax.rawValue { self.thermalMax = self.thermal }
            self.samples.append(["t": self.elapsed, "iter": self.iter, "mb": self.footprintMB, "thermal": self.thermal.rawValue])
            let avail = Double(os_proc_available_memory()) / 1_048_576
            print(String(format: "[BlueSplatLab] t=%.0fs iter=%u footprint=%.0fMB available=%.0fMB thermal=%d", self.elapsed, self.iter, self.footprintMB, avail, self.thermal.rawValue)); fflush(stdout)
        }

        let box = Unmanaged.passRetained(self)
        let thread = Thread {
            let rc: BrushTrainExitCode = dataset.path.withCString { ds in
                out.path.withCString { op in
                    var opts = BrushTrainOptions(total_train_steps: steps, refine_every: 200,
                                                 max_resolution: res, export_every: steps, output_path: op,
                                                 max_splats: maxSplats, eval_every: evalEvery,
                                                 cache_mb: 600, subsample_frames: 1)
                    return train_and_save(ds, &opts, { msg, user in
                        let run = Unmanaged<Run>.fromOpaque(user!).takeUnretainedValue()
                        run.progress(msg)
                        if msg.tag == 1 { Guardian.shared.gate() }
                    }, box.toOpaque())
                }
            }
            box.release()
            DispatchQueue.main.async { self.finish(rc: rc, out: out, steps: steps, res: res, dataset: dataset) }
        }
        thread.stackSize = 64 << 20
        thread.qualityOfService = .userInitiated
        thread.start()
    }

    func progress(_ m: BrushProgressMessage) {
        let now = Date()
        DispatchQueue.main.async {
            switch m.tag {
            case 0: self.status = "Loading dataset"; self.say(String(format: "loaded %.1fs", now.timeIntervalSince(self.start)))
            case 1:
                if self.firstStepAt == nil { self.firstStepAt = now; self.firstStepIter = m.iter
                    self.say(String(format: "first step %.1fs", now.timeIntervalSince(self.start))) }
                self.iter = m.iter
                self.status = "Training"
                if let f = self.firstStepAt, m.iter > self.firstStepIter {
                    self.msPerStep = now.timeIntervalSince(f) * 1000 / Double(m.iter - self.firstStepIter)
                }
            case 2: self.status = "Exporting"
            default: break
            }
        }
    }

    func finish(rc: BrushTrainExitCode, out: URL, steps: UInt32, res: UInt32, dataset: URL) {
        timer?.invalidate()
        elapsed = Date().timeIntervalSince(start)
        running = false
        UIApplication.shared.isIdleTimerDisabled = false
        status = rc == BrushTrainSuccess ? "Done" : "Error"
        let err = brush_last_error().map { String(cString: $0) } ?? ""
        if !err.isEmpty { say("error: \(err)") }
        let files = (try? FileManager.default.contentsOfDirectory(atPath: out.path)) ?? []
        say(String(format: "%@ %.0fs, %.0f ms/step, peak %.0f MB, files %@", status, elapsed, msPerStep, peakMB, files.joined(separator: ",")))
        let result: [String: Any] = [
            "dataset": dataset.lastPathComponent, "steps": steps, "maxRes": res, "maxSplats": runMaxSplats, "evalEvery": runEvalEvery,
            "ok": rc == BrushTrainSuccess, "seconds": elapsed, "msPerStep": msPerStep,
            "lastIter": iter, "error": err, "peakFootprintMB": peakMB, "thermalMax": thermalMax.rawValue,
            "device": UIDevice.current.model, "ios": UIDevice.current.systemVersion,
            "ramGB": Double(ProcessInfo.processInfo.physicalMemory) / 1_073_741_824,
            "at": ISO8601DateFormatter().string(from: Date()), "outputs": files, "samples": samples, "guardian": Guardian.shared.summary,
        ]
        if let data = try? JSONSerialization.data(withJSONObject: result, options: [.prettyPrinted, .sortedKeys]) {
            try? data.write(to: out.appendingPathComponent("result.json"))
        }
    }
}

struct LabView: View {
    static var autoStarted = false
    @StateObject var run = Run()
    @State var datasets: [String] = []
    @State var chosen = ""
    @State var steps = 2000.0
    @State var res = 960.0
    @State var maxSplats = 400_000.0
    @State var models: [TrainedModel] = []
    @State var viewing: TrainedModel?
    @State var capturing = false
    @State var refining: RefineTarget?
    @ObservedObject var mac = MacLink.shared

    var docs: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    func reload() {
        let all = (try? FileManager.default.contentsOfDirectory(atPath: docs.path)) ?? []
        datasets = all.filter { FileManager.default.fileExists(atPath: docs.appendingPathComponent($0).appendingPathComponent("transforms.json").path) }.sorted()
        if chosen.isEmpty { chosen = datasets.first ?? "" }
        models = ModelStore.list()
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { capturing = true } label: {
                        Label("Capture a room", systemImage: "camera.viewfinder").font(.title3.weight(.semibold))
                    }.disabled(run.running)
                } footer: { Text("Start, walk slowly, Stop. The model is built on this iPhone and opens when ready.") }
                if mac.enabled {
                    Section("Mac (quality, high resolution)") {
                        if mac.lines.isEmpty { Text("Linked. Captures upload while you record.").foregroundStyle(.secondary) }
                        ForEach(mac.lines.keys.sorted().reversed(), id: \.self) { k in
                            VStack(alignment: .leading) { Text(k).font(.caption.monospaced()); Text(mac.lines[k] ?? "").font(.callout) }
                        }
                    }
                }
                Section("Dataset (Documents)") {
                    if datasets.isEmpty { Text("No dataset. Copy one into Documents.").foregroundStyle(.secondary) }
                    Picker("Walk", selection: $chosen) { ForEach(datasets, id: \.self) { Text($0) } }
                    Button("Reload", action: reload)
                }
                Section("Recipe") {
                    Stepper("Steps \(Int(steps))", value: $steps, in: 200...30000, step: 500)
                    Stepper("Max resolution \(Int(res)) px", value: $res, in: 480...1920, step: 240)
                    Stepper("Max splats \(Int(maxSplats / 1000))K", value: $maxSplats, in: 100_000...1_500_000, step: 50_000)
                }
                Section("Run") {
                    Button(run.running ? "Training…" : "Train") {
                        run.train(dataset: docs.appendingPathComponent(chosen), steps: UInt32(steps), res: UInt32(res), maxSplats: UInt32(maxSplats))
                    }.disabled(run.running || chosen.isEmpty)
                    LabeledContent("Status", value: run.status)
                    LabeledContent("Step", value: "\(run.iter) / \(Int(steps))")
                    LabeledContent("Elapsed", value: String(format: "%.0f s", run.elapsed))
                    LabeledContent("ms / step", value: String(format: "%.0f", run.msPerStep))
                    LabeledContent("Memory", value: String(format: "%.0f MB (peak %.0f)", run.footprintMB, run.peakMB))
                    LabeledContent("Guardian", value: run.guardNote)
                    LabeledContent("Thermal", value: ["nominal", "fair", "serious", "critical"][run.thermal.rawValue])
                }
                Section("Models") {
                    if models.isEmpty { Text("No trained model yet.").foregroundStyle(.secondary) }
                    ForEach(models) { m in
                        HStack {
                            Button { viewing = m } label: {
                                HStack {
                                    Image(systemName: "cube.transparent").foregroundStyle(.blue)
                                    VStack(alignment: .leading) {
                                        Text(m.id.replacingOccurrences(of: "out-", with: "").replacingOccurrences(of: "-7000-mac", with: " · Mac HD")).font(.body)
                                        Text("\(m.created.formatted(date: .abbreviated, time: .shortened)) · \(m.bytes / 1_048_576) MB")
                                            .font(.caption).foregroundStyle(.secondary)
                                        if let q = m.quality { QualityBadge(q: q) }
                                    }
                                }
                            }.buttonStyle(.borderless).tint(.primary)
                            Spacer()
                            VStack(alignment: .trailing, spacing: 8) {
                                Button("View in 3D") { viewing = m }.font(.callout.weight(.semibold)).buttonStyle(.borderless)
                                // more captures into the same model (needs the ARKit world map saved by this app version)
                                if FileManager.default.fileExists(atPath: m.dataset.appendingPathComponent("worldmap.arworldmap").path) {
                                    Button { refining = RefineTarget(id: m.dataset) } label: {
                                        Label("Refine", systemImage: "camera.badge.ellipsis")
                                    }.font(.callout).buttonStyle(.borderless).tint(.orange).disabled(run.running)
                                }
                            }
                        }
                    }
                }
                Section("Log") { ForEach(Array(run.log.enumerated()), id: \.offset) { Text($0.element).font(.caption.monospaced()) } }
            }
            .navigationTitle("Blue Splat Lab")
            .fullScreenCover(item: $viewing) { ViewerScreen(model: $0) }
            .fullScreenCover(item: $refining) { t in
                CaptureScreen(appendTo: t.id) { url in
                    // keep the phone preview of the first pass: move it aside (hidden from the list), never delete
                    let fm = FileManager.default
                    let old = url.deletingLastPathComponent().appendingPathComponent("out-\(url.lastPathComponent)-2000-960")
                    if fm.fileExists(atPath: old.path) {
                        try? fm.moveItem(at: old, to: url.deletingLastPathComponent().appendingPathComponent("prev-out-\(url.lastPathComponent)-2000-960-\(Int(Date().timeIntervalSince1970))"))
                    }
                    reload(); chosen = url.lastPathComponent
                    steps = 2000; res = 960; maxSplats = 400_000
                    run.train(dataset: url, steps: 2000, res: 960, maxSplats: 400_000)
                }
            }
            .fullScreenCover(isPresented: $capturing) {
                CaptureScreen { url in
                    reload(); chosen = url.lastPathComponent
                    steps = 2000; res = 960; maxSplats = 400_000
                    run.train(dataset: url, steps: 2000, res: 960, maxSplats: 400_000)
                }
            }
            .onChange(of: run.status) { _, st in
                if st == "Done" { models = ModelStore.list(); viewing = models.first }
            }
            .onChange(of: mac.readyModels) { _, _ in models = ModelStore.list() }
            .onAppear {
                reload()
                MacLink.shared.resumeAll()
                // Spike harness: `-autotrain <dataset> <steps> <res>` starts a run without taps.
                let a = ProcessInfo.processInfo.arguments
                if !LabView.autoStarted, let i = a.firstIndex(of: "-autotrain"), a.count > i + 3, !run.running,
                   let st = UInt32(a[i + 2]), let rs = UInt32(a[i + 3]) {
                    LabView.autoStarted = true
                    chosen = a[i + 1]; steps = Double(st); res = Double(rs)
                    let ms = a.count > i + 4 ? UInt32(a[i + 4]) ?? 400_000 : 400_000
                    maxSplats = Double(ms)
                    run.train(dataset: docs.appendingPathComponent(a[i + 1]), steps: st, res: rs, maxSplats: ms)
                }
            }
        }
    }
}


/// Quality gate of a Mac model: verdict, PSNR/SSIM on control views it never saw, and how many walls to recapture.
struct QualityBadge: View {
    let q: [String: Any]
    var body: some View {
        let v = q["verdict"] as? String ?? "unscored"
        let (label, color): (String, Color) = switch v {
        case "photo": ("Photo quality", .green)
        case "good": ("Good", .blue)
        case "recapture": ("Recapture", .orange)
        default: ("Not scored", .gray)
        }
        let zones = (q["weakZones"] as? [Any])?.count ?? 0
        HStack(spacing: 6) {
            Text(label).font(.caption.bold()).padding(.horizontal, 6).padding(.vertical, 2)
                .background(color.opacity(0.18), in: Capsule()).foregroundStyle(color)
            if let p = q["psnr"] as? Double, let s = q["ssim"] as? Double {
                Text(String(format: "%.1f dB · SSIM %.2f", p, s)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
            if v != "photo" && zones > 0 { Text("· \(zones) weak walls").font(.caption).foregroundStyle(.orange) }
        }
    }
}

struct RefineTarget: Identifiable { let id: URL }
