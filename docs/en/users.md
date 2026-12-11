# Users and single sign-on

## Roles

Every console account has one of three roles:

| Role | Can |
|---|---|
| **Viewer** | see everything, change nothing |
| **Operator** | also change the routing: the Connector, disabling routes, restarting and stopping containers, reading their logs |
| **Admin** | also manage users, API tokens and servers |

The role is shown next to your name in the menu.

## The admin account

The `admin` account (the password you chose in `envex setup`) is the
**break-glass** account: always an admin, and changed only on the server
itself, so it still works when everything else fails:

```sh
sudo envex admin-password
```

Changing it signs that account out everywhere.

## Local users

Admins add users on **Settings → Users**: a name, a role and a first
password. Users change their own password on **Settings → Your account**.
Changing a user's password, role or status (disabled) signs them out of
every browser at once.

## Single sign-on (OpenID Connect)

If your team already signs in with an identity provider (Authelia,
Authentik, Keycloak, Google Workspace, Microsoft Entra…), the console can
use it:

1. In the provider, register a client (an "application") for envex with the
   redirect address `https://console.example.com/auth/oidc/callback`.
2. Put its details in your settings (`sudo envex edit`):

   ```sh
   ENVEX_OIDC_ISSUER=https://auth.example.com
   ENVEX_OIDC_CLIENT_ID=envex
   ENVEX_OIDC_CLIENT_SECRET=...
   ENVEX_OIDC_ROLES=envex-admins=admin,ops=operator,staff=viewer
   ENVEX_OIDC_NAME=Authelia        # the button says "Sign in with Authelia"
   ```

3. Save; envex restarts, and the sign-in page gets a **Sign in with …**
   button.

`ENVEX_OIDC_ROLES` maps the provider's **groups** to roles. A user's role
comes from their groups each time it's checked, so removing someone from a
group in the provider takes effect in envex too. Users in none of the
listed groups are refused. Single sign-on sessions last 12 hours.

## Signing in to your apps

Console accounts can also open your apps protected with
`edge.signin: "envex"`: see [access control](access-control.md#envex-sign-in-only-your-console-users).

## API tokens

For scripts and monitoring, admins create **API tokens** on
**Settings → API tokens**. A token is shown once; envex keeps only a hash
of it. Tokens give read-only access to the API:

```sh
curl -H "Authorization: Bearer envex_..." https://console.example.com/api/v1/routes
```

| Endpoint | Returns |
|---|---|
| `/api/v1/status` | overall state and problems |
| `/api/v1/routes` | every route |
| `/api/v1/services` | services and endpoints |
| `/api/v1/nodes` | connected Envoy proxies |
| `/api/v1/certificates` | certificates |
| `/api/v1/traffic` | traffic statistics |
| `/api/v1/timeline` | recent events |

For uptime monitors, `GET /healthz` needs no token and answers `ok`,
`degraded` or `error` (with status 503).

Next: [several servers](servers.md).
