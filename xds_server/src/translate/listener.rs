//! Entrypoint → Listener with an HttpConnectionManager that fetches its
//! routes over RDS (via ADS).

use envoy_types::pb::envoy::config::accesslog::v3::{AccessLog, access_log};
use envoy_types::pb::envoy::config::core::v3::{
    Address, ApiVersion, GrpcService, SocketAddress, address,
    grpc_service::{EnvoyGrpc, TargetSpecifier},
    socket_address::{PortSpecifier, Protocol},
};
use envoy_types::pb::envoy::config::listener::v3::{Filter, FilterChain, Listener, filter};
use envoy_types::pb::envoy::extensions::access_loggers::grpc::v3::{
    CommonGrpcAccessLogConfig, HttpGrpcAccessLogConfig,
};
use envoy_types::pb::envoy::extensions::access_loggers::stream::v3::StdoutAccessLog;
use envoy_types::pb::envoy::extensions::filters::network::http_connection_manager::v3::{
    HttpConnectionManager, Rds,
    http_connection_manager::{CodecType, RouteSpecifier, StripPortMode, UpgradeConfig},
};
use envoy_types::pb::google::protobuf::{BoolValue, UInt32Value};
use envoy_types::util::pack_any;

use super::{XDS_CLUSTER, ads_source, millis, route_config_name};
use crate::ir;

pub fn listener(ep: &ir::Entrypoint) -> Listener {
    msg!(Listener {
        name: ep.name.clone(),
        address: Some(bind_address(ep)),
        filter_chains: vec![msg!(FilterChain {
            filters: vec![hcm_filter(ep)],
        })],
    })
}

pub(super) fn hcm_filter(ep: &ir::Entrypoint) -> Filter {
    msg!(Filter {
        name: "envoy.filters.network.http_connection_manager".into(),
        config_type: Some(filter::ConfigType::TypedConfig(pack_any(
            http_connection_manager(ep)
        ))),
    })
}

pub(super) fn http_connection_manager(ep: &ir::Entrypoint) -> HttpConnectionManager {
    msg!(HttpConnectionManager {
        stat_prefix: ep.name.clone(),
        codec_type: CodecType::Auto as i32,
        server_name: "envex".into(),
        // Edge proxy: trust the TCP peer, not client-supplied XFF.
        use_remote_address: Some(msg!(BoolValue { value: true })),
        normalize_path: Some(msg!(BoolValue { value: true })),
        merge_slashes: true,
        // `Host: app.localhost:8080` matches the `app.localhost` virtual host.
        strip_port_mode: Some(StripPortMode::StripAnyHostPort(true)),
        // WebSockets work for every app, as with Traefik (and LiveView needs them).
        upgrade_configs: vec![msg!(UpgradeConfig {
            upgrade_type: "websocket".into()
        })],
        route_specifier: Some(RouteSpecifier::Rds(msg!(Rds {
            config_source: Some(ads_source()),
            route_config_name: route_config_name(&ep.name),
        }))),
        access_log: vec![
            msg!(AccessLog {
                name: "envoy.access_loggers.stdout".into(),
                config_type: Some(access_log::ConfigType::TypedConfig(pack_any(
                    StdoutAccessLog::default()
                ))),
            }),
            grpc_access_log(),
        ],
        http_filters: super::policy::http_filters(),
    })
}

/// Every request is also streamed to xds_server (`telemetry::access_log`),
/// buffered for up to a second. If xds_server is away, Envoy drops the
/// entries; traffic is never held up.
fn grpc_access_log() -> AccessLog {
    msg!(AccessLog {
        name: "envoy.access_loggers.http_grpc".into(),
        config_type: Some(access_log::ConfigType::TypedConfig(pack_any(msg!(
            HttpGrpcAccessLogConfig {
                common_config: Some(msg!(CommonGrpcAccessLogConfig {
                    log_name: "envex".into(),
                    grpc_service: Some(msg!(GrpcService {
                        target_specifier: Some(TargetSpecifier::EnvoyGrpc(msg!(EnvoyGrpc {
                            cluster_name: XDS_CLUSTER.into(),
                        }))),
                    })),
                    transport_api_version: ApiVersion::V3 as i32,
                    buffer_flush_interval: Some(millis(1_000)),
                    buffer_size_bytes: Some(msg!(UInt32Value { value: 64 * 1024 })),
                })),
            }
        )))),
    })
}

pub(super) fn bind_address(ep: &ir::Entrypoint) -> Address {
    let address = if ep.address.is_empty() {
        "0.0.0.0"
    } else {
        ep.address.as_str()
    };
    socket_address(address, ep.port)
}

pub(super) fn socket_address(ip: &str, port: u32) -> Address {
    msg!(Address {
        address: Some(address::Address::SocketAddress(msg!(SocketAddress {
            protocol: Protocol::Tcp as i32,
            address: ip.to_owned(),
            port_specifier: Some(PortSpecifier::PortValue(port)),
        }))),
    })
}
