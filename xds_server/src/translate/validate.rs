//! Semantic validation of an IR snapshot. Collects every error, so the
//! operator sees all problems at once.

use std::collections::{HashMap, HashSet};
use std::fmt;
use std::net::IpAddr;

use crate::ir::{self, path_match::Kind};

#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ValidationErrors(pub Vec<ir::ValidationError>);

impl fmt::Display for ValidationErrors {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        for (i, e) in self.0.iter().enumerate() {
            if i > 0 {
                f.write_str("; ")?;
            }
            write!(f, "{}: {}", e.path, e.message)?;
        }
        Ok(())
    }
}

impl std::error::Error for ValidationErrors {}

#[derive(Default)]
struct Collector(Vec<ir::ValidationError>);

impl Collector {
    fn err(&mut self, path: impl Into<String>, message: impl Into<String>) {
        self.0.push(ir::ValidationError {
            path: path.into(),
            message: message.into(),
        });
    }

    fn unique<'a>(&mut self, seen: &mut HashSet<&'a str>, path: &str, name: &'a str) {
        if name.is_empty() {
            self.err(path, "name must not be empty");
        } else if !seen.insert(name) {
            self.err(path, format!("duplicate name {name:?}"));
        }
    }

    fn finish(self) -> Result<(), ValidationErrors> {
        if self.0.is_empty() {
            Ok(())
        } else {
            Err(ValidationErrors(self.0))
        }
    }
}

/// Checks a snapshot. Every problem is reported, not just the first.
pub fn validate(s: &ir::Snapshot) -> Result<(), ValidationErrors> {
    let mut c = Collector::default();
    // Sections run in document order, so errors come out in that order too.
    let entrypoints = check_entrypoints(&mut c, &s.entrypoints);
    let certificates = check_certificates(&mut c, &s.certificates);
    check_challenges(&mut c, &s.challenges);
    let services = check_services(&mut c, &s.services);
    check_tcp_routes(&mut c, s, &services);
    check_udp_routes(&mut c, s, &services);
    let known = Known {
        entrypoints,
        certificates,
        services,
    };
    let mut routes = HashSet::new();
    for (i, r) in s.routes.iter().enumerate() {
        check_route(&mut c, &format!("routes[{i}]"), r, &mut routes, &known);
    }
    c.finish()
}

/// The names routes may refer to.
struct Known<'a> {
    entrypoints: HashSet<&'a str>,
    certificates: HashSet<&'a str>,
    services: HashSet<&'a str>,
}

/// Returns the entrypoint names.
fn check_entrypoints<'a>(c: &mut Collector, entrypoints: &'a [ir::Entrypoint]) -> HashSet<&'a str> {
    let mut names = HashSet::new();
    for (i, ep) in entrypoints.iter().enumerate() {
        let p = format!("entrypoints[{i}]");
        c.unique(&mut names, &format!("{p}.name"), &ep.name);
        check_port(c, &format!("{p}.port"), ep.port);
        if !ep.address.is_empty() && ep.address.parse::<IpAddr>().is_err() {
            c.err(
                format!("{p}.address"),
                format!("{:?} is not an IP address", ep.address),
            );
        }
    }
    names
}

/// Returns the certificate names.
fn check_certificates<'a>(
    c: &mut Collector,
    certificates: &'a [ir::Certificate],
) -> HashSet<&'a str> {
    let mut names = HashSet::new();
    let mut sni_owner: HashMap<String, &str> = HashMap::new();
    for (i, cert) in certificates.iter().enumerate() {
        let p = format!("certificates[{i}]");
        c.unique(&mut names, &format!("{p}.name"), &cert.name);
        if cert.sni_hosts.is_empty() {
            c.err(format!("{p}.sni_hosts"), "at least one host is required");
        }
        for (j, h) in cert.sni_hosts.iter().enumerate() {
            let q = format!("{p}.sni_hosts[{j}]");
            if h == "*" || !valid_host(h) {
                c.err(&q, format!("{h:?} is not a valid SNI host"));
            } else if let Some(other) = sni_owner.insert(h.to_ascii_lowercase(), &cert.name) {
                // Envoy rejects two filter chains with the same match.
                c.err(
                    &q,
                    format!("{h:?} is already served by certificate {other:?}"),
                );
            }
        }
        match &cert.source {
            None => c.err(format!("{p}.source"), "a certificate source is required"),
            Some(ir::certificate::Source::Files(f)) => {
                for (field, path) in [
                    ("cert_chain_path", &f.cert_chain_path),
                    ("private_key_path", &f.private_key_path),
                ] {
                    if !path.starts_with('/') {
                        c.err(format!("{p}.files.{field}"), "must be an absolute path");
                    }
                }
            }
        }
    }
    names
}

fn check_challenges(c: &mut Collector, challenges: &[ir::HttpChallenge]) {
    for (i, ch) in challenges.iter().enumerate() {
        let p = format!("challenges[{i}]");
        if ch.host.starts_with('*') || !valid_host(&ch.host) {
            c.err(
                format!("{p}.host"),
                format!("{:?} is not a valid host", ch.host),
            );
        }
        if !base64url(&ch.token) {
            c.err(format!("{p}.token"), "must be non-empty base64url");
        }
        if ch.key_authorization.split('.').count() != 2
            || !ch.key_authorization.split('.').all(base64url)
        {
            c.err(
                format!("{p}.key_authorization"),
                "must be <token>.<thumbprint>",
            );
        }
    }
}

/// Returns the service names.
fn check_services<'a>(c: &mut Collector, services: &'a [ir::Service]) -> HashSet<&'a str> {
    let mut names = HashSet::new();
    for (i, svc) in services.iter().enumerate() {
        let p = format!("services[{i}]");
        c.unique(&mut names, &format!("{p}.name"), &svc.name);
        for (j, ep) in svc.endpoints.iter().enumerate() {
            let q = format!("{p}.endpoints[{j}]");
            if ep.address.parse::<IpAddr>().is_err() {
                c.err(
                    format!("{q}.address"),
                    format!("{:?} is not an IP address", ep.address),
                );
            }
            check_port(c, &format!("{q}.port"), ep.port);
        }
        if let Some(hc) = &svc.health_check
            && !hc.http_path.starts_with('/')
        {
            c.err(format!("{p}.health_check.http_path"), "must start with '/'");
        }
        if let Some(t) = &svc.upstream_tls {
            let sni_is_host = !t.sni.is_empty() && valid_host(&t.sni) && !t.sni.starts_with('*');
            if !t.sni.is_empty() && !sni_is_host {
                c.err(format!("{p}.upstream_tls.sni"), "must be a host name");
            } else if !t.insecure && !sni_is_host {
                c.err(
                    format!("{p}.upstream_tls.sni"),
                    "required unless insecure: it is the name verified in the certificate",
                );
            }
        }
    }
    names
}

fn check_route<'a>(
    c: &mut Collector,
    p: &str,
    r: &'a ir::Route,
    seen: &mut HashSet<&'a str>,
    known: &Known<'_>,
) {
    c.unique(seen, &format!("{p}.name"), &r.name);
    check_servers(c, &format!("{p}.servers"), &r.servers);
    check_wasm(c, p, r);
    check_rewrites(c, p, r);
    if r.hosts.is_empty() {
        c.err(format!("{p}.hosts"), "at least one host is required");
    }
    for (j, h) in r.hosts.iter().enumerate() {
        if !valid_host(h) {
            c.err(
                format!("{p}.hosts[{j}]"),
                format!("{h:?} is not a valid host"),
            );
        }
    }
    check_target(c, p, r, &known.services);
    for (j, ep) in r.entrypoints.iter().enumerate() {
        if !known.entrypoints.contains(ep.as_str()) {
            c.err(
                format!("{p}.entrypoints[{j}]"),
                format!("unknown entrypoint {ep:?}"),
            );
        }
    }
    check_path(c, p, r);
    check_matches(c, p, r);
    if !r.certificate.is_empty() && !known.certificates.contains(r.certificate.as_str()) {
        c.err(
            format!("{p}.certificate"),
            format!("unknown certificate {:?}", r.certificate),
        );
    }
    if let Some(pol) = &r.policy {
        check_policy(c, &format!("{p}.policy"), pol, &known.services);
    }
}

/// Wasm middlewares: how many, and module names that are plain file names.
#[expect(
    clippy::case_sensitive_file_extension_comparisons,
    reason = "`.wasm` exactly: Envoy loads deploy/wasm/<module> by this name"
)]
fn check_wasm(c: &mut Collector, p: &str, r: &ir::Route) {
    if r.wasm.len() > super::wasm::SLOTS {
        c.err(
            format!("{p}.wasm"),
            format!("at most {} Wasm middlewares", super::wasm::SLOTS),
        );
    }
    for (j, w) in r.wasm.iter().enumerate() {
        let ok = w.module.ends_with(".wasm")
            && w.module.len() <= 125
            && w.module
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b));
        if !ok {
            c.err(
                format!("{p}.wasm[{j}].module"),
                "must be a file name like add_header.wasm",
            );
        }
    }
}

/// The path and host the app receives instead of the visitor's.
fn check_rewrites(c: &mut Collector, p: &str, r: &ir::Route) {
    if !r.path_rewrite.is_empty() {
        let ok_chars = r
            .path_rewrite
            .bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"/._~!$&'()*+,;=:@%-".contains(&b));
        if !r.path_rewrite.starts_with('/') || r.path_rewrite.contains("//") || !ok_chars {
            c.err(
                format!("{p}.path_rewrite"),
                "must be an absolute path (no query, no //)",
            );
        } else if r.strip_prefix {
            c.err(
                format!("{p}.path_rewrite"),
                "not together with strip_prefix",
            );
        } else if matches!(
            r.path.as_ref().and_then(|m| m.kind.as_ref()),
            Some(ir::path_match::Kind::Regex(_))
        ) {
            c.err(format!("{p}.path_rewrite"), "needs a prefix or exact path");
        }
    }
    if !r.host_rewrite.is_empty() && (!valid_host(&r.host_rewrite) || r.host_rewrite.contains('*'))
    {
        c.err(format!("{p}.host_rewrite"), "must be a host name");
    }
}

/// Where requests go: a redirect, or a known service.
fn check_target(c: &mut Collector, p: &str, r: &ir::Route, services: &HashSet<&str>) {
    if let Some(to) = &r.redirect {
        if !r.service.is_empty() {
            c.err(format!("{p}.service"), "a redirect route has no service");
        }
        // Empty scheme and host keep the request's.
        if !matches!(to.scheme.as_str(), "" | "http" | "https") {
            c.err(format!("{p}.redirect.scheme"), "must be http or https");
        }
        if !to.host.is_empty() && (to.host.contains('*') || !valid_host(&to.host)) {
            c.err(format!("{p}.redirect.host"), "must be a host name");
        }
        if !to.prefix.is_empty() {
            if !to.prefix.starts_with('/') {
                c.err(format!("{p}.redirect.prefix"), "must start with '/'");
            }
            if !to.path.is_empty() {
                c.err(
                    format!("{p}.redirect.prefix"),
                    "path and prefix exclude each other",
                );
            }
            if !matches!(
                r.path.as_ref().and_then(|m| m.kind.as_ref()),
                None | Some(ir::path_match::Kind::Prefix(_))
            ) {
                c.err(format!("{p}.redirect.prefix"), "needs a prefix path");
            }
        }
        if to.port > 65_535 {
            c.err(format!("{p}.redirect.port"), "must be a port number");
        }
        if !to.path.is_empty() && !to.path.starts_with('/') {
            c.err(format!("{p}.redirect.path"), "must start with '/'");
        }
        if ![301, 302, 303, 307, 308].contains(&to.code) {
            c.err(
                format!("{p}.redirect.code"),
                "must be 301, 302, 303, 307 or 308",
            );
        }
    } else if !r.https_redirect && !services.contains(r.service.as_str()) {
        c.err(
            format!("{p}.service"),
            format!("unknown service {:?}", r.service),
        );
    }
    check_mirrors(c, p, r, services);
}

/// Copies go to other known services, each at most once, 1-100 % of requests.
fn check_mirrors(c: &mut Collector, p: &str, r: &ir::Route, services: &HashSet<&str>) {
    if !r.mirrors.is_empty() && r.redirect.is_some() {
        c.err(
            format!("{p}.mirrors"),
            "a redirect route has nothing to copy",
        );
    }
    let mut seen = HashSet::new();
    for (i, m) in r.mirrors.iter().enumerate() {
        let mp = format!("{p}.mirrors[{i}]");
        if !services.contains(m.service.as_str()) {
            c.err(
                format!("{mp}.service"),
                format!("unknown service {:?}", m.service),
            );
        } else if m.service == r.service {
            c.err(format!("{mp}.service"), "is the route's own service");
        } else if !seen.insert(m.service.as_str()) {
            c.err(format!("{mp}.service"), "mirrored twice");
        }
        if !(1..=100).contains(&m.percent) {
            c.err(format!("{mp}.percent"), "must be 1-100");
        }
    }
}

fn check_path(c: &mut Collector, p: &str, r: &ir::Route) {
    match r.path.as_ref().and_then(|m| m.kind.as_ref()) {
        Some(Kind::Prefix(v) | Kind::Exact(v)) if !v.starts_with('/') => {
            c.err(format!("{p}.path"), format!("{v:?} must start with '/'"));
        }
        Some(Kind::Regex(v)) if v.is_empty() => {
            c.err(format!("{p}.path.regex"), "must not be empty");
        }
        Some(Kind::Exact(_) | Kind::Regex(_)) if r.strip_prefix => {
            c.err(format!("{p}.strip_prefix"), "only valid with a prefix path");
        }
        _ => {}
    }
}

/// Methods a route may match (RFC 9110 plus PATCH), as Gateway API allows.
const METHODS: [&str; 9] = [
    "GET", "HEAD", "POST", "PUT", "DELETE", "CONNECT", "OPTIONS", "TRACE", "PATCH",
];

/// Header, query and method matches.
fn check_matches(c: &mut Collector, p: &str, r: &ir::Route) {
    for (j, h) in r.headers.iter().enumerate() {
        let token = !h.name.is_empty()
            && h.name.len() <= 100
            && h.name.bytes().all(|b| {
                b.is_ascii_lowercase() || b.is_ascii_digit() || b"!#$%&'*+.^_`|~-".contains(&b)
            });
        if !token {
            c.err(
                format!("{p}.headers[{j}].name"),
                format!("{:?} is not a lower-case header name", h.name),
            );
        }
        if h.regex && h.value.is_empty() {
            c.err(format!("{p}.headers[{j}].value"), "regex must not be empty");
        }
    }
    for (j, q) in r.query.iter().enumerate() {
        if q.name.is_empty() || q.name.len() > 128 || q.name.bytes().any(|b| b"&=#? ".contains(&b))
        {
            c.err(
                format!("{p}.query[{j}].name"),
                format!("{:?} is not a query parameter name", q.name),
            );
        }
        if q.regex && q.value.is_empty() {
            c.err(format!("{p}.query[{j}].value"), "regex must not be empty");
        }
    }
    if !r.method.is_empty() && !METHODS.contains(&r.method.as_str()) {
        c.err(
            format!("{p}.method"),
            format!("{:?} is not an HTTP method", r.method),
        );
    }
}

/// Header names Envoy owns or that would break framing.
const RESERVED_HEADERS: [&str; 8] = [
    "host",
    "content-length",
    "transfer-encoding",
    "connection",
    "upgrade",
    "te",
    "trailer",
    "keep-alive",
];

fn check_policy(c: &mut Collector, p: &str, pol: &ir::RoutePolicy, services: &HashSet<&str>) {
    check_query(c, p, pol);
    check_headers(c, p, pol);
    if let Some(allow) = &pol.ip_allow {
        if allow.cidrs.is_empty() {
            c.err(format!("{p}.ip_allow"), "at least one network is required");
        }
        for (j, cidr) in allow.cidrs.iter().enumerate() {
            if !valid_cidr(cidr) {
                c.err(
                    format!("{p}.ip_allow.cidrs[{j}]"),
                    format!("{cidr:?} is not address/prefix"),
                );
            }
        }
    }
    if let Some(cors) = &pol.cors {
        if cors.origins.is_empty() {
            c.err(
                format!("{p}.cors.origins"),
                "at least one origin is required",
            );
        }
        if cors.credentials && cors.origins.iter().any(|o| o == "*") {
            c.err(
                format!("{p}.cors"),
                "credentials can't be combined with origin *",
            );
        }
    }
    if let Some(rl) = &pol.rate_limit {
        if rl.requests == 0 || rl.per_seconds == 0 {
            c.err(
                format!("{p}.rate_limit"),
                "requests and per_seconds must be positive",
            );
        }
        if rl.burst < rl.requests {
            c.err(format!("{p}.rate_limit.burst"), "must be at least requests");
        }
    }
    if let Some(auth) = &pol.basic_auth {
        check_basic_auth(c, &format!("{p}.basic_auth"), auth);
    }
    if let Some(fa) = &pol.forward_auth {
        check_forward_auth(c, &format!("{p}.forward_auth"), fa, services);
    }
    if pol.retries > 10 {
        c.err(format!("{p}.retries"), "at most 10");
    }
}

/// Query parameter names: plain, so Envoy and the app agree on them.
fn valid_query_name(n: &str) -> bool {
    !n.is_empty()
        && n.len() <= 128
        && n.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b"._~-".contains(&b))
}

/// Lower-case header tokens that Envoy lets a route set or remove.
fn valid_header_name(n: &str) -> bool {
    !n.is_empty()
        && n.len() <= 100
        && n.bytes().all(|b| {
            b.is_ascii_lowercase() || b.is_ascii_digit() || b"!#$%&'*+.^_`|~-".contains(&b)
        })
        && !RESERVED_HEADERS.contains(&n)
}

fn check_query(c: &mut Collector, p: &str, pol: &ir::RoutePolicy) {
    for (i, q) in pol.query_set.iter().enumerate() {
        if !valid_query_name(&q.name) {
            c.err(
                format!("{p}.query_set[{i}].name"),
                "not a query parameter name",
            );
        }
    }
    for (i, n) in pol.query_remove.iter().enumerate() {
        if !valid_query_name(n) {
            c.err(
                format!("{p}.query_remove[{i}]"),
                "not a query parameter name",
            );
        }
    }
}

fn check_headers(c: &mut Collector, p: &str, pol: &ir::RoutePolicy) {
    let sets = [
        ("request_headers_set", &pol.request_headers_set),
        ("response_headers_set", &pol.response_headers_set),
    ];
    for (field, headers) in sets {
        for (j, h) in headers.iter().enumerate() {
            if !valid_header_name(&h.name) {
                c.err(
                    format!("{p}.{field}[{j}]"),
                    format!("{:?} is not an allowed header name", h.name),
                );
            }
            if h.value.contains(['\r', '\n', '\0']) {
                c.err(
                    format!("{p}.{field}[{j}]"),
                    "header values must be one line",
                );
            }
        }
    }
    let removes = [
        ("request_headers_remove", &pol.request_headers_remove),
        ("response_headers_remove", &pol.response_headers_remove),
    ];
    for (field, names) in removes {
        for (j, n) in names.iter().enumerate() {
            if !valid_header_name(n) {
                c.err(
                    format!("{p}.{field}[{j}]"),
                    format!("{n:?} is not an allowed header name"),
                );
            }
        }
    }
}

fn check_basic_auth(c: &mut Collector, p: &str, auth: &ir::BasicAuth) {
    if auth.users.is_empty() {
        c.err(format!("{p}.users"), "at least one user is required");
    }
    if auth.realm.len() > 100
        || !auth
            .realm
            .bytes()
            .all(|b| (0x20..0x7f).contains(&b) && b != b'"' && b != b'\\')
    {
        c.err(
            format!("{p}.realm"),
            "printable ASCII without quotes or backslashes, at most 100",
        );
    }
    let mut seen = HashSet::new();
    for (j, u) in auth.users.iter().enumerate() {
        let q = format!("{p}.users[{j}]");
        let name_ok = (1..=64).contains(&u.name.len())
            && u.name
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._@-".contains(&b));
        if !name_ok {
            c.err(&q, format!("{:?} is not a valid user name", u.name));
        }
        if !seen.insert(u.name.as_str()) {
            c.err(&q, format!("duplicate user {:?}", u.name));
        }
        let hash_ok = if u.hash.starts_with("$argon2id$") {
            argon2::password_hash::phc::PasswordHash::new(&u.hash).is_ok()
        } else {
            u.hash.parse::<bcrypt::HashParts>().is_ok()
        };
        if !hash_ok {
            // Never echo the value: it may be a password typed by mistake.
            c.err(&q, "hash must be bcrypt or argon2id");
        }
    }
}

fn check_forward_auth(c: &mut Collector, p: &str, fa: &ir::ForwardAuth, services: &HashSet<&str>) {
    match super::forward_auth::AuthUrl::parse(&fa.url) {
        None => c.err(
            format!("{p}.url"),
            format!("{:?} is not an http(s)://host[:port]/path URL", fa.url),
        ),
        Some(u) if services.contains(u.cluster_name().as_str()) => c.err(
            format!("{p}.url"),
            format!("cluster name {:?} is taken by a service", u.cluster_name()),
        ),
        Some(_) => {}
    }
    for (j, n) in fa.response_headers.iter().enumerate() {
        if !valid_header_name(n) {
            c.err(
                format!("{p}.response_headers[{j}]"),
                format!("{n:?} is not an allowed header name"),
            );
        }
    }
    if fa.timeout_ms > 60_000 {
        c.err(format!("{p}.timeout_ms"), "at most 60s");
    }
}

fn base64url(s: &str) -> bool {
    !s.is_empty()
        && s.bytes()
            .all(|b| b.is_ascii_alphanumeric() || b == b'-' || b == b'_')
}

fn check_port(c: &mut Collector, path: &str, port: u32) {
    if port == 0 || port > 65_535 {
        c.err(path, format!("{port} is not a valid port"));
    }
}

/// DNS name, optional leading `*.` wildcard, or `*` alone.
/// "10.0.0.0/8", "2001:db8::/32".
fn valid_cidr(cidr: &str) -> bool {
    cidr.split_once('/')
        .is_some_and(|(a, l)| match (a.parse::<IpAddr>(), l.parse::<u32>()) {
            (Ok(IpAddr::V4(_)), Ok(l)) => l <= 32,
            (Ok(IpAddr::V6(_)), Ok(l)) => l <= 128,
            _ => false,
        })
}

/// Envoy's admin port, inside its container.
const ADMIN_PORT: u32 = 9901;

/// Server names are Envoy node clusters: lowercase letters, digits and -.
fn check_servers(c: &mut Collector, path: &str, servers: &[String]) {
    for (i, s) in servers.iter().enumerate() {
        let ok = !s.is_empty()
            && s.len() <= 40
            && s.bytes()
                .all(|b| b.is_ascii_lowercase() || b.is_ascii_digit() || b == b'-')
            && !s.starts_with('-');
        if !ok {
            c.err(
                format!("{path}[{i}]"),
                "server names are lowercase letters, digits and -",
            );
        }
    }
}

fn check_tcp_routes(c: &mut Collector, s: &ir::Snapshot, services: &HashSet<&str>) {
    let mut names = HashSet::new();
    // HTTP entrypoints and Envoy's admin port are never shared; an HTTPS
    // entrypoint's port takes passthrough routes next to its certificates.
    let mut reserved: HashSet<u32> = s
        .entrypoints
        .iter()
        .filter(|e| e.protocol() != ir::EntrypointProtocol::Https)
        .map(|e| e.port)
        .collect();
    reserved.insert(ADMIN_PORT);
    let https: HashSet<u32> = s
        .entrypoints
        .iter()
        .filter(|e| e.protocol() == ir::EntrypointProtocol::Https)
        .map(|e| e.port)
        .collect();
    let cert_names: HashSet<&str> = s
        .certificates
        .iter()
        .flat_map(|cert| cert.sni_hosts.iter().map(String::as_str))
        .collect();
    // Per port: is the SNI-less route taken, and the names routed so far.
    let mut catch_all: HashSet<u32> = HashSet::new();
    let mut sni_seen: HashSet<(u32, &str)> = HashSet::new();
    for (i, t) in s.tcp_routes.iter().enumerate() {
        let p = format!("tcp_routes[{i}]");
        c.unique(&mut names, &format!("{p}.name"), &t.name);
        check_port(c, &format!("{p}.port"), t.port);
        check_servers(c, &format!("{p}.servers"), &t.servers);
        if reserved.contains(&t.port) {
            c.err(
                format!("{p}.port"),
                format!("port {} is already in use", t.port),
            );
        } else if t.sni_hosts.is_empty() {
            if https.contains(&t.port) {
                c.err(
                    format!("{p}.sni_hosts"),
                    format!(
                        "port {} is an HTTPS entrypoint: a route there needs sni_hosts",
                        t.port
                    ),
                );
            } else if !catch_all.insert(t.port) {
                c.err(
                    format!("{p}.port"),
                    format!("port {} is already in use", t.port),
                );
            }
        }
        for (j, h) in t.sni_hosts.iter().enumerate() {
            let hp = format!("{p}.sni_hosts[{j}]");
            if h == "*" || !valid_host(h) || h.bytes().any(|b| b.is_ascii_uppercase()) {
                c.err(&hp, format!("{h:?} is not a lower-case host name"));
            } else if !sni_seen.insert((t.port, h.as_str())) {
                c.err(
                    &hp,
                    format!("{h:?} is passed through twice on port {}", t.port),
                );
            } else if https.contains(&t.port) && cert_names.contains(h.as_str()) {
                c.err(
                    &hp,
                    format!("{h:?} has a certificate here: it can't also be passed through"),
                );
            }
        }
        if !services.contains(t.service.as_str()) {
            c.err(
                format!("{p}.service"),
                format!("unknown service {:?}", t.service),
            );
        }
        for (j, cidr) in t.ip_allow.iter().enumerate() {
            if !valid_cidr(cidr) {
                c.err(
                    format!("{p}.ip_allow[{j}]"),
                    format!("{cidr:?} is not address/prefix"),
                );
            }
        }
        if t.public && t.ip_allow.is_empty() {
            c.err(
                format!("{p}.ip_allow"),
                "a published port needs an allow-list",
            );
        }
    }
}

/// The WireGuard tunnel's UDP port, in Envoy's network namespace.
const TUNNEL_UDP_PORT: u32 = 51820;

fn check_udp_routes(c: &mut Collector, s: &ir::Snapshot, services: &HashSet<&str>) {
    let mut names = HashSet::new();
    let mut ports: HashSet<u32> = HashSet::from([TUNNEL_UDP_PORT]);
    for (i, u) in s.udp_routes.iter().enumerate() {
        let p = format!("udp_routes[{i}]");
        c.unique(&mut names, &format!("{p}.name"), &u.name);
        check_port(c, &format!("{p}.port"), u.port);
        check_servers(c, &format!("{p}.servers"), &u.servers);
        if !ports.insert(u.port) {
            c.err(
                format!("{p}.port"),
                format!("UDP port {} is already in use", u.port),
            );
        }
        if !services.contains(u.service.as_str()) {
            c.err(
                format!("{p}.service"),
                format!("unknown service {:?}", u.service),
            );
        }
        for (j, cidr) in u.ip_allow.iter().enumerate() {
            if !valid_cidr(cidr) {
                c.err(
                    format!("{p}.ip_allow[{j}]"),
                    format!("{cidr:?} is not address/prefix"),
                );
            }
        }
        if u.public && u.ip_allow.is_empty() {
            c.err(
                format!("{p}.ip_allow"),
                "a published port needs an allow-list",
            );
        }
    }
}

fn valid_host(h: &str) -> bool {
    if h == "*" {
        return true;
    }
    let name = h.strip_prefix("*.").unwrap_or(h);
    !name.is_empty()
        && name.len() <= 253
        && name.split('.').all(|label| {
            !label.is_empty()
                && label.len() <= 63
                && !label.starts_with('-')
                && !label.ends_with('-')
                && label
                    .bytes()
                    .all(|b| b.is_ascii_alphanumeric() || b == b'-')
        })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn hosts() {
        for ok in ["a.localhost", "*", "*.example.com", "localhost", "x-1.io"] {
            assert!(valid_host(ok), "{ok}");
        }
        for bad in ["", "*.", "a..b", "-a.com", "a_b.com", "a.com:80", "*.*.com"] {
            assert!(!valid_host(bad), "{bad}");
        }
    }

    #[test]
    fn upstream_tls_needs_a_name_unless_insecure() {
        let snapshot = |sni: &str, insecure: bool| ir::Snapshot {
            services: vec![ir::Service {
                name: "s".into(),
                upstream_tls: Some(ir::UpstreamTls {
                    sni: sni.into(),
                    insecure,
                }),
                ..Default::default()
            }],
            ..Default::default()
        };
        assert!(validate(&snapshot("nas.lan", false)).is_ok());
        assert!(validate(&snapshot("", true)).is_ok());
        assert!(validate(&snapshot("nas.lan", true)).is_ok());
        assert!(validate(&snapshot("", false)).is_err());
        assert!(validate(&snapshot("*.lan", false)).is_err());
        assert!(validate(&snapshot("not a host", true)).is_err());
    }

    #[test]
    fn path_rewrite_rules() {
        use ir::path_match::Kind::{Prefix, Regex};

        let snap = |rw: &str, kind: ir::path_match::Kind, strip: bool| ir::Snapshot {
            services: vec![ir::Service {
                name: "s".into(),
                ..Default::default()
            }],
            routes: vec![ir::Route {
                name: "r".into(),
                hosts: vec!["a.test".into()],
                service: "s".into(),
                path: Some(ir::PathMatch { kind: Some(kind) }),
                path_rewrite: rw.into(),
                strip_prefix: strip,
                ..Default::default()
            }],
            ..Default::default()
        };
        assert!(validate(&snap("/route123", Prefix("/anower".into()), false)).is_ok());
        assert!(validate(&snap("route123", Prefix("/a".into()), false)).is_err());
        assert!(validate(&snap("/a//b", Prefix("/a".into()), false)).is_err());
        assert!(validate(&snap("/a?b=1", Prefix("/a".into()), false)).is_err());
        assert!(validate(&snap("/x", Prefix("/a".into()), true)).is_err());
        assert!(validate(&snap("/x", Regex("^/a.*".into()), false)).is_err());
    }

    #[test]
    fn match_rules() {
        let snap =
            |headers: Vec<ir::ValueMatch>, query: Vec<ir::ValueMatch>, method: &str| ir::Snapshot {
                services: vec![ir::Service {
                    name: "s".into(),
                    ..Default::default()
                }],
                routes: vec![ir::Route {
                    name: "r".into(),
                    hosts: vec!["a.test".into()],
                    service: "s".into(),
                    headers,
                    query,
                    method: method.into(),
                    ..Default::default()
                }],
                ..Default::default()
            };
        let m = |name: &str, value: &str, regex: bool| ir::ValueMatch {
            name: name.into(),
            value: value.into(),
            regex,
        };
        assert!(
            validate(&snap(
                vec![m("x-env", "canary", false)],
                vec![m("v", "2", false)],
                "GET"
            ))
            .is_ok()
        );
        assert!(validate(&snap(vec![m("X-Env", "a", false)], vec![], "")).is_err());
        assert!(validate(&snap(vec![m("x-env", "", true)], vec![], "")).is_err());
        assert!(validate(&snap(vec![], vec![m("a=b", "1", false)], "")).is_err());
        assert!(validate(&snap(vec![], vec![], "get")).is_err());
        assert!(validate(&snap(vec![], vec![], "PATCH")).is_ok());
    }

    #[test]
    fn redirect_rules() {
        let snap = |service: &str, to: ir::Redirect| ir::Snapshot {
            routes: vec![ir::Route {
                name: "www".into(),
                hosts: vec!["www.a.test".into()],
                service: service.into(),
                redirect: Some(to),
                ..Default::default()
            }],
            ..Default::default()
        };
        let good = ir::Redirect {
            scheme: "https".into(),
            host: "a.test".into(),
            code: 308,
            ..Default::default()
        };
        assert!(
            validate(&snap("", good.clone())).is_ok(),
            "no service needed"
        );
        assert!(validate(&snap("s", good.clone())).is_err());
        // Only the parts to change: the rest stay the request's.
        let partial = ir::Redirect {
            prefix: "/new".into(),
            code: 302,
            ..Default::default()
        };
        assert!(validate(&snap("", partial.clone())).is_ok());
        assert!(
            validate(&snap(
                "",
                ir::Redirect {
                    path: "/x".into(),
                    ..partial.clone()
                }
            ))
            .is_err(),
            "path and prefix exclude each other"
        );
        assert!(
            validate(&snap(
                "",
                ir::Redirect {
                    scheme: "ftp".into(),
                    ..good.clone()
                }
            ))
            .is_err()
        );
        assert!(
            validate(&snap(
                "",
                ir::Redirect {
                    host: "*.a.test".into(),
                    ..good.clone()
                }
            ))
            .is_err()
        );
        assert!(
            validate(&snap(
                "",
                ir::Redirect {
                    path: "x".into(),
                    ..good.clone()
                }
            ))
            .is_err()
        );
        assert!(validate(&snap("", ir::Redirect { code: 200, ..good })).is_err());
    }

    #[test]
    fn tcp_route_rules() {
        let snap = |port: u32, allow: &[&str], public: bool| ir::Snapshot {
            entrypoints: vec![ir::Entrypoint {
                name: "web".into(),
                port: 8080,
                ..Default::default()
            }],
            services: vec![ir::Service {
                name: "db".into(),
                ..Default::default()
            }],
            tcp_routes: vec![ir::TcpRoute {
                name: "db".into(),
                port,
                service: "db".into(),
                ip_allow: allow.iter().map(|s| (*s).into()).collect(),
                public,
                ..Default::default()
            }],
            ..Default::default()
        };
        assert!(validate(&snap(3307, &[], false)).is_ok(), "internal, open");
        assert!(validate(&snap(3307, &["203.0.113.0/24"], true)).is_ok());
        assert!(
            validate(&snap(3307, &[], true)).is_err(),
            "published without allow-list"
        );
        assert!(
            validate(&snap(8080, &[], false)).is_err(),
            "an entrypoint's port"
        );
        assert!(
            validate(&snap(9901, &[], false)).is_err(),
            "Envoy's admin port"
        );
        assert!(validate(&snap(3307, &["nope"], false)).is_err());
    }

    #[test]
    fn tls_passthrough_rules() {
        let route = |name: &str, port: u32, sni: &[&str]| ir::TcpRoute {
            name: name.into(),
            port,
            service: "db".into(),
            sni_hosts: sni.iter().map(|s| (*s).into()).collect(),
            ..Default::default()
        };
        let snap = |routes: Vec<ir::TcpRoute>| ir::Snapshot {
            entrypoints: vec![
                ir::Entrypoint {
                    name: "web".into(),
                    port: 8080,
                    ..Default::default()
                },
                ir::Entrypoint {
                    name: "websecure".into(),
                    port: 8443,
                    protocol: ir::EntrypointProtocol::Https as i32,
                    ..Default::default()
                },
            ],
            services: vec![ir::Service {
                name: "db".into(),
                ..Default::default()
            }],
            certificates: vec![ir::Certificate {
                name: "shop.test".into(),
                sni_hosts: vec!["shop.test".into()],
                source: Some(ir::certificate::Source::Files(ir::FileCertificate {
                    cert_chain_path: "/c".into(),
                    private_key_path: "/k".into(),
                })),
                ..Default::default()
            }],
            tcp_routes: routes,
            ..Default::default()
        };
        let errors = |routes| match validate(&snap(routes)) {
            Ok(()) => vec![],
            Err(e) => e.0.into_iter().map(|e| e.message).collect::<Vec<_>>(),
        };
        assert_eq!(
            errors(vec![
                route("a", 8443, &["db.test", "*.db.test"]),
                route("b", 8443, &["mail.test"]),
                route("c", 9443, &["x.test"]),
                route("d", 9443, &[]),
            ]),
            Vec::<String>::new(),
            "next to certificates; SNI routes plus one catch-all on another port"
        );
        assert_eq!(
            errors(vec![route("a", 8443, &[])]),
            ["port 8443 is an HTTPS entrypoint: a route there needs sni_hosts"]
        );
        assert_eq!(
            errors(vec![route("a", 8443, &["shop.test"])]),
            ["\"shop.test\" has a certificate here: it can't also be passed through"]
        );
        assert_eq!(
            errors(vec![
                route("a", 9443, &["x.test"]),
                route("b", 9443, &["x.test"])
            ]),
            ["\"x.test\" is passed through twice on port 9443"]
        );
        assert_eq!(
            errors(vec![route("a", 9443, &[]), route("b", 9443, &[])]),
            ["port 9443 is already in use"]
        );
        assert_eq!(
            errors(vec![route("a", 8080, &["x.test"])]),
            ["port 8080 is already in use"],
            "never on an HTTP entrypoint"
        );
        assert_eq!(
            errors(vec![
                route("a", 9443, &["*"]),
                route("b", 9444, &["X.test"])
            ]),
            [
                "\"*\" is not a lower-case host name",
                "\"X.test\" is not a lower-case host name"
            ]
        );
    }

    #[test]
    fn udp_route_rules() {
        let route = |name: &str, port: u32, allow: &[&str], public: bool| ir::UdpRoute {
            name: name.into(),
            port,
            service: "dns".into(),
            ip_allow: allow.iter().map(|s| (*s).into()).collect(),
            public,
            ..Default::default()
        };
        let errors = |routes: Vec<ir::UdpRoute>| {
            let snap = ir::Snapshot {
                entrypoints: vec![ir::Entrypoint {
                    name: "web".into(),
                    port: 8080,
                    ..Default::default()
                }],
                services: vec![ir::Service {
                    name: "dns".into(),
                    ..Default::default()
                }],
                // TCP 5353 doesn't take UDP 5353.
                tcp_routes: vec![ir::TcpRoute {
                    name: "t".into(),
                    port: 5353,
                    service: "dns".into(),
                    ..Default::default()
                }],
                udp_routes: routes,
                ..Default::default()
            };
            match validate(&snap) {
                Ok(()) => vec![],
                Err(e) => e.0.into_iter().map(|e| e.message).collect::<Vec<_>>(),
            }
        };
        assert_eq!(
            errors(vec![
                route("a", 5353, &[], false),
                route("b", 8080, &["10.0.0.0/8"], true)
            ]),
            Vec::<String>::new(),
            "UDP ports are separate from TCP ones and entrypoints"
        );
        assert_eq!(
            errors(vec![
                route("a", 5353, &[], false),
                route("b", 5353, &[], false)
            ]),
            ["UDP port 5353 is already in use"]
        );
        assert_eq!(
            errors(vec![route("a", 51820, &[], false)]),
            ["UDP port 51820 is already in use"],
            "the tunnel's"
        );
        assert_eq!(
            errors(vec![route("a", 5353, &[], true)]),
            ["a published port needs an allow-list"]
        );
    }

    #[test]
    fn basic_auth_hashes() {
        let policy = |hash: &str| ir::RoutePolicy {
            basic_auth: Some(ir::BasicAuth {
                realm: String::new(),
                users: vec![ir::BasicAuthUser {
                    name: "alice".into(),
                    hash: hash.into(),
                }],
            }),
            ..Default::default()
        };
        let errors = |pol: &ir::RoutePolicy| {
            let mut c = Collector::default();
            check_policy(&mut c, "p", pol, &HashSet::new());
            c.0.iter().map(|e| format!("{e:?}")).collect::<Vec<_>>()
        };
        assert!(errors(&policy(&bcrypt::hash("pw", 4).unwrap())).is_empty());
        let bad = errors(&policy("hunter2"));
        assert_eq!(bad.len(), 1);
        assert!(
            !bad[0].contains("hunter2"),
            "a mistyped password is never echoed"
        );
    }
}
