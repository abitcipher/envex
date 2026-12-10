//! Per-route policies (`ir::RoutePolicy`) → Envoy.
//!
//! Every listener carries the same HTTP filter chain, whatever the routes
//! use ([`http_filters`]): attaching a policy changes only RDS, never LDS,
//! so open connections are never drained for it. Each filter does nothing
//! unless a route enables it in `typed_per_filter_config` ([`apply`]).
//! Header rules use the route's own fields.
//!
//! Order: CORS (answers preflights first), RBAC (IP allow-list, before
//! anything spends effort on a refused client), local rate limit (also
//! against password guessing), ext_authz (basic auth, asked of xds_server:
//! see `crate::authz`), Lua forward auth (`forward_auth`), compressor,
//! router.

use std::collections::HashMap;

use envoy_types::pb::envoy::config::core::v3::{
    ApiVersion, CidrRange, DataSource, GrpcService, HeaderValue, HeaderValueOption, KeyValueAppend,
    KeyValueMutation, KeyValuePair, RuntimeFractionalPercent, TypedExtensionConfig, data_source,
    grpc_service::{EnvoyGrpc, TargetSpecifier},
    header_value_option::HeaderAppendAction,
    key_value_append::KeyValueAppendAction,
};
use envoy_types::pb::envoy::config::rbac::v3::{
    Permission, Policy, Principal, Rbac as RbacRules, permission, principal, rbac::Action,
};
use envoy_types::pb::envoy::config::route::v3::{FilterConfig, Route};
use envoy_types::pb::envoy::extensions::compression::gzip::compressor::v3::Gzip;
use envoy_types::pb::envoy::extensions::filters::http::compressor::v3::{
    Compressor, CompressorOverrides, CompressorPerRoute, compressor_per_route,
};
use envoy_types::pb::envoy::extensions::filters::http::cors::v3::{Cors, CorsPolicy};
use envoy_types::pb::envoy::extensions::filters::http::ext_authz::v3::{
    CheckSettings, ExtAuthz, ExtAuthzPerRoute, ext_authz, ext_authz_per_route,
};
use envoy_types::pb::envoy::extensions::filters::http::header_mutation::v3::{
    HeaderMutation, HeaderMutationPerRoute, Mutations,
};
use envoy_types::pb::envoy::extensions::filters::http::local_ratelimit::v3::LocalRateLimit;
use envoy_types::pb::envoy::extensions::filters::http::lua::v3::{Lua, LuaPerRoute, lua_per_route};
use envoy_types::pb::envoy::extensions::filters::http::rbac::v3::{Rbac, RbacPerRoute};
use envoy_types::pb::envoy::extensions::filters::http::router::v3::Router;
use envoy_types::pb::envoy::extensions::filters::network::http_connection_manager::v3::{
    HttpFilter, http_filter,
};
use envoy_types::pb::envoy::r#type::matcher::v3::ListStringMatcher;
use envoy_types::pb::envoy::r#type::matcher::v3::{StringMatcher, string_matcher::MatchPattern};
use envoy_types::pb::envoy::r#type::v3::{FractionalPercent, TokenBucket, fractional_percent};
use envoy_types::pb::envoy::r#type::v3::{HttpStatus, StatusCode};
use envoy_types::pb::google::protobuf::{Any, BoolValue, UInt32Value, Value, value};
use envoy_types::util::pack_any;

use super::{XDS_CLUSTER, millis};
use crate::ir;

pub const CORS: &str = "envoy.filters.http.cors";
pub const RBAC: &str = "envoy.filters.http.rbac";
pub const RATE_LIMIT: &str = "envoy.filters.http.local_ratelimit";
pub const AUTHZ: &str = "envoy.filters.http.ext_authz";
pub const FORWARD_AUTH: &str = "envex.forward_auth";
pub const STRIP_SIGNIN: &str = "envex.strip_signin";
pub const TRANSFORM: &str = "envoy.filters.http.header_mutation";
pub const MIDDLEWARE: &str = "envex.middleware";
pub const COMPRESSOR: &str = "envoy.filters.http.compressor";
pub const ROUTER: &str = "envoy.filters.http.router";

/// The HTTP filter chain of every listener.
pub fn http_filters() -> Vec<HttpFilter> {
    vec![
        // No policy: CORS headers are left alone.
        filter(CORS, pack_any(Cors::default()), false),
        // No rules: nothing is enforced.
        filter(RBAC, pack_any(Rbac::default()), false),
        // No token bucket: no limit, until a route sets one.
        filter(
            RATE_LIMIT,
            pack_any(msg!(LocalRateLimit {
                stat_prefix: "envex_rate_limit".into()
            })),
            false,
        ),
        // Off unless a route turns it on (basic auth).
        filter(AUTHZ, pack_any(ext_authz()), true),
        // Off unless a route turns it on (forward auth).
        filter(
            FORWARD_AUTH,
            pack_any(super::forward_auth::lua_filter()),
            true,
        ),
        // Always on: apps never see the envex sign-in cookie.
        filter(
            STRIP_SIGNIN,
            pack_any(super::forward_auth::strip_signin_filter()),
            false,
        ),
        // Off unless a route turns it on (query parameters set/removed);
        // after auth, so only allowed requests are changed.
        filter(TRANSFORM, pack_any(HeaderMutation::default()), true),
        // Off unless a route has Lua middleware (its script per route).
        filter(
            MIDDLEWARE,
            pack_any(msg!(Lua {
                stat_prefix: "envex_middleware".into()
            })),
            true,
        ),
        // Wasm middleware slots: pass-through until a route fills one.
        filter(
            &super::wasm::slot_name(0),
            pack_any(super::wasm::slot()),
            false,
        ),
        filter(
            &super::wasm::slot_name(1),
            pack_any(super::wasm::slot()),
            false,
        ),
        filter(
            &super::wasm::slot_name(2),
            pack_any(super::wasm::slot()),
            false,
        ),
        filter(
            &super::wasm::slot_name(3),
            pack_any(super::wasm::slot()),
            false,
        ),
        // Off unless a route turns it on.
        filter(COMPRESSOR, pack_any(compressor()), true),
        filter(ROUTER, pack_any(Router::default()), false),
    ]
}

/// A route's middleware script, as per-route config that turns the filter on.
pub fn middleware(script: &str) -> Any {
    pack_any(msg!(FilterConfig {
        config: Some(pack_any(msg!(LuaPerRoute {
            r#override: Some(lua_per_route::Override::SourceCode(msg!(DataSource {
                specifier: Some(data_source::Specifier::InlineString(script.to_owned())),
            }))),
        }))),
    }))
}

/// Query parameters set (overwrite or add) and removed, as per-route config
/// that also turns the filter on. Values are already in Envoy's format.
fn query_mutations(p: &ir::RoutePolicy) -> Any {
    let set = p.query_set.iter().map(|q| {
        msg!(KeyValueMutation {
            append: Some(msg!(KeyValueAppend {
                record: Some(msg!(KeyValuePair {
                    key: q.name.clone(),
                    value: Some(msg!(Value {
                        kind: Some(value::Kind::StringValue(q.value.clone()))
                    })),
                })),
                action: KeyValueAppendAction::OverwriteIfExistsOrAdd as i32,
            })),
        })
    });
    let remove = p.query_remove.iter().map(|name| {
        msg!(KeyValueMutation {
            remove: name.clone()
        })
    });
    pack_any(msg!(FilterConfig {
        config: Some(pack_any(msg!(HeaderMutationPerRoute {
            mutations: Some(msg!(Mutations {
                query_parameter_mutations: set.chain(remove).collect(),
            })),
        }))),
    }))
}

fn filter(name: &str, config: Any, disabled: bool) -> HttpFilter {
    msg!(HttpFilter {
        name: name.into(),
        config_type: Some(http_filter::ConfigType::TypedConfig(config)),
        disabled: disabled,
    })
}

/// Asks xds_server (`crate::authz`) over the bootstrap's xDS cluster. If
/// it can't answer, the request is refused (503), never let through. Only
/// the Authorization header is sent along.
fn ext_authz() -> ExtAuthz {
    msg!(ExtAuthz {
        services: Some(ext_authz::Services::GrpcService(msg!(GrpcService {
            target_specifier: Some(TargetSpecifier::EnvoyGrpc(msg!(EnvoyGrpc {
                cluster_name: XDS_CLUSTER.into(),
            }))),
            timeout: Some(millis(3_000)),
        }))),
        transport_api_version: ApiVersion::V3 as i32,
        failure_mode_allow: false,
        status_on_error: Some(msg!(HttpStatus {
            code: StatusCode::ServiceUnavailable as i32
        })),
        allowed_headers: Some(msg!(ListStringMatcher {
            patterns: vec![msg!(StringMatcher {
                match_pattern: Some(MatchPattern::Exact("authorization".into()))
            })],
        })),
        stat_prefix: "envex_auth".into(),
    })
}

fn compressor() -> Compressor {
    msg!(Compressor {
        compressor_library: Some(msg!(TypedExtensionConfig {
            name: "gzip".into(),
            typed_config: Some(pack_any(Gzip::default())),
        })),
    })
}

/// Applies a route's policy to the Envoy route (and to its idempotent twin,
/// which is cloned from it afterwards).
pub fn apply(route: &mut Route, ir_route: &str, p: &ir::RoutePolicy) {
    route.request_headers_to_add = header_options(&p.request_headers_set);
    route
        .request_headers_to_remove
        .clone_from(&p.request_headers_remove);
    route.response_headers_to_add = header_options(&p.response_headers_set);
    route
        .response_headers_to_remove
        .clone_from(&p.response_headers_remove);

    let mut per_filter: HashMap<String, Any> = HashMap::new();
    if !p.query_set.is_empty() || !p.query_remove.is_empty() {
        per_filter.insert(TRANSFORM.into(), query_mutations(p));
    }
    if let Some(c) = &p.cors {
        per_filter.insert(CORS.into(), pack_any(cors(c)));
    }
    if let Some(allow) = &p.ip_allow {
        per_filter.insert(RBAC.into(), pack_any(ip_allow(allow)));
    }
    if let Some(rl) = &p.rate_limit {
        per_filter.insert(RATE_LIMIT.into(), pack_any(rate_limit(rl)));
    }
    if p.basic_auth.is_some() {
        // Turns on ext_authz, naming the route so xds_server knows which
        // users apply. A single-entry map: deterministic encoding.
        let context = HashMap::from([(crate::authz::ROUTE_KEY.to_owned(), ir_route.to_owned())]);
        per_filter.insert(
            AUTHZ.into(),
            pack_any(msg!(FilterConfig {
                config: Some(pack_any(msg!(ExtAuthzPerRoute {
                    r#override: Some(ext_authz_per_route::Override::CheckSettings(msg!(
                        CheckSettings {
                            context_extensions: context,
                        }
                    ))),
                }))),
            })),
        );
    }
    if let Some(fa) = &p.forward_auth
        && let Some(config) = super::forward_auth::per_route(fa)
    {
        per_filter.insert(FORWARD_AUTH.into(), config);
    }
    if p.compress {
        // Turns on the filter that the chain has disabled by default.
        per_filter.insert(
            COMPRESSOR.into(),
            pack_any(msg!(FilterConfig {
                config: Some(pack_any(msg!(CompressorPerRoute {
                    r#override: Some(compressor_per_route::Override::Overrides(
                        CompressorOverrides::default()
                    )),
                }))),
            })),
        );
    }
    route.typed_per_filter_config = per_filter;
}

fn header_options(headers: &[ir::HeaderValue]) -> Vec<HeaderValueOption> {
    headers
        .iter()
        .map(|h| {
            msg!(HeaderValueOption {
                header: Some(msg!(HeaderValue {
                    key: h.name.clone(),
                    value: h.value.clone(),
                })),
                append_action: if h.append {
                    HeaderAppendAction::AppendIfExistsOrAdd
                } else {
                    HeaderAppendAction::OverwriteIfExistsOrAdd
                } as i32,
            })
        })
        .collect()
}

fn cors(c: &ir::Cors) -> CorsPolicy {
    let origins = c
        .origins
        .iter()
        .map(|o| {
            let pattern = if o == "*" {
                MatchPattern::Prefix(String::new())
            } else {
                MatchPattern::Exact(o.clone())
            };
            msg!(StringMatcher {
                match_pattern: Some(pattern)
            })
        })
        .collect();
    msg!(CorsPolicy {
        allow_origin_string_match: origins,
        allow_methods: c.methods.join(","),
        allow_headers: c.headers.join(","),
        expose_headers: c.expose_headers.join(","),
        max_age: if c.max_age_s > 0 {
            c.max_age_s.to_string()
        } else {
            String::new()
        },
        allow_credentials: c.credentials.then(|| msg!(BoolValue { value: true })),
    })
}

/// One ALLOW policy whose principals are the networks: a client matching
/// none of them gets 403. `remote_ip` is the client address as Envoy sees
/// it (with `use_remote_address`, the TCP peer).
fn ip_allow(allow: &ir::IpAllow) -> RbacPerRoute {
    let principals = allow
        .cidrs
        .iter()
        .filter_map(|c| cidr_range(c))
        .map(|range| {
            msg!(Principal {
                identifier: Some(principal::Identifier::RemoteIp(range)),
            })
        })
        .collect();
    // A single-entry map: deterministic encoding.
    let policies = HashMap::from([(
        "ip-allow".to_owned(),
        msg!(Policy {
            permissions: vec![msg!(Permission {
                rule: Some(permission::Rule::Any(true)),
            })],
            principals: principals,
        }),
    )]);
    msg!(RbacPerRoute {
        rbac: Some(msg!(Rbac {
            rules: Some(msg!(RbacRules {
                action: Action::Allow as i32,
                policies: policies,
            })),
        })),
    })
}

/// "10.0.0.0/8" → CidrRange. Validated earlier (`validate`), so `None`
/// only for input that never passes validation.
pub fn cidr_range(c: &str) -> Option<CidrRange> {
    let (addr, len) = c.split_once('/')?;
    let len: u32 = len.parse().ok()?;
    addr.parse::<std::net::IpAddr>().ok()?;
    Some(msg!(CidrRange {
        address_prefix: addr.to_owned(),
        prefix_len: Some(msg!(UInt32Value { value: len })),
    }))
}

fn rate_limit(rl: &ir::RateLimit) -> LocalRateLimit {
    let always = || {
        msg!(RuntimeFractionalPercent {
            default_value: Some(msg!(FractionalPercent {
                numerator: 100,
                denominator: fractional_percent::DenominatorType::Hundred as i32,
            })),
            runtime_key: String::new(),
        })
    };
    msg!(LocalRateLimit {
        stat_prefix: "envex_rate_limit".into(),
        token_bucket: Some(msg!(TokenBucket {
            max_tokens: rl.burst.max(rl.requests),
            tokens_per_fill: Some(msg!(UInt32Value { value: rl.requests })),
            fill_interval: Some(millis(rl.per_seconds.saturating_mul(1000))),
        })),
        filter_enabled: Some(always()),
        filter_enforced: Some(always()),
        enable_retry_after_header: true,
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn chain_order_and_defaults() {
        let names: Vec<_> = http_filters().iter().map(|f| f.name.clone()).collect();
        assert_eq!(
            names,
            [
                CORS,
                RBAC,
                RATE_LIMIT,
                AUTHZ,
                FORWARD_AUTH,
                STRIP_SIGNIN,
                TRANSFORM,
                MIDDLEWARE,
                "envex.wasm.1",
                "envex.wasm.2",
                "envex.wasm.3",
                "envex.wasm.4",
                COMPRESSOR,
                ROUTER
            ]
        );
        let disabled: Vec<_> = http_filters().iter().map(|f| f.disabled).collect();
        assert_eq!(
            disabled,
            [
                false, false, false, true, true, false, true, true, false, false, false, false,
                true, false
            ]
        );
    }

    #[test]
    fn query_parameters_turn_the_transform_filter_on() {
        let mut route = msg!(Route { name: "r".into() });
        let p = ir::RoutePolicy {
            query_set: vec![ir::HeaderValue {
                name: "db".into(),
                value: "%REQ(x-db)%".into(),
                append: false,
            }],
            query_remove: vec!["debug".into()],
            ..Default::default()
        };
        apply(&mut route, "r", &p);
        let any = route
            .typed_per_filter_config
            .get(TRANSFORM)
            .expect("per-route config");
        let fc = <FilterConfig as prost::Message>::decode(any.value.as_slice()).unwrap();
        let hm =
            <HeaderMutationPerRoute as prost::Message>::decode(fc.config.unwrap().value.as_slice())
                .unwrap();
        let ms = hm.mutations.unwrap().query_parameter_mutations;
        assert_eq!(ms.len(), 2);
        assert_eq!(
            ms[0].append.as_ref().unwrap().record.as_ref().unwrap().key,
            "db"
        );
        assert_eq!(ms[1].remove, "debug");
    }

    #[test]
    fn route_gets_headers_and_per_filter_configs() {
        let p = ir::RoutePolicy {
            request_headers_set: vec![
                ir::HeaderValue {
                    name: "x-env".into(),
                    value: "prod".into(),
                    append: false,
                },
                ir::HeaderValue {
                    name: "x-tag".into(),
                    value: "a".into(),
                    append: true,
                },
            ],
            response_headers_remove: vec!["server".into()],
            ip_allow: Some(ir::IpAllow {
                cidrs: vec!["10.0.0.0/8".into(), "2001:db8::/32".into()],
            }),
            cors: Some(ir::Cors {
                origins: vec!["*".into()],
                ..Default::default()
            }),
            rate_limit: Some(ir::RateLimit {
                requests: 10,
                per_seconds: 60,
                burst: 20,
            }),
            compress: true,
            ..Default::default()
        };
        let mut route = Route::default();
        apply(&mut route, "r", &p);
        assert_eq!(route.request_headers_to_add.len(), 2);
        assert_eq!(
            route.request_headers_to_add[1].append_action,
            HeaderAppendAction::AppendIfExistsOrAdd as i32
        );
        assert_eq!(route.response_headers_to_remove, ["server"]);
        let mut keys: Vec<_> = route.typed_per_filter_config.keys().cloned().collect();
        keys.sort();
        assert_eq!(keys, [COMPRESSOR, CORS, RATE_LIMIT, RBAC]);

        let rl = rate_limit(p.rate_limit.as_ref().unwrap());
        let bucket = rl.token_bucket.unwrap();
        assert_eq!(
            (bucket.max_tokens, bucket.tokens_per_fill.unwrap().value),
            (20, 10)
        );
        assert_eq!(bucket.fill_interval.unwrap().seconds, 60);

        let rbac = ip_allow(p.ip_allow.as_ref().unwrap());
        let rules = rbac.rbac.unwrap().rules.unwrap();
        assert_eq!(rules.policies["ip-allow"].principals.len(), 2);
    }

    #[test]
    fn empty_policy_changes_nothing() {
        let mut route = Route::default();
        apply(&mut route, "r", &ir::RoutePolicy::default());
        assert_eq!(route, Route::default());
    }
}
