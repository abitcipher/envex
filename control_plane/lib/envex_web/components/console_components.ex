defmodule EnvexWeb.ConsoleComponents do
  @moduledoc """
  Building blocks of the operator console. Status is never conveyed by color
  alone: every colored dot or badge also has a text label.
  """

  use Phoenix.Component
  use Gettext, backend: EnvexWeb.Gettext

  import EnvexWeb.CoreComponents, only: [icon: 1]
  import EnvexWeb.DomainText, only: [dt: 1]

  @doc """
  A translated sentence with inline code: text between backticks becomes
  `<code>`, everything else is escaped. Translators keep the backticks and
  what is between them as is.

      <.rich text={gettext("Add `edge.tls=true` to a container.")} />
  """
  attr(:text, :string, required: true)

  def rich(assigns) do
    ~H"{rich_html(@text)}"
  end

  @doc "`rich/1` as safe HTML, for places that take a string."
  def rich_html(text) do
    text
    |> String.split("`")
    |> Enum.with_index()
    |> Enum.map(fn
      {part, i} when rem(i, 2) == 1 ->
        [
          "<code class=\"font-mono\">",
          Phoenix.HTML.html_escape(part) |> Phoenix.HTML.safe_to_string(),
          "</code>"
        ]

      {part, _} ->
        Phoenix.HTML.html_escape(part) |> Phoenix.HTML.safe_to_string()
    end)
    |> IO.iodata_to_binary()
    |> Phoenix.HTML.raw()
  end

  @doc """
  An explanation behind a small (i) icon: shown on hover and keyboard focus,
  kept open by a click or tap (Esc or a click elsewhere closes it; see
  `js/info_tips.js`). Screen readers get the text as the icon's description,
  so hiding it visually never hides it from them.

      <.info text="What this page does, in a sentence or two." label="Routes" />
  """
  attr(:text, :string, required: true)
  attr(:label, :string, default: nil, doc: "what the text is about (for the icon's name)")

  attr(:align, :atom,
    default: :start,
    values: [:start, :end],
    doc: "which edge the bubble lines up with"
  )

  attr(:class, :any, default: nil)
  attr(:id, :string, default: nil, doc: "id of the text, for other elements' aria-describedby")

  def info(assigns) do
    assigns =
      assign(
        assigns,
        :tip_id,
        assigns.id || "info-#{:erlang.phash2({assigns.text, assigns.label})}"
      )

    ~H"""
    <span class={["ex-info group/info relative inline-flex align-middle", @class]} data-info>
      <button
        id={"#{@tip_id}-toggle"}
        type="button"
        data-info-toggle
        aria-label={
          if @label,
            do: gettext("About %{topic}", topic: @label),
            else: gettext("More information")
        }
        aria-describedby={@tip_id}
        aria-expanded="false"
        class="grid size-5 place-items-center rounded-full text-base-content/45 transition-colors hover:text-base-content/80 focus-visible:text-base-content focus-visible:outline-2 focus-visible:outline-primary"
      >
        <.icon name="hero-information-circle-mini" class="size-4" />
      </button>
      <span
        id={@tip_id}
        role="tooltip"
        class={[
          "pointer-events-none invisible absolute top-full z-50 mt-1.5 w-max max-w-xs rounded-field bg-neutral px-3 py-2 text-xs font-normal leading-relaxed text-neutral-content opacity-0 shadow-lg transition-opacity duration-150",
          "group-hover/info:visible group-hover/info:opacity-100 group-has-[:focus-visible]/info:visible group-has-[:focus-visible]/info:opacity-100 group-data-[open]/info:pointer-events-auto group-data-[open]/info:visible group-data-[open]/info:opacity-100",
          if(@align == :end, do: "end-0", else: "start-0")
        ]}
      >
        {@text}
      </span>
    </span>
    """
  end

  @doc "Section card with a heading and optional actions."
  attr(:id, :string, default: nil)
  attr(:title, :string, required: true)
  attr(:subtitle, :string, default: nil)
  attr(:class, :any, default: nil)
  slot(:actions)
  slot(:inner_block, required: true)

  def panel(assigns) do
    ~H"""
    <section
      id={@id}
      class={["rounded-box border border-base-300 bg-base-100", @class]}
      aria-labelledby={@id && "#{@id}-title"}
    >
      <header class="flex items-center justify-between gap-3 border-b border-base-300 px-4 py-3">
        <div class="flex min-w-0 items-center gap-1">
          <.info :if={@subtitle} text={@subtitle} label={@title} />
          <h2 id={@id && "#{@id}-title"} class="text-sm font-semibold">{@title}</h2>
        </div>
        <div :if={@actions != []} class="flex shrink-0 items-center gap-2">
          {render_slot(@actions)}
        </div>
      </header>
      <div class="p-4">{render_slot(@inner_block)}</div>
    </section>
    """
  end

  @doc "A KPI tile."
  attr(:id, :string, required: true)
  attr(:label, :string, required: true)
  attr(:value, :any, required: true)
  attr(:hint, :string, default: nil)
  attr(:tone, :atom, default: :neutral, values: [:neutral, :ok, :warning, :error])
  attr(:navigate, :string, default: nil)

  def stat(assigns) do
    ~H"""
    <.link
      id={@id}
      navigate={@navigate}
      class="group block rounded-box border border-base-300 bg-base-100 px-4 py-3 transition-colors hover:border-primary/50 focus-visible:outline-2 focus-visible:outline-primary"
    >
      <p class="text-xs font-medium uppercase tracking-wide text-base-content/60">{@label}</p>
      <p class={["mt-1 text-2xl font-semibold tabular-nums", tone_text(@tone)]}>{@value}</p>
      <p :if={@hint} class="mt-0.5 break-words text-xs text-base-content/60">{@hint}</p>
    </.link>
    """
  end

  @doc "Colored dot plus text label."
  attr(:status, :atom, required: true)
  attr(:label, :string, default: nil)
  attr(:class, :any, default: nil)

  def status(assigns) do
    ~H"""
    <span class={["inline-flex items-center gap-1.5 whitespace-nowrap", @class]}>
      <span class={["inline-block size-2 shrink-0 rounded-full", dot(@status)]} aria-hidden="true"></span>
      <span>{dt(@label) || status_text(@status)}</span>
    </span>
    """
  end

  @doc "Small pill."
  attr(:tone, :atom,
    default: :neutral,
    values: [:neutral, :ok, :info, :warning, :error, :primary]
  )

  attr(:class, :any, default: nil)
  attr(:rest, :global)
  slot(:inner_block, required: true)

  def pill(assigns) do
    ~H"""
    <span
      class={[
        "inline-flex items-center gap-1 whitespace-nowrap rounded-full px-2 py-0.5 text-xs font-medium",
        pill_tone(@tone),
        @class
      ]}
      {@rest}
    >
      {render_slot(@inner_block)}
    </span>
    """
  end

  defp subject(d),
    do:
      d.workload || d.route ||
        (Map.get(d, :policy) && gettext("policy %{name}", name: d.policy))

  @doc "Diagnostics list (errors first)."
  attr(:items, :list, required: true)
  attr(:compact, :boolean, default: false)

  def diagnostics(assigns) do
    assigns =
      assign(
        assigns,
        :items,
        Enum.sort_by(assigns.items, &if(&1.level == :error, do: 0, else: 1))
      )

    ~H"""
    <ul class="space-y-1.5">
      <li :for={d <- @items} class="flex items-start gap-2 text-sm">
        <.icon
          name={
            if d.level == :error, do: "hero-x-circle-mini", else: "hero-exclamation-triangle-mini"
          }
          class={[
            "mt-0.5 size-4 shrink-0",
            if(d.level == :error, do: "text-error", else: "text-warning")
          ]}
        />
        <span class="sr-only">
          {if d.level == :error, do: gettext("Error:"), else: gettext("Warning:")}
        </span>
        <span class="min-w-0">
          <span
            :if={!@compact && subject(d)}
            class="font-mono text-xs text-base-content/70"
          >
            {subject(d)}
          </span>
          <span class={[!@compact && subject(d) && "block"]}>{dt(d.message)}</span>
        </span>
      </li>
    </ul>
    """
  end

  @doc "Empty state."
  attr(:icon, :string, default: "hero-inbox")
  attr(:title, :string, required: true)
  slot(:inner_block)

  def empty(assigns) do
    ~H"""
    <div class="flex flex-col items-center justify-center gap-2 py-10 text-center">
      <.icon name={@icon} class="size-8 text-base-content/30" />
      <p class="text-sm font-medium">{@title}</p>
      <p :if={@inner_block != []} class="max-w-md text-sm text-base-content/60">
        {render_slot(@inner_block)}
      </p>
    </div>
    """
  end

  @doc "Relative time with the absolute UTC time as a tooltip."
  attr(:at, :any, required: true)

  def ago(assigns) do
    ~H"""
    <time
      :if={@at}
      datetime={DateTime.to_iso8601(@at)}
      title={Calendar.strftime(@at, "%Y-%m-%d %H:%M:%S UTC")}
      class="tabular-nums"
    >
      {relative(@at)}
    </time>
    """
  end

  def relative(%DateTime{} = at) do
    s = DateTime.diff(DateTime.utc_now(), at)

    cond do
      s < 5 -> gettext("just now")
      s < 60 -> gettext("%{n}s ago", n: s)
      s < 3600 -> gettext("%{n}m ago", n: div(s, 60))
      s < 86_400 -> gettext("%{n}h ago", n: div(s, 3600))
      true -> gettext("%{n}d ago", n: div(s, 86_400))
    end
  end

  def relative(_), do: "—"

  @doc """
  Requests per second over the last minute: one column per second, oldest
  first; the current second in the accent colour. Each column has a hover
  tooltip; `label` summarises the whole for assistive tech.
  """
  attr(:series, :list, required: true)
  attr(:label, :string, required: true)
  attr(:class, :any, default: "h-6 w-36")

  def sparkline(assigns) do
    n = max(length(assigns.series), 1)
    peak = Enum.max([1 | assigns.series])

    cols =
      assigns.series
      |> Enum.with_index()
      |> Enum.map(fn {v, i} ->
        h = if v == 0, do: 0.0, else: max(v / peak * 22, 1.5)
        %{x: i * 3, h: h, v: v, ago: n - i, last?: i == n - 1}
      end)

    assigns = assign(assigns, cols: cols, width: n * 3)

    ~H"""
    <svg
      viewBox={"0 0 #{@width} 24"}
      preserveAspectRatio="none"
      role="img"
      aria-label={@label}
      class={["ex-spark block overflow-visible", @class]}
    >
      <line x1="0" x2={@width} y1="23.5" y2="23.5" class="ex-spark-base" />
      <g :for={c <- @cols} class="ex-spark-col">
        <title>
          {ngettext("%{count} request", "%{count} requests", c.v)}, {gettext("%{n}s ago",
            n: c.ago
          )}
        </title>
        <rect x={c.x} y="0" width="3" height="24" class="ex-spark-hit" />
        <rect
          :if={c.h > 0}
          x={c.x}
          y={24 - c.h}
          width="2"
          height={c.h}
          rx="0.5"
          class={if c.last?, do: "ex-spark-now", else: "ex-spark-bar"}
        />
      </g>
    </svg>
    """
  end

  @doc "Rate · 5xx share · p95 for one route or service (or `nil`: no traffic)."
  attr(:figures, :map, default: nil)
  attr(:name, :string, required: true)

  def traffic_figures(%{figures: f} = assigns) when is_nil(f) or f.requests == 0 do
    ~H"""
    <span class="text-xs text-base-content/45">{gettext("no traffic in the last minute")}</span>
    """
  end

  def traffic_figures(assigns) do
    ~H"""
    <div class="flex items-center gap-3">
      <.sparkline
        series={@figures.series}
        class="h-5 w-24 shrink-0"
        label={
          gettext(
            "%{name}: %{rate} requests per second now, peak %{peak} in the last minute",
            name: @name,
            rate: rate(@figures.rps),
            peak: Enum.max(@figures.series)
          )
        }
      />
      <dl class="grid grid-cols-[auto_auto_auto] gap-x-3 text-xs tabular-nums">
        <dt class="sr-only">{gettext("Requests per second")}</dt>
        <dd>{rate(@figures.rps)}/s</dd>
        <dt class="sr-only">{gettext("Server errors")}</dt>
        <dd class={@figures.errors > 0 && "text-error"}>
          <.icon :if={@figures.errors > 0} name="hero-exclamation-triangle-micro" class="size-3" />
          {percent(@figures.error_rate)} 5xx
        </dd>
        <dt class="sr-only">{gettext("95th percentile latency")}</dt>
        <dd class="text-base-content/70">p95 {ms(@figures.p95_ms)}</dd>
      </dl>
    </div>
    """
  end

  @doc "Requests per second for display: `0`, `<0.1`, `2.4`, `130`."
  def rate(r) when r == 0, do: "0"
  def rate(r) when r < 0.1, do: "<0.1"
  def rate(r) when r < 100, do: :erlang.float_to_binary(r * 1.0, decimals: 1)
  def rate(r), do: Integer.to_string(round(r))

  def percent(f) when f == 0, do: "0%"
  def percent(f) when f < 0.001, do: "<0.1%"
  def percent(f) when f < 0.1, do: :erlang.float_to_binary(f * 100, decimals: 1) <> "%"
  def percent(f), do: "#{round(f * 100)}%"

  def ms(nil), do: "—"
  # Whole milliseconds (the access log's resolution): 0 means under one.
  def ms(0), do: "<1 ms"
  def ms(v) when is_integer(v) and v < 1000, do: "#{v} ms"
  def ms(v) when v >= 10_000, do: "≥10 s"
  def ms(v) when v >= 1000, do: :erlang.float_to_binary(v / 1000, decimals: 1) <> " s"
  def ms(v) when v < 10, do: :erlang.float_to_binary(v * 1.0, decimals: 1) <> " ms"
  def ms(v), do: "#{round(v)} ms"

  def tone_text(:ok), do: "text-success"
  def tone_text(:warning), do: "text-warning"
  def tone_text(:error), do: "text-error"
  def tone_text(_), do: nil

  defp dot(s) when s in [:ok, :healthy, :none], do: "bg-success"
  defp dot(s) when s in [:pending, :info, :starting], do: "bg-info"
  defp dot(s) when s in [:warning, :draining], do: "bg-warning"
  defp dot(s) when s in [:error, :nack, :unhealthy, :down], do: "bg-error"
  defp dot(_), do: "bg-base-content/30"

  defp status_text(:ok), do: gettext("OK")
  defp status_text(:none), do: gettext("running")
  defp status_text(:healthy), do: gettext("healthy")
  defp status_text(:pending), do: gettext("applying")
  defp status_text(:nack), do: gettext("rejected")
  defp status_text(:starting), do: gettext("starting")
  defp status_text(:unhealthy), do: gettext("unhealthy")
  defp status_text(:draining), do: gettext("draining")
  defp status_text(:down), do: gettext("down")
  defp status_text(other), do: to_string(other)

  defp pill_tone(:ok), do: "bg-success/15 text-success"
  defp pill_tone(:info), do: "bg-info/15 text-info"
  defp pill_tone(:warning), do: "bg-warning/15 text-warning"
  defp pill_tone(:error), do: "bg-error/15 text-error"
  defp pill_tone(:primary), do: "bg-primary/15 text-primary"
  defp pill_tone(_), do: "bg-base-200 text-base-content/75"
end
