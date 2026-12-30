// Blue Splat Lab — link to the Mac worker (worker/server.js) over Tailscale.
// Frames upload while the capture is still running, so at Stop almost everything is already on
// the Mac. Every file carries its sha256; uploads are idempotent and retried with backoff; the
// per-capture manifest (upload.json) survives app restarts. Nothing is deleted on the phone.
// Config: Documents/bluesplat-mac.json = {"hosts": ["my-mac", "100.x.y.z"], "port": 4733, "token": "…"}
import Foundation
import CryptoKit

final class MacLink: ObservableObject {
    static let shared = MacLink()

    struct Config: Codable { var hosts: [String]; var port: Int; var token: String }
    struct Item: Hashable { let cap: String; let local: URL; let remote: String; let deflate: Bool }

    @Published var lines: [String: String] = [:]      // capture -> status for the UI
    @Published var readyModels = 0                     // bumps when a Mac model lands

    private let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
    private let q = DispatchQueue(label: "bluesplat.maclink")
    private var config: Config?
    private var base: URL?
    private var pending: [Item] = []
    private var inflight = 0
    private var sent: [String: Set<String>] = [:]      // capture -> remote paths confirmed
    private var bytes: [String: Int] = [:]
    private var total: [String: Int] = [:]
    private var finishing: Set<String> = []
    private var backoff: Double = 1
    private let session: URLSession = {
        let c = URLSessionConfiguration.default
        c.httpMaximumConnectionsPerHost = 4
        c.waitsForConnectivity = true
        c.timeoutIntervalForRequest = 60
        c.timeoutIntervalForResource = 3600
        return URLSession(configuration: c)
    }()

    var enabled: Bool { config != nil }

    init() {
        if let d = try? Data(contentsOf: docs.appendingPathComponent("bluesplat-mac.json")) { config = try? JSONDecoder().decode(Config.self, from: d) }
    }

    // MARK: public

    /// Queue one capture file (called as soon as it is written).
    func enqueue(cap: String, local: URL, remote: String, deflate: Bool = false) {
        guard enabled else { return }
        q.async { [self] in
            if sent[cap]?.contains(remote) == true { return }
            pending.append(Item(cap: cap, local: local, remote: remote, deflate: deflate))
            total[cap, default: 0] += 1
            pump()
        }
    }

    /// A refine rewrites dataset files the Mac already has: send them again.
    func forget(cap: String, remotes: [String]) {
        q.async { [self] in remotes.forEach { sent[cap]?.remove($0) } }
    }

    /// After Stop: once every queued file of `cap` is on the Mac, start the job and follow it.
    func finish(cap: String) {
        guard enabled else { return }
        q.async { [self] in finishing.insert(cap); saveManifest(cap); pump() }
    }

    /// On launch: re-queue whatever an earlier run did not confirm, and follow unfinished jobs.
    func resumeAll() {
        guard enabled else { return }
        q.async { [self] in
            let names = (try? FileManager.default.contentsOfDirectory(atPath: docs.path)) ?? []
            for cap in names where cap.hasPrefix("cap-") {
                let dir = docs.appendingPathComponent(cap)
                guard let d = try? Data(contentsOf: dir.appendingPathComponent("upload.json")),
                      let m = try? JSONSerialization.jsonObject(with: d) as? [String: Any] else { continue }
                if (m["model"] as? Bool) == true { refreshIfNewer(cap); continue }
                sent[cap] = Set(m["sent"] as? [String] ?? [])
                for (local, remote, z) in Self.files(dir) where !(sent[cap]!.contains(remote)) {
                    pending.append(Item(cap: cap, local: local, remote: remote, deflate: z)); total[cap, default: 0] += 1
                }
                total[cap, default: 0] += sent[cap]!.count
                if (m["finishing"] as? Bool) == true { finishing.insert(cap) }
            }
            pump()
        }
    }

    /// Every file of a finished capture folder, mapped to its upload name.
    static func files(_ dir: URL) -> [(URL, String, Bool)] {
        var out: [(URL, String, Bool)] = []
        let fm = FileManager.default
        for f in ((try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent("images").path)) ?? []).sorted() where f.hasSuffix(".jpg") {
            out.append((dir.appendingPathComponent("images/\(f)"), "images/\(f)", false))
        }
        for f in ((try? fm.contentsOfDirectory(atPath: dir.appendingPathComponent("depth").path)) ?? []).sorted() where f.hasSuffix(".f16") {
            out.append((dir.appendingPathComponent("depth/\(f)"), "depth/\(f)z", true))
        }
        for (f, r, z) in [("transforms_val.json", "transforms_val.json", false), ("init.ply", "init.plyz", true), ("room.json", "room.json", false),
                          ("roomplan.json", "roomplan.json", false), ("capture.json", "capture.json", false), ("worldmap.arworldmap", "worldmap.arworldmap", false),
                          ("transforms.json", "transforms.json", false)]
        where fm.fileExists(atPath: dir.appendingPathComponent(f).path) {
            out.append((dir.appendingPathComponent(f), r, z))
        }
        return out
    }

    // MARK: transport (all on q)

    private func say(_ cap: String, _ s: String) { DispatchQueue.main.async { self.lines[cap] = s } }

    private func resolveBase(_ done: @escaping (URL?) -> Void) {
        if let base { return done(base) }
        guard let c = config else { return done(nil) }
        var hosts = c.hosts[...]
        func next() {
            guard let h = hosts.popFirst(), let url = URL(string: "http://\(h):\(c.port)") else { return done(nil) }
            var r = URLRequest(url: url.appendingPathComponent("v1/ping")); r.timeoutInterval = 3
            r.setValue("Bearer \(c.token)", forHTTPHeaderField: "Authorization")
            session.dataTask(with: r) { [self] _, resp, _ in
                q.async { [self] in
                    if (resp as? HTTPURLResponse)?.statusCode == 200 { base = url; done(url) } else { next() }
                }
            }.resume()
        }
        next()
    }

    private func pump() {
        // uploads first, transforms.json last (the Mac starts only when the frames it lists exist)
        pending.sort { ($0.remote == "transforms.json" ? 1 : 0) < ($1.remote == "transforms.json" ? 1 : 0) }
        while inflight < 4, let i = pending.firstIndex(where: { $0.remote != "transforms.json" || pendingFor($0.cap) == 1 }) {
            let item = pending.remove(at: i)
            inflight += 1
            upload(item)
        }
        for cap in finishing where pendingFor(cap) == 0 && inflightFor(cap) == 0 && sent[cap]?.contains("transforms.json") == true {
            finishing.remove(cap)
            startJob(cap)
        }
    }

    private var inflightCaps: [String: Int] = [:]
    private func pendingFor(_ cap: String) -> Int { pending.filter { $0.cap == cap }.count }
    private func inflightFor(_ cap: String) -> Int { inflightCaps[cap] ?? 0 }

    private func upload(_ item: Item) {
        inflightCaps[item.cap, default: 0] += 1
        resolveBase { [self] base in
            guard let base, let c = config, var body = try? Data(contentsOf: item.local) else { return retry(item) }
            if item.deflate, let z = try? (body as NSData).compressed(using: .zlib) as Data { body = z }   // raw DEFLATE
            let sha = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
            var r = URLRequest(url: base.appendingPathComponent("v1/cap/\(item.cap)/\(item.remote)"))
            r.httpMethod = "PUT"
            r.setValue("Bearer \(c.token)", forHTTPHeaderField: "Authorization")
            r.setValue(sha, forHTTPHeaderField: "X-SHA256")
            r.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            session.uploadTask(with: r, from: body) { [self] _, resp, _ in
                q.async { [self] in
                    inflight -= 1; inflightCaps[item.cap, default: 1] -= 1
                    if (resp as? HTTPURLResponse)?.statusCode == 200 {
                        backoff = 1
                        sent[item.cap, default: []].insert(item.remote)
                        bytes[item.cap, default: 0] += body.count
                        let n = sent[item.cap]!.count, t = max(n, total[item.cap] ?? n)
                        say(item.cap, String(format: "Mac: sent %d/%d · %.0f MB", n, t, Double(bytes[item.cap]!) / 1_048_576))
                        if n % 20 == 0 { saveManifest(item.cap) }
                    } else {
                        if (resp as? HTTPURLResponse) == nil { self.base = nil }   // host gone: re-resolve
                        retry(item, counted: false)
                        return
                    }
                    pump()
                }
            }.resume()
        }
    }

    private func retry(_ item: Item, counted: Bool = true) {
        if counted { inflight -= 1; inflightCaps[item.cap, default: 1] -= 1 }
        say(item.cap, "Mac: waiting for connection…")
        let wait = backoff; backoff = min(60, backoff * 2)
        q.asyncAfter(deadline: .now() + wait) { [self] in pending.append(item); pump() }
    }

    private func saveManifest(_ cap: String, model: Bool = false) {
        let m: [String: Any] = ["sent": Array(sent[cap] ?? []), "finishing": finishing.contains(cap), "model": model]
        if let d = try? JSONSerialization.data(withJSONObject: m) { try? d.write(to: docs.appendingPathComponent("\(cap)/upload.json")) }
    }

    private func request(_ path: String, method: String = "GET") -> URLRequest? {
        guard let base, let c = config else { return nil }
        var r = URLRequest(url: base.appendingPathComponent(path)); r.httpMethod = method
        r.setValue("Bearer \(c.token)", forHTTPHeaderField: "Authorization")
        return r
    }

    private func startJob(_ cap: String) {
        guard let r = request("v1/cap/\(cap)/done", method: "POST") else { return q.asyncAfter(deadline: .now() + 5) { [self] in finishing.insert(cap); pump() } }
        session.dataTask(with: r) { [self] _, resp, _ in
            q.async { [self] in
                if (resp as? HTTPURLResponse)?.statusCode == 200 { poll(cap) }
                else { q.asyncAfter(deadline: .now() + 5) { [self] in finishing.insert(cap); pump() } }
            }
        }.resume()
    }

    /// A capture whose model we already have: if the Mac re-trained it (new sha256), fetch the new one.
    private func refreshIfNewer(_ cap: String) {
        resolveBase { [self] _ in
            guard let r = request("v1/cap/\(cap)/status") else { return }
            session.dataTask(with: r) { [self] data, _, _ in
                q.async { [self] in
                    guard let s = data.flatMap({ try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }),
                          s["state"] as? String == "ready", let meta = s["model"] as? [String: Any], let sha = meta["sha256"] as? String else { return }
                    let local = docs.appendingPathComponent("out-\(cap)-7000-mac/model.bsz.json")
                    let have = (try? Data(contentsOf: local)).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }?["sha256"] as? String
                    if have != sha { say(cap, "Mac: newer model, downloading…"); download(cap, meta: meta) }
                }
            }.resume()
        }
    }

    private func poll(_ cap: String) {
        guard let r = request("v1/cap/\(cap)/status") else { return q.asyncAfter(deadline: .now() + 5) { [self] in poll(cap) } }
        session.dataTask(with: r) { [self] data, _, _ in
            q.async { [self] in
                let s = data.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } ?? [:]
                switch s["state"] as? String {
                case "ready": say(cap, "Mac: downloading model…"); download(cap, meta: s["model"] as? [String: Any] ?? [:])
                case "error": say(cap, "Mac error: \(s["error"] as? String ?? "?")")
                case "training":
                    let p = Int(((s["progress"] as? Double) ?? 0) * 100), eta = (s["etaSeconds"] as? Int) ?? 0
                    say(cap, "Mac: quality model \(p)% · ~\(max(1, eta / 60)) min"); q.asyncAfter(deadline: .now() + 4) { [self] in poll(cap) }
                default:
                    say(cap, "Mac: \(s["state"] as? String ?? "waiting")…"); q.asyncAfter(deadline: .now() + 4) { [self] in poll(cap) }
                }
            }
        }.resume()
    }

    private func download(_ cap: String, meta: [String: Any]) {
        guard let r = request("v1/cap/\(cap)/model.bsz") else { return q.asyncAfter(deadline: .now() + 5) { [self] in poll(cap) } }
        session.downloadTask(with: r) { [self] tmp, resp, _ in
            q.async { [self] in
                guard let tmp, (resp as? HTTPURLResponse)?.statusCode == 200, let data = try? Data(contentsOf: tmp) else {
                    return q.asyncAfter(deadline: .now() + 5) { [self] in poll(cap) }
                }
                let sha = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                if let want = meta["sha256"] as? String, want != sha { return q.asyncAfter(deadline: .now() + 2) { [self] in download(cap, meta: meta) } }
                let out = docs.appendingPathComponent("out-\(cap)-7000-mac")
                let fm = FileManager.default
                try? fm.createDirectory(at: out, withIntermediateDirectories: true)
                // keep the previous model of this capture (a refine replaces it; never delete)
                if fm.fileExists(atPath: out.appendingPathComponent("model.bsz").path) {
                    let prev = out.appendingPathComponent("prev-\(Int(Date().timeIntervalSince1970))")
                    try? fm.createDirectory(at: prev, withIntermediateDirectories: true)
                    for f in ["model.bsz", "model.bsz.json"] { try? fm.moveItem(at: out.appendingPathComponent(f), to: prev.appendingPathComponent(f)) }
                }
                try? data.write(to: out.appendingPathComponent("model.bsz"), options: .atomic)
                if let m = try? JSONSerialization.data(withJSONObject: meta) { try? m.write(to: out.appendingPathComponent("model.bsz.json"), options: .atomic) }
                saveManifest(cap, model: true)
                say(cap, String(format: "Mac: quality model ready ✓ (%.1f MB)", Double(data.count) / 1_048_576))
                DispatchQueue.main.async { self.readyModels += 1 }
            }
        }.resume()
    }
}
