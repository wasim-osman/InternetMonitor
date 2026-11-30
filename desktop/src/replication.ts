// Pure replication logic (docs/API.md "Replication"): peer pairing plan, holder choice, age text.
import { isTailscaleIP } from "./fmt";
import type { PeerInfo, ReplicaInfo } from "./types";

/** A reachable, paired node as seen by the planner. `peers === null` = agent too old (404) / not allowed. */
export interface PlanNode {
  nodeId: string;
  name: string;
  host: string;
  port: number;
  token: string;
  /** Other addresses of this node (system.tailscale.selfIp, interface addrs). */
  addrs?: string[];
  peers: PeerInfo[] | null;
}

export interface PairStep { holder: PlanNode; origin: PlanNode }

/** Address of `origin` as seen from a holder: prefer its Tailscale (100.64.0.0/10) address, else the saved host. */
export function originAddress(origin: Pick<PlanNode, "host" | "addrs">): string {
  if (isTailscaleIP(origin.host)) return origin.host;
  return (origin.addrs ?? []).find(isTailscaleIP) ?? origin.host;
}

/** Ordered pairs (holder pulls from origin) whose peer entry is missing or failing with 401. */
export function planPairs(nodes: PlanNode[]): PairStep[] {
  const out: PairStep[] = [];
  for (const holder of nodes) {
    if (holder.peers === null) continue;
    for (const origin of nodes) {
      if (origin.nodeId === holder.nodeId || origin.peers === null) continue;
      const p = holder.peers.find((x) => x.nodeId === origin.nodeId);
      if (!p || (p.lastError ?? "").includes("401")) out.push({ holder, origin });
    }
  }
  return out;
}

export interface HolderNode { nodeId: string; reachable?: boolean; replicas?: ReplicaInfo[] | null }
export interface HolderChoice { holderId: string; replica: ReplicaInfo }

/** Best live holder of a copy of `nodeId`: newest syncedAt, tie newest dataThrough. Null if none. */
export function chooseHolder(nodeId: string, nodes: HolderNode[]): HolderChoice | null {
  let best: HolderChoice | null = null;
  for (const h of nodes) {
    if (h.nodeId === nodeId || h.reachable !== true) continue;
    const r = h.replicas?.find((x) => x.nodeId === nodeId);
    if (!r) continue;
    if (!best || r.syncedAt > best.replica.syncedAt || (r.syncedAt === best.replica.syncedAt && r.dataThrough > best.replica.dataThrough)) best = { holderId: h.nodeId, replica: r };
  }
  return best;
}

/** "just now" / "3 min" / "2 h" / "4 d" (no "ago": the banner adds it). */
export function ageText(unix: number, now = Date.now() / 1000): string {
  const d = Math.max(0, now - unix);
  if (d < 60) return "just now";
  if (d < 3600) return `${Math.floor(d / 60)} min`;
  if (d < 86400) return `${Math.floor(d / 3600)} h`;
  return `${Math.floor(d / 86400)} d`;
}

export const replicaBannerText = (node: string, holder: string, syncedAt: number, now = Date.now() / 1000) => {
  const a = ageText(syncedAt, now);
  return `Showing ${node} history from ${holder}'s copy · synced ${a === "just now" ? a : a + " ago"}`;
};
