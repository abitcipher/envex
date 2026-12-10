// A Domain block's host, as three checks: DNS points here, the domain
// reaches this Envoy, the certificate. Each has a state (for the badge) and
// a sentence that says what to do.

import type { DomainHost } from "./types"
import { t } from "../i18n"

export type CheckState = "ok" | "wait" | "bad" | "off"
export interface Check { key: "dns" | "reach" | "cert"; label: string; state: CheckState; text: string }

export function checks(h: DomainHost): Check[] {
  return [dns(h), reach(h), cert(h)]
}

function dns(h: DomainHost): Check {
  const here = h.public.join(", ")
  const base = { key: "dns" as const, label: t("DNS") }
  if (!h.checked) return { ...base, state: "wait", text: t("Checking…") }
  switch (h.dns) {
    case "ok": return { ...base, state: "ok", text: t("Points at this server (%{addresses}).", { addresses: h.addresses.join(", ") }) }
    case "missing": return { ...base, state: "bad", text: t("No DNS record yet. Add an A record: %{host} → %{here}.", { host: h.host, here }) }
    case "elsewhere": return { ...base, state: "bad", text: t("Points at %{addresses}, not this server (%{here}). Change the A record.", { addresses: h.addresses.join(", "), here }) }
    default: return { ...base, state: "wait", text: t("Resolves to %{addresses}; this server's address is unknown (set ENVEX_PUBLIC_IPS to compare).", { addresses: h.addresses.join(", ") || t("nothing") }) }
  }
}

function reach(h: DomainHost): Check {
  const base = { key: "reach" as const, label: t("Reach") }
  if (!h.checked) return { ...base, state: "wait", text: t("Checking…") }
  switch (h.reach) {
    case "ok": return { ...base, state: "ok", text: t("Requests to it arrive at this Envoy.") }
    case "failed": return { ...base, state: "bad", text: t("A test request didn't come back here: %{detail}. Check firewalls and anything in front (CDN, another proxy).", { detail: h.reach_detail ?? t("no answer") }) }
    default: return { ...base, state: "off", text: t("Tested once DNS points here.") }
  }
}

function cert(h: DomainHost): Check {
  const base = { key: "cert" as const, label: t("HTTPS") }
  const detail = h.cert_detail ? ` ${h.cert_detail}` : ""
  switch (h.cert) {
    case "off": return { ...base, state: "off", text: t("HTTPS is off for this domain.") }
    case "after_apply": return { ...base, state: "wait", text: t("A certificate is requested after Apply, once DNS points here.") }
    case "queued": return { ...base, state: "wait", text: t("Waiting for its turn at the certificate authority.") }
    case "issuing": case "renewing": return { ...base, state: "wait", text: t("Getting a certificate…") }
    case "valid": case "other_ca": case "unused": return { ...base, state: "ok", text: t("Certificate ready.") + detail }
    case "renew_due": return { ...base, state: "ok", text: t("Certificate valid; renewing soon.") + detail }
    case "failed": return { ...base, state: "bad", text: t("Couldn't get a certificate: %{detail}. envex retries automatically.", { detail: h.cert_detail || t("see Certificates") }) }
    case "acme_disabled": return { ...base, state: "bad", text: t("Automatic certificates are off on this server (ENVEX_ACME_DIRECTORY).") }
    default: return { ...base, state: "wait", text: h.cert }
  }
}

// Full class names, for Tailwind.
export const CHECK_TONE: Record<CheckState, string> = {
  ok: "bg-success/15 text-success",
  wait: "bg-base-content/10 text-base-content/70",
  bad: "bg-error/15 text-error",
  off: "bg-base-content/5 text-base-content/45",
}

export const CHECK_MARK: Record<CheckState, string> = { ok: "✓", wait: "…", bad: "✕", off: "–" }
