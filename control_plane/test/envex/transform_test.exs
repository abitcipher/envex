defmodule Envex.TransformTest do
  use ExUnit.Case, async: true

  alias Envex.Transform, as: T

  test "variables become Envoy commands; a literal % is escaped" do
    assert T.to_envoy("plain") == {:ok, "plain"}
    assert T.to_envoy("100%") == {:ok, "100%%"}
    assert T.to_envoy("{client_ip}") == {:ok, "%DOWNSTREAM_REMOTE_ADDRESS_WITHOUT_PORT%"}

    assert T.to_envoy("db={query:db} via {host}{path} ({method})") ==
             {:ok, "db=%QUERY_PARAM(db)% via %REQ(:AUTHORITY)%%REQ(:PATH)% (%REQ(:METHOD)%)"}

    assert T.to_envoy("user {header:X-Remote-User}") == {:ok, "user %REQ(X-Remote-User)%"}
    # A user can't smuggle an Envoy command in literal text.
    assert T.to_envoy("%DOWNSTREAM_REMOTE_ADDRESS%") == {:ok, "%%DOWNSTREAM_REMOTE_ADDRESS%%"}
  end

  test "unknown or malformed variables are refused" do
    assert {:error, "unknown variable {nope}" <> _} = T.to_envoy("{nope}")
    assert {:error, _} = T.to_envoy("{header:bad name}")
    assert {:error, _} = T.to_envoy("{query:a&b}")
  end

  test "from_envoy shows what was written" do
    for v <- [
          "100%",
          "{client_ip}",
          "db={query:db} via {host}{path}",
          "user {header:X-Remote-User}",
          "%DOWNSTREAM_REMOTE_ADDRESS%"
        ] do
      {:ok, envoy} = T.to_envoy(v)
      assert T.from_envoy(envoy) == v
    end
  end
end
