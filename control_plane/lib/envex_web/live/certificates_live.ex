defmodule EnvexWeb.CertificatesLive do
  @moduledoc """
  Certificates for `edge.tls=true` routes: state, expiry, issuer, and why
  one is missing. Updated live from `Envex.Certs` events.
  """

  use EnvexWeb, :live_view

  alias Envex.Console

  @impl true
  def mount(_params, _session, socket) do
    {:ok,
     socket |> assign(page_title: gettext("Certificates"), acme: Console.acme()) |> refresh()}
  end

  def refresh(socket) do
    rows = Console.certificates(socket.assigns.console)

    socket
    |> assign(:count, length(rows))
    |> stream(:certs, rows, reset: true, dom_id: &"cert-#{Console.dom_id(&1.host)}")
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app
      flash={@flash}
      active={:certificates}
      health={@health}
      counts={@counts}
      console={@console}
      current_user={@current_user}
      title={gettext("Certificates")}
      subtitle={
        gettext(
          "HTTPS for routes labelled edge.tls=true. Certificates are issued and renewed automatically (ACME HTTP-01 through Envoy)."
        )
      }
    >
      <:actions>
        <span id="acme-mode" class="text-sm">
          <%= case @acme.kind do %>
            <% :off -> %>
              <.pill tone={:warning}>{gettext("ACME off")}</.pill>
            <% :staging -> %>
              <.pill tone={:info}>
                {gettext("Let's Encrypt staging · untrusted test certificates")}
              </.pill>
            <% :production -> %>
              <.pill tone={:ok}>Let's Encrypt</.pill>
            <% :custom -> %>
              <.pill title={@acme.directory}>{gettext("custom ACME CA")}</.pill>
          <% end %>
        </span>
      </:actions>

      <.panel :if={@count == 0} id="certs-empty" title={gettext("No HTTPS routes yet")}>
        <.empty icon="hero-lock-closed" title={gettext("Nothing asks for HTTPS")}>
          <.rich text={
            gettext(
              "Add `edge.tls=true` to a container. Its hosts get certificates, then HTTP redirects to HTTPS."
            )
          } />
          <span :if={@acme.kind == :off} class="mt-2 block">
            <.rich text={gettext("ACME is off: set `ENVEX_ACME_DIRECTORY`.")} />
            <.link navigate={~p"/settings#group-tls"} class="underline">{gettext("Settings")}</.link>
          </span>
        </.empty>
      </.panel>

      <div
        :if={@count > 0}
        class="ex-table-wrap bg-base-100"
        tabindex="0"
        role="region"
        aria-labelledby="certs-caption"
      >
        <table class="ex-table">
          <caption id="certs-caption" class="sr-only">{gettext("Certificates")}</caption>
          <thead>
            <tr>
              <th scope="col">{gettext("Host")}</th>
              <th scope="col">{gettext("Status")}</th>
              <th scope="col">{gettext("Expires")}</th>
              <th scope="col">{gettext("Issuer")}</th>
              <th scope="col">{gettext("Details")}</th>
            </tr>
          </thead>
          <tbody id="certs" phx-update="stream">
            <tr :for={{dom_id, c} <- @streams.certs} id={dom_id}>
              <th scope="row" class="font-mono text-[13px]">{c.host}</th>
              <td data-label={gettext("Status")}>
                <.pill tone={c.tone}>{dt(c.label)}</.pill>
              </td>
              <td data-label={gettext("Expires")} class="tabular-nums">
                <%= if c.cert do %>
                  <time
                    datetime={DateTime.to_iso8601(c.cert.not_after)}
                    title={Calendar.strftime(c.cert.not_after, "%Y-%m-%d %H:%M UTC")}
                    class={c.days_left < 14 && "text-warning"}
                  >
                    {Calendar.strftime(c.cert.not_after, "%Y-%m-%d")} · {ngettext(
                      "in %{count} day",
                      "in %{count} days",
                      c.days_left
                    )}
                  </time>
                <% else %>
                  <span class="text-base-content/40">—</span>
                <% end %>
              </td>
              <td data-label={gettext("Issuer")} class="text-sm">
                {(c.cert && c.cert.issuer) || "—"}
              </td>
              <td data-label={gettext("Details")} class="max-w-md text-sm">
                <%= cond do %>
                  <% c.failure -> %>
                    <p class="text-error [overflow-wrap:anywhere]">{c.failure.reason}</p>
                    <p class="mt-1 text-xs text-base-content/60">
                      {gettext("Attempt %{n} · next try in %{time}",
                        n: c.failure.attempts,
                        time: minutes(c.failure.retry_in_ms)
                      )}
                    </p>
                  <% c.cert -> %>
                    <span class="font-mono text-xs text-base-content/60">
                      {gettext("serial %{serial}", serial: c.cert.serial)}
                    </span>
                  <% true -> %>
                    <span class="text-base-content/40">—</span>
                <% end %>
              </td>
            </tr>
          </tbody>
        </table>
      </div>
    </Layouts.app>
    """
  end

  defp minutes(ms) when ms < 60_000, do: gettext("under a minute")
  defp minutes(ms), do: gettext("%{n} min", n: div(ms, 60_000))
end
