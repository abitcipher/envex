// Interactive topology: React Flow (xyflow) with shadcn/ui nodes.
// Loaded as a separate chunk by the Topology hook, so pages without a
// topology never download React. Pan, zoom, path tracing on hover or
// keyboard focus. Each node links to the page that explains it.
//
// Performance rule: hovering must not re-render <ReactFlow> or its parent.
// A re-render there re-applies every node's style and re-creates every
// edge's <svg>, which restarts the edge animations (a visible flicker). So:
// * the layout is computed only when the graph changes;
// * the hover highlight lives in a small external store, and only the custom
//   node and edge components subscribe to it (useSyncExternalStore).

import { createContext, memo, useContext, useMemo, useSyncExternalStore } from "react"
import { createRoot, type Root } from "react-dom/client"
import {
  Background, BackgroundVariant, Controls, Handle, MiniMap, Position, ReactFlow, getBezierPath,
  type Edge, type EdgeProps, type Node, type NodeProps,
} from "@xyflow/react"
import { Card } from "@/components/ui/card"
import { Badge } from "@/components/ui/badge"
import { Tooltip, TooltipContent, TooltipProvider, TooltipTrigger } from "@/components/ui/tooltip"
import { cn } from "@/lib/utils"
import { t } from "../i18n"
import { COLUMNS, columnTitle, kindTitle, statusText, type EdgeTraffic, type Graph, type GraphNode, type Traffic, edgeTitle, edgeWidth, erroring, order, related, summary } from "./graph"

const NODE_W = 200
const NODE_H = 52
const COL_GAP = 64
const ROW_GAP = 14

type EnvexFlowNode = Node<GraphNode, "envex">
type ColumnNode = Node<{ title: string }, "column">
type EnvexFlowEdge = Edge<{ draining: boolean }, "envex">

const dot = { ok: "bg-success", warning: "bg-warning", error: "bg-error" } as const

// Hover/focus highlight, outside React state so <ReactFlow> never re-renders.
class HighlightStore {
  private lit: Set<string> | null = null
  private listeners = new Set<() => void>()
  graph: Graph = { nodes: [], links: [] }

  subscribe = (cb: () => void) => { this.listeners.add(cb); return () => { this.listeners.delete(cb) } }
  get = () => this.lit
  focus = (id: string | null) => {
    const next = id ? related(this.graph, id) : null
    if (next === null && this.lit === null) return
    this.lit = next
    this.listeners.forEach(cb => cb())
  }
}

const StoreContext = createContext(new HighlightStore())

// Live traffic per edge, outside React state too: a tick re-renders only
// the edges whose figures changed, never the graph.
class TrafficStore {
  private traffic: Traffic = {}
  private listeners = new Set<() => void>()
  subscribe = (cb: () => void) => { this.listeners.add(cb); return () => { this.listeners.delete(cb) } }
  get = () => this.traffic
  set = (t: Traffic) => { this.traffic = t; this.listeners.forEach(cb => cb()) }
}

const TrafficContext = createContext(new TrafficStore())

function useEdgeTraffic(id: string): EdgeTraffic | undefined {
  const store = useContext(TrafficContext)
  const key = useSyncExternalStore(store.subscribe, () => {
    const t = store.get()[id]
    return t ? `${t.rps}|${t.err}` : ""
  })
  if (!key) return undefined
  const [rps, err] = key.split("|").map(Number)
  return { rps, err }
}

function useHighlight(): [Set<string> | null, HighlightStore] {
  const store = useContext(StoreContext)
  return [useSyncExternalStore(store.subscribe, store.get), store]
}

const EnvexNode = memo(function EnvexNode({ id, data }: NodeProps<EnvexFlowNode>) {
  const [lit, store] = useHighlight()
  const on = !!lit?.has(id)
  const dim = !!lit && !on

  const body = (
    <Card
      className={cn(
        "h-[52px] w-[200px] justify-center gap-0 px-3 py-0 transition-[opacity,border-color] duration-150",
        on && "border-primary",
        dim && "opacity-35",
      )}
    >
      <div className="flex min-w-0 items-center gap-2">
        <span className={cn("size-2 shrink-0 rounded-full", dot[data.status])} aria-hidden="true" />
        <span className="truncate text-[13px] font-medium">{data.label}</span>
        {data.status !== "ok" && (
          <Badge variant={data.status === "error" ? "destructive" : "warning"} className="ms-auto px-1.5 py-0 text-[10px]">
            {statusText(data.status)}
          </Badge>
        )}
      </div>
      {data.sublabel && <div className="text-muted-foreground truncate ps-4 text-[11px]">{data.sublabel}</div>}
    </Card>
  )

  return (
    <>
      {data.layer > 0 && <Handle type="target" position={Position.Left} isConnectable={false} className="!opacity-0" />}
      <Tooltip>
        <TooltipTrigger asChild>
          {data.href ? (
            // LiveView handles data-phx-link globally: client-side navigation.
            <a
              href={data.href}
              onFocus={() => store.focus(id)}
              onBlur={() => store.focus(null)}
              data-phx-link="redirect"
              data-phx-link-state="push"
              className="block rounded-xl focus-visible:outline-2 focus-visible:outline-primary"
            >
              {body}
            </a>
          ) : (
            body
          )}
        </TooltipTrigger>
        {/* pointer-events-none: the tooltip must not steal the hover from the node */}
        <TooltipContent side="bottom" className="pointer-events-none">
          <span className="font-mono">{data.label}</span>
          {data.sublabel && <span className="block opacity-75">{data.sublabel}</span>}
          <span className="block opacity-75">{kindTitle(data.layer)} · {statusText(data.status)}</span>
        </TooltipContent>
      </Tooltip>
      {data.layer < COLUMNS.length - 1 && <Handle type="source" position={Position.Right} isConnectable={false} className="!opacity-0" />}
    </>
  )
})

const EnvexEdge = memo(function EnvexEdge(props: EdgeProps<EnvexFlowEdge>) {
  const [lit] = useHighlight()
  const [path] = getBezierPath(props)
  const on = !!lit && lit.has(props.source) && lit.has(props.target)
  const t = useEdgeTraffic(props.id)
  const busy = !!t && t.rps > 0
  return (
    <path
      d={path}
      fill="none"
      style={busy ? { strokeWidth: edgeWidth(t.rps) } : undefined}
      className={cn(
        "react-flow__edge-path",
        on && "lit",
        !!lit && !on && "dim",
        props.data?.draining && "draining",
        busy && "busy",
        erroring(t) && "erroring",
      )}
    >
      <title>{edgeTitle(props.id, t)}</title>
    </path>
  )
})

const ColumnTitle = memo(function ColumnTitle({ data }: NodeProps<ColumnNode>) {
  return <div className="text-muted-foreground text-[11px] font-medium uppercase tracking-wider">{data.title}</div>
})

// Module-level constants: React Flow warns about (and re-processes) new
// nodeTypes/edgeTypes objects on every render.
const nodeTypes = { envex: EnvexNode, column: ColumnTitle }
const edgeTypes = { envex: EnvexEdge }
const fitViewOptions = { padding: 0.08, maxZoom: 1 }
const proOptions = { hideAttribution: true }

function layout(graph: Graph): { nodes: (EnvexFlowNode | ColumnNode)[]; edges: EnvexFlowEdge[] } {
  const layers = order(graph)
  const rows = Math.max(...layers.map(l => l.length), 1)
  const nodes: (EnvexFlowNode | ColumnNode)[] = []

  layers.forEach((layer, li) => {
    const x = li * (NODE_W + COL_GAP)
    const offset = ((rows - layer.length) * (NODE_H + ROW_GAP)) / 2
    nodes.push({ id: `col:${li}`, type: "column", position: { x, y: -36 }, data: { title: columnTitle(li) }, selectable: false, focusable: false, draggable: false })
    layer.forEach((n, i) =>
      nodes.push({
        id: n.id,
        type: "envex",
        position: { x, y: offset + i * (NODE_H + ROW_GAP) },
        data: n,
        ariaLabel: `${kindTitle(n.layer)} ${n.label}${n.sublabel ? `, ${n.sublabel}` : ""}, ${statusText(n.status)}`,
        draggable: false,
        connectable: false,
        // The inner link is the tab stop; avoid a second one on the wrapper.
        focusable: !n.href,
      }),
    )
  })

  const status = new Map(graph.nodes.map(n => [n.id, n.status]))
  const edges: EnvexFlowEdge[] = graph.links.map(l => {
    const draining = status.get(l.to) === "warning"
    return {
      id: `${l.from}->${l.to}`,
      type: "envex",
      source: l.from,
      target: l.to,
      data: { draining },
      // Moving dashes = traffic can flow; static dashes = draining.
      animated: !draining && status.get(l.to) !== "error",
      focusable: false,
      selectable: false,
    }
  })

  return { nodes, edges }
}

function TopologyFlow({ graph, traffic }: { graph: Graph; traffic: TrafficStore }) {
  const store = useMemo(() => new HighlightStore(), [])
  store.graph = graph
  // Depends on the graph only, never on hover state (see the header comment).
  const { nodes, edges } = useMemo(() => layout(graph), [graph])
  // Re-fit only when the set of nodes changes, not on every health update.
  const shape = useMemo(() => graph.nodes.map(n => n.id).sort().join("|"), [graph])
  const rows = useMemo(() => Math.max(...order(graph).map(l => l.length), 1), [graph])
  // Tall enough for the graph at ~80% zoom, within sensible bounds.
  const height = Math.min(Math.max(rows * 56 + 110, 260), 620)
  const reduceMotion = typeof matchMedia !== "undefined" && matchMedia("(prefers-reduced-motion: reduce)").matches
  const handlers = useMemo(
    () => ({
      onNodeMouseEnter: (_: unknown, n: Node) => { if (n.type === "envex") store.focus(n.id) },
      onNodeMouseLeave: () => store.focus(null),
    }),
    [store],
  )

  return (
    <TooltipProvider>
      <TrafficContext.Provider value={traffic}>
      <StoreContext.Provider value={store}>
        <div dir="ltr" className={cn("ex-flow w-full", reduceMotion && "reduce-motion")} style={{ height }} role="figure" aria-label={summary(graph)}>
          <ReactFlow
            key={shape}
            nodes={nodes}
            edges={edges}
            nodeTypes={nodeTypes}
            edgeTypes={edgeTypes}
            fitView
            fitViewOptions={fitViewOptions}
            minZoom={0.2}
            maxZoom={1.75}
            nodesDraggable={false}
            nodesConnectable={false}
            elementsSelectable={false}
            onNodeMouseEnter={handlers.onNodeMouseEnter}
            onNodeMouseLeave={handlers.onNodeMouseLeave}
            proOptions={proOptions}
          >
            <Background variant={BackgroundVariant.Dots} gap={18} size={1} />
            {graph.nodes.length > 24 && (
              <MiniMap pannable zoomable ariaLabel={t("Topology minimap")} nodeStrokeWidth={2} nodeBorderRadius={8} style={{ width: 160, height: 100 }} />
            )}
            <Controls showInteractive={false} position="top-right" orientation="horizontal" />
          </ReactFlow>
        </div>
      </StoreContext.Provider>
      </TrafficContext.Provider>
    </TooltipProvider>
  )
}

export function mount(el: HTMLElement): { render(graph: Graph): void; traffic(t: Traffic): void; destroy(): void } {
  const root: Root = createRoot(el)
  const traffic = new TrafficStore()
  return {
    render: graph => root.render(<TopologyFlow graph={graph} traffic={traffic} />),
    traffic: t => traffic.set(t),
    destroy: () => root.unmount(),
  }
}
