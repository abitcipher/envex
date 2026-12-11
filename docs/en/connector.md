# The Connector: routing in a visual editor

The **Connector** page lets you build routes by drawing them: a domain on
the left, your containers on the right, and blocks in between for paths,
policies, sign-in and more. It needs no labels, so it also works for
containers you can't or don't want to change.

![The Connector with every route drawn](../images/en/connector.png)

## The layout

- **Left: the palette.** Blocks to drag in, ready-made templates, and your
  Docker containers (search for them by name).
- **Middle: the canvas.** Each route is a chain of blocks from a Domain to a
  container or an outside address.
- **Right: the settings** of the selected block, or, with nothing selected,
  what each block is for.

## Building a route

1. Drag a **Domain** block onto the canvas and enter the host name
   (`shop.example.com`). Tick **HTTPS** for a certificate.
2. Find your container in the palette's list and drag it in.
3. Connect the Domain's right-hand dot to the container.
4. Press **Apply**. envex checks the draft, shows what will change, and
   makes it live.

Blocks to put in between, when you need them:

| Block | What it does |
|---|---|
| **Path** | Only a path such as `/api` (with "strip prefix"), or match a method, header or query parameter |
| **Policy** | Rate limit, IP allow-list, CORS, headers, compression, retries, or a named policy |
| **Transform** | Change request headers and query parameters, with values like `{client_ip}` |
| **Middleware** | Your own Lua code or a Wasm plugin |
| **Sign-in** | Basic auth, an identity provider (forward auth) or envex sign-in |
| **Service** | Several containers load-balanced, the protocol (HTTP/2, gRPC), health checks, HTTPS to the app, copies of requests to another container |
| **External** | An address outside Docker: `192.168.1.10:5000`, `https://…`, `host.docker.internal:3000` |
| **Redirect** | Answer with a redirect instead of forwarding |
| **TCP port**, **UDP port** | Non-HTTP routes, see [TCP and UDP](tcp-udp.md) |

A connection is only accepted where it makes sense, so you can't wire, say,
a container into a domain backwards. Select a connection and press
**Delete** to remove it.

![A selected block and its settings](../images/en/connector-detail.png)

### Copies of requests (mirroring)

To try a new version of an app with real traffic, without visitors
noticing, use the **Service** block's square dot at the bottom. Connect it to
the container (or External address) that should get the copies: the
connection is drawn dashed and labelled "copies". Every request still goes
to the service's own containers, and visitors only get their answers; the
copy gets the same request, and its answer is thrown away. **Requests
copied, %** in the Service's settings copies only a share of them.

* The copies' `Host` header ends in `-shadow` (`shop.example.com-shadow`).
* The copy receives real requests, with sign-ins and personal data. Only
  use an app you would trust with the live traffic, and keep it from writing
  to the production database.
* Copies go to containers on the same server only.

## Checks on the blocks

Blocks show live checks: a Domain shows whether its DNS points at this
server, whether a test request comes back through this Envoy, and its
certificate state; a container shows whether it is running, healthy and
reachable. A container that isn't on the `envex_edge` network gets a
**Connect** button, and envex attaches it for you.

## Drafts, Apply and versions

- Everything you change is a **draft**, saved on the server as you go: you
  can close the browser and continue later, from any computer.
- **Apply** validates the draft, shows the difference it makes, and then
  makes it live. A block with a problem is held back, with the reason on
  the block; the rest still applies.
- If the change would take down addresses that **work now** (a route
  removed, or one whose new blocks can't be served), Apply lists them in
  red. It applies only after you tick **I understand** and press
  **Apply anyway**.
- **Versions** lists every applied version; you can go back to any of them.
- **Export** saves the draft as a [route file](route-files.md).
- **Undo** and **Redo** work as usual, and **Tidy up** arranges the blocks.

## Routes from labels and files

Tick **Show routes from labels, files and Kubernetes** to see every other
route on the canvas as **locked** blocks: you can connect new paths to
them, but not change them. **Import** on such a block (or **Import all**)
draws it as ordinary blocks; once you apply, the Connector manages that
route, and envex ignores the labels or file it came from (it never edits
your containers or files). Delete the blocks and apply to hand it back.

Two kinds of route have no **Import** button: envex's own console route
(if the Connector's copy couldn't be served, nobody could reach the console
to fix it), and routes that reach their containers over another network
than `envex_edge` (`edge.network`), which the Connector can't do yet.

## Who can do what

Operators and admins can edit and apply; viewers see the Connector
read-only.

Next: [users and single sign-on](users.md).
