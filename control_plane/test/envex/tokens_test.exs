defmodule Envex.TokensTest do
  use ExUnit.Case, async: false

  alias Envex.Tokens

  test "create, verify, revoke" do
    {:ok, token, meta} = Tokens.create("  ci deploy ")
    assert meta.name == "ci deploy"
    assert token =~ ~r/^envex_[A-Za-z0-9-]{8}_[A-Za-z0-9_-]{43}$/
    assert {:ok, %{id: id}} = Tokens.verify(token)
    assert Enum.any?(Tokens.list(), &(&1.id == id))

    assert Tokens.verify(token <> "x") == :error
    assert Tokens.verify("envex_#{id}_wrong") == :error
    assert Tokens.verify("Bearer #{token}") == :error

    assert Tokens.revoke(id) == :ok
    assert Tokens.verify(token) == :error
    assert Tokens.revoke(id) == {:error, :not_found}
  end

  test "names are required and bounded" do
    assert {:error, _} = Tokens.create("   ")
    assert {:error, _} = Tokens.create(String.duplicate("a", 61))
    assert {:error, _} = Tokens.create(nil)
  end

  @tag :tmp_dir
  test "survives a restart; the file holds hashes only, mode 0600", %{tmp_dir: dir} do
    file = Path.join(dir, "tokens.json")
    :ok = Supervisor.terminate_child(Envex.Supervisor, Envex.Tokens)
    on_exit(fn -> Supervisor.restart_child(Envex.Supervisor, Envex.Tokens) end)

    pid = start_supervised!({Envex.Tokens, file: file})
    {:ok, token, _} = Tokens.create("monitor")
    "envex_" <> rest = token
    [_id, secret] = String.split(rest, "_", parts: 2)

    contents = File.read!(file)
    refute contents =~ secret
    assert Bitwise.band(File.stat!(file).mode, 0o777) == 0o600

    ref = Process.monitor(pid)
    stop_supervised!(Envex.Tokens)
    assert_receive {:DOWN, ^ref, :process, ^pid, _}
    start_supervised!({Envex.Tokens, file: file})
    _ = :sys.get_state(Envex.Tokens)
    assert {:ok, %{name: "monitor"}} = Tokens.verify(token)

    # "last used" is pending (flushed once a minute) but survives a shutdown.
    _ = :sys.get_state(Envex.Tokens)
    stop_supervised!(Envex.Tokens)
    start_supervised!({Envex.Tokens, file: file})
    _ = :sys.get_state(Envex.Tokens)
    assert [%{name: "monitor", last_used_at: %DateTime{}}] = Tokens.list()
  end
end
