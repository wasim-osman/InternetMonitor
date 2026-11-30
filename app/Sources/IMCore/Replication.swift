import Foundation
import CryptoKit

// MARK: - Wire models (docs/API.md "Replication")

public struct ReplicaToken: Codable, Sendable { public var token: String; public var nodeId: String; public var clientId: String? }

public struct PeerStatus: Codable, Sendable, Equatable, Identifiable {
    public var nodeId: String
    public var name: String
    public var host: String
    public var port: Int?
    public var addedAt: Int?
    public var lastTryAt: Int?
    public var lastOkAt: Int?
    public var lastError: String?
    public var dataThrough: Int?
    public var bytes: Int?
    public var version: String?
    public var id: String { nodeId }
    public var hasAuthError: Bool { (lastError ?? "").contains("401") }
}

struct PutPeerBody: Encodable { var name: String; var host: String; var port: Int; var token: String }

/// A copy of another node's history held by a node.
public struct ReplicaInfo: Codable, Sendable, Equatable, Identifiable {
    public var nodeId: String
    public var name: String
    public var syncedAt: Int
    public var dataThrough: Int
    public var bytes: Int?
    public var version: String?
    public var targets: [Target]
    public var id: String { nodeId }
    public init(nodeId: String, name: String, syncedAt: Int, dataThrough: Int, bytes: Int? = nil, version: String? = nil, targets: [Target] = []) {
        self.nodeId = nodeId; self.name = name; self.syncedAt = syncedAt; self.dataThrough = dataThrough
        self.bytes = bytes; self.version = version; self.targets = targets
    }
    public var syncedDate: Date { Date(timeIntervalSince1970: TimeInterval(syncedAt)) }
}

public struct ReplicaFile: Codable, Sendable, Equatable { public var name: String; public var size: Int; public var head: String? }

public struct ReplicaManifest: Codable, Sendable {
    public var service: String?
    public var nodeId: String
    public var nodeName: String
    public var version: String?
    public var now: Int
    public var retentionRollupDays: Int?
    public var targets: [Target]
    public var files: [ReplicaFile]
    public var dataThrough: Int?
}

/// "3 min", "2 h", "5 d" — used in "synced 3 min ago".
public func humanAge(_ seconds: TimeInterval) -> String {
    let s = max(0, Int(seconds))
    switch s {
    case ..<60: return "\(s) s"
    case ..<3600: return "\(s / 60) min"
    case ..<86400: return "\(s / 3600) h"
    default: return "\(s / 86400) d"
    }
}

// MARK: - Pure planning logic

/// What the planner needs to know about a node.
public struct ReplNode: Sendable, Equatable {
    public var id: String
    public var name: String
    public var host: String          // address the app uses
    public var port: Int
    public var tailscaleIP: String?  // the node's own Tailscale address, if it has one
    public var reachable: Bool
    /// The node's /v1/peers list; nil when it could not be read (older agent without replication, or not polled yet).
    public var peers: [PeerStatus]?
    public init(id: String, name: String, host: String, port: Int = 7878, tailscaleIP: String? = nil, reachable: Bool, peers: [PeerStatus]?) {
        self.id = id; self.name = name; self.host = host; self.port = port; self.tailscaleIP = tailscaleIP; self.reachable = reachable; self.peers = peers
    }
}

public enum Replication {
    public struct Link: Equatable, Sendable { public var holderId: String; public var originId: String }

    /// Address of `origin` as seen from the other nodes: its Tailscale address when it has one (reachable from anywhere
    /// on the tailnet, unlike a LAN address), else the address the app uses.
    public static func address(of origin: ReplNode) -> String { origin.tailscaleIP ?? origin.host }

    /// Ordered pairs (holder pulls from origin) that are missing or have a broken token. Both ends must be reachable and
    /// must support replication (`peers != nil`). A healthy existing link is never reported (so no new tokens get minted).
    public static func missingLinks(_ nodes: [ReplNode]) -> [Link] {
        var out: [Link] = []
        for h in nodes where h.reachable {
            guard let peers = h.peers else { continue }
            for o in nodes where o.id != h.id && o.reachable && o.peers != nil {
                if let p = peers.first(where: { $0.nodeId == o.id }) {
                    if p.hasAuthError { out.append(Link(holderId: h.id, originId: o.id)) }
                } else {
                    out.append(Link(holderId: h.id, originId: o.id))
                }
            }
        }
        return out
    }

    public struct Holder: Sendable, Equatable {
        public var holderId: String; public var reachable: Bool; public var info: ReplicaInfo
        public init(holderId: String, reachable: Bool, info: ReplicaInfo) { self.holderId = holderId; self.reachable = reachable; self.info = info }
    }

    /// The live node whose copy of `nodeId` is freshest (syncedAt, then dataThrough). Never the node itself.
    public static func bestHolder(for nodeId: String, among holders: [Holder]) -> Holder? {
        holders.filter { $0.reachable && $0.holderId != nodeId && $0.info.nodeId == nodeId }
            .max { a, b in
                (a.info.syncedAt, a.info.dataThrough) < (b.info.syncedAt, b.info.dataThrough)
            }
    }
}

// MARK: - Rollup maths (mirrors agent/internal/store: series.go, summary.go)

public struct RollupRecord: Decodable, Sendable, Equatable {
    public var t: Int
    public var target: String
    public var n: Int
    public var fails: Int
    public var min: Double?
    public var avg: Double?
    public var max: Double?
    public var p95: Double?
    public var jit: Double?
}

public enum HistoryMath {
    static func round2(_ v: Double) -> Double { (v * 100).rounded() / 100 }

    /// success-weighted percentile of per-minute p95 values (agent: stats.WeightedPercentile).
    public static func weightedPercentile(_ vals: [Double], _ weights: [Double], _ p: Double) -> Double? {
        guard !vals.isEmpty, vals.count == weights.count else { return nil }
        let idx = vals.indices.sorted { vals[$0] < vals[$1] }
        let total = weights.reduce(0, +)
        if total <= 0 { return vals[idx[idx.count - 1]] }
        let target = p / 100 * total
        var cum = 0.0
        for i in idx { cum += weights[i]; if cum >= target - 1e-9 { return vals[i] } }
        return vals[idx[idx.count - 1]]
    }

    /// Step in seconds the agent would use for a rollup-sourced series.
    public static func rollupStep(from: Int, to: Int, points: Int) -> Int {
        let pts = Swift.max(points, 1)
        let spanMs = Swift.max((to - from) * 1000, 1000)
        let want = (spanMs + pts - 1) / pts
        let wantSec = (want + 999) / 1000
        return Swift.max(((wantSec + 59) / 60) * 60, 60)
    }

    public static func series(_ recs: [RollupRecord], targets: [String], from: Int, to: Int, points: Int) -> [Series] {
        let step = rollupStep(from: from, to: to, points: points)
        struct B { var n = 0, fails = 0, succ = 0; var mn = Double.infinity, mx = -Double.infinity, sum = 0.0; var pv: [Double] = [], pw: [Double] = [] }
        var buckets: [String: [Int: B]] = [:]
        let wanted = Set(targets)
        for r in recs where wanted.contains(r.target) && r.t >= from && r.t <= to {
            let bt = r.t - ((r.t % step) + step) % step
            var b = buckets[r.target, default: [:]][bt] ?? B()
            b.n += r.n; b.fails += r.fails
            let succ = r.n - r.fails
            if succ > 0, let avg = r.avg {
                b.succ += succ; b.sum += avg * Double(succ)
                if let m = r.min, m < b.mn { b.mn = m }
                if let m = r.max, m > b.mx { b.mx = m }
                if let p = r.p95 { b.pv.append(p); b.pw.append(Double(succ)) }
            }
            buckets[r.target, default: [:]][bt] = b
        }
        return targets.map { id in
            let m = buckets[id] ?? [:]
            let pts: [SeriesPoint] = m.keys.sorted().map { bt in
                let b = m[bt]!
                var p = SeriesPoint(t: bt, n: b.n, loss: b.n > 0 ? round2(Double(b.fails) * 100 / Double(b.n)) : 0)
                if b.succ > 0 {
                    p.min = b.mn; p.max = b.mx; p.avg = b.sum / Double(b.succ)
                    p.p95 = weightedPercentile(b.pv, b.pw, 95)
                }
                return p
            }
            return Series(target: id, stepSec: step, source: "cache", points: pts)
        }
    }

    public static let windows: [(label: String, sec: Int)] = [("1h", 3600), ("24h", 86400), ("7d", 7 * 86400), ("30d", 30 * 86400), ("60d", 60 * 86400)]

    /// Window summaries from rollups. p95 is the success-weighted p95 of per-minute p95s (the agent uses a log histogram; the
    /// difference is a few percent and only affects this offline-cache view).
    public static func summary(_ recs: [RollupRecord], targets: [String], now: Int, incidents: [Incident]) -> [String: [SummaryWindow]] {
        struct W { var n = 0, fails = 0, succ = 0; var mn = Double.infinity, mx = -Double.infinity, sum = 0.0, jitSum = 0.0, jitW = 0.0; var pv: [Double] = [], pw: [Double] = []; var first = -1 }
        var acc: [String: [W]] = [:]
        for id in targets { acc[id] = Array(repeating: W(), count: windows.count) }
        for r in recs where r.t <= now {
            guard var a = acc[r.target] else { continue }
            for (i, w) in windows.enumerated() where r.t >= now - w.sec {
                if a[i].first < 0 || r.t < a[i].first { a[i].first = r.t }
                a[i].n += r.n; a[i].fails += r.fails
                let succ = r.n - r.fails
                guard succ > 0, let avg = r.avg else { continue }
                a[i].succ += succ; a[i].sum += avg * Double(succ)
                if let m = r.min, m < a[i].mn { a[i].mn = m }
                if let m = r.max, m > a[i].mx { a[i].mx = m }
                if let j = r.jit, succ > 1 { a[i].jitSum += j * Double(succ - 1); a[i].jitW += Double(succ - 1) }
                if let p = r.p95 { a[i].pv.append(p); a[i].pw.append(Double(succ)) }
            }
            acc[r.target] = a
        }
        func down(_ id: String, _ from: Int, _ to: Int) -> Double {
            var total = 0.0
            for inc in incidents where inc.targetId == id && inc.kind == "down" {
                let s = Swift.max(inc.startedAt, from), e = Swift.min(inc.endedAt ?? now, to)
                if e > s { total += Double(e - s) }
            }
            return total
        }
        var out: [String: [SummaryWindow]] = [:]
        for id in targets {
            out[id] = windows.enumerated().map { i, w in
                let a = acc[id]![i]
                var sw = SummaryWindow(label: w.label, seconds: nil, uptimePct: nil, lossPct: nil, avgMs: nil, p95Ms: nil, minMs: nil, maxMs: nil, jitterMs: nil, samples: a.n)
                guard a.n > 0 else { return sw }
                let start = a.first > now - w.sec ? a.first : now - w.sec
                sw.seconds = now - start
                if let secs = sw.seconds, secs > 0 { sw.uptimePct = Swift.max(0, Swift.min(100, 100 * (1 - down(id, start, now) / Double(secs)))) }
                sw.lossPct = Double(a.fails) * 100 / Double(a.n)
                if a.succ > 0 {
                    sw.avgMs = a.sum / Double(a.succ); sw.minMs = a.mn; sw.maxMs = a.mx
                    sw.p95Ms = weightedPercentile(a.pv, a.pw, 95)
                    if a.jitW > 0 { sw.jitterMs = a.jitSum / a.jitW }
                }
                return sw
            }
        }
        return out
    }
}

// MARK: - Local history cache (this Mac's own copy of every node's history)

public struct CacheInfo: Codable, Sendable, Equatable {
    public var nodeId: String
    public var nodeName: String
    public var syncedAt: Int
    public var dataThrough: Int
    public var targets: [Target]
    public var source: String   // "node" or the holder's name
    public var bytes: Int
}

public struct SyncReport: Sendable, Equatable {
    public var ok: Bool; public var bytesAdded: Int; public var error: String?
}

/// Mirrors rollup files + incidents into `<root>/<nodeId>/`, using the same append-only offset protocol the agents use between
/// themselves, and answers series/summary/incident queries from the mirror when no node can.
public actor HistoryCache {
    public let root: URL
    private let fm = FileManager.default
    static let headBytes = 1024
    private static let fileRe = try! NSRegularExpression(pattern: "^rollup-[0-9]{8}\\.jsonl$")

    public init(root: URL) { self.root = root }

    public static func defaultRoot() -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("InternetMonitor", isDirectory: true).appendingPathComponent("history", isDirectory: true)
    }

    func dir(_ nodeId: String) -> URL { root.appendingPathComponent(nodeId, isDirectory: true) }
    static func validNodeId(_ s: String) -> Bool { !s.isEmpty && s.count <= 64 && s.allSatisfy { $0.isHexDigit || $0 == "-" } }

    func size(_ url: URL) -> Int { ((try? fm.attributesOfItem(atPath: url.path))?[.size] as? NSNumber)?.intValue ?? 0 }

    static func headHash(_ url: URL) -> String? {
        guard let h = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? h.close() }
        guard let d = try? h.read(upToCount: headBytes), d.count == headBytes else { return nil }
        return SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    /// Pull new history for `nodeId`. `client` is the origin itself, or (viaHolder) a node holding a copy of it.
    public func sync(nodeId: String, nodeNameHint: String, client: AgentClient, viaHolder: Bool, holderName: String? = nil,
                     retentionDays: Int = 60, now: Date = Date()) async -> SyncReport {
        guard Self.validNodeId(nodeId) else { return SyncReport(ok: false, bytesAdded: 0, error: "bad node id") }
        var added = 0
        do {
            let mf = try await client.manifest(of: viaHolder ? nodeId : nil)
            guard mf.nodeId == nodeId else { return SyncReport(ok: false, bytesAdded: 0, error: "identity mismatch") }
            let d = dir(nodeId)
            try fm.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let cutoff = Self.dayString(now.addingTimeInterval(-Double(retentionDays + 1) * 86400))
            for f in mf.files {
                let range = NSRange(f.name.startIndex..., in: f.name)
                guard Self.fileRe.firstMatch(in: f.name, range: range) != nil else { continue }
                let day = String(f.name.dropFirst(7).prefix(8))
                if day <= cutoff { continue }
                let url = d.appendingPathComponent(f.name)
                var local = size(url)
                if local > f.size || (local >= Self.headBytes && f.head != nil && Self.headHash(url) != f.head) {
                    try? fm.removeItem(at: url); local = 0
                }
                var off = local
                var guardN = 0
                while off < f.size && guardN < 4096 {
                    guardN += 1
                    let c = try await client.historyChunk(of: viaHolder ? nodeId : nil, name: f.name, offset: off)
                    if c.next <= off { break }
                    guard c.data.count == c.next - off else {
                        try? truncate(url, to: off)
                        throw AgentError(status: 0, message: "short read for \(f.name)")
                    }
                    if !fm.fileExists(atPath: url.path) { fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
                    let h = try FileHandle(forWritingTo: url)
                    try h.seekToEnd(); try h.write(contentsOf: c.data); try h.close()
                    added += c.data.count
                    off = c.next
                    if c.next >= c.size { break }
                }
            }
            let inc = try await client.incidentsAll(of: viaHolder ? nodeId : nil)
            _ = try JSONDecoder().decode([Incident].self, from: inc)   // validate before replacing
            try inc.write(to: d.appendingPathComponent("incidents.json"), options: .atomic)
            // drop files past retention
            for name in (try? fm.contentsOfDirectory(atPath: d.path)) ?? [] where name.hasPrefix("rollup-") && name.hasSuffix(".jsonl") {
                if String(name.dropFirst(7).prefix(8)) <= cutoff { try? fm.removeItem(at: d.appendingPathComponent(name)) }
            }
            var info = CacheInfo(nodeId: nodeId, nodeName: mf.nodeName.isEmpty ? nodeNameHint : mf.nodeName,
                                 syncedAt: Int(now.timeIntervalSince1970), dataThrough: mf.dataThrough ?? 0, targets: mf.targets,
                                 source: holderName ?? "node", bytes: 0)
            info.bytes = rollupFiles(nodeId).reduce(0) { $0 + size($1) }
            try JSONEncoder().encode(info).write(to: d.appendingPathComponent("cache.json"), options: .atomic)
            return SyncReport(ok: true, bytesAdded: added, error: nil)
        } catch {
            return SyncReport(ok: false, bytesAdded: added, error: (error as? AgentError)?.localizedDescription ?? error.localizedDescription)
        }
    }

    func truncate(_ url: URL, to n: Int) throws {
        let h = try FileHandle(forWritingTo: url); try h.truncate(atOffset: UInt64(n)); try h.close()
    }

    static func dayString(_ d: Date) -> String {
        var cal = Calendar(identifier: .gregorian); cal.timeZone = TimeZone(identifier: "UTC")!
        let c = cal.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d%02d%02d", c.year!, c.month!, c.day!)
    }

    func rollupFiles(_ nodeId: String) -> [URL] {
        let d = dir(nodeId)
        return ((try? fm.contentsOfDirectory(atPath: d.path)) ?? [])
            .filter { $0.hasPrefix("rollup-") && $0.hasSuffix(".jsonl") }.sorted().map { d.appendingPathComponent($0) }
    }

    // MARK: queries

    public func info(_ nodeId: String) -> CacheInfo? {
        guard Self.validNodeId(nodeId), let data = try? Data(contentsOf: dir(nodeId).appendingPathComponent("cache.json")) else { return nil }
        return try? JSONDecoder().decode(CacheInfo.self, from: data)
    }

    public func has(_ nodeId: String) -> Bool { info(nodeId) != nil }

    func records(_ nodeId: String, from: Int, to: Int) -> [RollupRecord] {
        let first = Self.dayString(Date(timeIntervalSince1970: TimeInterval(from)))
        let last = Self.dayString(Date(timeIntervalSince1970: TimeInterval(to)))
        let dec = JSONDecoder()
        var out: [RollupRecord] = []
        for url in rollupFiles(nodeId) {
            let day = String(url.lastPathComponent.dropFirst(7).prefix(8))
            guard day >= first, day <= last, let data = try? Data(contentsOf: url) else { continue }
            for line in data.split(separator: 10) where line.count > 2 {
                if let r = try? dec.decode(RollupRecord.self, from: Data(line)), r.t >= from, r.t <= to { out.append(r) }
            }
        }
        return out
    }

    public func series(_ nodeId: String, targets: [String], from: Int, to: Int, points: Int) -> [String: Series] {
        let s = HistoryMath.series(records(nodeId, from: from, to: to), targets: targets, from: from, to: to, points: points)
        return Dictionary(uniqueKeysWithValues: s.map { ($0.target, $0) })
    }

    public func incidents(_ nodeId: String, since: Int) -> [Incident] {
        guard Self.validNodeId(nodeId), let data = try? Data(contentsOf: dir(nodeId).appendingPathComponent("incidents.json")),
              let all = try? JSONDecoder().decode([Incident].self, from: data) else { return [] }
        return all.filter { ($0.endedAt ?? Int.max) >= since }.sorted { $0.startedAt > $1.startedAt }
    }

    public func summaries(_ nodeId: String, now: Int = Int(Date().timeIntervalSince1970)) -> [String: [SummaryWindow]] {
        guard let info = info(nodeId) else { return [:] }
        let ids = info.targets.map(\.id)
        return HistoryMath.summary(records(nodeId, from: now - 60 * 86400, to: now), targets: ids, now: now, incidents: incidents(nodeId, since: 0))
    }

    public func remove(_ nodeId: String) { if Self.validNodeId(nodeId) { try? fm.removeItem(at: dir(nodeId)) } }
}
