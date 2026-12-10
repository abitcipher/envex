//! Immutable, content-versioned snapshots of Envoy resources.

use std::collections::BTreeMap;

use envoy_types::pb::google::protobuf::Any;
use envoy_types::util::pack_any;

use super::types;
use super::view::{for_server, strip_contents};
use crate::{ir, translate::Resources};

/// The resources of one xDS type, with a version derived from their content.
/// Bytes that are equal whenever the resource is: protobuf `map` fields are
/// encoded in `HashMap` order (random per map), so the version hashes the
/// resource's JSON form instead, whose objects are ordered by key. Falls back
/// to the wire bytes for a type the descriptors don't know.
fn canonical_bytes(any: &Any) -> std::borrow::Cow<'_, [u8]> {
    match crate::render::any_to_json(any).and_then(|v| Ok(serde_json::to_vec(&v)?)) {
        Ok(json) => std::borrow::Cow::Owned(json),
        Err(_) => std::borrow::Cow::Borrowed(&any.value),
    }
}

#[derive(Debug, Clone, Default, PartialEq)]
pub struct TypeResources {
    pub version: String,
    /// name → packed resource; BTreeMap keeps iteration (and hashing) ordered.
    pub resources: BTreeMap<String, Any>,
}

impl TypeResources {
    fn new(resources: BTreeMap<String, Any>) -> Self {
        let mut hasher = blake3::Hasher::new();
        for (name, any) in &resources {
            let canonical = canonical_bytes(any);
            for part in [name.as_bytes(), any.type_url.as_bytes(), &canonical] {
                hasher.update(&(part.len() as u64).to_le_bytes());
                hasher.update(part);
            }
        }
        let version = hasher.finalize().to_hex()[..16].to_owned();
        Self { version, resources }
    }

    /// Resources for a subscription: all of them for wildcard subscriptions,
    /// otherwise only the requested names that exist.
    pub fn select<'a>(&'a self, names: Option<&'a std::collections::BTreeSet<String>>) -> Vec<Any> {
        match names {
            None => self.resources.values().cloned().collect(),
            Some(names) => names
                .iter()
                .filter_map(|n| self.resources.get(n).cloned())
                .collect(),
        }
    }
}

/// Resources of every xDS type, as one Envoy receives them.
pub type View = BTreeMap<&'static str, TypeResources>;

/// One applied IR snapshot, compiled and versioned per xDS type.
///
/// `types` is what a server gets when no route names it (routes without
/// `servers`); `servers` holds the view of each server some route names
/// (those routes plus the unscoped ones). An Envoy's server is its
/// `node.cluster`.
#[derive(Debug, Clone)]
pub struct Snapshot {
    pub generation: u64,
    pub types: View,
    pub servers: BTreeMap<String, View>,
    pub ir: ir::Snapshot,
    /// Route name → its basic auth, for `authz` (looked up per request).
    pub basic_auth: std::collections::HashMap<String, ir::BasicAuth>,
}

impl Snapshot {
    /// Validates and translates the IR: once for servers no route names,
    /// once per named server.
    pub fn build(ir: ir::Snapshot) -> Result<Self, crate::translate::ValidationErrors> {
        // Everything is validated together (names unique across servers).
        crate::translate::translate(&ir)?;
        let default = crate::translate::translate(&for_server(&ir, None))?;
        let remote: std::collections::BTreeSet<String> = ir
            .remote
            .iter()
            .flat_map(|r| r.servers.iter().map(|s| s.name.clone()))
            .collect();
        let mut servers = BTreeMap::new();
        for name in server_names(&ir).into_iter().chain(remote.iter().cloned()) {
            let mut scoped = for_server(&ir, Some(&name));
            if !remote.contains(&name) {
                strip_contents(&mut scoped);
            }
            let res = crate::translate::translate(&scoped)?;
            servers.insert(name, view(res));
        }
        let mut snap = Self::new(ir, default);
        snap.servers = servers;
        Ok(snap)
    }

    /// The resources an Envoy of this server (its node.cluster) receives.
    pub fn view_for(&self, server: &str) -> &View {
        self.servers.get(server).unwrap_or(&self.types)
    }

    pub fn new(ir: ir::Snapshot, res: Resources) -> Self {
        let types = view(res);
        let basic_auth = ir
            .routes
            .iter()
            .filter_map(|r| {
                let auth = r.policy.as_ref()?.basic_auth.clone()?;
                Some((r.name.clone(), auth))
            })
            .collect();
        Self {
            generation: ir.generation,
            types,
            servers: BTreeMap::new(),
            ir,
            basic_auth,
        }
    }

    pub fn get(&self, type_url: &str) -> Option<&TypeResources> {
        self.types.get(type_url)
    }

    pub fn versions(&self) -> std::collections::HashMap<String, String> {
        self.types
            .iter()
            .map(|(t, r)| ((*t).to_owned(), r.version.clone()))
            .collect()
    }

    /// Type URLs whose version differs from `prev` (all of them when there
    /// is none), in any server's view.
    pub fn changed_since(&self, prev: Option<&Snapshot>) -> Vec<String> {
        let names: std::collections::BTreeSet<&String> = self
            .servers
            .keys()
            .chain(prev.map(|p| p.servers.keys()).into_iter().flatten())
            .collect();
        let mut changed: std::collections::BTreeSet<&'static str> =
            std::collections::BTreeSet::new();
        let pairs = std::iter::once((&self.types, prev.map(|p| &p.types))).chain(
            names
                .into_iter()
                .map(|n| (self.view_for(n), prev.map(|p| p.view_for(n)))),
        );
        for (now, before) in pairs {
            for (t, r) in now {
                if before
                    .and_then(|b| b.get(t))
                    .is_none_or(|b| b.version != r.version)
                {
                    changed.insert(t);
                }
            }
        }
        changed.into_iter().map(str::to_owned).collect()
    }
}

fn view(res: Resources) -> View {
    fn pack<T: prost::Name + prost::Message>(
        items: Vec<T>,
        name: impl Fn(&T) -> String,
    ) -> TypeResources {
        TypeResources::new(items.into_iter().map(|r| (name(&r), pack_any(r))).collect())
    }
    let mut types = BTreeMap::new();
    types.insert(types::CLUSTER, pack(res.clusters, |c| c.name.clone()));
    types.insert(
        types::ENDPOINT,
        pack(res.endpoints, |e| e.cluster_name.clone()),
    );
    types.insert(types::LISTENER, pack(res.listeners, |l| l.name.clone()));
    types.insert(types::ROUTE, pack(res.routes, |r| r.name.clone()));
    types.insert(types::SECRET, pack(res.secrets, |s| s.name.clone()));
    types
}

/// Servers named by any route.
pub fn server_names(ir: &ir::Snapshot) -> std::collections::BTreeSet<String> {
    ir.routes
        .iter()
        .flat_map(|r| r.servers.iter())
        .chain(ir.tcp_routes.iter().flat_map(|r| r.servers.iter()))
        .chain(ir.udp_routes.iter().flat_map(|r| r.servers.iter()))
        .cloned()
        .collect()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn route(base: &ir::Route, name: &str, host: &str, servers: &[&str]) -> ir::Route {
        ir::Route {
            name: name.into(),
            hosts: vec![host.into()],
            servers: servers.iter().map(|s| (*s).into()).collect(),
            ..base.clone()
        }
    }

    #[test]
    fn certificate_contents_only_in_remote_servers_views() {
        use base64::Engine as _;

        let mut ir =
            ir::snapshot_from_json(include_str!("../../tests/golden/tls.ir.json")).unwrap();
        for c in &mut ir.certificates {
            c.pem = Some(ir::CertificatePem {
                cert_chain: "CHAIN-PEM".into(),
                private_key: "SECRET-KEY-PEM".into(),
            });
        }
        ir.remote = Some(ir::RemoteAccess {
            servers: vec![ir::RemoteServer {
                name: "eu-2".into(),
                cert_sha256: "00".into(),
            }],
            ..Default::default()
        });
        let snap = Snapshot::build(ir).unwrap();
        let secrets = |v: &View| {
            v[types::SECRET]
                .resources
                .values()
                .map(|a| crate::render::any_to_json(a).unwrap().to_string())
                .collect::<String>()
        };
        let key_b64 = base64::engine::general_purpose::STANDARD.encode("SECRET-KEY-PEM");
        assert!(secrets(snap.view_for("eu-2")).contains(&key_b64));
        assert!(!secrets(snap.view_for("main")).contains(&key_b64));
        assert!(!secrets(&snap.types).contains(&key_b64));
    }

    #[test]
    fn a_route_naming_a_server_wins_there_over_an_unscoped_one() {
        let base: ir::Snapshot =
            ir::snapshot_from_json(include_str!("../../tests/golden/whoami.ir.json")).unwrap();
        let mut ir = base.clone();
        let r = &base.routes[0];
        let mut local_b = route(r, "b--shop", "shop.test", &["b"]);
        local_b.service = "demo-whoami".into();
        ir.routes = vec![route(r, "shop", "shop.test", &[]), local_b];
        let snap = Snapshot::build(ir).unwrap();
        let routes_json = |server: &str| {
            crate::render::any_to_json(
                snap.view_for(server)[types::ROUTE]
                    .resources
                    .values()
                    .next()
                    .unwrap(),
            )
            .unwrap()
            .to_string()
        };
        assert!(routes_json("b").contains("\"b--shop\"") && !routes_json("b").contains("\"shop\""));
        assert!(
            routes_json("main").contains("\"shop\"") && !routes_json("main").contains("b--shop")
        );
    }

    #[test]
    fn each_server_gets_its_routes_and_the_unscoped_ones() {
        let base: ir::Snapshot =
            ir::snapshot_from_json(include_str!("../../tests/golden/whoami.ir.json")).unwrap();
        let mut ir = base.clone();
        let r = &base.routes[0];
        ir.routes = vec![
            route(r, "everywhere", "all.test", &[]),
            route(r, "only-b", "b.test", &["b"]),
            route(r, "b-and-c", "bc.test", &["b", "c"]),
        ];
        let snap = Snapshot::build(ir).unwrap();
        let hosts = |server: &str| {
            let rds = crate::render::any_to_json(
                snap.view_for(server)[types::ROUTE]
                    .resources
                    .values()
                    .next()
                    .unwrap(),
            )
            .unwrap()
            .to_string();
            ["all.test", "b.test", "bc.test"]
                .into_iter()
                .filter(|h| rds.contains(&format!("\"{h}\"")))
                .collect::<Vec<_>>()
        };
        assert_eq!(hosts("main"), ["all.test"]);
        assert_eq!(hosts("b"), ["all.test", "b.test", "bc.test"]);
        assert_eq!(hosts("c"), ["all.test", "bc.test"]);
        assert_eq!(snap.servers.keys().collect::<Vec<_>>(), ["b", "c"]);
    }
    use envoy_types::pb::envoy::config::route::v3::{Route, RouteConfiguration, VirtualHost};
    use envoy_types::pb::google::protobuf::Empty;
    use std::collections::HashMap;

    // Two maps with the same entries, built separately, iterate (and encode)
    // in different orders; the version must not notice.
    fn route_config() -> Any {
        let mut per_filter = HashMap::new();
        for name in ["a", "b", "c", "d", "e", "f", "g", "h"] {
            per_filter.insert(
                format!("envoy.filters.http.{name}"),
                pack_any(Empty::default()),
            );
        }
        let mut route = Route::default();
        route.name = "r".into();
        route.typed_per_filter_config = per_filter;
        let mut vh = VirtualHost::default();
        vh.name = "vh".into();
        vh.domains = vec!["x".into()];
        vh.routes = vec![route];
        let mut rc = RouteConfiguration::default();
        rc.name = "web".into();
        rc.virtual_hosts = vec![vh];
        pack_any(rc)
    }

    #[test]
    fn version_ignores_map_encoding_order() {
        let versions: std::collections::HashSet<String> = (0..20)
            .map(|_| {
                TypeResources::new(BTreeMap::from([("web".to_owned(), route_config())])).version
            })
            .collect();
        assert_eq!(versions.len(), 1, "same content, same version");
        let raw: std::collections::HashSet<Vec<u8>> =
            (0..20).map(|_| route_config().value).collect();
        assert!(
            raw.len() > 1,
            "the wire bytes do differ, so the test means something"
        );
    }
}
