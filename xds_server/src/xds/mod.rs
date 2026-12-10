//! xDS: versioned snapshot cache, data-plane registry, and the ADS server.

pub mod ads;
pub mod cache;
pub mod hub;
mod stream;
pub mod types;
pub mod view;

pub use cache::Snapshot;
pub use hub::{Hub, now_ms};
