// Connector hook: mounts the visual route editor (React Flow, a lazy chunk)
// and wires it to ConnectorLive. The editor owns the document while you
// edit; the server keeps it (draft) and sends back what to show next to it
// (container palette, per-block status, locked routes) as "connector:state".

import type { Api, Doc, Allowed, ViewState } from "./types"
import { loadStrings, t } from "../i18n"

interface Editor {
  setState(s: ViewState): void
  setDoc(d: Doc, rev: number, note?: string): void
  sync(d: Doc, rev: number): void
  destroy(): void
}

interface HookContext {
  el: HTMLElement
  pushEvent(event: string, payload: object, onReply?: (reply: any) => void): void
  handleEvent(event: string, cb: (payload: any) => void): void
  editor?: Editor
  pending?: ViewState
  destroyed_?: boolean
}

export const Connector = {
  mounted(this: HookContext) {
    // Before the editor chunk loads: its modules read the texts at load time.
    loadStrings(this.el)
    const doc: Doc = JSON.parse(this.el.dataset.doc ?? "{}")
    const state: ViewState = JSON.parse(this.el.dataset.state ?? "{}")
    const allowed: Allowed = JSON.parse(this.el.dataset.allowed ?? "{}")
    const rev = Number(this.el.dataset.rev ?? 0)
    const note = this.el.querySelector<HTMLElement>("[data-connector-note]")

    const ask = <T>(event: string, payload: object) =>
      new Promise<T>(resolve => this.pushEvent(event, payload, resolve))

    const api: Api = {
      saveDraft: (d, r) => ask("draft", { doc: d, rev: r }),
      preview: d => ask("preview", { doc: d }),
      apply: (d, acceptLost) => ask("apply", { doc: d, accept_lost: acceptLost }),
      connect: ids => this.pushEvent("connect", { ids }),
      checkDomains: hosts => this.pushEvent("check_domains", { hosts }),
      containerAction: (id, action, name) => ask("container_action", { id, action, name }),
      logs: id => ask("logs", { id }),
      stopped: ref => ask("stopped", { ref }),
      export: d => ask("export", { doc: d }),
      versions: () => ask("versions", {}),
      restore: version => ask("restore", { version }),
      importRoutes: routes => ask("import", { routes }),
    }

    // Updates that arrive before the chunk has loaded are kept (latest wins).
    this.handleEvent("connector:state", (s: ViewState) => {
      if (this.editor) this.editor.setState(s)
      else this.pending = s
    })

    // The draft changed in another window: show that one.
    this.handleEvent("connector:doc", ({ doc, rev }: { doc: Doc; rev: number }) =>
      this.editor?.setDoc(doc, rev, t("Updated from another window.")))

    // On every (re)connect.
    this.handleEvent("connector:sync", ({ doc, rev }: { doc: Doc; rev: number }) => this.editor?.sync(doc, rev))

    import("./editor")
      .then(({ mount }) => {
        if (this.destroyed_) return
        note?.remove()
        this.editor = mount(this.el, { doc, rev, state: this.pending ?? state, allowed, api })
      })
      .catch(e => {
        console.error("envex: the Connector editor failed to load", e)
        if (note) note.textContent = t("The editor failed to load. Reload the page; if it persists, check the browser console.")
      })
  },

  destroyed(this: HookContext) {
    this.destroyed_ = true
    this.editor?.destroy()
  },
}
