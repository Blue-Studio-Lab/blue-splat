// Blue Splat Lab: on-device viewer. Serves viewer.html (bundle), model.ply and poses.json
// (from the run and its dataset) to a WKWebView through the private bsplat:// scheme.
import SwiftUI
import WebKit

struct TrainedModel: Identifiable, Hashable {
    let id: String        // out-folder name
    let ply: URL
    let dataset: URL
    let created: Date
    let bytes: Int

    /// Quality gate from the Mac (model.bsz.json "quality"): verdict photo | good | recapture | unscored.
    var quality: [String: Any]? {
        guard ply.pathExtension == "bsz", let d = try? Data(contentsOf: ply.deletingLastPathComponent().appendingPathComponent("model.bsz.json")),
              let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { return nil }
        return m["quality"] as? [String: Any]
    }
}

enum ModelStore {
    static var docs: URL { FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0] }

    static func list() -> [TrainedModel] {
        let fm = FileManager.default
        let names = (try? fm.contentsOfDirectory(atPath: docs.path)) ?? []
        var out: [TrainedModel] = []
        for name in names where name.hasPrefix("out-") {
            let dir = docs.appendingPathComponent(name)
            let files = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            let plys = files.filter { $0.hasPrefix("export_") && $0.hasSuffix(".ply") }
            // the Mac's quality model (.bsz) wins over a phone preview PLY
            guard let best = files.contains("model.bsz") ? "model.bsz"
                    : plys.max(by: { (Int($0.dropFirst(7).dropLast(4)) ?? 0) < (Int($1.dropFirst(7).dropLast(4)) ?? 0) }) else { continue }
            let ply = dir.appendingPathComponent(best)
            let attrs = try? fm.attributesOfItem(atPath: ply.path)
            // out-<dataset>-<steps>-<res>
            let parts = name.dropFirst(4).split(separator: "-")
            let dsName = parts.count > 2 ? parts.dropLast(2).joined(separator: "-") : String(name.dropFirst(4))
            out.append(TrainedModel(id: name, ply: ply, dataset: docs.appendingPathComponent(dsName),
                                    created: attrs?[.modificationDate] as? Date ?? .distantPast,
                                    bytes: attrs?[.size] as? Int ?? 0))
        }
        return out.sorted { $0.created > $1.created }
    }

    /// Capture poses (camera-to-world, row-major), ordered by frame file, from transforms(+_val).json.
    static func cameraJSON(dataset: URL) -> Data? {
        guard let d = try? Data(contentsOf: dataset.appendingPathComponent("transforms.json")),
              let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
              let f = (j["frames"] as? [[String: Any]])?.first else { return nil }
        let o: [String: Any] = ["fl_x": f["fl_x"] ?? 0, "fl_y": f["fl_y"] ?? 0, "w": f["w"] ?? 0, "h": f["h"] ?? 0]
        return try? JSONSerialization.data(withJSONObject: o)
    }

    static func posesJSON(dataset: URL) -> Data {
        var frames: [(String, Any)] = []
        for f in ["transforms.json", "transforms_val.json"] {
            guard let d = try? Data(contentsOf: dataset.appendingPathComponent(f)),
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let fr = j["frames"] as? [[String: Any]] else { continue }
            for x in fr { if let p = x["file_path"] as? String, let m = x["transform_matrix"] { frames.append((p, m)) } }
        }
        frames.sort { $0.0 < $1.0 }
        return (try? JSONSerialization.data(withJSONObject: frames.map { $0.1 })) ?? Data("[]".utf8)
    }
}

final class SplatSchemeHandler: NSObject, WKURLSchemeHandler {
    let model: TrainedModel
    init(model: TrainedModel) { self.model = model }

    func webView(_ webView: WKWebView, start task: WKURLSchemeTask) {
        let path = task.request.url?.path ?? ""
        var data: Data?
        var mime = "application/octet-stream"
        switch path {
        case "/viewer.html", "/":
            data = Bundle.main.url(forResource: "viewer", withExtension: "html").flatMap { try? Data(contentsOf: $0) }
            mime = "text/html"
        case "/model.ply" where model.ply.pathExtension == "ply", "/model.bsz" where model.ply.pathExtension == "bsz":
            data = try? Data(contentsOf: model.ply, options: .alwaysMapped)
        case "/camera.json":   // capture intrinsics: the viewer uses the capture's field of view
            data = ModelStore.cameraJSON(dataset: model.dataset)
            mime = "application/json"
        case "/quality.json":
            data = (model.quality).flatMap { try? JSONSerialization.data(withJSONObject: $0) }
            mime = "application/json"
        case "/room.json":
            data = try? Data(contentsOf: model.dataset.appendingPathComponent("room.json"))
            mime = "application/json"
        case "/poses.json":
            data = ModelStore.posesJSON(dataset: model.dataset)
            mime = "application/json"
        default: break
        }
        guard let body = data, let url = task.request.url else {
            task.didFailWithError(URLError(.fileDoesNotExist)); return
        }
        let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                   headerFields: ["Content-Type": mime, "Content-Length": "\(body.count)"])!
        task.didReceive(resp)
        task.didReceive(body)
        task.didFinish()
    }

    func webView(_ webView: WKWebView, stop task: WKURLSchemeTask) {}
}

struct SplatWebView: UIViewRepresentable {
    let model: TrainedModel
    func makeUIView(context: Context) -> WKWebView {
        let cfg = WKWebViewConfiguration()
        cfg.setURLSchemeHandler(SplatSchemeHandler(model: model), forURLScheme: "bsplat")
        let web = WKWebView(frame: .zero, configuration: cfg)
        web.isOpaque = false
        web.backgroundColor = .black
        web.scrollView.isScrollEnabled = false
        #if DEBUG
        web.isInspectable = true
        #endif
        web.load(URLRequest(url: URL(string: "bsplat://app/viewer.html")!))
        return web
    }
    func updateUIView(_ uiView: WKWebView, context: Context) {}
}

struct ViewerScreen: View {
    let model: TrainedModel
    @Environment(\.dismiss) var dismiss
    var body: some View {
        ZStack(alignment: .topTrailing) {
            SplatWebView(model: model).ignoresSafeArea()
            Button { dismiss() } label: {
                Image(systemName: "xmark").font(.headline).padding(12).background(.ultraThinMaterial, in: Circle())
            }.padding(.trailing, 16).padding(.top, 8)
        }
    }
}
