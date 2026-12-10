//! The last applied IR, kept on disk (`ENVEX_STATE_DIR`), so a restarted
//! xds_server serves Envoys (local and remote) right away instead of
//! waiting for the control plane. It holds certificate keys: 0600.

use std::path::{Path, PathBuf};

use prost::Message;

use crate::ir;

const FILE: &str = "snapshot.pb";

pub fn dir() -> Option<PathBuf> {
    std::env::var_os("ENVEX_STATE_DIR")
        .filter(|d| !d.is_empty())
        .map(PathBuf::from)
}

pub fn load(dir: &Path) -> Option<ir::Snapshot> {
    let bytes = std::fs::read(dir.join(FILE)).ok()?;
    match ir::Snapshot::decode(bytes.as_slice()) {
        Ok(s) => Some(s),
        Err(e) => {
            tracing::warn!(error = %e, "saved snapshot unreadable; ignored");
            None
        }
    }
}

/// Written to a temporary file and renamed: never half a snapshot.
pub fn save(dir: &Path, snapshot: &ir::Snapshot) -> std::io::Result<()> {
    use std::io::Write;
    use std::os::unix::fs::OpenOptionsExt;
    let tmp = dir.join(format!("{FILE}.tmp"));
    let mut f = std::fs::OpenOptions::new()
        .write(true)
        .create(true)
        .truncate(true)
        .mode(0o600)
        .open(&tmp)?;
    f.write_all(&snapshot.encode_to_vec())?;
    f.sync_all()?;
    std::fs::rename(tmp, dir.join(FILE))
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn round_trip() {
        let dir = std::env::temp_dir().join(format!("envex-state-{}", std::process::id()));
        std::fs::create_dir_all(&dir).unwrap();
        assert!(load(&dir).is_none());
        let s = ir::Snapshot {
            generation: 7,
            ..Default::default()
        };
        save(&dir, &s).unwrap();
        assert_eq!(load(&dir).unwrap().generation, 7);
        std::fs::remove_dir_all(dir).unwrap();
    }
}
