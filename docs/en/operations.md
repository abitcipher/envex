# Operations

Day-to-day running of an envex installed from the Debian/Ubuntu package.

## The `envex` command

| Command | What it does |
|---|---|
| `sudo envex setup` | asks the basic questions again and restarts envex |
| `sudo envex start`, `stop`, `restart` | starts, stops or restarts envex (also `systemctl start envex`) |
| `envex status` | envex's containers and their state |
| `envex logs [service] [-f]` | logs; services are `envoy`, `control_plane`, `xds_server`; `-f` follows |
| `sudo envex admin-password` | sets the `admin` password |
| `sudo envex edit` | opens the settings in an editor, then restarts envex |
| `sudo envex pull` | downloads this version's images ahead of time |
| `envex doctor` | checks Docker, ports, DNS and the service |
| `envex console` | prints where the console is |
| `sudo envex remote-kit NAME` | a kit for another server, see [Several servers](servers.md) |
| `envex version` | the installed version |

## Settings

All settings are in `/etc/envex/envex.env` (readable by root only: it holds
secrets). `sudo envex edit` opens it and restarts envex when you save. The
file lists every setting, commented out, with an explanation. The ones you
are most likely to need:

| Setting | Meaning |
|---|---|
| `ENVEX_DOMAIN` | your domain; the console is `console.<domain>` |
| `ENVEX_ACME_DIRECTORY` | the certificate authority (Let's Encrypt, or its staging service) |
| `ENVEX_ACME_EMAIL` | e-mail for certificate warnings |
| `ENVEX_CONSOLE_PUBLIC` | `true`: the console at `https://console.<domain>` |
| `ENVEX_HTTP_PORT`, `ENVEX_HTTPS_PORT` | other ports than 80 and 443 |
| `ENVEX_TCP_PORTS`, `ENVEX_UDP_PORTS` | ports published for [TCP and UDP routes](tcp-udp.md) |
| `ENVEX_PUBLIC_IPS` | this server's public addresses, if envex can't work them out (used to check DNS before asking for certificates) |
| `ENVEX_OIDC_*` | [single sign-on](users.md#single-sign-on-openid-connect) |
| `ENVEX_REMOTE_PORT`, `ENVEX_TUNNEL_PORT` | [several servers](servers.md) |
| `ENVEX_DOCKER` | `false` turns off reading Docker (for example, with Kubernetes only) |

The **Settings** page in the console shows the current value of each.

## What to back up

| What | Where |
|---|---|
| Settings, route files, Wasm modules | `/etc/envex/` |
| Console users, API tokens, Connector drafts and versions, remote servers | Docker volume `envex_data` |
| Certificates | Docker volume `envex_certs` (they can also be issued again) |

A simple backup of both volumes:

```sh
for v in envex_data envex_certs; do
  docker run --rm -v $v:/v:ro -v "$PWD":/backup alpine tar -czf /backup/$v.tgz -C /v .
done
sudo tar -czf etc-envex.tgz /etc/envex
```

To restore on a new server: install the package, put `/etc/envex` back,
restore the volumes the same way (`tar -xzf` into them), then
`sudo envex start`.

## Upgrading and removing

See [Installation](install.md#upgrading). In short: install the newer
`.deb` with `sudo apt install ./envex_<version>_all.deb`; envex switches to
the new version by itself and keeps your settings.

## When something doesn't work

Start with `envex doctor`, then look at **Overview → Problems** in the
console: envex says there why it couldn't route something.

| Symptom | Likely cause and fix |
|---|---|
| A container gets no route | No `edge.enable: "true"`, or it isn't on the `envex_edge` network, or a label has a mistake. **Services → Labelled but not routed** shows the reason. |
| "no route for this host" (404) | The host name isn't in any route, or DNS for it points at another server. Check the spelling on **Routes**, or use the **Route tester**. |
| 503 for a route | No endpoint is serving: the container stopped or is unhealthy (**Services**). With sign-in: nobody can sign in yet (set a password). |
| 502 | The app didn't answer properly: wrong `edge.port`, or the app crashed. Check `docker logs` of the app. |
| The certificate isn't issued | DNS doesn't point at this server, or port 80 isn't reachable from the internet. **Certificates** shows the authority's reason. Try `--acme staging` first to avoid Let's Encrypt's limits. |
| envex doesn't start: port in use | Another web server uses port 80 or 443 (`envex doctor` names it). Stop it, or set `ENVEX_HTTP_PORT`/`ENVEX_HTTPS_PORT`. |
| Can't sign in to the console | After five wrong passwords, sign-in pauses for a while. Set a new admin password on the server with `sudo envex admin-password`. |
| Envoy rejected a change | Shown on **Envoy proxies** and **Timeline**. Envoy keeps the previous configuration, so traffic isn't affected; the message says which part was refused. |

For anything else, `envex logs control_plane` and `envex logs envoy` show
what happened, and the **Timeline** lists every change in order.
