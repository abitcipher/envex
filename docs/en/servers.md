# Several servers

One envex can manage Envoy proxies on several servers: a second server in
another country, a server for one customer, a backup. You keep one console
and one set of routes; each server serves the routes meant for it.

## How it fits together

- **The main server** runs envex (the console, the control plane) and its
  own Envoy.
- **Each other server** runs only an Envoy and a small agent. The Envoy gets
  its configuration from the main server, and the agent reports the
  server's own containers, over a mutually authenticated TLS connection.
- Containers on the other servers are labelled exactly as on the main one
  and appear in the same console.

## Adding a server

1. On the main server, open the remote port in your settings
   (`sudo envex edit`) and allow it in your firewall for the new server:

   ```sh
   ENVEX_REMOTE_PORT=18443
   ENVEX_REMOTE_HOST=envex.example.com   # if other servers reach this one by another name than ENVEX_DOMAIN
   ```

2. In the console, **Servers → Add a server**: enter a name (`eu-2`) and
   press **Create kit**. Download the kit (one download, within 15
   minutes). From a terminal on the main server, `sudo envex remote-kit eu-2`
   does the same.
3. On the new server (Docker needed, nothing else):

   ```sh
   tar -xzf envex-remote-eu-2.tar.gz -C /opt
   /opt/envex-remote/install.sh
   ```

The new server appears on the **Servers** page as connected, with its
Envoy and the routes it serves.

![The Servers page](../images/en/servers.png)

## Which server serves a route

A route is served by **every** server unless it names some:

```yaml
      edge.servers: "main,eu-2"
```

Containers on another server are served by that server only, unless they
name more. Route files take `servers: [main, eu-2]`, and the Connector's
Domain block has a **Servers** field.

## One site on several servers

Run the same app on two servers and point the site's DNS at both: each
server serves the site from its own copy. If you also turn on the
**tunnel** (`ENVEX_TUNNEL_PORT=51820` on the main server, UDP), servers are
linked by WireGuard: a server that has no copy of an app, or whose copy is
down, sends the requests through the tunnel to a server that has one.

## Removing a server

**Revoke** on its card on the Servers page ends its connection at once; it
then gets no configuration from envex.

More details in the [reference](../LABELS.md#servers-which-envoys-serve-a-route).

Next: [Kubernetes](kubernetes.md).
