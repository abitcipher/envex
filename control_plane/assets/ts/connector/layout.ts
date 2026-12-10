// "Tidy up": blocks in columns, left to right in the order a request takes
// (domains, paths, policies and sign-in, services, containers). Within a
// column, blocks follow the rows of what points at them, which keeps lines
// from crossing in the usual cases. No dependency, a few dozen lines.

import type { Edge, Node } from "@xyflow/react"

const COLUMN: Record<string, number> = { tcp: 0, udp: 0, domain: 0, path: 1, policy: 2, auth: 2, transform: 2, middleware: 2, service: 3, container: 4, external: 4, redirect: 4 }
const COL_W = 290
const GAP = 28

export function tidy(nodes: Node[], edges: Edge[]): Node[] {
  const own = nodes.filter(n => n.type !== "locked")
  const into = new Map<string, string[]>()
  for (const e of edges) into.set(e.target, [...(into.get(e.target) ?? []), e.source])

  // Column: by kind, pushed right behind whatever points at it (chains of
  // policies get a column each).
  const col = new Map<string, number>()
  const colOf = (id: string, seen = new Set<string>()): number => {
    if (col.has(id)) return col.get(id)!
    const n = own.find(x => x.id === id)
    let c = COLUMN[n?.type ?? ""] ?? 0
    if (!seen.has(id)) {
      seen.add(id)
      for (const s of into.get(id) ?? []) c = Math.max(c, colOf(s, seen) + 1)
    }
    col.set(id, c)
    return c
  }
  own.forEach(n => colOf(n.id))
  const last = Math.max(0, ...own.filter(n => n.type === "container" || n.type === "external").map(n => col.get(n.id)!))
  own.forEach(n => { if (n.type === "container" || n.type === "external") col.set(n.id, last) })

  // Column by column: each block lines up with what points at it, then is
  // pushed down below the block above it (real heights, so a tall Domain
  // block with its checks never overlaps the next one).
  const y = new Map<string, number>()
  const height = (n: Node) => n.measured?.height ?? 80
  const columns = [...new Set(own.map(n => col.get(n.id)!))].sort((a, b) => a - b)
  for (const c of columns) {
    const wanted = (n: Node) => {
      const parents = (into.get(n.id) ?? []).map(p => y.get(p)).filter((v): v is number => v !== undefined)
      return parents.length ? parents.reduce((a, b) => a + b, 0) / parents.length : n.position.y
    }
    let bottom = -Infinity
    for (const n of own.filter(m => col.get(m.id) === c).sort((a, b) => wanted(a) - wanted(b))) {
      const top = Math.max(wanted(n), bottom === -Infinity ? 0 : bottom + GAP)
      y.set(n.id, top)
      bottom = top + height(n)
    }
  }

  // Start at the top: the smallest y becomes 0.
  const minY = Math.min(0, ...[...y.values()])
  return nodes.map(n =>
    n.type === "locked" ? n : { ...n, position: { x: col.get(n.id)! * COL_W, y: Math.round(y.get(n.id)! - minY) } },
  )
}
