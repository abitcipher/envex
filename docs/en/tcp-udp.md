# TCP and UDP

Besides websites and APIs, envex forwards plain network connections:
databases, caches, mail, DNS, VPNs, game servers. These routes don't look
inside the traffic; they pass it to your service as it is.

## TCP: databases and other services

```yaml
  cache:
    image: redis:7-alpine
    networks: [envex_edge]
    labels:
      edge.enable: "true"
      edge.tcp.cache.port: "16379"          # envex listens here
      edge.tcp.cache.target_port: "6379"    # the container's port
      edge.tcp.cache.ipallow: "10.20.0.0/16"
```

`cache` is a name you choose for the route. A container can have several
TCP routes, and HTTP routes too.

### Internal or public

A TCP route is **internal** to start with: other containers on the
`envex_edge` network reach it at `envoy:16379`. That alone is useful, for
example to reach a database on another server through envex (see
[route files](route-files.md)) with one fixed name for your apps.

To make it reachable **from outside the server**, publish the port in your
settings (`sudo envex edit`):

```sh
ENVEX_TCP_PORTS=16379            # several: 15432-15440,3307
```

envex restarts Envoy once to open the new ports. A route on a published
port **must** have an `ipallow` list, or envex keeps it off: Docker opens
published ports past your firewall (`ufw`), so the allow-list is what
protects them. Clients that aren't allowed are disconnected at once.

The **Routes** page lists TCP routes with their port, reach (internal or
public), allowed clients and where they go:

![TCP and UDP routes on the Routes page](../images/en/routes.png)

## TLS passthrough: apps with their own certificate

Some services must handle their own TLS: a mail server, a database with
TLS, an app that checks client certificates. envex can forward their
encrypted connections untouched, chosen by the name the client asks for:

```yaml
      edge.tcp.mail.sni: "mail.example.com"
      edge.tcp.mail.target_port: "443"
```

Without a `port`, these connections arrive on envex's usual HTTPS port 443,
next to your other HTTPS sites: connections for `mail.example.com` go to the
app still encrypted, everything else is served by envex as before. A name
can be passed through or have an envex certificate, not both.

## UDP: DNS, VPNs, game servers

```yaml
  dns:
    image: coredns/coredns
    networks: [envex_edge]
    labels:
      edge.enable: "true"
      edge.udp.dns.port: "15353"
      edge.udp.dns.target_port: "53"
      edge.udp.dns.ipallow: "10.20.0.0/16"
      edge.udp.dns.idle_timeout: "60s"    # a client's session ends after this long without traffic
```

UDP works like TCP: internal by default (`envoy:15353` for containers on
`envex_edge`), public when the port is in `ENVEX_UDP_PORTS`, and then an
`ipallow` list is required. Datagrams from other addresses are dropped.
For long, quiet sessions such as VPN tunnels, raise `idle_timeout`. Port
51820 is reserved for envex's own server-to-server tunnel.

## Good to know

- One TCP route per port (except TLS passthrough routes, which share a port
  by name); one UDP route per UDP port. The same number can be used for TCP
  and UDP at once.
- envex's own ports (80, 443, 4000, 8080, 8443, 9901, 18000, 18001) can't be
  used.
- Your service sees envex's address as the client, not the real client's.
- Route files and the Connector (TCP port and UDP port blocks) offer the
  same routes; see the [reference](../LABELS.md#tcp-routes-databases-and-other-plain-tcp).

Next: [route files](route-files.md).
