import { describe, expect, it } from "vitest";
import { ageText, chooseHolder, originAddress, planPairs, replicaBannerText, type PlanNode } from "./replication";
import type { PeerInfo, ReplicaInfo } from "./types";

const peer = (nodeId: string, lastError?: string): PeerInfo => ({ nodeId, name: nodeId, host: "x", port: 7878, lastError });
const node = (nodeId: string, peers: PeerInfo[] | null, extra: Partial<PlanNode> = {}): PlanNode =>
  ({ nodeId, name: nodeId.toUpperCase(), host: `10.0.0.${nodeId.charCodeAt(0) - 96}`, port: 7878, token: "t-" + nodeId, peers, ...extra });
const rep = (nodeId: string, syncedAt: number, dataThrough = 0): ReplicaInfo => ({ nodeId, name: nodeId, syncedAt, dataThrough });

describe("planPairs", () => {
  it("pairs every ordered pair when nothing exists", () => {
    const p = planPairs([node("a", []), node("b", [])]);
    expect(p.map((s) => `${s.holder.nodeId}<-${s.origin.nodeId}`)).toEqual(["a<-b", "b<-a"]);
  });
  it("is idempotent: healthy peers produce no steps", () => {
    expect(planPairs([node("a", [peer("b")]), node("b", [peer("a")])])).toEqual([]);
  });
  it("re-pairs entries whose lastError contains 401, not other errors", () => {
    const p = planPairs([node("a", [peer("b", "HTTP 401 unauthorized")]), node("b", [peer("a", "timeout")])]);
    expect(p.map((s) => `${s.holder.nodeId}<-${s.origin.nodeId}`)).toEqual(["a<-b"]);
  });
  it("skips old agents (peers null) in both roles", () => {
    expect(planPairs([node("a", []), node("b", null), node("c", [])]).map((s) => `${s.holder.nodeId}<-${s.origin.nodeId}`)).toEqual(["a<-c", "c<-a"]);
  });
  it("handles a single node", () => { expect(planPairs([node("a", [])])).toEqual([]); });
});

describe("originAddress", () => {
  it("prefers a Tailscale saved host, then a Tailscale extra address, then the saved host", () => {
    expect(originAddress({ host: "100.64.1.2", addrs: ["100.100.0.1"] })).toBe("100.64.1.2");
    expect(originAddress({ host: "192.168.1.5", addrs: ["fe80::1", "100.101.2.3"] })).toBe("100.101.2.3");
    expect(originAddress({ host: "192.168.1.5", addrs: ["10.0.0.9"] })).toBe("192.168.1.5");
    expect(originAddress({ host: "192.168.1.5" })).toBe("192.168.1.5");
  });
});

describe("chooseHolder", () => {
  it("picks the newest syncedAt, tie broken by dataThrough", () => {
    const nodes = [
      { nodeId: "b", reachable: true, replicas: [rep("a", 100, 50)] },
      { nodeId: "c", reachable: true, replicas: [rep("a", 200, 10)] },
      { nodeId: "d", reachable: true, replicas: [rep("a", 200, 90)] },
    ];
    expect(chooseHolder("a", nodes)?.holderId).toBe("d");
  });
  it("returns null when nobody holds a copy", () => {
    expect(chooseHolder("a", [{ nodeId: "b", reachable: true, replicas: [rep("c", 1)] }, { nodeId: "c", reachable: true, replicas: null }])).toBeNull();
  });
  it("ignores offline/unknown holders and the node itself", () => {
    const nodes = [
      { nodeId: "b", reachable: false, replicas: [rep("a", 999)] },
      { nodeId: "c", replicas: [rep("a", 999)] },
      { nodeId: "a", reachable: true, replicas: [rep("a", 999)] },
      { nodeId: "d", reachable: true, replicas: [rep("a", 5)] },
    ];
    expect(chooseHolder("a", nodes)?.holderId).toBe("d");
    expect(chooseHolder("a", nodes.slice(0, 3))).toBeNull();
  });
});

describe("age text", () => {
  it("formats minutes / hours / days", () => {
    expect(ageText(1000, 1030)).toBe("just now");
    expect(ageText(1000, 1000 + 180)).toBe("3 min");
    expect(ageText(1000, 1000 + 7300)).toBe("2 h");
    expect(ageText(1000, 1000 + 3 * 86400)).toBe("3 d");
    expect(ageText(1000, 500)).toBe("just now");
  });
  it("builds the banner text", () => {
    expect(replicaBannerText("Toronto", "Dhaka", 0, 180)).toBe("Showing Toronto history from Dhaka's copy · synced 3 min ago");
  });
});
