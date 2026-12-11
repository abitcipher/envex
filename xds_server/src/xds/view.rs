//! One server's view of the IR: the routes it serves, and the backends it
//! can reach.
//!
//! - Routes: those for every server, and those naming it. A route naming
//!   the server wins there over one for every server with the same host and
//!   path (one site, served on each server by its own copy).
//! - Backends: a remote server's Envoy can reach only the containers on its
//!   own host (the agent's report) and the local server's Envoy only those
//!   on the local host. Other hosts' backends are reached through the
//!   WireGuard tunnel (one endpoint per server: its tunnel listener, at
//!   lower priority, so a server's own backends always come first), or not
//!   at all. A route for every server and one naming servers with the same
//!   host and path are the same site: their services share backends, so
//!   each copy is the other's fallback.

use std::collections::{BTreeMap, BTreeSet, HashSet};

use crate::ir;
use crate::translate::tunnel::SERVICE_HEADER;

/// The cluster with only a service's backends on this server (the tunnel
/// listener's target, so a request never travels on).
pub const LOCAL_SUFFIX: &str = "@local";

/// The local server's name (endpoints without a server run there).
pub fn local_server(ir: &ir::Snapshot) -> &str {
    if ir.local_server.is_empty() {
        "main"
    } else {
        &ir.local_server
    }
}

fn remote_names(ir: &ir::Snapshot) -> BTreeSet<&str> {
    ir.remote
        .iter()
        .flat_map(|r| r.servers.iter().map(|s| s.name.as_str()))
        .collect()
}

/// The servers a host's Envoy reaches through the tunnel, with addresses.
/// The local server links to every remote one; a remote one only to it.
fn links(ir: &ir::Snapshot, host: &str) -> BTreeMap<String, String> {
    let Some(t) = &ir.tunnel else {
        return BTreeMap::new();
    };
    let local = local_server(ir);
    let addr: BTreeMap<&str, &str> = t
        .servers
        .iter()
        .map(|p| (p.server.as_str(), p.address.as_str()))
        .collect();
    if !addr.contains_key(host) {
        return BTreeMap::new();
    }
    addr.iter()
        .filter(|(s, _)| **s != host && (host == local || **s == local))
        .map(|(s, a)| ((*s).to_owned(), (*a).to_owned()))
        .collect()
}

/// Routes `server`'s Envoy serves (None: Envoys of unnamed servers, i.e.
/// the local server's).
fn kept_routes(ir: &ir::Snapshot, server: Option<&str>) -> Vec<ir::Route> {
    let named = |servers: &[String]| server.is_some_and(|s| servers.iter().any(|x| x == s));
    let keep = |servers: &[String]| servers.is_empty() || named(servers);
    let path_key = |r: &ir::Route| format!("{:?}", r.path);
    let taken: HashSet<(String, String)> = ir
        .routes
        .iter()
        .filter(|r| named(&r.servers))
        .flat_map(|r| {
            r.hosts
                .iter()
                .map(move |h| (h.to_ascii_lowercase(), path_key(r)))
        })
        .collect();
    let mut out: Vec<ir::Route> = ir
        .routes
        .iter()
        .filter(|r| keep(&r.servers))
        .cloned()
        .collect();
    for r in out.iter_mut().filter(|r| r.servers.is_empty()) {
        let key = path_key(r);
        r.hosts
            .retain(|h| !taken.contains(&(h.to_ascii_lowercase(), key.clone())));
    }
    out.retain(|r| !r.hosts.is_empty());
    out
}

/// Services that are one site (a route for every server and one naming
/// servers, same host and path): each maps to its group's members.
fn site_groups(ir: &ir::Snapshot) -> BTreeMap<String, BTreeSet<String>> {
    let mut groups: BTreeMap<String, BTreeSet<String>> = BTreeMap::new();
    let key = |r: &ir::Route, h: &str| (h.to_ascii_lowercase(), format!("{:?}", r.path));
    let unscoped: BTreeMap<(String, String), &str> = ir
        .routes
        .iter()
        .filter(|r| r.servers.is_empty() && !r.service.is_empty())
        .flat_map(|r| r.hosts.iter().map(move |h| (key(r, h), r.service.as_str())))
        .collect();
    for r in ir
        .routes
        .iter()
        .filter(|r| !r.servers.is_empty() && !r.service.is_empty())
    {
        for h in &r.hosts {
            if let Some(u) = unscoped.get(&key(r, h))
                && *u != r.service
            {
                // Merge the two services' groups.
                let mut all: BTreeSet<String> = [u.to_string(), r.service.clone()].into();
                for n in [*u, r.service.as_str()] {
                    if let Some(g) = groups.get(n) {
                        all.extend(g.iter().cloned());
                    }
                }
                for n in &all {
                    groups.insert(n.clone(), all.clone());
                }
            }
        }
    }
    groups
}

/// The IR `server`'s Envoy receives (None: Envoys of servers no route or
/// certificate names, which run on the local host).
pub fn for_server(ir: &ir::Snapshot, server: Option<&str>) -> ir::Snapshot {
    let local = local_server(ir);
    let remote = remote_names(ir);
    // The host this Envoy runs on, and the servers it reaches by tunnel (only
    // the local server's own Envoy and remote servers' have the tunnel).
    let host = server.filter(|s| remote.contains(s)).unwrap_or(local);
    let on_tunnel = server.is_none_or(|s| s == local || remote.contains(s));
    let peers = if on_tunnel {
        links(ir, host)
    } else {
        BTreeMap::new()
    };
    let port = ir.tunnel.as_ref().map_or(0, |t| t.port);

    let mut out = ir.clone();
    out.routes = kept_routes(ir, server);
    out.tcp_routes.retain(|r| {
        r.servers.is_empty() || server.is_some_and(|s| r.servers.iter().any(|x| x == s))
    });
    out.udp_routes.retain(|r| {
        r.servers.is_empty() || server.is_some_and(|s| r.servers.iter().any(|x| x == s))
    });
    if server.is_none() {
        strip_contents(&mut out);
    }

    let here_all = add_site_fallbacks(ir, &mut out.services, local, host);
    let tunnelled = split_by_host(ir, &mut out.services, local, host, &peers, port);
    // Copies never cross the tunnel: the far end picks the service from the
    // route's header, so a copy would reach the route's own service there.
    for r in &mut out.routes {
        r.mirrors.retain(|m| !tunnelled.contains(&m.service));
    }
    if !peers.is_empty() {
        name_tunnelled_services(&mut out.routes, &tunnelled);
        out.tunnel_view = Some(tunnel_view(ir, &mut out.services, &peers, &here_all, port));
    }
    out
}

/// The server an endpoint runs on: its own, or the local one.
fn endpoint_host<'a>(e: &'a ir::Endpoint, local: &'a str) -> &'a str {
    if e.server.is_empty() {
        local
    } else {
        &e.server
    }
}

/// One site's services: each keeps its own backends and gets the other
/// copies' on other hosts as fallback (never another copy on this host:
/// that one serves other servers). Returns, per service, every copy's
/// backends on this host: what the tunnel listener here uses.
fn add_site_fallbacks(
    ir: &ir::Snapshot,
    services: &mut [ir::Service],
    local: &str,
    host: &str,
) -> BTreeMap<String, Vec<ir::Endpoint>> {
    let groups = site_groups(ir);
    let by_name: BTreeMap<&str, &ir::Service> =
        ir.services.iter().map(|s| (s.name.as_str(), s)).collect();
    let mut here_all = BTreeMap::new();
    for svc in services {
        let mut seen: HashSet<(String, String, u32)> = svc
            .endpoints
            .iter()
            .map(|e| (e.server.clone(), e.address.clone(), e.port))
            .collect();
        let others: Vec<ir::Endpoint> = groups
            .get(&svc.name)
            .into_iter()
            .flatten()
            .filter(|n| **n != svc.name)
            .filter_map(|n| by_name.get(n.as_str()))
            .flat_map(|s| s.endpoints.iter())
            .filter(|e| seen.insert((e.server.clone(), e.address.clone(), e.port)))
            .cloned()
            .collect();
        here_all.insert(
            svc.name.clone(),
            svc.endpoints
                .iter()
                .chain(&others)
                .filter(|e| endpoint_host(e, local) == host)
                .cloned()
                .collect(),
        );
        svc.endpoints.extend(
            others
                .into_iter()
                .filter(|e| endpoint_host(e, local) != host),
        );
    }
    here_all
}

/// This host's backends stay; other servers' are replaced by one tunnel
/// endpoint per server that has a usable one (HTTP only: a TCP route's
/// backends elsewhere are left out). Returns the services that now use the
/// tunnel.
fn split_by_host(
    ir: &ir::Snapshot,
    services: &mut [ir::Service],
    local: &str,
    host: &str,
    peers: &BTreeMap<String, String>,
    port: u32,
) -> BTreeSet<String> {
    // TCP and UDP services never go through the (HTTP) tunnel.
    let tcp: BTreeSet<&str> = ir
        .tcp_routes
        .iter()
        .map(|r| r.service.as_str())
        .chain(ir.udp_routes.iter().map(|r| r.service.as_str()))
        .collect();
    let mut tunnelled = BTreeSet::new();
    for svc in services {
        let mut here = Vec::new();
        let mut elsewhere: BTreeMap<String, bool> = BTreeMap::new(); // server → any usable
        for e in svc.endpoints.drain(..) {
            let on = endpoint_host(&e, local);
            if on == host {
                here.push(e);
            } else if peers.contains_key(on) && !tcp.contains(svc.name.as_str()) {
                let usable = !matches!(
                    e.health(),
                    ir::EndpointHealth::Unhealthy | ir::EndpointHealth::Draining
                );
                *elsewhere.entry(on.to_owned()).or_default() |= usable;
            }
        }
        svc.endpoints = here;
        for (on, usable) in elsewhere {
            if !usable {
                continue;
            }
            tunnelled.insert(svc.name.clone());
            svc.endpoints.push(ir::Endpoint {
                address: peers[&on].clone(),
                port,
                server: on,
                priority: 1,
                tunnel: true,
                ..Default::default()
            });
        }
    }
    tunnelled
}

/// Routes whose requests may go through the tunnel name their service, so
/// the peer knows which one is meant.
fn name_tunnelled_services(routes: &mut [ir::Route], tunnelled: &BTreeSet<String>) {
    for r in routes.iter_mut().filter(|r| tunnelled.contains(&r.service)) {
        r.policy
            .get_or_insert_with(Default::default)
            .request_headers_set
            .push(ir::HeaderValue {
                name: SERVICE_HEADER.into(),
                value: r.service.clone(),
                append: false,
            });
    }
}

/// What the tunnel listener here accepts: peers may ask for the services of
/// routes they serve, when the backends are here (nothing else: e.g. not
/// this console). A service whose cluster here also has fallbacks gets a
/// local-only twin cluster, added to `services`.
fn tunnel_view(
    ir: &ir::Snapshot,
    services: &mut Vec<ir::Service>,
    peers: &BTreeMap<String, String>,
    here_all: &BTreeMap<String, Vec<ir::Endpoint>>,
    port: u32,
) -> ir::TunnelView {
    let wanted: BTreeSet<String> = peers
        .keys()
        .flat_map(|p| kept_routes(ir, Some(p)).into_iter().map(|r| r.service))
        .filter(|s| here_all.get(s).is_some_and(|eps| !eps.is_empty()))
        .collect();
    let mut extra = Vec::new();
    let mut targets = Vec::new();
    for name in wanted {
        let Some(svc) = services.iter().find(|s| s.name == name) else {
            continue;
        };
        let local_eps = &here_all[&name];
        // Its own cluster when that is exactly its backends here.
        let cluster = if svc.endpoints == *local_eps {
            name.clone()
        } else {
            let mut twin = svc.clone();
            twin.endpoints.clone_from(local_eps);
            twin.name = format!("{name}{LOCAL_SUFFIX}");
            let n = twin.name.clone();
            extra.push(twin);
            n
        };
        targets.push(ir::TunnelTarget {
            service: name,
            cluster,
        });
    }
    services.extend(extra);
    ir::TunnelView {
        port,
        sources: peers.values().cloned().collect(),
        targets,
    }
}

/// Local Envoys read certificate files: their views never carry the keys.
pub fn strip_contents(ir: &mut ir::Snapshot) {
    for c in &mut ir.certificates {
        c.pem = None;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::ir::path_match::Kind;

    fn ep(server: &str, ip: &str) -> ir::Endpoint {
        ir::Endpoint {
            server: server.into(),
            address: ip.into(),
            port: 80,
            ..Default::default()
        }
    }

    fn svc(name: &str, eps: Vec<ir::Endpoint>) -> ir::Service {
        ir::Service {
            name: name.into(),
            endpoints: eps,
            ..Default::default()
        }
    }

    fn route(name: &str, host: &str, service: &str, servers: &[&str]) -> ir::Route {
        ir::Route {
            name: name.into(),
            hosts: vec![host.into()],
            path: Some(ir::PathMatch {
                kind: Some(Kind::Prefix("/".into())),
            }),
            service: service.into(),
            servers: servers.iter().map(ToString::to_string).collect(),
            ..Default::default()
        }
    }

    /// main + remote server "eu", one site on both (each with its own
    /// container, same IP on each host), and main's console.
    fn ir(tunnel: bool) -> ir::Snapshot {
        ir::Snapshot {
            local_server: "main".into(),
            entrypoints: vec![ir::Entrypoint {
                name: "web".into(),
                port: 8080,
                protocol: ir::EntrypointProtocol::Http as i32,
                ..Default::default()
            }],
            services: vec![
                svc("app", vec![ep("", "172.18.0.5")]),
                svc("eu--app", vec![ep("eu", "172.18.0.5")]),
                svc("console", vec![ep("", "172.18.0.9")]),
                svc("eu--only", vec![ep("eu", "172.18.0.7")]),
            ],
            routes: vec![
                route("app", "a.test", "app", &[]),
                route("eu--app", "a.test", "eu--app", &["eu"]),
                route("console", "c.test", "console", &[]),
                route("eu--only", "o.test", "eu--only", &["eu", "main"]),
            ],
            remote: Some(ir::RemoteAccess {
                servers: vec![ir::RemoteServer {
                    name: "eu".into(),
                    cert_sha256: "00".into(),
                }],
                ..Default::default()
            }),
            tunnel: tunnel.then(|| ir::Tunnel {
                port: 15080,
                servers: vec![
                    ir::TunnelPeer {
                        server: "main".into(),
                        address: "10.89.0.1".into(),
                    },
                    ir::TunnelPeer {
                        server: "eu".into(),
                        address: "10.89.0.2".into(),
                    },
                ],
            }),
            ..Default::default()
        }
    }

    fn eps(v: &ir::Snapshot, service: &str) -> Vec<(String, u32, bool)> {
        v.services
            .iter()
            .find(|s| s.name == service)
            .unwrap()
            .endpoints
            .iter()
            .map(|e| (e.address.clone(), e.priority, e.tunnel))
            .collect()
    }

    fn header(v: &ir::Snapshot, route: &str) -> Option<String> {
        let r = v.routes.iter().find(|r| r.name == route)?;
        r.policy
            .as_ref()?
            .request_headers_set
            .iter()
            .find(|h| h.name == SERVICE_HEADER)
            .map(|h| h.value.clone())
    }

    #[test]
    fn copies_go_only_to_backends_on_the_same_host() {
        let mut ir = ir(true);
        ir.services.push(svc("next", vec![ep("", "172.18.0.8")]));
        ir.services
            .push(svc("eu--next", vec![ep("eu", "172.18.0.8")]));
        let app = ir.routes.iter_mut().find(|r| r.name == "app").unwrap();
        for s in ["next", "eu--next"] {
            app.mirrors.push(ir::RouteMirror {
                service: s.into(),
                percent: 100,
            });
        }
        let main = for_server(&ir, None);
        let app = main.routes.iter().find(|r| r.name == "app").unwrap();
        let kept: Vec<_> = app.mirrors.iter().map(|m| m.service.as_str()).collect();
        assert_eq!(kept, ["next"]);
    }

    #[test]
    fn another_copy_on_the_same_host_is_not_mixed_in() {
        let mut ir = ir(true);
        ir.services.push(svc("copy", vec![ep("", "172.18.0.6")]));
        ir.routes
            .push(route("copy", "a.test", "copy", &["e2e-other"]));
        let main = for_server(&ir, None);
        assert_eq!(
            eps(&main, "app"),
            [
                ("172.18.0.5".into(), 0, false),
                ("10.89.0.2".into(), 1, true)
            ]
        );
        let other = for_server(&ir, Some("e2e-other"));
        assert_eq!(eps(&other, "copy"), [("172.18.0.6".into(), 0, false)]);
    }

    #[test]
    fn without_tunnel_a_server_gets_only_its_own_hosts_backends() {
        let ir = ir(false);
        let eu = for_server(&ir, Some("eu"));
        // Not main's 172.18.0.9 (on eu, that address is some other container).
        assert!(eps(&eu, "console").is_empty());
        assert_eq!(eps(&eu, "eu--app"), [("172.18.0.5".into(), 0, false)]);
        let main = for_server(&ir, None);
        assert_eq!(eps(&main, "app"), [("172.18.0.5".into(), 0, false)]);
        assert!(eps(&main, "eu--only").is_empty());
        assert!(main.tunnel_view.is_none() && eu.tunnel_view.is_none());
        // Another Envoy on the local host (not a remote server): local backends.
        let other = for_server(&ir, Some("e2e-other"));
        assert_eq!(eps(&other, "console"), [("172.18.0.9".into(), 0, false)]);
    }

    #[test]
    fn with_tunnel_own_backends_first_then_the_other_servers() {
        let ir = ir(true);
        let main = for_server(&ir, None);
        // One site: main's copy first, eu's through the tunnel.
        assert_eq!(
            eps(&main, "app"),
            [
                ("172.18.0.5".into(), 0, false),
                ("10.89.0.2".into(), 1, true)
            ]
        );
        assert_eq!(header(&main, "app").as_deref(), Some("app"));
        assert_eq!(header(&main, "console"), None);
        // A route of eu's that names main too: served by main, through the tunnel.
        assert_eq!(eps(&main, "eu--only"), [("10.89.0.2".into(), 1, true)]);

        let eu = for_server(&ir, Some("eu"));
        assert_eq!(
            eps(&eu, "eu--app"),
            [
                ("172.18.0.5".into(), 0, false),
                ("10.89.0.1".into(), 1, true)
            ]
        );
        assert_eq!(eps(&eu, "console"), [("10.89.0.1".into(), 1, true)]);

        // main's tunnel listener: only eu, and only services eu serves whose
        // backends are on main; never onwards (local-only clusters).
        let tv = main.tunnel_view.as_ref().unwrap();
        assert_eq!(tv.sources, ["10.89.0.2"]);
        let targets: Vec<(&str, &str)> = tv
            .targets
            .iter()
            .map(|t| (t.service.as_str(), t.cluster.as_str()))
            .collect();
        assert_eq!(
            targets,
            [("console", "console"), ("eu--app", "eu--app@local")]
        );
        assert_eq!(
            eps(&main, "eu--app@local"),
            [("172.18.0.5".into(), 0, false)]
        );

        let tv = eu.tunnel_view.as_ref().unwrap();
        assert_eq!(tv.sources, ["10.89.0.1"]);
        let targets: Vec<&str> = tv.targets.iter().map(|t| t.service.as_str()).collect();
        assert_eq!(targets, ["app", "eu--only"]);

        // A local Envoy without the tunnel: no tunnel endpoints or listener.
        let other = for_server(&ir, Some("e2e-other"));
        assert_eq!(eps(&other, "app"), [("172.18.0.5".into(), 0, false)]);
        assert!(other.tunnel_view.is_none());

        // And every view translates.
        crate::xds::cache::Snapshot::build(ir).unwrap();
    }
}
