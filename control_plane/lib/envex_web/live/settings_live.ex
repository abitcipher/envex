defmodule EnvexWeb.SettingsLive do
  @moduledoc """
  Every console setting in one place, generated from `Envex.Settings`.
  Browser preferences are editable and saved in this browser. Server
  settings come from the environment and are shown read-only with their
  source.
  """

  use EnvexWeb, :live_view

  alias Envex.{Settings, Tokens, Users}

  # Rendered by this view, not from the settings schema.
  @managed ~w(account users tokens)
  # Only for admins.
  @admin_groups ~w(users tokens)

  @admin_events ~w(create_user set_role set_disabled delete_user edit_password cancel_password
                   set_password create_token revoke_token dismiss_token)

  @doc "Events beyond viewing (`EnvexWeb.Auth.authorize/3`)."
  def permission(event) when event in @admin_events, do: :administer
  def permission(_), do: :view

  @impl true
  def mount(_params, _session, socket) do
    if connected?(socket), do: Tokens.subscribe()
    admin? = socket.assigns.can.administer

    {:ok,
     socket
     |> assign(
       page_title: gettext("Settings"),
       groups: visible_groups(socket.assigns.current_user, admin?),
       admin?: admin?,
       users: Users.list(),
       user_error: nil,
       user_form: new_user_form(),
       password_for: nil,
       password_error: nil,
       own_error: nil,
       settings: Settings.all(),
       saved: nil,
       tokens: Tokens.list(),
       new_token: nil,
       token_error: nil,
       token_form: to_form(%{"name" => ""}, as: :token)
     )
     |> assign(:server, Settings.server_values())
     |> assign(:kubernetes, Envex.Providers.Kubernetes.status())}
  end

  # Another tab (or the API) changed the tokens: event-linked, no polling.
  @impl true
  def handle_info({:tokens, tokens}, socket), do: {:noreply, assign(socket, :tokens, tokens)}

  @impl true
  def handle_event("change", %{"_target" => ["prefs", key], "prefs" => prefs}, socket) do
    case Settings.put(socket.assigns.prefs, key, prefs[key]) do
      {:ok, new} ->
        {:noreply, save(socket, new, gettext("Saved: %{setting}", setting: label(key)))}

      :error ->
        {:noreply, put_flash(socket, :error, gettext("That value isn't allowed."))}
    end
  end

  def handle_event("change", _params, socket), do: {:noreply, socket}

  # ── users (admins only) ─────────────────────────────────────────────────

  def handle_event("create_user", %{"user" => p}, socket) do
    with_admin(socket, fn ->
      case Users.create(p["username"], p["role"], p["password"]) do
        {:ok, u} ->
          socket
          |> assign(user_error: nil, user_form: new_user_form(), users: Users.list())
          |> assign(:saved, gettext("User “%{name}” created", name: u.username))

        {:error, msg} ->
          assign(socket,
            user_error: msg,
            user_form: to_form(Map.delete(p, "password"), as: :user)
          )
      end
    end)
  end

  def handle_event("set_role", %{"user_id" => id, "role" => role}, socket),
    do: user_change(socket, Users.set_role(id, role), gettext("Role changed"))

  def handle_event("set_disabled", %{"id" => id, "disabled" => d}, socket) do
    msg = if d == "true", do: gettext("User disabled"), else: gettext("User enabled")
    user_change(socket, Users.set_disabled(id, d == "true"), msg)
  end

  def handle_event("delete_user", %{"id" => id}, socket),
    do: user_change(socket, Users.delete(id), gettext("User deleted"))

  def handle_event("edit_password", %{"id" => id}, socket),
    do: {:noreply, assign(socket, password_for: id, password_error: nil)}

  def handle_event("cancel_password", _params, socket),
    do: {:noreply, assign(socket, password_for: nil, password_error: nil)}

  def handle_event("set_password", %{"pw" => %{"id" => id, "password" => pw}}, socket) do
    with_admin(socket, fn ->
      case Users.set_password(id, pw) do
        :ok ->
          assign(socket, password_for: nil, password_error: nil, users: Users.list())
          |> assign(:saved, gettext("Password set; that user's sessions ended"))

        {:error, msg} ->
          assign(socket, :password_error, msg)
      end
    end)
  end

  # ── own account (local users) ───────────────────────────────────────────

  def handle_event("change_own_password", %{"own" => p}, socket) do
    user = socket.assigns.current_user

    with %{source: :local, name: name, id: "local:" <> id} <- user,
         {:ok, _} <- Users.verify(name, p["current"] || ""),
         :ok <- Users.set_password(id, p["new"]) do
      # Every session of this user ended, this one too.
      {:noreply,
       socket
       |> put_flash(:info, gettext("Password changed. Sign in with the new one."))
       |> redirect(to: ~p"/login")}
    else
      {:error, msg} -> {:noreply, assign(socket, :own_error, msg)}
      _ -> {:noreply, assign(socket, :own_error, gettext("The current password is wrong."))}
    end
  end

  def handle_event("create_token", %{"token" => %{"name" => name}}, socket) do
    case Tokens.create(name) do
      {:ok, token, meta} ->
        # LiveView leaves a focused input alone; the browser clears it.
        socket = push_event(socket, "token:created", %{})

        {:noreply,
         assign(socket,
           new_token: %{value: token, name: meta.name},
           token_error: nil,
           tokens: Tokens.list(),
           token_form: to_form(%{"name" => ""}, as: :token)
         )}

      {:error, msg} ->
        {:noreply,
         assign(socket, token_error: msg, token_form: to_form(%{"name" => name}, as: :token))}
    end
  end

  def handle_event("revoke_token", %{"id" => id}, socket) do
    _ = Tokens.revoke(id)
    {:noreply, assign(socket, tokens: Tokens.list(), saved: gettext("Token revoked"))}
  end

  def handle_event("dismiss_token", _params, socket),
    do: {:noreply, assign(socket, :new_token, nil)}

  # Clears what this browser stored, so it follows the server defaults again
  # (including later changes to them), rather than pinning today's values.
  def handle_event("reset", _params, socket) do
    {:noreply,
     socket
     |> assign(
       prefs: Settings.defaults(),
       saved: gettext("Browser preferences reset to defaults")
     )
     |> push_event("prefs:reset", %{})}
  end

  # Admin events are checked by EnvexWeb.Auth.authorize/3 before they get here.
  defp with_admin(_socket, fun), do: {:noreply, fun.()}

  defp user_change(socket, result, message) do
    with_admin(socket, fn ->
      case result do
        :ok -> assign(socket, saved: message, users: Users.list())
        {:error, msg} -> put_flash(socket, :error, msg)
      end
    end)
  end

  defp managed?(group), do: group in @managed

  defp new_user_form,
    do: to_form(%{"username" => "", "role" => "viewer", "password" => ""}, as: :user)

  defp visible_groups(user, admin?) do
    Settings.groups()
    |> Enum.reject(fn {key, _} ->
      (key in @admin_groups and not admin?) or (key == "account" and is_nil(user))
    end)
  end

  # The browser stores the validated preferences (app.js "phx:prefs:save").
  defp save(socket, prefs, message) do
    socket
    |> assign(prefs: prefs, saved: message)
    |> push_event("prefs:save", prefs)
  end

  defp label(key), do: Enum.find_value(Settings.all(), key, &(&1.key == key && &1.label))

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:settings}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Settings")}
      subtitle={
        gettext(
          "Every option of the console in one place. Preferences apply to this browser; server settings come from the deployment's environment."
        )
      }
    >
      <:actions>
        <button
          id="reset-prefs"
          type="button"
          phx-click="reset"
          class="inline-flex items-center gap-1.5 rounded-field border border-base-300 bg-base-100 px-3 py-1.5 text-sm hover:border-primary/50"
        >
          <.icon name="hero-arrow-uturn-left-mini" class="size-4" /> {gettext(
            "Reset browser preferences"
          )}
        </button>
      </:actions>

      <p id="settings-status" role="status" class="mb-3 min-h-5 text-sm text-success">{@saved}</p>

      <div class="grid gap-6 lg:grid-cols-[12rem_1fr]">
        <nav aria-label={gettext("Settings sections")} class="lg:sticky lg:top-20 lg:self-start">
          <ul class="flex flex-wrap gap-1 lg:flex-col">
            <li :for={{key, label} <- @groups}>
              <a
                href={"#group-#{key}"}
                class="block rounded-field px-3 py-1.5 text-sm text-base-content/75 hover:bg-base-100 hover:text-base-content"
              >
                {label}
              </a>
            </li>
          </ul>
        </nav>

        <.form for={%{}} as={:prefs} id="settings-form" phx-change="change" class="space-y-6">
          <.panel
            :for={{group, group_label} <- Enum.reject(@groups, &managed?(elem(&1, 0)))}
            id={"group-#{group}"}
            title={group_label}
            class="abris-glow scroll-mt-20"
          >
            <div class="divide-y divide-base-300">
              <div
                :for={s <- Enum.filter(@settings, &(&1.group == group))}
                class="py-4 first:pt-0 last:pb-0"
              >
                <.setting setting={s} prefs={@prefs} server={@server} />
              </div>
            </div>
            <.kubernetes_status :if={group == "kubernetes"} status={@kubernetes} />
          </.panel>
        </.form>
        <div :if={@current_user} class="hidden lg:block"></div>
        <.account :if={@current_user} user={@current_user} error={@own_error} />
        <div :if={@admin?} class="hidden lg:block"></div>
        <.users
          :if={@admin?}
          users={@users}
          current_user={@current_user}
          form={@user_form}
          error={@user_error}
          password_for={@password_for}
          password_error={@password_error}
        />
        <div :if={@admin?} class="hidden lg:block"></div>
        <.tokens
          :if={@admin?}
          tokens={@tokens}
          new_token={@new_token}
          error={@token_error}
          form={@token_form}
        />
      </div>
    </Layouts.app>
    """
  end

  attr :status, :map, required: true

  # The provider's live state, under the Kubernetes settings.
  defp kubernetes_status(assigns) do
    ~H"""
    <div id="kubernetes-status" class="mt-4 border-t border-base-300 pt-3 text-sm">
      <p class="flex flex-wrap items-center gap-2">
        <.info
          id="kubernetes-status-help"
          text={
            gettext(
              "What envex currently sees in the cluster. Routes from Ingresses show their Ingress on the Routes page; the Connector shows them read-only."
            )
          }
        />
        <span class="font-medium">{gettext("Connection")}</span>
        <.pill :if={@status.state == :off}>{gettext("off")}</.pill>
        <.pill :if={@status.state == :connecting} tone={:warning}>{gettext("connecting")}</.pill>
        <.pill :if={@status.state == :synced} tone={:ok}>{gettext("connected")}</.pill>
        <.pill :if={@status.state == :error} tone={:error}>{gettext("unreachable")}</.pill>
        <span :if={@status.server} id="kubernetes-server" class="font-mono text-[13px]">
          {@status.server}
        </span>
      </p>
      <p :if={@status.message} id="kubernetes-error" class="mt-1 text-error">{@status.message}</p>
      <p :if={@status.state == :synced} id="kubernetes-counts" class="mt-1 text-base-content/75">
        {gettext(
          "%{routed} of %{ingresses} Ingresses use the class %{class}; %{pods} pods receive traffic.",
          routed: Map.get(@status, :routed, 0),
          ingresses: Map.get(@status.counts, :ingresses, 0),
          class: @status.class,
          pods: Map.get(@status, :pods, 0)
        )}
      </p>
      <p
        :if={@status.state == :synced and @status.gateway_api}
        id="kubernetes-gateway"
        class="mt-1 flex flex-wrap items-center gap-2 text-base-content/75"
      >
        <.info
          id="kubernetes-gateway-help"
          text={
            gettext(
              "Gateway API: HTTPRoutes, GRPCRoutes, TCPRoutes, TLSRoutes and UDPRoutes attached to Gateways whose GatewayClass names the controller %{controller}. envex writes their status (kubectl describe httproute shows why one isn't served).",
              controller: @status.controller
            )
          }
        />
        <%= if @status.gateway do %>
          {gettext(
            "%{gateways} Gateways use envex; %{httproutes} HTTPRoutes, %{grpcroutes} GRPCRoutes, %{tcproutes} TCPRoutes, %{tlsroutes} TLSRoutes and %{udproutes} UDPRoutes attach to them.",
            gateways: Map.get(@status, :gateways, 0),
            httproutes: Map.get(@status, :httproutes, 0),
            grpcroutes: Map.get(@status, :grpcroutes, 0),
            tcproutes: Map.get(@status, :tcproutes, 0),
            tlsroutes: Map.get(@status, :tlsroutes, 0),
            udproutes: Map.get(@status, :udproutes, 0)
          )}
        <% else %>
          {gettext(
            "Gateway API: not installed in the cluster, or envex may not read it. envex looks again every 30 seconds."
          )}
        <% end %>
      </p>
    </div>
    """
  end

  attr :tokens, :list, required: true
  attr :new_token, :map
  attr :error, :string
  attr :form, :any, required: true

  defp tokens(assigns) do
    ~H"""
    <.panel
      id="group-tokens"
      title={gettext("API tokens")}
      class="abris-glow scroll-mt-20"
      subtitle={
        gettext(
          "Read-only access to /api/v1 for scripts and monitoring: Authorization: Bearer <token>. Uptime checks can use /healthz without a token."
        )
      }
    >
      <div
        :if={@new_token}
        id="new-token"
        class="mb-4 rounded-field border border-success/40 bg-success/8 p-3"
      >
        <p class="text-sm font-medium">
          {gettext("Token “%{name}” created", name: @new_token.name)}
        </p>
        <p class="mt-0.5 text-xs text-base-content/70">
          {gettext("Copy it now: it is stored only as a hash and won't be shown again.")}
        </p>
        <div class="mt-2 flex flex-wrap items-center gap-2">
          <input
            id="new-token-value"
            type="text"
            readonly
            value={@new_token.value}
            aria-label={gettext("New API token")}
            class="input input-sm min-w-0 flex-1 font-mono text-xs"
          />
          <span class="relative inline-flex items-center gap-2">
            <button
              type="button"
              id="copy-token"
              command="--copy"
              commandfor="new-token-value"
              class="ex-copy inline-flex min-h-8 items-center gap-1.5 rounded-field border border-base-300 bg-base-100 px-3 text-sm hover:border-primary/50"
            >
              <.icon name="hero-clipboard-document-mini" class="ex-copy-icon size-4" />
              <.icon name="hero-check-mini" class="ex-copied-icon size-4 text-success" /> {gettext(
                "Copy"
              )}
            </button>
            <span role="status" class="ex-copy-tip text-xs text-base-content/70"></span>
          </span>
          <button
            type="button"
            phx-click="dismiss_token"
            class="text-sm text-base-content/70 underline-offset-2 hover:underline"
          >
            {gettext("Done")}
          </button>
        </div>
      </div>

      <.form
        for={@form}
        id="token-form"
        phx-submit="create_token"
        class="flex flex-wrap items-end gap-2"
      >
        <div class="min-w-48 flex-1">
          <.input
            field={@form[:name]}
            label={gettext("New token name")}
            placeholder={gettext("e.g. uptime-kuma, ci-deploy")}
            autocomplete="off"
            maxlength="60"
            required
          />
        </div>
        <button
          type="submit"
          id="create-token"
          class="mb-2 rounded-field bg-primary px-3 py-2 text-sm font-medium text-primary-content hover:bg-primary/90"
        >
          {gettext("Create token")}
        </button>
      </.form>
      <p :if={@error} id="token-error" role="alert" class="text-sm text-error">{dt(@error)}</p>

      <p :if={@tokens == []} id="tokens-empty" class="mt-2 text-sm text-base-content/60">
        {gettext("No tokens yet.")}
      </p>
      <ul :if={@tokens != []} id="tokens" class="mt-3 divide-y divide-base-300">
        <li
          :for={t <- @tokens}
          id={"token-#{t.id}"}
          class="flex flex-wrap items-center gap-x-4 gap-y-1 py-2.5"
        >
          <span class="font-medium">{t.name}</span>
          <code class="font-mono text-xs text-base-content/60">envex_{t.id}_…</code>
          <span class="text-xs text-base-content/60">
            {gettext("created %{date}", date: Calendar.strftime(t.created_at, "%Y-%m-%d"))} ·
            <%= if t.last_used_at do %>
              {gettext("last used")} <.ago at={t.last_used_at} />
            <% else %>
              {gettext("never used")}
            <% end %>
          </span>
          <button
            type="button"
            phx-click="revoke_token"
            phx-value-id={t.id}
            data-confirm={
              gettext("Revoke “%{name}”? Scripts using it will get 401 at once.", name: t.name)
            }
            class="ms-auto text-sm text-error underline-offset-2 hover:underline"
          >
            {gettext("Revoke")}
          </button>
        </li>
      </ul>
    </.panel>
    """
  end

  attr :user, Envex.Auth.User, required: true
  attr :error, :string

  defp account(assigns) do
    ~H"""
    <.panel id="group-account" title={gettext("Your account")} class="abris-glow scroll-mt-20">
      <p id="account-who" class="flex flex-wrap items-center gap-2 text-sm">
        <span class="font-medium">{@user.name}</span>
        <.pill tone={:primary}>{EnvexWeb.Roles.label(@user.role)}</.pill>
        <span class="text-base-content/70">{EnvexWeb.Roles.describe(@user.role)}</span>
      </p>
      <p :if={@user.source == :env} class="mt-3 text-sm text-base-content/70">
        <.rich text={
          gettext(
            "The built-in admin, from the server's environment. Change its password with `just admin-password` on the server."
          )
        } />
      </p>
      <.form
        :if={@user.source == :local}
        for={%{}}
        as={:own}
        id="own-password-form"
        phx-submit="change_own_password"
        class="mt-4 grid max-w-md gap-1"
      >
        <input type="text" name="username" value={@user.name} autocomplete="username" hidden />
        <.input
          name="own[current]"
          id="own-current"
          value=""
          type="password"
          label={gettext("Current password")}
          autocomplete="current-password"
          required
        />
        <.input
          name="own[new]"
          id="own-new"
          value=""
          type="password"
          label={gettext("New password")}
          autocomplete="new-password"
          minlength={Users.min_password()}
          required
        />
        <p :if={@error} id="own-error" role="alert" class="text-sm text-error">{dt(@error)}</p>
        <button
          type="submit"
          id="change-own-password"
          class="mt-1 justify-self-start rounded-field bg-primary px-3 py-2 text-sm font-medium text-primary-content hover:bg-primary/90"
        >
          {gettext("Change password")}
        </button>
        <p class="text-xs text-base-content/60">
          {gettext("This signs you out everywhere, here too.")}
        </p>
      </.form>
    </.panel>
    """
  end

  attr :users, :list, required: true
  attr :current_user, Envex.Auth.User
  attr :form, :any, required: true
  attr :error, :string
  attr :password_for, :string
  attr :password_error, :string

  defp users(assigns) do
    ~H"""
    <.panel
      id="group-users"
      title={gettext("Users")}
      class="abris-glow scroll-mt-20"
      subtitle={
        gettext(
          "People who can sign in to the console. Changing someone's password, role or status signs them out everywhere."
        )
      }
    >
      <dl class="mb-4 grid gap-x-4 gap-y-1 text-sm sm:grid-cols-[auto_1fr]">
        <%= for role <- [:viewer, :operator, :admin] do %>
          <dt class="font-medium">{EnvexWeb.Roles.label(role)}</dt>
          <dd class="text-base-content/70">{EnvexWeb.Roles.describe(role)}</dd>
        <% end %>
      </dl>

      <.form
        for={@form}
        id="user-form"
        phx-submit="create_user"
        class="flex flex-wrap items-end gap-2"
      >
        <div class="min-w-40 flex-1">
          <.input
            field={@form[:username]}
            label={gettext("User name")}
            autocomplete="off"
            maxlength="64"
            required
          />
        </div>
        <div class="w-36">
          <.input
            field={@form[:role]}
            type="select"
            label={gettext("Role")}
            options={EnvexWeb.Roles.options() |> Enum.map(fn {v, l} -> {l, v} end)}
          />
        </div>
        <div class="min-w-48 flex-1">
          <.input
            field={@form[:password]}
            type="password"
            label={gettext("Password")}
            autocomplete="new-password"
            minlength={Users.min_password()}
            required
          />
        </div>
        <button
          type="submit"
          id="create-user"
          class="mb-2 rounded-field bg-primary px-3 py-2 text-sm font-medium text-primary-content hover:bg-primary/90"
        >
          {gettext("Add user")}
        </button>
      </.form>
      <p :if={@error} id="user-error" role="alert" class="text-sm text-error">{dt(@error)}</p>

      <ul id="users" class="mt-3 divide-y divide-base-300">
        <li
          :if={Envex.Auth.env_admin?()}
          id="user-builtin"
          class="flex flex-wrap items-center gap-x-4 gap-y-1 py-2.5"
        >
          <span class="font-medium">{Envex.Auth.env_username()}</span>
          <.pill tone={:primary}>{EnvexWeb.Roles.label(:admin)}</.pill>
          <span class="text-xs text-base-content/60">
            {gettext("built-in, from the server's environment")}
          </span>
        </li>
        <li
          :for={u <- @users}
          id={"user-#{u.id}"}
          class="flex flex-wrap items-center gap-x-4 gap-y-2 py-2.5"
        >
          <span class={["font-medium", u.disabled && "text-base-content/50 line-through"]}>
            {u.username}
          </span>
          <form phx-change="set_role" id={"user-#{u.id}-role"}>
            <input type="hidden" name="user_id" value={u.id} />
            <select
              name="role"
              aria-label={gettext("Role of %{name}", name: u.username)}
              class="select select-sm"
            >
              <option
                :for={{value, label} <- EnvexWeb.Roles.options()}
                value={value}
                selected={Atom.to_string(u.role) == value}
              >
                {label}
              </option>
            </select>
          </form>
          <span class="text-xs text-base-content/60">
            <%= if u.last_sign_in_at do %>
              {gettext("signed in")} <.ago at={u.last_sign_in_at} />
            <% else %>
              {gettext("never signed in")}
            <% end %>
          </span>
          <span :if={u.disabled} class="text-xs font-medium text-warning">{gettext("disabled")}</span>
          <span class="ms-auto flex flex-wrap gap-3 text-sm">
            <button
              type="button"
              phx-click="edit_password"
              phx-value-id={u.id}
              class="underline-offset-2 hover:underline"
            >
              {gettext("Set password")}
            </button>
            <button
              type="button"
              phx-click="set_disabled"
              phx-value-id={u.id}
              phx-value-disabled={to_string(!u.disabled)}
              class="underline-offset-2 hover:underline"
            >
              {if u.disabled, do: gettext("Enable"), else: gettext("Disable")}
            </button>
            <button
              type="button"
              phx-click="delete_user"
              phx-value-id={u.id}
              data-confirm={
                gettext("Delete “%{name}”? They are signed out at once.", name: u.username)
              }
              class="text-error underline-offset-2 hover:underline"
            >
              {gettext("Delete")}
            </button>
          </span>
          <.form
            :if={@password_for == u.id}
            for={%{}}
            as={:pw}
            id={"user-#{u.id}-password"}
            phx-submit="set_password"
            class="flex w-full flex-wrap items-end gap-2"
          >
            <input type="hidden" name="pw[id]" value={u.id} />
            <div class="min-w-48 flex-1">
              <.input
                name="pw[password]"
                id={"user-#{u.id}-new-password"}
                value=""
                type="password"
                label={gettext("New password for %{name}", name: u.username)}
                autocomplete="new-password"
                minlength={Users.min_password()}
                required
              />
            </div>
            <button
              type="submit"
              class="mb-2 rounded-field bg-primary px-3 py-2 text-sm font-medium text-primary-content hover:bg-primary/90"
            >
              {gettext("Set")}
            </button>
            <button
              type="button"
              phx-click="cancel_password"
              class="mb-2 text-sm text-base-content/70 underline-offset-2 hover:underline"
            >
              {gettext("Cancel")}
            </button>
            <p :if={@password_error} role="alert" class="w-full text-sm text-error">
              {dt(@password_error)}
            </p>
          </.form>
        </li>
      </ul>
      <p :if={@users == []} id="users-empty" class="mt-2 text-sm text-base-content/60">
        {gettext("No users yet: only the built-in admin can sign in.")}
      </p>

      <div id="sso" class="mt-4 border-t border-base-300 pt-3 text-sm">
        <p class="flex items-center gap-2 font-medium">
          <.info
            id="sso-help"
            label={gettext("Single sign-on")}
            text={
              gettext(
                "People sign in with your identity provider (OpenID Connect) and get the highest role of their groups; anyone in none of these groups is refused. Set in the server's environment (ENVEX_OIDC_*). These sessions last 12 hours."
              )
            }
          />
          {gettext("Single sign-on")}
          <.pill :if={Envex.OIDC.enabled?()} tone={:ok}>{gettext("on")}</.pill>
          <.pill :if={!Envex.OIDC.enabled?()}>{gettext("off")}</.pill>
        </p>
        <div :if={Envex.OIDC.enabled?()} class="mt-1 space-y-1 text-base-content/70">
          <p id="sso-issuer">
            {Envex.OIDC.name()} · <span class="font-mono">{Envex.OIDC.issuer()}</span>
          </p>
          <ul id="sso-roles" class="flex flex-wrap gap-2">
            <li :for={{group, role} <- Enum.sort(Envex.OIDC.roles())} class="flex items-center gap-1">
              <span class="font-mono">{group}</span> → {EnvexWeb.Roles.label(role)}
            </li>
          </ul>
        </div>
      </div>
    </.panel>
    """
  end

  defp setting(%{setting: %{scope: :browser}} = assigns) do
    ~H"""
    <fieldset id={"setting-#{@setting.key}"}>
      <legend class="flex items-center gap-2 text-sm font-medium">
        <.info
          :if={@setting.description}
          id={"setting-#{@setting.key}-desc"}
          text={@setting.description}
          label={@setting.label}
        />
        {@setting.label}
        <.pill tone={:primary}>{gettext("This browser")}</.pill>
      </legend>
      <select
        :if={@setting.control == :select}
        id={"pref-#{@setting.key}"}
        name={"prefs[#{@setting.key}]"}
        aria-label={@setting.label}
        aria-describedby={@setting.description && "setting-#{@setting.key}-desc"}
        class="select select-sm mt-3 w-full max-w-xs"
      >
        <option
          :for={{value, label} <- @setting.options}
          value={value}
          selected={Envex.Settings.get(@prefs, @setting.key) == value}
        >
          {label}
        </option>
      </select>
      <div :if={@setting.control != :select} class="mt-3 flex flex-wrap gap-2">
        <label
          :for={{value, label} <- @setting.options}
          class="relative flex cursor-pointer items-center gap-2.5 rounded-field border border-base-300 bg-base-100 px-3 py-2 text-sm transition-colors hover:border-primary/50 has-checked:border-primary has-checked:bg-primary/8 has-focus-visible:outline-2 has-focus-visible:outline-offset-2 has-focus-visible:outline-primary"
        >
          <input
            type="radio"
            id={"pref-#{@setting.key}-#{value}"}
            name={"prefs[#{@setting.key}]"}
            value={value}
            checked={Envex.Settings.get(@prefs, @setting.key) == value}
            aria-describedby={@setting.description && "setting-#{@setting.key}-desc"}
            class="peer sr-only"
          />
          <span
            aria-hidden="true"
            class="grid size-4 place-items-center rounded-full border border-base-content/30 peer-checked:border-primary after:size-2 after:rounded-full after:bg-primary after:opacity-0 peer-checked:after:opacity-100"
          ></span>
          <span>
            {label}
            <%= if @setting.key == "theme" and value == "system" do %>
              <span class="text-base-content/55">
                ({gettext("currently")}
                <span class="ex-sys-light">{gettext("light")}</span><span class="ex-sys-dark">{gettext(
                    "dark"
                  )}</span>)
              </span>
            <% end %>
          </span>
        </label>
      </div>
    </fieldset>
    """
  end

  defp setting(%{setting: %{scope: :server}} = assigns) do
    assigns =
      assign(
        assigns,
        :current,
        Enum.find(assigns.server, &(&1.setting.key == assigns.setting.key))
      )

    ~H"""
    <div
      id={"setting-#{@setting.key}"}
      class="grid gap-x-6 gap-y-1 sm:grid-cols-[minmax(12rem,1fr)_2fr]"
    >
      <div>
        <p class="flex items-center gap-2 text-sm font-medium">
          <.info :if={@setting.description} text={@setting.description} label={@setting.label} />
          {@setting.label}
          <.pill>{gettext("Server · read-only")}</.pill>
        </p>
      </div>
      <dl class="text-sm">
        <dt class="sr-only">{gettext("Value")}</dt>
        <dd class="break-all font-mono text-[13px]">{@current.value}</dd>
        <dt class="sr-only">{gettext("Source")}</dt>
        <dd class="mt-1 text-xs text-base-content/60">
          <%= if @current.source == :env do %>
            <.rich text={gettext("set by `%{env}`", env: @setting.env)} />
          <% else %>
            <.rich text={gettext("default · set `%{env}` to change", env: @setting.env)} />
          <% end %>
        </dd>
      </dl>
    </div>
    """
  end
end
