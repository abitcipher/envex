//! The envex control API (`envex.control.v1alpha1.ControlPlane`), used by the
//! Elixir control plane, by grpcurl, and by tests.

use std::pin::Pin;
use std::sync::Arc;

use tokio::sync::{broadcast::error::RecvError, mpsc};
use tokio_stream::{Stream, wrappers::ReceiverStream};
use tonic::{Request, Response, Status};

use crate::ir::{self, control_plane_server::ControlPlane};
use crate::render;
use crate::xds::{Hub, Snapshot};

#[derive(Debug, Clone)]
pub struct ControlService {
    hub: Arc<Hub>,
}

impl ControlService {
    pub fn new(hub: Arc<Hub>) -> Self {
        Self { hub }
    }
}

#[tonic::async_trait]
impl ControlPlane for ControlService {
    async fn apply_snapshot(
        &self,
        request: Request<ir::Snapshot>,
    ) -> Result<Response<ir::ApplySnapshotResponse>, Status> {
        let ir = request.into_inner();
        let generation = ir.generation;
        let _guard = self.hub.apply_lock.lock().await;

        let snapshot = match Snapshot::build(ir) {
            Ok(s) => s,
            Err(errors) => {
                tracing::warn!(generation, %errors, "snapshot rejected");
                return Ok(Response::new(ir::ApplySnapshotResponse {
                    accepted: false,
                    errors: errors.0,
                    ..Default::default()
                }));
            }
        };

        let previous = self.hub.current();
        let changed_types = snapshot.changed_since(previous.as_deref());
        let versions = snapshot.versions();
        tracing::info!(
            generation,
            changed = ?changed_types.iter().map(|t| crate::xds::types::short(t)).collect::<Vec<_>>(),
            "snapshot applied"
        );
        if let Some(dir) = crate::state::dir()
            && let Err(e) = crate::state::save(&dir, &snapshot.ir)
        {
            tracing::warn!(error = %e, dir = %dir.display(), "couldn't save the snapshot");
        }
        self.hub.publish(snapshot);

        Ok(Response::new(ir::ApplySnapshotResponse {
            accepted: true,
            errors: vec![],
            versions,
            changed_types,
        }))
    }

    type WatchDataPlaneStream =
        Pin<Box<dyn Stream<Item = Result<ir::DataPlaneEvent, Status>> + Send + 'static>>;

    async fn watch_data_plane(
        &self,
        _request: Request<ir::WatchDataPlaneRequest>,
    ) -> Result<Response<Self::WatchDataPlaneStream>, Status> {
        // Subscribe before building the hello, so no event can fall between them.
        let mut events = self.hub.subscribe_events();
        let hello = self.hub.hello();
        let (tx, rx) = mpsc::channel(256);
        let hub = self.hub.clone();
        tokio::spawn(async move {
            if tx.send(Ok(hello)).await.is_err() {
                return;
            }
            loop {
                let received = tokio::select! {
                    r = events.recv() => r,
                    () = hub.shutting_down() => {
                        let _ = tx.send(Err(Status::unavailable("envex-xds is shutting down; reconnect"))).await;
                        return;
                    }
                };
                let item = match received {
                    Ok(e) => Ok(e),
                    Err(RecvError::Lagged(n)) => {
                        // The watcher fell behind. Tell it to resync, using ListNodes.
                        Err(Status::data_loss(format!(
                            "watcher lagged by {n} events; reconnect and call ListNodes"
                        )))
                    }
                    Err(RecvError::Closed) => return,
                };
                let fatal = item.is_err();
                if tx.send(item).await.is_err() || fatal {
                    return;
                }
            }
        });
        Ok(Response::new(Box::pin(ReceiverStream::new(rx))))
    }

    async fn list_nodes(
        &self,
        _request: Request<ir::ListNodesRequest>,
    ) -> Result<Response<ir::ListNodesResponse>, Status> {
        Ok(Response::new(self.hub.list_nodes()))
    }

    async fn list_agent_reports(
        &self,
        _request: Request<ir::ListAgentReportsRequest>,
    ) -> Result<Response<ir::ListAgentReportsResponse>, Status> {
        Ok(Response::new(ir::ListAgentReportsResponse {
            reports: self.hub.agent_reports(),
        }))
    }

    async fn render_resources(
        &self,
        request: Request<ir::RenderResourcesRequest>,
    ) -> Result<Response<ir::RenderResourcesResponse>, Status> {
        let wanted = request.into_inner().type_urls;
        let Some(snap) = self.hub.current() else {
            return Err(Status::failed_precondition("no snapshot applied yet"));
        };
        let mut resources = Vec::new();
        for (type_url, tr) in &snap.types {
            if !wanted.is_empty() && !wanted.iter().any(|w| w == type_url) {
                continue;
            }
            for (name, any) in &tr.resources {
                let json = render::any_to_json(any)
                    .map_err(|e| Status::internal(format!("render {name}: {e}")))?;
                resources.push(ir::RenderedResource {
                    type_url: (*type_url).to_owned(),
                    name: name.clone(),
                    json: serde_json::to_string_pretty(&json).unwrap_or_default(),
                });
            }
        }
        Ok(Response::new(ir::RenderResourcesResponse {
            generation: snap.generation,
            versions: snap.versions(),
            resources,
        }))
    }
}
