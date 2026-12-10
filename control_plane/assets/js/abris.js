// "Rainbow glowy hover effect for abris": lights the outline of every `.abris` and `.abris-glow`
// near the pointer. One passive listener, one frame per animation tick.
const NEAR = 120 // px around a frame where its outline starts to light up
let frame = 0
let last = null

function paint() {
  frame = 0
  for (const el of document.querySelectorAll(".abris, .abris-glow")) {
    const r = el.getBoundingClientRect()
    if (!last || r.width === 0) { el.style.setProperty("--abris-on", "0"); continue }
    const x = last.x - r.left, y = last.y - r.top
    const near = x > -NEAR && y > -NEAR && x < r.width + NEAR && y < r.height + NEAR
    el.style.setProperty("--abris-on", near ? "1" : "0")
    if (near) {
      el.style.setProperty("--abris-x", `${x}px`)
      el.style.setProperty("--abris-y", `${y}px`)
    }
  }
}

function schedule() { if (!frame) frame = requestAnimationFrame(paint) }

document.addEventListener("pointermove", e => {
  if (e.pointerType === "touch") return
  last = {x: e.clientX, y: e.clientY}
  schedule()
}, {passive: true})
document.documentElement.addEventListener("pointerleave", () => { last = null; schedule() })
window.addEventListener("blur", () => { last = null; schedule() })
