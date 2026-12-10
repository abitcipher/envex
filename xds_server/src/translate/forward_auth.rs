//! Forward auth (`ir::ForwardAuth`) → Envoy: a Lua filter (the script in
//! `forward_auth.lua`) that asks the auth service before the request goes
//! on, and one cluster per auth service origin.
//!
//! Envoy's ext_authz HTTP mode is not used: it treats only `200` as
//! "allowed" (oauth2-proxy answers `202`) and doesn't send the original
//! method and URI, which Authelia and Authentik need. Envoy itself makes the
//! request because it is the one on the app network; xds_server isn't.

use std::collections::{BTreeMap, HashMap};

use envoy_types::pb::envoy::config::cluster::v3::{
    Cluster,
    cluster::{ClusterDiscoveryType, DiscoveryType, DnsLookupFamily, LbPolicy},
};
use envoy_types::pb::envoy::config::core::v3::{DataSource, data_source};
use envoy_types::pb::envoy::config::endpoint::v3::{
    ClusterLoadAssignment, Endpoint, LbEndpoint, LocalityLbEndpoints, lb_endpoint::HostIdentifier,
};
use envoy_types::pb::envoy::config::route::v3::FilterConfig;
use envoy_types::pb::envoy::extensions::filters::http::lua::v3::{Lua, LuaPerRoute};
use envoy_types::pb::google::protobuf::{Any, ListValue, Struct, Value, value::Kind};
use envoy_types::util::pack_any;

use super::listener::socket_address;
use super::millis;
use crate::ir;

pub const SCRIPT: &str = include_str!("forward_auth.lua");
pub const DEFAULT_TIMEOUT_MS: u32 = 5_000;

/// An auth service URL, split up.
#[derive(Debug, Clone, PartialEq, Eq, PartialOrd, Ord)]
pub struct AuthUrl {
    pub tls: bool,
    pub host: String,
    pub port: u32,
    /// Path and query, starting with '/'.
    pub path: String,
}

impl AuthUrl {
    /// `http(s)://host[:port][/path][?query]`; no user info, no fragment,
    /// host a DNS name (Docker's may contain `_`) or IPv4 address.
    pub fn parse(url: &str) -> Option<Self> {
        let (tls, rest) = if let Some(r) = url.strip_prefix("https://") {
            (true, r)
        } else {
            (false, url.strip_prefix("http://")?)
        };
        let (authority, path) = match rest.find(['/', '?']) {
            Some(i) if rest.as_bytes()[i] == b'/' => (&rest[..i], rest[i..].to_owned()),
            Some(i) => (&rest[..i], format!("/{}", &rest[i..])),
            None => (rest, "/".to_owned()),
        };
        if path.contains('#') || path.contains(char::is_whitespace) {
            return None;
        }
        let (host, port) = match authority.rsplit_once(':') {
            Some((h, p)) => (
                h,
                p.parse::<u32>().ok().filter(|p| (1..=65535).contains(p))?,
            ),
            None => (authority, if tls { 443 } else { 80 }),
        };
        let host_ok = !host.is_empty()
            && host.len() <= 253
            && host
                .bytes()
                .all(|b| b.is_ascii_alphanumeric() || b"._-".contains(&b))
            && !host.starts_with(['.', '-']);
        host_ok.then(|| Self {
            tls,
            host: host.to_ascii_lowercase(),
            port,
            path,
        })
    }

    /// Cluster for this origin (scheme, host, port).
    pub fn cluster_name(&self) -> String {
        let scheme = if self.tls { "https" } else { "http" };
        format!("envex-auth-{scheme}-{}-{}", self.host, self.port)
    }

    /// Host header for the auth request.
    pub fn authority(&self) -> String {
        let default = if self.tls { 443 } else { 80 };
        if self.port == default {
            self.host.clone()
        } else {
            format!("{}:{}", self.host, self.port)
        }
    }
}

/// Cookie of envex sign-in for apps (control plane `Envex.SignIn`).
pub const SIGNIN_COOKIE: &str = "envex_signin";

/// Removes the envex sign-in cookie from every request, after forward auth
/// has seen it. It is set for the whole domain, so browsers send it to every
/// app; no app may read it (and replay it against the protected ones).
pub fn strip_signin_filter() -> Lua {
    let script = format!(
        r#"local NAME = "{SIGNIN_COOKIE}="
function envoy_on_request(handle)
  local h = handle:headers()
  local n = h:getNumValues("cookie")
  if n == 0 then return end
  local seen, kept = false, {{}}
  for i = 0, n - 1 do
    for part in string.gmatch(h:getAtIndex("cookie", i), "[^;]+") do
      part = string.gsub(part, "^%s+", "")
      if string.sub(part, 1, #NAME) == NAME then
        seen = true
      elseif part ~= "" then
        kept[#kept + 1] = part
      end
    end
  end
  if not seen then return end
  h:remove("cookie")
  if #kept > 0 then h:add("cookie", table.concat(kept, "; ")) end
end
"#
    );
    msg!(Lua {
        default_source_code: Some(msg!(DataSource {
            specifier: Some(data_source::Specifier::InlineString(script)),
        })),
        stat_prefix: "envex_strip_signin".into(),
    })
}

/// The Lua filter in every listener's chain (disabled unless a route turns
/// it on).
pub fn lua_filter() -> Lua {
    msg!(Lua {
        default_source_code: Some(msg!(DataSource {
            specifier: Some(data_source::Specifier::InlineString(SCRIPT.into())),
        })),
        stat_prefix: "envex_forward_auth".into(),
    })
}

/// Per-route config that turns the filter on with this route's settings.
pub fn per_route(fa: &ir::ForwardAuth) -> Option<Any> {
    let url = AuthUrl::parse(&fa.url)?;
    let s = |v: String| {
        msg!(Value {
            kind: Some(Kind::StringValue(v))
        })
    };
    let timeout = if fa.timeout_ms == 0 {
        DEFAULT_TIMEOUT_MS
    } else {
        fa.timeout_ms
    };
    let fields = HashMap::from([
        ("cluster".to_owned(), s(url.cluster_name())),
        ("authority".to_owned(), s(url.authority())),
        ("path".to_owned(), s(url.path.clone())),
        (
            "timeout_ms".to_owned(),
            msg!(Value {
                kind: Some(Kind::NumberValue(f64::from(timeout)))
            }),
        ),
        (
            "response_headers".to_owned(),
            msg!(Value {
                kind: Some(Kind::ListValue(msg!(ListValue {
                    values: fa.response_headers.iter().cloned().map(s).collect()
                })))
            }),
        ),
    ]);
    Some(pack_any(msg!(FilterConfig {
        config: Some(pack_any(msg!(LuaPerRoute {
            filter_context: Some(msg!(Struct { fields: fields })),
        }))),
    })))
}

/// One cluster per auth service origin used by any route.
pub fn clusters(routes: &[ir::Route]) -> Vec<Cluster> {
    let origins: BTreeMap<String, AuthUrl> = routes
        .iter()
        .filter_map(|r| r.policy.as_ref()?.forward_auth.as_ref())
        .filter_map(|fa| AuthUrl::parse(&fa.url))
        .map(|u| (u.cluster_name(), u))
        .collect();
    origins.into_values().map(|u| cluster(&u)).collect()
}

fn cluster(url: &AuthUrl) -> Cluster {
    let name = url.cluster_name();
    let ip = url.host.parse::<std::net::Ipv4Addr>().is_ok();
    let kind = if ip {
        DiscoveryType::Static
    } else {
        DiscoveryType::StrictDns
    };
    msg!(Cluster {
        name: name.clone(),
        connect_timeout: Some(millis(2_000)),
        cluster_discovery_type: Some(ClusterDiscoveryType::Type(kind as i32)),
        // App containers resolve through Docker's DNS; the internet too.
        dns_lookup_family: DnsLookupFamily::V4Preferred as i32,
        lb_policy: LbPolicy::RoundRobin as i32,
        load_assignment: Some(msg!(ClusterLoadAssignment {
            cluster_name: name,
            endpoints: vec![msg!(LocalityLbEndpoints {
                lb_endpoints: vec![msg!(LbEndpoint {
                    host_identifier: Some(HostIdentifier::Endpoint(msg!(Endpoint {
                        address: Some(socket_address(&url.host, url.port)),
                    }))),
                })],
            })],
        })),
        transport_socket: url
            .tls
            .then(|| super::cluster::upstream_tls(&url.host, true, &[])),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_urls() {
        let u = AuthUrl::parse("http://authelia:9091/api/authz/forward-auth").unwrap();
        assert_eq!(
            (u.tls, u.host.as_str(), u.port, u.path.as_str()),
            (false, "authelia", 9091, "/api/authz/forward-auth")
        );
        assert_eq!(u.authority(), "authelia:9091");
        assert_eq!(u.cluster_name(), "envex-auth-http-authelia-9091");

        let u = AuthUrl::parse("https://Auth.Example.com?x=1").unwrap();
        assert_eq!(
            (u.port, u.path.as_str(), u.authority().as_str()),
            (443, "/?x=1", "auth.example.com")
        );

        for bad in [
            "ftp://x/",
            "http://",
            "http://u:p@host/",
            "http://host:0/",
            "http://host:99999/",
            "http://ho st/",
            "http://host/a#b",
            "http://[::1]/",
            "authelia:9091",
        ] {
            assert_eq!(AuthUrl::parse(bad), None, "{bad}");
        }
    }

    #[test]
    fn one_cluster_per_origin_with_tls_when_https() {
        let route = |url: &str| ir::Route {
            policy: Some(ir::RoutePolicy {
                forward_auth: Some(ir::ForwardAuth {
                    url: url.into(),
                    ..Default::default()
                }),
                ..Default::default()
            }),
            ..Default::default()
        };
        let cs = clusters(&[
            route("http://authelia:9091/a"),
            route("http://authelia:9091/b"),
            route("https://auth.example.com/check"),
        ]);
        let names: Vec<_> = cs.iter().map(|c| c.name.as_str()).collect();
        assert_eq!(
            names,
            [
                "envex-auth-http-authelia-9091",
                "envex-auth-https-auth.example.com-443"
            ]
        );
        assert!(cs[0].transport_socket.is_none());
        assert!(cs[1].transport_socket.is_some());
    }
}
