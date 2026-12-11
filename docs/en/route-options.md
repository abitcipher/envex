# Route options

A route can do more than forward requests: limit how fast clients may call
it, allow browsers from other sites, add security headers, compress
answers, retry failures, redirect, rewrite paths and more. This page shows
the common ones; the [label reference](../LABELS.md#policies-route-options)
lists every option with its exact rules.

The examples use labels. The same options work in
[route files](route-files.md) (without the `edge.` prefix) and in the
[Connector](connector.md)'s Policy block.

## Options on one route, or as a named policy

Set an option **on the route itself**:

```yaml
    labels:
      edge.enable: "true"
      edge.host: "api.example.com"
      edge.ratelimit: "20/s"
      edge.cors.origins: "https://shop.example.com"
```

Or define a **named policy** once and use it on many routes. Any container
can define it (the app itself, or a tiny container that only holds
policies), and every route lists the policies it wants:

```yaml
      # defined once:
      edge.policy.baseline.headers.response.set.x-frame-options: "DENY"
      edge.policy.baseline.headers.response.set.x-content-type-options: "nosniff"
      edge.policy.baseline.headers.response.remove: "server"
      edge.policy.baseline.compress: "true"
      # used by name, on any number of routes:
      edge.policies: "baseline"
```

A route can use several policies (`edge.policies: "baseline,office"`) and
its own options on top; for the same option the later one wins. The
**Policies** page shows each policy, where it is defined and who uses it.

> **Safe by default:** a route that names a policy that doesn't exist, or
> has an invalid option, is **held back** (not served) instead of being
> served without the protection it asked for. The console shows why.

## Rate limits

```yaml
      edge.ratelimit: "100/s"          # or 600/min, 10000/h
      edge.ratelimit.burst: "200"      # short bursts above the rate
```

Clients above the limit get **429 Too Many Requests** with a `retry-after`
header. Every request counts, including images and scripts: a page that
loads 40 files at once needs a burst of at least 40. Each Envoy counts on
its own.

## CORS: calls from web pages on other sites

```yaml
      edge.cors.origins: "https://shop.example.com"   # or * for any site
      edge.cors.methods: "GET, POST, DELETE"
      edge.cors.headers: "authorization, content-type"
      edge.cors.credentials: "true"                   # send cookies too
```

envex answers the browser's preflight requests itself.

## Headers

```yaml
      edge.headers.request.set.x-env: "prod"              # to the app
      edge.headers.request.remove: "x-debug"
      edge.headers.response.set.strict-transport-security: "max-age=31536000"
      edge.headers.response.remove: "x-powered-by"
```

Values can use what the request contains: `{client_ip}`, `{host}`,
`{path}`, `{method}`, `{header:x-name}` and `{query:name}`:

```yaml
      edge.headers.request.set.x-client: "{client_ip}"
      edge.query.set.db: "{header:x-tenant}"    # add a query parameter
      edge.query.remove: "debug"                 # remove one
```

## Compression, retries, timeouts

```yaml
      edge.compress: "true"      # gzip answers when the browser accepts it
      edge.retries: "3"          # retry failures that are safe to retry
      edge.timeout: "30s"        # give up after this long (default 15s)
```

## Redirects

A route can answer with a redirect instead of forwarding, so it needs no app
behind it:

```yaml
      edge.host: "old.example.com"
      edge.redirect: "https://example.com"          # keeps the path: /a → https://example.com/a
```

```yaml
      edge.host: "www.example.com"
      edge.redirect.host: "example.com"             # change only the host
      edge.redirect.code: "301"                      # default 308
```

The Connector has a ready-made **www → main domain** template.

## Rewriting the path

```yaml
      edge.path: "/api"
      edge.strip_prefix: "true"      # /api/orders reaches the app as /orders
```

```yaml
      edge.path: "/shop"
      edge.backend.path: "/store"    # /shop/cart reaches the app as /store/cart
```

## Sending some requests elsewhere

Routes can match on more than the host and path: a method, a header or a
query parameter. A second service with

```yaml
      edge.host: "shop.example.com"
      edge.match.header.x-env: "canary"
```

receives only the requests that carry `x-env: canary`; everything else
still goes to the main shop. To split traffic by share instead, run both
versions as replicas of one service (the same `edge.service`) and give each
an `edge.weight`.

## Apps that speak HTTPS or gRPC

```yaml
      edge.backend.tls: "true"                    # the app itself wants HTTPS
      edge.backend.tls.servername: "portainer"    # the name its certificate has
      edge.protocol: "grpc"                       # or h2c (HTTP/2 without TLS)
```

`edge.backend.tls.insecure: "true"` accepts a self-signed certificate; the
console marks such routes.

## Your own code: Lua and Wasm middleware

For anything the options can't do, a small Lua script, or a compiled
WebAssembly plugin, can run on each request and response: check a token,
pick a database by tenant, answer some requests directly. See
[Lua middleware](../LABELS.md#lua-middleware) and
[Wasm middleware](../LABELS.md#wasm-middleware) in the reference; in the
Connector, it is the **Middleware** block.

## The order things happen in

A request meets the options in this order: CORS, IP allow-list, rate limit,
password or sign-in, header and query changes, middleware, your app, then
compression on the way back. So a refused visitor never reaches your app,
and a rate limit protects the password check too.

The **Route tester** shows, for any request, every option on its way:

![The Route tester](../images/en/tester.png)

(Here the API answers with a redirect: it has HTTPS, and the tester's
request was plain HTTP.)

Next: [access control](access-control.md).
