import Foundation
import Testing
@testable import IMCore

private func node(_ id: String, reachable: Bool = true, peers: [PeerStatus]? = [], ts: String? = nil) -> ReplNode {
    ReplNode(id: id, name: id.uppercased(), host: "192.168.1.\(id.utf8.first!)", tailscaleIP: ts, reachable: reachable, peers: peers)
}
private func peer(_ id: String, err: String? = nil) -> PeerStatus { PeerStatus(nodeId: id, name: id, host: "x", lastError: err) }

@Test func planPairsBothWaysWhenNothingExists() {
    let l = Replication.missingLinks([node("a"), node("b")])
    #expect(Set(l.map { "\($0.holderId)<-\($0.originId)" }) == ["a<-b", "b<-a"])
}

@Test func planSkipsHealthyAndFlagsAuthErrors() {
    let nodes = [node("a", peers: [peer("b")]), node("b", peers: [peer("a", err: "http://x: HTTP 401 unauthorized")])]
    let l = Replication.missingLinks(nodes)
    #expect(l == [.init(holderId: "b", originId: "a")])          // a already has b; b's token for a is rejected
    let healthyWithOtherError = [node("a", peers: [peer("b", err: "timeout")]), node("b", peers: [peer("a")])]
    #expect(Replication.missingLinks(healthyWithOtherError).isEmpty)   // timeouts are transient: never mint new tokens for them
}

@Test func planIgnoresUnreachableAndUnsupportedNodes() {
    #expect(Replication.missingLinks([node("a"), node("b", reachable: false)]).isEmpty)
    #expect(Replication.missingLinks([node("a"), node("b", peers: nil)]).isEmpty)       // old agent: 404 on /v1/peers
    let three = Replication.missingLinks([node("a"), node("b"), node("c", reachable: false)])
    #expect(three.count == 2)
}

@Test func peerAddressPrefersTailscale() {
    #expect(Replication.address(of: node("a", ts: "100.100.0.1")) == "100.100.0.1")
    #expect(Replication.address(of: node("a")).hasPrefix("192.168."))
}

@Test func bestHolderPicksFreshestLiveCopy() {
    func h(_ holder: String, _ origin: String, synced: Int, through: Int, up: Bool = true) -> Replication.Holder {
        .init(holderId: holder, reachable: up, info: ReplicaInfo(nodeId: origin, name: origin, syncedAt: synced, dataThrough: through))
    }
    let list = [h("b", "a", synced: 100, through: 90), h("c", "a", synced: 200, through: 150), h("d", "a", synced: 900, through: 900, up: false), h("a", "a", synced: 999, through: 999), h("c", "z", synced: 999, through: 999)]
    #expect(Replication.bestHolder(for: "a", among: list)?.holderId == "c")      // not the dead d, not a itself, not another node's copy
    #expect(Replication.bestHolder(for: "a", among: [h("b", "a", synced: 5, through: 1, up: false)]) == nil)
    let tie = [h("b", "a", synced: 100, through: 50), h("c", "a", synced: 100, through: 80)]
    #expect(Replication.bestHolder(for: "a", among: tie)?.holderId == "c")
    #expect(Replication.bestHolder(for: "a", among: []) == nil)
}

@Test func ageText() {
    #expect(humanAge(5) == "5 s"); #expect(humanAge(180) == "3 min"); #expect(humanAge(7300) == "2 h"); #expect(humanAge(200_000) == "2 d")
    #expect(humanAge(-4) == "0 s")
}

private func rec(_ t: Int, _ target: String = "t1", n: Int = 30, fails: Int = 0, min: Double? = 10, avg: Double? = 20, max: Double? = 30, p95: Double? = 28, jit: Double? = 2) -> RollupRecord {
    RollupRecord(t: t, target: target, n: n, fails: fails, min: min, avg: avg, max: max, p95: p95, jit: jit)
}

@Test func rollupSeriesBucketsLikeTheAgent() {
    // 10 minutes, 5-minute buckets requested: 600 s span, 2 points -> 300 s want -> step 300
    let base = 1_700_000_040 - (1_700_000_040 % 300)
    var recs = (0..<10).map { rec(base + $0 * 60) }
    recs[3] = rec(base + 180, fails: 30, min: nil, avg: nil, max: nil, p95: nil, jit: nil)         // a fully failed minute
    recs[7] = rec(base + 420, fails: 15, min: 5, avg: 40, max: 90, p95: 80)                        // half failed
    let s = HistoryMath.series(recs, targets: ["t1", "nope"], from: base, to: base + 599, points: 2)
    #expect(s.count == 2 && s[1].points.isEmpty)
    let pts = s[0].points
    #expect(s[0].stepSec == 300 && pts.count == 2 && pts[0].t == base && pts[1].t == base + 300)
    #expect(pts[0].n == 150 && pts[0].loss == 20)                  // 30 of 150 failed
    #expect(pts[0].avg == 20 && pts[0].min == 10 && pts[0].max == 30)
    #expect(pts[1].n == 150 && pts[1].loss == 10 && pts[1].max == 90 && pts[1].min == 5)
    // success-weighted average: 4 minutes of 30 successes@20 + 1 minute of 15@40
    #expect(abs(pts[1].avg! - (4 * 30 * 20.0 + 15 * 40.0) / 135) < 1e-9)
}

@Test func allFailedBucketHasNoLatency() {
    let b = 1_700_000_000 - (1_700_000_000 % 60)
    let s = HistoryMath.series([rec(b, fails: 30, min: nil, avg: nil, max: nil, p95: nil, jit: nil)], targets: ["t1"], from: b, to: b + 59, points: 1)
    #expect(s[0].points.count == 1 && s[0].points[0].loss == 100 && s[0].points[0].avg == nil && s[0].points[0].p95 == nil)
}

@Test func weightedPercentile() {
    #expect(HistoryMath.weightedPercentile([10, 20, 30], [1, 1, 98], 95) == 30)
    #expect(HistoryMath.weightedPercentile([10, 20, 30], [98, 1, 1], 95) == 10)   // 98% of the weight sits at 10
    #expect(HistoryMath.weightedPercentile([10, 20, 30], [90, 6, 4], 95) == 20)
    #expect(HistoryMath.weightedPercentile([], [], 95) == nil)
}

@Test func summaryWindowsAndUptime() {
    let now = 1_700_100_000
    var recs: [RollupRecord] = []
    for m in 0..<120 { recs.append(rec(now - 7200 + m * 60)) }          // last 2 hours, one record a minute
    let down = Incident(id: "i", targetId: "t1", targetName: "T", kind: "down", startedAt: now - 3000, endedAt: now - 2400, detail: nil, peakMs: nil)
    let sum = HistoryMath.summary(recs, targets: ["t1"], now: now, incidents: [down])["t1"]!
    #expect(sum.count == 5)
    let h1 = sum[0], h24 = sum[1]
    #expect(h1.label == "1h" && h1.samples == 60 * 30)
    #expect(h24.samples == 120 * 30)
    #expect(h24.avgMs == 20 && h24.minMs == 10 && h24.maxMs == 30 && h24.lossPct == 0)
    // 600 s of downtime inside a ~7200 s covered span
    #expect(abs(h24.uptimePct! - (100 * (1 - 600.0 / Double(h24.seconds!)))) < 1e-6)
    #expect(abs(h1.uptimePct! - (100 * (1 - 600.0 / 3600))) < 1e-6)       // the incident (50..40 min ago) lies inside the last hour
}

@Test func cacheRejectsPathLikeNodeIds() async {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("imcache-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let c = HistoryCache(root: root)
    let r = await c.sync(nodeId: "../../etc", nodeNameHint: "x", client: AgentClient(host: "127.0.0.1", port: 1), viaHolder: false)
    #expect(!r.ok && r.error == "bad node id")
    #expect(await c.info("../x") == nil)
}
