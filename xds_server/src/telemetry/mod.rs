//! Telemetry that Envoy pushes to us, instead of us polling its admin API:
//!
//! * gRPC access logs (`AccessLogService`): every request, summed per route
//!   and service into one-second windows ([`window`]), plus a capped sample of
//!   individual requests for the console's live request log.
//! * Stats (`MetricsService`, Envoy's `metrics_service` stats sink): server
//!   and cluster gauges, with health per endpoint, on every stats flush.
//!
//! Both arrive on the ADS port (Envoy reaches us through `xds_cluster`) and
//! leave as `DataPlaneEvent`s on the control API's WatchDataPlane stream.

pub mod access_log;
pub mod metrics;
pub mod window;

use std::sync::{Arc, Mutex};
use std::time::Duration;

use crate::xds::Hub;

pub use window::Window;

/// Shared between the access-log streams and the ticker.
#[derive(Debug, Default)]
pub struct Telemetry {
    window: Mutex<Window>,
}

impl Telemetry {
    pub fn new() -> Self {
        Self::default()
    }

    pub fn record(&self, entries: impl IntoIterator<Item = window::Request>) {
        let mut w = self.window.lock().expect("telemetry lock");
        for e in entries {
            w.record(e);
        }
    }

    fn take(&self, now_ms: i64) -> Window {
        std::mem::replace(
            &mut *self.window.lock().expect("telemetry lock"),
            Window::starting(now_ms),
        )
    }
}

/// Closes a window every `period` and publishes it, if it saw any traffic.
pub async fn run_ticker(telemetry: Arc<Telemetry>, hub: Arc<Hub>, period: Duration) {
    let mut tick = tokio::time::interval(period);
    tick.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Delay);
    telemetry.take(crate::xds::now_ms());
    let shutdown = hub.shutting_down();
    tokio::pin!(shutdown);
    loop {
        tokio::select! {
            _ = tick.tick() => {
                let now = crate::xds::now_ms();
                if let Some(t) = telemetry.take(now).finish(now) {
                    hub.traffic(t);
                }
            }
            () = &mut shutdown => return,
        }
    }
}
