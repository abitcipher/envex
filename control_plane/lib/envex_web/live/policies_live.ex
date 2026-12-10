defmodule EnvexWeb.PoliciesLive do
  @moduledoc """
  Named policies (`edge.policy.<name>.<option>` labels): what each one does,
  which containers define it and which routes use it. Read-only: labels are
  the single source of truth.
  """

  use EnvexWeb, :live_view

  alias Envex.Console

  @impl true
  def mount(_params, _session, socket) do
    {:ok, socket |> assign(page_title: gettext("Policies")) |> refresh()}
  end

  def refresh(socket) do
    %{named: named, problems: problems} = Console.policies(socket.assigns.console)
    assign(socket, named: named, problems: problems)
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:policies}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Policies")}
      subtitle={
        gettext(
          "Reusable route options, defined and attached with labels. A route that asks for a policy that can't be used is held back, never served without it."
        )
      }
    >
      <.panel
        :if={@problems != []}
        id="policy-problems"
        title={gettext("Problems")}
        subtitle={gettext("Fix the labels; envex picks up the change at once")}
        class="mb-4"
      >
        <.diagnostics items={@problems} />
      </.panel>

      <.panel :if={@named == []} id="policies-empty" title={gettext("No named policies")}>
        <.empty icon="hero-shield-check" title={gettext("No container defines a policy yet")}>
          {gettext("Define one on any container, then attach it by name:")}
          <code class="mt-2 block whitespace-pre rounded bg-base-200 px-2 py-1 text-start font-mono text-xs">edge.policy.office.ipallow=203.0.113.0/24
          edge.policy.api-limit.ratelimit=100/s
          edge.policies=office,api-limit</code>
          <.rich text={
            gettext(
              "Options for a single route go on its own labels, e.g. `edge.cors.origins=https://app.example.com`."
            )
          } />
        </.empty>
      </.panel>

      <ul :if={@named != []} id="policies" class="grid gap-4 lg:grid-cols-2">
        <li :for={p <- @named} id={p.id} class="scroll-mt-20">
          <section
            aria-labelledby={p.id <> "-title"}
            class="h-full rounded-box border border-base-300 bg-base-100 p-4 target:border-primary"
          >
            <header class="flex flex-wrap items-center gap-2">
              <.icon name="hero-shield-check" class="size-5 text-primary" />
              <h2 id={p.id <> "-title"} class="font-mono text-base font-semibold">{p.name}</h2>
              <.status status={tone(p.status)} label={status_label(p.status)} class="ms-auto" />
            </header>

            <dl class="mt-3 grid grid-cols-[9rem_1fr] gap-x-3 gap-y-1.5 text-sm">
              <%= for {label, value} <- p.details do %>
                <dt class="text-base-content/60">{dt(label)}</dt>
                <dd class="whitespace-pre-line break-words font-mono text-[13px]">{dt(value)}</dd>
              <% end %>
              <dt class="text-base-content/60">{gettext("Defined by")}</dt>
              <dd class="font-mono text-[13px]">
                <span :if={p.defined_by == []} class="text-base-content/45">
                  {gettext("no container")}
                </span>
                <span :for={c <- p.defined_by} class="block">{c}</span>
              </dd>
              <dt class="text-base-content/60">{gettext("Used by")}</dt>
              <dd>
                <span :if={p.used_by == []} class="text-base-content/45">{gettext("no route")}</span>
                <.link
                  :for={svc <- p.used_by}
                  navigate={~p"/routes?#{[q: svc]}"}
                  class="block font-mono text-[13px] hover:text-primary hover:underline"
                >
                  {svc}
                </.link>
              </dd>
            </dl>

            <ul :if={p.errors != []} class="mt-3 space-y-1 text-sm text-error">
              <li :for={e <- p.errors} class="flex gap-1.5">
                <.icon name="hero-x-circle-mini" class="mt-0.5 size-4 shrink-0" />
                <span>{dt(e)}</span>
              </li>
            </ul>
          </section>
        </li>
      </ul>

      <details class="mt-6 text-sm text-base-content/75">
        <summary class="cursor-pointer font-medium text-base-content">
          {gettext("How policies combine")}
        </summary>
        <ul class="mt-2 list-disc space-y-1 ps-5">
          <li>
            <.rich text={
              gettext(
                "`edge.policies=a,b` applies `a` then `b`; a later one wins for the same option, headers add up."
              )
            } />
          </li>
          <li>
            <.rich text={gettext("A route's own options (e.g. `edge.ratelimit`) come last.")} />
          </li>
          <li>
            {gettext(
              "Replicas may define the same policy; two different definitions of one name conflict."
            )}
          </li>
          <li>
            {gettext(
              "A rate limit is counted by each Envoy for the whole route, separately for GET/HEAD/OPTIONS and for other methods."
            )}
          </li>
        </ul>
      </details>
    </Layouts.app>
    """
  end

  defp tone(:ok), do: :ok
  defp tone(_), do: :error

  defp status_label(:ok), do: gettext("in use")
  defp status_label(:invalid), do: gettext("invalid options")
  defp status_label(:conflict), do: gettext("conflicting definitions")
  defp status_label(:missing), do: gettext("not defined")
end
