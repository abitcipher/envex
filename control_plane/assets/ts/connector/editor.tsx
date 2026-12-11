// Connector editor: React Flow canvas between a palette and an inspector.
//
// The document is what React Flow's toObject() gives (nodes, edges,
// viewport), kept to the fields the server reads. Every change is saved as
// the draft (debounced); Apply asks the server what would change in Envoy,
// shows it, then makes it live. The server's view state (palette, per-block
// status, locked routes) arrives through setState and never rebuilds the
// graph.

import { useCallback, useEffect, useMemo, useRef, useState, useSyncExternalStore } from "react"
import { createRoot, type Root } from "react-dom/client"
import {
  Background, BackgroundVariant, Controls, MiniMap, ReactFlow, ReactFlowProvider, addEdge, useEdgesState,
  useNodesState, useReactFlow, type Connection, type Edge, type IsValidConnection, type Node,
} from "@xyflow/react"
import { CheckCircle2, Download, History, LayoutGrid, Loader2, Redo2, Rocket, Undo2 } from "lucide-react"
import { cn } from "@/lib/utils"
import { SPEC, newId } from "./blocks"
import { Inspector } from "./inspector"
import { ApiContext, ViewContext, nodeTypes } from "./nodes"
import { tidy } from "./layout"
import { DND_TYPE, Palette, type Drop } from "./palette"
import { TEMPLATES } from "./templates"
import { t } from "../i18n"
import type { Allowed, Api, BlockType, Doc, Preview, Version, ViewState } from "./types"

// ── external store for the server's view state ─────────────────────────────

class Store<T> {
  private listeners = new Set<() => void>()
  constructor(private value: T) {}
  subscribe = (cb: () => void) => { this.listeners.add(cb); return () => { this.listeners.delete(cb) } }
  get = () => this.value
  set = (v: T) => { this.value = v; this.listeners.forEach(cb => cb()) }
}

// ── document ⇄ React Flow ──────────────────────────────────────────────────

const toFlowNodes = (doc: Doc): Node[] =>
  (doc.nodes ?? []).map(n => ({ id: n.id, type: n.type, position: n.position ?? { x: 0, y: 0 }, data: n.data ?? {} }))

// A service's copies (its "mirror" handle) are drawn dashed, with a label.
const MIRROR = "mirror"
const flowEdge = (e: { id: string; source: string; target: string; sourceHandle?: string | null }): Edge =>
  e.sourceHandle === MIRROR
    ? { id: e.id, source: e.source, target: e.target, sourceHandle: MIRROR, label: t("copies"),
        style: { strokeDasharray: "6 4" }, labelStyle: { fontSize: 11 } }
    : { id: e.id, source: e.source, target: e.target }

const toFlowEdges = (doc: Doc): Edge[] => (doc.edges ?? []).map(flowEdge)

const docEdge = (e: Edge) =>
  e.sourceHandle === MIRROR
    ? { id: e.id, source: e.source, target: e.target, sourceHandle: MIRROR }
    : { id: e.id, source: e.source, target: e.target }

/** Only what the server reads; locked blocks are views, never saved. */
function toDoc(nodes: Node[], edges: Edge[], viewport: Doc["viewport"]): Doc {
  const kept = nodes.filter(n => n.type !== "locked")
  const ids = new Set(kept.map(n => n.id))
  return {
    nodes: kept.map(n => ({ id: n.id, type: n.type as BlockType, position: n.position, data: n.data as any })),
    edges: edges.filter(e => ids.has(e.source) && ids.has(e.target)).map(docEdge),
    viewport,
  }
}

const SAVE_MS = 600
const HISTORY_MS = 350
const HISTORY_MAX = 100

/** What a save compares: blocks, settings, layout and connections (not the viewport). */
const content = (d: Doc) => JSON.stringify({ nodes: d.nodes ?? [], edges: d.edges ?? [] })

interface Incoming { doc: Doc; rev: number; note?: string; sync?: boolean }
interface Props { doc: Doc; rev: number; store: Store<ViewState>; allowed: Allowed; api: Api; docs: Store<Incoming | null> }

function Editor({ doc, rev, store, allowed, api, docs }: Props) {
  const view = useSyncExternalStore(store.subscribe, store.get)
  const ro = !!view.read_only
  const replaced = useSyncExternalStore(docs.subscribe, docs.get)
  const rf = useReactFlow()
  const [nodes, setNodes, onNodesChange] = useNodesState<Node>(toFlowNodes(doc))
  const [edges, setEdges, onEdgesChange] = useEdgesState<Edge>(toFlowEdges(doc))
  const [selected, setSelected] = useState<string | null>(null)
  const [showLocked, setShowLocked] = useState(false)
  const [saving, setSaving] = useState<"idle" | "pending" | "saved">("idle")
  const [preview, setPreview] = useState<Preview | null>(null)
  // Addresses that stop working must be confirmed before Apply.
  const [lostOk, setLostOk] = useState(false)
  const [busy, setBusy] = useState(false)
  const [versions, setVersions] = useState<Version[] | null>(null)
  const [note, setNote] = useState<string | null>(null)
  // Set below, once the current document can be read; locked blocks call it.
  const importRef = useRef<(names: string[]) => void>(() => {})
  const dialog = useRef<HTMLDialogElement>(null)
  const wrapper = useRef<HTMLDivElement>(null)
  // The draft revision this editor works on, and what it last saved.
  const revRef = useRef(rev)
  const saved = useRef(content(toDoc(toFlowNodes(doc), toFlowEdges(doc), doc.viewport)))
  // Undo/redo: snapshots of the content (blocks, settings, layout, links).
  const history = useRef({ past: [] as string[], future: [] as string[], current: saved.current })
  const [, setHistoryTick] = useState(0)

  // Another window changed the draft, or a version was restored: show it.
  useEffect(() => {
    if (!replaced) return
    // A reconnect with the same content: just continue on the new revision.
    if (replaced.sync) {
      const body = content(toDoc(toFlowNodes(replaced.doc), toFlowEdges(replaced.doc), replaced.doc.viewport))
      revRef.current = replaced.rev
      if (body === saved.current) return
    }
    revRef.current = replaced.rev
    saved.current = content(toDoc(toFlowNodes(replaced.doc), toFlowEdges(replaced.doc), replaced.doc.viewport))
    setNodes(toFlowNodes(replaced.doc)); setEdges(toFlowEdges(replaced.doc)); setSelected(null)
    history.current = { past: [], future: [], current: saved.current }
    setHistoryTick(x => x + 1)
    if (replaced.note) {
      setNote(replaced.note)
      const timer = setTimeout(() => setNote(null), 6000)
      return () => clearTimeout(timer)
    }
  }, [replaced])

  // Locked routes (labels, files): a read-only column left of the drawing.
  useEffect(() => {
    setNodes(ns => {
      const own = ns.filter(n => n.type !== "locked")
      if (!showLocked) return own.length === ns.length ? ns : own
      const minX = Math.min(0, ...own.map(n => n.position.x))
      const locked: Node[] = view.locked.map((r, i) => ({
        id: r.id, type: "locked",
        data: { ...r, onImport: r.importable === false ? undefined : () => importRef.current([r.name]) } as any,
        position: { x: minX - 320, y: i * 104 },
        draggable: false, connectable: false, deletable: false, selectable: false,
        // React Flow turns pointer events off for blocks that can't be
        // selected or dragged; the Import button needs them.
        style: { pointerEvents: "all" },
      }))
      return [...own, ...locked]
    })
  }, [showLocked, view.locked])

  // Showing them: bring them into view (they sit left of the drawing).
  useEffect(() => {
    if (!showLocked) return
    const timer = setTimeout(() => rf.fitView({ padding: 0.15, duration: 300 }), 50)
    return () => clearTimeout(timer)
  }, [showLocked])

  const currentDoc = useCallback(() => toDoc(rf.getNodes(), rf.getEdges(), rf.getViewport()), [rf])

  // Label / route-file routes → blocks in the draft (saved first, so no edit
  // is lost). They take over only when the draft is applied.
  const importRoutes = useCallback(async (names: string[]) => {
    if (names.length === 0 || store.get().read_only) return
    const d = currentDoc()
    if (content(d) !== saved.current) {
      const s = await api.saveDraft(d, revRef.current)
      if (s.rev) { revRef.current = s.rev; saved.current = content(d) }
    }
    const r = await api.importRoutes(names)
    if (r.error || !r.doc || !r.rev) { setNote(r.error ?? t("Import failed.")); return }
    const left = Object.entries(r.skipped ?? {}).map(([route, keys]) => `${route}: ${keys.join(", ")}`)
    docs.set({
      doc: r.doc, rev: r.rev,
      note: (names.length === 1
        ? t("Route %{name} drawn into the draft. Apply to let the Connector manage it.", { name: names[0] })
        : t("Routes drawn into the draft: %{n}. Apply to let the Connector manage them.", { n: names.length })) +
        (left.length ? " " + t("Not carried over: %{options}", { options: left.join("; ") }) : ""),
    })
    // The new blocks are drawn below the rest: show them.
    setTimeout(() => {
      const fresh = (r.doc?.nodes ?? []).filter(n => !(d.nodes ?? []).some(o => o.id === n.id)).map(n => ({ id: n.id }))
      rf.fitView({ nodes: fresh, padding: 0.2, duration: 300 })
    }, 150)
  }, [api, currentDoc, docs, rf])
  importRef.current = importRoutes

  // Save the draft shortly after the last real change (a re-render, a
  // selection or a status update is not one). A save on top of a newer
  // draft comes back as a conflict, and that draft is shown instead.
  useEffect(() => {
    if (ro || content(currentDoc()) === saved.current) return
    setSaving("pending")
    const timer = setTimeout(async () => {
      const d = currentDoc()
      const body = content(d)
      if (body === saved.current) { setSaving("idle"); return }
      const r = await api.saveDraft(d, revRef.current)
      if (r.conflict && r.doc && r.rev) {
        docs.set({ doc: r.doc, rev: r.rev, note: t("The draft was changed in another window; showing that version.") })
        setSaving("idle")
      } else if (r.rev) {
        revRef.current = r.rev
        saved.current = body
        setSaving("saved")
      } else {
        setSaving("idle")
      }
    }, SAVE_MS)
    return () => clearTimeout(timer)
  }, [nodes, edges])

  // Record a step once the canvas has been still for a moment (a drag is
  // one step, not one per pixel).
  useEffect(() => {
    const timer = setTimeout(() => {
      const h = history.current
      const now = content(currentDoc())
      if (now === h.current) return
      h.past = [...h.past, h.current].slice(-HISTORY_MAX)
      h.future = []
      h.current = now
      setHistoryTick(x => x + 1)
    }, HISTORY_MS)
    return () => clearTimeout(timer)
  }, [nodes, edges])

  const restoreSnapshot = useCallback((snapshot: string) => {
    const d = JSON.parse(snapshot) as Doc
    history.current.current = snapshot
    setNodes(ns => [...toFlowNodes(d), ...ns.filter(n => n.type === "locked")])
    setEdges(toFlowEdges(d))
    setSelected(null)
    setHistoryTick(x => x + 1)
  }, [setNodes, setEdges])

  const undo = useCallback(() => {
    const h = history.current
    const prev = h.past.pop()
    if (prev === undefined) return
    h.future.push(h.current)
    restoreSnapshot(prev)
  }, [restoreSnapshot])

  const redo = useCallback(() => {
    const h = history.current
    const next = h.future.pop()
    if (next === undefined) return
    h.past.push(h.current)
    restoreSnapshot(next)
  }, [restoreSnapshot])

  // Ctrl/Cmd+Z, Ctrl/Cmd+Shift+Z or Ctrl+Y, except while typing in a field.
  useEffect(() => {
    const onKey = (e: KeyboardEvent) => {
      const el = e.target as HTMLElement
      if (el.closest("input, textarea, select, [contenteditable=true]")) return
      if (!(e.ctrlKey || e.metaKey)) return
      const k = e.key.toLowerCase()
      if (k === "z" && !e.shiftKey) { e.preventDefault(); undo() }
      else if ((k === "z" && e.shiftKey) || k === "y") { e.preventDefault(); redo() }
    }
    window.addEventListener("keydown", onKey)
    return () => window.removeEventListener("keydown", onKey)
  }, [undo, redo])

  // Fit the view once React has rendered the new positions.
  const fitPending = useRef(false)
  useEffect(() => {
    if (!fitPending.current) return
    fitPending.current = false
    requestAnimationFrame(() => rf.fitView({ padding: 0.15, duration: 300 }))
  }, [nodes, rf])

  const tidyUp = useCallback(() => {
    fitPending.current = true
    setNodes(ns => tidy(ns, rf.getEdges()))
  }, [rf, setNodes])

  const exportYaml = async () => {
    const r = await api.export(currentDoc())
    if (!r.yaml) return
    const url = URL.createObjectURL(new Blob([r.yaml], { type: "application/yaml" }))
    const a = Object.assign(document.createElement("a"), { href: url, download: r.filename ?? "connector.yaml" })
    a.click()
    setTimeout(() => URL.revokeObjectURL(url), 1000)
  }

  const typeOf = useCallback((id: string) => rf.getNode(id)?.type ?? "", [rf])

  const isValidConnection: IsValidConnection = useCallback(c => {
    if (c.source === c.target) return false
    const copies = c.sourceHandle === MIRROR
    const to = typeOf(c.target)
    if (copies ? !(typeOf(c.source) === "service" && (to === "container" || to === "external"))
      : !(allowed[typeOf(c.source)] ?? []).includes(to)) return false
    // One connection per pair of blocks, copies or not.
    return !rf.getEdges().some(e => e.source === c.source && e.target === c.target)
  }, [allowed, typeOf, rf])

  const onConnect = useCallback((c: Connection) =>
    setEdges(es => addEdge(flowEdge({ ...c, id: newId("edge") }), es)), [setEdges])

  // A connection dropped anywhere on a block (not only on its dot) connects
  // to it, when that connection is allowed.
  const onConnectEnd = useCallback((event: MouseEvent | TouchEvent, state: any) => {
    if (state?.isValid || !state?.fromNode) return
    const point = "changedTouches" in event ? event.changedTouches[0] : event
    const el = document.elementFromPoint(point.clientX, point.clientY)?.closest<HTMLElement>(".react-flow__node")
    const target = el?.dataset.id
    if (!target) return
    const c = { source: state.fromNode.id, target, sourceHandle: state.fromHandle?.id ?? null, targetHandle: null }
    if (isValidConnection(c as any)) onConnect(c)
  }, [isValidConnection, onConnect])

  const add = useCallback((item: Drop, at?: { x: number; y: number }) => {
    const box = wrapper.current?.getBoundingClientRect()
    const position = at ?? rf.screenToFlowPosition({
      x: (box?.left ?? 0) + (box?.width ?? 600) / 2 - 112, y: (box?.top ?? 0) + (box?.height ?? 400) / 2 - 30,
    })
    if ("template" in item) {
      const tpl = TEMPLATES.find(x => x.id === item.template)
      if (!tpl) return
      const built = tpl.build(position)
      // Below everything already drawn, so it never lands on other blocks.
      setNodes(ns => {
        const own = ns.filter(n => n.type !== "locked")
        const below = own.length ? Math.max(...own.map(n => n.position.y)) + 140 : position.y
        const dy = Math.max(0, below - position.y)
        return [...ns.map(n => ({ ...n, selected: false })),
          ...built.nodes.map(n => ({ ...n, position: { x: n.position.x, y: n.position.y + dy } }))]
      })
      setEdges(es => [...es, ...built.edges])
      setSelected(null)
      fitPending.current = true
      return
    }
    const id = newId(item.type)
    setNodes(ns => {
      // Never on top of another block: step down until the spot is free.
      const p = { ...position }
      const taken = (q: { x: number; y: number }) =>
        ns.some(n => n.type !== "locked" && Math.abs(n.position.x - q.x) < 230 && Math.abs(n.position.y - q.y) < 80)
      for (let i = 0; i < 40 && taken(p); i++) p.y += 90
      return [...ns.map(n => ({ ...n, selected: false })), { id, type: item.type, position: p, data: item.data, selected: true }]
    })
    setSelected(id)
  }, [rf, setNodes, setEdges])

  const onDrop = useCallback((e: React.DragEvent) => {
    const raw = e.dataTransfer.getData(DND_TYPE)
    if (!raw) return
    e.preventDefault()
    const p = rf.screenToFlowPosition({ x: e.clientX, y: e.clientY })
    add(JSON.parse(raw), { x: p.x - 112, y: p.y - 30 })
  }, [rf, add])

  const update = useCallback((id: string, patch: Record<string, any>) =>
    setNodes(ns => ns.map(n => (n.id === id ? { ...n, data: { ...n.data, ...patch } } : n))), [setNodes])

  const remove = useCallback((id: string) => {
    setNodes(ns => ns.filter(n => n.id !== id))
    setEdges(es => es.filter(e => e.source !== id && e.target !== id))
    setSelected(null)
  }, [setNodes, setEdges])

  const check = async () => {
    setBusy(true)
    try { setPreview(await api.preview(currentDoc())); setLostOk(false); dialog.current?.showModal() } finally { setBusy(false) }
  }

  const confirm = async () => {
    setBusy(true)
    try {
      const d = currentDoc()
      const r = await api.apply(d, lostOk ? preview?.lost ?? [] : [])
      if (r.error) {
        // The routing changed since the preview: show the new list, ask again.
        if (r.lost) setLostOk(false)
        setPreview(p => (p ? { ...p, error: r.error, lost: r.lost ?? p.lost } : p))
      }
      else {
        if (r.rev) { revRef.current = r.rev; saved.current = content(d) }
        dialog.current?.close()
      }
    } finally { setBusy(false) }
  }

  const openVersions = async () => setVersions((await api.versions()).versions)
  const restore = async (v: number) => {
    const r = await api.restore(v)
    if (r.doc && r.rev) docs.set({ doc: r.doc, rev: r.rev, note: t("Version %{n} loaded into the draft; Apply to make it live.", { n: v }) })
    setVersions(null)
  }

  const sel = nodes.find(n => n.id === selected && n.type !== "locked")
  const empty = nodes.filter(n => n.type !== "locked").length === 0

  return (
    <ViewContext.Provider value={view}>
      <ApiContext.Provider value={api}>
        <div className={cn("grid h-full", ro
          ? "grid-cols-[1fr_18rem] max-lg:grid-cols-[1fr]"
          : "grid-cols-[15rem_1fr_18rem] max-lg:grid-cols-[13rem_1fr]")}>
          {!ro && <Palette
            containers={view.palette}
            showLocked={showLocked}
            lockedCount={view.locked.length}
            importableCount={view.locked.filter(r => r.importable !== false).length}
            onAdd={item => add(item)}
            onToggleLocked={() => setShowLocked(s => !s)}
            onImportAll={() => importRoutes(view.locked.filter(r => r.importable !== false).map(r => r.name))}
          />}

          <section aria-label={t("Canvas")} className="relative flex min-h-0 flex-col">
            <div className="flex flex-wrap items-center gap-2 border-b border-base-300 px-3 py-2 text-sm">
              <span className="font-medium">{view.version ? t("Live: version %{n}", { n: view.version }) : t("Nothing applied yet")}</span>
              {ro && <span id="connector-read-only" className="badge badge-sm badge-info">{t("View only: your role can't change routing")}</span>}
              <span className={cn("badge badge-sm", view.dirty ? "badge-warning" : "badge-ghost")}>
                {view.dirty ? t("draft has changes") : t("draft = live")}
              </span>
              <span className="text-xs text-base-content/55" aria-live="polite">
                {note ?? (saving === "pending" ? t("saving…") : saving === "saved" ? t("draft saved") : "")}
              </span>
              <div className="ms-auto flex flex-wrap items-center justify-end gap-1">
                {!ro && <>
                <button type="button" className="btn btn-ghost btn-sm btn-square" onClick={undo}
                  disabled={history.current.past.length === 0} title={t("Undo (Ctrl+Z)")} aria-label={t("Undo")}>
                  <Undo2 className="size-4 rtl:-scale-x-100" aria-hidden />
                </button>
                <button type="button" className="btn btn-ghost btn-sm btn-square" onClick={redo}
                  disabled={history.current.future.length === 0} title={t("Redo (Ctrl+Shift+Z)")} aria-label={t("Redo")}>
                  <Redo2 className="size-4 rtl:-scale-x-100" aria-hidden />
                </button>
                <button type="button" className="btn btn-ghost btn-sm gap-1" onClick={tidyUp} title={t("Arrange blocks in columns")}>
                  <LayoutGrid className="size-4" aria-hidden /> {t("Tidy up")}
                </button>
                </>}
                <button type="button" className="btn btn-ghost btn-sm gap-1" onClick={exportYaml} title={t("Download as a route file (YAML)")}>
                  <Download className="size-4" aria-hidden /> {t("Export")}
                </button>
                {!ro && <div className="relative">
                  <button type="button" className="btn btn-ghost btn-sm gap-1" onClick={openVersions}>
                    <History className="size-4" aria-hidden /> {t("Versions")}
                  </button>
                  {versions && (
                    <div className="absolute end-0 z-20 mt-1 w-64 rounded-box border border-base-300 bg-base-100 p-1 shadow-lg">
                      {versions.length === 0 && <p className="p-2 text-xs text-base-content/60">{t("Nothing applied yet.")}</p>}
                      {versions.map(v => (
                        <button key={v.version} type="button" onClick={() => restore(v.version)}
                          className="flex w-full justify-between rounded-field px-2 py-1.5 text-start text-sm hover:bg-base-200">
                          <span>v{v.version} · {t("routes: %{n}", { n: v.routes })}</span>
                          <span className="text-xs text-base-content/55">{new Date(v.at).toLocaleString()}</span>
                        </button>
                      ))}
                      <button type="button" className="btn btn-ghost btn-xs w-full" onClick={() => setVersions(null)}>{t("Close")}</button>
                    </div>
                  )}
                </div>}
                {!ro && <button type="button" className="btn btn-primary btn-sm gap-1" onClick={check} disabled={busy}>
                  {busy ? <Loader2 className="size-4 animate-spin" aria-hidden /> : <Rocket className="size-4" aria-hidden />}
                  {t("Apply…")}
                </button>}
              </div>
            </div>

            <div ref={wrapper} dir="ltr" className="relative min-h-0 flex-1" onDragOver={e => { if (ro) return; e.preventDefault(); e.dataTransfer.dropEffect = "move" }} onDrop={ro ? undefined : onDrop}>
              <ReactFlow
                nodes={nodes}
                edges={edges}
                nodeTypes={nodeTypes}
                onNodesChange={onNodesChange}
                onEdgesChange={onEdgesChange}
                onConnect={onConnect}
                onConnectEnd={onConnectEnd}
                isValidConnection={isValidConnection}
                onSelectionChange={({ nodes: s }) => setSelected(s.length === 1 ? s[0].id : null)}
                defaultViewport={doc.viewport ?? { x: 40, y: 40, zoom: 1 }}
                defaultEdgeOptions={{ type: "smoothstep" }}
                deleteKeyCode={ro ? null : ["Backspace", "Delete"]}
                nodesDraggable={!ro}
                nodesConnectable={!ro}
                edgesReconnectable={!ro}
                minZoom={0.2}
                proOptions={{ hideAttribution: true }}
                fitView={!doc.viewport && (doc.nodes?.length ?? 0) > 0}
              >
                <Background variant={BackgroundVariant.Dots} gap={18} size={1} />
                <Controls showInteractive={false} />
                <MiniMap pannable zoomable className="!bg-base-100" style={{ width: 150, height: 96 }} />
              </ReactFlow>
              {empty && !showLocked && (
                <div className="pointer-events-none absolute inset-0 grid place-items-center p-6 text-center">
                  <div className="max-w-sm rounded-box border border-dashed border-base-300 bg-base-100/90 p-5 text-sm">
                    <p className="font-medium">{t("Start with a Domain and a container")}</p>
                    <p className="mt-1 text-base-content/60">
                      {t("Drag them in from the left (or click them), then connect the Domain's right dot to the container. Add a Path, a Policy or Sign-in in between when you need them.")}
                    </p>
                  </div>
                </div>
              )}
            </div>
          </section>

          <aside aria-label={t("Selected block")} className="min-h-0 overflow-y-auto border-s border-base-300 bg-base-100 max-lg:hidden">
            {sel ? (
              // A disabled fieldset disables every field and button inside.
              <fieldset disabled={ro} className="contents">
              <Inspector
                key={sel.id}
                id={sel.id}
                type={sel.type as BlockType}
                data={sel.data as any}
                status={view.nodes[sel.id]}
                containers={view.palette}
                dockerActions={view.docker_actions}
                onChange={p => update(sel.id, p)}
                onDelete={() => remove(sel.id)}
                onConnect={ids => api.connect(ids)}
                onCheckDomains={hosts => api.checkDomains(hosts)}
                api={api}
                tcpPorts={view.tcp_ports ?? []}
                udpPorts={view.udp_ports ?? []}
                wasmModules={view.wasm_modules ?? []}
                servers={view.servers ?? []}
              />
              </fieldset>
            ) : (
              <div className="p-4 text-sm text-base-content/60">
                <p className="mb-2 font-medium text-base-content">{t("Nothing selected")}</p>
                <p>{t("Select a block to change its settings. Select a connection and press Delete to remove it.")}</p>
                <ul className="mt-3 space-y-2 text-xs">
                  {Object.values(SPEC).map(s => (
                    <li key={s.type} className="abris">
                      {s.hint}
                      <span className="abris-title">{s.label}</span>
                    </li>
                  ))}
                </ul>
              </div>
            )}
          </aside>
        </div>

        <dialog ref={dialog} className="modal" aria-labelledby="cx-apply-title">
          <div className="modal-box max-w-lg">
            <h2 id="cx-apply-title" className="text-lg font-semibold">{t("Apply to Envoy?")}</h2>
            {preview && (<>
              {preview.lost.length > 0 && (
                <div role="alert" className="mt-3 rounded-field border border-error bg-error/10 p-3 text-sm">
                  <p className="font-semibold text-error">{t("These addresses work now and will stop working:")}</p>
                  <ul className="mt-1 list-disc ps-5 font-mono text-xs">{preview.lost.map(a => <li key={a}>{a}</li>)}</ul>
                  <label className="mt-2 flex items-center gap-2">
                    <input type="checkbox" className="checkbox checkbox-error checkbox-sm" checked={lostOk} onChange={e => setLostOk(e.target.checked)} />
                    <span>{t("I understand: visitors to these addresses get errors")}</span>
                  </label>
                </div>
              )}
              <p className="mt-1 text-sm text-base-content/70">{preview.summary}</p>
              {preview.changes.length > 0 && (
                <ul className="mt-3 max-h-56 overflow-y-auto rounded-field bg-base-200 p-2 font-mono text-xs">
                  {preview.changes.map((c, i) => <li key={i}>{c}</li>)}
                </ul>
              )}
              {preview.problems.length > 0 && (
                <div className="mt-3 rounded-field bg-warning/10 p-2 text-sm">
                  <p className="font-medium">{t("Held back until fixed (the rest applies):")}</p>
                  <ul className="mt-1 list-disc ps-5 text-xs">{preview.problems.map((p, i) => <li key={i}>{p}</li>)}</ul>
                </div>
              )}
              {preview.error && <p role="alert" className="mt-3 text-sm text-error">{preview.error}</p>}
            </>)}
            <div className="modal-action">
              <button type="button" className="btn btn-ghost" onClick={() => dialog.current?.close()}>{t("Cancel")}</button>
              {preview && preview.lost.length > 0 ? (
                <button type="button" className="btn btn-error gap-1" onClick={confirm} disabled={busy || !lostOk}>
                  <CheckCircle2 className="size-4" aria-hidden /> {t("Apply anyway")}
                </button>
              ) : (
                <button type="button" className="btn btn-primary gap-1" onClick={confirm} disabled={busy}>
                  <CheckCircle2 className="size-4" aria-hidden /> {t("Apply")}
                </button>
              )}
            </div>
          </div>
          <form method="dialog" className="modal-backdrop"><button aria-label={t("Close")}>{t("close")}</button></form>
        </dialog>
      </ApiContext.Provider>
    </ViewContext.Provider>
  )
}

export function mount(el: HTMLElement, init: { doc: Doc; rev: number; state: ViewState; allowed: Allowed; api: Api }) {
  const store = new Store<ViewState>(init.state)
  const docs = new Store<Incoming | null>(null)
  const root: Root = createRoot(el)
  root.render(
    <ReactFlowProvider>
      <Editor doc={init.doc} rev={init.rev} store={store} allowed={init.allowed} api={init.api} docs={docs} />
    </ReactFlowProvider>,
  )
  return {
    setState: (s: ViewState) => store.set(s),
    setDoc: (d: Doc, rev: number, note?: string) => docs.set({ doc: d, rev, note }),
    sync: (d: Doc, rev: number) =>
      docs.set({ doc: d, rev, sync: true, note: t("The draft changed while this page was disconnected; showing the latest.") }),
    destroy: () => root.unmount(),
  }
}
