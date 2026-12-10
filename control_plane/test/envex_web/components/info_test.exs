defmodule EnvexWeb.InfoTest do
  use ExUnit.Case, async: true

  import Phoenix.LiveViewTest

  alias EnvexWeb.ConsoleComponents

  test "the text is the icon's description, behind a named button" do
    html =
      render_component(&ConsoleComponents.info/1, text: "What this page does.", label: "Routes")

    doc = LazyHTML.from_fragment(html)

    [button] = doc |> LazyHTML.query("button[data-info-toggle]") |> Enum.to_list()
    assert LazyHTML.attribute(button, "aria-label") == ["About Routes"]
    [tip_id] = LazyHTML.attribute(button, "aria-describedby")

    [tip] = doc |> LazyHTML.query("##{tip_id}[role=tooltip]") |> Enum.to_list()
    assert LazyHTML.text(tip) =~ "What this page does."
  end
end
