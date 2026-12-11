#!/usr/bin/env bash
# End-to-end checks against a running stack (`just up`).
# Nothing is applied by hand: the control plane must react to Docker by itself.
# It needs the demo apps (deploy/demo): it starts them, and removes them
# again at the end if they weren't running before (KEEP_DEMO=1 keeps them),
# so a production server keeps no demo.
#   scripts/e2e.sh [domain]     (default: localhost)
set -euo pipefail
cd "$(dirname "$0")/.."
DOMAIN=${1:-localhost}
DC=(docker compose --env-file .env -f deploy/compose.yaml)
DEMO=(docker compose --env-file .env -f deploy/demo/compose.yaml)
fail() { echo "FAIL: $*" >&2; exit 1; }
ok() { echo "ok   $*"; }
code() { curl -s --max-time 1 -o /dev/null -w '%{http_code}' -H "Host: $1" "http://127.0.0.1${2:-/}"; }
# wait_for <host> <code> <timeout_s>: prints elapsed ms
wait_for() {
  local t0 deadline; t0=$(date +%s%N); deadline=$(( $(date +%s) + $3 ))
  until [[ $(code "$1" "${4:-/}") == "$2" ]]; do (( $(date +%s) < deadline )) || return 1; sleep 0.02; done
  echo $(( ($(date +%s%N) - t0) / 1000000 ))
}
cleanup() { docker rm -f envex-e2e-probe envex-e2e-held envex-e2e-policy envex-e2e-auth envex-e2e-fa envex-e2e-si envex-e2e-si-ops envex-e2e-tls-insecure envex-e2e-tls-verify envex-e2e-pt envex-e2e-cx envex-e2e-act envex-e2e-rw envex-e2e-redir envex-e2e-tf envex-e2e-mr envex-e2e-mirror envex-e2e-tcp envex-e2e-tcp-pub envex-e2e-udp envex-e2e-udp-pub envex-e2e-mw envex-e2e-wasm envex-e2e-wasm-after envex-e2e-srv envex-e2e-srv2 envex-e2e-envoy2 >/dev/null 2>&1 || true; docker network rm envex-e2e-app >/dev/null 2>&1 || true; rm -f deploy/routes/e2e-file.yaml deploy/routes/e2e-broken.yaml deploy/routes/e2e-internal.yaml; demo_down; if [[ -n ${cx_added:-} ]]; then cx_rpc "$cx_del" >/dev/null || true; fi; if [[ -n ${si_user:-} ]]; then rpc "$si_user_del" >/dev/null || true; fi; }
trap cleanup EXIT

demo_was_up=$(docker ps -q --filter label=com.docker.compose.project=envex-demo | head -1)
demo_down() { if [[ -z $demo_was_up && ${KEEP_DEMO:-} != 1 ]]; then "${DEMO[@]}" down --remove-orphans >/dev/null 2>&1 || true; fi; }
"${DEMO[@]}" up -d --scale whoami=2 >/dev/null 2>&1
wait_for "whoami.$DOMAIN" 200 10 >/dev/null || fail "whoami.$DOMAIN not routed"; ok "whoami.$DOMAIN routed"

seen=$(for _ in $(seq 20); do curl -s -H "Host: whoami.$DOMAIN" http://127.0.0.1/ | grep ^Hostname; done | sort -u | wc -l)
[[ $seen == 2 ]] || fail "load balancing reached $seen of 2 replicas"; ok "load-balanced across 2 replicas"
curl -s -H "Host: app.$DOMAIN" http://127.0.0.1/api/hello | grep -q '^GET /hello ' || fail "strip_prefix"; ok "/api prefix stripped"
[[ $(code "nope.$DOMAIN") == 404 ]] || fail "unknown host should 404"; ok "unknown host → envex 404"

# Policies (deploy/demo/compose.yaml): named "baseline" on whoami and api,
# inline CORS + rate limit on api, an IP allow-list on guarded.
hdrs=$(curl -s -o /dev/null -D - -H "Host: whoami.$DOMAIN" -H 'Accept-Encoding: gzip' http://127.0.0.1/ | tr -d '\r')
grep -qi '^x-frame-options: DENY' <<<"$hdrs" && grep -qi '^content-encoding: gzip' <<<"$hdrs" \
  || fail "baseline policy: headers/compression missing"
ok "named policy: response headers set, gzip on"
curl -s -o /dev/null -D - -X OPTIONS -H "Host: app.$DOMAIN" -H 'Origin: https://app.example.com' \
  -H 'Access-Control-Request-Method: GET' http://127.0.0.1/api/ | tr -d '\r' \
  | grep -qi '^access-control-allow-origin: https://app.example.com' || fail "CORS preflight not answered"
ok "inline CORS: preflight answered for the allowed origin"
[[ $(code "guarded.$DOMAIN") == 403 ]] || fail "IP allow-list should refuse this client"; ok "IP allow-list: other clients get 403"
# Basic auth (demo "secret": demo / demo-password), checked by xds_server.
wait_for "secret.$DOMAIN" 401 10 >/dev/null || fail "basic auth route not answering 401"
hdrs=$(curl -s -o /dev/null -D - -H "Host: secret.$DOMAIN" http://127.0.0.1/ | tr -d '\r')
grep -q '^HTTP/1.1 401' <<<"$hdrs" && grep -qi '^www-authenticate: Basic realm="envex demo"' <<<"$hdrs" \
  || fail "basic auth: no 401 challenge without credentials"
[[ $(curl -s -o /dev/null -w '%{http_code}' -u demo:wrong -H "Host: secret.$DOMAIN" http://127.0.0.1/) == 401 ]] \
  || fail "basic auth: wrong password let through"
body=$(curl -s -u demo:demo-password -H 'X-Forwarded-User: admin' -H "Host: secret.$DOMAIN" http://127.0.0.1/ | tr -d '\r')
grep -qx 'X-Forwarded-User: demo' <<<"$body" || fail "basic auth: right password refused, or user header not set"
grep -qi '^Authorization:' <<<"$body" && fail "basic auth: the app received the Authorization header"
grep -q 'X-Forwarded-User: admin' <<<"$body" && fail "basic auth: client could spoof x-forwarded-user"
ok "basic auth: 401 challenge, wrong password refused, app gets the user but never the password"

# Forward auth: Envoy asks a stand-in auth service (scripts/e2e-auth-server.py).
docker run -d --name envex-e2e-auth --network envex_edge -v "$PWD/scripts/e2e-auth-server.py:/srv/auth.py:ro" \
  python:3-alpine python /srv/auth.py >/dev/null
docker run -d --name envex-e2e-fa --network envex_edge -l edge.enable=true -l "edge.host=fa.$DOMAIN" -l edge.port=80 \
  -l edge.forwardauth.url=http://envex-e2e-auth:8000/check -l edge.forwardauth.response_headers=Remote-User \
  traefik/whoami >/dev/null
wait_for "fa.$DOMAIN" 302 15 >/dev/null || fail "forward auth: no redirect to the login page"
hdrs=$(curl -s -D - -H "Host: fa.$DOMAIN" "http://127.0.0.1/some/path?x=1" | tr -d '\r')
grep -q "^location: https://login.example/?rd=http://fa.$DOMAIN/some/path?x=1&m=GET" <<<"$hdrs" \
  || fail "forward auth: X-Forwarded-Host/Uri/Method not passed to the auth service"
[[ $(grep -c '^set-cookie:' <<<"$hdrs") == 2 ]] || fail "forward auth: the auth service's cookies were not all passed on"
grep -q '^please sign in' <<<"$hdrs" || fail "forward auth: the auth service's body was not passed on"
curl -s -D - -o /dev/null -X POST -H "Host: fa.$DOMAIN" http://127.0.0.1/p | tr -d '\r' | grep -q '&m=POST$' \
  || fail "forward auth: method not forwarded"
resp=$(curl -s -D - -H "Host: fa.$DOMAIN" -H 'Cookie: envex_e2e=ok' -H 'Remote-User: admin' http://127.0.0.1/ | tr -d '\r')
grep -q '^HTTP/1.1 200' <<<"$resp" && grep -qx 'Remote-User: e2e-user' <<<"$resp" || fail "forward auth: signed-in request refused or user not passed"
grep -q 'Remote-User: admin' <<<"$resp" && fail "forward auth: client could spoof Remote-User"
grep -q '^set-cookie: refreshed=1' <<<"$resp" || fail "forward auth: cookie refresh on success not passed on"
docker stop -t 1 envex-e2e-auth >/dev/null; sleep 1
[[ $(curl -s -o /dev/null -w '%{http_code}' -H "Host: fa.$DOMAIN" -H 'Cookie: envex_e2e=ok' http://127.0.0.1/) == 503 ]] \
  || fail "forward auth: request let through while the auth service was down"
docker rm -f envex-e2e-auth envex-e2e-fa >/dev/null
ok "forward auth: login redirect with cookies, method/URI forwarded, user header set (not spoofable), 503 when the auth service is down"

# envex sign-in for apps. With an admin password: the whole flow, with a
# sign-in cookie minted inside the control plane (never printed). Without
# one nobody can sign in, so the route answers 503.
docker run -d --name envex-e2e-si --network envex_edge -l edge.enable=true -l "edge.host=si.$DOMAIN" -l edge.port=80 \
  -l edge.signin=envex traefik/whoami >/dev/null
# The last line that is not a log line: the rpc's logs reach stdout too.
rpc() { "${DC[@]}" exec -T control_plane bin/envex rpc "$1" 2>/dev/null | grep -vE '^[0-9]{2}:[0-9]{2}:[0-9]{2}\.[0-9]{3} \[' | grep -v '^$' | tail -1; }
if [[ $(rpc 'IO.write Envex.Auth.enabled?()') == true ]]; then
  wait_for "si.$DOMAIN" 302 15 >/dev/null || fail "envex sign-in: no redirect to the console login"
  loc=$(curl -s -D - -o /dev/null -H "Host: si.$DOMAIN" "http://127.0.0.1/p?x=1" | tr -d '\r' | grep -i '^location:')
  [[ $loc == *"/login?rd=http%3A%2F%2Fsi.$DOMAIN%2Fp%3Fx%3D1" ]] || fail "envex sign-in: wrong login redirect: $loc"
  [[ $(curl -s -o /dev/null -w '%{http_code}' -X POST -H "Host: si.$DOMAIN" http://127.0.0.1/) == 401 ]] \
    || fail "envex sign-in: POST without sign-in not refused"
  [[ $(curl -s -o /dev/null -w '%{http_code}' -H "Host: si.$DOMAIN" -H 'Cookie: envex_signin=forged' http://127.0.0.1/) == 302 ]] \
    || fail "envex sign-in: forged cookie accepted"
  token=$(rpc 'IO.write Envex.SignIn.token(Envex.Auth.env_user())')
  body=$(curl -s -H "Host: si.$DOMAIN" -H "Cookie: theme=dark; envex_signin=$token" -H 'Remote-User: root' http://127.0.0.1/ | tr -d '\r')
  grep -q '^Remote-User: ' <<<"$body" && ! grep -q 'Remote-User: root' <<<"$body" \
    || fail "envex sign-in: signed-in request refused, or Remote-User spoofable"
  grep -q '^Cookie: theme=dark$' <<<"$body" || fail "envex sign-in: the app lost the visitor's other cookies, or got the sign-in cookie"
  curl -s -H "Host: whoami.$DOMAIN" -H "Cookie: envex_signin=$token" http://127.0.0.1/ | grep -q envex_signin \
    && fail "envex sign-in: the cookie reached an app"
  unset token
  # A local user (Envex.Users, random password never printed): their cookie
  # names them; deleting them ends it at once.
  si_user_del='Enum.each(Envex.Users.list(), &(&1.username == "e2e-viewer" && Envex.Users.delete(&1.id)))'
  si_user=1  # cleanup deletes the user if anything below fails
  utoken=$(rpc "$si_user_del"'; pw = Base.encode64(:crypto.strong_rand_bytes(24)); {:ok, m} = Envex.Users.create("e2e-viewer", "viewer", pw); {:ok, u} = Envex.Auth.user("local:" <> m.id, Envex.Users.get(m.id).epoch); IO.write Envex.SignIn.token(u)')
  curl -s -H "Host: si.$DOMAIN" -H "Cookie: envex_signin=$utoken" http://127.0.0.1/ | tr -d '\r' | grep -q '^Remote-User: e2e-viewer$' \
    || fail "envex sign-in: a local user's cookie refused, or the app got the wrong Remote-User"
  # A route for some people only (edge.signin.groups / .users, 13.4). The
  # group is one ENVEX_OIDC_ROLES maps (an SSO user needs a role at all).
  grp=$(rpc 'IO.write(Envex.OIDC.roles() |> Map.keys() |> Enum.sort() |> List.first() || "ops")')
  docker run -d --name envex-e2e-si-ops --network envex_edge -l edge.enable=true -l "edge.host=si.$DOMAIN" -l edge.path=/ops \
    -l edge.port=80 -l edge.signin=envex -l "edge.signin.groups=$grp" -l edge.signin.users=e2e-viewer traefik/whoami >/dev/null
  wait_for "si.$DOMAIN" 302 15 /ops >/dev/null || fail "envex sign-in limits: /ops route never came up"
  ops() { curl -s -o /dev/null -w '%{http_code}' -H "Host: si.$DOMAIN" -H "Cookie: envex_signin=$1" http://127.0.0.1/ops; }
  [[ $(ops "$utoken") == 200 ]] || fail "envex sign-in limits: a listed user refused"
  atoken=$(rpc 'IO.write Envex.SignIn.token(Envex.Auth.env_user())')
  [[ $(ops "$atoken") == 403 ]] || fail "envex sign-in limits: someone neither listed nor in the group let in"
  limits_note="listed user in, others 403"
  if [[ $(rpc 'IO.write Envex.OIDC.enabled?()') == true ]]; then
    # A single sign-on user in group ops (minted inside the control plane).
    stoken=$(rpc 'IO.write Envex.SignIn.token(Envex.Auth.oidc_signed_in(%{sub: "e2e", name: "e2e-sso", groups: ["'"$grp"'", "x y"], role: :viewer}))')
    out=$(curl -s -H "Host: si.$DOMAIN" -H "Cookie: envex_signin=$stoken" -H 'Remote-Groups: admins' http://127.0.0.1/ops | tr -d '\r')
    grep -q '^Remote-User: e2e-sso$' <<<"$out" && grep -qx "Remote-Groups: $grp,x y" <<<"$out" \
      || fail "envex sign-in limits: an SSO user in the group refused, or wrong Remote-User/Remote-Groups"
    [[ $(curl -s -H "Host: si.$DOMAIN" -H "Cookie: envex_signin=$atoken" -H 'Remote-Groups: ops' http://127.0.0.1/ | tr -d '\r' | grep -ci '^Remote-Groups') == 0 ]] \
      || fail "envex sign-in: a visitor's own Remote-Groups header reached the app"
    limits_note="$limits_note; SSO user in the group in with Remote-Groups (not spoofable)"
    unset stoken out
  fi
  docker rm -f envex-e2e-si-ops >/dev/null; unset atoken
  ok "envex sign-in limits: $limits_note"
  rpc "$si_user_del" >/dev/null; si_user=
  [[ $(curl -s -o /dev/null -w '%{http_code}' -H "Host: si.$DOMAIN" -H "Cookie: envex_signin=$utoken" http://127.0.0.1/) == 302 ]] \
    || fail "envex sign-in: a deleted user's cookie still accepted"
  unset utoken
  ok "envex sign-in: console login redirect, signed-in requests pass with the user (admin and local users), a deleted user is out at once, cookie never reaches any app"

  # Single sign-on through the Authelia demo (deploy/sso-demo), when set up:
  # the whole browser flow with curl (public HTTPS), as its "demo" user,
  # whose group maps to a role in ENVEX_OIDC_ROLES.
  sso_pw=deploy/sso-demo/secrets/demo-password
  if grep -q '^ENVEX_OIDC_ISSUER=https://auth\.' .env 2>/dev/null && [[ -s $sso_pw ]]; then
    jar=$(mktemp); trap 'cleanup; rm -f "$jar"' EXIT
    hop() { curl -s --max-time 10 -o /dev/null -w '%{redirect_url}' -b "$jar" -c "$jar" "$1"; }
    a=$(hop "https://console.$DOMAIN/auth/oidc?return_to=/routes")
    [[ $a == https://auth.*/api/oidc/authorization\?* && $a == *code_challenge_method=S256* ]] \
      || fail "single sign-on: console didn't send the browser to the provider with PKCE: ${a%%\?*}"
    flow_id=$(hop "$a" | sed -n 's/.*flow_id=\([^&]*\).*/\1/p')
    r=$(PW_FILE=$sso_pw FLOW=$flow_id python3 -c 'import json,os; print(json.dumps({"username":"demo","password":open(os.environ["PW_FILE"]).read().strip(),"keepMeLoggedIn":False,"flow":"openid_connect","flowID":os.environ["FLOW"]}))' \
      | curl -s --max-time 10 -b "$jar" -c "$jar" -H 'Content-Type: application/json' --data-binary @- "https://auth.$DOMAIN/api/firstfactor")
    c=$(python3 -c 'import json,sys; print(json.load(sys.stdin).get("data",{}).get("redirect",""))' <<<"$r")
    for _ in 1 2 3; do [[ $c == https://auth.* ]] && c=$(hop "$c"); done
    [[ $c == "https://console.$DOMAIN/auth/oidc/callback?code="* ]] || fail "single sign-on: provider sign-in didn't come back with a code"
    [[ $(hop "$c") == "https://console.$DOMAIN/routes" ]] || fail "single sign-on: callback refused"
    page=$(curl -s --max-time 10 -b "$jar" "https://console.$DOMAIN/routes")
    grep -q 'id="current-user"[^>]*title="demo · Viewer"\|title="demo · Viewer"[^>]*id="current-user"' <<<"$page" \
      || fail "single sign-on: not signed in as demo (Viewer)"
    stoken=$(awk '$6 == "envex_signin" {print $7}' "$jar")
    curl -s -H "Host: si.$DOMAIN" -H "Cookie: envex_signin=$stoken" http://127.0.0.1/ | tr -d '\r' | grep -q '^Remote-User: demo$' \
      || fail "single sign-on: the app sign-in cookie didn't open the app as demo"
    [[ $(hop "https://console.$DOMAIN/auth/oidc/callback?code=x&state=forged") == "" ]] || fail "single sign-on: forged callback redirected"
    rm -f "$jar"; unset r stoken page
    ok "single sign-on: code + PKCE with Authelia, signed in as demo with the role from its group, app sign-in cookie works, forged callback refused"
  else
    ok "single sign-on: skipped (no Authelia demo client in .env)"
  fi
else
  wait_for "si.$DOMAIN" 503 15 >/dev/null || fail "envex sign-in without an admin password: not refused"
  ok "envex sign-in: 503 while no admin password is set (full flow needs ENVEX_ADMIN_PASSWORD_HASH)"
fi
docker rm -f envex-e2e-si >/dev/null

# Route files (deploy/routes, Envex.Providers.File): a backend outside
# Docker's view (here a container's IP), a policy from the file, live reload,
# a broken file reported without touching the rest, removal.
routes_dir=deploy/routes
target=$(docker inspect -f '{{(index .NetworkSettings.Networks "envex_edge").IPAddress}}' \
  "$(docker ps -qf name=envex-demo-whoami | head -1)")
cat >"$routes_dir/e2e-file.yaml" <<YAML
routes:
  e2e-file:
    host: file.$DOMAIN
    backends: [$target:80]
    policies: [e2e-file]
policies:
  e2e-file:
    headers.response.set.x-envex-file: "yes"
YAML
wait_for "file.$DOMAIN" 200 10 >/dev/null || fail "route file: route not served"
curl -s -D - -o /dev/null -H "Host: file.$DOMAIN" http://127.0.0.1/ | tr -d '\r' | grep -q '^x-envex-file: yes' \
  || fail "route file: policy from the file not applied"
sed -i "s/host: file.$DOMAIN/host: file2.$DOMAIN/" "$routes_dir/e2e-file.yaml"
wait_for "file2.$DOMAIN" 200 10 >/dev/null || fail "route file: change not picked up"
[[ $(curl -s -o /dev/null -w '%{http_code}' -H "Host: file.$DOMAIN" http://127.0.0.1/) == 404 ]] || fail "route file: old host still served"
printf 'routes:\n  e2e-broken: {host: broken.%s}\n' "$DOMAIN" >"$routes_dir/e2e-broken.yaml"
sleep 3
diag=$("${DC[@]}" exec -T control_plane bin/envex rpc \
  'Envex.Planner.current().diagnostics |> Enum.filter(&(&1.code == :file_invalid)) |> Enum.map(& &1.workload) |> Enum.join(",") |> IO.write' 2>/dev/null | tail -1)
[[ $diag == "file e2e-broken.yaml" ]] || fail "route file: broken file not reported (got: $diag)"
[[ $(curl -s -o /dev/null -w '%{http_code}' -H "Host: file2.$DOMAIN" http://127.0.0.1/) == 200 ]] || fail "route file: a broken file affected another"
printf 'routes:\n  e2e-internal: {host: internal.%s, backends: [127.0.0.1:9901]}\n' "$DOMAIN" >"$routes_dir/e2e-internal.yaml"
sleep 3
[[ $(curl -s -o /dev/null -w '%{http_code}' -H "Host: internal.$DOMAIN" http://127.0.0.1/) == 404 ]] \
  || fail "route file: a loopback backend (Envoy's admin) was routed"
rm -f "$routes_dir/e2e-file.yaml" "$routes_dir/e2e-broken.yaml" "$routes_dir/e2e-internal.yaml"
wait_for "file2.$DOMAIN" 404 10 >/dev/null || fail "route file: removed route still served"
ok "route files: backend outside Docker, policy from the file, live reload, broken file reported alone, internal addresses refused, removal"

# HTTPS to backends: a container serving a self-signed certificate works with
# backend.tls.insecure and is refused when its certificate must be verified.
certs=$(mktemp -d); trap 'cleanup; rm -rf "$certs"' EXIT
openssl req -x509 -newkey rsa:2048 -nodes -days 1 -subj "/CN=backend.e2e" -addext "subjectAltName=DNS:backend.e2e" \
  -keyout "$certs/key.pem" -out "$certs/cert.pem" 2>/dev/null
chmod 644 "$certs"/*.pem; chmod 755 "$certs"
for mode in insecure verify; do
  extra=(-l edge.backend.tls.insecure=true)
  [[ $mode == verify ]] && extra=(-l edge.backend.tls.servername=backend.e2e)
  docker run -d --name "envex-e2e-tls-$mode" --network envex_edge -v "$certs:/certs:ro" -l edge.enable=true \
    -l "edge.host=tls-$mode.$DOMAIN" -l edge.port=443 -l edge.backend.tls=true "${extra[@]}" \
    traefik/whoami --port 443 --cert /certs/cert.pem --key /certs/key.pem >/dev/null
done
wait_for "tls-insecure.$DOMAIN" 200 15 >/dev/null || fail "backend TLS: self-signed backend with backend.tls.insecure not served"
wait_for "tls-verify.$DOMAIN" 503 15 >/dev/null || fail "backend TLS: unverifiable certificate accepted"
docker rm -f envex-e2e-tls-insecure envex-e2e-tls-verify >/dev/null
ok "backend TLS: HTTPS to a self-signed backend when insecure is set, refused (503) when its certificate must be verified"

# TLS passthrough: on 443, a name the app holds the certificate for reaches
# it still encrypted; envex's own HTTPS sites keep their certificates.
docker run -d --name envex-e2e-pt --network envex_edge -v "$certs:/certs:ro" -l edge.enable=true \
  -l "edge.tcp.pt.sni=pt.$DOMAIN" -l edge.tcp.pt.target_port=443 \
  traefik/whoami --port 443 --cert /certs/cert.pem --key /certs/key.pem >/dev/null
subject() { echo | openssl s_client -connect 127.0.0.1:443 -servername "$1" 2>/dev/null | openssl x509 -noout -subject 2>/dev/null; }
pt_ok=
for _ in $(seq 20); do [[ $(subject "pt.$DOMAIN") == *backend.e2e* ]] && { pt_ok=1; break; }; sleep 1; done
[[ -n $pt_ok ]] || fail "TLS passthrough: pt.$DOMAIN didn't reach the app's own certificate"
curl -sk --max-time 5 --resolve "pt.$DOMAIN:443:127.0.0.1" "https://pt.$DOMAIN/" | grep -q '^Hostname:' \
  || fail "TLS passthrough: no answer from the app"
own=$(subject "console.$DOMAIN")
[[ -n $own && $own != *backend.e2e* ]] || fail "TLS passthrough: envex's own HTTPS site lost its certificate ($own)"
docker rm -f envex-e2e-pt >/dev/null
ok "TLS passthrough: on 443 by SNI to the app's own certificate, envex's sites unchanged"

# Connector: a domain wired to an unlabelled container on its own network.
# Held back until envex connects the container to envex_edge (the Docker
# write path), then served. The test's blocks are added to the live document
# and removed afterwards, so routes drawn on this server stay as they are.
docker network create envex-e2e-app >/dev/null 2>&1 || true
docker run -d --name envex-e2e-cx --network envex-e2e-app traefik/whoami >/dev/null
sleep 2
cx_rpc() { rpc "$1"; }
cx_add='%{doc: d} = Envex.Connector.applied(); n = fn id, t, data -> %{"id" => id, "type" => t, "data" => data} end; IO.inspect Envex.Connector.apply(%{d | "nodes" => d["nodes"] ++ [n.("e2e-d", "domain", %{"hosts" => "cx.'"$DOMAIN"'"}), n.("e2e-c", "container", %{"container" => "envex-e2e-cx", "port" => 80})], "edges" => d["edges"] ++ [%{"id" => "e2e-e", "source" => "e2e-d", "target" => "e2e-c"}]})'
cx_del='%{doc: d} = Envex.Connector.applied(); IO.inspect Envex.Connector.apply(%{d | "nodes" => Enum.reject(d["nodes"], &String.starts_with?(&1["id"], "e2e-")), "edges" => Enum.reject(d["edges"], &String.starts_with?(&1["id"], "e2e-"))})'
cx_added=1  # cleanup removes the blocks again if anything below fails
[[ $(cx_rpc "$cx_add") == "{:ok, "* ]] || fail "connector: apply failed"
sleep 2
[[ $(code "cx.$DOMAIN") == 404 ]] || fail "connector: an unreachable container was routed"
cx_id=$(docker inspect -f '{{.Id}}' envex-e2e-cx)
cx_res=$(cx_rpc "IO.inspect Envex.DockerActions.connect_to_edge(\"$cx_id\")")
[[ $cx_res == ":ok" ]] || fail "connector: connect to envex_edge failed: $cx_res"
wait_for "cx.$DOMAIN" 200 10 >/dev/null || fail "connector: route not served after connecting the container"
cx_rpc "$cx_del" >/dev/null; cx_added=
wait_for "cx.$DOMAIN" 404 10 >/dev/null || fail "connector: route not removed"
docker rm -f envex-e2e-cx >/dev/null; docker network rm envex-e2e-app >/dev/null
ok "connector: domain → unlabelled container, held back until envex connects it to envex_edge, then served; removed cleanly"

# Docker actions from the console (write proxy): restart, stop, start, logs.
docker run -d --name envex-e2e-act nginx:alpine >/dev/null
sleep 2
act_id=$(docker inspect -f '{{.Id}}' envex-e2e-act)
act() { cx_rpc "$1"; }
[[ $(act "IO.inspect Envex.DockerActions.container(\"$act_id\", :restart, \"e2e\")") == ":ok" ]] || fail "docker actions: restart refused"
[[ $(act "IO.inspect Envex.DockerActions.container(\"$act_id\", :stop, \"e2e\")") == ":ok" ]] || fail "docker actions: stop refused"
[[ $(docker inspect -f '{{.State.Status}}' envex-e2e-act) == exited ]] || fail "docker actions: container still running after stop"
[[ $(act "IO.inspect length(Envex.DockerActions.stopped(\"envex-e2e-act\"))") == 1 ]] || fail "docker actions: stopped container not found to start"
[[ $(act "IO.inspect Envex.DockerActions.container(\"$act_id\", :start, \"e2e\")") == ":ok" ]] || fail "docker actions: start refused"
[[ $(docker inspect -f '{{.State.Status}}' envex-e2e-act) == running ]] || fail "docker actions: container not running after start"
act "{:ok, l} = Envex.DockerActions.logs(\"$act_id\"); IO.write Enum.any?(l, fn {_, x} -> x =~ \"nginx\" end)" | grep -q true \
  || fail "docker actions: logs not readable"
docker rm -f envex-e2e-act >/dev/null
ok "docker actions: restart, stop, find stopped, start, read logs"

# Path rewrite: /anower/... reaches the app as /route123/... (whoami echoes
# the request line it got).
docker run -d --name envex-e2e-rw --network envex_edge -l edge.enable=true -l "edge.host=rw.$DOMAIN" -l edge.port=80 \
  -l edge.path=/anower -l edge.backend.path=/route123 traefik/whoami >/dev/null
wait_for "rw.$DOMAIN" 200 15 /anower/x >/dev/null || fail "path rewrite: route not served"
curl -s -H "Host: rw.$DOMAIN" "http://127.0.0.1/anower/x/y?q=1" | grep -q '^GET /route123/x/y?q=1 ' || fail "path rewrite: /anower/x/y not sent as /route123/x/y"
curl -s -H "Host: rw.$DOMAIN" "http://127.0.0.1/anower" | grep -q '^GET /route123 ' || fail "path rewrite: /anower not sent as /route123"
[[ $(code "rw.$DOMAIN" /anowerx) == 404 ]] || fail "path rewrite: /anowerx matched /anower"
docker rm -f envex-e2e-rw >/dev/null
ok "path rewrite: /anower/x/y → /route123/x/y, /anower → /route123, /anowerx not matched"

# Redirects: www → apex keeps path and query (308); a moved section goes to
# a fixed path with a chosen code and port.
docker run -d --name envex-e2e-redir --network envex_edge -l edge.enable=true \
  -l "edge.routes.www.host=www-e2e.$DOMAIN" -l "edge.routes.www.redirect=https://apex-e2e.$DOMAIN" \
  -l "edge.routes.old.host=old-e2e.$DOMAIN" -l edge.routes.old.path=/docs \
  -l "edge.routes.old.redirect=https://new-e2e.$DOMAIN:8443/manual" -l edge.routes.old.redirect.code=302 \
  traefik/whoami >/dev/null
wait_for "www-e2e.$DOMAIN" 308 15 >/dev/null || fail "redirect: www not answering 308"
loc=$(curl -s -o /dev/null -w '%{redirect_url}' -H "Host: www-e2e.$DOMAIN" "http://127.0.0.1/a/b?x=1&y=2")
[[ $loc == "https://apex-e2e.$DOMAIN/a/b?x=1&y=2" ]] || fail "redirect: www went to $loc"
[[ $(curl -s -o /dev/null -w '%{http_code} %{redirect_url}' -H "Host: old-e2e.$DOMAIN" "http://127.0.0.1/docs/intro") == "302 https://new-e2e.$DOMAIN:8443/manual" ]] \
  || fail "redirect: path redirect with code 302 and port"
docker rm -f envex-e2e-redir >/dev/null
ok "redirects: www → apex keeps path and query (308); a section to a fixed path with 302 and a port"

# Request transforms: a header from the client's address, a query parameter
# from a header, another one removed, a literal % in a response header.
docker run -d --name envex-e2e-tf --network envex_edge -l edge.enable=true -l "edge.host=tf.$DOMAIN" -l edge.port=80 \
  -l "edge.headers.request.set.x-client={client_ip}" -l "edge.query.set.db={header:x-db}" -l edge.query.remove=debug \
  -l "edge.headers.response.set.x-note=100%" traefik/whoami >/dev/null
wait_for "tf.$DOMAIN" 200 15 >/dev/null || fail "transforms: route not served (a % in a header must not break Envoy)"
body=$(curl -s -D - -H "Host: tf.$DOMAIN" -H "X-Db: db2" "http://127.0.0.1/q?debug=1&keep=2" | tr -d '\r')
grep -q '^x-note: 100%$' <<<"$body" || fail "transforms: literal % in a response header"
grep -qE '^X-Client: [0-9a-f.:]+$' <<<"$body" || fail "transforms: {client_ip} not set"
req=$(grep -m1 '^GET ' <<<"$body")
[[ $req == *"db=db2"* && $req == *"keep=2"* && $req != *"debug"* ]] || fail "transforms: query not rewritten: $req"
docker rm -f envex-e2e-tf >/dev/null
ok "transforms: {client_ip} header, query parameter from a header, one removed, literal % kept"

# Request mirroring: a copy of each request goes to a container without a
# host (it logs what it gets and answers 500); visitors only get the route's
# own answers, and the copy's Host ends in -shadow.
mirror_srv='import http.server as h
class H(h.BaseHTTPRequestHandler):
    def do_GET(s):
        print(s.headers["Host"], s.path, flush=True); s.send_response(500); s.end_headers()
    def log_message(s, *a): pass
h.HTTPServer(("", 80), H).serve_forever()'
docker run -d --name envex-e2e-mirror --network envex_edge -l edge.enable=true -l edge.service=e2e-mirror -l edge.port=80 \
  python:3-alpine python -c "$mirror_srv" >/dev/null
docker run -d --name envex-e2e-mr --network envex_edge -l edge.enable=true -l "edge.host=mr.$DOMAIN" -l edge.port=80 \
  -l edge.mirror=e2e-mirror traefik/whoami >/dev/null
wait_for "mr.$DOMAIN" 200 15 >/dev/null || fail "mirroring: route not served"
for i in $(seq 1 30); do
  [[ $(curl -s -o /dev/null -w '%{http_code}' -H "Host: mr.$DOMAIN" "http://127.0.0.1/mirror-check?n=$i") == 200 ]] \
    || fail "mirroring: the visitor didn't get the route's own answer"
  docker logs envex-e2e-mirror 2>&1 | grep -q "^mr.$DOMAIN-shadow /mirror-check?n=" && break
  sleep 0.5
done
docker logs envex-e2e-mirror 2>&1 | grep -q "^mr.$DOMAIN-shadow /mirror-check?n=" || fail "mirroring: no copy reached the mirror"
docker rm -f envex-e2e-mr envex-e2e-mirror >/dev/null
ok "mirroring: the copy gets the request (Host mr.$DOMAIN-shadow), the visitor gets the route's 200"

# TCP routes: Envoy forwards a port as plain TCP (here to whoami, so curl
# can check it). Internal: reached from a container as envoy:<port>; an
# allow-list closes it for others. Published (ENVEX_TCP_PORTS, if set):
# reachable from the host, and refused without an allow-list.
probe() { docker run --rm --network envex_edge curlimages/curl -s -m 3 -o /dev/null -w '%{http_code}' "$1" 2>/dev/null || true; }
docker run -d --name envex-e2e-tcp --network envex_edge -l edge.enable=true \
  -l edge.tcp.web.port=15999 -l edge.tcp.web.target_port=80 \
  -l edge.tcp.shut.port=15998 -l edge.tcp.shut.target_port=80 -l edge.tcp.shut.ipallow=192.0.2.0/24 \
  traefik/whoami >/dev/null
for _ in $(seq 1 30); do [[ $(probe http://envoy:15999/) == 200 ]] && break; sleep 0.5; done
[[ $(probe http://envoy:15999/) == 200 ]] || fail "tcp: internal port not forwarded"
[[ $(probe http://envoy:15998/) == 200 ]] && fail "tcp: allow-list let another client through"
# Tagged: rpc may print a startup warning line before the answer.
tcp_pub=$("${DC[@]}" exec -T control_plane bin/envex rpc 'IO.puts("ports:" <> Enum.map_join(Envex.TcpPorts.configured(), ",", fn {lo, _} -> lo end))' 2>/dev/null | sed -n 's/^ports://p')
pub_note="no published port here (ENVEX_TCP_PORTS unset), public part skipped"
if [[ -n $tcp_pub ]]; then
  pport=${tcp_pub%%,*}
  docker run -d --name envex-e2e-tcp-pub --network envex_edge -l edge.enable=true -l "edge.tcp.pub.port=$pport" \
    -l edge.tcp.pub.target_port=80 traefik/whoami >/dev/null
  sleep 2
  [[ $(curl -s -m 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$pport/" || true) == 200 ]] \
    && fail "tcp: a published port without an allow-list was opened"
  docker rm -f envex-e2e-tcp-pub >/dev/null
  docker run -d --name envex-e2e-tcp-pub --network envex_edge -l edge.enable=true -l "edge.tcp.pub.port=$pport" \
    -l edge.tcp.pub.target_port=80 -l edge.tcp.pub.ipallow=172.16.0.0/12,10.0.0.0/8,192.168.0.0/16 traefik/whoami >/dev/null
  for _ in $(seq 1 30); do [[ $(curl -s -m 2 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$pport/" || true) == 200 ]] && break; sleep 0.5; done
  [[ $(curl -s -m 3 -o /dev/null -w '%{http_code}' "http://127.0.0.1:$pport/" || true) == 200 ]] || fail "tcp: published port not reachable from the host"
  docker rm -f envex-e2e-tcp-pub >/dev/null
  pub_note="published port $pport: refused without an allow-list, reachable with one"
fi
docker rm -f envex-e2e-tcp >/dev/null
ok "tcp: internal port forwarded (envoy:15999), allow-list closes it for others; $pub_note"

# UDP routes: Envoy forwards datagrams (here to a tiny echo server). The
# same port numbers as the TCP routes above: UDP ports are separate.
# Internal: reached from a container as envoy:<port>/udp; an allow-list
# drops other clients' datagrams. Published (ENVEX_UDP_PORTS, if set):
# reachable from the host, and refused without an allow-list.
udp_echo='import socket
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.bind(("0.0.0.0",5353))
while True:
  d,a=s.recvfrom(2048);s.sendto(b"echo:"+d,a)'
udp_client='import socket,sys
s=socket.socket(socket.AF_INET,socket.SOCK_DGRAM);s.settimeout(1)
for i in range(3):
  s.sendto(b"ping",(sys.argv[1],int(sys.argv[2])))
  try: print(s.recv(2048).decode()); break
  except OSError: pass
else: print("no reply")'
udp_probe() { docker run --rm --network envex_edge python:3-alpine python -c "$udp_client" envoy "$1" 2>/dev/null || true; }
docker run -d --name envex-e2e-udp --network envex_edge -l edge.enable=true \
  -l edge.udp.echo.port=15999 -l edge.udp.echo.target_port=5353 \
  -l edge.udp.shut.port=15998 -l edge.udp.shut.target_port=5353 -l edge.udp.shut.ipallow=192.0.2.0/24 \
  python:3-alpine python -u -c "$udp_echo" >/dev/null
for _ in $(seq 1 20); do [[ $(udp_probe 15999) == echo:ping ]] && break; sleep 0.5; done
[[ $(udp_probe 15999) == echo:ping ]] || fail "udp: internal port not forwarded"
[[ $(udp_probe 15998) == echo:ping ]] && fail "udp: allow-list let another client through"
udp_pub=$("${DC[@]}" exec -T control_plane bin/envex rpc 'IO.puts("ports:" <> Enum.map_join(Envex.UdpPorts.configured(), ",", fn {lo, _} -> lo end))' 2>/dev/null | sed -n 's/^ports://p')
udp_note="no published UDP port here (ENVEX_UDP_PORTS unset), public part skipped"
if [[ -n $udp_pub ]] && command -v python3 >/dev/null; then
  uport=${udp_pub%%,*}
  host_probe() { python3 -c "$udp_client" 127.0.0.1 "$uport" 2>/dev/null || true; }
  docker run -d --name envex-e2e-udp-pub --network envex_edge -l edge.enable=true -l "edge.udp.pub.port=$uport" \
    -l edge.udp.pub.target_port=5353 python:3-alpine python -u -c "$udp_echo" >/dev/null
  sleep 2
  [[ $(host_probe) == echo:ping ]] && fail "udp: a published port without an allow-list was opened"
  docker rm -f envex-e2e-udp-pub >/dev/null
  docker run -d --name envex-e2e-udp-pub --network envex_edge -l edge.enable=true -l "edge.udp.pub.port=$uport" \
    -l edge.udp.pub.target_port=5353 -l edge.udp.pub.ipallow=172.16.0.0/12,10.0.0.0/8,192.168.0.0/16 \
    python:3-alpine python -u -c "$udp_echo" >/dev/null
  for _ in $(seq 1 20); do [[ $(host_probe) == echo:ping ]] && break; sleep 0.5; done
  [[ $(host_probe) == echo:ping ]] || fail "udp: published port not reachable from the host"
  docker rm -f envex-e2e-udp-pub >/dev/null
  udp_note="published UDP port $uport: refused without an allow-list, reachable with one"
fi
docker rm -f envex-e2e-udp >/dev/null
ok "udp: internal port forwarded (envoy:15999/udp), allow-list drops others; $udp_note"

# Lua middleware: a header added on the way in and out; an error answers 503
# (fail-closed); a syntax error holds back only its own route.
docker run -d --name envex-e2e-mw --network envex_edge -l edge.enable=true \
  -l "edge.routes.ok.host=mw.$DOMAIN" -l edge.routes.ok.middlewares=tag \
  -l "edge.routes.boom.host=mw-boom.$DOMAIN" -l edge.routes.boom.middlewares=boom \
  -l "edge.routes.broken.host=mw-broken.$DOMAIN" -l edge.routes.broken.middlewares=broken \
  -l 'edge.middleware.tag.lua=function on_request(h) h:headers():add("x-mw", "in") end function on_response(h) h:headers():add("x-mw-out", "out") end' \
  -l 'edge.middleware.boom.lua=function on_request(h) error("boom") end' \
  -l 'edge.middleware.broken.lua=function on_request(h) h:headers(:add end' \
  -l edge.port=80 traefik/whoami >/dev/null
wait_for "mw.$DOMAIN" 200 15 >/dev/null || fail "middleware: route not served"
resp=$(curl -s -D - -H "Host: mw.$DOMAIN" http://127.0.0.1/ | tr -d '\r')
grep -q '^X-Mw: in$' <<<"$resp" && grep -q '^x-mw-out: out$' <<<"$resp" || fail "middleware: headers not added"
[[ $(code "mw-boom.$DOMAIN") == 503 ]] || fail "middleware: an error didn't answer 503"
[[ $(code "mw-broken.$DOMAIN") == 404 ]] || fail "middleware: a syntax error didn't hold its route back"
[[ $(code "whoami.$DOMAIN") == 200 ]] || fail "middleware: a broken middleware affected another site"
docker rm -f envex-e2e-mw >/dev/null
ok "middleware: headers in and out; an error answers 503; a syntax error holds back only its own route"

# Wasm middleware (the sample module, examples/wasm/add-header): a header
# added; a plugin answering 403; a plugin that rejects its config is
# quarantined, so routing doesn't freeze (a new route is still served).
wasm_copied=
if [[ ! -f deploy/wasm/add_header.wasm ]]; then
  cp examples/wasm/add-header/add_header.wasm deploy/wasm/ && chmod 644 deploy/wasm/add_header.wasm && wasm_copied=1
fi
docker run -d --name envex-e2e-wasm --network envex_edge -l edge.enable=true -l edge.port=80 \
  -l edge.middleware.e2e-greet.wasm=add_header.wasm -l 'edge.middleware.e2e-greet.config={"header":"x-greet","value":"from wasm"}' \
  -l edge.middleware.e2e-deny.wasm=add_header.wasm -l 'edge.middleware.e2e-deny.config={"deny":true}' \
  -l edge.middleware.e2e-bad.wasm=add_header.wasm -l 'edge.middleware.e2e-bad.config={"header":5}' \
  -l "edge.routes.greet.host=wasm.$DOMAIN" -l edge.routes.greet.middlewares=e2e-greet \
  -l "edge.routes.deny.host=wasm-deny.$DOMAIN" -l edge.routes.deny.middlewares=e2e-deny \
  -l "edge.routes.bad.host=wasm-bad.$DOMAIN" -l edge.routes.bad.middlewares=e2e-bad \
  traefik/whoami >/dev/null
wait_for "wasm.$DOMAIN" 200 20 >/dev/null || fail "wasm: route not served (quarantine didn't unfreeze routing?)"
curl -s -H "Host: wasm.$DOMAIN" http://127.0.0.1/ | grep -q '^X-Greet: from wasm' || fail "wasm: header not added"
[[ $(code "wasm-deny.$DOMAIN") == 403 ]] || fail "wasm: plugin answer not passed on"
[[ $(code "wasm-bad.$DOMAIN") == 404 ]] || fail "wasm: a plugin Envoy can't load was routed"
docker run -d --name envex-e2e-wasm-after --network envex_edge -l edge.enable=true -l "edge.host=wasm-after.$DOMAIN" -l edge.port=80 traefik/whoami >/dev/null
wait_for "wasm-after.$DOMAIN" 200 15 >/dev/null || fail "wasm: routing stayed frozen after a refused plugin"
docker rm -f envex-e2e-wasm envex-e2e-wasm-after >/dev/null
[[ -n $wasm_copied ]] && rm -f deploy/wasm/add_header.wasm
ok "wasm: header added; plugin answers 403; a plugin Envoy refuses is quarantined and routing goes on"

# Servers: a second Envoy (server "e2e-other") gets the routes naming it
# and the unscoped ones; this server's Envoy doesn't get the former.
docker run -d --name envex-e2e-srv --network envex_edge -l edge.enable=true -l edge.port=80 \
  -l "edge.routes.other.host=other.$DOMAIN" -l edge.routes.other.servers=e2e-other traefik/whoami >/dev/null
docker run -d --name envex-e2e-envoy2 --network envex_mesh -v "$PWD/deploy/envoy/envoy.yaml:/etc/envoy/envoy.yaml:ro" \
  envoyproxy/envoy:v1.40-latest -c /etc/envoy/envoy.yaml --service-node e2e-envoy-2 --service-cluster e2e-other >/dev/null
docker network connect envex_edge envex-e2e-envoy2
envoy2=$(docker inspect -f '{{(index .NetworkSettings.Networks "envex_edge").IPAddress}}' envex-e2e-envoy2)
code2() { docker run --rm --network envex_edge curlimages/curl -s --max-time 2 -o /dev/null -w '%{http_code}' -H "Host: $1" "http://$envoy2:8080/"; }
for _ in $(seq 1 40); do [[ $(code2 "other.$DOMAIN") == 200 ]] && break; sleep 0.5; done
[[ $(code2 "other.$DOMAIN") == 200 ]] || fail "servers: the second Envoy doesn't serve its route"
[[ $(code2 "whoami.$DOMAIN") == 200 ]] || fail "servers: the second Envoy doesn't serve unscoped routes"
[[ $(code "other.$DOMAIN") == 404 ]] || fail "servers: this server serves a route meant for another"
# One site on two servers, each with its own backend: the route naming
# e2e-other wins there; this server keeps serving the demo's.
docker run -d --name envex-e2e-srv2 --network envex_edge -l edge.enable=true -l edge.port=80 \
  -l "edge.routes.same.host=whoami.$DOMAIN" -l edge.routes.same.servers=e2e-other traefik/whoami >/dev/null
own=$(docker inspect -f '{{.Config.Hostname}}' envex-e2e-srv2)
body2() { docker run --rm --network envex_edge curlimages/curl -s --max-time 2 -H "Host: $1" "http://$envoy2:8080/"; }
for _ in $(seq 1 40); do body2 "whoami.$DOMAIN" | grep -q "^Hostname: $own" && break; sleep 0.5; done
body2 "whoami.$DOMAIN" | grep -q "^Hostname: $own" || fail "servers: the second Envoy doesn't use its own backend for a shared site"
curl -s -H "Host: whoami.$DOMAIN" http://127.0.0.1/ | grep -q "^Hostname: $own" && fail "servers: this server uses the other server's backend"
docker rm -f envex-e2e-srv envex-e2e-srv2 envex-e2e-envoy2 >/dev/null
ok "servers: a second Envoy gets its own routes and the shared ones, and its own backend for a site on both; this one doesn't get the other's"

# One curl, one keep-alive connection: fast enough on any machine.
limited=$(curl -s -H "Host: app.$DOMAIN" -o /dev/null -w '%{http_code}\n' \
  $(printf 'http://127.0.0.1/api/ %.0s' $(seq 80)) | grep -c 429 || true)
[[ $limited -gt 0 ]] || fail "rate limit 20/s (burst 40) never answered 429 to 80 quick requests"
ok "rate limit: $limited/80 quick requests got 429"
sleep 2 # let the bucket refill

# Fail-closed: a route naming an undefined policy is not served at all...
docker run -d --name envex-e2e-held --network envex_edge -l edge.enable=true -l "edge.host=held.$DOMAIN" \
  -l edge.port=80 -l edge.policies=e2e-ghost traefik/whoami >/dev/null
sleep 1.5
[[ $(code "held.$DOMAIN") == 404 ]] || fail "route with an undefined policy was served"
[[ $("${DC[@]}" exec -T control_plane bin/envex rpc 'IO.puts(Enum.any?(Envex.Planner.current().diagnostics, &(&1.code == :policy_unresolved)))' 2>/dev/null | tr -d '\r' | tail -1) == true ]] \
  || fail "no policy_unresolved diagnostic"
# ...until any container defines it.
docker run -d --name envex-e2e-policy --network envex_edge -l edge.enable=true \
  -l edge.policy.e2e-ghost.headers.response.set.x-e2e=yes traefik/whoami >/dev/null
wait_for "held.$DOMAIN" 200 5 >/dev/null || fail "route not served once its policy was defined"
curl -s -o /dev/null -D - -H "Host: held.$DOMAIN" http://127.0.0.1/ | grep -qi '^x-e2e: yes' || fail "defined policy not applied"
docker rm -f envex-e2e-held envex-e2e-policy >/dev/null
ok "fail-closed: held back while its policy was missing, served with it once defined"

# Envoy pushes its access logs and stats (no admin polling): requests just
# made show up in the console's traffic figures and request log within ~3 s.
tel() { "${DC[@]}" exec -T control_plane bin/envex rpc "$1" 2>/dev/null | tr -d '\r' | tail -1; }
for _ in $(seq 10); do curl -s -o /dev/null -H "Host: whoami.$DOMAIN" "http://127.0.0.1/telemetry-probe?key=e2e-hidden"; done
for _ in $(seq 30); do
  seen=$(tel 'IO.puts(Enum.count(Envex.Telemetry.requests(), &(&1.path == "/telemetry-probe")))')
  [[ ${seen:-0} -ge 10 ]] && break; sleep 0.25; done
[[ ${seen:-0} -ge 10 ]] || fail "pushed access logs: $seen/10 probe requests reached the console"
[[ $(tel 'IO.puts(Enum.any?(Envex.Telemetry.requests(), &String.contains?(&1.path, "e2e-hidden")))') == false ]] \
  || fail "a query string reached the console"
live=$(tel 'IO.puts(Enum.all?(Map.values(Envex.Telemetry.nodes()), & &1.live?) and Envex.Telemetry.nodes() != %{})')
[[ $live == true ]] || fail "no pushed Envoy stats (live=$live)"
ok "telemetry pushed by Envoy: requests and stats reach the console (no query strings)"

docker run -d --name envex-e2e-probe --network envex_edge -l edge.enable=true -l "edge.host=probe.$DOMAIN" -l edge.port=80 traefik/whoami >/dev/null
ms=$(wait_for "probe.$DOMAIN" 200 5) || fail "new container not routed within 5s"; ok "docker run → routable in ${ms}ms"
docker stop -t 1 envex-e2e-probe >/dev/null
ms=$(wait_for "probe.$DOMAIN" 404 5) || fail "stopped container still routed"; ok "docker stop → unrouted ${ms}ms later"

tmp=$(mktemp)
(for _ in $(seq 800); do curl -s --max-time 5 -o /dev/null -w '%{http_code} %{time_total} exit=%{exitcode}\n' -H "Host: whoami.$DOMAIN" http://127.0.0.1/ || true; done > "$tmp") & load=$!
for _ in 1 2; do sleep 0.4; "${DEMO[@]}" up -d --scale whoami=4 >/dev/null 2>&1; sleep 0.8; "${DEMO[@]}" up -d --scale whoami=2 >/dev/null 2>&1; done
wait $load
bad=$(grep -vc '^200 ' "$tmp" || true); slowest=$(sort -k2 -n "$tmp" | tail -1 | cut -d' ' -f2)
details=$(grep -v '^200 ' "$tmp" | tr '\n' ';' || true); rm -f "$tmp"
[[ $bad == 0 ]] || fail "$bad non-200 responses while scaling (code time curl-exit): $details"; ok "scale 2→4→2 twice under load: 800/800 OK (slowest ${slowest}s)"

# A replica that reads the request, then drops the connection (like an app
# killed mid-request). GETs must be retried on a healthy replica; POSTs must
# not be replayed (some fail, and that is correct).
docker rm -f envex-e2e-reset >/dev/null 2>&1 || true
docker run -d --name envex-e2e-reset --network envex_edge -l edge.enable=true -l "edge.host=whoami.$DOMAIN" \
  -l edge.port=80 -l "edge.service=envex-demo-whoami" busybox \
  sh -c 'while true; do nc -l -p 80 -e sh -c "read line"; done' >/dev/null
sleep 1
get_bad=0; post_bad=0
for _ in $(seq 30); do
  [[ $(curl -s -o /dev/null -m 3 -w '%{http_code}' -H "Host: whoami.$DOMAIN" http://127.0.0.1/) == 200 ]] || get_bad=$((get_bad+1))
  [[ $(curl -s -o /dev/null -m 3 -w '%{http_code}' -X POST -d x=1 -H "Host: whoami.$DOMAIN" http://127.0.0.1/) == 200 ]] || post_bad=$((post_bad+1))
done
docker rm -f envex-e2e-reset >/dev/null
[[ $get_bad == 0 ]] || fail "$get_bad/30 GETs failed although a healthy replica existed"
[[ $post_bad -gt 0 ]] || fail "no POST hit the resetting replica; test inconclusive"
ok "reset mid-request: 30/30 GETs retried OK, POSTs not replayed ($post_bad/30 failed as expected)"

"${DC[@]}" restart xds_server >/dev/null 2>&1
[[ $(code "whoami.$DOMAIN") == 200 ]] || fail "routing lost during xds_server restart"
sleep 3
"${DEMO[@]}" up -d --scale whoami=3 >/dev/null 2>&1
seen=0; for _ in $(seq 50); do
  seen=$(for _ in $(seq 24); do curl -s -H "Host: whoami.$DOMAIN" http://127.0.0.1/ | grep ^Hostname; done | sort -u | wc -l)
  [[ $seen == 3 ]] && break; sleep 0.1; done
[[ $seen == 3 ]] || fail "after xds_server restart, scaling not applied ($seen/3)"; ok "xds_server restart: routes kept, control plane re-synced"

"${DC[@]}" restart control_plane >/dev/null 2>&1
[[ $(code "whoami.$DOMAIN") == 200 ]] || fail "routing lost during control_plane restart"
"${DEMO[@]}" up -d --scale whoami=2 >/dev/null 2>&1
sleep 4
seen=$(for _ in $(seq 24); do curl -s -H "Host: whoami.$DOMAIN" http://127.0.0.1/ | grep ^Hostname; done | sort -u | wc -l)
[[ $seen == 2 ]] || fail "after control_plane restart, scale-down not applied ($seen/2)"; ok "control_plane restart: routes kept, Docker re-listed"

echo "e2e: all checks passed"
