//! TcpRoute → a listener that forwards the bytes to a service (Envoy's
//! tcp_proxy), behind an IP allow-list when the route has one. For
//! databases and the like on other servers; reachable from containers as
//! envoy:<port>, from outside only when the host publishes the port.

use std::collections::HashMap;

use envoy_types::pb::envoy::config::listener::v3::{Filter, FilterChain, Listener, filter};
use envoy_types::pb::envoy::config::rbac::v3::{
    Permission, Policy, Principal, Rbac as RbacRules, permission, principal, rbac::Action,
};
use envoy_types::pb::envoy::extensions::filters::network::rbac::v3::Rbac;
use envoy_types::pb::envoy::extensions::filters::network::tcp_proxy::v3::{
    TcpProxy, tcp_proxy::ClusterSpecifier,
};
use envoy_types::util::pack_any;

use super::listener::socket_address;
use super::policy::cidr_range;
use crate::ir;

/// Listener names: one per port.
pub fn listener_name(t: &ir::TcpRoute) -> String {
    format!("tcp-{}", t.port)
}

pub fn listener(t: &ir::TcpRoute) -> Listener {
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
    msg!(Listener {
        name: listener_name(t),
        address: Some(socket_address("0.0.0.0", t.port)),
        filter_chains: vec![msg!(FilterChain { filters: filters })],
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
        let l = listener(&t);
        assert_eq!(l.name, "tcp-3307");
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

        let open = listener(&ir::TcpRoute {
            ip_allow: vec![],
            ..t
        });
        assert_eq!(
            open.filter_chains[0].filters.len(),
            1,
            "no allow-list: tcp_proxy only"
        );
    }
}
