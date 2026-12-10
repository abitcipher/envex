//! Compiles the envex control-plane contract (../proto) into Rust, and keeps
//! its descriptor set for gRPC reflection and IR JSON parsing.
use std::{env, path::PathBuf};

fn main() -> Result<(), Box<dyn std::error::Error>> {
    let proto_root =
        PathBuf::from(env::var("ENVEX_PROTO_ROOT").unwrap_or_else(|_| "../proto".into()));
    let proto = proto_root.join("envex/control/v1alpha1/control.proto");
    let out = PathBuf::from(env::var("OUT_DIR")?);

    println!("cargo:rerun-if-changed={}", proto.display());
    println!("cargo:rerun-if-env-changed=ENVEX_PROTO_ROOT");

    tonic_prost_build::configure()
        .build_client(true) // used by integration tests
        .file_descriptor_set_path(out.join("envex_descriptor.bin"))
        .compile_protos(&[proto], &[proto_root])?;
    Ok(())
}
