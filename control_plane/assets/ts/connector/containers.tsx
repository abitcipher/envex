// The containers behind a Container block, with what envex can do to them:
// restart, stop (both confirmed first: they interrupt traffic), logs; and
// start for matching containers that are stopped.

import { useEffect, useRef, useState } from "react"
import { FileText, Loader2, Play, RefreshCw, RotateCw, Square, X } from "lucide-react"
import { cn } from "@/lib/utils"
import type { Api, NodeStatus } from "./types"
import { t } from "../i18n"

type Row = { id: string; name: string; health?: string; state: string; on_edge?: boolean; status?: string }
type Action = "start" | "stop" | "restart"

const LABEL = (): Record<Action, string> => ({ start: t("Start"), stop: t("Stop"), restart: t("Restart") })
// Docker health, as words of the console's language.
const HEALTH = (): Record<string, string> => ({ healthy: t("healthy"), starting: t("starting"), unhealthy: t("unhealthy") })

export function Containers({ target, status, api, enabled }: {
  target: string; status: NonNullable<NodeStatus["container"]>; api: Api; enabled: boolean
}) {
  const [stopped, setStopped] = useState<Row[] | null>(null)
  const [confirm, setConfirm] = useState<{ id: string; action: Action } | null>(null)
  const [busy, setBusy] = useState<string | null>(null)
  const [message, setMessage] = useState<{ tone: "ok" | "error"; text: string } | null>(null)
  const [logs, setLogs] = useState<Row | null>(null)

  // Nothing running: look for stopped containers that match, to start them.
  useEffect(() => {
    if (status.matches > 0 || !target) { setStopped(null); return }
    let live = true
    api.stopped(target).then(r => live && setStopped(r.containers))
    return () => { live = false }
  }, [target, status.matches])

  const run = async (row: Row, action: Action) => {
    setConfirm(null); setBusy(row.id); setMessage(null)
    const r = await api.containerAction(row.id, action, row.name)
    setBusy(null)
    setMessage(r.error ? { tone: "error", text: r.error } : { tone: "ok", text: t("%{action}: %{name} — done.", { action: LABEL()[action], name: row.name }) })
  }

  const rows: Row[] = status.matches > 0 ? status.containers : stopped ?? []

  return (
    <section aria-label={t("Containers")} className="mt-4">
      <p className="mb-1 text-xs font-medium text-base-content/70">{t("Containers")}</p>
      {rows.length === 0 && (
        <p className="text-xs text-base-content/60">{stopped === null && status.matches === 0 ? t("Looking…") : t("No container matches.")}</p>
      )}
      <ul className="space-y-1.5">
        {rows.map(row => {
          const running = row.state === "running" || row.state === "draining"
          return (
            <li key={row.id} className="rounded-field border border-base-300 p-2 text-xs">
              <div className="flex items-center gap-1.5">
                <span className={cn("size-2 shrink-0 rounded-full",
                  !running ? "bg-base-content/30" : row.health === "unhealthy" ? "bg-error" : row.health === "starting" ? "bg-warning" : "bg-success")} />
                <span className="min-w-0 flex-1 truncate font-mono" title={row.name}>{row.name}</span>
                <span className="text-base-content/55">{running ? (row.health && row.health !== "none" ? HEALTH()[row.health] ?? row.health : t("running")) : row.status ?? row.state}</span>
              </div>

              {confirm?.id === row.id ? (
                <div className="mt-1.5 flex items-center gap-1 rounded-field bg-warning/10 p-1.5">
                  <span className="flex-1">{t("%{action} %{name}? Requests to it fail meanwhile.", { action: LABEL()[confirm.action], name: row.name })}</span>
                  <button type="button" className="btn btn-warning btn-xs" onClick={() => run(row, confirm.action)}>{LABEL()[confirm.action]}</button>
                  <button type="button" className="btn btn-ghost btn-xs btn-square" aria-label={t("Cancel")} onClick={() => setConfirm(null)}><X className="size-3" /></button>
                </div>
              ) : (
                <div className="mt-1.5 flex flex-wrap gap-1">
                  {busy === row.id && <Loader2 className="size-4 animate-spin" aria-label={t("Working")} />}
                  {running && enabled && (<>
                    <button type="button" className="btn btn-ghost btn-xs gap-1" disabled={!!busy} onClick={() => setConfirm({ id: row.id, action: "restart" })}>
                      <RotateCw className="size-3" aria-hidden /> {t("Restart")}
                    </button>
                    <button type="button" className="btn btn-ghost btn-xs gap-1" disabled={!!busy} onClick={() => setConfirm({ id: row.id, action: "stop" })}>
                      <Square className="size-3" aria-hidden /> {t("Stop")}
                    </button>
                  </>)}
                  {!running && enabled && (
                    <button type="button" className="btn btn-ghost btn-xs gap-1" disabled={!!busy} onClick={() => run(row, "start")}>
                      <Play className="size-3" aria-hidden /> {t("Start")}
                    </button>
                  )}
                  <button type="button" className="btn btn-ghost btn-xs gap-1" onClick={() => setLogs(row)}>
                    <FileText className="size-3" aria-hidden /> {t("Logs")}
                  </button>
                </div>
              )}
            </li>
          )
        })}
      </ul>
      {!enabled && rows.length > 0 && (
        <p className="mt-1 text-xs text-base-content/55">{t("Start, stop and restart need Docker changes enabled (ENVEX_DOCKER_WRITE_HOST).")}</p>
      )}
      {message && (
        <p role="status" className={cn("mt-2 text-xs", message.tone === "error" ? "text-error" : "text-success")}>{message.text}</p>
      )}
      {logs && <Logs row={logs} api={api} onClose={() => setLogs(null)} />}
    </section>
  )
}

function Logs({ row, api, onClose }: { row: Row; api: Api; onClose(): void }) {
  const dialog = useRef<HTMLDialogElement>(null)
  const end = useRef<HTMLDivElement>(null)
  const [lines, setLines] = useState<["stdout" | "stderr", string][] | null>(null)
  const [error, setError] = useState<string | null>(null)
  const [loading, setLoading] = useState(false)

  const load = async () => {
    setLoading(true)
    const r = await api.logs(row.id)
    setLoading(false)
    if (r.error) setError(r.error)
    else { setError(null); setLines(r.lines ?? []) }
  }

  useEffect(() => { dialog.current?.showModal(); load() }, [])
  useEffect(() => { end.current?.scrollIntoView({ block: "end" }) }, [lines])

  return (
    <dialog ref={dialog} className="modal" aria-labelledby="cx-logs-title" onClose={onClose}>
      <div className="modal-box flex max-h-[85dvh] max-w-4xl flex-col">
        <div className="mb-2 flex items-center gap-2">
          <h2 id="cx-logs-title" className="flex-1 font-semibold">
            {t("Logs")} · <span className="font-mono">{row.name}</span>
            <span className="ms-2 text-xs font-normal text-base-content/55">{t("last 200 lines · stderr marked on the left")}</span>
          </h2>
          <button type="button" className="btn btn-ghost btn-sm gap-1" onClick={load} disabled={loading}>
            <RefreshCw className={cn("size-4", loading && "animate-spin")} aria-hidden /> {t("Refresh")}
          </button>
          <button type="button" className="btn btn-ghost btn-sm btn-square" aria-label={t("Close")} onClick={() => dialog.current?.close()}>
            <X className="size-4" />
          </button>
        </div>
        {error && <p role="alert" className="text-sm text-error">{error}</p>}
        <div dir="ltr" className="min-h-40 flex-1 overflow-auto rounded-field bg-base-200 p-3 font-mono text-xs leading-relaxed" tabIndex={0}>
          {lines === null && !error && <p className="text-base-content/60">{t("Loading…")}</p>}
          {lines?.length === 0 && <p className="text-base-content/60">{t("No output.")}</p>}
          {lines?.map(([stream, line], i) => (
            <div key={i} title={stream} className={cn("whitespace-pre-wrap break-all border-s-2 ps-2",
              stream === "stderr" ? "border-warning/70" : "border-transparent")}>{line}</div>
          ))}
          <div ref={end} />
        </div>
      </div>
      <form method="dialog" className="modal-backdrop"><button aria-label={t("Close")}>{t("close")}</button></form>
    </dialog>
  )
}
