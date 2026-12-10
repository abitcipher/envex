defmodule Envex.AuthTest do
  # Changes application env: not async.
  use ExUnit.Case, async: false

  alias Envex.Auth
  alias Envex.Auth.User

  setup do
    prev = Application.get_env(:envex, Auth)
    on_exit(fn -> Application.put_env(:envex, Auth, prev || []) end)
    :ok
  end

  defp configure(hash, user \\ "admin"),
    do: Application.put_env(:envex, Auth, username: user, password_hash: hash)

  test "hash, then authenticate the .env admin" do
    hash = Auth.hash_password("correct horse battery", 100_000)
    assert hash =~ ~r/^pbkdf2-sha256:100000:[\w-]+:[\w-]+$/
    configure(hash)
    assert Auth.enabled?()

    assert {:ok, %User{name: "admin", role: :admin, source: :env}} =
             Auth.authenticate("admin", "correct horse battery")

    assert Auth.authenticate("admin", "wrong") == :error
    assert Auth.authenticate("root", "correct horse battery") == :error
    assert Auth.authenticate(nil, "x") == :error
  end

  test "no hash and no users: auth off, nothing authenticates" do
    configure(nil)
    refute Auth.enabled?()
    assert Auth.authenticate("admin", "") == :error
    assert Auth.can?(nil, :administer)
  end

  test "a garbage hash never authenticates" do
    configure("pbkdf2-sha256:5:x:y")
    assert Auth.authenticate("admin", "anything") == :error
  end

  test "sessions expire and end when the .env password changes" do
    configure(Auth.hash_password("first password!", 100_000))
    {:ok, user} = Auth.authenticate("admin", "first password!")
    session = Auth.session(user)
    assert {:ok, %User{id: "env:admin"}} = Auth.current_user(session)
    refute Auth.valid_session?(session, System.system_time(:second) + Auth.session_max_age_s())

    configure(Auth.hash_password("second password!", 100_000))
    refute Auth.valid_session?(session)
    refute Auth.valid_session?(%{})
    # Sessions from before users existed carry no user: signed out.
    refute Auth.valid_session?(%{"admin" => "x", "signed_in_at" => 1})
  end

  test "what each role may do" do
    user = fn role -> %User{id: "x", name: "x", role: role, source: :local, version: "v"} end
    configure(Auth.hash_password("first password!", 100_000))

    assert Auth.can?(user.(:viewer), :view)
    refute Auth.can?(user.(:viewer), :operate)
    assert Auth.can?(user.(:operator), :operate)
    refute Auth.can?(user.(:operator), :administer)
    assert Auth.can?(user.(:admin), :administer)
    # Auth on: no user, no rights.
    refute Auth.can?(nil, :view)
  end
end
