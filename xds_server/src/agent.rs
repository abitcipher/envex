//! `envex-xds agent`: runs on a remote server, next to its Envoy. Reads that
//! server's running containers from Docker (through a read-only socket
//! proxy) and reports them to envex over the remote server's mutual-TLS
//! link, whenever they change and every 30 s.
//!
//! Only what routing needs is sent (id, name, created, image, labels,
//! exposed ports, health, network addresses): never environment variables.
//!
//! Env: ENVEX_AGENT_DOCKER (socket-proxy:2375), ENVEX_AGENT_URL
//! (https://<envex host>:18443), ENVEX_AGENT_TLS_DIR (/etc/envex/remote:
//! tls.crt, tls.key, ca.crt), ENVEX_AGENT_INTERVAL_MS (2000),
//! ENVEX_AGENT_WASM_DIR (/etc/envex/wasm: the Wasm modules it reports).

use std::time::{Duration, Instant};

use anyhow::{Context, bail};
use serde_json::{Map, Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tonic::transport::{Certificate, Channel, ClientTlsConfig, Identity};

use crate::ir;

const HEARTBEAT: Duration = Duration::from_secs(30);

pub async fn run() -> anyhow::Result<()> {
    let docker = env_or("ENVEX_AGENT_DOCKER", "socket-proxy:2375");
    let url =
        std::env::var("ENVEX_AGENT_URL").context("ENVEX_AGENT_URL (https://host:port of envex)")?;
    let dir = env_or("ENVEX_AGENT_TLS_DIR", "/etc/envex/remote");
    let wasm_dir = env_or("ENVEX_AGENT_WASM_DIR", "/etc/envex/wasm");
    let every = Duration::from_millis(
        env_or("ENVEX_AGENT_INTERVAL_MS", "2000")
            .parse()
            .unwrap_or(2000),
    );
    let read = |f: &str| {
        std::fs::read_to_string(format!("{dir}/{f}")).with_context(|| format!("{dir}/{f}"))
    };
    let tls = ClientTlsConfig::new()
        .domain_name(tls_host(&url))
        .ca_certificate(Certificate::from_pem(read("ca.crt")?))
        .identity(Identity::from_pem(read("tls.crt")?, read("tls.key")?));
    let channel = Channel::from_shared(url.clone())?
        .tls_config(tls)?
        .connect_timeout(Duration::from_secs(5))
        .timeout(Duration::from_secs(20))
        .connect_lazy();
    let mut client = ir::agent_client::AgentClient::new(channel);
    tracing::info!(%url, %docker, "envex agent started");

    let mut last: Option<Inventory> = None;
    // `None` until the first report: never `Instant::now() - HEARTBEAT`,
    // which panics while the monotonic clock is younger than that (it
    // starts at boot on Linux).
    let mut last_sent: Option<Instant> = None;
    loop {
        match containers(&docker).await {
            Ok(containers) => {
                let now = Inventory {
                    containers,
                    wasm_modules: wasm_modules(&wasm_dir),
                };
                let changed = last.as_ref() != Some(&now);
                if due(changed, last_sent.map(|t| t.elapsed())) {
                    match client.report(now.to_report()).await {
                        Ok(_) => {
                            if changed {
                                tracing::info!(
                                    containers = now.containers.len(),
                                    wasm_modules = now.wasm_modules.len(),
                                    "reported"
                                );
                            }
                            last = Some(now);
                            last_sent = Some(Instant::now());
                        }
                        Err(e) => {
                            tracing::warn!(code = ?e.code(), message = e.message(), "report failed; retrying");
                        }
                    }
                }
            }
            Err(e) => tracing::warn!(error = %e, "docker unreachable; retrying"),
        }
        tokio::time::sleep(every).await;
    }
}

/// What this server has that routing needs, each list sorted.
#[derive(Debug, PartialEq, Eq)]
struct Inventory {
    /// Reduced inspect documents (see [`reduce`]), as JSON.
    containers: Vec<String>,
    /// Wasm module file names.
    wasm_modules: Vec<String>,
}

impl Inventory {
    fn to_report(&self) -> ir::AgentReport {
        ir::AgentReport {
            containers: self.containers.clone(),
            wasm_modules: self.wasm_modules.clone(),
            agent_version: env!("CARGO_PKG_VERSION").into(),
            ..Default::default()
        }
    }
}

/// Whether to report now: on a change, before the first report, and then at
/// least every [`HEARTBEAT`].
fn due(changed: bool, since_last_report: Option<Duration>) -> bool {
    changed || since_last_report.is_none_or(|d| d >= HEARTBEAT)
}

/// The host name the server certificate must carry: `https://host:port/…` → `host`.
fn tls_host(url: &str) -> &str {
    url.trim_start_matches("https://")
        .split([':', '/'])
        .next()
        .unwrap_or_default()
}

/// The Wasm modules this server has (file names), sorted.
#[expect(
    clippy::case_sensitive_file_extension_comparisons,
    reason = "module names are matched exactly, as the validator requires and Envoy loads them"
)]
fn wasm_modules(dir: &str) -> Vec<String> {
    let mut out: Vec<String> = std::fs::read_dir(dir)
        .into_iter()
        .flatten()
        .flatten()
        .filter_map(|e| e.file_name().into_string().ok())
        .filter(|n| n.ends_with(".wasm"))
        .collect();
    out.sort();
    out
}

/// Running containers, as reduced inspect documents, sorted by id.
async fn containers(docker: &str) -> anyhow::Result<Vec<String>> {
    let body = http_get(docker, "/containers/json").await?;
    let list: Vec<Value> = serde_json::from_slice(&body).context("docker: container list")?;
    let mut out: Vec<String> = list.iter().map(reduce).map(|v| v.to_string()).collect();
    out.sort();
    Ok(out)
}

/// One entry of `GET /containers/json` → the parts of an inspect document
/// that envex's Docker mapper reads.
pub fn reduce(c: &Value) -> Value {
    let name = c["Names"]
        .get(0)
        .and_then(Value::as_str)
        .unwrap_or_default();
    let status = c["Status"].as_str().unwrap_or_default();
    let health = if status.contains("(healthy)") {
        "healthy"
    } else if status.contains("(unhealthy)") {
        "unhealthy"
    } else if status.contains("(health: starting)") {
        "starting"
    } else {
        ""
    };
    let mut exposed = Map::new();
    for p in c["Ports"].as_array().into_iter().flatten() {
        if let (Some(port), Some(kind)) = (p["PrivatePort"].as_u64(), p["Type"].as_str()) {
            exposed.insert(format!("{port}/{kind}"), json!({}));
        }
    }
    let mut networks = Map::new();
    if let Some(nets) = c["NetworkSettings"]["Networks"].as_object() {
        for (n, v) in nets {
            networks.insert(n.clone(), json!({ "IPAddress": v["IPAddress"] }));
        }
    }
    let mut state = json!({ "Running": c["State"] == "running" });
    if !health.is_empty() {
        state["Health"] = json!({ "Status": health });
    }
    json!({
        "Id": c["Id"],
        "Name": name,
        "Created": c["Created"],
        "Config": { "Labels": c["Labels"], "Image": c["Image"], "ExposedPorts": exposed },
        "State": state,
        "NetworkSettings": { "Networks": networks },
    })
}

/// HTTP/1.0 GET (no chunking, the server closes): enough for Docker's API.
async fn http_get(addr: &str, path: &str) -> anyhow::Result<Vec<u8>> {
    let mut s = tokio::time::timeout(Duration::from_secs(5), tokio::net::TcpStream::connect(addr))
        .await
        .context("docker: connect timeout")??;
    s.write_all(format!("GET {path} HTTP/1.0\r\nHost: docker\r\n\r\n").as_bytes())
        .await?;
    let mut buf = Vec::new();
    tokio::time::timeout(Duration::from_secs(10), s.read_to_end(&mut buf))
        .await
        .context("docker: read timeout")??;
    let split = buf
        .windows(4)
        .position(|w| w == b"\r\n\r\n")
        .context("docker: bad response")?;
    let head = String::from_utf8_lossy(&buf[..split]);
    let status = head.split_whitespace().nth(1).unwrap_or_default();
    if status != "200" {
        bail!("docker: {path} answered {status}");
    }
    Ok(buf.split_off(split + 4))
}

fn env_or(key: &str, default: &str) -> String {
    std::env::var(key).unwrap_or_else(|_| default.to_owned())
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reduces_a_list_entry_without_env() {
        let c = json!({
            "Id": "abc", "Names": ["/shop-web-1"], "Image": "nginx", "Created": 1_765_000_000,
            "Labels": {"edge.enable": "true"}, "State": "running", "Status": "Up 2 minutes (healthy)",
            "Ports": [{"PrivatePort": 80, "Type": "tcp"}],
            "NetworkSettings": {"Networks": {"envex_edge": {"IPAddress": "172.20.0.5", "MacAddress": "x"}}},
            "Env": ["SECRET=1"]
        });
        let r = reduce(&c);
        assert_eq!(r["Name"], "/shop-web-1");
        assert_eq!(r["State"]["Health"]["Status"], "healthy");
        assert_eq!(r["Config"]["ExposedPorts"], json!({"80/tcp": {}}));
        assert_eq!(
            r["NetworkSettings"]["Networks"]["envex_edge"],
            json!({"IPAddress": "172.20.0.5"})
        );
        assert!(!r.to_string().contains("SECRET"));
    }

    #[test]
    fn reports_on_change_first_time_and_heartbeat() {
        assert!(due(false, None), "first report");
        assert!(due(true, Some(Duration::from_secs(1))), "a change");
        assert!(!due(false, Some(Duration::from_secs(1))), "nothing new yet");
        assert!(due(false, Some(HEARTBEAT)), "heartbeat");
    }

    #[test]
    fn tls_host_is_the_bare_host_name() {
        assert_eq!(
            tls_host("https://envex.example.com:18443"),
            "envex.example.com"
        );
        assert_eq!(tls_host("https://envex.example.com/x"), "envex.example.com");
        assert_eq!(tls_host("envex.example.com"), "envex.example.com");
    }
}
