// Classic topology: dependency-free layered SVG (the v0.5.0-lite renderer).
// Used when the interactive (React Flow) bundle can't load, or when the
// operator picks "Classic". The Routes and Services tables carry the same
// information in accessible form.

import { t } from "../i18n"
import { COLUMNS, columnTitle, statusText, type Graph, type GraphLink, type Traffic, edgeId, edgeTitle, edgeWidth, erroring, order, related, summary } from "./graph"

const SVG = "http://www.w3.org/2000/svg"
const NODE_H = 38
const GAP = 10
const TOP = 30

function el<K extends keyof SVGElementTagNameMap>(tag: K, attrs: Record<string, string | number> = {}): SVGElementTagNameMap[K] {
  const node = document.createElementNS(SVG, tag)
  for (const [k, v] of Object.entries(attrs)) node.setAttribute(k, String(v))
  return node
}

function truncate(text: string, px: number, charPx: number): string {
  const max = Math.max(4, Math.floor(px / charPx))
  return text.length > max ? text.slice(0, max - 1) + "…" : text
}

export function renderClassic(root: HTMLElement, host: HTMLElement, graph: Graph) {
    host.replaceChildren()
    if (graph.nodes.length === 0) {
      host.textContent = t("No routes yet. Start a container with edge.enable=true.")
      return
    }

    const width = Math.max(host.clientWidth || 900, 760)
    const layers = order(graph)
    const colW = width / COLUMNS.length
    const nodeW = colW - 36
    const rows = Math.max(...layers.map(l => l.length), 1)
    const height = TOP + rows * (NODE_H + GAP) + 6

    const svg = el("svg", { viewBox: `0 0 ${width} ${height}`, role: "img" })
    const nodeCount = graph.nodes.length
    svg.setAttribute("aria-label", `${summary(graph)} ${t("%{count} nodes.", { count: nodeCount })}`)

    const pos = new Map<string, { x: number; y: number }>()
    layers.forEach((layer, li) => {
      const x = li * colW + 18
      const offset = ((rows - layer.length) * (NODE_H + GAP)) / 2
      layer.forEach((n, i) => pos.set(n.id, { x, y: TOP + offset + i * (NODE_H + GAP) }))
      const title = el("text", { x, y: 14, class: "col-title" })
      title.textContent = columnTitle(li)
      svg.append(title)
    })

    const linkGroup = el("g")
    const links: { link: GraphLink; path: SVGPathElement }[] = []
    for (const link of graph.links) {
      const a = pos.get(link.from), b = pos.get(link.to)
      if (!a || !b) continue
      const x1 = a.x + nodeW, y1 = a.y + NODE_H / 2, x2 = b.x, y2 = b.y + NODE_H / 2
      const mx = (x1 + x2) / 2
      const path = el("path", { d: `M${x1},${y1} C${mx},${y1} ${mx},${y2} ${x2},${y2}`, class: "link", "data-edge": edgeId(link.from, link.to) })
      path.append(el("title"))
      linkGroup.append(path)
      links.push({ link, path })
    }
    svg.append(linkGroup)

    const nodes = new Map<string, SVGGElement>()
    for (const layer of layers) {
      for (const n of layer) {
        const p = pos.get(n.id)!
        const g = el("g", { class: "node", transform: `translate(${p.x},${p.y})` })
        g.append(el("rect", { width: nodeW, height: NODE_H, rx: 7 }))
        g.append(el("circle", { cx: 12, cy: NODE_H / 2, r: 4, class: `dot-${n.status}` }))
        const label = el("text", { x: 24, y: n.sublabel ? 16 : NODE_H / 2 + 4, class: "label" })
        label.textContent = truncate(n.label, nodeW - 32, 6.8)
        g.append(label)
        if (n.sublabel) {
          const sub = el("text", { x: 24, y: 30, class: "sublabel" })
          sub.textContent = truncate(n.sublabel, nodeW - 32, 6)
          g.append(sub)
        }
        const tip = el("title")
        tip.textContent = [n.label, n.sublabel, n.status !== "ok" ? t("status: %{status}", { status: statusText(n.status) }) : ""].filter(Boolean).join(" · ")
        g.append(tip)
        g.addEventListener("pointerenter", () => focus(n.id))
        g.addEventListener("pointerleave", () => focus(null))
        nodes.set(n.id, g)
        svg.append(g)
      }
    }

    const focus = (id: string | null) => {
      root.classList.toggle("has-focus", id !== null)
      const on = id ? related(graph, id) : new Set<string>()
      nodes.forEach((g, nid) => g.classList.toggle("on", on.has(nid)))
      for (const { link, path } of links) path.classList.toggle("on", on.has(link.from) && on.has(link.to))
    }

    host.append(svg)
}

// Live traffic on the links: width for rate, colour for 5xx, a title for both.
export function classicTraffic(canvas: HTMLElement, traffic: Traffic) {
  canvas.querySelectorAll<SVGPathElement>("path[data-edge]").forEach(path => {
    const id = path.dataset.edge!
    const t = traffic[id]
    const busy = !!t && t.rps > 0
    path.classList.toggle("busy", busy)
    path.classList.toggle("erroring", erroring(t))
    path.style.strokeWidth = busy ? String(edgeWidth(t.rps)) : ""
    const title = path.querySelector("title")
    if (title) title.textContent = edgeTitle(id, t)
  })
}
