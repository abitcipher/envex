//! UdpRoute → a UDP listener whose udp_proxy forwards datagrams to a
//! service: one upstream session per client address and port, ended after
//! `idle_timeout_ms` without datagrams. For DNS, WireGuard, game servers,
//! syslog and the like; reachable from containers as envoy:<port>, from
//! outside only when the host publishes the port.
//!
//! UDP has no network filters (no RBAC), so the allow-list is the proxy's
//! own routing: a match tree on the client's address (an `IPMatcher`)
//! routes only the allowed ranges, and datagrams that match nothing are
//! dropped. Without an allow-list every datagram is routed.
//!
//! envoy-types doesn't generate `xds.type.matcher.v3.IPMatcher`, so it is
//! defined here, with a descriptor for rendering (`descriptor_pool`).

use std::sync::LazyLock;

use envoy_types::pb::envoy::config::core::v3::{
    Address, SocketAddress, address,
    socket_address::{PortSpecifier, Protocol},
};
use envoy_types::pb::envoy::config::listener::v3::{
    Listener, ListenerFilter, UdpListenerConfig, listener_filter,
};
use envoy_types::pb::envoy::extensions::filters::udp::udp_proxy::v3::{
    Route as ProxyRoute, UdpProxyConfig, udp_proxy_config::RouteSpecifier,
};
use envoy_types::pb::envoy::extensions::matching::common_inputs::network::v3::SourceIpInput;
use envoy_types::pb::google::protobuf::UInt32Value;
use envoy_types::pb::xds::core::v3::{CidrRange, TypedExtensionConfig};
use envoy_types::pb::xds::r#type::matcher::v3::{
    Matcher,
    matcher::{
        MatcherTree, MatcherType, OnMatch, matcher_tree::TreeType, on_match::OnMatch as Then,
    },
};
use envoy_types::util::pack_any;
use prost_reflect::DescriptorPool;

use super::millis;
use crate::ir;

/// Datagrams' sessions end after this long without traffic (Envoy's default).
pub const DEFAULT_IDLE_TIMEOUT_MS: u32 = 60_000;

/// Listener names: one per UDP port (TCP ones are `tcp-<port>`).
pub fn listener_name(port: u32) -> String {
    format!("udp-{port}")
}

pub fn listener(u: &ir::UdpRoute) -> Listener {
    let proxy = msg!(UdpProxyConfig {
        stat_prefix: format!("udp_{}", u.name),
        idle_timeout: Some(millis(super::or_default(
            u.idle_timeout_ms,
            DEFAULT_IDLE_TIMEOUT_MS
        ))),
        route_specifier: Some(RouteSpecifier::Matcher(matcher(u))),
    });
    msg!(Listener {
        name: listener_name(u.port),
        address: Some(msg!(Address {
            address: Some(address::Address::SocketAddress(msg!(SocketAddress {
                protocol: Protocol::Udp as i32,
                address: "0.0.0.0".to_owned(),
                port_specifier: Some(PortSpecifier::PortValue(u.port)),
            }))),
        })),
        udp_listener_config: Some(UdpListenerConfig::default()),
        listener_filters: vec![msg!(ListenerFilter {
            name: "envoy.filters.udp_listener.udp_proxy".into(),
            config_type: Some(listener_filter::ConfigType::TypedConfig(pack_any(proxy))),
        })],
    })
}

/// Routes to the service: every datagram, or only the allowed clients'.
fn matcher(u: &ir::UdpRoute) -> Matcher {
    let route = msg!(OnMatch {
        on_match: Some(Then::Action(msg!(TypedExtensionConfig {
            name: "route".into(),
            typed_config: Some(pack_any(msg!(ProxyRoute {
                cluster: u.service.clone(),
            }))),
        }))),
    });
    if u.ip_allow.is_empty() {
        return msg!(Matcher {
            on_no_match: Some(Box::new(route)),
        });
    }
    let ranges = u.ip_allow.iter().filter_map(|c| cidr(c)).collect();
    msg!(Matcher {
        matcher_type: Some(MatcherType::MatcherTree(msg!(MatcherTree {
            input: Some(msg!(TypedExtensionConfig {
                name: "envoy.matching.inputs.source_ip".into(),
                typed_config: Some(pack_any(SourceIpInput::default())),
            })),
            tree_type: Some(TreeType::CustomMatch(msg!(TypedExtensionConfig {
                name: "envoy.matching.custom_matchers.ip_range_matcher".into(),
                typed_config: Some(pack_any(IpMatcher {
                    range_matchers: vec![IpRangeMatcher {
                        ranges,
                        on_match: Some(route),
                        exclusive: false,
                    }],
                })),
            }))),
        }))),
    })
}

fn cidr(c: &str) -> Option<CidrRange> {
    let (addr, len) = c.split_once('/')?;
    let len: u32 = len.parse().ok()?;
    addr.parse::<std::net::IpAddr>().ok()?;
    Some(msg!(CidrRange {
        address_prefix: addr.to_owned(),
        prefix_len: Some(msg!(UInt32Value { value: len })),
    }))
}

/// `xds.type.matcher.v3.IPMatcher` (xds/type/matcher/v3/ip.proto).
#[derive(Clone, PartialEq, prost::Message)]
pub struct IpMatcher {
    #[prost(message, repeated, tag = "1")]
    pub range_matchers: Vec<IpRangeMatcher>,
}

/// `xds.type.matcher.v3.IPMatcher.IPRangeMatcher`.
#[derive(Clone, PartialEq, prost::Message)]
pub struct IpRangeMatcher {
    #[prost(message, repeated, tag = "1")]
    pub ranges: Vec<CidrRange>,
    #[prost(message, optional, tag = "2")]
    pub on_match: Option<OnMatch>,
    #[prost(bool, tag = "3")]
    pub exclusive: bool,
}

impl prost::Name for IpMatcher {
    const NAME: &'static str = "IPMatcher";
    const PACKAGE: &'static str = "xds.type.matcher.v3";
    fn full_name() -> String {
        "xds.type.matcher.v3.IPMatcher".into()
    }
    fn type_url() -> String {
        "type.googleapis.com/xds.type.matcher.v3.IPMatcher".into()
    }
}

/// Envoy's descriptors plus `IPMatcher`'s, so listeners render as JSON.
pub fn descriptor_pool() -> &'static DescriptorPool {
    static POOL: LazyLock<DescriptorPool> = LazyLock::new(|| {
        use envoy_types::pb::google::protobuf::{
            DescriptorProto, FieldDescriptorProto, FileDescriptorProto,
            field_descriptor_proto::{Label, Type},
        };
        use prost::Message;
        let mut pool = DescriptorPool::decode(envoy_types::pb::FILE_DESCRIPTOR_SET)
            .expect("embedded envoy descriptor set is valid");
        let field = |name: &str, number: i32, label: Label, ty: Type, type_name: &str| {
            msg!(FieldDescriptorProto {
                name: Some(name.into()),
                number: Some(number),
                label: Some(label as i32),
                r#type: Some(ty as i32),
                type_name: (!type_name.is_empty()).then(|| type_name.into()),
            })
        };
        let range_matcher = msg!(DescriptorProto {
            name: Some("IPRangeMatcher".into()),
            field: vec![
                field(
                    "ranges",
                    1,
                    Label::Repeated,
                    Type::Message,
                    ".xds.core.v3.CidrRange",
                ),
                field(
                    "on_match",
                    2,
                    Label::Optional,
                    Type::Message,
                    ".xds.type.matcher.v3.Matcher.OnMatch",
                ),
                field("exclusive", 3, Label::Optional, Type::Bool, ""),
            ],
        });
        let file = msg!(FileDescriptorProto {
            name: Some("xds/type/matcher/v3/ip.proto".into()),
            package: Some("xds.type.matcher.v3".into()),
            dependency: vec![
                "xds/core/v3/cidr.proto".into(),
                "xds/type/matcher/v3/matcher.proto".into(),
            ],
            message_type: vec![msg!(DescriptorProto {
                name: Some("IPMatcher".into()),
                field: vec![field(
                    "range_matchers",
                    1,
                    Label::Repeated,
                    Type::Message,
                    ".xds.type.matcher.v3.IPMatcher.IPRangeMatcher",
                )],
                nested_type: vec![range_matcher],
            })],
            syntax: Some("proto3".into()),
        });
        pool.decode_file_descriptor_proto(file.encode_to_vec().as_slice())
            .expect("IPMatcher descriptor is valid");
        pool
    });
    &POOL
}

#[cfg(test)]
mod tests {
    use super::*;

    fn route(allow: &[&str]) -> ir::UdpRoute {
        ir::UdpRoute {
            name: "dns".into(),
            port: 5353,
            service: "dns".into(),
            ip_allow: allow.iter().map(|s| (*s).into()).collect(),
            ..Default::default()
        }
    }

    #[test]
    fn listener_is_udp_with_the_proxy() {
        let l = listener(&route(&[]));
        assert_eq!(l.name, "udp-5353");
        let Some(address::Address::SocketAddress(sa)) =
            l.address.as_ref().and_then(|a| a.address.as_ref())
        else {
            panic!("socket address");
        };
        assert_eq!(sa.protocol, Protocol::Udp as i32);
        assert!(l.udp_listener_config.is_some());
        assert_eq!(
            l.listener_filters[0].name,
            "envoy.filters.udp_listener.udp_proxy"
        );
    }

    #[test]
    fn renders_with_and_without_an_allow_list() {
        for allow in [&[][..], &["10.0.0.0/8", "203.0.113.7/32"][..]] {
            let any = pack_any(listener(&route(allow)));
            let json = crate::render::any_to_json(&any).expect("renders");
            let proxy = &json["listener_filters"][0]["typed_config"];
            assert_eq!(proxy["idle_timeout"], "60s");
            let m = &proxy["matcher"];
            if allow.is_empty() {
                assert_eq!(m["on_no_match"]["action"]["typed_config"]["cluster"], "dns");
            } else {
                let rm = &m["matcher_tree"]["custom_match"]["typed_config"]["range_matchers"][0];
                assert_eq!(rm["ranges"][1]["address_prefix"], "203.0.113.7");
                assert_eq!(rm["on_match"]["action"]["typed_config"]["cluster"], "dns");
                assert!(m.get("on_no_match").is_none(), "others are dropped");
            }
        }
    }
}
