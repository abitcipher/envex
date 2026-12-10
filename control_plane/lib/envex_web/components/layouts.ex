defmodule EnvexWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use EnvexWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  # A function, not an attribute: labels are translated per request.
  defp nav do
    [
      {:overview, gettext("Overview"), "hero-squares-2x2", "/"},
      {:routes, gettext("Routes"), "hero-arrows-right-left", "/routes"},
      {:connector, gettext("Connector"), "hero-puzzle-piece", "/connector"},
      {:policies, gettext("Policies"), "hero-shield-check", "/policies"},
      {:requests, gettext("Requests"), "hero-queue-list", "/requests"},
      {:services, gettext("Services"), "hero-server-stack", "/services"},
      {:servers, gettext("Servers"), "hero-globe-alt", "/servers"},
      {:proxies, gettext("Envoy proxies"), "hero-cpu-chip", "/proxies"},
      {:certificates, gettext("Certificates"), "hero-lock-closed", "/certificates"},
      {:timeline, gettext("Timeline"), "hero-clock", "/timeline"},
      {:inspector, gettext("Inspector"), "hero-code-bracket-square", "/inspector"},
      {:tester, gettext("Route tester"), "hero-beaker", "/tester"}
    ]
  end

  @doc """
  The console shell: the main menu (a column of icons, or opened with
  labels: `.MainMenu`), live status bar, content.

      <Layouts.app flash={@flash} active={:routes} health={@health} counts={@counts} console={@console}>
        ...
      </Layouts.app>
  """
  attr :flash, :map, required: true
  attr :active, :atom, required: true
  attr :health, :any, required: true
  attr :counts, :map, required: true
  attr :console, :map, required: true
  attr :current_user, Envex.Auth.User, default: nil, doc: "nil with auth off"
  attr :title, :string, required: true
  attr :subtitle, :string, default: nil
  slot :actions
  slot :inner_block, required: true

  def app(assigns) do
    assigns = assign(assigns, :nav, nav())

    ~H"""
    <div class="ex-shell min-h-dvh">
      <a
        href="#main"
        class="sr-only focus:not-sr-only focus:absolute focus:start-2 focus:top-2 focus:z-50 focus:rounded focus:bg-base-100 focus:px-3 focus:py-2"
      >
        {gettext("Skip to content")}
      </a>
      <%!-- Below the lg breakpoint the open menu covers the page: a click outside closes it. --%>
      <div class="ex-menu-backdrop" data-menu-close aria-hidden="true"></div>
      <aside
        id="main-menu"
        class="ex-menu border-e border-base-300 bg-base-100"
        aria-label={gettext("Main menu")}
      >
        <div class="flex items-center gap-2 px-3 py-4">
          <button
            id="main-menu-toggle"
            type="button"
            phx-hook=".MainMenu"
            aria-controls="main-menu"
            data-label-open={gettext("Collapse the menu")}
            data-label-closed={gettext("Expand the menu")}
            aria-label={gettext("Expand the menu")}
            title={gettext("Expand the menu")}
            class="grid size-10 shrink-0 place-items-center rounded-field text-base-content/75 transition-colors hover:bg-base-200 hover:text-base-content focus-visible:outline-2 focus-visible:outline-primary"
          >
            <.icon name="hero-bars-3" class="ex-menu-closed-only size-5" />
            <.icon name="hero-chevron-double-left" class="ex-menu-open-only size-5 rtl:-scale-x-100" />
          </button>
          <span class="ex-menu-label flex min-w-0 items-center gap-2">
            <span
              class="grid size-8 shrink-0 place-items-center rounded-lg bg-primary text-primary-content"
              aria-hidden="true"
            >
              <.icon name="hero-bolt-solid" class="size-5" />
            </span>
            <span class="min-w-0">
              <span class="block text-base font-semibold leading-tight tracking-tight">envex</span>
              <span class="block truncate text-xs text-base-content/60">
                {gettext("Envoy control plane")}
              </span>
            </span>
          </span>
        </div>
        <nav aria-label={gettext("Console")} class="px-3 pb-4">
          <ul class="flex flex-col gap-1">
            <li :for={{key, label, icon, path} <- @nav}>
              <.link
                navigate={path}
                aria-current={key == @active && "page"}
                title={label}
                class={[
                  "ex-menu-item flex items-center gap-2.5 whitespace-nowrap rounded-field px-3 py-2 text-sm transition-colors",
                  if(key == @active,
                    do: "bg-primary/12 font-medium text-primary",
                    else: "text-base-content/75 hover:bg-base-200 hover:text-base-content"
                  )
                ]}
              >
                <span class="relative shrink-0">
                  <.icon name={icon} class="size-4.5" />
                  <%!-- Collapsed: a dot says there is a count to see. --%>
                  <span
                    :if={badge(key, @counts) not in [nil, 0]}
                    class="ex-menu-closed-only absolute -end-1 -top-1 size-2 rounded-full bg-primary"
                    aria-hidden="true"
                  ></span>
                </span>
                <span class="ex-menu-label flex-1">{label}</span>
                <span
                  :if={badge(key, @counts)}
                  class="ex-menu-label rounded-full bg-base-200 px-1.5 text-xs tabular-nums text-base-content/70"
                >
                  {badge(key, @counts)}
                </span>
              </.link>
            </li>
          </ul>
          <ul class="mt-4 flex flex-col gap-1 border-t border-base-300 pt-4">
            <li>
              <.link
                navigate={~p"/settings"}
                aria-current={@active == :settings && "page"}
                title={gettext("Settings")}
                class={[
                  "ex-menu-item flex items-center gap-2.5 whitespace-nowrap rounded-field px-3 py-2 text-sm transition-colors",
                  if(@active == :settings,
                    do: "bg-primary/12 font-medium text-primary",
                    else: "text-base-content/75 hover:bg-base-200 hover:text-base-content"
                  )
                ]}
              >
                <.icon name="hero-cog-6-tooth" class="size-4.5 shrink-0" />
                <span class="ex-menu-label flex-1">{gettext("Settings")}</span>
              </.link>
            </li>
            <li
              :if={@current_user}
              id="current-user"
              title={"#{@current_user.name} · #{EnvexWeb.Roles.label(@current_user.role)}"}
              class="ex-menu-item flex items-center gap-2.5 whitespace-nowrap px-3 py-2 text-sm"
            >
              <.icon name="hero-user-circle" class="size-4.5 shrink-0 text-base-content/60" />
              <span class="ex-menu-label min-w-0 flex-1 truncate font-medium">
                {@current_user.name}
              </span>
              <span class="ex-menu-label rounded-full bg-base-200 px-2 py-0.5 text-xs text-base-content/70">
                {EnvexWeb.Roles.label(@current_user.role)}
              </span>
            </li>
            <li :if={Envex.Auth.enabled?()}>
              <.link
                id="sign-out"
                href={~p"/logout"}
                method="delete"
                title={gettext("Sign out")}
                class="ex-menu-item flex items-center gap-2.5 whitespace-nowrap rounded-field px-3 py-2 text-sm text-base-content/75 transition-colors hover:bg-base-200 hover:text-base-content"
              >
                <.icon
                  name="hero-arrow-right-start-on-rectangle"
                  class="size-4.5 shrink-0 rtl:-scale-x-100"
                />
                <span class="ex-menu-label flex-1">{gettext("Sign out")}</span>
              </.link>
            </li>
          </ul>
        </nav>
      </aside>
      <script :type={Phoenix.LiveView.ColocatedHook} name=".MainMenu">
        // The menu's state lives on <html data-menu="open|closed"> (set before
        // the first paint by the root layout), so it survives live navigation.
        // Wide screens remember the choice; on narrow ones the open menu covers
        // the page and closes again after a click outside, Escape or a link.
        const WIDE = "(min-width: 64rem)"
        const KEY = "envex:menu"
        const root = document.documentElement
        const wide = () => matchMedia(WIDE).matches

        export default {
          mounted() {
            this.sync()
            this.el.addEventListener("click", () => this.set(root.dataset.menu !== "open"))
            this.onKey = e => {
              if (e.key === "Escape" && !wide() && root.dataset.menu === "open") {
                this.set(false)
                this.el.focus()
              }
            }
            this.onClick = e => {
              if (wide() || root.dataset.menu !== "open") return
              if (e.target.closest("[data-menu-close], #main-menu a")) this.set(false)
            }
            window.addEventListener("keydown", this.onKey)
            document.addEventListener("click", this.onClick)
          },
          updated() { this.sync() },
          destroyed() {
            window.removeEventListener("keydown", this.onKey)
            document.removeEventListener("click", this.onClick)
          },
          set(open) {
            root.dataset.menu = open ? "open" : "closed"
            if (wide()) { try { localStorage.setItem(KEY, root.dataset.menu) } catch { /* this page only */ } }
            this.sync()
          },
          sync() {
            const open = root.dataset.menu === "open"
            const label = open ? this.el.dataset.labelOpen : this.el.dataset.labelClosed
            this.el.setAttribute("aria-expanded", String(open))
            this.el.setAttribute("aria-label", label)
            this.el.setAttribute("title", label)
          }
        }
      </script>

      <div class="ex-content min-w-0">
        <header class="sticky top-0 z-20 border-b border-base-300 bg-base-100/85 backdrop-blur">
          <div class="flex flex-wrap items-center gap-x-4 gap-y-2 px-4 py-2.5 sm:px-6">
            <div id="health" role="status" class="flex items-center gap-2 text-sm font-medium">
              <.status status={elem(@health, 0)} label={elem(@health, 1)} />
            </div>
            <dl class="flex flex-wrap items-center gap-x-4 gap-y-1 text-xs text-base-content/70">
              <div class="flex gap-1">
                <dt>{gettext("Generation")}</dt>
                <dd id="generation" class="font-mono font-medium text-base-content">
                  {@console.plan.generation}
                </dd>
              </div>
              <div class="flex gap-1">
                <dt>{gettext("Envoys")}</dt>
                <dd class="font-mono font-medium text-base-content">{@counts.nodes}</dd>
              </div>
              <div :if={@console.bridge.server} class="hidden gap-1 sm:flex">
                <dt>xds_server</dt>
                <dd class="font-mono text-base-content">
                  {String.slice(@console.bridge.server.instance_id, 0, 8)}
                </dd>
              </div>
            </dl>
          </div>
        </header>

        <main id="main" class="mx-auto max-w-7xl px-4 py-6 sm:px-6">
          <div class="mb-6 flex flex-wrap items-end justify-between gap-3">
            <div class="flex items-center gap-1.5">
              <EnvexWeb.ConsoleComponents.info :if={@subtitle} text={@subtitle} label={@title} />
              <h1 class="text-xl font-semibold tracking-tight">{@title}</h1>
            </div>
            <div :if={@actions != []} class="flex items-center gap-2">{render_slot(@actions)}</div>
          </div>
          {render_slot(@inner_block)}
        </main>
      </div>
    </div>
    <.flash_group flash={@flash} />
    """
  end

  defp badge(:routes, c), do: c.routes
  defp badge(:services, c), do: c.services
  defp badge(:proxies, c), do: c.nodes
  defp badge(:overview, %{errors: e}) when e > 0, do: e
  defp badge(_, _), do: nil

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ms-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ms-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end
end
