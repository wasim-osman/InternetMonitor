import Foundation
import Testing
@testable import IMCore

/// Runs against the real agents saved by the app (nodes.json). Opt in with IM_REPL=1. It pairs the first two nodes with each other
/// the same way the app does, waits for the first sync, then checks the copies against the origin's own numbers.
@Suite(.serialized) struct ReplicationLive {
    static var enabled: Bool { ProcessInfo.processInfo.environment["IM_REPL"] == "1" }

    @Test(.enabled(if: ReplicationLive.enabled)) func pairSyncAndParity() async throws {
        let nodes = NodeStore().load()
        try #require(nodes.count >= 2)
        let a = nodes[0], b = nodes[1]
        let ca = AgentClient(host: a.host, port: a.port, token: a.token), cb = AgentClient(host: b.host, port: b.port, token: b.token)
        let ia = try await ca.identity(), ib = try await cb.identity()
        let sa = try await ca.system(), sb = try await cb.system()
        func addr(_ s: SystemInfo, _ saved: SavedNode) -> String { s.tailscale?.selfIp ?? saved.host }
        for (h, o, oc, oSys, oSaved, oId) in [(ca, ia, cb, sb, b, ib), (cb, ib, ca, sa, a, ia)] {
            let peers = try await h.peers()
            if peers.first(where: { $0.nodeId == oId.nodeId }) == nil || peers.first(where: { $0.nodeId == oId.nodeId })!.hasAuthError {
                let tok = try await oc.replicaToken(name: o.displayName)
                try await h.putPeer(nodeId: oId.nodeId, name: oId.displayName, host: addr(oSys, oSaved), port: oSaved.port, token: tok.token)
            }
        }
        // wait for both first syncs
        var ok = false
        for _ in 0..<90 {
            let pa = try await ca.peers(), pb = try await cb.peers()
            if (pa.first?.lastOkAt ?? 0) > 0, (pb.first?.lastOkAt ?? 0) > 0 { ok = true; break }
            try await Task.sleep(for: .seconds(2))
        }
        let pa = try await ca.peers(), pb = try await cb.peers()
        print("peers on A:", pa, "\npeers on B:", pb)
        try #require(ok, "peers never synced")
        #expect(pa.first?.lastError == nil || pa.first?.lastError == "")
        #expect((pa.first?.bytes ?? 0) > 1000)

        // A holds a copy of B. Compare A's copy of B's series with B's own rollup-sourced series.
        let reps = try await ca.replicas()
        let copy = try #require(reps.first { $0.nodeId == ib.nodeId })
        print("A holds copy of B: synced", copy.syncedAt, "through", copy.dataThrough, "targets", copy.targets.count)
        let cfgB = try await cb.config()
        let ids = cfgB.targets.filter(\.enabled).map(\.id)
        let to = Int(Date().timeIntervalSince1970) - 600, from = to - 3 * 86400
        let own = try await cb.series(targets: ids, from: from, to: to, points: 300)
        let viaCopy = try await ca.replicaSeries(nodeId: ib.nodeId, targets: ids, from: from, to: to, points: 300)
        #expect(own.series.first?.source == "rollup")
        for (x, y) in zip(own.series, viaCopy.series) {
            #expect(x.target == y.target && x.stepSec == y.stepSec)
            #expect(x.points.map(\.t) == y.points.map(\.t), "bucket times differ for \(x.target)")
            let nx = x.points.reduce(0) { $0 + ($1.n ?? 0) }, ny = y.points.reduce(0) { $0 + ($1.n ?? 0) }
            #expect(nx == ny, "sample counts differ for \(x.target): \(nx) vs \(ny)")
        }

        // This Mac's cache: sync from the origin, and from the holder; both must agree with the origin's rollups.
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("imlive-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = HistoryCache(root: root)
        let r1 = await cache.sync(nodeId: ib.nodeId, nodeNameHint: "B", client: cb, viaHolder: false)
        print("cache sync from origin:", r1)
        #expect(r1.ok && r1.bytesAdded > 1000)
        let local = await cache.series(ib.nodeId, targets: ids, from: from, to: to, points: 300)
        for s in own.series {
            let l = try #require(local[s.target])
            #expect(l.points.map(\.t) == s.points.map(\.t), "cache bucket times differ for \(s.target)")
            let nx = s.points.reduce(0) { $0 + ($1.n ?? 0) }, nl = l.points.reduce(0) { $0 + ($1.n ?? 0) }
            #expect(nx == nl, "cache sample count differs for \(s.target)")
            // avg of avgs weighted by n must match to rounding
            for (p, q) in zip(s.points, l.points) { if let pa = p.avg, let qa = q.avg { #expect(abs(pa - qa) < 0.05, "avg \(pa) vs \(qa)") } }
        }
        let inc = await cache.incidents(ib.nodeId, since: 0)
        let ownInc = try await cb.incidents(since: 0, limit: 10000)
        #expect(inc.count == ownInc.count)
        let r2 = await cache.sync(nodeId: ib.nodeId, nodeNameHint: "B", client: cb, viaHolder: false)
        #expect(r2.ok && r2.bytesAdded < 200_000, "second sync must be incremental, added \(r2.bytesAdded)")
        // from the holder instead
        let root2 = FileManager.default.temporaryDirectory.appendingPathComponent("imlive2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root2) }
        let cache2 = HistoryCache(root: root2)
        let r3 = await cache2.sync(nodeId: ib.nodeId, nodeNameHint: "B", client: ca, viaHolder: true, holderName: "A")
        print("cache sync via holder:", r3)
        #expect(r3.ok && r3.bytesAdded > 1000)
        let sum = await cache2.summaries(ib.nodeId)
        #expect(!sum.isEmpty)
        print("offline summary sample:", sum.first.map { "\($0.key): \($0.value.map { "\($0.label) up=\($0.uptimePct ?? -1) avg=\($0.avgMs ?? -1)" })" } ?? "-")
    }
}
