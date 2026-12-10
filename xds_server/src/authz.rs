//! HTTP basic auth for routes with a `BasicAuth` policy.
//!
//! Envoy's ext_authz filter asks this service (gRPC, on the ADS port) about
//! every request to such a route; the route is named in the check's context
//! extensions. Envoy's own basic_auth filter is not used: it only accepts
//! unsalted SHA-1 hashes, and labels can be read by anyone who can run
//! `docker inspect`. Here hashes are bcrypt or argon2id.
//!
//! Slow hashes cost CPU, so:
//! * a successful check is remembered for [`CACHE_TTL`], keyed by a keyed
//!   hash of user, password and stored hash (never the password itself; a
//!   changed hash invalidates it);
//! * at most [`MAX_PARALLEL`] verifications run at once; a request that
//!   can't get a slot within [`SLOT_WAIT`] gets 503, not a queue that grows.
//!   Pair a route's basic auth with a rate limit against guessing.

use std::collections::HashMap;
use std::sync::{Arc, LazyLock, Mutex};
use std::time::{Duration, Instant};

use argon2::{Argon2, PasswordHasher, PasswordVerifier};
use base64::Engine;
use envoy_types::pb::envoy::config::core::v3::{
    HeaderValue, HeaderValueOption, header_value_option::HeaderAppendAction,
};
use envoy_types::pb::envoy::service::auth::v3::{
    CheckRequest, CheckResponse, DeniedHttpResponse, OkHttpResponse,
    authorization_server::Authorization, check_response::HttpResponse,
};
use envoy_types::pb::envoy::r#type::v3::{HttpStatus, StatusCode};
use envoy_types::pb::google::rpc::Status as RpcStatus;
use tokio::sync::Semaphore;
use tonic::{Request, Response, Status};

use crate::ir;
use crate::xds::Hub;

/// Context-extension key carrying the IR route name (set per route).
pub const ROUTE_KEY: &str = "envex.route";
/// Header with the authenticated user name, for the app.
pub const USER_HEADER: &str = "x-forwarded-user";
pub const DEFAULT_REALM: &str = "envex";

const CACHE_TTL: Duration = Duration::from_secs(300);
const CACHE_MAX: usize = 10_000;
const MAX_PARALLEL: usize = 4;
const SLOT_WAIT: Duration = Duration::from_secs(2);

// gRPC codes (google.rpc.Code).
const OK: i32 = 0;
const UNAUTHENTICATED: i32 = 16;
const UNAVAILABLE: i32 = 14;

/// Checked against when the user is unknown, so that an unknown user costs
/// as much time as a wrong password.
static DUMMY_HASH: LazyLock<String> =
    LazyLock::new(|| bcrypt::hash(uuid::Uuid::new_v4().to_string(), 10).unwrap_or_default());

/// A new argon2id hash (PHC string) for `password`, with a random salt.
pub fn hash_password(password: &str) -> anyhow::Result<String> {
    Argon2::default()
        .hash_password(password.as_bytes())
        .map(|h| h.to_string())
        .map_err(|e| anyhow::anyhow!("hashing failed: {e}"))
}

/// Does `password` match `hash` (bcrypt or argon2id)? Slow on purpose.
pub fn matches(password: &str, hash: &str) -> bool {
    if hash.starts_with("$argon2") {
        Argon2::default()
            .verify_password(password.as_bytes(), hash)
            .is_ok()
    } else {
        bcrypt::verify(password, hash).unwrap_or(false)
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum Verdict {
    Allowed,
    Denied,
    Busy,
}

pub struct Verifier {
    key: [u8; 32],
    recent: Mutex<HashMap<[u8; 32], Instant>>,
    slots: Semaphore,
}

impl Default for Verifier {
    fn default() -> Self {
        let mut key = [0u8; 32];
        key[..16].copy_from_slice(uuid::Uuid::new_v4().as_bytes());
        key[16..].copy_from_slice(uuid::Uuid::new_v4().as_bytes());
        Self {
            key,
            recent: Mutex::new(HashMap::new()),
            slots: Semaphore::new(MAX_PARALLEL),
        }
    }
}

impl Verifier {
    fn cache_key(&self, user: &str, password: &str, hash: &str) -> [u8; 32] {
        let mut h = blake3::Hasher::new_keyed(&self.key);
        for part in [user, password, hash] {
            h.update(&(part.len() as u64).to_le_bytes());
            h.update(part.as_bytes());
        }
        *h.finalize().as_bytes()
    }

    /// `hash` is the user's stored hash, `None` for an unknown user.
    pub async fn verify(&self, user: &str, password: &str, hash: Option<&str>) -> Verdict {
        let key = hash.map(|h| self.cache_key(user, password, h));
        if let Some(k) = key {
            let recent = self.recent.lock().expect("auth cache lock");
            if recent.get(&k).is_some_and(|t| t.elapsed() < CACHE_TTL) {
                return Verdict::Allowed;
            }
        }

        let Ok(Ok(_slot)) = tokio::time::timeout(SLOT_WAIT, self.slots.acquire()).await else {
            return Verdict::Busy;
        };
        let password = password.to_owned();
        let stored = hash.map_or_else(|| DUMMY_HASH.clone(), str::to_owned);
        let ok = tokio::task::spawn_blocking(move || matches(&password, &stored))
            .await
            .unwrap_or(false);

        match (ok, key) {
            (true, Some(k)) => {
                let mut recent = self.recent.lock().expect("auth cache lock");
                if recent.len() >= CACHE_MAX {
                    recent.retain(|_, t| t.elapsed() < CACHE_TTL);
                    if recent.len() >= CACHE_MAX {
                        recent.clear();
                    }
                }
                recent.insert(k, Instant::now());
                Verdict::Allowed
            }
            _ => Verdict::Denied,
        }
    }
}

/// "Basic dXNlcjpwYXNz" → ("user", "pass").
fn credentials(header: &str) -> Option<(String, String)> {
    let (scheme, value) = header.trim().split_once(' ')?;
    if !scheme.eq_ignore_ascii_case("basic") {
        return None;
    }
    let raw = base64::engine::general_purpose::STANDARD
        .decode(value.trim())
        .ok()?;
    let text = String::from_utf8(raw).ok()?;
    let (user, password) = text.split_once(':')?;
    Some((user.to_owned(), password.to_owned()))
}

pub struct AuthzService {
    hub: Arc<Hub>,
    verifier: Verifier,
}

impl AuthzService {
    pub fn new(hub: Arc<Hub>) -> Self {
        Self {
            hub,
            verifier: Verifier::default(),
        }
    }

    pub async fn decide(
        &self,
        route: &str,
        auth: Option<&ir::BasicAuth>,
        header: Option<&str>,
    ) -> CheckResponse {
        let Some(auth) = auth else {
            // The route asks for auth but the current snapshot has none for
            // it (a snapshot is being replaced): refuse rather than guess.
            return denied(UNAVAILABLE, StatusCode::ServiceUnavailable, vec![], "");
        };
        let realm = if auth.realm.is_empty() {
            DEFAULT_REALM
        } else {
            &auth.realm
        };
        let challenge = || {
            denied(
                UNAUTHENTICATED,
                StatusCode::Unauthorized,
                vec![(
                    "www-authenticate",
                    format!("Basic realm=\"{realm}\", charset=\"UTF-8\""),
                )],
                "envex: authentication required\n",
            )
        };
        let Some((user, password)) = header.and_then(credentials) else {
            return challenge();
        };
        let hash = auth
            .users
            .iter()
            .find(|u| u.name == user)
            .map(|u| u.hash.as_str());
        match self.verifier.verify(&user, &password, hash).await {
            Verdict::Allowed => allowed(&user),
            Verdict::Denied => {
                tracing::debug!(route, user, "basic auth: wrong credentials");
                challenge()
            }
            Verdict::Busy => {
                tracing::warn!(route, "basic auth: too many checks at once");
                denied(
                    UNAVAILABLE,
                    StatusCode::ServiceUnavailable,
                    vec![("retry-after", "1".into())],
                    "envex: busy, try again\n",
                )
            }
        }
    }
}

#[tonic::async_trait]
impl Authorization for AuthzService {
    async fn check(
        &self,
        request: Request<CheckRequest>,
    ) -> Result<Response<CheckResponse>, Status> {
        let attrs = request.into_inner().attributes.unwrap_or_default();
        let route = attrs
            .context_extensions
            .get(ROUTE_KEY)
            .cloned()
            .unwrap_or_default();
        let header = attrs
            .request
            .and_then(|r| r.http)
            .and_then(|h| h.headers.get("authorization").cloned());
        let snapshot = self.hub.current();
        let auth = snapshot.as_ref().and_then(|s| s.basic_auth.get(&route));
        Ok(Response::new(
            self.decide(&route, auth, header.as_deref()).await,
        ))
    }
}

fn header(name: &str, value: String) -> HeaderValueOption {
    msg!(HeaderValueOption {
        header: Some(msg!(HeaderValue {
            key: name.into(),
            value: value,
        })),
        append_action: HeaderAppendAction::OverwriteIfExistsOrAdd as i32,
    })
}

fn allowed(user: &str) -> CheckResponse {
    msg!(CheckResponse {
        status: Some(msg!(RpcStatus { code: OK })),
        http_response: Some(HttpResponse::OkResponse(msg!(OkHttpResponse {
            // Overwrites any x-forwarded-user the client sent itself.
            headers: vec![header(USER_HEADER, user.to_owned())],
            // The app never sees the password.
            headers_to_remove: vec!["authorization".into()],
        }))),
    })
}

fn denied(
    code: i32,
    status: StatusCode,
    headers: Vec<(&str, String)>,
    body: &str,
) -> CheckResponse {
    msg!(CheckResponse {
        status: Some(msg!(RpcStatus { code: code })),
        http_response: Some(HttpResponse::DeniedResponse(msg!(DeniedHttpResponse {
            status: Some(msg!(HttpStatus {
                code: status as i32
            })),
            headers: headers.into_iter().map(|(k, v)| header(k, v)).collect(),
            body: body.into(),
        }))),
    })
}

#[cfg(test)]
mod tests {
    use super::*;

    fn basic(user: &str, pw: &str) -> String {
        let b64 = base64::engine::general_purpose::STANDARD.encode(format!("{user}:{pw}"));
        format!("Basic {b64}")
    }

    fn auth(hash: &str) -> ir::BasicAuth {
        ir::BasicAuth {
            realm: "Staff".into(),
            users: vec![ir::BasicAuthUser {
                name: "alice".into(),
                hash: hash.into(),
            }],
        }
    }

    fn status(r: &CheckResponse) -> (i32, Option<i32>) {
        let http = match &r.http_response {
            Some(HttpResponse::DeniedResponse(d)) => d.status.as_ref().map(|s| s.code),
            _ => None,
        };
        (r.status.as_ref().map_or(-1, |s| s.code), http)
    }

    #[test]
    fn parses_basic_credentials() {
        assert_eq!(
            credentials(&basic("alice", "a:b")),
            Some(("alice".into(), "a:b".into())),
            "only the first colon separates"
        );
        assert_eq!(credentials("Bearer abc"), None);
        assert_eq!(credentials("Basic !!!"), None);
        assert_eq!(credentials("basic YTpi"), Some(("a".into(), "b".into())));
    }

    #[test]
    fn hashes_round_trip() {
        let argon = hash_password("s3cret").unwrap();
        assert!(argon.starts_with("$argon2id$v=19$"));
        assert!(matches("s3cret", &argon));
        assert!(!matches("nope", &argon));
        let bc = bcrypt::hash("s3cret", 4).unwrap();
        assert!(matches("s3cret", &bc));
        assert!(!matches("nope", &bc));
        assert!(!matches("s3cret", "garbage"));
    }

    #[tokio::test]
    async fn decides_and_caches() {
        let svc = AuthzService::new(Arc::new(Hub::new()));
        let a = auth(&bcrypt::hash("pw", 4).unwrap());

        let none = svc.decide("r", Some(&a), None).await;
        assert_eq!(status(&none), (UNAUTHENTICATED, Some(401)));
        let Some(HttpResponse::DeniedResponse(d)) = &none.http_response else {
            panic!()
        };
        let challenge = &d.headers[0].header.as_ref().unwrap().value;
        assert_eq!(challenge, "Basic realm=\"Staff\", charset=\"UTF-8\"");

        let wrong = svc.decide("r", Some(&a), Some(&basic("alice", "x"))).await;
        assert_eq!(status(&wrong).0, UNAUTHENTICATED);
        let unknown = svc.decide("r", Some(&a), Some(&basic("bob", "pw"))).await;
        assert_eq!(status(&unknown).0, UNAUTHENTICATED);

        let ok = svc.decide("r", Some(&a), Some(&basic("alice", "pw"))).await;
        assert_eq!(status(&ok).0, OK);
        let Some(HttpResponse::OkResponse(o)) = &ok.http_response else {
            panic!()
        };
        assert_eq!(o.headers_to_remove, ["authorization"]);
        assert_eq!(o.headers[0].header.as_ref().unwrap().value, "alice");
        assert_eq!(
            svc.verifier.recent.lock().unwrap().len(),
            1,
            "success cached"
        );

        let no_config = svc.decide("r", None, Some(&basic("alice", "pw"))).await;
        assert_eq!(status(&no_config), (UNAVAILABLE, Some(503)));
    }
}
