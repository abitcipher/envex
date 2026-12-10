// JsonDiff island: unified line diff of two texts (Myers' O(ND) algorithm),
// with unchanged runs folded to a few lines of context. Inputs come from
// `data-left` / `data-right`. The element id changes when the inputs change,
// so LiveView mounts a fresh hook instead of patching.

interface HookContext { el: HTMLElement }

type Op = { kind: "same" | "add" | "del"; text: string; a?: number; b?: number }

export function diffLines(a: string[], b: string[]): Op[] {
  const n = a.length, m = b.length, max = n + m
  const v = new Map<number, number>([[1, 0]])
  const trace: Map<number, number>[] = []
  outer: for (let d = 0; d <= max; d++) {
    trace.push(new Map(v))
    for (let k = -d; k <= d; k += 2) {
      let x = k === -d || (k !== d && (v.get(k - 1) ?? 0) < (v.get(k + 1) ?? 0)) ? v.get(k + 1) ?? 0 : (v.get(k - 1) ?? 0) + 1
      let y = x - k
      while (x < n && y < m && a[x] === b[y]) { x++; y++ }
      v.set(k, x)
      if (x >= n && y >= m) break outer
    }
  }
  // Backtrack through the trace to recover the edit script.
  const ops: Op[] = []
  let x = n, y = m
  for (let d = trace.length - 1; d >= 0; d--) {
    const vd = trace[d], k = x - y
    const prevK = k === -d || (k !== d && (vd.get(k - 1) ?? 0) < (vd.get(k + 1) ?? 0)) ? k + 1 : k - 1
    const prevX = vd.get(prevK) ?? 0, prevY = prevX - prevK
    while (x > prevX && y > prevY) { ops.push({ kind: "same", text: a[x - 1], a: x, b: y }); x--; y-- }
    if (d > 0) {
      if (x === prevX) ops.push({ kind: "add", text: b[y - 1], b: y })
      else ops.push({ kind: "del", text: a[x - 1], a: x })
    }
    x = prevX; y = prevY
  }
  return ops.reverse()
}

const CONTEXT = 3

function row(cells: (string | number | undefined)[], cls: string): HTMLTableRowElement {
  const tr = document.createElement("tr")
  tr.className = cls
  cells.forEach((c, i) => {
    const td = document.createElement("td")
    td.textContent = c === undefined ? "" : String(c)
    if (i < 2) td.className = "ln"
    if (i === 2) td.setAttribute("aria-hidden", "true")
    if (i === 3) td.className = "whitespace-pre pe-4"
    tr.append(td)
  })
  return tr
}

export const JsonDiff = {
  mounted(this: HookContext) {
    const left = (this.el.dataset.left ?? "").split("\n")
    const right = (this.el.dataset.right ?? "").split("\n")
    const ops = diffLines(left, right)
    const changes = ops.filter(o => o.kind !== "same").length

    const summary = document.createElement("p")
    summary.className = "mb-2 text-xs text-base-content/70"
    const added = ops.filter(o => o.kind === "add").length
    const removed = ops.filter(o => o.kind === "del").length
    summary.textContent = changes === 0 ? "Identical." : `${added} line(s) added, ${removed} removed.`

    const table = document.createElement("table")
    table.className = "ex-diff w-full font-mono"
    const caption = document.createElement("caption")
    caption.className = "sr-only"
    caption.textContent = `Diff of ${this.el.dataset.leftLabel ?? "left"} and ${this.el.dataset.rightLabel ?? "right"}`
    table.append(caption)
    const body = document.createElement("tbody")

    // Keep lines within CONTEXT of a change and fold the rest.
    const keep = ops.map(() => false)
    ops.forEach((o, i) => {
      if (o.kind !== "same") for (let j = Math.max(0, i - CONTEXT); j <= Math.min(ops.length - 1, i + CONTEXT); j++) keep[j] = true
    })
    if (changes === 0) keep.fill(true)

    let folded = 0
    const flush = () => {
      if (folded > 0) body.append(row(["", "", "", `⋯ ${folded} unchanged line(s)`], "fold"))
      folded = 0
    }
    ops.forEach((o, i) => {
      if (!keep[i]) { folded++; return }
      flush()
      const sign = o.kind === "add" ? "+" : o.kind === "del" ? "−" : " "
      const cls = o.kind === "add" ? "add" : o.kind === "del" ? "del" : ""
      const tr = row([o.a, o.b, sign, o.text], cls)
      if (o.kind !== "same") {
        const sr = document.createElement("span")
        sr.className = "sr-only"
        sr.textContent = o.kind === "add" ? "added: " : "removed: "
        tr.lastElementChild?.prepend(sr)
      }
      body.append(tr)
    })
    flush()

    table.append(body)
    const scroller = document.createElement("div")
    scroller.className = "max-h-[60vh] overflow-auto rounded-box border border-base-300"
    scroller.tabIndex = 0
    scroller.setAttribute("role", "region")
    scroller.setAttribute("aria-label", caption.textContent)
    scroller.append(table)
    this.el.replaceChildren(summary, scroller)
  },
}
