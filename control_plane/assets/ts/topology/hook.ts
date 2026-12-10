// Topology hook. The view is a browser preference chosen on /settings
// (Envex.Settings "topology_view") and rendered by the server as data-mode:
//   interactive: React Flow (xyflow) + shadcn/ui, loaded as a lazy chunk
//   classic:     dependency-free SVG (the v0.5.0-lite renderer)
// If the interactive chunk fails to load, the hook falls back to classic and
// says so, so the overview always works.

import type { Graph, Traffic } from "./graph"
import { renderClassic, classicTraffic } from "./classic"
import { loadStrings, t } from "../i18n"

type Renderer = { render(graph: Graph): void; traffic(t: Traffic): void; destroy(): void }

interface HookContext {
  el: HTMLElement
  handleEvent(event: string, cb: (payload: any) => void): void
  graph: Graph
  graphKey: string
  traffic: Traffic
  renderer?: Renderer
  destroyed_?: boolean
  start(): Promise<void>
}

export const Topology = {
  mounted(this: HookContext) {
    loadStrings(this.el)
    this.graphKey = this.el.dataset.graph ?? '{"nodes":[],"links":[]}'
    this.graph = JSON.parse(this.graphKey)
    this.traffic = {}

    // Live traffic (once a second while there is any): edges only, no re-layout.
    this.handleEvent("topology:traffic", ({ edges }: { edges: Traffic }) => {
      this.traffic = edges
      this.renderer?.traffic(edges)
    })

    // Skip identical graphs: re-rendering them restarts edge animations.
    this.handleEvent("topology", (graph: Graph) => {
      const key = JSON.stringify(graph)
      if (key === this.graphKey) return
      this.graphKey = key
      this.graph = graph
      this.renderer?.render(graph)
      this.renderer?.traffic(this.traffic)
    })

    this.start()
  },

  async start(this: HookContext) {
    const canvas = this.el.querySelector<HTMLElement>("[data-canvas]")!
    const note = this.el.querySelector<HTMLElement>("[data-topology-note]")

    if (this.el.dataset.mode !== "classic") {
      try {
        const { mount } = await import("./flow")
        if (this.destroyed_) return
        this.renderer = mount(canvas)
      } catch (e) {
        console.warn("envex: interactive topology unavailable, using classic", e)
        if (note) note.textContent = t("The interactive view failed to load; showing the classic view.")
      }
    }
    if (!this.renderer) {
      this.renderer = {
        render: graph => renderClassic(this.el, canvas, graph),
        traffic: t => classicTraffic(canvas, t),
        destroy: () => canvas.replaceChildren(),
      }
    }
    this.renderer.render(this.graph)
    this.renderer.traffic(this.traffic)
  },

  destroyed(this: HookContext) {
    this.destroyed_ = true
    this.renderer?.destroy()
  },
}
