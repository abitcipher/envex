//! xDS resource type URLs and push ordering.

pub const CLUSTER: &str = "type.googleapis.com/envoy.config.cluster.v3.Cluster";
pub const ENDPOINT: &str = "type.googleapis.com/envoy.config.endpoint.v3.ClusterLoadAssignment";
pub const LISTENER: &str = "type.googleapis.com/envoy.config.listener.v3.Listener";
pub const ROUTE: &str = "type.googleapis.com/envoy.config.route.v3.RouteConfiguration";
pub const SECRET: &str = "type.googleapis.com/envoy.extensions.transport_sockets.tls.v3.Secret";

/// Make-before-break order: clusters and their endpoints exist before the
/// listeners and routes that reference them; certificates (SDS) before the
/// TLS listeners that use them.
pub const PUSH_ORDER: [&str; 5] = [CLUSTER, ENDPOINT, SECRET, LISTENER, ROUTE];

/// LDS and CDS are wildcard subscriptions (Envoy gets every resource).
/// EDS, RDS and SDS are requested by name.
pub fn is_wildcard(type_url: &str) -> bool {
    matches!(type_url, CLUSTER | LISTENER)
}

pub fn is_supported(type_url: &str) -> bool {
    PUSH_ORDER.contains(&type_url)
}

/// Types that must not be pushed while an earlier type's update is still
/// unacknowledged. Routes must never point at clusters Envoy doesn't know yet.
pub fn waits_for(type_url: &str) -> &'static [&'static str] {
    match type_url {
        LISTENER | ROUTE => &[CLUSTER],
        _ => &[],
    }
}

/// Short name used in logs and the UI.
pub fn short(type_url: &str) -> &'static str {
    match type_url {
        CLUSTER => "CDS",
        ENDPOINT => "EDS",
        LISTENER => "LDS",
        ROUTE => "RDS",
        SECRET => "SDS",
        _ => "?",
    }
}
