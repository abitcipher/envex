// The Connector's blocks: what each looks like, what it starts with, and a
// one-line summary for the canvas. Wiring rules come from the server
// (Envex.Connector.Graph.allowed_next/0), so they can't drift apart.

import { Box, Cable, Code2, CornerUpRight, ExternalLink, Globe, KeyRound, Radio, Route, Server, Shield, Wand2, type LucideIcon } from "lucide-react"
import type { BlockType } from "./types"
import { t } from "../i18n"

export interface BlockSpec {
  type: BlockType
  label: string
  hint: string
  icon: LucideIcon
  /** daisyUI colour token, readable in both themes. */
  tone: "primary" | "secondary" | "accent" | "warning" | "info" | "success" | "neutral"
  hasIn: boolean
  hasOut: boolean
  defaults: Record<string, any>
}

export const BLOCKS: BlockSpec[] = [
  { type: "domain", label: t("Domain"), hint: t("A host name pointed at this server"), icon: Globe, tone: "primary",
    hasIn: false, hasOut: true, defaults: { hosts: "", tls: true, redirect: true } },
  { type: "tcp", label: t("TCP port"), hint: t("Forward a port to a database or other TCP service (on this host or another server)"), icon: Cable, tone: "info",
    hasIn: false, hasOut: true, defaults: { port: "", ipallow: [] } },
  { type: "udp", label: t("UDP port"), hint: t("Forward a UDP port to DNS, WireGuard, a game server or another UDP service"), icon: Radio, tone: "info",
    hasIn: false, hasOut: true, defaults: { port: "", ipallow: [] } },
  { type: "path", label: t("Path"), hint: t("A path on a domain (/api, /app…)"), icon: Route, tone: "secondary",
    hasIn: true, hasOut: true, defaults: { match: "prefix", value: "/", strip_prefix: false } },
  { type: "policy", label: t("Policy"), hint: t("Rate limit, IP allow-list, CORS, headers…"), icon: Shield, tone: "accent",
    hasIn: true, hasOut: true, defaults: { options: {}, use: [] } },
  { type: "transform", label: t("Transform"), hint: t("Set or remove headers and query parameters, with values like {client_ip} or {query:db}"), icon: Wand2, tone: "accent",
    hasIn: true, hasOut: true, defaults: { request_set: {}, response_set: {}, query_set: {} } },
  { type: "middleware", label: t("Middleware"), hint: t("Your own code on each request and response: Lua, or a Wasm plugin from deploy/wasm (change headers, answer early, call another service)"), icon: Code2, tone: "accent",
    hasIn: true, hasOut: true, defaults: { lua: "function on_request(handle)\n  -- e.g. handle:headers():add(\"x-example\", \"1\")\nend\n\nfunction on_response(handle)\nend\n", fail_open: false } },
  { type: "auth", label: t("Sign-in"), hint: t("Basic auth, Authelia & co, envex sign-in"), icon: KeyRound, tone: "warning",
    hasIn: true, hasOut: true, defaults: { kind: "signin" } },
  { type: "service", label: t("Service"), hint: t("Protocol, health check, HTTPS to the app"), icon: Server, tone: "info",
    hasIn: true, hasOut: true, defaults: { protocol: "http" } },
  { type: "container", label: t("Container"), hint: t("A Docker container on this host"), icon: Box, tone: "success",
    hasIn: true, hasOut: false, defaults: { container: "", port: null } },
  { type: "external", label: t("External"), hint: t("Another server, a URL, the host itself"), icon: ExternalLink, tone: "neutral",
    hasIn: true, hasOut: false, defaults: { backend: "" } },
  { type: "redirect", label: t("Redirect"), hint: t("Send visitors to another address (www → main domain, moved pages)"), icon: CornerUpRight, tone: "primary",
    hasIn: true, hasOut: false, defaults: { url: "", code: "308" } },
]

export const SPEC: Record<BlockType, BlockSpec> = Object.fromEntries(BLOCKS.map(b => [b.type, b])) as any

// Full class names, so Tailwind finds them in this file.
export const TONE = {
  primary: { bar: "bg-primary", text: "text-primary", soft: "bg-primary/10" },
  secondary: { bar: "bg-secondary", text: "text-secondary", soft: "bg-secondary/10" },
  accent: { bar: "bg-accent", text: "text-accent", soft: "bg-accent/10" },
  warning: { bar: "bg-warning", text: "text-warning", soft: "bg-warning/10" },
  info: { bar: "bg-info", text: "text-info", soft: "bg-info/10" },
  success: { bar: "bg-success", text: "text-success", soft: "bg-success/10" },
  neutral: { bar: "bg-base-content/40", text: "text-base-content/70", soft: "bg-base-content/5" },
} as const

const AUTH = () => ({ basic: t("Basic auth"), forward: t("Forward auth"), signin: t("envex sign-in") }) as Record<string, string>

/** What a block says on the canvas, under its title. */
export function summary(type: BlockType, d: Record<string, any>): string {
  switch (type) {
    case "domain": {
      const hosts = String(d.hosts ?? "").split(/[\s,]+/).filter(Boolean)
      return hosts.length ? hosts.join(", ") + (d.tls ? " · HTTPS" : "") : t("no domain yet")
    }
    case "path": {
      const m = d.match === "exact" ? "= " : d.match === "regex" ? "~ " : ""
      const rows = (l: unknown, sep: string) => (Array.isArray(l) ? l : [])
        .filter((r: any) => r && String(r.name ?? "").trim())
        .map((r: any) => `${String(r.name).trim()}${r.regex ? "~" : sep}${r.value ?? ""}`)
      const extra = [...rows(d.headers, "="), ...rows(d.query, "=").map(q => "?" + q)]
      return (d.method ? `${d.method} ` : "") + `${m}${d.value || "/"}` +
        (d.rewrite ? ` → ${d.rewrite}` : d.strip_prefix ? " · " + t("strip") : "") +
        (extra.length ? " · " + extra.join(" · ") : "")
    }
    case "policy": {
      const keys = Object.keys(d.options ?? {})
      const use = (d.use ?? []) as string[]
      const parts = [...use.map(u => `⟨${u}⟩`), ...keys]
      return parts.length ? parts.join(", ") : t("no options yet")
    }
    case "auth":
      return AUTH()[d.kind] ?? t("choose a kind")
    case "transform": {
      const n = (m: any) => Object.keys(m ?? {}).length
      const l = (a: any) => (Array.isArray(a) ? a.length : 0)
      const parts = [
        n(d.request_set) + l(d.request_remove) && t("request %{n}", { n: n(d.request_set) + l(d.request_remove) }),
        n(d.response_set) + l(d.response_remove) && t("response %{n}", { n: n(d.response_set) + l(d.response_remove) }),
        n(d.query_set) + l(d.query_remove) && t("query %{n}", { n: n(d.query_set) + l(d.query_remove) }),
      ].filter(Boolean)
      return parts.length ? parts.join(" · ") : t("nothing changed yet")
    }
    case "service":
      return [d.protocol === "h2c" ? "HTTP/2 (h2c)" : d.protocol === "grpc" ? "gRPC" : "HTTP/1.1",
        d.backend_tls ? t("HTTPS to app") : null, d.healthcheck_path ? t("health %{path}", { path: d.healthcheck_path }) : null]
        .filter(Boolean).join(" · ")
    case "container":
      return d.container ? `${d.container}${d.port ? ":" + d.port : ""}` : t("choose a container")
    case "external":
      return d.backend || t("enter an address")
    case "middleware": {
      if (d.kind === "wasm") return `Wasm · ${d.module || t("choose a module")}` + (d.fail_open ? " · " + t("fail open") : "")
      const lines = String(d.lua ?? "").split("\n").filter((l: string) => l.trim() && !l.trim().startsWith("--")).length
      return "Lua · " + t("lines: %{n}", { n: lines }) + (d.fail_open ? " · " + t("fail open") : "")
    }
    case "tcp":
    {
      const sni = (Array.isArray(d.sni) ? d.sni : []).filter(Boolean) as string[]
      const where = d.port ? t("port %{port}", { port: d.port }) : sni.length ? t("HTTPS port") : null
      if (!where) return t("enter a port")
      return where + (sni.length ? " · 🔒 " + sni.join(", ") : "") +
        ((d.ipallow ?? []).length ? " · " + t("allowed: %{n}", { n: (d.ipallow ?? []).length }) : "")
    }
    case "udp":
      if (!d.port) return t("enter a port")
      return t("UDP port %{port}", { port: d.port }) +
        ((d.ipallow ?? []).length ? " · " + t("allowed: %{n}", { n: (d.ipallow ?? []).length }) : "")
    case "redirect":
      return d.url ? `${d.code ?? "308"} → ${d.url}` : t("enter where to send visitors")
  }
}

export const newId = (type: string) => `${type}-${Math.random().toString(36).slice(2, 8)}`
