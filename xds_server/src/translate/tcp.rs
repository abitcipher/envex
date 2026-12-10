//! TcpRoute → a listener that forwards the bytes to a service (Envoy's
//! tcp_proxy), behind an IP allow-list when the route has one. For
//! databases and the like on other servers; reachable from containers as
//! envoy:<port>, from outside only when the host publishes the port.
//!
//! Routes with `sni_hosts` are TLS passthrough: the listener reads the SNI
//! from the ClientHello (tls_inspector) and picks the route's filter chain,
//! without decrypting anything. Several such routes share one listener per
//! port; on an HTTPS entrypoint's port they join its listener (`tls.rs`).

use std::collections::HashMap;

use envoy_types::pb::envoy::config::listener::v3::{
    Filter, FilterChain, FilterChainMatch, Listener, ListenerFilter, filter, listener_filter,
};
use envoy_types::pb::envoy::config::rbac::v3::{
    Permission, Policy, Principal, Rbac as RbacRules, permission, principal, rbac::Action,
};
use envoy_types::pb::envoy::extensions::filters::listener::tls_inspector::v3::TlsInspector;
use envoy_types::pb::envoy::extensions::filters::network::rbac::v3::Rbac;
use envoy_types::pb::envoy::extensions::filters::network::tcp_proxy::v3::{
    TcpProxy, tcp_proxy::ClusterSpecifier,
};
use envoy_types::util::pack_any;

use super::listener::socket_address;
use super::policy::cidr_range;
use crate::ir;

/// Listener names: one per port.
pub fn listener_name(port: u32) -> String {
    format!("tcp-{port}")
}

/// The listener for every TCP route on `port` (validated: at most one of
/// them without `sni_hosts`, and SNI names unique).
pub fn listener(port: u32, routes: &[&ir::TcpRoute]) -> Listener {
    let mut chains: Vec<FilterChain> = routes.iter().map(|t| filter_chain(t)).collect();
    chains.sort_by(|a, b| a.name.cmp(&b.name));
    let by_sni = routes.iter().any(|t| !t.sni_hosts.is_empty());
    msg!(Listener {
        name: listener_name(port),
        address: Some(socket_address("0.0.0.0", port)),
        listener_filters: if by_sni {
            vec![tls_inspector()]
        } else {
            vec![]
        },
        filter_chains: chains,
    })
}

/// Reads the SNI from the ClientHello so a filter chain can be chosen.
pub(super) fn tls_inspector() -> ListenerFilter {
    msg!(ListenerFilter {
        name: "envoy.filters.listener.tls_inspector".into(),
        config_type: Some(listener_filter::ConfigType::TypedConfig(pack_any(
            TlsInspector::default()
        ))),
    })
}

/// One route's filter chain: the allow-list, then the bytes to its
/// service. Matched by SNI when the route has names.
pub(super) fn filter_chain(t: &ir::TcpRoute) -> FilterChain {
    let mut filters = Vec::new();
    if !t.ip_allow.is_empty() {
        filters.push(msg!(Filter {
            name: "envoy.filters.network.rbac".into(),
            config_type: Some(filter::ConfigType::TypedConfig(pack_any(ip_allow(t)))),
        }));
    }
    filters.push(msg!(Filter {
        name: "envoy.filters.network.tcp_proxy".into(),
        config_type: Some(filter::ConfigType::TypedConfig(pack_any(msg!(TcpProxy {
            stat_prefix: format!("tcp_{}", t.name),
            cluster_specifier: Some(ClusterSpecifier::Cluster(t.service.clone())),
        })))),
    }));
    let mut sni = t.sni_hosts.clone();
    sni.sort();
    msg!(FilterChain {
        name: format!("tcp:{}", t.name),
        filter_chain_match: if sni.is_empty() {
            None
        } else {
            Some(msg!(FilterChainMatch { server_names: sni }))
        },
        filters: filters,
    })
}

/// Only these client addresses may connect; others are closed at once.
fn ip_allow(t: &ir::TcpRoute) -> Rbac {
    let principals = t
        .ip_allow
        .iter()
        .filter_map(|c| cidr_range(c))
        .map(|range| {
            msg!(Principal {
                identifier: Some(principal::Identifier::DirectRemoteIp(range)),
            })
        })
        .collect();
    // A single-entry map: deterministic encoding.
    let policies = HashMap::from([(
        "ip-allow".to_owned(),
        msg!(Policy {
            permissions: vec![msg!(Permission {
                rule: Some(permission::Rule::Any(true)),
            })],
            principals: principals,
        }),
    )]);
    msg!(Rbac {
        stat_prefix: format!("tcp_{}", t.name),
        rules: Some(msg!(RbacRules {
            action: Action::Allow as i32,
            policies: policies,
        })),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn listener_forwards_after_the_allow_list() {
        let t = ir::TcpRoute {
            name: "mysql2".into(),
            port: 3307,
            service: "mysql2".into(),
            ip_allow: vec!["10.0.0.0/8".into()],
            ..Default::default()
        };
        let l = listener(3307, &[&t]);
        assert_eq!(l.name, "tcp-3307");
        assert!(l.listener_filters.is_empty(), "no SNI: no tls_inspector");
        assert!(l.filter_chains[0].filter_chain_match.is_none());
        let names: Vec<_> = l.filter_chains[0]
            .filters
            .iter()
            .map(|f| f.name.as_str())
            .collect();
        assert_eq!(
            names,
            [
                "envoy.filters.network.rbac",
                "envoy.filters.network.tcp_proxy"
            ]
        );

        let open = ir::TcpRoute {
            ip_allow: vec![],
            ..t
        };
        assert_eq!(
            listener(3307, &[&open]).filter_chains[0].filters.len(),
            1,
            "no allow-list: tcp_proxy only"
        );
    }

    #[test]
    fn passthrough_routes_share_a_port_by_sni() {
        let a = ir::TcpRoute {
            name: "b-mail".into(),
            port: 9443,
            service: "mail".into(),
            sni_hosts: vec!["mail.example.com".into()],
            ..Default::default()
        };
        let b = ir::TcpRoute {
            name: "a-db".into(),
            port: 9443,
            service: "db".into(),
            sni_hosts: vec!["db.example.com".into(), "*.db.example.com".into()],
            ..Default::default()
        };
        let l = listener(9443, &[&a, &b]);
        assert_eq!(
            l.listener_filters[0].name,
            "envoy.filters.listener.tls_inspector"
        );
        let chains: Vec<_> = l
            .filter_chains
            .iter()
            .map(|c| {
                (
                    c.name.as_str(),
                    c.filter_chain_match.as_ref().unwrap().server_names.clone(),
                )
            })
            .collect();
        assert_eq!(
            chains,
            [
                (
                    "tcp:a-db",
                    vec!["*.db.example.com".to_owned(), "db.example.com".to_owned()]
                ),
                ("tcp:b-mail", vec!["mail.example.com".to_owned()]),
            ],
            "sorted, deterministic"
        );
        assert!(
            l.filter_chains[0].transport_socket.is_none(),
            "passthrough: never decrypted"
        );
    }
}
