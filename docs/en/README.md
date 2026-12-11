# envex user guide

*Українською: [посібник користувача](../uk/README.md).*

envex puts your web apps, APIs and other services on the internet (or on your
office network) behind one fast, secure entry point. You run your apps in
Docker as usual and add a few labels; envex picks them up within seconds and
routes traffic to them, with HTTPS certificates, access rules and live
statistics. A web console shows everything that happens and lets you change
the routing visually.

Under the hood, [Envoy](https://www.envoyproxy.io/) carries the traffic, and
envex is its control plane: it watches Docker (and, optionally, route files,
the visual editor and Kubernetes), works out the routing, and hands it to
Envoy without restarts or dropped connections.

![The Overview page](../images/en/overview.png)

## Contents

1. [Installation](install.md): the Debian/Ubuntu package, setup, DNS and ports
2. [Your first route](first-route.md): labels, HTTPS, several hosts and paths
3. [The console](console.md): a tour of every page
4. [Route options](route-options.md): policies, rate limits, CORS, headers, redirects and rewrites
5. [Access control](access-control.md): IP allow-lists, passwords, sign-in with envex or an identity provider
6. [TCP and UDP](tcp-udp.md): databases, TLS passthrough, DNS and other non-HTTP services
7. [Route files](route-files.md): backends outside Docker (a NAS, a VM, another server)
8. [The Connector](connector.md): routing in a visual editor
9. [Users and single sign-on](users.md): console accounts, roles, OpenID Connect
10. [Several servers](servers.md): one console for many servers
11. [Kubernetes](kubernetes.md): Ingress and the Gateway API
12. [Operations](operations.md): the `envex` command, settings, upgrades, backups and troubleshooting

## Technical references

- [Label reference](../LABELS.md): every label and option, with the exact rules
- [Kubernetes guide](../KUBERNETES.md): the Helm chart and every supported resource
- [Architecture](../ARCHITECTURE.md): how envex is built, and its roadmap

## Words used in this guide

| Word | Meaning |
|---|---|
| **Route** | A rule that sends requests for a host (and path) to a service |
| **Service** | Where requests go: one or more containers (replicas) or addresses |
| **Endpoint** | One address of a service, e.g. one container |
| **Policy** | A reusable set of route options (allow-list, rate limit, headers…) |
| **Envoy proxy** | The program that receives the traffic; envex configures it |
| **Server** | A machine with an Envoy; envex can manage several |
