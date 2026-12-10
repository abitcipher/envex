// Starting points: a few blocks already wired, placed at a point on the
// canvas with fresh ids. Containers are left to choose (the inspector lists
// the running ones).

import type { Edge, Node } from "@xyflow/react"
import { Boxes, CornerUpRight, LayoutTemplate, ShieldCheck, Split, type LucideIcon } from "lucide-react"
import { SPEC, newId } from "./blocks"
import type { BlockType } from "./types"
import { t } from "../i18n"

export interface Template { id: string; label: string; hint: string; icon: LucideIcon; build(at: { x: number; y: number }): { nodes: Node[]; edges: Edge[] } }

type Part = [key: string, type: BlockType, col: number, row: number, data?: Record<string, any>]

function make(parts: Part[], links: [string, string][]) {
  return (at: { x: number; y: number }) => {
    const ids = new Map(parts.map(([k, type]) => [k, newId(type)]))
    const nodes: Node[] = parts.map(([k, type, col, row, data]) => ({
      id: ids.get(k)!, type, position: { x: at.x + col * 290, y: at.y + row * 110 },
      data: { ...SPEC[type].defaults, ...data },
    }))
    const edges: Edge[] = links.map(([a, b]) => ({ id: newId("edge"), source: ids.get(a)!, target: ids.get(b)! }))
    return { nodes, edges }
  }
}

export const TEMPLATES: Template[] = [
  {
    id: "site", label: t("Domain → container"), hint: t("A site on its own domain, with HTTPS"), icon: LayoutTemplate,
    build: make([["d", "domain", 0, 0], ["c", "container", 1, 0]], [["d", "c"]]),
  },
  {
    id: "paths", label: t("Domain + paths"), hint: t("/ to one app, /api to another (path stripped)"), icon: Split,
    build: make(
      [["d", "domain", 0, 0.5], ["root", "path", 1, 0, { value: "/" }], ["api", "path", 1, 1, { value: "/api", strip_prefix: true }],
       ["web", "container", 2, 0], ["backend", "container", 2, 1]],
      [["d", "root"], ["d", "api"], ["root", "web"], ["api", "backend"]],
    ),
  },
  {
    id: "private", label: t("Protected app"), hint: t("Only you get in (envex sign-in)"), icon: ShieldCheck,
    build: make([["d", "domain", 0, 0], ["a", "auth", 1, 0, { kind: "signin" }], ["c", "container", 2, 0]], [["d", "a"], ["a", "c"]]),
  },
  {
    id: "www", label: t("www → main domain"), hint: t("www.example.com redirects to example.com, which serves the app"), icon: CornerUpRight,
    build: make(
      [["www", "domain", 0, 0, { hosts: "www.example.com" }], ["r", "redirect", 1, 0, { url: "https://example.com" }],
       ["apex", "domain", 0, 1.3, { hosts: "example.com" }], ["c", "container", 1, 1.3]],
      [["www", "r"], ["apex", "c"]],
    ),
  },
  {
    id: "balanced", label: t("Load-balanced"), hint: t("A service with a health check over two containers"), icon: Boxes,
    build: make(
      [["d", "domain", 0, 0.5], ["s", "service", 1, 0.5, { healthcheck_path: "/health" }], ["c1", "container", 2, 0], ["c2", "container", 2, 1]],
      [["d", "s"], ["s", "c1"], ["s", "c2"]],
    ),
  },
]
