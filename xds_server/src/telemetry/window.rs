//! One-second traffic windows: pure, so they are easy to test.

use std::collections::BTreeMap;

use crate::ir;

/// Upper bounds (ms) of the latency histogram buckets. One extra bucket
/// counts anything slower. Percentiles are estimated from these.
pub const LATENCY_BOUNDS_MS: [u32; 13] =
    [1, 2, 5, 10, 25, 50, 100, 250, 500, 1000, 2500, 5000, 10000];

/// At most this many individual requests per window reach the console.
pub const MAX_SAMPLES: usize = 100;

/// One request, as taken from an access log entry.
#[derive(Debug, Clone, Default, PartialEq)]
pub struct Request {
    pub at_unix_ms: i64,
    pub node_id: String,
    pub route: String,
    pub service: String,
    pub method: String,
    pub authority: String,
    pub path: String,
    pub status: u32,
    pub duration_ms: u32,
    pub client: String,
    pub upstream: String,
    pub flags: String,
    pub protocol: String,
    pub bytes_received: u64,
    pub bytes_sent: u64,
}

#[derive(Debug, Default)]
pub struct Window {
    start_ms: i64,
    routes: BTreeMap<(String, String, String), ir::RouteTraffic>,
    samples: Vec<ir::RequestSample>,
    dropped: u32,
}

impl Window {
    pub fn starting(start_ms: i64) -> Self {
        Self {
            start_ms,
            ..Self::default()
        }
    }

    pub fn record(&mut self, r: Request) {
        let key = (r.node_id.clone(), r.route.clone(), r.service.clone());
        let t = self.routes.entry(key).or_insert_with(|| ir::RouteTraffic {
            node_id: r.node_id.clone(),
            route: r.route.clone(),
            service: r.service.clone(),
            status_classes: vec![0; 6],
            latency_buckets: vec![0; LATENCY_BOUNDS_MS.len() + 1],
            ..Default::default()
        });
        t.requests += 1;
        t.status_classes[status_class(r.status)] += 1;
        t.latency_buckets[bucket(r.duration_ms)] += 1;
        t.latency_sum_ms += u64::from(r.duration_ms);
        t.bytes_received += r.bytes_received;
        t.bytes_sent += r.bytes_sent;

        if self.samples.len() < MAX_SAMPLES {
            self.samples.push(ir::RequestSample {
                at_unix_ms: r.at_unix_ms,
                node_id: r.node_id,
                route: r.route,
                service: r.service,
                method: r.method,
                authority: r.authority,
                path: r.path,
                status: r.status,
                duration_ms: r.duration_ms,
                client: r.client,
                upstream: r.upstream,
                flags: r.flags,
                protocol: r.protocol,
            });
        } else {
            self.dropped += 1;
        }
    }

    /// The finished window, or `None` if it saw no requests.
    pub fn finish(self, now_ms: i64) -> Option<ir::TrafficTick> {
        if self.routes.is_empty() {
            return None;
        }
        let mut samples = self.samples;
        samples.sort_by_key(|s| s.at_unix_ms);
        Some(ir::TrafficTick {
            window_start_unix_ms: self.start_ms,
            window_ms: u32::try_from((now_ms - self.start_ms).max(1)).unwrap_or(u32::MAX),
            latency_bounds_ms: LATENCY_BOUNDS_MS.to_vec(),
            routes: self.routes.into_values().collect(),
            samples,
            samples_dropped: self.dropped,
        })
    }
}

/// 0 = no response, 1..=5 = 1xx..5xx (anything else counts as no response).
pub fn status_class(status: u32) -> usize {
    match status / 100 {
        c @ 1..=5 => c as usize,
        _ => 0,
    }
}

pub fn bucket(ms: u32) -> usize {
    LATENCY_BOUNDS_MS
        .iter()
        .position(|&b| ms <= b)
        .unwrap_or(LATENCY_BOUNDS_MS.len())
}

#[cfg(test)]
mod tests {
    use super::*;

    fn req(route: &str, status: u32, ms: u32) -> Request {
        Request {
            at_unix_ms: 1_000 + i64::from(ms),
            node_id: "edge".into(),
            route: route.into(),
            service: "svc".into(),
            status,
            duration_ms: ms,
            bytes_sent: 10,
            ..Default::default()
        }
    }

    #[test]
    fn sums_per_route_with_classes_and_buckets() {
        let mut w = Window::starting(1_000);
        w.record(req("a", 200, 3));
        w.record(req("a", 503, 40));
        w.record(req("b", 0, 20_000));
        let t = w.finish(2_000).unwrap();
        assert_eq!(t.window_ms, 1_000);
        assert_eq!(t.routes.len(), 2);
        let a = &t.routes[0];
        assert_eq!(
            (a.route.as_str(), a.requests, a.latency_sum_ms, a.bytes_sent),
            ("a", 2, 43, 20)
        );
        assert_eq!(a.status_classes, vec![0, 0, 1, 0, 0, 1]);
        assert_eq!(a.latency_buckets[bucket(3)], 1);
        assert_eq!(a.latency_buckets[5], 1, "40 ms falls in the ≤50 ms bucket");
        let b = &t.routes[1];
        assert_eq!(b.status_classes[0], 1);
        assert_eq!(
            *b.latency_buckets.last().unwrap(),
            1,
            "slower than every bound"
        );
        assert_eq!(t.samples.len(), 3);
    }

    #[test]
    fn empty_windows_are_not_sent_and_samples_are_capped() {
        assert!(Window::starting(0).finish(1_000).is_none());
        let mut w = Window::starting(0);
        for _ in 0..MAX_SAMPLES + 7 {
            w.record(req("a", 200, 1));
        }
        let t = w.finish(1_000).unwrap();
        assert_eq!(t.samples.len(), MAX_SAMPLES);
        assert_eq!(t.samples_dropped, 7);
        assert_eq!(
            t.routes[0].requests as usize,
            MAX_SAMPLES + 7,
            "every request is counted"
        );
    }

    #[test]
    fn classes_and_bucket_edges() {
        assert_eq!(
            (
                status_class(0),
                status_class(101),
                status_class(204),
                status_class(599),
                status_class(600)
            ),
            (0, 1, 2, 5, 0)
        );
        assert_eq!(
            (
                bucket(0),
                bucket(1),
                bucket(2),
                bucket(3),
                bucket(10_000),
                bucket(10_001)
            ),
            (0, 0, 1, 2, 12, 13)
        );
    }
}
