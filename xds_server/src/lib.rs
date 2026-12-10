//! envex xDS server.
//!
//! Data flow: `control` receives an IR [`ir::Snapshot`], `translate` compiles
//! it into Envoy resources, `xds::cache` versions them by content hash, and
//! `xds::ads` streams them to Envoy, recording ACKs and NACKs in `xds::hub`.
//! `telemetry` receives what Envoy pushes back (access logs and stats);
//! `authz` answers Envoy's ext_authz checks (basic auth).

#[macro_use]
mod msg;

pub mod agent;
pub mod authz;
pub mod control;
pub mod ir;
pub mod remote;
pub mod render;
pub mod state;
pub mod telemetry;
pub mod translate;
pub mod xds;
