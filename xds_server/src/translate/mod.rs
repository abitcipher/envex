//! IR → Envoy resources. Pure and deterministic: the same IR always yields
//! byte-identical resources, so content-hash versions stay stable.
//!
//! prost encodes `HashMap`s (protobuf `map` fields) in iteration order, so
//! the bytes of a resource with a multi-entry map vary between builds;
//! versions therefore hash a canonical form (`xds::cache`), not the bytes.

mod cluster;
pub mod forward_auth;
mod listener;
pub mod policy;
mod route;
pub mod tcp;
pub mod tunnel;
pub mod udp;
pub mod wasm;
pub use route::IDEMPOTENT_SUFFIX;
mod tls;
mod validate;

use envoy_types::pb::envoy::config::core::v3::{
    AggregatedConfigSource, ApiVersion, ConfigSource, config_source::ConfigSourceSpecifier,
};
use envoy_types::pb::envoy::config::{
    cluster::v3::Cluster, endpoint::v3::ClusterLoadAssignment, listener::v3::Listener,
    route::v3::RouteConfiguration,
};
use envoy_types::pb::envoy::extensions::transport_sockets::tls::v3::Secret;
use envoy_types::pb::google::protobuf::Duration;

use std::collections::BTreeMap;

use crate::ir;
pub use validate::ValidationErrors;

/// The Envoy resources compiled from one IR snapshot.
#[derive(Debug, Default, Clone)]
pub struct Resources {
    pub listeners: Vec<Listener>,
    pub routes: Vec<RouteConfiguration>,
    pub clusters: Vec<Cluster>,
    pub endpoints: Vec<ClusterLoadAssignment>,
    pub secrets: Vec<Secret>,
}

/// Backends are usually on a local Docker bridge where connects take well under
/// a millisecond. A short timeout bounds how long a request to a just-stopped
/// container (whose IP no longer answers) waits before it is retried.
pub const DEFAULT_CONNECT_TIMEOUT_MS: u32 = 1_000;
/// Envoy's bootstrap cluster for xds_server; telemetry goes back over it.
pub const XDS_CLUSTER: &str = "xds_cluster";
pub const DEFAULT_ROUTE_TIMEOUT_MS: u32 = 15_000;

/// Validates and compiles an IR snapshot.
pub fn translate(snapshot: &ir::Snapshot) -> Result<Resources, ValidationErrors> {
    validate::validate(snapshot)?;

    let mut res = Resources::default();
    // TCP routes by port; those on an HTTPS entrypoint's port (TLS
    // passthrough) join its listener, the others get one per port.
    let mut tcp_ports: BTreeMap<u32, Vec<&ir::TcpRoute>> = BTreeMap::new();
    for t in &snapshot.tcp_routes {
        tcp_ports.entry(t.port).or_default().push(t);
    }
    for ep in &snapshot.entrypoints {
        if ep.protocol() == ir::EntrypointProtocol::Https {
            let passthrough = tcp_ports.remove(&ep.port).unwrap_or_default();
            // A TLS listener needs at least one filter chain; until a
            // certificate is issued (or a passthrough route asks for it)
            // the entrypoint simply isn't opened.
            if snapshot.certificates.is_empty() && passthrough.is_empty() {
                continue;
            }
            res.listeners.push(tls::https_listener(
                ep,
                &snapshot.certificates,
                &passthrough,
            ));
        } else {
            res.listeners.push(listener::listener(ep));
        }
        res.routes.push(route::route_configuration(
            ep,
            &snapshot.routes,
            &snapshot.challenges,
        ));
    }
    res.secrets = snapshot.certificates.iter().map(tls::secret).collect();
    for svc in &snapshot.services {
        res.clusters.push(cluster::cluster(svc));
        res.endpoints.push(cluster::load_assignment(svc));
    }
    // The other TCP routes: a listener per port.
    res.listeners.extend(
        tcp_ports
            .iter()
            .map(|(port, routes)| tcp::listener(*port, routes)),
    );
    // UDP routes: a listener each (one route per UDP port).
    res.listeners
        .extend(snapshot.udp_routes.iter().map(udp::listener));
    // Other servers' requests for backends here.
    if let Some(view) = &snapshot.tunnel_view {
        res.listeners.push(tunnel::listener(view));
        res.routes.push(tunnel::route_configuration(view));
    }
    // Auth services (forward auth) are reached by DNS, not through EDS.
    res.clusters
        .extend(forward_auth::clusters(&snapshot.routes));
    res.listeners.sort_by(|a, b| a.name.cmp(&b.name));
    res.routes.sort_by(|a, b| a.name.cmp(&b.name));
    res.clusters.sort_by(|a, b| a.name.cmp(&b.name));
    res.endpoints
        .sort_by(|a, b| a.cluster_name.cmp(&b.cluster_name));
    res.secrets.sort_by(|a, b| a.name.cmp(&b.name));
    Ok(res)
}

/// Name of the RouteConfiguration served (via RDS) to an entrypoint's listener.
pub fn route_config_name(entrypoint: &str) -> String {
    format!("{entrypoint}-routes")
}

fn ads_source() -> ConfigSource {
    msg!(ConfigSource {
        resource_api_version: ApiVersion::V3 as i32,
        config_source_specifier: Some(
            ConfigSourceSpecifier::Ads(AggregatedConfigSource::default())
        ),
    })
}

pub(crate) fn millis(ms: u32) -> Duration {
    // Below 10^9, so it always fits an i32.
    let nanos = i32::try_from(ms % 1000 * 1_000_000).expect("sub-second nanos fit i32");
    msg!(Duration {
        seconds: i64::from(ms / 1000),
        nanos: nanos
    })
}

pub(crate) fn or_default(value: u32, default: u32) -> u32 {
    if value == 0 { default } else { value }
}
