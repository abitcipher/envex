# The console

The console shows what envex is doing, live: which routes exist, how much
traffic they carry, what went wrong and why. Every page updates by itself;
there is no need to reload.

Sign in at `https://console.<your domain>` (or through an SSH tunnel at
`http://localhost:4000`, see [Installation](install.md#4-open-the-console)).
Each page has an **ⓘ** next to its title and next to many fields: hover or
tap it for an explanation.

What you can do depends on your role (see [Users](users.md)): a **viewer**
only looks, an **operator** can also change the routing, and an **admin**
can also manage users, API tokens and servers.

## The status bar

The bar at the top of every page shows, from left to right:

- **routing problems**: the number of routes held back or with warnings
  (click it to see them on Overview);
- **Generation**: how many times envex has worked out a new routing plan;
- **Envoys**: how many Envoy proxies are connected;
- the version of the xDS server, which hands the plan to Envoy.

## Overview

![Overview](../images/en/overview.png)

The starting page. At the top, counts of hosts, services, endpoints, Envoy
proxies and problems. Below:

- **Traffic**: requests per second, the share of server errors (5xx), how
  long requests take (95% are faster than the *p95* value) and the busiest
  routes.
- **Topology**: how hosts lead to routes, services and their endpoints. Drag
  to move around, scroll to zoom; a dot is green when that part is serving.
- **Problems**: everything envex couldn't route as asked, with the reason.

## Routes

![Routes](../images/en/routes.png)

Every HTTP route: its hosts and path, the service behind it, how many
endpoints are serving, the last minute of traffic, and the options that
apply (policies as blue pills, the route's own options as text, a file
name for routes from [route files](route-files.md)). Below come the
[TCP and UDP](tcp-udp.md) routes, with their port, reach (public or
internal) and allowed clients. Type in the filter box to find a route by
host, path, service or policy.

**Disable** takes a route out of service at once, whatever its labels say,
until you enable it again: useful when an app misbehaves.

## Connector

The visual editor: draw domains, paths, policies and services as blocks and
connect them. See [The Connector](connector.md).

## Policies

![Policies](../images/en/policies.png)

Every named policy: its options, which containers or files define it, and
which routes use it. Policies themselves are defined in labels, route files
or the Connector; see [Route options](route-options.md).

## Requests

![Requests](../images/en/requests.png)

The latest requests, newest first, as they happen: time, method, host and
path, status, duration, the route and service that handled them, the
endpoint that answered and the client's address. Filter by text or status
(for example, only errors), or **Pause** to look at something closely. At
most 100 requests per second are shown; the statistics elsewhere count all
of them.

## Services

![Services](../images/en/services.png)

Every service with its endpoints: address, container, Docker's view
(running, starting, unhealthy…) and Envoy's view (healthy, or why not),
with live traffic per endpoint. At the top, **Labelled but not routed**
lists containers that asked for a route but didn't get one, with the
reason. Operators can restart, stop and start containers and read their
logs from here.

## Servers

![Servers](../images/en/servers.png)

The servers envex manages: this one (`main`) and any you add. For each, its
Envoy proxies, their version and how many routes they serve. **Add a
server** creates the installation kit for a new one; see
[Several servers](servers.md).

## Envoy proxies

![Envoy proxies](../images/en/proxies.png)

Each connected Envoy and its five kinds of configuration (listeners, routes,
clusters, endpoints, certificates: LDS, RDS, CDS, EDS and SDS). *in sync*
means Envoy accepted the latest plan. If Envoy rejects something, the
reason appears here and on Timeline, and the previous configuration stays
in force.

## Certificates

![Certificates](../images/en/certificates.png)

Every HTTPS host: its certificate, when it expires, and its state (issued,
pending, failed with the certificate authority's reason, or waiting for DNS).
Renewal is automatic, a month before expiry.

## Timeline

![Timeline](../images/en/timeline.png)

What happened, newest first: new routing plans (with what changed), each
push to Envoy and Envoy's answer, problems, certificate events and Docker
actions. The buttons at the top narrow it down.

## Inspector

![Inspector](../images/en/inspector.png)

For a closer look: the routing plan of each generation, and what changed
from the one before; the Envoy configuration envex intends; and a comparison
of what Envoy actually runs with what envex intended. Useful for finding out
exactly why a request goes where it goes.

## Route tester

![Route tester](../images/en/tester.png)

Enter a host, path, method and headers to see which route would handle the
request, which service gets it, the path the app receives and every policy
on the way. **Send** then sends that request through Envoy for real and
shows the answer.

## Settings

![Settings](../images/en/settings.png)

- **Appearance**: language and colour theme (for this browser).
- **Topology**: how the Overview's topology looks.
- **Docker discovery, Kubernetes, Data plane, HTTPS & certificates, Console
  access**: the server's settings, read-only here; each shows the setting's
  name to change in `/etc/envex/envex.env` (`sudo envex edit`).
- **Your account**: change your password.
- **Users** and **API tokens** (admins): see [Users](users.md).

Next: [route options](route-options.md).
