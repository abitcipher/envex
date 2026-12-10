//! `envoy.service.accesslog.v3.AccessLogService`: Envoy streams one message
//! per buffer flush (about 1 s), each with many HTTP log entries.

use std::sync::Arc;

use envoy_types::pb::envoy::config::core::v3::{Address, RequestMethod, address};
use envoy_types::pb::envoy::data::accesslog::v3::{
    HttpAccessLogEntry, ResponseFlags, http_access_log_entry::HttpVersion,
};
use envoy_types::pb::envoy::service::accesslog::v3::{
    StreamAccessLogsMessage, StreamAccessLogsResponse, access_log_service_server::AccessLogService,
    stream_access_logs_message::LogEntries,
};
use tokio_stream::StreamExt;
use tonic::{Request, Response, Status, Streaming};

use super::{Telemetry, window};
use crate::translate::IDEMPOTENT_SUFFIX;

#[derive(Debug, Clone)]
pub struct AccessLogs {
    telemetry: Arc<Telemetry>,
}

impl AccessLogs {
    pub fn new(telemetry: Arc<Telemetry>) -> Self {
        Self { telemetry }
    }
}

#[tonic::async_trait]
impl AccessLogService for AccessLogs {
    async fn stream_access_logs(
        &self,
        request: Request<Streaming<StreamAccessLogsMessage>>,
    ) -> Result<Response<StreamAccessLogsResponse>, Status> {
        let mut stream = request.into_inner();
        // The identifier (with the node) comes in the first message only.
        let mut node_id = String::new();
        while let Some(msg) = stream.next().await {
            let msg = msg?;
            if let Some(n) = msg.identifier.as_ref().and_then(|i| i.node.as_ref()) {
                node_id.clone_from(&n.id);
                tracing::debug!(node = %node_id, "access log stream opened");
            }
            if let Some(LogEntries::HttpLogs(logs)) = msg.log_entries {
                self.telemetry
                    .record(logs.log_entry.iter().map(|e| request_of(&node_id, e)));
            }
        }
        Ok(Response::new(StreamAccessLogsResponse::default()))
    }
}

/// Envoy's access log entry → our request record.
pub fn request_of(node_id: &str, e: &HttpAccessLogEntry) -> window::Request {
    let c = e.common_properties.clone().unwrap_or_default();
    let req = e.request.clone().unwrap_or_default();
    let resp = e.response.clone().unwrap_or_default();
    let at_unix_ms = c
        .start_time
        .map_or(0, |t| t.seconds * 1000 + i64::from(t.nanos) / 1_000_000);
    let duration = c.duration.or(c.time_to_last_downstream_tx_byte);
    let duration_ms = duration.map_or(0, |d| {
        let ms = d.seconds * 1000 + i64::from(d.nanos) / 1_000_000;
        u32::try_from(ms.max(0)).unwrap_or(u32::MAX)
    });
    window::Request {
        at_unix_ms,
        node_id: node_id.to_owned(),
        // The idempotent twin is the same route to the console.
        route: c
            .route_name
            .strip_suffix(IDEMPOTENT_SUFFIX)
            .unwrap_or(&c.route_name)
            .to_owned(),
        service: c.upstream_cluster.clone(),
        method: RequestMethod::try_from(req.request_method)
            .map(|m| m.as_str_name().to_owned())
            .unwrap_or_default()
            .replace("METHOD_UNSPECIFIED", ""),
        authority: truncate(&req.authority, 255),
        path: truncate(req.path.split('?').next().unwrap_or(""), 512),
        status: resp.response_code.map_or(0, |c| c.value),
        duration_ms,
        client: host_of(c.downstream_remote_address.as_ref(), false),
        upstream: host_of(c.upstream_remote_address.as_ref(), true),
        flags: c.response_flags.as_ref().map(flags).unwrap_or_default(),
        protocol: protocol(e.protocol_version).into(),
        bytes_received: req.request_headers_bytes + req.request_body_bytes,
        bytes_sent: resp.response_headers_bytes + resp.response_body_bytes,
    }
}

fn truncate(s: &str, max: usize) -> String {
    if s.len() <= max {
        return s.to_owned();
    }
    let mut end = max;
    while !s.is_char_boundary(end) {
        end -= 1;
    }
    format!("{}…", &s[..end])
}

fn host_of(a: Option<&Address>, with_port: bool) -> String {
    match a.and_then(|a| a.address.as_ref()) {
        Some(address::Address::SocketAddress(s)) => {
            let port = match s.port_specifier {
                Some(envoy_types::pb::envoy::config::core::v3::socket_address::PortSpecifier::PortValue(p)) => p,
                _ => 0,
            };
            if with_port && port != 0 {
                if s.address.contains(':') {
                    format!("[{}]:{port}", s.address)
                } else {
                    format!("{}:{port}", s.address)
                }
            } else {
                s.address.clone()
            }
        }
        _ => String::new(),
    }
}

fn protocol(v: i32) -> &'static str {
    match HttpVersion::try_from(v) {
        Ok(HttpVersion::Http10) => "HTTP/1.0",
        Ok(HttpVersion::Http11) => "HTTP/1.1",
        Ok(HttpVersion::Http2) => "HTTP/2",
        Ok(HttpVersion::Http3) => "HTTP/3",
        _ => "",
    }
}

/// Envoy's short response flag codes, as in its text access log.
pub fn flags(f: &ResponseFlags) -> String {
    let all = [
        (f.failed_local_healthcheck, "LH"),
        (f.no_healthy_upstream, "UH"),
        (f.upstream_request_timeout, "UT"),
        (f.local_reset, "LR"),
        (f.upstream_remote_reset, "UR"),
        (f.upstream_connection_failure, "UF"),
        (f.upstream_connection_termination, "UC"),
        (f.upstream_overflow, "UO"),
        (f.no_route_found, "NR"),
        (f.delay_injected, "DI"),
        (f.fault_injected, "FI"),
        (f.rate_limited, "RL"),
        (f.unauthorized_details.is_some(), "UAEX"),
        (f.rate_limit_service_error, "RLSE"),
        (f.downstream_connection_termination, "DC"),
        (f.upstream_retry_limit_exceeded, "URX"),
        (f.stream_idle_timeout, "SI"),
        (f.invalid_envoy_request_headers, "IH"),
        (f.downstream_protocol_error, "DPE"),
        (f.upstream_max_stream_duration_reached, "UMSDR"),
        (f.response_from_cache_filter, "RFCF"),
        (f.no_filter_config_found, "NFCF"),
        (f.duration_timeout, "DT"),
        (f.upstream_protocol_error, "UPE"),
        (f.no_cluster_found, "NC"),
        (f.overload_manager, "OM"),
        (f.dns_resolution_failure, "DF"),
        (f.downstream_remote_reset, "DR"),
    ];
    all.iter()
        .filter(|(on, _)| *on)
        .map(|(_, code)| *code)
        .collect::<Vec<_>>()
        .join(",")
}

#[cfg(test)]
mod tests {
    use super::*;
    use envoy_types::pb::envoy::config::core::v3::SocketAddress;
    use envoy_types::pb::envoy::config::core::v3::socket_address::PortSpecifier;
    use envoy_types::pb::envoy::data::accesslog::v3::{
        AccessLogCommon, HttpRequestProperties, HttpResponseProperties,
    };
    use envoy_types::pb::google::protobuf::{Duration, Timestamp, UInt32Value};

    fn addr(ip: &str, port: u32) -> Address {
        msg!(Address {
            address: Some(address::Address::SocketAddress(msg!(SocketAddress {
                address: ip.into(),
                port_specifier: Some(PortSpecifier::PortValue(port)),
            }))),
        })
    }

    #[test]
    fn converts_an_entry_and_drops_the_query_string() {
        let e = msg!(HttpAccessLogEntry {
            protocol_version: HttpVersion::Http2 as i32,
            common_properties: Some(msg!(AccessLogCommon {
                start_time: Some(msg!(Timestamp {
                    seconds: 10,
                    nanos: 250_000_000
                })),
                duration: Some(msg!(Duration {
                    seconds: 0,
                    nanos: 42_000_000
                })),
                route_name: "app-web/idempotent".into(),
                upstream_cluster: "app".into(),
                downstream_remote_address: Some(addr("203.0.113.7", 51234)),
                upstream_remote_address: Some(addr("172.18.0.5", 80)),
                response_flags: Some(msg!(ResponseFlags {
                    upstream_connection_failure: true,
                    upstream_retry_limit_exceeded: true,
                })),
            })),
            request: Some(msg!(HttpRequestProperties {
                request_method: RequestMethod::Post as i32,
                authority: "app.example.com".into(),
                path: "/login?token=secret".into(),
                request_headers_bytes: 100,
                request_body_bytes: 20,
            })),
            response: Some(msg!(HttpResponseProperties {
                response_code: Some(msg!(UInt32Value { value: 503 })),
                response_body_bytes: 7,
            })),
        });
        let r = request_of("edge-1", &e);
        assert_eq!(r.at_unix_ms, 10_250);
        assert_eq!(r.duration_ms, 42);
        assert_eq!(
            (r.method.as_str(), r.path.as_str(), r.status),
            ("POST", "/login", 503)
        );
        assert_eq!(
            (r.client.as_str(), r.upstream.as_str()),
            ("203.0.113.7", "172.18.0.5:80")
        );
        assert_eq!(
            (r.flags.as_str(), r.protocol.as_str()),
            ("UF,URX", "HTTP/2")
        );
        assert_eq!((r.bytes_received, r.bytes_sent), (120, 7));
        assert_eq!(
            (r.route.as_str(), r.service.as_str(), r.node_id.as_str()),
            ("app-web", "app", "edge-1")
        );
    }

    #[test]
    fn empty_entry_is_safe() {
        let r = request_of("n", &HttpAccessLogEntry::default());
        assert_eq!((r.status, r.duration_ms, r.method.as_str()), (0, 0, ""));
    }

    #[test]
    fn truncates_on_char_boundaries() {
        assert_eq!(truncate("ab€cd", 3), "ab…");
        assert_eq!(truncate("abc", 3), "abc");
    }
}
