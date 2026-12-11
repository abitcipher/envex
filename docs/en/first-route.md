# Your first route

envex routes traffic to Docker containers that ask for it with **labels**.
Labels are small notes attached to a container; envex reads every label
starting with `edge.`.

## A web app in three labels

Here is a complete Docker Compose file for a small web app. Put it in a
folder of its own as `compose.yaml`:

```yaml
services:
  hello:
    image: traefik/whoami          # a tiny web app that prints the request
    networks: [envex_edge]
    restart: unless-stopped
    labels:
      edge.enable: "true"          # route this container
      edge.host: "hello.example.com"
      edge.port: "80"              # the port the app listens on inside the container

networks:
  envex_edge:
    external: true                 # envex's network, created when envex starts
```

```sh
docker compose up -d
```

Within a couple of seconds, `http://hello.example.com` answers. Three
things made it work:

- `edge.enable: "true"`: envex only routes containers that opt in.
- `edge.host`: the name visitors use. Its DNS must point at the envex server.
- **The `envex_edge` network**: Envoy reaches your container over it. A
  container on another network only isn't reachable, and the console says so.

`edge.port` can be left out when the image exposes exactly one port.

> **Trying it without DNS:** send the name yourself:
> `curl -H "Host: hello.example.com" http://<server address>/`

## HTTPS

Add one label:

```yaml
      edge.tls: "true"
```

envex asks Let's Encrypt for a certificate for each of the route's hosts,
and from then on serves the app over HTTPS and redirects plain HTTP to it.
This needs certificates switched on in the setup (`sudo envex setup`,
answer yes to Let's Encrypt), DNS pointing at the server, and port 80
reachable from the internet. The certificate usually arrives within a
minute; until then the app is served over HTTP and the console shows
"certificate pending". Renewals happen by themselves, without interrupting
connections.

The **Certificates** page shows every certificate, its expiry, and the
reason if one could not be issued (most often: DNS points elsewhere).

## Several names, paths and replicas

```yaml
    labels:
      edge.enable: "true"
      edge.host: "example.com,www.example.com"   # several names: commas
      edge.path: "/api"                          # only this path and below
      edge.strip_prefix: "true"                  # the app sees /orders, not /api/orders
      edge.port: "4000"
      edge.tls: "true"
```

- **Several names:** separate them with commas. `*.example.com` catches every
  name below the domain that no other route claims.
- **Paths:** `edge.path` sends only that path (and everything below it) to the
  container, so one domain can be shared by several apps. The longest
  matching path wins.
- **Replicas:** start several copies (`docker compose up -d --scale hello=3`)
  and envex spreads the requests over all of them. A copy that is stopping
  or unhealthy gets no new requests, and a request that hits a copy just as
  it stops is retried on another one when that is safe (always if it never
  reached the app; for reads such as GET also if it did).

## One container, several routes

A container that serves two things (say, a site on port 3000 and its admin
on port 3001) gets a name for each route:

```yaml
    labels:
      edge.enable: "true"
      edge.routes.site.host: "example.com"
      edge.routes.site.port: "3000"
      edge.routes.admin.host: "admin.example.com"
      edge.routes.admin.port: "3001"
```

Every label of the simple form works under `edge.routes.<name>.`.

## Seeing it in the console

The **Routes** page lists every route with its hosts, paths, how many
copies are serving, live traffic and the options applied:

![The Routes page](../images/en/routes.png)

If a container has a mistake in its labels, the route is left out (other
routes are never affected) and the console tells you why. Look for the
orange or red count on **Overview** and in the bar at the top.

## Labels in other places

- **`docker run`:** `docker run -d --network envex_edge -l edge.enable=true -l edge.host=hello.example.com traefik/whoami`
- **Changing labels:** Docker can't change a container's labels; recreate
  it. With Compose, `docker compose up -d` does that when the file changed.
- **Apps outside Docker** (a NAS, another server): use a
  [route file](route-files.md) or the [Connector](connector.md).

Every label is described in the [label reference](../LABELS.md).

Next: [the console](console.md).
