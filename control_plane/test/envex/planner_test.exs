defmodule Envex.PlannerTest do
  # Uses the application's Store (named ETS tables), so not async.
  use ExUnit.Case, async: false

  alias Envex.{Planner, Store, Workload}

  setup do
    Store.forget(:fake)
    test = self()

    planner =
      start_supervised!(
        {Planner,
         name: :test_planner,
         providers: [:fake],
         debounce_ms: 30,
         apply_fun: &send(test, {:applied, &1})},
        restart: :temporary
      )

    on_exit(fn -> Store.forget(:fake) end)
    %{planner: planner}
  end

  test "draining is urgent and marks the endpoint DRAINING", %{planner: planner} do
    Store.put(w("a", "10.0.0.1"))
    Store.mark_synced(:fake)
    assert_receive {:applied, %{generation: 1}}, 500

    Store.update(:fake, "a", &%{&1 | state: :draining}, :urgent)

    assert_receive {:applied,
                    %{
                      generation: 2,
                      services: [%{endpoints: [%{health: :ENDPOINT_HEALTH_DRAINING}]}]
                    }},
                   20

    assert %{generation: 2} = Planner.current(planner)
  end

  defp w(id, ip) do
    %Workload{
      provider: :fake,
      id: id,
      name: id,
      labels: %{"edge.enable" => "true", "edge.host" => "#{id}.test", "edge.port" => "80"},
      networks: %{"envex_edge" => ip}
    }
  end

  test "waits for the provider's first sync, then pushes once per real change", %{
    planner: planner
  } do
    Store.put(w("a", "10.0.0.1"))
    refute_receive {:applied, _}, 100
    assert %{waiting_for: [:fake], generation: 0} = Planner.current(planner)

    Store.mark_synced(:fake)
    assert_receive {:applied, %{generation: 1, services: [%{name: "a"}]}}, 500

    # A burst of changes → one push.
    Store.put(w("b", "10.0.0.2"))
    Store.put(w("c", "10.0.0.3"))
    assert_receive {:applied, %{generation: 2, services: services}}, 500
    assert length(services) == 3
    refute_receive {:applied, _}, 100

    # Re-reporting identical state is not a change.
    Store.replace_all(:fake, Store.list())
    Planner.recompile(planner)
    refute_receive {:applied, _}, 100

    # Removing a container is, and it skips the debounce.
    Store.delete(:fake, "c")
    assert_receive {:applied, %{generation: 3, services: [_, _]}}, 20
    assert %{generation: 3, fingerprint: fp} = Planner.current(planner)
    assert is_binary(fp)
  end
end
