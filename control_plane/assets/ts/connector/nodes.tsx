// Canvas blocks. Status (problems, container state) comes from the server
// through context, so a status update never rebuilds the graph.

import { createContext, memo, useContext } from "react"
import { Handle, Position, type Node, type NodeProps } from "@xyflow/react"
import { AlertTriangle, Download, Lock, Plug } from "lucide-react"
import { cn } from "@/lib/utils"
import { BLOCKS, SPEC, TONE, summary } from "./blocks"
import { CHECK_MARK, CHECK_TONE, checks } from "./domain"
import type { Api, BlockType, LockedRoute, ViewState } from "./types"
import { t } from "../i18n"

export const ViewContext = createContext<ViewState | null>(null)
export const ApiContext = createContext<Api | null>(null)

export type BlockNode = Node<Record<string, any>, BlockType>
export type LockedNode = Node<LockedRoute, "locked">

// The canvas is laid out left to right in every language (connections run
// left → right); the text inside a block follows the page.
const PAGE_DIR = typeof document !== "undefined" && document.documentElement.dir === "rtl" ? "rtl" : "ltr"

const handle = "!size-3 !border-2 !border-base-100 !bg-base-content/50"

export const Block = memo(function Block({ id, type, data, selected }: NodeProps<BlockNode>) {
  const spec = SPEC[type]
  const view = useContext(ViewContext)
  const api = useContext(ApiContext)
  const status = view?.nodes[id]
  const problems = status?.problems ?? []
  const errors = problems.filter(p => p.level === "error")
  const c = status?.container
  const tone = TONE[spec.tone]
  const Icon = spec.icon

  return (
    <div
      dir={PAGE_DIR}
      className={cn(
        "w-56 overflow-hidden rounded-box border bg-base-100 text-start shadow-sm transition-shadow",
        selected ? "border-primary shadow-md ring-2 ring-primary/30" : "border-base-300",
        errors.length > 0 && !selected && "border-error/60",
      )}
    >
      <div className={cn("h-1", tone.bar)} />
      {spec.hasIn && <Handle type="target" position={Position.Left} className={handle} />}
      <div className="flex items-start gap-2 px-3 py-2">
        <span className={cn("mt-0.5 grid size-7 shrink-0 place-items-center rounded-field", tone.soft, tone.text)}>
          <Icon className="size-4" aria-hidden />
        </span>
        <div className="min-w-0 flex-1">
          <p className="text-xs font-medium uppercase tracking-wide text-base-content/55">{spec.label}</p>
          <p className="truncate font-mono text-[13px]" title={summary(type, data)}>{summary(type, data)}</p>
        </div>
        {problems.length > 0 && (
          <span
            className={cn("badge badge-sm shrink-0 gap-1", errors.length ? "badge-error" : "badge-warning")}
            title={problems.map(p => p.message).join("\n")}
          >
            <AlertTriangle className="size-3" aria-hidden />{problems.length}
          </span>
        )}
      </div>

      {type === "domain" && status?.domain && status.domain.length > 0 && (
        <ul className="space-y-1 border-t border-base-300 px-3 py-1.5">
          {status.domain.slice(0, 3).map(h => (
            <li key={h.host} className="text-[11px]">
              <p className="truncate font-mono" title={h.host}>{h.host}</p>
              <p className="mt-0.5 flex gap-1">
                {checks(h).map(ch => (
                  <span key={ch.key} title={`${ch.label}: ${ch.text}`}
                    className={cn("rounded px-1 py-px font-medium", CHECK_TONE[ch.state])}>
                    {ch.label} {CHECK_MARK[ch.state]}
                  </span>
                ))}
              </p>
            </li>
          ))}
          {status.domain.length > 3 && <li className="text-[11px] text-base-content/55">{t("+%{n} more", { n: status.domain.length - 3 })}</li>}
        </ul>
      )}

      {type === "container" && c && (
        <div className="flex flex-wrap items-center gap-1.5 border-t border-base-300 px-3 py-1.5 text-xs">
          {c.matches === 0 ? (
            <span className="text-warning">{t("not running")}</span>
          ) : (
            <span className="inline-flex items-center gap-1">
              <span className={cn("size-2 rounded-full", c.healthy === c.matches ? "bg-success" : "bg-warning")} />
              {t("running: %{n}", { n: c.matches })}{c.healthy < c.matches ? ", " + t("unhealthy: %{n}", { n: c.matches - c.healthy }) : ""}
            </span>
          )}
          {c.matches > 0 && !c.on_edge && (
            view?.docker_actions ? (
              <button
                type="button"
                className="nodrag btn btn-xs btn-warning ms-auto gap-1"
                title={t("Envoy can't reach this container yet: connect it to the edge network")}
                onClick={() => api?.connect(c.off_edge)}
              >
                <Plug className="size-3" aria-hidden /> {t("Connect")}
              </button>
            ) : (
              <span className="ms-auto text-warning">{t("not on envex_edge")}</span>
            )
          )}
        </div>
      )}

      {errors[0] && (
        <p className="border-t border-error/30 bg-error/5 px-3 py-1.5 text-xs text-error">{errors[0].message}</p>
      )}
      {spec.hasOut && <Handle type="source" position={Position.Right} className={handle} />}
      {type === "service" && (
        <Handle type="source" id="mirror" position={Position.Bottom} title={t("Copies of requests: connect a container or server that gets a copy of each request (its answers are ignored)")}
          className="!size-3 !rounded-sm !border-2 !border-dashed !border-base-content/60 !bg-base-100" />
      )}
    </div>
  )
})

export const Locked = memo(function Locked({ data }: NodeProps<LockedNode>) {
  return (
    <div dir={PAGE_DIR} className="w-60 rounded-box border border-dashed border-base-300 bg-base-200/60 px-3 py-2 text-start text-base-content/70">
      <p className="flex items-center gap-1.5 text-xs font-medium uppercase tracking-wide">
        <Lock className="size-3" aria-hidden /> {sourceText(data.source)}
      </p>
      <p className="truncate font-mono text-[13px]" title={data.hosts.join(", ")}>
        {data.hosts.join(", ")}{data.path !== "/" ? data.path : ""}
      </p>
      <p className="truncate text-xs">→ {data.service}{data.https ? " · HTTPS" : ""}</p>
      {data.onImport && (
        <button type="button" className="nodrag nopan btn btn-xs btn-ghost mt-1 -ms-2" onClick={data.onImport}
          title={t("Draw this route as blocks; once applied, the Connector manages it and its labels or file entry are ignored")}>
          <Download className="size-3" aria-hidden /> {t("Import")}
        </button>
      )}
    </div>
  )
})

// "labels", "file <name>" or "kubernetes <namespace>/<ingress>", as the server says it.
function sourceText(source: string): string {
  if (source === "labels") return t("labels")
  if (source.startsWith("file ")) return t("file %{name}", { name: source.slice(5) })
  if (source.startsWith("kubernetes ")) return t("Kubernetes %{name}", { name: source.slice(11) })
  return source
}

// Every block of the catalog renders as a Block; nothing to forget when a
// block type is added.
export const nodeTypes = {
  ...Object.fromEntries(BLOCKS.map(b => [b.type, Block])),
  locked: Locked,
}
