//! Golden tests: every `tests/golden/<name>.ir.json` must translate into
//! exactly `tests/golden/<name>.envoy.json`.
//!
//! After an intended translation change, regenerate with:
//!   UPDATE_GOLDEN=1 cargo test --test golden
//! and review the diff like code.

use std::path::Path;

use envex_xds::{ir, render, translate, xds::Snapshot};

#[test]
fn golden_files() {
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/golden");
    let update = std::env::var_os("UPDATE_GOLDEN").is_some();
    let mut checked = 0;
    for entry in std::fs::read_dir(&dir).unwrap() {
        let path = entry.unwrap().path();
        let Some(stem) = path
            .file_name()
            .and_then(|n| n.to_str())
            .and_then(|n| n.strip_suffix(".ir.json"))
        else {
            continue;
        };
        let ir = ir::snapshot_from_json(&std::fs::read_to_string(&path).unwrap()).unwrap();
        let resources = translate::translate(&ir).unwrap_or_else(|e| panic!("{stem}: {e}"));
        let actual = serde_json::to_string_pretty(
            &render::snapshot_to_json(&Snapshot::new(ir, resources)).unwrap(),
        )
        .unwrap()
            + "\n";
        let golden = dir.join(format!("{stem}.envoy.json"));
        if update {
            std::fs::write(&golden, &actual).unwrap();
        } else {
            let expected = std::fs::read_to_string(&golden).unwrap_or_else(|_| {
                panic!("{} missing; run with UPDATE_GOLDEN=1", golden.display())
            });
            pretty_assertions::assert_eq!(expected, actual, "golden mismatch for {stem}");
        }
        checked += 1;
    }
    assert!(checked > 0, "no golden inputs found");
}

#[test]
fn invalid_snapshot_reports_every_error() {
    let ir = ir::snapshot_from_json(
        r#"{
          "entrypoints": [{ "name": "web", "port": 0 }, { "name": "web", "port": 443, "protocol": "ENTRYPOINT_PROTOCOL_HTTPS" }],
          "services": [{ "name": "s", "endpoints": [{ "address": "not-an-ip", "port": 80 }] }],
          "routes": [{ "name": "r", "hosts": ["bad host"], "service": "missing", "path": { "exact": "/x" }, "stripPrefix": true,
                       "certificate": "nope" }],
          "certificates": [
            { "name": "a", "sniHosts": ["a.test"], "files": { "certChainPath": "rel.pem", "privateKeyPath": "/k.pem" } },
            { "name": "b", "sniHosts": ["A.test", "*"] }
          ],
          "challenges": [{ "host": "*.test", "token": "has space", "keyAuthorization": "no-dot" }]
        }"#,
    )
    .unwrap();
    let errs = translate::translate(&ir).unwrap_err().0;
    let paths: Vec<_> = errs.iter().map(|e| e.path.as_str()).collect();
    assert_eq!(
        paths,
        [
            "entrypoints[0].port",
            "entrypoints[1].name",
            "certificates[0].files.cert_chain_path",
            "certificates[1].sni_hosts[0]",
            "certificates[1].sni_hosts[1]",
            "certificates[1].source",
            "challenges[0].host",
            "challenges[0].token",
            "challenges[0].key_authorization",
            "services[0].endpoints[0].address",
            "routes[0].hosts[0]",
            "routes[0].service",
            "routes[0].strip_prefix",
            "routes[0].certificate",
        ]
    );
}

/// Renewing a certificate writes it to a new path. Only the SDS secret may
/// change: a listener change would drain every open connection.
#[test]
fn certificate_renewal_changes_only_the_secret() {
    use envex_xds::xds::types::{CLUSTER, LISTENER, ROUTE, SECRET};
    let dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("tests/golden");
    let json = std::fs::read_to_string(dir.join("tls.ir.json")).unwrap();
    let before = ir::snapshot_from_json(&json).unwrap();
    let after = ir::snapshot_from_json(&json.replace("/1a2b/", "/9f9f/")).unwrap();

    let versions = |s: ir::Snapshot| {
        let res = translate::translate(&s).unwrap();
        Snapshot::new(s, res).versions()
    };
    let (a, b) = (versions(before), versions(after));
    assert_ne!(a[SECRET], b[SECRET], "the secret must change");
    for t in [LISTENER, ROUTE, CLUSTER] {
        assert_eq!(a[t], b[t], "{t} must not change on renewal");
    }
}
