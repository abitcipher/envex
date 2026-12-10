// Info tips (EnvexWeb.ConsoleComponents.info/1): hover and keyboard focus
// show them through CSS; this makes a click or tap keep one open, and Esc
// or a click elsewhere close it. One listener for the whole page, so tips
// added by LiveView updates work without hooks.

const OPEN = "data-open"

function closeAll(except) {
  for (const tip of document.querySelectorAll(`[data-info][${OPEN}]`)) {
    if (tip === except) continue
    tip.removeAttribute(OPEN)
    tip.querySelector("[data-info-toggle]")?.setAttribute("aria-expanded", "false")
  }
}

document.addEventListener("click", e => {
  const toggle = e.target.closest?.("[data-info-toggle]")
  if (!toggle) return closeAll(null)
  const tip = toggle.closest("[data-info]")
  const open = !tip.hasAttribute(OPEN)
  closeAll(tip)
  tip.toggleAttribute(OPEN, open)
  toggle.setAttribute("aria-expanded", String(open))
})

document.addEventListener("keydown", e => {
  if (e.key === "Escape") closeAll(null)
})
