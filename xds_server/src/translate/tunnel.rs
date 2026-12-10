//! A server's tunnel listener: other servers' Envoys send it requests for
//! backends that run here. The first hop (on the other server) already
//! matched the route and applied its policies, rewrites and middleware;
//! this hop only picks the service named in `x-envex-service` and forwards
//! to its backends on this server (never on to another server: no loops).

use envoy_types::pb::envoy::config::core::v3::CidrRange;
use envoy_types::pb::envoy::config::listener::v3::{
    Filter, FilterChain, FilterChainMatch, Listener, filter,
};
use envoy_types::pb::envoy::config::route::v3::{
    HeaderMatcher, Route, RouteAction, RouteConfiguration, RouteMatch, VirtualHost,
    header_matcher::HeaderMatchSpecifier, route, route_action::ClusterSpecifier,
    route_match::PathSpecifier,
};
use envoy_types::pb::envoy::r#type::matcher::v3::{StringMatcher, string_matcher::MatchPattern};
use envoy_types::pb::google::protobuf::UInt32Value;
use envoy_types::util::pack_any;

use super::listener::{bind_address, http_connection_manager};
use super::route::not_found;
use super::{DEFAULT_ROUTE_TIMEOUT_MS, millis, route_config_name};
use crate::ir;

pub const NAME: &str = "tunnel";
/// The service a tunnelled request is for (set by the first hop).
pub const SERVICE_HEADER: &str = "x-envex-service";

fn entrypoint(view: &ir::TunnelView) -> ir::Entrypoint {
    ir::Entrypoint {
        name: NAME.into(),
        address: String::new(),
        port: view.port,
        protocol: ir::EntrypointProtocol::Http as i32,
    }
}

pub fn listener(view: &ir::TunnelView) -> Listener {
    let ep = entrypoint(view);
    let mut hcm = http_connection_manager(&ep);
    // The first hop appended the client's address to X-Forwarded-For.
    hcm.xff_num_trusted_hops = 1;
    msg!(Listener {
        name: NAME.into(),
        address: Some(bind_address(&ep)),
        // Only the peers' tunnel addresses: a connection from anywhere else
        // matches no filter chain and is closed.
        filter_chains: vec![msg!(FilterChain {
            filter_chain_match: Some(msg!(FilterChainMatch {
                source_prefix_ranges: view
                    .sources
                    .iter()
                    .map(|a| msg!(CidrRange {
                        address_prefix: a.clone(),
                        prefix_len: Some(msg!(UInt32Value {
                            value: if a.contains(':') { 128 } else { 32 }
                        })),
                    }))
                    .collect(),
            })),
            filters: vec![msg!(Filter {
                name: "envoy.filters.network.http_connection_manager".into(),
                config_type: Some(filter::ConfigType::TypedConfig(pack_any(hcm))),
            })],
        })],
    })
}

pub fn route_configuration(view: &ir::TunnelView) -> RouteConfiguration {
    let mut routes: Vec<Route> = view
        .targets
        .iter()
        .map(|t| {
            msg!(Route {
                name: format!("tunnel:{}", t.service),
                r#match: Some(msg!(RouteMatch {
                    path_specifier: Some(PathSpecifier::Prefix("/".into())),
                    headers: vec![msg!(HeaderMatcher {
                        name: SERVICE_HEADER.into(),
                        header_match_specifier: Some(HeaderMatchSpecifier::StringMatch(msg!(
                            StringMatcher {
                                match_pattern: Some(MatchPattern::Exact(t.service.clone())),
                            }
                        ))),
                    })],
                })),
                action: Some(route::Action::Route(msg!(RouteAction {
                    cluster_specifier: Some(ClusterSpecifier::Cluster(t.cluster.clone())),
                    timeout: Some(millis(DEFAULT_ROUTE_TIMEOUT_MS)),
                }))),
                request_headers_to_remove: vec![SERVICE_HEADER.into()],
            })
        })
        .collect();
    routes.push(not_found());
    msg!(RouteConfiguration {
        name: route_config_name(NAME),
        virtual_hosts: vec![msg!(VirtualHost {
            name: NAME.into(),
            domains: vec!["*".into()],
            routes: routes,
        })],
    })
}
