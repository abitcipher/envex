# Route files: backends outside Docker

Not everything runs in a container on the envex server. A NAS at home, a
virtual machine, a service installed directly on the server, an app on
another server or an outside website can all be routed with a small YAML
file.

## Where the files go

With the package: `/etc/envex/routes/` (with the source code:
`deploy/routes/`). Every `*.yaml` or `*.yml` file there is read, and
changes take effect within two seconds, without a restart.

```sh
sudo nano /etc/envex/routes/home.yaml
```

## A first file

```yaml
routes:
  nas:                                   # the route's name
    host: nas.example.com
    tls: true
    backends: [192.168.1.10:5000]        # where requests go
    policies: [office]

  grafana:
    host: grafana.example.com
    tls: true
    backends: host.docker.internal:3000  # a service on the envex server itself
    signin: envex

  status:
    host: status.example.com
    backends: https://status.vendor.io   # an outside site, over HTTPS
    backend.host: status.vendor.io       # the name it expects

policies:
  office:
    ipallow: 203.0.113.0/24
```

The keys are the label names without `edge.`: everything from
[route options](route-options.md) and [access control](access-control.md)
works the same way (`ratelimit`, `cors.origins`, `basicauth`, `redirect`…).
Nested keys can be written as a map or with dots.

## Backends

- `host:port` or `http://host:port`: plain HTTP to that address.
- `https://host[:port]`: HTTPS to it, with its certificate checked.
- **Several backends** are load-balanced, like replicas.
- **Names** are looked up when the file is read and again every 30 seconds.
  If a lookup fails, the last known addresses stay in use, with a warning.
- **`host.docker.internal`** is the envex server itself. The service must
  listen on an address containers can reach (not only `127.0.0.1`), and the
  server's firewall may need to allow it.
- **`container: shop-web`** instead of `backends` routes to a running
  container (or every replica of a Compose service) by name, followed as it
  restarts or scales. Useful for containers you can't add labels to.

## TCP and UDP in files

```yaml
tcp:
  mysql2:
    port: 3307
    backends: ["db.internal.example.com:3306"]
    ipallow: 10.0.0.0/8

udp:
  dns:
    port: 5353
    backends: ["192.168.1.1:53"]
```

See [TCP and UDP](tcp-udp.md) for publishing these ports.

## Mistakes

A file with a mistake doesn't break anything else: the broken part is left
out, the rest of the file and every other file keep working, and the
console shows the problem next to the file name. Routes from files are
marked with the file name on the **Routes** page.

`enable: false` on a route switches it off without deleting it.

Next: [the Connector](connector.md).
