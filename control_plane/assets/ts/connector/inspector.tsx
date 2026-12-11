// Settings of the selected block. Every change goes straight into the
// node's data (and so into the draft); the server checks it.

import { useId } from "react"
import { Plug, Plus, RefreshCw, Trash2, X } from "lucide-react"
import { cn } from "@/lib/utils"
import { InfoTip } from "@/components/ui/info-tip"
import { SPEC } from "./blocks"
import { CHECK_MARK, CHECK_TONE, checks } from "./domain"
import { Containers } from "./containers"
import type { Api, BlockType, NodeStatus, PaletteContainer } from "./types"
import { t } from "../i18n"

type Data = Record<string, any>
interface Props {
  id: string
  type: BlockType
  data: Data
  status?: NodeStatus
  containers: PaletteContainer[]
  dockerActions: boolean
  onChange(patch: Data): void
  onDelete(): void
  onConnect(ids: string[]): void
  onCheckDomains(hosts: string[]): void
  api: Api
  tcpPorts: string[]
  udpPorts?: string[]
  wasmModules: string[]
  servers: string[]
}

// Policy options offered as suggestions (docs/LABELS.md); any option works.
const OPTION_KEYS = [
  "ipallow", "ratelimit", "ratelimit.burst", "cors.origins", "cors.methods", "cors.headers", "cors.credentials",
  "headers.request.set.x-", "headers.response.set.x-", "headers.request.remove", "headers.response.remove",
  "compress", "retries", "timeout",
]

const input = "w-full rounded-field border border-base-300 bg-base-100 px-2 py-1.5 text-sm focus:border-primary focus:outline-none"
const labelText = "mb-1 block text-xs font-medium text-base-content/70"

/** Which servers (Envoy groups) serve a route; empty = all. */
function ServersField({ value, servers, onChange }: { value: unknown; servers: string[]; onChange: (v: string) => void }) {
  const listId = useId()
  return (
    <Field label={t("Servers")} hint={t("Which servers serve this; empty = all of them. Comma-separated. Connected now: %{servers}.", { servers: servers.length ? servers.join(", ") : t("none") })}>
      {fid => (<>
        <input id={fid} className={input + " font-mono"} list={listId} placeholder={t("all servers")}
          value={Array.isArray(value) ? value.join(", ") : String(value ?? "")} onChange={e => onChange(e.target.value)} />
        <datalist id={listId}>{servers.map(s => <option key={s} value={s} />)}</datalist>
      </>)}
    </Field>
  )
}

function Field({ label, hint, children }: { label: string; hint?: string; children: (id: string) => React.ReactNode }) {
  const id = useId()
  return (
    <div className="mb-3">
      <div className="mb-1 flex items-center gap-1">
        {/* Every label starts in the same place, with or without an explanation. */}
        {hint ? <InfoTip text={hint} label={label} /> : <span className="size-5 shrink-0" aria-hidden />}
        <label htmlFor={id} className={labelText + " mb-0"}>{label}</label>
      </div>
      {children(id)}
    </div>
  )
}

function Check({ label, checked, onChange, hint }: { label: string; checked: boolean; onChange(v: boolean): void; hint?: string }) {
  return (
    <div className="mb-3 flex items-center gap-1">
      <label className="flex cursor-pointer items-center gap-2 text-sm">
        <input type="checkbox" className="checkbox checkbox-sm" checked={!!checked} onChange={e => onChange(e.target.checked)} />
        {hint && <InfoTip text={hint} label={label} />}
        <span>{label}</span>
      </label>
    </div>
  )
}

function Pairs({ value, onChange, keyLabel, valueLabel, suggestions }: {
  value: Record<string, string>; onChange(v: Record<string, string>): void
  keyLabel: string; valueLabel: string; suggestions?: string[]
}) {
  const listId = useId()
  const rows = Object.entries(value ?? {})
  const set = (i: number, k: string, v: string) => {
    const next = rows.map((r, j) => (j === i ? [k, v] : r))
    onChange(Object.fromEntries(next))
  }
  return (
    <div className="mb-3 space-y-1.5">
      {suggestions && <datalist id={listId}>{suggestions.map(s => <option key={s} value={s} />)}</datalist>}
      {rows.map(([k, v], i) => (
        <div key={i} className="flex gap-1">
          <input aria-label={keyLabel} placeholder={keyLabel} className={input + " font-mono"} list={suggestions ? listId : undefined}
            value={k} onChange={e => set(i, e.target.value, v)} />
          <input aria-label={valueLabel} placeholder={valueLabel} className={input + " font-mono"}
            value={String(v)} onChange={e => set(i, k, e.target.value)} />
          <button type="button" aria-label={t("Remove")} className="btn btn-ghost btn-sm btn-square"
            onClick={() => onChange(Object.fromEntries(rows.filter((_, j) => j !== i)))}>
            <X className="size-4" />
          </button>
        </div>
      ))}
      <button type="button" className="btn btn-ghost btn-xs gap-1" onClick={() => onChange({ ...Object.fromEntries(rows), "": "" })}>
        <Plus className="size-3" /> {t("Add")}
      </button>
    </div>
  )
}

type MatchRow = { name: string; value: string; regex?: boolean }

/** Header / query parameter matches: name, value, and "regular expression". */
function MatchRows({ value, onChange, nameLabel }: { value: unknown; onChange(v: MatchRow[]): void; nameLabel: string }) {
  const rows: MatchRow[] = Array.isArray(value) ? value : []
  const set = (i: number, patch: Partial<MatchRow>) => onChange(rows.map((r, j) => (j === i ? { ...r, ...patch } : r)))
  return (
    <div className="mb-3 space-y-1.5">
      {rows.map((r, i) => (
        <div key={i} className="flex items-center gap-1">
          <input aria-label={nameLabel} placeholder={nameLabel} className={input + " font-mono"}
            value={r.name ?? ""} onChange={e => set(i, { name: e.target.value })} />
          <input aria-label={t("value")} placeholder={r.regex ? "^beta-.*" : t("value")} className={input + " font-mono"}
            value={r.value ?? ""} onChange={e => set(i, { value: e.target.value })} />
          <label className="flex shrink-0 cursor-pointer items-center gap-1 text-xs" title={t("regular expression")}>
            <input type="checkbox" className="checkbox checkbox-xs" aria-label={t("regular expression")}
              checked={!!r.regex} onChange={e => set(i, { regex: e.target.checked })} />
            <span aria-hidden>.*</span>
          </label>
          <button type="button" aria-label={t("Remove")} className="btn btn-ghost btn-sm btn-square"
            onClick={() => onChange(rows.filter((_, j) => j !== i))}>
            <X className="size-4" />
          </button>
        </div>
      ))}
      <button type="button" className="btn btn-ghost btn-xs gap-1" onClick={() => onChange([...rows, { name: "", value: "" }])}>
        <Plus className="size-3" /> {t("Add")}
      </button>
    </div>
  )
}

const METHODS = ["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE", "OPTIONS", "CONNECT", "TRACE"]

// A translated sentence with one placeholder shown as code.
function withCode(text: string, key: string, code: string) {
  const [a, b = ""] = text.split(`%{${key}}`)
  return <>{a}<code>{code}</code>{b}</>
}

const list = (s: string) => s.split(/[\s,]+/).map(x => x.trim()).filter(Boolean)

export function Inspector({ id, type, data: d, status, containers, dockerActions, onChange, onDelete, onConnect, onCheckDomains, api, tcpPorts, udpPorts = [], wasmModules, servers }: Props) {
  const spec = SPEC[type]
  const problems = status?.problems ?? []
  const c = status?.container
  const ports = containers.find(x => x.name === d.container || x.service === d.container)?.ports ?? []

  return (
    <div className="p-3">
      <div className="mb-3 flex items-center gap-2">
        <InfoTip text={spec.hint} label={spec.label} />
        <spec.icon className="size-4" aria-hidden />
        <h2 className="font-medium">{spec.label}</h2>
        <span className="flex-1" />
        <button type="button" className="btn btn-ghost btn-xs gap-1 text-error disabled:opacity-40" onClick={onDelete}>
          <Trash2 className="size-3.5" /> {t("Delete")}
        </button>
      </div>

      {problems.length > 0 && (
        <ul role="alert" className="mb-3 space-y-1 rounded-field bg-error/10 p-2 text-xs text-error">
          {problems.map((p, i) => <li key={i}>{p.message}</li>)}
        </ul>
      )}

      {type === "domain" && (<>
        <Field label={t("Domain names")} hint={t("One per line. Point their DNS at this server first.")}>
          {fid => <textarea id={fid} rows={3} className={input + " font-mono"} value={d.hosts ?? ""}
            placeholder="shop.example.com" onChange={e => onChange({ hosts: e.target.value })} />}
        </Field>
        <Check label={t("HTTPS")} hint={t("Get a certificate automatically")} checked={d.tls} onChange={v => onChange({ tls: v })} />
        {d.tls && <Check label={t("Redirect HTTP to HTTPS")} checked={d.redirect !== false} onChange={v => onChange({ redirect: v })} />}
        <ServersField value={d.servers} servers={servers} onChange={v => onChange({ servers: v })} />
        {status?.domain && status.domain.length > 0 && (
          <section aria-label={t("Domain checks")} className="mt-1">
            <div className="mb-1 flex items-center">
              <p className={labelText + " mb-0 flex-1"}>{t("Checks")}</p>
              <button type="button" className="btn btn-ghost btn-xs gap-1"
                onClick={() => onCheckDomains(status.domain!.map(h => h.host))}>
                <RefreshCw className="size-3" /> {t("Check again")}
              </button>
            </div>
            {status.domain.map(h => (
              <div key={h.host} className="mb-2 rounded-field border border-base-300 p-2">
                <p className="mb-1 font-mono text-xs">{h.host}</p>
                <ul className="space-y-1">
                  {checks(h).map(ch => (
                    <li key={ch.key} className="flex gap-2 text-xs">
                      <span className={cn("h-fit shrink-0 rounded px-1 font-medium", CHECK_TONE[ch.state])}>
                        {ch.label} {CHECK_MARK[ch.state]}
                      </span>
                      <span className="text-base-content/75">{ch.text}</span>
                    </li>
                  ))}
                </ul>
              </div>
            ))}
          </section>
        )}
      </>)}

      {type === "path" && (<>
        <Field label={t("Match")}>
          {fid => <select id={fid} className={input} value={d.match ?? "prefix"} onChange={e => onChange({ match: e.target.value })}>
            <option value="prefix">{t("starts with")}</option><option value="exact">{t("is exactly")}</option><option value="regex">{t("regular expression")}</option>
          </select>}
        </Field>
        <Field label={t("Path")}>{fid => <input id={fid} className={input + " font-mono"} value={d.value ?? ""} placeholder="/api"
          onChange={e => onChange({ value: e.target.value })} />}</Field>
        {(d.match ?? "prefix") !== "regex" && (
          <Field label={t("Rewrite to")} hint={(d.match ?? "prefix") === "prefix"
            ? t("The path the app receives instead of the matched one: with /anower → /route123, /anower/x reaches the app as /route123/x. Leave empty to keep the path.")
            : t("The path the app receives instead. Leave empty to keep it.")}>
            {fid => <input id={fid} className={input + " font-mono"} value={d.rewrite ?? ""} placeholder="/route123"
              onChange={e => onChange({ rewrite: e.target.value, ...(e.target.value ? { strip_prefix: false } : {}) })} />}
          </Field>
        )}
        {(d.match ?? "prefix") === "prefix" && !d.rewrite && (
          <Check label={t("Strip the path")} hint={t("/api/x reaches the app as /x")} checked={d.strip_prefix} onChange={v => onChange({ strip_prefix: v })} />
        )}
        <Field label={t("Timeout")} hint={t("e.g. 30s (default 15s)")}>{fid => <input id={fid} className={input} value={d.timeout ?? ""}
          onChange={e => onChange({ timeout: e.target.value })} />}</Field>
        <Field label={t("Method")} hint={t("Only requests with this method take this path; others go on to the next matching path on the domain.")}>
          {fid => <select id={fid} className={input} value={d.method ?? ""} onChange={e => onChange({ method: e.target.value || null })}>
            <option value="">{t("any method")}</option>
            {METHODS.map(m => <option key={m} value={m}>{m}</option>)}
          </select>}
        </Field>
        <div className="mb-1 flex items-center gap-1">
          <InfoTip label={t("Only requests with these headers")} text={t("Each row must match: the header has exactly this value, or with .* ticked its whole value matches the regular expression (RE2). Use it to send canary or beta traffic to another app: put this path next to one without matches.")} />
          <p className={labelText + " mb-0"}>{t("Only requests with these headers")}</p>
        </div>
        <MatchRows value={d.headers} onChange={v => onChange({ headers: v })} nameLabel={t("header")} />
        <div className="mb-1 flex items-center gap-1">
          <InfoTip label={t("Only requests with these query parameters")} text={t("Each row must match: the query parameter has exactly this value, or with .* ticked its value matches the regular expression (RE2).")} />
          <p className={labelText + " mb-0"}>{t("Only requests with these query parameters")}</p>
        </div>
        <MatchRows value={d.query} onChange={v => onChange({ query: v })} nameLabel={t("parameter")} />
      </>)}

      {type === "policy" && (<>
        <p className={labelText}>{t("Options")}</p>
        <Pairs value={d.options} onChange={v => onChange({ options: v })} keyLabel={t("option")} valueLabel={t("value")} suggestions={OPTION_KEYS} />
        <Field label={t("Named policies")} hint={t("Defined by labels or route files, e.g. baseline")}>
          {fid => <input id={fid} className={input + " font-mono"} value={(d.use ?? []).join(", ")}
            onChange={e => onChange({ use: list(e.target.value) })} />}
        </Field>
      </>)}

      {type === "transform" && (<>
        <div className="mb-1 flex items-center gap-1">
          <InfoTip label={t("values")} text={t("Values may use variables: {client_ip} (the visitor's address), {host}, {path} (with the query), {method}, {header:x-name} (a request header), {query:name} (a query parameter). Anything else is literal text.")} />
          <p className={labelText + " mb-0"}>{t("Request headers to set")}</p>
        </div>
        <Pairs value={d.request_set} onChange={v => onChange({ request_set: v })} keyLabel={t("header")} valueLabel={t("value")} />
        <Field label={t("Request headers to remove")} hint={t("Comma-separated names")}>
          {fid => <input id={fid} className={input + " font-mono"} value={(d.request_remove ?? []).join(", ")}
            onChange={e => onChange({ request_remove: list(e.target.value) })} />}
        </Field>
        <p className={labelText}>{t("Query parameters to set")}</p>
        <Pairs value={d.query_set} onChange={v => onChange({ query_set: v })} keyLabel={t("parameter")} valueLabel={t("value")} />
        <Field label={t("Query parameters to remove")} hint={t("Comma-separated names")}>
          {fid => <input id={fid} className={input + " font-mono"} value={(d.query_remove ?? []).join(", ")}
            onChange={e => onChange({ query_remove: list(e.target.value) })} />}
        </Field>
        <p className={labelText}>{t("Response headers to set")}</p>
        <Pairs value={d.response_set} onChange={v => onChange({ response_set: v })} keyLabel={t("header")} valueLabel={t("value")} />
        <Field label={t("Response headers to remove")} hint={t("Comma-separated names")}>
          {fid => <input id={fid} className={input + " font-mono"} value={(d.response_remove ?? []).join(", ")}
            onChange={e => onChange({ response_remove: list(e.target.value) })} />}
        </Field>
      </>)}

      {type === "auth" && (<>
        <Field label={t("Kind")}>
          {fid => <select id={fid} className={input} value={d.kind ?? "signin"} onChange={e => onChange({ kind: e.target.value })}>
            <option value="signin">{t("envex sign-in (your console account)")}</option>
            <option value="basic">{t("Basic auth (user names and password hashes)")}</option>
            <option value="forward">{t("Forward auth (Authelia, Authentik, oauth2-proxy)")}</option>
          </select>}
        </Field>
        {d.kind === "basic" && (<>
          <p className={labelText}>{t("Users")}</p>
          <Pairs value={d.users} onChange={v => onChange({ users: v })} keyLabel={t("user")} valueLabel={t("bcrypt/argon2id hash")} />
          <p className="mb-3 text-xs text-base-content/55">{withCode(t("Make a hash with %{command}; never a plain password."), "command", "just basicauth-hash <user>")}</p>
          <Field label={t("Realm")}>{fid => <input id={fid} className={input} value={d.realm ?? ""} onChange={e => onChange({ realm: e.target.value })} />}</Field>
        </>)}
        {d.kind === "forward" && (<>
          <Field label={t("Auth service URL")}>{fid => <input id={fid} className={input + " font-mono"} value={d.url ?? ""}
            placeholder="http://authelia:9091/api/authz/forward-auth" onChange={e => onChange({ url: e.target.value })} />}</Field>
          <Field label={t("Headers passed to the app")}>{fid => <input id={fid} className={input + " font-mono"}
            value={(d.response_headers ?? []).join(", ")} placeholder="Remote-User, Remote-Groups"
            onChange={e => onChange({ response_headers: list(e.target.value) })} />}</Field>
        </>)}
        {(d.kind ?? "signin") === "signin" && (<>
          <p className="mb-3 text-xs text-base-content/60">{t("Visitors sign in with the envex console account; the app receives Remote-User, and Remote-Groups for single sign-on users.")}</p>
          <Field label={t("Only these groups")} hint={t("Comma-separated, as your identity provider names them. Empty: anyone signed in")}>
            {fid => <input id={fid} className={input + " font-mono"} value={(d.groups ?? []).join(", ")}
              onChange={e => onChange({ groups: list(e.target.value) })} />}
          </Field>
          <Field label={t("Or these users")} hint={t("Comma-separated user names")}>
            {fid => <input id={fid} className={input + " font-mono"} value={(d.users ?? []).join(", ")}
              onChange={e => onChange({ users: list(e.target.value) })} />}
          </Field>
        </>)}
      </>)}

      {type === "service" && (<>
        <Field label={t("Protocol to the app")}>
          {fid => <select id={fid} className={input} value={d.protocol ?? "http"} onChange={e => onChange({ protocol: e.target.value })}>
            <option value="http">HTTP/1.1</option><option value="h2c">{t("HTTP/2 without TLS (h2c)")}</option><option value="grpc">gRPC</option>
          </select>}
        </Field>
        <Field label={t("Health check path")} hint={t("Envoy stops sending traffic to failing replicas")}>
          {fid => <input id={fid} className={input + " font-mono"} value={d.healthcheck_path ?? ""} placeholder="/health"
            onChange={e => onChange({ healthcheck_path: e.target.value })} />}
        </Field>
        <Check label={t("HTTPS to the app")} checked={d.backend_tls} onChange={v => onChange({ backend_tls: v })} />
        {d.backend_tls && (<>
          <Field label={t("Name in its certificate")}>{fid => <input id={fid} className={input + " font-mono"} value={d.servername ?? ""}
            onChange={e => onChange({ servername: e.target.value })} />}</Field>
          <Check label={t("Don't check its certificate")} hint={t("Only for self-signed certificates")} checked={d.insecure}
            onChange={v => onChange({ insecure: v })} />
        </>)}
        <Field label={t("Host header")} hint={t("Leave empty to pass the visitor's")}>
          {fid => <input id={fid} className={input + " font-mono"} value={d.backend_host ?? ""}
            onChange={e => onChange({ backend_host: e.target.value })} />}
        </Field>
        <Field label={t("Requests copied, %")} hint={t("Connect the square dot under this block to a container or server: it gets a copy of each request (or of this share of them) to test a new version with real traffic. Visitors only get this service's answers. Envoy adds -shadow to the copies' Host header.")}>
          {fid => <input id={fid} type="number" min={1} max={100} className={input} value={d.mirror_percent ?? ""} placeholder="100"
            onChange={e => onChange({ mirror_percent: e.target.value === "" ? null : Number(e.target.value) })} />}
        </Field>
      </>)}

      {type === "container" && (<>
        <Field label={t("Container or compose service")}>
          {fid => <select id={fid} className={input + " font-mono"} value={d.container ?? ""} onChange={e => onChange({ container: e.target.value })}>
            <option value="">{t("choose…")}</option>
            {d.container && !containers.some(x => x.name === d.container || x.service === d.container) &&
              <option value={d.container}>{t("%{name} (not running)", { name: d.container })}</option>}
            {containers.map(x => <option key={x.id} value={x.name}>{x.name}</option>)}
            {[...new Set(containers.map(x => x.service).filter(Boolean))].map(s =>
              <option key={"svc-" + s} value={s!}>{t("%{name} (all replicas)", { name: s! })}</option>)}
          </select>}
        </Field>
        <Field label={t("Port")} hint={ports.length ? t("Exposed: %{ports}", { ports: ports.join(", ") }) : t("The port the app listens on")}>
          {fid => <input id={fid} inputMode="numeric" className={input} value={d.port ?? ""}
            onChange={e => onChange({ port: e.target.value === "" ? null : Number(e.target.value) || e.target.value })} />}
        </Field>
        {c && c.matches > 0 && !c.on_edge && (
          <div className="rounded-field bg-warning/10 p-2 text-xs">
            <p className="mb-2">{withCode(t("Envoy can't reach this container: it isn't on the %{network} network."), "network", "envex_edge")}</p>
            {dockerActions
              ? <button type="button" className="btn btn-warning btn-xs gap-1" onClick={() => onConnect(c.off_edge)}>
                  <Plug className="size-3" /> {t("Connect it now")}
                </button>
              : <code className="block break-all">docker network connect envex_edge {d.container}</code>}
          </div>
        )}
        {c && d.container && <Containers target={d.container} status={c} api={api} enabled={dockerActions} />}
      </>)}

      {type === "middleware" && (<>
        <Field label={t("Kind")} hint={t("Lua runs a short script; Wasm runs a compiled proxy-wasm plugin from deploy/wasm (Rust, Go, C++...). Lua middleware runs first, then Wasm, in the order of the blocks.")}>
          {fid => <select id={fid} className={input} value={d.kind ?? "lua"} onChange={e => onChange({ kind: e.target.value })}>
            <option value="lua">{t("Lua script")}</option><option value="wasm">{t("Wasm plugin")}</option>
          </select>}
        </Field>
      </>)}
      {type === "middleware" && d.kind === "wasm" && (<>
        <Field label={t("Module")} hint={t("A .wasm file in deploy/wasm on this server.")}>
          {fid => <select id={fid} className={input + " font-mono"} value={d.module ?? ""} onChange={e => onChange({ module: e.target.value })}>
            <option value="">{t("choose…")}</option>
            {wasmModules.map(m => <option key={m} value={m}>{m}</option>)}
          </select>}
        </Field>
        <Field label={t("Config")} hint={t("JSON given to the plugin, e.g. {\"header\": \"x-a\", \"value\": \"1\"}. If Envoy can't start the plugin with it, envex holds back the routes using it (see Timeline) until you change it.")}>
          {fid => <textarea id={fid} rows={6} spellCheck={false} className={input + " font-mono text-xs"} value={d.config ?? ""}
            onChange={e => onChange({ config: e.target.value })} />}
        </Field>
        <Check label={t("Let requests through if it fails")} checked={d.fail_open} onChange={v => onChange({ fail_open: v })} />
      </>)}
      {type === "middleware" && d.kind !== "wasm" && (<>
        <Field label={t("Lua")} hint={t("Define on_request(handle) and/or on_response(handle) with Envoy's Lua API: handle:headers():get/add/replace/remove, handle:respond({[':status'] = '403'}, 'body') (then return true to stop), handle:httpCall(...), handle:logInfo(...). Each middleware runs in its own scope; syntax is checked before anything reaches Envoy.")}>
          {fid => <textarea id={fid} rows={14} spellCheck={false} className={input + " font-mono text-xs leading-relaxed"}
            value={d.lua ?? ""} onChange={e => onChange({ lua: e.target.value })} />}
        </Field>
        <Check label={t("Let requests through if it fails")} hint={t("By default an error in this middleware answers 503 (fail-closed), so a broken check never lets anything through. Turn this on only for optional middleware (logging, extra headers).")} checked={d.fail_open} onChange={v => onChange({ fail_open: v })} />
      </>)}

      {type === "tcp" && (<>
        <Field label={t("Port")} hint={t("Envoy listens on this port. Other containers reach it as envoy:<port> on envex_edge; from outside only if it is one of this server's published ports (ENVEX_TCP_PORTS): %{ports}.", { ports: tcpPorts.length ? tcpPorts.join(", ") : t("none set") })}>
          {fid => <input id={fid} inputMode="numeric" className={input} value={d.port ?? ""} placeholder="3307"
            onChange={e => onChange({ port: e.target.value })} />}
        </Field>
        <Field label={t("TLS passthrough for")} hint={t("Host names (comma-separated, *.example.com allowed). Only TLS connections asking for these names are forwarded, still encrypted: the app holds the certificate. Leave the port empty to use the HTTPS port (443), next to envex's own sites; a name envex already serves over HTTPS can't be passed through.")}>
          {fid => <input id={fid} className={input + " font-mono"} value={(d.sni ?? []).join(", ")} placeholder="mail.example.com"
            onChange={e => onChange({ sni: list(e.target.value) })} />}
        </Field>
        <ServersField value={d.servers} servers={servers} onChange={v => onChange({ servers: v })} />
        <Field label={t("Allowed clients")} hint={t("Addresses or networks that may connect (10.0.0.0/8, 203.0.113.7/32), comma-separated. Required on a published port.")}>
          {fid => <input id={fid} className={input + " font-mono"} value={(d.ipallow ?? []).join(", ")} placeholder="10.0.0.0/8"
            onChange={e => onChange({ ipallow: list(e.target.value) })} />}
        </Field>
        {status?.tcp && (
          <p className={cn("rounded-field p-2 text-xs", status.tcp.public || status.tcp.https ? "bg-warning/10" : "bg-base-200")}>
            {status.tcp.https
              ? t("Public on the HTTPS port: connections asking for these names go to the app still encrypted.")
              : status.tcp.public
              ? (d.ipallow ?? []).length ? t("Public: published on this server, limited to the allowed clients.") : t("Public port: add allowed clients, or the route stays off.")
              : t("Internal: reachable from containers on envex_edge as envoy:%{port}.", { port: d.port || "<port>" })}
          </p>
        )}
      </>)}

      {type === "udp" && (<>
        <Field label={t("Port")} hint={t("Envoy listens on this UDP port and forwards datagrams to what this block is wired to. Other containers reach it as envoy:<port> on envex_edge; from outside only if it is one of this server's published UDP ports (ENVEX_UDP_PORTS): %{ports}.", { ports: udpPorts.length ? udpPorts.join(", ") : t("none set") })}>
          {fid => <input id={fid} inputMode="numeric" className={input} value={d.port ?? ""} placeholder="5353"
            onChange={e => onChange({ port: e.target.value })} />}
        </Field>
        <Field label={t("Idle timeout")} hint={t("A client's session ends after this long without datagrams (default 60s). Raise it for long, quiet sessions such as VPN tunnels.")}>
          {fid => <input id={fid} className={input} value={d.idle_timeout ?? ""} placeholder="60s"
            onChange={e => onChange({ idle_timeout: e.target.value })} />}
        </Field>
        <ServersField value={d.servers} servers={servers} onChange={v => onChange({ servers: v })} />
        <Field label={t("Allowed clients")} hint={t("Addresses or networks whose datagrams are forwarded (10.0.0.0/8, 203.0.113.7/32), comma-separated; others are dropped. Required on a published port.")}>
          {fid => <input id={fid} className={input + " font-mono"} value={(d.ipallow ?? []).join(", ")} placeholder="10.0.0.0/8"
            onChange={e => onChange({ ipallow: list(e.target.value) })} />}
        </Field>
        {status?.udp && (
          <p className={cn("rounded-field p-2 text-xs", status.udp.public ? "bg-warning/10" : "bg-base-200")}>
            {status.udp.public
              ? (d.ipallow ?? []).length ? t("Public: published on this server, limited to the allowed clients.") : t("Public port: add allowed clients, or the route stays off.")
              : t("Internal: reachable from containers on envex_edge as envoy:%{port} (UDP).", { port: d.port || "<port>" })}
          </p>
        )}
      </>)}

      {type === "redirect" && (<>
        <Field label={t("Send visitors to")} hint={t("A URL like https://example.com (the visitor's path and query are kept) or https://example.com/new-page (the path is replaced).")}>
          {fid => <input id={fid} className={input + " font-mono"} value={d.url ?? ""} placeholder="https://example.com"
            onChange={e => onChange({ url: e.target.value })} />}
        </Field>
        <Field label={t("Kind")} hint={t("Permanent redirects are remembered by browsers and search engines; temporary ones aren't. 307/308 keep the request method (a POST stays a POST).")}>
          {fid => <select id={fid} className={input} value={String(d.code ?? "308")} onChange={e => onChange({ code: e.target.value })}>
            <option value="308">{t("308 permanent (keeps the method)")}</option>
            <option value="301">{t("301 permanent")}</option>
            <option value="307">{t("307 temporary (keeps the method)")}</option>
            <option value="302">{t("302 temporary")}</option>
          </select>}
        </Field>
      </>)}

      {type === "external" && (
        <Field label={t("Address")} hint={t("host:port, https://host, or host.docker.internal:port for a service on this server")}>
          {fid => <input id={fid} className={input + " font-mono"} value={d.backend ?? ""} placeholder="192.168.1.10:5000"
            onChange={e => onChange({ backend: e.target.value })} />}
        </Field>
      )}

      <p className="mt-4 text-[11px] text-base-content/40">{t("Block id:")} <code>{id}</code></p>
    </div>
  )
}
