//! Routes → one RouteConfiguration per entrypoint, with one VirtualHost per
//! domain. Envoy requires each domain to appear in only one virtual host, so
//! routes that share a host are merged and ordered by specificity.

use std::collections::BTreeMap;

use envoy_types::pb::envoy::config::core::v3::{DataSource, RuntimeFractionalPercent, data_source};
use envoy_types::pb::envoy::config::route::v3::{
    DirectResponseAction, HeaderMatcher, QueryParameterMatcher, RedirectAction, RetryPolicy, Route,
    RouteAction, RouteConfiguration, RouteMatch, VirtualHost,
    header_matcher::HeaderMatchSpecifier,
    query_parameter_matcher::QueryParameterMatchSpecifier,
    redirect_action::{PathRewriteSpecifier, RedirectResponseCode, SchemeRewriteSpecifier},
    retry_policy::{RetryHostPredicate, retry_host_predicate},
    route,
    route_action::{ClusterSpecifier, HostRewriteSpecifier, RequestMirrorPolicy},
    route_match::PathSpecifier,
};
use envoy_types::pb::envoy::extensions::retry::host::previous_hosts::v3::PreviousHostsPredicate;
use envoy_types::pb::envoy::r#type::matcher::v3::{
    RegexMatchAndSubstitute, RegexMatcher, StringMatcher, string_matcher::MatchPattern,
};
use envoy_types::pb::envoy::r#type::v3::{FractionalPercent, fractional_percent};
use envoy_types::pb::google::protobuf::UInt32Value;
use envoy_types::util::pack_any;

use super::{DEFAULT_ROUTE_TIMEOUT_MS, millis, or_default, route_config_name};
use crate::ir::{self, path_match::Kind};

const CATCH_ALL: &str = "*";

/// On HTTPS entrypoints only routes with a certificate are served. On plain
/// HTTP entrypoints `https_redirect` routes redirect, and ACME challenge
/// answers come before everything else.
pub fn route_configuration(
    ep: &ir::Entrypoint,
    routes: &[ir::Route],
    challenges: &[ir::HttpChallenge],
) -> RouteConfiguration {
    let https = ep.protocol() == ir::EntrypointProtocol::Https;
    let redirect = !https;
    // domain → routes (with their IR index, the final tie-breaker)
    let mut by_domain: BTreeMap<String, Vec<(usize, &ir::Route)>> = BTreeMap::new();
    for (idx, r) in routes.iter().enumerate() {
        if !r.entrypoints.is_empty() && !r.entrypoints.iter().any(|e| e == &ep.name) {
            continue;
        }
        if https && r.certificate.is_empty() {
            continue;
        }
        for host in &r.hosts {
            by_domain
                .entry(host.to_ascii_lowercase())
                .or_default()
                .push((idx, r));
        }
    }

    let catch_all = by_domain.remove(CATCH_ALL).unwrap_or_default();
    let mut virtual_hosts: Vec<VirtualHost> = by_domain
        .into_iter()
        .map(|(domain, mut rs)| {
            rs.sort_by_key(|(idx, r)| specificity(*idx, r));
            msg!(VirtualHost {
                name: domain.clone(),
                domains: vec![domain],
                routes: rs
                    .into_iter()
                    .flat_map(|(_, r)| routes_for(r, redirect))
                    .collect(),
                retry_policy: Some(safe_retries()),
            })
        })
        .collect();

    // Catch-all vhost: explicit "*" routes first, then a 404 that names envex,
    // so a missing route is obvious and not mistaken for an app error.
    let mut fallback = catch_all;
    fallback.sort_by_key(|(idx, r)| specificity(*idx, r));
    let mut fallback_routes: Vec<Route> = fallback
        .into_iter()
        .flat_map(|(_, r)| routes_for(r, redirect))
        .collect();
    fallback_routes.push(not_found());
    virtual_hosts.push(msg!(VirtualHost {
        name: "envex-fallback".into(),
        domains: vec![CATCH_ALL.into()],
        routes: fallback_routes,
        retry_policy: Some(safe_retries()),
    }));

    if !https {
        add_challenges(&mut virtual_hosts, challenges);
    }

    msg!(RouteConfiguration {
        name: route_config_name(&ep.name),
        virtual_hosts: virtual_hosts
    })
}

pub const ACME_CHALLENGE_PREFIX: &str = "/.well-known/acme-challenge/";

/// Puts each challenge answer first in every virtual host Envoy could pick
/// for its host: the exact one, a matching wildcard, and the catch-all.
fn add_challenges(vhosts: &mut [VirtualHost], challenges: &[ir::HttpChallenge]) {
    for vh in vhosts.iter_mut() {
        let answers: Vec<Route> = challenges
            .iter()
            .filter(|c| vh.domains.iter().any(|d| domain_matches(d, &c.host)))
            .map(challenge_route)
            .collect();
        vh.routes.splice(0..0, answers);
    }
}

fn domain_matches(domain: &str, host: &str) -> bool {
    let host = host.to_ascii_lowercase();
    domain == CATCH_ALL
        || domain == host
        || domain
            .strip_prefix('*')
            .is_some_and(|suffix| suffix.starts_with('.') && host.ends_with(suffix))
}

fn challenge_route(c: &ir::HttpChallenge) -> Route {
    msg!(Route {
        name: format!("acme:{}", c.host),
        r#match: Some(msg!(RouteMatch {
            path_specifier: Some(PathSpecifier::Path(format!(
                "{ACME_CHALLENGE_PREFIX}{}",
                c.token
            )))
        })),
        action: Some(route::Action::DirectResponse(msg!(DirectResponseAction {
            status: 200,
            body: Some(msg!(DataSource {
                specifier: Some(data_source::Specifier::InlineString(
                    c.key_authorization.clone()
                )),
            })),
        }))),
    })
}

/// Sort key: exact < regex < longer prefix < shorter prefix; then a method
/// match, more header matches, more query matches (Gateway API precedence);
/// then higher priority; then IR order. See docs/LABELS.md "Resolution
/// rules".
fn specificity(idx: usize, r: &ir::Route) -> impl Ord + use<> {
    use std::cmp::Reverse;
    let (rank, len) = match path_kind(r) {
        Kind::Exact(p) => (0u8, p.len()),
        Kind::Regex(_) => (1, 0),
        Kind::Prefix(p) => (2, p.len()),
    };
    (
        rank,
        Reverse(len),
        r.method.is_empty(),
        Reverse(r.headers.len()),
        Reverse(r.query.len()),
        Reverse(r.priority),
        idx,
    )
}

fn string_matcher(m: &ir::ValueMatch) -> StringMatcher {
    msg!(StringMatcher {
        match_pattern: Some(if m.regex {
            MatchPattern::SafeRegex(msg!(RegexMatcher {
                regex: m.value.clone()
            }))
        } else {
            MatchPattern::Exact(m.value.clone())
        }),
    })
}

fn header_matcher(name: &str, m: StringMatcher) -> HeaderMatcher {
    msg!(HeaderMatcher {
        name: name.to_owned(),
        header_match_specifier: Some(HeaderMatchSpecifier::StringMatch(m)),
    })
}

/// The route's header, query and method matches.
fn request_matches(r: &ir::Route) -> (Vec<HeaderMatcher>, Vec<QueryParameterMatcher>) {
    let mut headers: Vec<HeaderMatcher> = r
        .headers
        .iter()
        .map(|h| header_matcher(&h.name, string_matcher(h)))
        .collect();
    if !r.method.is_empty() {
        headers.push(header_matcher(
            ":method",
            msg!(StringMatcher {
                match_pattern: Some(MatchPattern::Exact(r.method.clone())),
            }),
        ));
    }
    let query = r
        .query
        .iter()
        .map(|q| {
            msg!(QueryParameterMatcher {
                name: q.name.clone(),
                query_parameter_match_specifier: Some(QueryParameterMatchSpecifier::StringMatch(
                    string_matcher(q)
                )),
            })
        })
        .collect();
    (headers, query)
}

fn path_kind(r: &ir::Route) -> Kind {
    r.path
        .as_ref()
        .and_then(|m| m.kind.clone())
        .unwrap_or_else(|| Kind::Prefix("/".into()))
}

/// Name suffix of a route's idempotent twin. Telemetry folds it back into
/// the route (`telemetry::access_log`).
pub const IDEMPOTENT_SUFFIX: &str = "/idempotent";

/// Header value that marks idempotent requests (safe to send twice).
const IDEMPOTENT_METHODS: &str = "^(GET|HEAD|OPTIONS)$";

/// One IR route becomes two Envoy routes with the same path match:
/// 1. idempotent methods only, retrying also on `reset` (the upstream closed
///    a connection with the request in flight, e.g. a replica that exits on
///    SIGTERM while Envoy reuses a pooled keep-alive connection);
/// 2. every other method, with the virtual host's safe retries only.
///
/// Envoy allows one retry policy per route, hence the twin. Redirects (on
/// plain HTTP entrypoints) need no twin.
fn routes_for(r: &ir::Route, redirect: bool) -> Vec<Route> {
    // A redirect route answers the same on every entrypoint (on plain HTTP
    // straight to its target, not via HTTPS first), with its policies (an
    // IP allow-list still applies), and needs no retries.
    if r.redirect.is_some() {
        let mut only = route(r, false);
        if let Some(p) = &r.policy {
            super::policy::apply(&mut only, &r.name, p);
        }
        return vec![only];
    }
    let redirect = redirect && r.https_redirect;
    let mut base = route(r, redirect);
    if redirect {
        return vec![base];
    }
    // Policies apply to served routes; a redirect only points to HTTPS.
    if let Some(p) = &r.policy {
        super::policy::apply(&mut base, &r.name, p);
    }
    for (i, call) in r.wasm.iter().enumerate().take(super::wasm::SLOTS) {
        base.typed_per_filter_config
            .insert(super::wasm::slot_name(i), super::wasm::per_route(call));
    }
    if !r.lua_script.is_empty() {
        base.typed_per_filter_config.insert(
            super::policy::MIDDLEWARE.into(),
            super::policy::middleware(&r.lua_script),
        );
    }
    let attempts = r.policy.as_ref().map_or(0, |p| p.retries);
    // A route for one method needs no twin: it is idempotent or it isn't.
    if !r.method.is_empty() {
        let idempotent = matches!(r.method.as_str(), "GET" | "HEAD" | "OPTIONS");
        if (idempotent || attempts > 0)
            && let Some(route::Action::Route(action)) = base.action.as_mut()
        {
            let mut retries = if idempotent {
                idempotent_retries()
            } else {
                safe_retries()
            };
            if attempts > 0 {
                retries.num_retries = Some(msg!(UInt32Value { value: attempts }));
            }
            action.retry_policy = Some(retries);
        }
        return vec![base];
    }
    let mut idempotent = base.clone();
    idempotent.name = format!("{}{IDEMPOTENT_SUFFIX}", r.name);
    if let Some(m) = idempotent.r#match.as_mut() {
        m.headers.push(msg!(HeaderMatcher {
            name: ":method".into(),
            header_match_specifier: Some(HeaderMatchSpecifier::StringMatch(msg!(StringMatcher {
                match_pattern: Some(MatchPattern::SafeRegex(msg!(RegexMatcher {
                    regex: IDEMPOTENT_METHODS.into()
                }))),
            }))),
        }));
    }
    if let Some(route::Action::Route(action)) = idempotent.action.as_mut() {
        let mut retries = idempotent_retries();
        if attempts > 0 {
            retries.num_retries = Some(msg!(UInt32Value { value: attempts }));
        }
        action.retry_policy = Some(retries);
    }
    // The base route keeps the virtual host's safe retries, unless the
    // policy asks for a different number of them.
    if attempts > 0
        && let Some(route::Action::Route(action)) = base.action.as_mut()
    {
        let mut retries = safe_retries();
        retries.num_retries = Some(msg!(UInt32Value { value: attempts }));
        action.retry_policy = Some(retries);
    }
    vec![idempotent, base]
}

fn route(r: &ir::Route, redirect: bool) -> Route {
    // The path sent to the service: strip_prefix, or path_rewrite (which
    // replaces the matched prefix, or the whole path for an exact match).
    // (pattern, substitution) for Envoy's regex_rewrite.
    let target = r.path_rewrite.trim_end_matches('/');
    let rewriting = !r.path_rewrite.is_empty();
    let (path_specifier, rewrite) = match path_kind(r) {
        Kind::Exact(p) => {
            let rw = rewriting.then(|| (format!("^{}$", re2_escape(&p)), r.path_rewrite.clone()));
            (PathSpecifier::Path(p), rw)
        }
        Kind::Regex(re) => (
            PathSpecifier::SafeRegex(msg!(RegexMatcher { regex: re })),
            None,
        ),
        Kind::Prefix(p) => {
            let p = p.trim_end_matches('/');
            if p.is_empty() {
                // "/" matches everything: put the whole path under the target.
                let rw = (rewriting && !target.is_empty())
                    .then(|| ("^(/.*)$".to_owned(), format!(r"{target}\1")));
                (PathSpecifier::Prefix("/".into()), rw)
            } else {
                // `path_separated_prefix` matches /api and /api/x but not /apix.
                let rw = if rewriting && !target.is_empty() {
                    // /anower → /route123, /anower/x → /route123/x
                    Some((format!("^{}(/.*)?$", re2_escape(p)), format!(r"{target}\1")))
                } else if r.strip_prefix || rewriting {
                    // Rewriting to "/" is stripping the prefix.
                    Some((format!("^{}/?(.*)", re2_escape(p)), r"/\1".to_owned()))
                } else {
                    None
                };
                (PathSpecifier::PathSeparatedPrefix(p.to_owned()), rw)
            }
        }
    };

    let action = if let Some(to) = &r.redirect {
        let matched = match path_kind(r) {
            Kind::Prefix(p) => Some(p),
            _ => None,
        };
        route::Action::Redirect(target_redirect(to, matched.as_deref()))
    } else if redirect {
        route::Action::Redirect(msg!(RedirectAction {
            scheme_rewrite_specifier: Some(SchemeRewriteSpecifier::HttpsRedirect(true)),
        }))
    } else {
        route::Action::Route(msg!(RouteAction {
            cluster_specifier: Some(ClusterSpecifier::Cluster(r.service.clone())),
            timeout: Some(millis(or_default(r.timeout_ms, DEFAULT_ROUTE_TIMEOUT_MS))),
            regex_rewrite: rewrite.map(|(pattern, substitution)| msg!(RegexMatchAndSubstitute {
                pattern: Some(msg!(RegexMatcher { regex: pattern })),
                substitution: substitution,
            })),
            host_rewrite_specifier: (!r.host_rewrite.is_empty())
                .then(|| HostRewriteSpecifier::HostRewriteLiteral(r.host_rewrite.clone())),
            request_mirror_policies: r.mirrors.iter().map(mirror_policy).collect(),
        }))
    };

    let (headers, query_parameters) = request_matches(r);
    msg!(Route {
        name: r.name.clone(),
        r#match: Some(msg!(RouteMatch {
            path_specifier: Some(path_specifier),
            headers: headers,
            query_parameters: query_parameters,
        })),
        action: Some(action),
    })
}

/// A copy of each request (or of `percent` of them) to another service's
/// cluster; Envoy ignores its answer and adds `-shadow` to its Host header.
fn mirror_policy(m: &ir::RouteMirror) -> RequestMirrorPolicy {
    msg!(RequestMirrorPolicy {
        cluster: m.service.clone(),
        runtime_fraction: (m.percent < 100).then(|| msg!(RuntimeFractionalPercent {
            default_value: Some(msg!(FractionalPercent {
                numerator: m.percent,
                denominator: fractional_percent::DenominatorType::Hundred as i32,
            })),
            runtime_key: String::new(),
        })),
    })
}

/// The redirect of a redirect route: empty fields keep the request's. A
/// `prefix` replaces the matched prefix (whole path elements, like
/// forwarding's `path_rewrite`: /foo/bar with /foo → / is /bar, not //bar).
fn target_redirect(to: &ir::Redirect, matched_prefix: Option<&str>) -> RedirectAction {
    let code = match to.code {
        301 => RedirectResponseCode::MovedPermanently,
        302 => RedirectResponseCode::Found,
        303 => RedirectResponseCode::SeeOther,
        307 => RedirectResponseCode::TemporaryRedirect,
        _ => RedirectResponseCode::PermanentRedirect,
    };
    msg!(RedirectAction {
        scheme_rewrite_specifier: match to.scheme.as_str() {
            "https" => Some(SchemeRewriteSpecifier::HttpsRedirect(true)),
            "" => None,
            other => Some(SchemeRewriteSpecifier::SchemeRedirect(other.to_owned())),
        },
        host_redirect: to.host.clone(),
        port_redirect: to.port,
        path_rewrite_specifier: if to.prefix.is_empty() {
            (!to.path.is_empty()).then(|| PathRewriteSpecifier::PathRedirect(to.path.clone()))
        } else {
            prefix_redirect(&to.prefix, matched_prefix.unwrap_or("/"))
        },
        response_code: code as i32,
    })
}

fn prefix_redirect(prefix: &str, matched: &str) -> Option<PathRewriteSpecifier> {
    let target = prefix.trim_end_matches('/');
    let p = matched.trim_end_matches('/');
    let (pattern, substitution) = if p.is_empty() {
        if target.is_empty() {
            return None; // "/" → "/": the path stays
        }
        ("^(/.*)$".to_owned(), format!(r"{target}\1"))
    } else if target.is_empty() {
        (format!("^{}/?(.*)", re2_escape(p)), r"/\1".to_owned())
    } else {
        (format!("^{}(/.*)?$", re2_escape(p)), format!(r"{target}\1"))
    };
    Some(PathRewriteSpecifier::RegexRewrite(msg!(
        RegexMatchAndSubstitute {
            pattern: Some(msg!(RegexMatcher { regex: pattern })),
            substitution: substitution,
        }
    )))
}

/// Retries only failures where the request never reached the application,
/// so they are safe for any method, including POST. Each retry goes to a
/// different host. This covers replicas that exit the moment they get SIGTERM,
/// before Envoy has learned (via EDS) that they're draining.
fn safe_retries() -> RetryPolicy {
    msg!(RetryPolicy {
        retry_on: "connect-failure,refused-stream,reset-before-request".into(),
        num_retries: Some(msg!(UInt32Value { value: 2 })),
        retry_host_predicate: vec![msg!(RetryHostPredicate {
            name: "envoy.retry_host_predicates.previous_hosts".into(),
            config_type: Some(retry_host_predicate::ConfigType::TypedConfig(pack_any(
                PreviousHostsPredicate::default()
            ))),
        })],
        host_selection_retry_max_attempts: 3,
    })
}

/// For GET/HEAD/OPTIONS: the safe retries, plus `reset` (request sent but
/// the connection died). Replaying these is harmless.
fn idempotent_retries() -> RetryPolicy {
    let mut p = safe_retries();
    p.retry_on = "connect-failure,refused-stream,reset-before-request,reset".into();
    p
}

pub(super) fn not_found() -> Route {
    msg!(Route {
        name: "envex-not-found".into(),
        r#match: Some(msg!(RouteMatch {
            path_specifier: Some(PathSpecifier::Prefix("/".into()))
        })),
        action: Some(route::Action::DirectResponse(msg!(DirectResponseAction {
            status: 404,
            body: Some(msg!(DataSource {
                specifier: Some(data_source::Specifier::InlineString(
                    "envex: no route for this host\n".into()
                )),
            })),
        }))),
    })
}

fn re2_escape(s: &str) -> String {
    let mut out = String::with_capacity(s.len());
    for ch in s.chars() {
        if "\\.+*?()|[]{}^$".contains(ch) {
            out.push('\\');
        }
        out.push(ch);
    }
    out
}

#[cfg(test)]
mod tests {
    use super::*;

    fn r(name: &str, path: Kind, priority: i32) -> ir::Route {
        ir::Route {
            name: name.into(),
            hosts: vec!["a.test".into()],
            path: Some(ir::PathMatch { kind: Some(path) }),
            service: "s".into(),
            priority,
            ..Default::default()
        }
    }

    /// (pattern, substitution) of a route's rewrite, if any.
    fn rewrite_of(route: &ir::Route) -> Option<(String, String)> {
        let Some(route::Action::Route(a)) = super::route(route, false).action else {
            panic!("a forwarding route")
        };
        a.regex_rewrite
            .map(|rw| (rw.pattern.unwrap().regex, rw.substitution))
    }

    /// What Envoy's regex_rewrite (RE2, first match) makes of `path`.
    fn apply(rw: &(String, String), path: &str) -> String {
        let re = regex::Regex::new(&rw.0).unwrap();
        re.replace(path, rw.1.replace(r"\1", "${1}").as_str())
            .into_owned()
    }

    #[test]
    fn path_rewrite_replaces_the_matched_part() {
        let mut anower = r("x", Kind::Prefix("/anower".into()), 0);
        anower.path_rewrite = "/route123".into();
        let rw = rewrite_of(&anower).unwrap();
        assert_eq!(apply(&rw, "/anower/x/y?q=1"), "/route123/x/y?q=1");
        assert_eq!(apply(&rw, "/anower"), "/route123");
        assert_eq!(apply(&rw, "/anower/"), "/route123/");

        // Rewriting to "/" is stripping the prefix.
        anower.path_rewrite = "/".into();
        let rw = rewrite_of(&anower).unwrap();
        assert_eq!(apply(&rw, "/anower/x"), "/x");
        assert_eq!(apply(&rw, "/anower"), "/");

        let mut root = r("root", Kind::Prefix("/".into()), 0);
        root.path_rewrite = "/v2/".into();
        let rw = rewrite_of(&root).unwrap();
        assert_eq!(apply(&rw, "/x"), "/v2/x");

        let mut exact = r("e", Kind::Exact("/old.html".into()), 0);
        exact.path_rewrite = "/new.html".into();
        assert_eq!(
            apply(&rewrite_of(&exact).unwrap(), "/old.html"),
            "/new.html"
        );

        assert_eq!(
            rewrite_of(&r("plain", Kind::Prefix("/api".into()), 0)),
            None
        );
    }

    #[test]
    fn redirect_routes_answer_by_themselves() {
        let mut www = r("www", Kind::Prefix("/".into()), 0);
        www.service = String::new();
        www.https_redirect = true;
        www.redirect = Some(ir::Redirect {
            scheme: "https".into(),
            host: "example.com".into(),
            port: 0,
            path: String::new(),
            code: 301,
            prefix: String::new(),
        });
        // Same on HTTP and HTTPS entrypoints: one route, straight to the target.
        for on_http in [true, false] {
            let routes = routes_for(&www, on_http);
            assert_eq!(routes.len(), 1, "no retry twin for a redirect");
            let Some(route::Action::Redirect(a)) = &routes[0].action else {
                panic!("a redirect")
            };
            assert_eq!(a.host_redirect, "example.com");
            assert_eq!(
                a.response_code,
                RedirectResponseCode::MovedPermanently as i32
            );
            assert_eq!(
                a.scheme_rewrite_specifier,
                Some(SchemeRewriteSpecifier::HttpsRedirect(true))
            );
            assert_eq!(a.path_rewrite_specifier, None, "the path is kept");
        }

        www.redirect.as_mut().unwrap().path = "/new".into();
        www.redirect.as_mut().unwrap().code = 308;
        let Some(route::Action::Redirect(a)) = routes_for(&www, false)[0].action.clone() else {
            panic!()
        };
        assert_eq!(
            a.path_rewrite_specifier,
            Some(PathRewriteSpecifier::PathRedirect("/new".into()))
        );
        assert_eq!(
            a.response_code,
            RedirectResponseCode::PermanentRedirect as i32
        );

        // Keep scheme and host; swap only the matched prefix.
        www.redirect = Some(ir::Redirect {
            prefix: "/v2".into(),
            code: 302,
            ..Default::default()
        });
        www.https_redirect = false;
        let Some(route::Action::Redirect(a)) = routes_for(&www, false)[0].action.clone() else {
            panic!()
        };
        assert_eq!(a.host_redirect, "");
        assert_eq!(a.scheme_rewrite_specifier, None);
        let Some(PathRewriteSpecifier::RegexRewrite(rw)) = a.path_rewrite_specifier else {
            panic!("a regex rewrite")
        };
        assert_eq!(rw.pattern.unwrap().regex, "^(/.*)$");
        assert_eq!(rw.substitution, r"/v2\1");
    }

    #[test]
    fn header_query_and_method_matches() {
        let ep = ir::Entrypoint {
            name: "web".into(),
            port: 80,
            ..Default::default()
        };
        let mut canary = r("canary", Kind::Prefix("/".into()), 0);
        canary.headers = vec![ir::ValueMatch {
            name: "x-env".into(),
            value: "canary".into(),
            regex: false,
        }];
        canary.query = vec![ir::ValueMatch {
            name: "v".into(),
            value: "[0-9]+".into(),
            regex: true,
        }];
        let mut post = r("post", Kind::Prefix("/".into()), 0);
        post.method = "POST".into();
        let mut get = r("get", Kind::Prefix("/".into()), 0);
        get.method = "GET".into();
        // Higher priority, but fewer matches: matches win within a path.
        let plain = r("plain", Kind::Prefix("/".into()), 9);
        let rc = route_configuration(&ep, &[plain, canary, post, get], &[]);
        let routes = &rc.virtual_hosts[0].routes;
        let names: Vec<_> = routes.iter().map(|r| r.name.as_str()).collect();
        // Method routes (in IR order) have no twin; the others keep theirs.
        assert_eq!(
            names,
            [
                "post",
                "get",
                "canary/idempotent",
                "canary",
                "plain/idempotent",
                "plain"
            ]
        );
        let m = routes[3].r#match.as_ref().unwrap();
        assert_eq!(m.headers.len(), 1);
        assert_eq!(m.headers[0].name, "x-env");
        assert_eq!(m.query_parameters[0].name, "v");
        let Some(QueryParameterMatchSpecifier::StringMatch(sm)) =
            &m.query_parameters[0].query_parameter_match_specifier
        else {
            panic!("string match")
        };
        assert!(
            matches!(&sm.match_pattern, Some(MatchPattern::SafeRegex(re)) if re.regex == "[0-9]+")
        );
        let method = |i: usize| routes[i].r#match.as_ref().unwrap().headers[0].clone();
        assert_eq!(method(0).name, ":method");
        // GET retries like an idempotent twin, POST keeps the safe retries.
        let retry_on = |i: usize| match routes[i].action.as_ref() {
            Some(route::Action::Route(a)) => a.retry_policy.as_ref().map(|p| p.retry_on.clone()),
            _ => None,
        };
        assert_eq!(retry_on(1), retry_on(2));
        assert_eq!(retry_on(0), None);
    }

    #[test]
    fn orders_by_specificity_not_input_order() {
        let ep = ir::Entrypoint {
            name: "web".into(),
            port: 80,
            ..Default::default()
        };
        let routes = vec![
            r("root", Kind::Prefix("/".into()), 0),
            r("api", Kind::Prefix("/api".into()), 0),
            r("api-v2-low", Kind::Prefix("/api/v2".into()), 0),
            r("exact", Kind::Exact("/health".into()), 0),
            r("api-hi", Kind::Prefix("/api".into()), 10),
        ];
        let rc = route_configuration(&ep, &routes, &[]);
        // Each route's idempotent twin comes right before it.
        let names: Vec<_> = rc.virtual_hosts[0]
            .routes
            .iter()
            .map(|r| r.name.as_str())
            .filter(|n| !n.ends_with("/idempotent"))
            .collect();
        assert_eq!(names, ["exact", "api-v2-low", "api-hi", "api", "root"]);
        let all: Vec<_> = rc.virtual_hosts[0]
            .routes
            .iter()
            .map(|r| r.name.as_str())
            .collect();
        assert_eq!(&all[..2], ["exact/idempotent", "exact"]);
        assert_eq!(rc.virtual_hosts.last().unwrap().name, "envex-fallback");
    }

    #[test]
    fn escapes_regex_metacharacters() {
        assert_eq!(re2_escape("/v1.0/(x)"), r"/v1\.0/\(x\)");
    }

    #[test]
    fn idempotent_twin_retries_on_reset_only_for_safe_methods() {
        let ep = ir::Entrypoint {
            name: "web".into(),
            port: 80,
            ..Default::default()
        };
        let rc = route_configuration(&ep, &[r("app", Kind::Prefix("/".into()), 0)], &[]);
        let routes = &rc.virtual_hosts[0].routes;
        assert_eq!(routes.len(), 2);

        let (twin, base) = (&routes[0], &routes[1]);
        let m = twin.r#match.as_ref().unwrap();
        assert_eq!(m.headers.len(), 1);
        assert_eq!(m.headers[0].name, ":method");
        let Some(route::Action::Route(a)) = &twin.action else {
            panic!("twin must proxy")
        };
        assert!(
            a.retry_policy
                .as_ref()
                .unwrap()
                .retry_on
                .split(',')
                .any(|c| c == "reset")
        );

        // The general route has no method match and inherits the vhost's safe
        // retries, which never include `reset`.
        assert!(base.r#match.as_ref().unwrap().headers.is_empty());
        let Some(route::Action::Route(b)) = &base.action else {
            panic!("base must proxy")
        };
        assert!(b.retry_policy.is_none());
        let vhost_retry = &rc.virtual_hosts[0].retry_policy.as_ref().unwrap().retry_on;
        assert!(!vhost_retry.split(',').any(|c| c == "reset"));
    }
}
