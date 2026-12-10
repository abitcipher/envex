//! `envoy.service.metrics.v3.MetricsService`: Envoy's `metrics_service` stats
//! sink pushes every stat on each flush (about 5 s). We keep the ones the
//! console shows and turn them into one `EnvoyStats` per node.
//!
//! The sink runs with `emit_tags_as_labels`, so names are tag-extracted
//! (`cluster.membership_healthy`) and the cluster is a label. The sink sends
//! no per-endpoint stats (even with `per_endpoint_stats`), so the cluster
//! gauges serve as the signal to read endpoint detail once from the admin API.

use std::collections::BTreeMap;
use std::sync::Arc;

use envoy_types::pb::envoy::service::metrics::v3::{
    StreamMetricsMessage, StreamMetricsResponse, metrics_service_server::MetricsService,
};
use envoy_types::pb::io::prometheus::client::{Metric, MetricFamily};
use tokio_stream::StreamExt;
use tonic::{Request, Response, Status, Streaming};

use crate::ir;
use crate::xds::Hub;

#[derive(Debug, Clone)]
pub struct Metrics {
    hub: Arc<Hub>,
}

impl Metrics {
    pub fn new(hub: Arc<Hub>) -> Self {
        Self { hub }
    }
}

#[tonic::async_trait]
impl MetricsService for Metrics {
    async fn stream_metrics(
        &self,
        request: Request<Streaming<StreamMetricsMessage>>,
    ) -> Result<Response<StreamMetricsResponse>, Status> {
        let mut stream = request.into_inner();
        let mut node_id = String::new();
        while let Some(msg) = stream.next().await {
            let msg = msg?;
            if let Some(n) = msg.identifier.as_ref().and_then(|i| i.node.as_ref()) {
                node_id.clone_from(&n.id);
                tracing::debug!(node = %node_id, "metrics stream opened");
            }
            if tracing::enabled!(tracing::Level::TRACE) {
                for f in &msg.envoy_metrics {
                    for m in &f.metric {
                        let labels: Vec<String> = m
                            .label
                            .iter()
                            .map(|l| format!("{}={}", l.name(), l.value()))
                            .collect();
                        tracing::trace!(node = %node_id, name = f.name(), ?labels, value = value(m), "stat");
                    }
                }
            }
            self.hub.envoy_stats(stats_of(&node_id, &msg.envoy_metrics));
        }
        Ok(Response::new(StreamMetricsResponse::default()))
    }
}

/// The gauges we keep, from one flush.
pub fn stats_of(node_id: &str, families: &[MetricFamily]) -> ir::EnvoyStats {
    let mut out = ir::EnvoyStats {
        node_id: node_id.to_owned(),
        ..Default::default()
    };
    let mut clusters: BTreeMap<String, ir::ClusterStats> = BTreeMap::new();

    for f in families {
        let name = f.name.as_deref().unwrap_or("");
        for m in &f.metric {
            let v = value(m);
            let cluster = || label(m, "cluster_name").unwrap_or_default();
            match name {
                "server.state" => out.live = v == 0.0,
                "server.uptime" => out.uptime_s = as_u64(v),
                "server.memory_allocated" => out.memory_allocated_bytes = as_u64(v),
                "server.total_connections" => out.downstream_cx_active = as_u64(v),
                "cluster.membership_healthy" => {
                    cluster_entry(&mut clusters, cluster()).healthy = as_u32(v);
                }
                "cluster.membership_degraded" => {
                    cluster_entry(&mut clusters, cluster()).degraded = as_u32(v);
                }
                "cluster.membership_total" => {
                    cluster_entry(&mut clusters, cluster()).total = as_u32(v);
                }
                "cluster.membership_change" => {
                    cluster_entry(&mut clusters, cluster()).changes = as_u64(v);
                }
                _ => {}
            }
        }
    }
    // xds_cluster is our own control connection, not an app service.
    out.clusters = clusters
        .into_values()
        .filter(|c| c.name != "xds_cluster")
        .collect();
    out
}

fn cluster_entry(
    clusters: &mut BTreeMap<String, ir::ClusterStats>,
    name: String,
) -> &mut ir::ClusterStats {
    clusters
        .entry(name.clone())
        .or_insert_with(|| ir::ClusterStats {
            name,
            ..Default::default()
        })
}

/// Label by suffix: Envoy names them `envoy.cluster_name` and so on.
fn label(m: &Metric, suffix: &str) -> Option<String> {
    m.label
        .iter()
        .find(|l| l.name.as_deref().is_some_and(|n| n.ends_with(suffix)))
        .and_then(|l| l.value.clone())
}

fn value(m: &Metric) -> f64 {
    m.gauge
        .as_ref()
        .and_then(|g| g.value)
        .or_else(|| m.counter.as_ref().and_then(|c| c.value))
        .unwrap_or(0.0)
}

#[allow(clippy::cast_possible_truncation, clippy::cast_sign_loss)]
fn as_u64(v: f64) -> u64 {
    v.max(0.0) as u64
}

fn as_u32(v: f64) -> u32 {
    u32::try_from(as_u64(v)).unwrap_or(u32::MAX)
}

#[cfg(test)]
mod tests {
    use super::*;
    use envoy_types::pb::io::prometheus::client::{Gauge, LabelPair};

    fn gauge(name: &str, labels: &[(&str, &str)], v: f64) -> MetricFamily {
        msg!(MetricFamily {
            name: Some(name.into()),
            metric: vec![msg!(Metric {
                label: labels
                    .iter()
                    .map(|(k, v)| msg!(LabelPair {
                        name: Some((*k).into()),
                        value: Some((*v).into())
                    }))
                    .collect(),
                gauge: Some(msg!(Gauge { value: Some(v) })),
            })],
        })
    }

    #[test]
    fn keeps_server_and_cluster_stats() {
        let c = ("envoy.cluster_name", "app");
        let fams = vec![
            gauge("server.state", &[], 0.0),
            gauge("server.uptime", &[], 120.0),
            gauge("server.total_connections", &[], 3.0),
            gauge("cluster.membership_healthy", &[c], 1.0),
            gauge("cluster.membership_total", &[c], 2.0),
            gauge("cluster.membership_degraded", &[c], 1.0),
            gauge("cluster.membership_change", &[c], 7.0),
            gauge(
                "cluster.membership_total",
                &[("envoy.cluster_name", "xds_cluster")],
                1.0,
            ),
            gauge("http.downstream_rq_total", &[], 99.0),
        ];
        let s = stats_of("edge-1", &fams);
        assert!(s.live);
        assert_eq!((s.uptime_s, s.downstream_cx_active), (120, 3));
        assert_eq!(s.clusters.len(), 1, "xds_cluster is left out");
        let app = &s.clusters[0];
        assert_eq!(
            (
                app.name.as_str(),
                app.healthy,
                app.degraded,
                app.total,
                app.changes
            ),
            ("app", 1, 1, 2, 7)
        );
    }

    #[test]
    fn not_live_while_initializing() {
        assert!(!stats_of("n", &[gauge("server.state", &[], 3.0)]).live);
    }
}
