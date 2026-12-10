// The palette: blocks and the host's running containers, searchable. Drag an
// item onto the canvas, or activate it (click / Enter) to add it in the
// middle of the view.

import { useMemo, useState } from "react"
import { Box, Download, Lock, Search } from "lucide-react"
import { cn } from "@/lib/utils"
import { InfoTip } from "@/components/ui/info-tip"
import { BLOCKS, TONE } from "./blocks"
import { TEMPLATES } from "./templates"
import type { BlockType, PaletteContainer } from "./types"
import { t } from "../i18n"

export const DND_TYPE = "application/envex-block"
/** A block, or a template (several blocks, wired). */
export type Drop = { type: BlockType; data: Record<string, any> } | { template: string }

interface Props {
  containers: PaletteContainer[]
  showLocked: boolean
  lockedCount: number
  importableCount: number
  onImportAll: () => void
  onAdd(item: Drop): void
  onToggleLocked(): void
}

function Item({ item, onAdd, className, info, label, children }: {
  item: Drop; onAdd(item: Drop): void; className?: string; info?: string; label?: string; children: React.ReactNode
}) {
  return (
    <li className="flex items-center gap-0.5 pe-1">
      <button
        type="button"
        draggable
        onDragStart={e => {
          e.dataTransfer.setData(DND_TYPE, JSON.stringify(item))
          e.dataTransfer.effectAllowed = "move"
        }}
        onClick={() => onAdd(item)}
        className={cn(
          "flex min-w-0 flex-1 cursor-grab items-center gap-2 rounded-field px-2 py-1.5 text-start text-sm hover:bg-base-200 focus-visible:outline-2 focus-visible:outline-primary active:cursor-grabbing",
          className,
        )}
      >
        {children}
      </button>
      {info && <InfoTip text={info} label={label} />}
    </li>
  )
}

export function Palette({ containers, showLocked, lockedCount, importableCount, onAdd, onToggleLocked, onImportAll }: Props) {
  const [q, setQ] = useState("")
  const query = q.trim().toLowerCase()

  const blocks = BLOCKS.filter(b => b.type !== "container" && (!query || b.label.toLowerCase().includes(query)))

  const groups = useMemo(() => {
    const hit = (c: PaletteContainer) =>
      !query || [c.name, c.image, c.project, c.service].some(s => s?.toLowerCase().includes(query))
    const by = new Map<string, PaletteContainer[]>()
    for (const c of containers.filter(hit)) {
      const key = c.project ?? t("standalone")
      by.set(key, [...(by.get(key) ?? []), c])
    }
    return [...by.entries()]
  }, [containers, query])

  return (
    <aside aria-label={t("Blocks and containers")} className="flex min-h-0 flex-col border-e border-base-300 bg-base-100">
      <label className="m-2 flex items-center gap-2 rounded-field border border-base-300 px-2 py-1.5 text-sm focus-within:border-primary">
        <Search className="size-4 text-base-content/50" aria-hidden />
        <input
          type="search"
          value={q}
          onChange={e => setQ(e.target.value)}
          placeholder={t("Search blocks, containers")}
          aria-label={t("Search blocks and containers")}
          className="w-full bg-transparent outline-none"
        />
      </label>

      <div className="min-h-0 flex-1 overflow-y-auto px-2 pb-3">
        <h3 className="px-2 pt-1 pb-1 text-xs font-medium uppercase tracking-wide text-base-content/55">{t("Blocks")}</h3>
        <ul>
          {blocks.map(b => (
            <Item key={b.type} item={{ type: b.type, data: { ...b.defaults } }} onAdd={onAdd} info={b.hint} label={b.label}>
              <span className={cn("grid size-6 place-items-center rounded-field", TONE[b.tone].soft, TONE[b.tone].text)}>
                <b.icon className="size-3.5" aria-hidden />
              </span>
              <span className="min-w-0 break-words leading-tight">{b.label}</span>
            </Item>
          ))}
        </ul>

        {(!query || TEMPLATES.some(tpl => tpl.label.toLowerCase().includes(query))) && (<>
          <h3 className="px-2 pt-3 pb-1 text-xs font-medium uppercase tracking-wide text-base-content/55">{t("Templates")}</h3>
          <ul>
            {TEMPLATES.filter(tpl => !query || tpl.label.toLowerCase().includes(query)).map(tpl => (
              <Item key={tpl.id} item={{ template: tpl.id }} onAdd={onAdd} info={tpl.hint} label={tpl.label}>
                <span className="grid size-6 place-items-center rounded-field bg-base-200 text-base-content/70">
                  <tpl.icon className="size-3.5" aria-hidden />
                </span>
                <span className="min-w-0 break-words leading-tight">{tpl.label}</span>
              </Item>
            ))}
          </ul>
        </>)}

        <h3 className="px-2 pt-3 pb-1 text-xs font-medium uppercase tracking-wide text-base-content/55">
          {t("Containers on this host")}
        </h3>
        {groups.length === 0 && <p className="px-2 text-xs text-base-content/55">{t("No running containers match.")}</p>}
        {groups.map(([project, cs]) => (
          <div key={project} className="mb-1">
            <p className="truncate px-2 pt-1 text-xs text-base-content/55" title={project}>{project}</p>
            <ul>
              {cs.map(c => (
                <Item
                  key={c.id}
                  item={{ type: "container", data: { container: c.name, port: c.ports.length === 1 ? c.ports[0] : null } }}
                  onAdd={onAdd}
                  label={c.name}
                  info={[c.image && t("image %{image}", { image: c.image }), c.ports.length ? t("ports %{ports}", { ports: c.ports.join(", ") }) : t("no exposed port"),
                    c.on_edge ? t("on envex_edge") : t("not on envex_edge yet (Connect it from its block)"),
                    c.labelled ? t("also routed by its own labels") : null].filter(Boolean).join(" · ")}
                >
                  <Box className="size-4 shrink-0 text-success" aria-hidden />
                  <span className="min-w-0 flex-1 truncate font-mono text-[13px]">{c.name}</span>
                  {!c.on_edge && <span className="badge badge-xs badge-warning" title={t("Not on envex_edge yet")}>{t("off edge")}</span>}
                  {c.health === "unhealthy" && <span className="badge badge-xs badge-error">{t("unhealthy")}</span>}
                </Item>
              ))}
            </ul>
          </div>
        ))}
      </div>

      <label className="flex cursor-pointer items-center gap-2 border-t border-base-300 px-3 py-2 text-xs">
        <input type="checkbox" className="checkbox checkbox-xs" checked={showLocked} onChange={onToggleLocked} />
        <Lock className="size-3" aria-hidden />
        {t("Show routes from labels, files and Kubernetes (%{n})", { n: lockedCount })}
      </label>
      {importableCount > 0 && (
        <button type="button" className="btn btn-ghost btn-xs mx-2 mb-2 justify-start" onClick={onImportAll}
          title={t("Draw every route from labels and files as blocks; once applied, the Connector manages them")}>
          <Download className="size-3" aria-hidden /> {t("Import all into the Connector")}
        </button>
      )}
    </aside>
  )
}
