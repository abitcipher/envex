//! Per-ADS-stream protocol state (SotW). Kept free of I/O so it can be
//! tested by feeding requests and snapshots directly.
//!
//! In SotW, each DiscoveryRequest acts as Envoy's "watch" for its type. We
//! respond at most once per request: after a response, the type is
//! *in flight* until Envoy ACKs or NACKs it with that response's nonce.

use std::collections::{BTreeSet, HashMap};

use envoy_types::pb::envoy::config::core::v3::{ControlPlane, Node, node::UserAgentVersionType};
use envoy_types::pb::envoy::service::discovery::v3::{DiscoveryRequest, DiscoveryResponse};

use super::{cache::Snapshot, hub::Hub, types};
use crate::ir;

#[derive(Debug, Default)]
struct TypeState {
    /// Envoy has sent at least one request for this type.
    subscribed: bool,
    /// Requested names, or `None` for a wildcard subscription.
    names: Option<BTreeSet<String>>,
    /// What the last response carried.
    sent_version: Option<String>,
    sent_names: Option<BTreeSet<String>>,
    sent_nonce: String,
    /// A response is awaiting ACK/NACK.
    in_flight: bool,
}

#[derive(Debug)]
pub struct StreamState {
    stream_id: String,
    peer: String,
    node: Option<ir::Node>,
    types: HashMap<&'static str, TypeState>,
    nonce: u64,
}

impl StreamState {
    pub fn new(stream_id: String, peer: String) -> Self {
        Self {
            stream_id,
            peer,
            node: None,
            types: HashMap::new(),
            nonce: 0,
        }
    }

    pub fn stream_id(&self) -> &str {
        &self.stream_id
    }

    pub fn is_registered(&self) -> bool {
        self.node.is_some()
    }

    fn node_id(&self) -> String {
        self.node.as_ref().map(|n| n.id.clone()).unwrap_or_default()
    }

    /// Applies one DiscoveryRequest to the stream state.
    pub fn on_request(&mut self, hub: &Hub, req: DiscoveryRequest) {
        let DiscoveryRequest {
            node,
            type_url: requested,
            resource_names,
            version_info,
            response_nonce,
            error_detail,
            ..
        } = req;
        if self.node.is_none() {
            let Some(node) = node.as_ref() else {
                tracing::warn!(stream = %self.stream_id, "first DiscoveryRequest carried no node; ignoring");
                return;
            };
            let node = self.describe(node);
            hub.node_connected(node.clone());
            self.node = Some(node);
        }

        let Some(&type_url) = types::PUSH_ORDER.iter().find(|t| **t == requested) else {
            tracing::debug!(stream = %self.stream_id, r#type = %requested, "unsupported type requested; ignoring");
            return;
        };
        let node_id = self.node_id();
        let ts = self.types.entry(type_url).or_default();

        if !response_nonce.is_empty() {
            if response_nonce != ts.sent_nonce {
                // Stale: Envoy is answering a response that a newer one superseded.
                tracing::debug!(stream = %self.stream_id, r#type = types::short(type_url), nonce = %response_nonce, "stale nonce ignored");
                return;
            }
            ts.in_flight = false;
            let sent_version = ts.sent_version.clone().unwrap_or_default();
            match error_detail {
                Some(err) => hub.nacked(
                    &self.stream_id,
                    ir::Nacked {
                        node_id,
                        type_url: type_url.to_owned(),
                        rejected_version: sent_version,
                        current_version: version_info,
                        error_code: err.code,
                        error_message: err.message,
                    },
                ),
                None => hub.acked(
                    &self.stream_id,
                    ir::Acked {
                        node_id,
                        type_url: type_url.to_owned(),
                        version: version_info,
                    },
                ),
            }
        }

        ts.subscribed = true;
        ts.names = if types::is_wildcard(type_url) {
            None
        } else {
            Some(resource_names.into_iter().collect())
        };
    }

    /// Builds every response that is due now. Returns nothing before the first
    /// snapshot (warm-up gate): Envoy keeps waiting instead of receiving an
    /// empty config.
    pub fn flush(&mut self, hub: &Hub, snapshot: Option<&Snapshot>) -> Vec<DiscoveryResponse> {
        let Some(snap) = snapshot else {
            return Vec::new();
        };
        let server = self.node.as_ref().map_or("", |n| n.cluster.as_str());
        let view = snap.view_for(server);
        let node_id = self.node_id();
        let mut out = Vec::new();
        for type_url in types::PUSH_ORDER {
            let blocked = types::waits_for(type_url)
                .iter()
                .any(|t| self.types.get(t).is_some_and(|s| s.in_flight));
            let Some(resources) = view.get(type_url) else {
                continue;
            };
            let Some(ts) = self.types.get_mut(type_url) else {
                continue;
            };
            if !ts.subscribed || ts.in_flight || blocked {
                continue;
            }
            let version_changed = ts.sent_version.as_deref() != Some(resources.version.as_str());
            let names_changed = ts.sent_names != ts.names;
            // A NACKed version is never resent: only a new version (or a new
            // subscription) triggers a response.
            if !version_changed && !names_changed {
                continue;
            }

            self.nonce += 1;
            let nonce = self.nonce.to_string();
            let selected = resources.select(ts.names.as_ref());
            ts.sent_version = Some(resources.version.clone());
            ts.sent_names.clone_from(&ts.names);
            ts.sent_nonce.clone_from(&nonce);
            ts.in_flight = true;

            hub.pushed(
                &self.stream_id,
                ir::ResourcesPushed {
                    node_id: node_id.clone(),
                    type_url: type_url.to_owned(),
                    version: resources.version.clone(),
                    nonce: nonce.clone(),
                    resource_count: u32::try_from(selected.len()).unwrap_or(u32::MAX),
                    generation: snap.generation,
                },
            );
            tracing::debug!(stream = %self.stream_id, r#type = types::short(type_url), version = %resources.version, count = selected.len(), "push");

            out.push(msg!(DiscoveryResponse {
                version_info: resources.version.clone(),
                resources: selected,
                type_url: type_url.to_owned(),
                nonce: nonce,
                control_plane: Some(msg!(ControlPlane {
                    identifier: format!("envex-xds/{}", hub.instance_id())
                })),
            }));
        }
        out
    }

    fn describe(&self, node: &Node) -> ir::Node {
        let version = match &node.user_agent_version_type {
            Some(UserAgentVersionType::UserAgentBuildVersion(b)) => b
                .version
                .as_ref()
                .map(|v| format!("{}.{}.{}", v.major_number, v.minor_number, v.patch))
                .unwrap_or_default(),
            Some(UserAgentVersionType::UserAgentVersion(v)) => v.clone(),
            _ => String::new(),
        };
        ir::Node {
            id: node.id.clone(),
            cluster: node.cluster.clone(),
            envoy_version: format!("{} {}", node.user_agent_name, version)
                .trim()
                .to_owned(),
            peer_address: self.peer.clone(),
            stream_id: self.stream_id.clone(),
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ir as i, translate, xds::types::*};
    use envoy_types::pb::google::rpc::Status;

    fn snapshot(generation: u64, endpoints: &[&str]) -> Snapshot {
        let ir = i::Snapshot {
            generation,
            entrypoints: vec![i::Entrypoint {
                name: "web".into(),
                port: 8080,
                ..Default::default()
            }],
            services: vec![i::Service {
                name: "svc".into(),
                endpoints: endpoints
                    .iter()
                    .map(|a| i::Endpoint {
                        address: (*a).into(),
                        port: 80,
                        ..Default::default()
                    })
                    .collect(),
                ..Default::default()
            }],
            routes: vec![i::Route {
                name: "r".into(),
                hosts: vec!["a.test".into()],
                service: "svc".into(),
                ..Default::default()
            }],
            ..Default::default()
        };
        let res = translate::translate(&ir).unwrap();
        Snapshot::new(ir, res)
    }

    fn req(type_url: &str, names: &[&str], version: &str, nonce: &str) -> DiscoveryRequest {
        msg!(DiscoveryRequest {
            node: Some(msg!(Node {
                id: "envoy-1".into(),
                cluster: "edge".into()
            })),
            type_url: type_url.into(),
            resource_names: names.iter().map(|s| (*s).to_owned()).collect(),
            version_info: version.into(),
            response_nonce: nonce.into(),
        })
    }

    fn types_of(rs: &[DiscoveryResponse]) -> Vec<&str> {
        rs.iter().map(|r| short(&r.type_url)).collect()
    }

    #[test]
    fn warm_up_gate_holds_responses_until_first_snapshot() {
        let hub = Hub::new();
        let mut st = StreamState::new("s1".into(), "peer".into());
        st.on_request(&hub, req(CLUSTER, &[], "", ""));
        assert!(st.flush(&hub, None).is_empty());
        let snap = snapshot(1, &["10.0.0.1"]);
        assert_eq!(types_of(&st.flush(&hub, Some(&snap))), ["CDS"]);
    }

    #[test]
    fn listeners_wait_for_cluster_ack_then_ack_and_nack_flow() {
        let hub = Hub::new();
        let mut st = StreamState::new("s1".into(), "peer".into());
        let snap = snapshot(1, &["10.0.0.1"]);

        st.on_request(&hub, req(CLUSTER, &[], "", ""));
        st.on_request(&hub, req(LISTENER, &[], "", ""));
        let first = st.flush(&hub, Some(&snap));
        assert_eq!(types_of(&first), ["CDS"], "LDS must wait for the CDS ACK");

        let cds_v = first[0].version_info.clone();
        st.on_request(&hub, req(CLUSTER, &[], &cds_v, &first[0].nonce));
        st.on_request(&hub, req(ENDPOINT, &["svc"], "", ""));
        let second = st.flush(&hub, Some(&snap));
        assert_eq!(types_of(&second), ["EDS", "LDS"]);
        assert_eq!(second[0].resources.len(), 1);

        // Nothing changes → nothing is sent.
        st.on_request(
            &hub,
            req(
                ENDPOINT,
                &["svc"],
                &second[0].version_info,
                &second[0].nonce,
            ),
        );
        assert!(st.flush(&hub, Some(&snap)).is_empty());

        // NACK on LDS: recorded, and the same version is not resent.
        let mut nack = req(LISTENER, &[], "", &second[1].nonce);
        nack.error_detail = Some(msg!(Status {
            code: 3,
            message: "bad listener".into()
        }));
        st.on_request(&hub, nack);
        assert!(st.flush(&hub, Some(&snap)).is_empty());
        let nodes = hub.list_nodes();
        let lds = nodes.nodes[0]
            .types
            .iter()
            .find(|t| t.type_url == LISTENER)
            .unwrap();
        assert_eq!(lds.last_error, "bad listener");
        assert_eq!(lds.nacked_version, second[1].version_info);

        // New endpoints → only EDS changes.
        let snap2 = snapshot(2, &["10.0.0.1", "10.0.0.2"]);
        let third = st.flush(&hub, Some(&snap2));
        assert_eq!(types_of(&third), ["EDS"]);
        assert_eq!(snap2.changed_since(Some(&snap)), [ENDPOINT]);
    }

    #[test]
    fn stale_nonce_is_ignored() {
        let hub = Hub::new();
        let mut st = StreamState::new("s1".into(), "peer".into());
        st.on_request(&hub, req(CLUSTER, &[], "", ""));
        let r = st.flush(&hub, Some(&snapshot(1, &["10.0.0.1"])));
        st.on_request(&hub, req(CLUSTER, &[], "", "999"));
        // Still in flight, so a new snapshot is not pushed yet.
        assert!(st.flush(&hub, Some(&snapshot(2, &["10.0.0.9"]))).is_empty());
        st.on_request(&hub, req(CLUSTER, &[], &r[0].version_info, &r[0].nonce));
        // CDS is unchanged by an endpoint-only change.
        assert!(st.flush(&hub, Some(&snapshot(2, &["10.0.0.9"]))).is_empty());
    }

    #[test]
    fn versions_are_content_hashes_independent_of_generation_and_order() {
        let a = snapshot(1, &["10.0.0.1", "10.0.0.2"]);
        let b = snapshot(42, &["10.0.0.2", "10.0.0.1"]);
        assert_eq!(a.versions(), b.versions());
    }
}
