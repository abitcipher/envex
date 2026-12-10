//! The envex IR: generated from `proto/envex/control/v1alpha1/control.proto`.

use std::sync::LazyLock;

use prost_reflect::{DescriptorPool, DynamicMessage};

#[allow(clippy::all, clippy::pedantic)]
pub mod v1alpha1 {
    tonic::include_proto!("envex.control.v1alpha1");
}

pub use v1alpha1::*;

/// Encoded descriptor set of the control API (for gRPC reflection / JSON).
pub const FILE_DESCRIPTOR_SET: &[u8] =
    include_bytes!(concat!(env!("OUT_DIR"), "/envex_descriptor.bin"));

static POOL: LazyLock<DescriptorPool> = LazyLock::new(|| {
    DescriptorPool::decode(FILE_DESCRIPTOR_SET).expect("embedded envex descriptor set is valid")
});

/// Parses a proto3-JSON IR snapshot (same format `grpcurl -d` accepts).
pub fn snapshot_from_json(json: &str) -> anyhow::Result<Snapshot> {
    let desc = POOL
        .get_message_by_name("envex.control.v1alpha1.Snapshot")
        .expect("Snapshot is in the descriptor set");
    let mut de = serde_json::Deserializer::from_str(json);
    let dynamic = DynamicMessage::deserialize(desc, &mut de)?;
    de.end()?;
    Ok(dynamic.transcode_to::<Snapshot>()?)
}
