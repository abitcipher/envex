// Texts for the React/TS islands, in the console's language.
//
// The LiveView renders the island's strings through Gettext (the same .po
// files as the rest of the console) and hands them over as JSON in a
// `data-t` attribute: { "<English msgid>": "<translation>" }. Placeholders
// stay as %{name} and are filled here. A missing key shows the English
// msgid, so an island never shows a blank.

type Dict = Record<string, string>

let dict: Dict = {}

/** Adds the strings in `el.dataset.t` (JSON) to the dictionary. */
export function loadStrings(el: HTMLElement | null | undefined): void {
  const raw = el?.dataset.t
  if (!raw) return
  try {
    dict = { ...dict, ...(JSON.parse(raw) as Dict) }
  } catch {
    // Keep English.
  }
}

/** The translation of an English msgid, with %{name} filled from `vars`. */
export function t(msgid: string, vars: Record<string, string | number> = {}): string {
  const s = dict[msgid] ?? msgid
  return s.replace(/%\{(\w+)\}/g, (m, k) => (k in vars ? String(vars[k]) : m))
}
