// If you want to use Phoenix channels, run `mix help phx.gen.channel`
// to get started and then uncomment the line below.
// import "./user_socket.js"

// You can include dependencies in two ways.
//
// The simplest option is to put them in assets/vendor and
// import them using relative paths:
//
//     import "../vendor/some-package.js"
//
// Alternatively, you can `npm install some-package --prefix assets` and import
// them using a path starting with the package name:
//
//     import "some-package"
//
// If you have dependencies that try to import CSS, esbuild will generate a separate `app.css` file.
// To load it, simply add a second `<link>` to your `root.html.heex` file.

// Include phoenix_html to handle method=PUT/DELETE in forms and buttons.
import "phoenix_html"
// Establish Phoenix Socket and LiveView configuration.
import {Socket} from "phoenix"
import {LiveSocket} from "phoenix_live_view"
import {hooks as colocatedHooks} from "phoenix-colocated/envex"
import topbar from "../vendor/topbar"
import {Topology} from "../ts/topology/hook"
import {Connector} from "../ts/connector/hook"
import "./info_tips"
import "./abris"
import {JsonDiff} from "../ts/json_diff"

const csrfToken = document.querySelector("meta[name='csrf-token']").getAttribute("content")
// ── Browser preferences (edited on /settings, schema in Envex.Settings) ──────
const PREFS_KEY = "envex:prefs"
function readPrefs() {
  let prefs = {}
  try { prefs = JSON.parse(localStorage.getItem(PREFS_KEY) || "{}") } catch { prefs = {} }
  // Theme lives in Phoenix's FOUC-safe key; absent means "system".
  try { prefs.theme = localStorage.getItem("phx:theme") || "system" } catch { prefs.theme = "system" }
  return prefs
}
// The Settings page pushes the validated preferences after each change.
window.addEventListener("phx:prefs:save", ({detail: prefs}) => {
  const {theme, language, ...rest} = prefs
  try { localStorage.setItem(PREFS_KEY, JSON.stringify(rest)) } catch { /* not persisted; applies to this page only */ }
  // Same event the root layout's theme script handles (it also persists the theme).
  window.dispatchEvent(new CustomEvent("phx:set-theme", {detail: {theme}}))
  setLanguage(language)
})

// The language is a cookie the server reads (EnvexWeb.Locale), so even the
// first HTML of a page is translated. A change reloads the page in it.
const LOCALE_COOKIE = "envex_locale"
const localeCookie = () =>
  document.cookie.split("; ").find(c => c.startsWith(LOCALE_COOKIE + "="))?.split("=")[1] || "auto"
function setLanguage(language) {
  if (!language || language === localeCookie()) return
  const secure = location.protocol === "https:" ? "; Secure" : ""
  document.cookie = language === "auto"
    ? `${LOCALE_COOKIE}=; path=/; max-age=0; SameSite=Lax${secure}`
    : `${LOCALE_COOKIE}=${encodeURIComponent(language)}; path=/; max-age=31536000; SameSite=Lax${secure}`
  location.reload()
}

// Copy buttons: <button command="--copy" commandfor="id"> + a role="status"
// sibling that shows and announces the result (Invoker Commands, with a
// click fallback where CommandEvent is missing).
const copyTimers = new WeakMap()
let lastCopyMessage = ""
const reportCopy = (button, ok) => {
  const tip = button.nextElementSibling
  clearTimeout(copyTimers.get(button))
  button.removeAttribute("data-copied"); button.removeAttribute("data-failed")
  let message = ok ? "Copied" : "Copy failed"
  if (message === lastCopyMessage) message += "\u00A0" // VoiceOver skips repeats
  lastCopyMessage = message
  if (tip) tip.textContent = ""
  void button.offsetWidth
  button.setAttribute(ok ? "data-copied" : "data-failed", "")
  requestAnimationFrame(() => { if (tip) tip.textContent = message })
  copyTimers.set(button, setTimeout(() => {
    button.removeAttribute("data-copied"); button.removeAttribute("data-failed")
    if (tip) tip.textContent = ""
  }, 2000))
}
const copyFrom = async (button, target) => {
  const text = target.matches("input, textarea") ? target.value : target.innerText.trim()
  if (!text) return
  try { await navigator.clipboard.writeText(text); reportCopy(button, true) }
  catch { reportCopy(button, false) }
}
if ("CommandEvent" in window) {
  document.addEventListener("command", e => {
    if (e.command === "--copy") copyFrom(e.source, e.target)
  }, true)
} else {
  document.addEventListener("click", e => {
    if (e.defaultPrevented) return
    const button = e.target instanceof Element && e.target.closest('button[command="--copy"]')
    const target = button && document.getElementById(button.getAttribute("commandfor"))
    if (target) copyFrom(button, target)
  })
}

// A new API token was created: clear the name field (it may have focus).
window.addEventListener("phx:token:created", () => {
  document.getElementById("token-form")?.reset()
})

// "Show password" on the sign-in page (a plain controller page, no LiveView).
document.addEventListener("change", e => {
  const id = e.target instanceof HTMLInputElement && e.target.dataset.showPassword
  const input = id && document.getElementById(id)
  if (input instanceof HTMLInputElement) input.type = e.target.checked ? "text" : "password"
})

window.addEventListener("phx:prefs:reset", () => {
  try { localStorage.removeItem(PREFS_KEY) } catch { /* nothing stored */ }
  window.dispatchEvent(new CustomEvent("phx:set-theme", {detail: {theme: "system"}}))
  setLanguage("auto")
})

const liveSocket = new LiveSocket("/live", Socket, {
  longPollFallbackMs: 2500,
  // A function, so every LiveView join (including live navigation) sends the
  // current browser preferences. The server validates them (Envex.Settings).
  params: () => ({_csrf_token: csrfToken, prefs: readPrefs()}),
  hooks: {...colocatedHooks, Topology, Connector, JsonDiff},
})

// Show progress bar on live navigation and form submits
topbar.config({barColors: {0: "#29d"}, shadowColor: "rgba(0, 0, 0, .3)"})
window.addEventListener("phx:page-loading-start", _info => topbar.show(300))
window.addEventListener("phx:page-loading-stop", _info => topbar.hide())

// connect if there are any LiveViews on the page
liveSocket.connect()

// expose liveSocket on window for web console debug logs and latency simulation:
// >> liveSocket.enableDebug()
// >> liveSocket.enableLatencySim(1000)  // enabled for duration of browser session
// >> liveSocket.disableLatencySim()
window.liveSocket = liveSocket

// The lines below enable quality of life phoenix_live_reload
// development features:
//
//     1. stream server logs to the browser console
//     2. click on elements to jump to their definitions in your code editor
//
if (process.env.NODE_ENV === "development") {
  window.addEventListener("phx:live_reload:attached", ({detail: reloader}) => {
    // Enable server log streaming to client.
    // Disable with reloader.disableServerLogs()
    reloader.enableServerLogs()

    // Open configured PLUG_EDITOR at file:line of the clicked element's HEEx component
    //
    //   * click with "c" key pressed to open at caller location
    //   * click with "d" key pressed to open at function component definition location
    let keyDown
    window.addEventListener("keydown", e => keyDown = e.key)
    window.addEventListener("keyup", _e => keyDown = null)
    window.addEventListener("click", e => {
      if(keyDown === "c"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtCaller(e.target)
      } else if(keyDown === "d"){
        e.preventDefault()
        e.stopImmediatePropagation()
        reloader.openEditorAtDef(e.target)
      }
    }, true)

    window.liveReloader = reloader
  })
}

