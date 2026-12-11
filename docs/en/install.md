# Installation

envex runs on any Linux server with Docker. On Debian and Ubuntu, the
package does everything: it installs envex, asks a few questions and starts
it. This page covers the package; installing from the source code is at the
end.

## What you need

- **A server** running Debian 12 or 13, or Ubuntu 22.04 or 24.04 (amd64 or
  arm64), with about 1 GB of free memory and 2 GB of disk for the images.
- **Ports 80 and 443** free on that server: envex receives all web traffic
  there. `envex doctor` tells you if another program (often a web server
  such as nginx or Apache) already uses them.
- **A domain name** whose DNS you can change, for HTTPS certificates. Point a
  wildcard record `*.example.com` (or one record per app) at the server's
  public address. Without a domain, envex still works over plain HTTP.

## 1. Install Docker (Debian 12 only)

Debian 13 and Ubuntu bring everything the package needs: apt installs
Docker and Docker Compose for you in the next step.

On **Debian 12**, Debian's own Docker Compose is too old (version 1), so
install Docker from Docker's own repository first, as described on
[docs.docker.com/engine/install/debian](https://docs.docker.com/engine/install/debian/):

```sh
sudo apt install docker-ce docker-ce-cli containerd.io docker-compose-plugin
```

If you already use Docker from Docker's repository on any distribution, keep
it: the package works with it.

## 2. Install the package

Download `envex_<version>_all.deb` from the
[releases page](https://github.com/abitcipher/envex/releases) (one file for
amd64 and arm64) and install it with apt, which also installs what it needs:

```sh
wget https://github.com/abitcipher/envex/releases/download/v0.18.0/envex_0.18.0_all.deb
sudo apt install ./envex_0.18.0_all.deb
```

The `./` matters: it tells apt to install the downloaded file. The package
creates your settings file, `/etc/envex/envex.env`, with a random secret,
and ends with:

```
envex is installed. Set it up and start it with:
    sudo envex setup
```

## 3. Set it up

```sh
sudo envex setup
```

The setup asks four things:

1. **Your domain**, e.g. `example.com`. Apps get names below it
   (`shop.example.com`), the console gets `console.example.com`.
2. **Free HTTPS certificates** from Let's Encrypt: say yes when the domain's
   DNS already points at this server and port 80 is reachable from the
   internet. You can turn them on later.
3. **An e-mail address** (optional) for warnings about expiring certificates.
4. **Whether to open the console** at `https://console.<domain>`. It is
   protected by a password either way. If you say no, the console is only
   reachable from the server itself (see below).

Then it asks for the **console password** (at least 12 characters; the user
name is `admin`), downloads envex's images and starts it. At the end it
shows where the console is and how to route your first container:

```
envex is running.
  Console: https://console.example.com
  Route a container: put it on the network envex_edge with the labels
    edge.enable=true  edge.host=app.example.com  edge.port=<its port>  edge.tls=true
```

envex now starts with the server, and Docker restarts it if it stops.

### Without questions (scripts, cloud-init)

Every answer can be given as an option; the password is read from standard
input so it never appears in the process list or shell history:

```sh
printf '%s' "$ENVEX_PASSWORD" | sudo envex setup --domain example.com \
  --acme production --email ops@example.com --console-public \
  --admin-password-stdin --yes
```

`--acme` is `production`, `staging` (Let's Encrypt's test service, for
trying things out) or `off`. `--console-private` keeps the console on the
server only.

## 4. Open the console

- **Public console:** open `https://console.example.com` and sign in as
  `admin` with your password. The certificate may take a minute after the
  first start.
- **Private console:** it listens on the server's own address
  `127.0.0.1:4000`. From your computer, open an SSH tunnel and browse to
  `http://localhost:4000`:

  ```sh
  ssh -L 4000:127.0.0.1:4000 you@your-server
  ```

![Signing in to the console](../images/en/login.png)

`envex console` prints the address at any time.

## 5. Check everything

```sh
envex doctor
```

checks Docker, Docker Compose's version, that ports 80 and 443 are free for
envex, that envex is running, and that `console.<domain>` points at this
server. `envex status` lists envex's containers.

## Ports and firewalls

| Port | What for | Who needs to reach it |
|---|---|---|
| 80 (TCP) | Web traffic, redirects to HTTPS, Let's Encrypt's checks | everyone |
| 443 (TCP) | HTTPS | everyone |
| 127.0.0.1:4000 | the console, unless it is public | only the server (SSH tunnel) |
| your TCP/UDP route ports | only if you publish some, see [TCP and UDP](tcp-udp.md) | the clients you allow |

Docker opens published ports itself, past `ufw` and most host firewalls.
envex therefore refuses to publish a TCP or UDP route without an IP
allow-list.

## Upgrading

Download the new `.deb` and install it the same way:

```sh
sudo apt install ./envex_0.19.0_all.deb
```

A running envex switches to the new version's images by itself. Envoy keeps
serving your routes while envex's own containers restart, so visitors don't
notice; only the console is away for a few seconds. Your settings stay as
they are.

## Removing

```sh
sudo apt remove envex     # stops envex; keeps settings and data
sudo apt purge envex      # also deletes /etc/envex (settings, route files)
```

Your data (console users, certificates, Connector drafts) lives in Docker
volumes and is always kept; `apt purge` prints the command that deletes it
too.

## Other ways to install

- **From the source code** (any Linux with Docker, also for development):

  ```sh
  git clone https://github.com/abitcipher/envex && cd envex
  cp .env.example .env      # set ENVEX_DOMAIN and SECRET_KEY_BASE
  just up                   # builds the images and starts envex
  just admin-password       # sets the console password
  ```

- **Kubernetes:** a Helm chart, see [Kubernetes](kubernetes.md).

Next: [your first route](first-route.md).
