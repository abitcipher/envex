defmodule Envex.UsersTest do
  # Global user table and application env: not async.
  use EnvexWeb.ConnCase, async: false

  import Phoenix.LiveViewTest

  alias Envex.{Auth, SignIn, Users}

  @admin_pw "a long admin password"
  @pw "a long user password"

  setup do
    prev = Application.get_env(:envex, Auth)
    Application.put_env(:envex, Auth, username: "admin", password_hash: hash(@admin_pw))
    wipe()

    on_exit(fn ->
      # With the .env admin back first, so the last-admin rule allows it.
      Application.put_env(:envex, Auth, username: "admin", password_hash: hash(@admin_pw))
      wipe()
      Application.put_env(:envex, Auth, prev || [])
    end)

    :ok
  end

  defp wipe do
    for u <- Users.list() do
      # The last-admin rule is satisfied: the .env admin exists while wiping.
      :ok = Users.delete(u.id)
    end
  end

  # Hashing is slow on purpose: reuse one hash per password.
  defp hash(pw) do
    key = {__MODULE__, pw}

    :persistent_term.get(key, nil) ||
      tap(Auth.hash_password(pw, 100_000), &:persistent_term.put(key, &1))
  end

  defp client(conn),
    do:
      put_req_header(
        conn,
        "x-forwarded-for",
        "198.51.100.#{System.unique_integer([:positive]) |> rem(250)}"
      )

  defp sign_in(conn, user, pw) do
    conn
    |> client()
    |> post(~p"/login", %{"login" => %{"username" => user, "password" => pw}})
    |> recycle()
  end

  describe "the store" do
    test "create, authenticate, and the rules on names and passwords" do
      assert {:ok, %{username: "ana", role: :operator}} = Users.create("ana", "operator", @pw)

      assert {:ok, %Auth.User{name: "ana", role: :operator, source: :local}} =
               Auth.authenticate("ana", @pw)

      # Names are case-insensitive.
      assert {:ok, %Auth.User{name: "ana"}} = Auth.authenticate("ANA", @pw)
      assert Auth.authenticate("ana", "wrong password!!") == :error
      assert Auth.authenticate("nobody", @pw) == :error

      assert {:error, "A user with that name exists."} = Users.create("Ana", "viewer", @pw)

      assert {:error, "That name belongs to the built-in admin."} =
               Users.create("admin", "viewer", @pw)

      assert {:error, "Use at least 12 characters."} = Users.create("bo", "viewer", "short")
      assert {:error, "Unknown role."} = Users.create("bo", "root", @pw)
      assert {:error, _} = Users.create("bad name", "viewer", @pw)
      # Never the hash or epoch in listings.
      assert [%{username: "ana"} = meta] = Users.list()
      refute Map.has_key?(meta, :hash) or Map.has_key?(meta, :epoch)
    end

    test "a change to password, role or status ends that user's sessions and app cookie" do
      {:ok, %{id: id}} = Users.create("ana", "viewer", @pw)

      for change <- [
            fn -> Users.set_password(id, "another long password") end,
            fn -> Users.set_role(id, "operator") end,
            fn -> Users.set_disabled(id, true) end
          ] do
        :ok = Users.set_disabled(id, false)
        {:ok, user} = Auth.user("local:" <> id, Users.get(id).epoch)
        session = Auth.session(user)
        cookie = SignIn.token(user)
        assert Auth.valid_session?(session)
        assert {:ok, %Auth.User{name: "ana"}} = SignIn.verify(cookie)

        :ok = change.()
        refute Auth.valid_session?(session)
        assert SignIn.verify(cookie) == :error
      end

      assert Auth.authenticate("ana", "another long password") == :error, "disabled"
    end

    test "the last admin can't be removed unless the .env admin exists" do
      {:ok, %{id: id}} = Users.create("root", "admin", @pw)
      Application.put_env(:envex, Auth, password_hash: nil)
      assert Auth.enabled?(), "users alone turn sign-in on"

      assert {:error, "Keep at least one admin."} = Users.set_role(id, "viewer")
      assert {:error, "Keep at least one admin."} = Users.set_disabled(id, true)
      assert {:error, "Keep at least one admin."} = Users.delete(id)

      {:ok, _} = Users.create("second", "admin", @pw)
      assert :ok = Users.set_role(id, "viewer")
    end
  end

  describe "the console" do
    test "a user signs in, sees their name and role, and has no admin sections", %{conn: conn} do
      {:ok, _} = Users.create("vera", "viewer", @pw)
      conn = sign_in(conn, "vera", @pw)

      {:ok, view, html} = live(conn, ~p"/settings")
      assert html =~ "vera"
      assert has_element?(view, "#current-user", "Viewer")
      assert has_element?(view, "#own-password-form")
      refute has_element?(view, "#group-users")
      refute has_element?(view, "#group-tokens")

      assert render_hook(view, "create_user", %{"user" => %{"username" => "x"}}) =~
               "Only admins can do that."
    end

    test "an admin manages users; the changed user's pages close at once", %{conn: conn} do
      admin = sign_in(conn, "admin", @admin_pw)
      {:ok, view, _} = live(admin, ~p"/settings")
      assert has_element?(view, "#user-builtin")

      view
      |> form("#user-form", user: %{username: "olga", role: "operator", password: @pw})
      |> render_submit()

      assert [%{id: id, username: "olga", role: :operator}] = Users.list()
      assert has_element?(view, "#user-#{id}")

      # Olga has the console open...
      {:ok, olga_view, _} = live(sign_in(build_conn(), "olga", @pw), ~p"/")

      # ...when the admin disables her.
      render_click(view, "set_disabled", %{"id" => id, "disabled" => "true"})
      assert_redirect(olga_view, "/login")

      render_click(view, "set_disabled", %{"id" => id, "disabled" => "false"})
      view |> element("#user-#{id}-role") |> render_change(%{"user_id" => id, "role" => "viewer"})
      assert Users.get(id).role == :viewer

      render_click(view, "edit_password", %{"id" => id})

      assert view
             |> form("#user-#{id}-password", pw: %{id: id, password: "short"})
             |> render_submit() =~ "Use at least 12 characters."

      view
      |> form("#user-#{id}-password", pw: %{id: id, password: "a new long password"})
      |> render_submit()

      assert {:ok, _} = Auth.authenticate("olga", "a new long password")

      render_click(view, "delete_user", %{"id" => id})
      assert Users.list() == []
    end

    test "a user changes their own password and signs in again", %{conn: conn} do
      {:ok, _} = Users.create("pat", "operator", @pw)
      {:ok, view, _} = live(sign_in(conn, "pat", @pw), ~p"/settings")

      assert view
             |> form("#own-password-form", own: %{current: "wrong password!!", new: "x"})
             |> render_submit() =~ "The current password is wrong."

      assert {:error, {:redirect, %{to: "/login"}}} =
               view
               |> form("#own-password-form", own: %{current: @pw, new: "pat's new password"})
               |> render_submit()

      assert {:ok, _} = Auth.authenticate("pat", "pat's new password")
    end
  end
end
