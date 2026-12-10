//! envex-xds: serves ADS to Envoy and the envex control API to the Elixir
//! control plane.
//!
//! Usage:
//!   envex-xds                    run the servers (see env vars below)
//!   envex-xds render <ir.json>   print the Envoy resources for an IR file
//!   envex-xds agent              a remote server's agent (see `agent`)
//!   envex-xds hash-password      read a password on stdin, print an argon2id
//!                                hash for `edge.basicauth.users.<user>`
//!
//! Env: ENVEX_ADS_ADDR (0.0.0.0:18000), ENVEX_CONTROL_ADDR (127.0.0.1:18001),
//!      RUST_LOG (info), ENVEX_LOG_FORMAT (text|json),
//!      ENVEX_REMOTE_ADDR (0.0.0.0:18443, mutual TLS for remote servers),
//!      ENVEX_STATE_DIR (where the last applied snapshot is kept; unset = nowhere).

use std::net::SocketAddr;
use std::sync::Arc;
use std::time::Duration;

use anyhow::Context;
use envex_xds::ir::control_plane_server::ControlPlaneServer;
use envex_xds::{authz, control::ControlService, ir, render, telemetry, translate, xds};
use envoy_types::pb::envoy::service::accesslog::v3::access_log_service_server::AccessLogServiceServer;
use envoy_types::pb::envoy::service::auth::v3::authorization_server::AuthorizationServer;
use envoy_types::pb::envoy::service::discovery::v3::aggregated_discovery_service_server::AggregatedDiscoveryServiceServer;
use envoy_types::pb::envoy::service::metrics::v3::metrics_service_server::MetricsServiceServer;
use tonic::transport::Server;
use tracing_subscriber::EnvFilter;

const SHUTDOWN_GRACE: Duration = Duration::from_millis(500);

#[tokio::main]
async fn main() -> anyhow::Result<()> {
    let args: Vec<String> = std::env::args().collect();
    match args.get(1).map(String::as_str) {
        Some("render") => render_file(args.get(2).context("usage: envex-xds render <ir.json>")?),
        Some("hash-password") => hash_password(),
        Some("agent") => {
            init_tracing();
            envex_xds::agent::run().await
        }
        _ => {
            init_tracing();
            serve().await
        }
    }
}

/// Runs ADS (with telemetry and ext_authz), the control API and the remote
/// listener until a shutdown signal.
async fn serve() -> anyhow::Result<()> {
    let ads_addr = addr("ENVEX_ADS_ADDR", "0.0.0.0:18000")?;
    let control_addr = addr("ENVEX_CONTROL_ADDR", "127.0.0.1:18001")?;
    let remote_addr = addr("ENVEX_REMOTE_ADDR", "0.0.0.0:18443")?;

    let hub = Arc::new(xds::Hub::new());
    restore_saved_snapshot(&hub);
    tracing::info!(instance = hub.instance_id(), %ads_addr, %control_addr, "envex-xds starting (warm-up gate closed until first ApplySnapshot)");

    // Envoy pushes its access logs and stats over the same port as ADS.
    let traffic = Arc::new(telemetry::Telemetry::new());
    let ticker = tokio::spawn(telemetry::run_ticker(
        traffic.clone(),
        hub.clone(),
        Duration::from_secs(1),
    ));

    // Remote servers (mutual TLS); listens once the IR carries remote access.
    let remote = tokio::spawn(envex_xds::remote::run(
        hub.clone(),
        traffic.clone(),
        remote_addr,
    ));

    let ads = Server::builder()
        .http2_keepalive_interval(Some(Duration::from_secs(30)))
        .http2_keepalive_timeout(Some(Duration::from_secs(10)))
        .add_service(
            AggregatedDiscoveryServiceServer::new(xds::ads::AdsService::new(hub.clone()))
                .max_decoding_message_size(16 << 20),
        )
        .add_service(
            AccessLogServiceServer::new(telemetry::access_log::AccessLogs::new(traffic))
                .max_decoding_message_size(16 << 20),
        )
        .add_service(
            MetricsServiceServer::new(telemetry::metrics::Metrics::new(hub.clone()))
                .max_decoding_message_size(16 << 20),
        )
        // Basic auth checks from Envoy's ext_authz filter.
        .add_service(AuthorizationServer::new(authz::AuthzService::new(
            hub.clone(),
        )))
        .serve_with_shutdown(ads_addr, hub.shutting_down());

    let (health, health_service) = tonic_health::server::health_reporter();
    health
        .set_serving::<ControlPlaneServer<ControlService>>()
        .await;
    let reflection = tonic_reflection::server::Builder::configure()
        .register_encoded_file_descriptor_set(ir::FILE_DESCRIPTOR_SET)
        .build_v1()?;
    let control = Server::builder()
        .add_service(health_service)
        .add_service(reflection)
        .add_service(
            ControlPlaneServer::new(ControlService::new(hub.clone()))
                .max_decoding_message_size(64 << 20),
        )
        .serve_with_shutdown(control_addr, hub.shutting_down());

    let signal = {
        let hub = hub.clone();
        async move {
            shutdown_signal().await;
            hub.shutdown();
            Ok::<(), tonic::transport::Error>(())
        }
    };
    // Envoy's telemetry streams (access logs, metrics) never end by
    // themselves, so a graceful stop would wait for them until Docker kills
    // the process (10s, during which basic-auth routes can't be checked).
    // Give open streams a short grace period, then stop anyway.
    let grace = {
        let hub = hub.clone();
        async move {
            hub.shutting_down().await;
            tokio::time::sleep(SHUTDOWN_GRACE).await;
            tracing::info!(grace = ?SHUTDOWN_GRACE, "streams still open after the grace period; stopping");
        }
    };
    tokio::select! {
        result = async { tokio::try_join!(ads, control, signal) } => { result?; }
        () = grace => {}
    }
    ticker.abort();
    remote.abort();
    tracing::info!("envex-xds stopped");
    Ok(())
}

/// The last applied config, so Envoys are served before the control plane is back.
fn restore_saved_snapshot(hub: &xds::Hub) {
    let Some(saved) = envex_xds::state::dir().and_then(|d| envex_xds::state::load(&d)) else {
        return;
    };
    let generation = saved.generation;
    match xds::Snapshot::build(saved) {
        Ok(s) => {
            hub.publish(s);
            tracing::info!(
                generation,
                "serving the saved snapshot until the control plane applies one"
            );
        }
        Err(e) => tracing::warn!(%e, "saved snapshot no longer valid; ignored"),
    }
}

/// A listen address from the environment, or its default.
fn addr(key: &str, default: &str) -> anyhow::Result<SocketAddr> {
    env_or(key, default)
        .parse()
        .with_context(|| format!("{key}: not a socket address"))
}

fn render_file(path: &str) -> anyhow::Result<()> {
    let json = std::fs::read_to_string(path).with_context(|| format!("read {path}"))?;
    let snapshot = ir::snapshot_from_json(&json)?;
    let resources = translate::translate(&snapshot)?;
    let snap = xds::Snapshot::new(snapshot, resources);
    println!(
        "{}",
        serde_json::to_string_pretty(&render::snapshot_to_json(&snap)?)?
    );
    Ok(())
}

/// The password comes on stdin (one line), never as an argument, so it
/// doesn't end up in shell history or `ps`.
fn hash_password() -> anyhow::Result<()> {
    let mut line = String::new();
    std::io::stdin()
        .read_line(&mut line)
        .context("read password")?;
    let password = line.trim_end_matches(['\r', '\n']);
    anyhow::ensure!(!password.is_empty(), "empty password");
    anyhow::ensure!(password.len() >= 8, "use at least 8 characters");
    println!("{}", authz::hash_password(password)?);
    Ok(())
}

fn init_tracing() {
    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    let builder = tracing_subscriber::fmt()
        .with_env_filter(filter)
        .with_target(false);
    if std::env::var("ENVEX_LOG_FORMAT").as_deref() == Ok("json") {
        builder.json().init();
    } else {
        builder.init();
    }
}

fn env_or(key: &str, default: &str) -> String {
    std::env::var(key).unwrap_or_else(|_| default.to_owned())
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };
    #[cfg(unix)]
    let term = async {
        if let Ok(mut s) = tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate())
        {
            s.recv().await;
        }
    };
    #[cfg(not(unix))]
    let term = std::future::pending::<()>();
    tokio::select! { () = ctrl_c => {}, () = term => {} }
    tracing::info!("shutdown signal received");
}
