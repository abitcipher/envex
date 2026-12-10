//! Service → EDS Cluster + ClusterLoadAssignment.

use std::collections::HashMap;

use envoy_types::pb::envoy::config::cluster::v3::{
    Cluster,
    cluster::{
        ClusterDiscoveryType, DiscoveryType, EdsClusterConfig, LbPolicy, TransportSocketMatch,
    },
};
use envoy_types::pb::envoy::config::core::v3::{
    DataSource, HealthCheck, HealthStatus, Http2ProtocolOptions, Metadata, TransportSocket,
    data_source,
    health_check::{HealthChecker, HttpHealthCheck},
    transport_socket,
};
use envoy_types::pb::envoy::config::endpoint::v3::{
    ClusterLoadAssignment, Endpoint, LbEndpoint, LocalityLbEndpoints, endpoint::HealthCheckConfig,
    lb_endpoint::HostIdentifier,
};
use envoy_types::pb::envoy::extensions::transport_sockets::raw_buffer::v3::RawBuffer;
use envoy_types::pb::envoy::extensions::transport_sockets::tls::v3::{
    CertificateValidationContext, CommonTlsContext, SubjectAltNameMatcher, UpstreamTlsContext,
    common_tls_context::ValidationContextType, subject_alt_name_matcher::SanType,
};
use envoy_types::pb::envoy::extensions::upstreams::http::v3::{
    HttpProtocolOptions,
    http_protocol_options::{
        ExplicitHttpConfig, UpstreamProtocolOptions, explicit_http_config::ProtocolConfig,
    },
};
use envoy_types::pb::envoy::r#type::matcher::v3::{StringMatcher, string_matcher::MatchPattern};
use envoy_types::pb::google::protobuf::{Struct, UInt32Value, Value, value};
use envoy_types::util::pack_any;

use super::listener::socket_address;
use super::{DEFAULT_CONNECT_TIMEOUT_MS, ads_source, millis, or_default};
use crate::ir::{self, EndpointHealth, UpstreamProtocol};

const HTTP_PROTOCOL_OPTIONS: &str = "envoy.extensions.upstreams.http.v3.HttpProtocolOptions";
/// CA bundle of the Envoy image, for verified TLS to backends.
const CA_BUNDLE: &str = "/etc/ssl/certs/ca-certificates.crt";

pub fn cluster(svc: &ir::Service) -> Cluster {
    let lb_policy = match svc.lb_policy() {
        ir::LbPolicy::Unspecified | ir::LbPolicy::RoundRobin => LbPolicy::RoundRobin,
        ir::LbPolicy::LeastRequest => LbPolicy::LeastRequest,
        ir::LbPolicy::Random => LbPolicy::Random,
    };

    // Single-entry map: deterministic encoding (see translate/mod.rs).
    let mut protocol_options = HashMap::new();
    if matches!(
        svc.protocol(),
        UpstreamProtocol::H2c | UpstreamProtocol::Grpc
    ) {
        protocol_options.insert(
            HTTP_PROTOCOL_OPTIONS.to_owned(),
            pack_any(msg!(HttpProtocolOptions {
                upstream_protocol_options: Some(UpstreamProtocolOptions::ExplicitHttpConfig(msg!(
                    ExplicitHttpConfig {
                        protocol_config: Some(ProtocolConfig::Http2ProtocolOptions(
                            Http2ProtocolOptions::default()
                        )),
                    }
                ))),
            })),
        );
    }

    msg!(Cluster {
        name: svc.name.clone(),
        connect_timeout: Some(millis(or_default(
            svc.connect_timeout_ms,
            DEFAULT_CONNECT_TIMEOUT_MS
        ))),
        cluster_discovery_type: Some(ClusterDiscoveryType::Type(DiscoveryType::Eds as i32)),
        eds_cluster_config: Some(msg!(EdsClusterConfig {
            eds_config: Some(ads_source())
        })),
        lb_policy: lb_policy as i32,
        health_checks: svc.health_check.iter().map(health_check).collect(),
        typed_extension_protocol_options: protocol_options,
        transport_socket: svc.upstream_tls.as_ref().map(|t| {
            let h2 = svc.protocol() == UpstreamProtocol::Grpc;
            upstream_tls(&t.sni, !t.insecure, if h2 { &["h2"] } else { &[] })
        }),
        // Another server's Envoy (through the tunnel, which encrypts) takes
        // plain HTTP; TLS to the backend is that server's hop.
        transport_socket_matches: if svc.upstream_tls.is_some()
            && svc.endpoints.iter().any(|e| e.tunnel)
        {
            vec![msg!(TransportSocketMatch {
                name: "tunnel".into(),
                r#match: Some(tunnel_mark()),
                transport_socket: Some(msg!(TransportSocket {
                    name: "envoy.transport_sockets.raw_buffer".into(),
                    config_type: Some(transport_socket::ConfigType::TypedConfig(pack_any(
                        RawBuffer::default()
                    ))),
                })),
            })]
        } else {
            vec![]
        },
    })
}

/// Endpoint metadata (and match) for a peer's tunnel listener.
fn tunnel_mark() -> Struct {
    msg!(Struct {
        fields: [(
            "tunnel".to_owned(),
            msg!(Value {
                kind: Some(value::Kind::BoolValue(true))
            })
        )]
        .into_iter()
        .collect(),
    })
}

/// TLS to a backend. `sni` is sent (when not empty) and, with `verify`,
/// must be a DNS name in its certificate, which must chain to a public CA.
/// Without `verify` any certificate is accepted (self-signed backends).
pub fn upstream_tls(sni: &str, verify: bool, alpn: &[&str]) -> TransportSocket {
    let validation = verify.then(|| {
        ValidationContextType::ValidationContext(msg!(CertificateValidationContext {
            trusted_ca: Some(msg!(DataSource {
                specifier: Some(data_source::Specifier::Filename(CA_BUNDLE.into())),
            })),
            match_typed_subject_alt_names: vec![msg!(SubjectAltNameMatcher {
                san_type: SanType::Dns as i32,
                matcher: Some(msg!(StringMatcher {
                    match_pattern: Some(MatchPattern::Exact(sni.to_owned())),
                })),
            })],
        }))
    });
    let tls = msg!(UpstreamTlsContext {
        sni: sni.to_owned(),
        common_tls_context: Some(msg!(CommonTlsContext {
            validation_context_type: validation,
            alpn_protocols: alpn.iter().map(|s| (*s).to_owned()).collect(),
        })),
    });
    msg!(TransportSocket {
        name: "envoy.transport_sockets.tls".into(),
        config_type: Some(transport_socket::ConfigType::TypedConfig(pack_any(tls))),
    })
}

fn health_check(hc: &ir::HealthCheck) -> HealthCheck {
    msg!(HealthCheck {
        timeout: Some(millis(or_default(hc.timeout_ms, 1_000))),
        interval: Some(millis(or_default(hc.interval_ms, 5_000))),
        unhealthy_threshold: Some(msg!(UInt32Value {
            value: or_default(hc.unhealthy_threshold, 3)
        })),
        healthy_threshold: Some(msg!(UInt32Value {
            value: or_default(hc.healthy_threshold, 1)
        })),
        health_checker: Some(HealthChecker::HttpHealthCheck(msg!(HttpHealthCheck {
            path: hc.http_path.clone()
        }))),
    })
}

pub fn load_assignment(svc: &ir::Service) -> ClusterLoadAssignment {
    let mut endpoints: Vec<&ir::Endpoint> = svc.endpoints.iter().collect();
    endpoints
        .sort_by(|a, b| (a.priority, &a.address, a.port).cmp(&(b.priority, &b.address, b.port)));

    // One group per priority: a server's own backends (0), then other
    // servers' through the tunnel (1), used when the first are gone or down.
    let mut groups: Vec<LocalityLbEndpoints> = Vec::new();
    for ep in endpoints {
        let lb = lb_endpoint(ep);
        match groups.last_mut() {
            Some(g) if g.priority == ep.priority => g.lb_endpoints.push(lb),
            _ => groups.push(msg!(LocalityLbEndpoints {
                priority: ep.priority,
                lb_endpoints: vec![lb],
            })),
        }
    }
    if groups.is_empty() {
        groups.push(LocalityLbEndpoints::default());
    }

    msg!(ClusterLoadAssignment {
        cluster_name: svc.name.clone(),
        endpoints: groups,
    })
}

fn lb_endpoint(ep: &ir::Endpoint) -> LbEndpoint {
    let health = match ep.health() {
        EndpointHealth::Unspecified => HealthStatus::Unknown,
        EndpointHealth::Healthy => HealthStatus::Healthy,
        EndpointHealth::Unhealthy => HealthStatus::Unhealthy,
        EndpointHealth::Draining => HealthStatus::Draining,
    };
    msg!(LbEndpoint {
        host_identifier: Some(HostIdentifier::Endpoint(msg!(Endpoint {
            address: Some(socket_address(&ep.address, ep.port)),
            // The peer's Envoy checks its own backends.
            health_check_config: ep.tunnel.then(|| msg!(HealthCheckConfig {
                disable_active_health_check: true
            })),
        }))),
        health_status: health as i32,
        load_balancing_weight: Some(msg!(UInt32Value {
            value: ep.weight.max(1)
        })),
        metadata: ep.tunnel.then(|| msg!(Metadata {
            filter_metadata: [("envoy.transport_socket_match".to_owned(), tunnel_mark())]
                .into_iter()
                .collect(),
        })),
    })
}

#[cfg(test)]
mod tests {
    use super::*;
    use envoy_types::pb::envoy::extensions::transport_sockets::tls::v3::UpstreamTlsContext;
    use prost::Message;

    fn tls_of(svc: &ir::Service) -> Option<UpstreamTlsContext> {
        let ts = cluster(svc).transport_socket?;
        let Some(transport_socket::ConfigType::TypedConfig(any)) = ts.config_type else {
            panic!("typed config expected")
        };
        Some(UpstreamTlsContext::decode(any.value.as_slice()).unwrap())
    }

    #[test]
    fn upstream_tls_verified_or_not() {
        let mut svc = ir::Service {
            name: "s".into(),
            ..Default::default()
        };
        assert!(tls_of(&svc).is_none(), "plain HTTP by default");

        svc.upstream_tls = Some(ir::UpstreamTls {
            sni: "nas.lan".into(),
            insecure: false,
        });
        let t = tls_of(&svc).unwrap();
        assert_eq!(t.sni, "nas.lan");
        let common = t.common_tls_context.unwrap();
        let Some(ValidationContextType::ValidationContext(v)) = common.validation_context_type
        else {
            panic!("verified")
        };
        assert_eq!(v.match_typed_subject_alt_names.len(), 1);
        assert!(common.alpn_protocols.is_empty());

        svc.upstream_tls = Some(ir::UpstreamTls {
            sni: String::new(),
            insecure: true,
        });
        svc.protocol = UpstreamProtocol::Grpc as i32;
        let common = tls_of(&svc).unwrap().common_tls_context.unwrap();
        assert!(
            common.validation_context_type.is_none(),
            "insecure: no check"
        );
        assert_eq!(common.alpn_protocols, ["h2"]);
    }
}
