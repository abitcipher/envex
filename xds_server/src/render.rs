//! Renders packed Envoy resources as JSON using Envoy's own descriptors.
//! Field names follow the proto (snake_case) so output diffs cleanly
//! against Envoy's `/config_dump`.

use envoy_types::pb::google::protobuf::Any;
use prost_reflect::SerializeOptions;

pub fn any_to_json(any: &Any) -> anyhow::Result<serde_json::Value> {
    // Envoy's descriptors plus the few envoy-types doesn't ship (IPMatcher).
    let msg =
        envoy_types::util::unpack_any_with_pool(any, crate::translate::udp::descriptor_pool())?;
    let opts = SerializeOptions::new()
        .use_proto_field_name(true)
        .stringify_64_bit_integers(false);
    Ok(msg.serialize_with_options(serde_json::value::Serializer, &opts)?)
}

/// Renders a whole snapshot as `{ "CDS": {version, resources}, ... }`.
pub fn snapshot_to_json(snap: &crate::xds::Snapshot) -> anyhow::Result<serde_json::Value> {
    let mut out = serde_json::Map::new();
    for (type_url, tr) in &snap.types {
        let items = tr
            .resources
            .values()
            .map(any_to_json)
            .collect::<anyhow::Result<Vec<_>>>()?;
        out.insert(
            crate::xds::types::short(type_url).to_owned(),
            serde_json::json!({ "version": tr.version, "resources": items }),
        );
    }
    Ok(serde_json::Value::Object(out))
}
