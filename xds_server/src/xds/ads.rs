//! tonic glue for the AggregatedDiscoveryService (SotW). Each stream runs one
//! task that reacts to Envoy requests and snapshot changes.

use std::pin::Pin;
use std::sync::Arc;

use envoy_types::pb::envoy::service::discovery::v3::{
    DeltaDiscoveryRequest, DeltaDiscoveryResponse, DiscoveryRequest, DiscoveryResponse,
    aggregated_discovery_service_server::AggregatedDiscoveryService,
};
use tokio::sync::mpsc;
use tokio_stream::{Stream, wrappers::ReceiverStream};
use tonic::{Request, Response, Status, Streaming};

use super::{hub::Hub, stream::StreamState};

#[derive(Debug, Clone)]
pub struct AdsService {
    hub: Arc<Hub>,
}

impl AdsService {
    pub fn new(hub: Arc<Hub>) -> Self {
        Self { hub }
    }
}

type BoxStream<T> = Pin<Box<dyn Stream<Item = Result<T, Status>> + Send + 'static>>;

#[tonic::async_trait]
impl AggregatedDiscoveryService for AdsService {
    type StreamAggregatedResourcesStream = BoxStream<DiscoveryResponse>;
    type DeltaAggregatedResourcesStream = BoxStream<DeltaDiscoveryResponse>;

    async fn stream_aggregated_resources(
        &self,
        request: Request<Streaming<DiscoveryRequest>>,
    ) -> Result<Response<Self::StreamAggregatedResourcesStream>, Status> {
        let peer = request
            .remote_addr()
            .map(|a| a.to_string())
            .unwrap_or_default();
        // Set on the remote (mutual TLS) port: who the client certificate is.
        let remote = request
            .extensions()
            .get::<crate::remote::RemoteServer>()
            .cloned();
        let inbound = request.into_inner();
        let (tx, rx) = mpsc::channel(16);
        let state = StreamState::new(uuid::Uuid::new_v4().to_string(), peer);
        tokio::spawn(run(self.hub.clone(), state, inbound, tx, remote));
        Ok(Response::new(Box::pin(ReceiverStream::new(rx))))
    }

    async fn delta_aggregated_resources(
        &self,
        _request: Request<Streaming<DeltaDiscoveryRequest>>,
    ) -> Result<Response<Self::DeltaAggregatedResourcesStream>, Status> {
        Err(Status::unimplemented(
            "envex serves State-of-the-World ADS; use api_type: GRPC",
        ))
    }
}

async fn run(
    hub: Arc<Hub>,
    mut state: StreamState,
    mut inbound: Streaming<DiscoveryRequest>,
    tx: mpsc::Sender<Result<DiscoveryResponse, Status>>,
    remote: Option<crate::remote::RemoteServer>,
) {
    let mut snapshots = hub.subscribe_snapshots();
    let reason = loop {
        tokio::select! {
            msg = inbound.message() => match msg {
                Ok(Some(req)) => {
                    // A remote Envoy gets only its own server's view.
                    if let (Some(who), false) = (&remote, state.is_registered()) {
                        let cluster = req.node.as_ref().map(|n| n.cluster.as_str()).unwrap_or_default();
                        if cluster != who.name {
                            let msg = format!("this certificate is for server {:?}; set the Envoy's cluster to it (got {cluster:?})", who.name);
                            tracing::warn!(server = %who.name, %cluster, "remote envoy refused: wrong server");
                            let _ = tx.send(Err(Status::permission_denied(msg))).await;
                            break "wrong server for its certificate".to_owned();
                        }
                    }
                    state.on_request(&hub, req);
                }
                Ok(None) => break "stream closed by envoy".to_owned(),
                Err(status) => break format!("stream error: {status}"),
            },
            changed = snapshots.changed() => {
                if changed.is_err() {
                    break "server shutting down".to_owned();
                }
                if let Some(who) = &remote && !crate::remote::allowed(&hub, who) {
                    let _ = tx.send(Err(Status::permission_denied("this server was revoked"))).await;
                    break "server revoked".to_owned();
                }
            },
            () = tx.closed() => break "response channel closed".to_owned(),
            () = hub.shutting_down() => {
                let _ = tx.send(Err(Status::unavailable("envex-xds is shutting down; reconnect"))).await;
                break "server shutting down".to_owned();
            }
        }

        let snap = snapshots.borrow_and_update().clone();
        let mut send_failed = false;
        for resp in state.flush(&hub, snap.as_deref()) {
            if tx.send(Ok(resp)).await.is_err() {
                send_failed = true;
                break;
            }
        }
        if send_failed {
            break "response channel closed".to_owned();
        }
    };
    if state.is_registered() {
        hub.node_disconnected(state.stream_id(), reason);
    }
}
