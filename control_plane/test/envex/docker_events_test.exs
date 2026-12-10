defmodule Envex.Providers.Docker.EventsTest do
  use ExUnit.Case, async: true

  alias Envex.Providers.Docker.Events

  defp ev(type, action, attrs \\ %{}),
    do: %{"Type" => type, "Action" => action, "Actor" => %{"ID" => "abc", "Attributes" => attrs}}

  test "splits newline-delimited JSON and keeps the partial tail" do
    assert {[%{"a" => 1}, %{"b" => 2}], ~s({"c":)} = Events.split(~s({"a":1}\n{"b":2}\n{"c":))
    assert {[], ""} = Events.split("")
  end

  test "classifies container lifecycle" do
    assert Events.classify(ev("container", "start")) == {:refresh, "abc"}
    assert Events.classify(ev("container", "health_status: healthy")) == {:refresh, "abc"}
    assert Events.classify(ev("container", "kill", %{"signal" => "15"})) == {:drain, "abc"}
    assert Events.classify(ev("container", "kill", %{"signal" => "1"})) == :ignore
    assert Events.classify(ev("container", "die")) == {:remove, "abc"}
    assert Events.classify(ev("container", "exec_start: sh")) == :ignore
  end

  test "network connect/disconnect refreshes the container" do
    assert Events.classify(ev("network", "connect", %{"container" => "c1"})) == {:refresh, "c1"}
    assert Events.classify(ev("network", "create")) == :ignore
  end
end
