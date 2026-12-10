// An explanation behind a small (i) icon, like the server-side
// EnvexWeb.ConsoleComponents.info/1: shown on hover and keyboard focus,
// kept open by a click or tap, closed by Esc or a click elsewhere. Screen
// readers get the text as the icon's description.
//
// The bubble is rendered at the end of <body> with fixed positioning, kept
// inside the window, so scrolling panels (palette, inspector) never clip it.

import { useEffect, useId, useRef, useState } from "react"
import { createPortal } from "react-dom"
import { Info } from "lucide-react"
import { cn } from "@/lib/utils"
import { t } from "../../i18n"

const WIDTH = 288
const MARGIN = 8

export function InfoTip({ text, label, className }: { text: string; label?: string; className?: string }) {
  const id = useId()
  const button = useRef<HTMLButtonElement>(null)
  const [pos, setPos] = useState<{ left?: number; right?: number; top: number } | null>(null)
  const [hovered, setHovered] = useState(false)
  const [pinned, setPinned] = useState(false)
  const shown = hovered || pinned

  const place = () => {
    const r = button.current?.getBoundingClientRect()
    if (!r) return
    // Below the icon, or above it when there is no room below.
    const below = r.bottom + 6
    const top = below + 120 > window.innerHeight ? Math.max(MARGIN, r.top - 6 - 120) : below
    // It grows from the icon in the reading direction.
    if (getComputedStyle(button.current!).direction === "rtl") {
      const right = Math.min(Math.max(MARGIN, window.innerWidth - r.right - 8), window.innerWidth - WIDTH - MARGIN)
      setPos({ right, top })
    } else {
      const left = Math.min(Math.max(MARGIN, r.left - 8), window.innerWidth - WIDTH - MARGIN)
      setPos({ left, top })
    }
  }

  // While pinned: a click elsewhere, Esc, scrolling or resizing closes it.
  useEffect(() => {
    if (!pinned) return
    const close = (e: Event) => {
      if (e instanceof MouseEvent && button.current?.contains(e.target as Node)) return
      setPinned(false)
    }
    const esc = (e: KeyboardEvent) => { if (e.key === "Escape") setPinned(false) }
    document.addEventListener("click", close, true)
    document.addEventListener("keydown", esc)
    window.addEventListener("resize", close)
    document.addEventListener("scroll", close, true)
    return () => {
      document.removeEventListener("click", close, true)
      document.removeEventListener("keydown", esc)
      window.removeEventListener("resize", close)
      document.removeEventListener("scroll", close, true)
    }
  }, [pinned])

  return (
    <>
      <button
        ref={button}
        type="button"
        aria-label={label ? t("About %{label}", { label }) : t("More information")}
        aria-describedby={id}
        aria-expanded={pinned}
        className={cn(
          "nodrag inline-grid size-5 shrink-0 place-items-center rounded-full text-base-content/45 transition-colors hover:text-base-content/80 focus-visible:text-base-content focus-visible:outline-2 focus-visible:outline-primary",
          className,
        )}
        onMouseEnter={() => { place(); setHovered(true) }}
        onMouseLeave={() => setHovered(false)}
        onFocus={e => { if (e.target.matches(":focus-visible")) { place(); setHovered(true) } }}
        onBlur={() => setHovered(false)}
        onClick={e => { e.stopPropagation(); e.preventDefault(); place(); setPinned(p => !p) }}
      >
        <Info className="size-3.5" aria-hidden />
      </button>
      {createPortal(
        <span
          id={id}
          role="tooltip"
          style={pos ? { left: pos.left, right: pos.right, top: pos.top, width: "max-content", maxWidth: WIDTH } : undefined}
          className={cn(
            "fixed z-[1000] rounded-field bg-neutral px-3 py-2 text-xs leading-relaxed text-neutral-content shadow-lg transition-opacity duration-150",
            shown && pos ? "visible opacity-100" : "invisible pointer-events-none opacity-0",
          )}
        >
          {text}
        </span>,
        document.body,
      )}
    </>
  )
}
