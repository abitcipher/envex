//! The link for remote servers: the same services as the local ADS port
//! (ADS, telemetry, basic-auth checks), behind mutual TLS.
//!
//! The TLS material and the allowed servers come in the IR
//! (`Snapshot.remote`), so they are applied, persisted and revoked like any
//! other config. A client must present a certificate signed by envex's CA
//! *and* listed (by fingerprint) for a server; its Envoy must then call
//! itself that server (node.cluster), so it only ever gets that server's
//! view. Revoking a server ends its ADS stream at once.

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use envoy_types::pb::envoy::service::accesslog::v3::access_log_service_server::AccessLogServiceServer;
use envoy_types::pb::envoy::service::auth::v3::authorization_server::AuthorizationServer;
use envoy_types::pb::envoy::service::discovery::v3::aggregated_discovery_service_server::AggregatedDiscoveryServiceServer;
use envoy_types::pb::envoy::service::metrics::v3::metrics_service_server::MetricsServiceServer;
use sha2::{Digest, Sha256};
use tonic::service::interceptor::InterceptedService;
use tonic::transport::{Certificate, Identity, Server, ServerTlsConfig};
use tonic::{Request, Status};

use crate::{authz, ir, telemetry, xds};

/// Agents report their server's containers (the server is the certificate's).
#[derive(Debug, Clone)]
pub struct AgentService {
    hub: Arc<xds::Hub>,
}

#[tonic::async_trait]
impl ir::agent_server::Agent for AgentService {
    async fn report(
        &self,
        request: Request<ir::AgentReport>,
    ) -> Result<tonic::Response<ir::AgentReportAck>, Status> {
        let who = request
            .extensions()
            .get::<RemoteServer>()
            .cloned()
            .ok_or_else(|| Status::unauthenticated("remote port only"))?;
        let mut report = request.into_inner();
        if report.containers.len() > 2000 {
            return Err(Status::invalid_argument("too many containers"));
        }
        report.server = who.name;
        self.hub.agent_report(report);
        Ok(tonic::Response::new(ir::AgentReportAck {}))
    }
}

/// Who is on the other end of a remote connection.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RemoteServer {
    pub name: String,
    pub fingerprint: String,
}

/// Hex SHA-256 of a certificate's DER bytes.
pub fn fingerprint(der: &[u8]) -> String {
    use std::fmt::Write as _;
    Sha256::digest(der)
        .iter()
        .fold(String::with_capacity(64), |mut hex, b| {
            // Writing to a String cannot fail.
            let _ = write!(hex, "{b:02x}");
            hex
        })
}

/// The server a certificate fingerprint belongs to, if it is allowed now.
pub fn server_for(remote: Option<&ir::RemoteAccess>, fingerprint: &str) -> Option<String> {
    remote?
        .servers
        .iter()
        .find(|s| s.cert_sha256.eq_ignore_ascii_case(fingerprint))
        .map(|s| s.name.clone())
}

/// Still allowed (not revoked) under the current snapshot?
pub fn allowed(hub: &xds::Hub, who: &RemoteServer) -> bool {
    let snap = hub.current();
    server_for(
        snap.as_ref().and_then(|s| s.ir.remote.as_ref()),
        &who.fingerprint,
    )
    .as_deref()
        == Some(who.name.as_str())
}

fn identify(hub: &xds::Hub, req: &Request<()>) -> Result<RemoteServer, Status> {
    let certs = req
        .peer_certs()
        .ok_or_else(|| Status::unauthenticated("a client certificate is required"))?;
    let cert = certs
        .first()
        .ok_or_else(|| Status::unauthenticated("a client certificate is required"))?;
    let fingerprint = fingerprint(cert.as_ref());
    let snap = hub.current();
    let name = server_for(
        snap.as_ref().and_then(|s| s.ir.remote.as_ref()),
        &fingerprint,
    )
    .ok_or_else(|| {
        Status::permission_denied("this server's certificate is not (or no longer) allowed")
    })?;
    Ok(RemoteServer { name, fingerprint })
}

type Material = (String, String, String);

fn material(snap: Option<&xds::Snapshot>) -> Option<Material> {
    let r = snap?.ir.remote.as_ref()?;
    (!r.ca_pem.is_empty() && !r.server_cert_pem.is_empty() && !r.server_key_pem.is_empty()).then(
        || {
            (
                r.ca_pem.clone(),
                r.server_cert_pem.clone(),
                r.server_key_pem.clone(),
            )
        },
    )
}

/// Runs the remote listener while the snapshot carries TLS material, and
/// restarts it when the material changes (a new server certificate).
pub async fn run(hub: Arc<xds::Hub>, traffic: Arc<telemetry::Telemetry>, addr: SocketAddr) {
    let mut snapshots = hub.subscribe_snapshots();
    let mut current: Option<Material> = None;
    let mut task: Option<tokio::task::JoinHandle<()>> = None;
    loop {
        let wanted = material(snapshots.borrow_and_update().as_deref());
        if wanted != current {
            if let Some(t) = task.take() {
                t.abort();
            }
            current = wanted.clone();
            if let Some((ca, cert, key)) = wanted {
                tracing::info!(%addr, "remote link (mutual TLS) listening");
                task = Some(tokio::spawn(serve(
                    hub.clone(),
                    traffic.clone(),
                    addr,
                    ca,
                    cert,
                    key,
                )));
            } else {
                tracing::info!("remote link off (no remote access configured)");
            }
        }
        tokio::select! {
            changed = snapshots.changed() => if changed.is_err() { break },
            () = hub.shutting_down() => break,
        }
    }
    if let Some(t) = task {
        t.abort();
    }
}

async fn serve(
    hub: Arc<xds::Hub>,
    traffic: Arc<telemetry::Telemetry>,
    addr: SocketAddr,
    ca: String,
    cert: String,
    key: String,
) {
    let tls = ServerTlsConfig::new()
        .identity(Identity::from_pem(cert, key))
        .client_ca_root(Certificate::from_pem(ca));
    let check = {
        let hub = hub.clone();
        move |mut req: Request<()>| {
            let who = identify(&hub, &req)?;
            req.extensions_mut().insert(who);
            Ok(req)
        }
    };
    let builder = match Server::builder().tls_config(tls) {
        Ok(b) => b,
        Err(e) => {
            tracing::error!(error = %e, "remote link: bad TLS material; not listening");
            return;
        }
    };
    let result = builder
        .http2_keepalive_interval(Some(Duration::from_secs(30)))
        .http2_keepalive_timeout(Some(Duration::from_secs(10)))
        .add_service(InterceptedService::new(
            ir::agent_server::AgentServer::new(AgentService { hub: hub.clone() })
                .max_decoding_message_size(32 << 20),
            check.clone(),
        ))
        .add_service(InterceptedService::new(
            AggregatedDiscoveryServiceServer::new(xds::ads::AdsService::new(hub.clone()))
                .max_decoding_message_size(16 << 20),
            check.clone(),
        ))
        .add_service(InterceptedService::new(
            AccessLogServiceServer::new(telemetry::access_log::AccessLogs::new(traffic))
                .max_decoding_message_size(16 << 20),
            check.clone(),
        ))
        .add_service(InterceptedService::new(
            MetricsServiceServer::new(telemetry::metrics::Metrics::new(hub.clone()))
                .max_decoding_message_size(16 << 20),
            check.clone(),
        ))
        .add_service(AuthorizationServer::with_interceptor(
            authz::AuthzService::new(hub.clone()),
            check,
        ))
        .serve_with_shutdown(addr, hub.shutting_down())
        .await;
    if let Err(e) = result {
        tracing::error!(error = %e, %addr, "remote link stopped");
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn listed_fingerprints_only() {
        let remote = ir::RemoteAccess {
            servers: vec![ir::RemoteServer {
                name: "eu-2".into(),
                cert_sha256: fingerprint(b"cert-a"),
            }],
            ..Default::default()
        };
        assert_eq!(
            server_for(Some(&remote), &fingerprint(b"cert-a")).as_deref(),
            Some("eu-2")
        );
        assert_eq!(server_for(Some(&remote), &fingerprint(b"cert-b")), None);
        assert_eq!(server_for(None, &fingerprint(b"cert-a")), None);
        assert_eq!(fingerprint(b"").len(), 64);
    }
}
