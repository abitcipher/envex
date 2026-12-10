// Graph data shared by both topology renderers (interactive and classic).

export type Status = "ok" | "warning" | "error"
export type GraphNode = { id: string; layer: number; label: string; sublabel?: string; status: Status; href?: string }
export interface GraphLink { from: string; to: string }
export interface Graph { nodes: GraphNode[]; links: GraphLink[] }

import { t } from "../i18n"

// Column ids are the English msgids; show them with `t` (or `columnTitle`).
export const COLUMNS = ["Hosts", "Routes", "Services", "Endpoints"]
const SINGULAR = ["Host", "Route", "Service", "Endpoint"]

/** A column's heading, in the console's language. */
export const columnTitle = (layer: number) => t(COLUMNS[layer])
/** One node's kind (singular), in the console's language. */
export const kindTitle = (layer: number) => t(SINGULAR[layer])

const STATUS = { ok: "healthy", warning: "draining", error: "no healthy endpoint" } as const
/** A node's status, in the console's language. */
export const statusText = (s: string) => t(STATUS[s as keyof typeof STATUS] ?? s)

// Live traffic per link ("from->to"), pushed by the server once a second.
// Hosts→routes carry the route's traffic, routes→services the pair's.
// (Envoy reports no traffic per endpoint, so those links carry none.)
export type EdgeTraffic = { rps: number; err: number }
export type Traffic = Record<string, EdgeTraffic>

export const edgeId = (from: string, to: string) => `${from}->${to}`

// Wider = busier, on a log scale: 1 req/s ≈ 1.9, 10 ≈ 2.8, 100+ ≈ 4.
export const edgeWidth = (rps: number) => 1.5 + Math.min(2.5, Math.log10(1 + rps) * 1.25)

// A 5xx share above 1% colours the link.
export const erroring = (t: EdgeTraffic | undefined) => !!t && t.err > 0.01

export function edgeTitle(id: string, tr: EdgeTraffic | undefined): string {
  const [from, to] = id.split("->").map(s => s.replace(/^[a-z]:/, ""))
  if (!tr || tr.rps === 0) return t("%{from} → %{to}: no traffic in the last 10 s", { from, to })
  const rps = tr.rps < 0.1 ? "<0.1" : tr.rps < 100 ? tr.rps.toFixed(1) : Math.round(tr.rps).toString()
  const err = (tr.err * 100).toFixed(tr.err < 0.1 ? 1 : 0)
  return t("%{from} → %{to}: %{rps} req/s, %{err}% 5xx", { from, to, rps, err })
}

// Order each layer by the mean position of its neighbours in the previous
// layer (one barycentre pass). This removes most edge crossings.
export function order(graph: Graph): GraphNode[][] {
  const layers: GraphNode[][] = COLUMNS.map(() => [])
  for (const n of graph.nodes) layers[n.layer]?.push(n)
  const parents = new Map<string, string[]>()
  for (const l of graph.links) parents.set(l.to, [...(parents.get(l.to) ?? []), l.from])

  for (let i = 1; i < layers.length; i++) {
    const pos = new Map(layers[i - 1].map((n, idx) => [n.id, idx]))
    const score = (n: GraphNode) => {
      const ps = (parents.get(n.id) ?? []).map(p => pos.get(p)).filter((x): x is number => x !== undefined)
      return ps.length ? ps.reduce((a, b) => a + b, 0) / ps.length : Number.MAX_SAFE_INTEGER
    }
    layers[i].sort((a, b) => score(a) - score(b) || a.label.localeCompare(b.label))
  }
  return layers
}

// Everything reachable upstream and downstream of `id`.
export function related(graph: Graph, id: string): Set<string> {
  const out = new Set([id])
  const walk = (forward: boolean) => {
    const stack = [id]
    while (stack.length) {
      const cur = stack.pop()!
      for (const l of graph.links) {
        const next = forward ? (l.from === cur ? l.to : null) : (l.to === cur ? l.from : null)
        if (next && !out.has(next)) { out.add(next); stack.push(next) }
      }
    }
  }
  walk(true)
  walk(false)
  return out
}

export function summary(graph: Graph): string {
  const layers = order(graph)
  const parts = layers.map((l, i) => `${columnTitle(i)}: ${l.length}`).join(", ")
  return t("Topology: %{parts}.", { parts })
}
