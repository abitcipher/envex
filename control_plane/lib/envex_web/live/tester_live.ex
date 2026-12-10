defmodule EnvexWeb.TesterLive do
  use EnvexWeb, :live_view

  alias Envex.{Console, RouteMatcher}

  @host ~r/^[A-Za-z0-9.*-]{1,253}(:\d{1,5})?$/
  @methods ~w(GET HEAD POST PUT PATCH DELETE OPTIONS)
  # Sent through Envoy by "Send"; the others are only predicted, so the
  # tester never changes anything in an app.
  @safe ~w(GET HEAD OPTIONS)
  @header_name ~r/^[A-Za-z0-9!#$%&'*+.^_`|~-]{1,100}$/

  @impl true
  def mount(_params, _session, socket) do
    host =
      socket.assigns.console
      |> Console.snapshot()
      |> Map.get(:routes)
      |> Enum.flat_map(& &1.hosts)
      |> Enum.reject(&String.contains?(&1, "*"))
      |> List.first("localhost")

    params = %{"host" => host, "path" => "/", "method" => "GET", "headers" => ""}

    {:ok,
     socket
     |> assign(
       page_title: gettext("Route tester"),
       form: to_form(params, as: :probe),
       params: params,
       error: nil,
       probe: nil
     )
     |> refresh()}
  end

  @impl true
  def handle_event("change", %{"probe" => params}, socket) do
    {:noreply,
     socket |> assign(form: to_form(params, as: :probe), params: params, probe: nil) |> refresh()}
  end

  def handle_event("probe", %{"probe" => params}, socket) do
    socket = socket |> assign(form: to_form(params, as: :probe), params: params) |> refresh()

    if socket.assigns.error || not safe?(params) do
      {:noreply, socket}
    else
      %{"host" => host, "path" => path} = params
      url = Application.get_env(:envex, :probe_url, "http://127.0.0.1:80") <> path
      {:ok, method, headers} = request(params)

      # The task is another process: it takes this view's language along.
      locale = Gettext.get_locale(EnvexWeb.Gettext)

      {:noreply,
       socket
       |> assign(:probe, :running)
       |> start_async(:probe, fn ->
         Gettext.put_locale(EnvexWeb.Gettext, locale)
         probe(url, host, method, headers)
       end)}
    end
  end

  @impl true
  def handle_async(:probe, {:ok, result}, socket), do: {:noreply, assign(socket, :probe, result)}

  def handle_async(:probe, {:exit, reason}, socket),
    do: {:noreply, assign(socket, :probe, {:error, inspect(reason)})}

  def refresh(socket) do
    %{"host" => host, "path" => path} = params = socket.assigns.params

    with :ok <- validate(host, path),
         {:ok, method, headers} <- request(params) do
      snapshot = Console.snapshot(socket.assigns.console)

      assign(socket,
        error: nil,
        result: RouteMatcher.match(snapshot, host, path, method: method, headers: headers)
      )
    else
      {:error, msg} -> assign(socket, error: msg, result: nil)
    end
  end

  # The method and the extra headers ("Name: value" per line; Host comes
  # from its own field).
  defp request(params) do
    method = params |> Map.get("method", "GET") |> String.upcase()

    lines =
      params
      |> Map.get("headers", "")
      |> String.split(~r/\r?\n/, trim: true)
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))

    parsed =
      Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, acc} ->
        with [name, value] <- String.split(line, ":", parts: 2),
             name = String.trim(name),
             true <- Regex.match?(@header_name, name) do
          {:cont, {:ok, acc ++ [{String.downcase(name), String.trim(value)}]}}
        else
          _ -> {:halt, {:error, gettext("Headers: one “Name: value” per line.")}}
        end
      end)

    cond do
      method not in @methods ->
        {:error, gettext("Unknown method.")}

      length(lines) > 20 ->
        {:error, gettext("At most 20 headers.")}

      true ->
        with {:ok, headers} <- parsed,
             do: {:ok, method, Enum.reject(headers, fn {k, _} -> k == "host" end)}
    end
  end

  defp validate(host, path) do
    cond do
      not Regex.match?(@host, host) ->
        {:error, gettext("Host must be a hostname, optionally with :port.")}

      not String.starts_with?(path, "/") ->
        {:error, gettext("Path must start with /.")}

      String.length(path) > 2048 ->
        {:error, gettext("Path is too long.")}

      String.match?(path, ~r/[\s#]/) ->
        {:error, gettext("Path must not contain spaces or #.")}

      true ->
        :ok
    end
  end

  # Runs in a task. A GET, HEAD or OPTIONS through Envoy, no redirects followed, with
  # the body truncated for display.
  defp probe(url, host, method, headers) do
    started = System.monotonic_time(:millisecond)

    case Req.request(
           url: url,
           method: method |> String.downcase() |> String.to_existing_atom(),
           headers: [{"host", host}, {"user-agent", "envex-route-tester"} | headers],
           retry: false,
           redirect: false,
           decode_body: false,
           receive_timeout: 5_000,
           connect_options: [timeout: 2_000]
         ) do
      {:ok, resp} ->
        headers =
          for {k, v} <- resp.headers, shown_header?(k), do: {k, Enum.join(v, ", ")}

        body =
          if Map.has_key?(resp.headers, "content-encoding"),
            do: gettext("(compressed body, %{n} bytes)", n: byte_size(resp.body)),
            else: resp.body |> to_string() |> binary_slice(0, 1_500)

        {:ok,
         %{
           status: resp.status,
           ms: System.monotonic_time(:millisecond) - started,
           headers: headers,
           body: body
         }}

      {:error, e} ->
        {:error, Exception.message(e)}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:tester}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Route tester")}
      subtitle={
        gettext(
          "Which route handles a request? Computed from the current plan, then confirmed through Envoy."
        )
      }
    >
      <div class="grid gap-4 lg:grid-cols-5">
        <.panel id="tester-form" title={gettext("Request")} class="lg:col-span-2">
          <.form for={@form} id="probe-form" phx-change="change" phx-submit="probe" class="space-y-3">
            <div>
              <label for="probe-host" class="mb-1 block text-xs font-medium text-base-content/70">
                {gettext("Host header")}
              </label>
              <input
                id="probe-host"
                name={@form[:host].name}
                value={@form[:host].value}
                autocomplete="off"
                spellcheck="false"
                class="w-full rounded-field border border-base-300 bg-base-100 px-3 py-2 font-mono text-sm focus:border-primary focus:outline-none"
              />
            </div>
            <div>
              <label for="probe-path" class="mb-1 block text-xs font-medium text-base-content/70">
                {gettext("Path")}
              </label>
              <input
                id="probe-path"
                name={@form[:path].name}
                value={@form[:path].value}
                autocomplete="off"
                spellcheck="false"
                class="w-full rounded-field border border-base-300 bg-base-100 px-3 py-2 font-mono text-sm focus:border-primary focus:outline-none"
              />
            </div>
            <div class="grid grid-cols-[7rem_1fr] gap-3">
              <div>
                <label for="probe-method" class="mb-1 block text-xs font-medium text-base-content/70">
                  {gettext("Method")}
                </label>
                <select
                  id="probe-method"
                  name={@form[:method].name}
                  class="w-full rounded-field border border-base-300 bg-base-100 px-2 py-2 font-mono text-sm focus:border-primary focus:outline-none"
                >
                  {Phoenix.HTML.Form.options_for_select(methods(), @form[:method].value)}
                </select>
              </div>
              <div>
                <label
                  for="probe-headers"
                  class="mb-1 flex items-center gap-1 text-xs font-medium text-base-content/70"
                >
                  <.info
                    id="probe-headers-help"
                    text={
                      gettext(
                        "Extra request headers, one “Name: value” per line, for routes that match on headers. Query parameters go in the path."
                      )
                    }
                  />
                  {gettext("Headers")}
                </label>
                <textarea
                  id="probe-headers"
                  name={@form[:headers].name}
                  rows="2"
                  autocomplete="off"
                  spellcheck="false"
                  placeholder="x-canary: 1"
                  class="w-full rounded-field border border-base-300 bg-base-100 px-3 py-2 font-mono text-sm focus:border-primary focus:outline-none"
                >{@form[:headers].value}</textarea>
              </div>
            </div>
            <p :if={@error} id="probe-error" role="alert" class="text-sm text-error">{dt(@error)}</p>
            <button
              id="probe-send"
              type="submit"
              disabled={@probe == :running || @error != nil || not safe?(@params)}
              class="inline-flex items-center gap-2 rounded-field bg-primary px-3 py-2 text-sm font-medium text-primary-content transition hover:brightness-110 disabled:opacity-50"
            >
              <.icon name="hero-paper-airplane-mini" class="size-4" />
              {if @probe == :running,
                do: gettext("Sending…"),
                else: gettext("Send %{method} through Envoy", method: method(@params))}
            </button>
            <p :if={not safe?(@params)} id="probe-unsafe" class="text-xs text-base-content/70">
              {gettext(
                "%{method} is only predicted: the tester doesn't send requests that could change an app.",
                method: method(@params)
              )}
            </p>
          </.form>
        </.panel>

        <div class="space-y-4 lg:col-span-3">
          <.panel
            id="tester-match"
            title={gettext("Predicted match")}
            subtitle={gettext("From the routing plan, using Envoy's matching order")}
          >
            <%= case @result do %>
              <% {:route, r, info} -> %>
                <dl id="match-route" class="grid grid-cols-[8rem_1fr] gap-y-2 text-sm">
                  <dt class="text-base-content/60">{gettext("Route")}</dt><dd class="font-mono">
                    {r.name}
                  </dd>
                  <dt class="text-base-content/60">{gettext("Virtual host")}</dt><dd class="font-mono">
                    {info.vhost}
                  </dd>
                  <dt class="text-base-content/60">{gettext("Path rule")}</dt><dd class="font-mono">
                    {Console.path_label(r.path)}
                  </dd>
                  <dt class="text-base-content/60">{gettext("Service")}</dt><dd class="font-mono">
                    {r.service}
                  </dd>
                  <dt class="text-base-content/60">{gettext("Upstream path")}</dt><dd class="font-mono">
                    {info.rewritten_path}
                  </dd>
                </dl>
                <% pol = Console.route_policy(r) %>
                <div id="match-policies" class="mt-4 border-t border-base-300 pt-3">
                  <h3 class="mb-2 flex flex-wrap items-center gap-1.5 text-sm font-medium">
                    {gettext("Policies on the way")}
                    <.link
                      :for={name <- pol.names}
                      navigate={~p"/policies" <> "#policy-" <> Console.dom_id(name)}
                    >
                      <.pill tone={:primary}>
                        <.icon name="hero-shield-check-mini" class="size-3" /> {name}
                      </.pill>
                    </.link>
                    <.pill :if={pol.inline}>{gettext("own options")}</.pill>
                  </h3>
                  <% details = Envex.Policy.details(%{pol.effective | timeout_ms: nil}) %>
                  <p :if={details == []} class="text-sm text-base-content/60">
                    {gettext("None: the request goes straight to the service.")}
                  </p>
                  <ol :if={details != []} class="space-y-1 text-sm">
                    <li :for={{label, value} <- details} class="grid grid-cols-[9rem_1fr] gap-x-3">
                      <span class="text-base-content/60">{dt(label)}</span>
                      <span class="whitespace-pre-line break-words font-mono text-[13px]">{dt(value)}</span>
                    </li>
                  </ol>
                  <p :if={pol.effective.basic_auth} class="mt-2 text-xs text-base-content/60">
                    {gettext("The test request below sends no credentials, so expect 401 here.")}
                  </p>
                  <p :if={pol.effective.forward_auth} class="mt-2 text-xs text-base-content/60">
                    {gettext(
                      "The test request below has no session, so expect the auth service's answer (usually a redirect to its login page, or 401)."
                    )}
                  </p>
                  <p :if={pol.effective.signin} class="mt-2 text-xs text-base-content/60">
                    {gettext(
                      "The test request below isn't signed in, so expect a redirect to the console login."
                    )}
                  </p>
                  <p :if={pol.effective.ip_allow} class="mt-2 text-xs text-base-content/60">
                    {gettext(
                      "The test request below comes from the console's own address, so the IP allow-list may answer it differently than it would answer you."
                    )}
                  </p>
                </div>
              <% {:not_found, why} -> %>
                <p id="match-none" class="text-sm"><.status status={:warning} label={why} /></p>
              <% nil -> %>
                <p class="text-sm text-base-content/60">{gettext("Enter a valid host and path.")}</p>
            <% end %>
          </.panel>

          <.panel
            :if={@probe not in [nil, :running]}
            id="tester-probe"
            title={gettext("Envoy's answer")}
          >
            <%= case @probe do %>
              <% {:ok, p} -> %>
                <p class="flex items-center gap-3 text-sm">
                  <.pill tone={status_tone(p.status)} class="text-sm">HTTP {p.status}</.pill>
                  <span class="text-base-content/60">{p.ms} ms</span>
                </p>
                <dl
                  :if={p.headers != []}
                  class="mt-3 grid grid-cols-[14rem_1fr] gap-y-1 font-mono text-xs"
                >
                  <%= for {k, v} <- p.headers do %>
                    <dt class="text-base-content/60">{k}</dt><dd class="break-all">{v}</dd>
                  <% end %>
                </dl>
                <pre
                  :if={p.body != ""}
                  class="mt-3 max-h-64 overflow-auto rounded-box bg-base-200 p-3 font-mono text-xs"
                  tabindex="0"
                >{p.body}</pre>
              <% {:error, msg} -> %>
                <p class="text-sm">
                  <.status status={:error} label={gettext("Request failed: %{reason}", reason: msg)} />
                </p>
            <% end %>
          </.panel>
        </div>
      </div>
    </Layouts.app>
    """
  end

  # The usual suspects plus whatever a policy may add or answer with.
  @shown_headers ~w(server content-type content-encoding location retry-after vary
                    x-envoy-upstream-service-time x-frame-options x-content-type-options
                    strict-transport-security content-security-policy referrer-policy)
  defp shown_header?(k),
    do: k in @shown_headers or String.starts_with?(k, ["access-control-", "x-ratelimit-"])

  defp status_tone(s) when s in 200..299, do: :ok
  defp status_tone(s) when s in 300..399, do: :info
  defp status_tone(s) when s in 400..499, do: :warning
  defp status_tone(_), do: :error

  defp methods, do: @methods
  defp method(params), do: params |> Map.get("method", "GET") |> String.upcase()
  defp safe?(params), do: method(params) in @safe
end
