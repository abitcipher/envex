defmodule EnvexWeb.SessionHTML do
  use EnvexWeb, :html

  def new(assigns) do
    ~H"""
    <main class="grid min-h-dvh place-items-center bg-base-200 p-4">
      <div class="w-full max-w-sm">
        <div class="mb-6 flex items-center gap-2.5">
          <span class="grid size-9 place-items-center rounded-field bg-primary text-primary-content">
            <.icon name="hero-bolt-solid" class="size-5" />
          </span>
          <div>
            <p class="font-semibold leading-tight">envex</p>
            <p class="text-xs text-base-content/60">{gettext("Envoy control plane")}</p>
          </div>
        </div>

        <div class="rounded-box border border-base-300 bg-base-100 p-6 shadow-sm">
          <h1 :if={!@app_host} class="text-lg font-semibold">{gettext("Sign in to the console")}</h1>
          <h1 :if={@app_host} class="text-lg font-semibold">{gettext("Sign in to continue")}</h1>
          <p :if={@app_host} id="login-app" class="mt-1 text-sm text-base-content/70">
            {gettext("to %{host}, which uses envex sign-in", host: @app_host)}
          </p>

          <p
            :if={@error}
            id="login-error"
            role="alert"
            class="mt-3 flex items-start gap-2 rounded-field bg-error/10 px-3 py-2 text-sm text-error"
          >
            <.icon name="hero-exclamation-circle-mini" class="mt-0.5 size-4 shrink-0" /> {@error}
          </p>

          <a
            :if={@sso}
            id="login-oidc"
            href={"/auth/oidc" <> if(@sso.query == "", do: "", else: "?" <> @sso.query)}
            class="mt-4 flex w-full items-center justify-center gap-2 rounded-field border border-base-300 bg-base-100 px-4 py-2 font-medium transition-colors hover:bg-base-200 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
          >
            <.icon name="hero-key" class="size-4" /> {gettext("Sign in with %{name}", name: @sso.name)}
          </a>

          <p
            :if={@sso && @passwords}
            class="mt-4 flex items-center gap-3 text-xs text-base-content/60 before:h-px before:flex-1 before:bg-base-300 after:h-px after:flex-1 after:bg-base-300"
          >
            {gettext("or with a password")}
          </p>

          <.form
            :if={@passwords}
            for={@form}
            id="login-form"
            action={~p"/login"}
            class={["space-y-1", if(@sso, do: "mt-2", else: "mt-4")]}
          >
            <input
              :if={@form[:return_to].value}
              type="hidden"
              name={@form[:return_to].name}
              value={@form[:return_to].value}
            />
            <input
              :if={@form[:rd].value}
              type="hidden"
              name={@form[:rd].name}
              value={@form[:rd].value}
            />
            <.input
              field={@form[:username]}
              label={gettext("User name")}
              autocomplete="username"
              autocapitalize="none"
              autocorrect="off"
              spellcheck="false"
              enterkeyhint="next"
              required
              autofocus={!@sso}
            />
            <.input
              field={@form[:password]}
              type="password"
              label={gettext("Password")}
              autocomplete="current-password"
              enterkeyhint="done"
              required
              value=""
            />
            <label class="flex w-fit cursor-pointer items-center gap-2 pb-2 text-sm text-base-content/75">
              <input
                type="checkbox"
                id="show-password"
                data-show-password="login_password"
                class="checkbox checkbox-sm"
              /> {gettext("Show password")}
            </label>
            <button
              type="submit"
              id="login-submit"
              class="w-full rounded-field bg-primary px-4 py-2 font-medium text-primary-content transition-colors hover:bg-primary/90 focus-visible:outline-2 focus-visible:outline-offset-2 focus-visible:outline-primary"
            >
              {gettext("Sign in")}
            </button>
          </.form>
        </div>

        <p :if={@passwords} class="mt-4 text-xs text-base-content/60">
          <.rich text={
            gettext(
              "Forgot your password? An admin can set a new one in Settings → Users. For the built-in admin, run `just admin-password` on the server; it also signs out its sessions."
            )
          } />
        </p>
      </div>
    </main>
    """
  end
end
