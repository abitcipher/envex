// Shapes shared by the Connector hook and editor; they mirror
// Envex.Connector.Graph (document) and Envex.Connector.Status (view state).

export type BlockType = "domain" | "path" | "policy" | "auth" | "service" | "container" | "external" | "redirect" | "transform" | "tcp" | "udp" | "middleware"

export interface DocNode { id: string; type: BlockType; position: { x: number; y: number }; data: Record<string, any> }
/** `sourceHandle: "mirror"`: a service's copies of requests (Graph moduledoc). */
export interface DocEdge { id: string; source: string; target: string; sourceHandle?: string }
export interface Doc { nodes?: DocNode[]; edges?: DocEdge[]; viewport?: { x: number; y: number; zoom: number } }

/** Which block may connect to which (Graph.allowed_next/0). */
export type Allowed = Record<string, string[]>

export interface PaletteContainer {
  id: string; name: string; image: string | null; project: string | null; service: string | null
  ports: number[]; health: string; state: string; on_edge: boolean; labelled: boolean
}

export interface Problem { level: "error" | "warning"; message: string }

export interface DomainHost {
  host: string
  checked: boolean
  dns: "ok" | "missing" | "elsewhere" | "unknown" | null
  addresses: string[]
  public: string[]
  reach: "ok" | "failed" | "skipped" | null
  reach_detail: string | null
  tls: boolean
  /** off | after_apply | queued | issuing | valid | renew_due | renewing | failed | acme_disabled | other_ca | unused */
  cert: string
  cert_detail: string | null
}

export interface NodeStatus {
  problems: Problem[]
  container: {
    matches: number; healthy: number; on_edge: boolean; off_edge: string[]
    containers: { id: string; name: string; health: string; state: string; on_edge: boolean }[]
  } | null
  domain: DomainHost[] | null
  tcp: { public: boolean; https?: boolean } | null
  udp?: { public: boolean } | null
}

export type LockedRoute = {
  id: string; name: string; hosts: string[]; path: string; service: string; source: string; https: boolean
  /** False for Kubernetes routes: they belong to the cluster. */
  importable?: boolean
  /** Set by the editor: draws this route into the draft. */
  onImport?: () => void
}

export interface ViewState {
  palette: PaletteContainer[]
  nodes: Record<string, NodeStatus>
  locked: LockedRoute[]
  version: number
  dirty: boolean
  docker_actions: boolean
  /** The user's role can only view: nothing can be changed or saved. */
  read_only?: boolean
  /** Wasm modules in deploy/wasm. */
  wasm_modules: string[]
  /** Published TCP ports (ENVEX_TCP_PORTS), as written. */
  tcp_ports: string[]
  /** Published UDP ports (ENVEX_UDP_PORTS), as written. */
  udp_ports?: string[]
  /** Servers with an Envoy connected (node clusters). */
  servers?: string[]
}

/** `lost`: addresses that work now and would stop working (need confirming). */
export interface Preview { summary: string; changes: string[]; problems: string[]; lost: string[]; error?: string }
export interface Version { version: number; at: string; routes: number }

export interface Api {
  /** Saves on top of revision `rev`; a conflict returns the current draft. */
  saveDraft(doc: Doc, rev: number): Promise<{ rev?: number; conflict?: boolean; doc?: Doc; error?: string }>
  preview(doc: Doc): Promise<Preview>
  /** `acceptLost`: the lost addresses the user confirmed. */
  apply(doc: Doc, acceptLost: string[]): Promise<{ version?: number; rev?: number; error?: string; lost?: string[] }>
  connect(ids: string[]): void
  checkDomains(hosts: string[]): void
  containerAction(id: string, action: "start" | "stop" | "restart", name: string): Promise<{ ok?: boolean; error?: string }>
  logs(id: string): Promise<{ lines?: ["stdout" | "stderr", string][]; error?: string }>
  stopped(ref: string): Promise<{ containers: { id: string; name: string; state: string; status: string }[] }>
  export(doc: Doc): Promise<{ yaml?: string; filename?: string; error?: string }>
  versions(): Promise<{ versions: Version[] }>
  restore(version: number): Promise<{ doc?: Doc; rev?: number; error?: string }>
  /** Draws label / route-file routes into the draft; per route, options left out. */
  importRoutes(names: string[]): Promise<{ doc?: Doc; rev?: number; skipped?: Record<string, string[]>; error?: string }>
}
