//! Shared state between the control API and the ADS streams:
//! the current snapshot (watch channel), the event feed (broadcast), and the
//! registry of connected Envoy nodes.

use std::collections::{BTreeMap, HashMap};
use std::sync::{Arc, Mutex};
use std::time::{SystemTime, UNIX_EPOCH};

use tokio::sync::{broadcast, watch};

use super::cache::Snapshot;
use crate::ir::{self, data_plane_event::Event};

pub type SnapshotRx = watch::Receiver<Option<Arc<Snapshot>>>;

#[derive(Debug)]
pub struct Hub {
    instance_id: String,
    snapshot: watch::Sender<Option<Arc<Snapshot>>>,
    events: broadcast::Sender<ir::DataPlaneEvent>,
    nodes: Mutex<HashMap<String, NodeRecord>>,
    /// The last report of each remote server's agent, by server.
    agents: Mutex<BTreeMap<String, ir::AgentReport>>,
    /// Serializes ApplySnapshot calls, so diffs are against the true predecessor.
    pub apply_lock: tokio::sync::Mutex<()>,
    /// Flips to `true` on shutdown. Long-lived streams end when they see it,
    /// so graceful shutdown doesn't wait on them.
    shutdown: watch::Sender<bool>,
}

#[derive(Debug, Clone)]
struct NodeRecord {
    node: ir::Node,
    connected_at_unix_ms: i64,
    types: BTreeMap<String, ir::NodeTypeState>,
}

impl Default for Hub {
    fn default() -> Self {
        Self::new()
    }
}

impl Hub {
    pub fn new() -> Self {
        Self {
            instance_id: uuid::Uuid::new_v4().to_string(),
            snapshot: watch::Sender::new(None),
            events: broadcast::Sender::new(1024),
            nodes: Mutex::new(HashMap::new()),
            agents: Mutex::new(BTreeMap::new()),
            apply_lock: tokio::sync::Mutex::new(()),
            shutdown: watch::Sender::new(false),
        }
    }

    /// Asks every open stream to end (Envoy then reconnects to the next instance).
    pub fn shutdown(&self) {
        self.shutdown.send_replace(true);
    }

    /// Resolves once `shutdown` has been called.
    pub async fn shutting_down(&self) {
        let mut rx = self.shutdown.subscribe();
        // Err means the sender was dropped, which also means we're going away.
        let _ = rx.wait_for(|down| *down).await;
    }

    pub fn instance_id(&self) -> &str {
        &self.instance_id
    }

    // ── snapshots ──────────────────────────────────────────────────────────

    /// `None` until the first ApplySnapshot: the warm-up gate.
    pub fn current(&self) -> Option<Arc<Snapshot>> {
        self.snapshot.borrow().clone()
    }

    pub fn publish(&self, snapshot: Snapshot) {
        self.snapshot.send_replace(Some(Arc::new(snapshot)));
    }

    pub fn subscribe_snapshots(&self) -> SnapshotRx {
        self.snapshot.subscribe()
    }

    pub fn applied_generation(&self) -> u64 {
        self.current().map_or(0, |s| s.generation)
    }

    // ── events ─────────────────────────────────────────────────────────────

    pub fn subscribe_events(&self) -> broadcast::Receiver<ir::DataPlaneEvent> {
        self.events.subscribe()
    }

    pub fn hello(&self) -> ir::DataPlaneEvent {
        event(Event::Hello(ir::ServerHello {
            instance_id: self.instance_id.clone(),
            applied_generation: self.applied_generation(),
            server_version: env!("CARGO_PKG_VERSION").into(),
        }))
    }

    fn emit(&self, e: Event) {
        // No subscribers is fine: events are best-effort telemetry.
        let _ = self.events.send(event(e));
    }

    /// A remote server's agent reported its containers. Only changes are
    /// passed on (agents also report periodically, unchanged).
    pub fn agent_report(&self, mut report: ir::AgentReport) {
        report.received_unix_ms = now_ms();
        let changed = {
            let mut agents = self.agents.lock().expect("agents lock");
            let changed = agents.get(&report.server).is_none_or(|old| {
                old.containers != report.containers || old.wasm_modules != report.wasm_modules
            });
            agents.insert(report.server.clone(), report.clone());
            changed
        };
        if changed {
            tracing::info!(server = %report.server, containers = report.containers.len(), "agent report");
            self.emit(Event::AgentReport(report));
        }
    }

    pub fn agent_reports(&self) -> Vec<ir::AgentReport> {
        self.agents
            .lock()
            .expect("agents lock")
            .values()
            .cloned()
            .collect()
    }

    /// A finished traffic window (see `telemetry`).
    pub fn traffic(&self, t: ir::TrafficTick) {
        self.emit(Event::Traffic(t));
    }

    /// One stats flush from one Envoy (see `telemetry::metrics`).
    pub fn envoy_stats(&self, s: ir::EnvoyStats) {
        self.emit(Event::EnvoyStats(s));
    }

    // ── node registry ──────────────────────────────────────────────────────

    pub fn node_connected(&self, node: ir::Node) {
        tracing::info!(node = %node.id, stream = %node.stream_id, envoy = %node.envoy_version, peer = %node.peer_address, "envoy connected");
        self.nodes.lock().expect("nodes lock").insert(
            node.stream_id.clone(),
            NodeRecord {
                node: node.clone(),
                connected_at_unix_ms: now_ms(),
                types: BTreeMap::new(),
            },
        );
        self.emit(Event::NodeConnected(ir::NodeConnected { node: Some(node) }));
    }

    pub fn node_disconnected(&self, stream_id: &str, reason: String) {
        let removed = self.nodes.lock().expect("nodes lock").remove(stream_id);
        if let Some(rec) = removed {
            tracing::info!(node = %rec.node.id, stream = %stream_id, %reason, "envoy disconnected");
            self.emit(Event::NodeDisconnected(ir::NodeDisconnected {
                node: Some(rec.node),
                reason,
            }));
        }
    }

    fn with_type(
        &self,
        stream_id: &str,
        type_url: &str,
        f: impl FnOnce(&ir::Node, &mut ir::NodeTypeState),
    ) {
        let mut nodes = self.nodes.lock().expect("nodes lock");
        if let Some(rec) = nodes.get_mut(stream_id) {
            let st = rec
                .types
                .entry(type_url.to_owned())
                .or_insert_with(|| ir::NodeTypeState {
                    type_url: type_url.to_owned(),
                    ..Default::default()
                });
            f(&rec.node, st);
        }
    }

    pub fn pushed(&self, stream_id: &str, p: ir::ResourcesPushed) {
        self.with_type(stream_id, &p.type_url, |_, st| {
            st.pending_version.clone_from(&p.version);
        });
        self.emit(Event::Pushed(p));
    }

    pub fn acked(&self, stream_id: &str, a: ir::Acked) {
        self.with_type(stream_id, &a.type_url, |_, st| {
            st.acked_version.clone_from(&a.version);
            st.pending_version.clear();
            st.nacked_version.clear();
        });
        self.emit(Event::Acked(a));
    }

    pub fn nacked(&self, stream_id: &str, n: ir::Nacked) {
        tracing::warn!(node = %n.node_id, r#type = %n.type_url, version = %n.rejected_version, error = %n.error_message, "envoy NACK");
        self.with_type(stream_id, &n.type_url, |_, st| {
            st.pending_version.clear();
            st.nacked_version.clone_from(&n.rejected_version);
            st.last_error.clone_from(&n.error_message);
        });
        self.emit(Event::Nacked(n));
    }

    pub fn list_nodes(&self) -> ir::ListNodesResponse {
        let nodes = self.nodes.lock().expect("nodes lock");
        let mut out: Vec<ir::NodeStatus> = nodes
            .values()
            .map(|r| ir::NodeStatus {
                node: Some(r.node.clone()),
                connected_at_unix_ms: r.connected_at_unix_ms,
                types: r.types.values().cloned().collect(),
            })
            .collect();
        out.sort_by(|a, b| node_order(a).cmp(&node_order(b)));
        ir::ListNodesResponse {
            nodes: out,
            applied_generation: self.applied_generation(),
        }
    }
}

/// Nodes are listed by id, then stream (borrowed: no clones per comparison).
fn node_order(s: &ir::NodeStatus) -> Option<(&str, &str)> {
    s.node
        .as_ref()
        .map(|n| (n.id.as_str(), n.stream_id.as_str()))
}

fn event(e: Event) -> ir::DataPlaneEvent {
    ir::DataPlaneEvent {
        at_unix_ms: now_ms(),
        event: Some(e),
    }
}

/// Milliseconds since the Unix epoch (0 if the clock is before it).
pub fn now_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}
