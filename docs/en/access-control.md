# Access control

Not every app should be open to everyone. envex can check who is asking
before a request reaches your app, in four ways that can be combined:

| Way | Good for | The visitor sees |
|---|---|---|
| **IP allow-list** | office networks, VPNs, admin tools | nothing, or 403 if not allowed |
| **Password (basic auth)** | a quick lock on a small app | the browser's password prompt |
| **envex sign-in** | your own tools, for your console users | the envex sign-in page |
| **An identity provider** (Authelia, Authentik, oauth2-proxy) | many users, two-factor sign-in | the provider's sign-in page |

All of them are **fail-closed**: if a check can't be made (a typo, an auth
service that is down), the request is refused, never let through.

## IP allow-lists

```yaml
      edge.ipallow: "203.0.113.0/24, 198.51.100.7, 2001:db8::/32"
```

Only these addresses (single addresses or ranges, IPv4 or IPv6) get
through; everyone else gets **403 Forbidden**. As a named policy, for
several apps:

```yaml
      edge.policy.office.ipallow: "203.0.113.0/24"
      edge.policies: "office"
```

> If envex runs behind another proxy or a CDN, the address envex sees is
> that proxy's. Allow-lists are meant for clients that reach envex directly.

## A password (basic auth)

Make a password hash (the password itself is never stored):

```sh
docker run --rm -it httpd:alpine htpasswd -nB alice
```

It prints `alice:$2y$05$...`. Put the part after `alice:` into a label,
writing every `$` as `$$` in a Compose file:

```yaml
      edge.basicauth.users.alice: "$$2y$$05$$...."
      edge.basicauth.realm: "Billing"       # shown in the browser's prompt
      edge.ratelimit: "10/s"                # slows down password guessing
```

One label per user. Only strong hashes are accepted (bcrypt, as above, or
argon2id); plain passwords and old weak hash types are refused, because
anyone who can run `docker inspect` can read labels. Without valid
credentials the answer is **401**. Your app receives the user name in the
`x-forwarded-user` header and never sees the password.

## envex sign-in: only your console users

The simplest way to keep an app to yourself and your team, with nothing
else to run:

```yaml
      edge.signin: "envex"
```

A visitor who isn't signed in to the envex console goes to its sign-in
page, then comes back. Every console account works: the `admin`, users you
add, and single sign-on users. To allow only some of them:

```yaml
      edge.signin.users: "alice,bob"
      edge.signin.groups: "ops,staff"     # groups from single sign-on
```

Your app receives `Remote-User` (the user name) and, for single sign-on
users, `Remote-Groups`; envex removes these headers from visitors' own
requests, so they can't be faked.

What it needs:

- **The console must be reachable by your visitors**: open it to the
  internet in the setup (`--console-public`), or set
  `ENVEX_SIGNIN_CONSOLE_URL` to its address.
- **The app must be under your envex domain** (`ENVEX_DOMAIN`), e.g.
  `admin.example.com` for `example.com`: the sign-in cookie is set for the
  domain.
- **HTTPS** (`edge.tls: "true"`) is strongly recommended.

Signing out of the console, or a change to the user (password, role,
disabled), ends access to these apps everywhere.

## An identity provider (forward auth)

If you already run Authelia, Authentik or oauth2-proxy (for example, for
two-factor sign-in), envex asks it about every request:

```yaml
      edge.forwardauth.url: "http://authelia:9091/api/authz/forward-auth"
      edge.forwardauth.response_headers: "Remote-User, Remote-Groups, Remote-Email"
```

| Provider | `forwardauth.url` |
|---|---|
| Authelia 4.38+ | `http://authelia:9091/api/authz/forward-auth` |
| Authentik (embedded outpost) | `http://authentik-server:9000/outpost.goauthentik.io/auth/traefik` |
| oauth2-proxy | `http://oauth2-proxy:4180/oauth2/auth` |

The provider decides: a "yes" (any 2xx answer) lets the request through and
copies the named headers to your app; anything else (usually a redirect to
its sign-in page) goes back to the visitor as it is. If the provider can't
be reached, visitors get **503**, never your app unchecked. The provider's
own sign-in page is an ordinary envex route on its container. More details
in the [reference](../LABELS.md#policies-route-options).

## Combining them

Checks run in this order: IP allow-list, rate limit, then password or
sign-in. So an office-only admin tool with sign-in is:

```yaml
      edge.policies: "office"
      edge.signin: "envex"
      edge.tls: "true"
```

`signin` and `forwardauth` can't both be on one route.

## Seeing it work

The **Routes** page lists each route's checks ("envex sign-in", "basic
auth (1 user)", allow-lists), and the **Requests** page shows refused
requests with their status: 403 for an allow-list, 401 for a missing
password, 302 for a redirect to sign in.

![Requests, with refused ones](../images/en/requests.png)

Next: [TCP and UDP](tcp-udp.md).
