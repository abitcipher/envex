defmodule Envex.Providers.KubernetesClusterTest do
  # Against a real cluster: ENVEX_TEST_KUBECONFIG=… mix test --only kind
  # (scripts/k8s-e2e.sh sets one up with kind and the example app).
  use ExUnit.Case, async: false

  alias Envex.{Store, Workload}

  @moduletag :kind
  @kubeconfig System.get_env("ENVEX_TEST_KUBECONFIG")

  defp kubectl(args),
    do: System.cmd("kubectl", ["--kubeconfig", @kubeconfig | args], stderr_to_stdout: true)

  defp k8s_workloads, do: Enum.filter(Store.list(), &(&1.provider == :kubernetes))

  defp eventually(fun, tries \\ 120) do
    if fun.() do
      :ok
    else
      if tries == 0,
        do: flunk("timed out"),
        else:
          (
            Process.sleep(250)
            eventually(fun, tries - 1)
          )
    end
  end

  setup do
    {_, 0} = kubectl(~w(apply -f ../deploy/kubernetes/example-whoami.yaml))
    {_, 0} = kubectl(~w(scale deploy/whoami --replicas=2))
    {_, 0} = kubectl(~w(rollout status deploy/whoami --timeout=120s))
    start_supervised!({Envex.Providers.Kubernetes, kubeconfig: @kubeconfig, watch_timeout_s: 5})
    on_exit(fn -> kubectl(~w(scale deploy/whoami --replicas=2)) end)
    :ok
  end

  test "lists, then follows scaling and Ingress changes through watches" do
    eventually(fn -> length(k8s_workloads()) == 2 end)

    [%Workload{} = w | _] = k8s_workloads()
    assert w.labels["edge.routes.whoami-0-0.host"] == "whoami.k8s.localhost"
    assert w.labels["edge.routes.whoami-0-0.port"] == "80"
    assert w.labels["edge.routes.whoami-0-0.headers.response.set.x-routed-by"] == "envex"
    assert %{"k8s" => ip} = w.networks
    assert ip =~ ~r/^\d+\.\d+\.\d+\.\d+$/

    # Survives the server ending watches (timeoutSeconds 5).
    Process.sleep(6_000)
    {_, 0} = kubectl(~w(scale deploy/whoami --replicas=3))
    eventually(fn -> Enum.count(k8s_workloads(), &(&1.health == :none)) == 3 end)

    {_, 0} = kubectl(~w(annotate ingress/whoami edge.timeout=20s --overwrite))

    eventually(fn ->
      Enum.all?(k8s_workloads(), &(&1.labels["edge.routes.whoami-0-0.timeout"] == "20s"))
    end)

    {_, 0} = kubectl(~w(annotate ingress/whoami edge.timeout-))

    {_, 0} =
      kubectl(~w(patch ingress/whoami --type=merge -p {"spec":{"ingressClassName":"other"}}))

    eventually(fn -> k8s_workloads() == [] end)

    {_, 0} =
      kubectl(~w(patch ingress/whoami --type=merge -p {"spec":{"ingressClassName":"envex"}}))

    eventually(fn -> k8s_workloads() != [] end)
  end

  @tag :tmp_dir
  test "TLS secrets become certificates, and the Ingress gets our address", %{tmp_dir: dir} do
    stop_supervised!(Envex.Providers.Kubernetes)

    start_supervised!(
      {Envex.Providers.Kubernetes,
       kubeconfig: @kubeconfig, secrets: true, certs_dir: dir, status_addresses: ["203.0.113.7"]}
    )

    key = X509.PrivateKey.new_ec(:secp256r1)

    cert =
      X509.Certificate.self_signed(key, "/CN=whoami.k8s.localhost",
        extensions: [
          subject_alt_name: X509.Certificate.Extension.subject_alt_name(["whoami.k8s.localhost"])
        ]
      )

    File.write!(Path.join(dir, "c.pem"), X509.Certificate.to_pem(cert))
    File.write!(Path.join(dir, "k.pem"), X509.PrivateKey.to_pem(key))
    kubectl(~w(delete secret whoami-tls --ignore-not-found))
    {_, 0} = kubectl(~w(create secret tls whoami-tls --cert #{dir}/c.pem --key #{dir}/k.pem))
    on_exit(fn -> kubectl(~w(delete secret whoami-tls --ignore-not-found)) end)

    tls = ~s({"spec":{"tls":[{"hosts":["whoami.k8s.localhost"],"secretName":"whoami-tls"}]}})
    {_, 0} = kubectl(["patch", "ingress/whoami", "--type=merge", "-p", tls])

    on_exit(fn ->
      kubectl(~w(patch ingress/whoami --type=json -p [{"op":"remove","path":"/spec/tls"}]))
    end)

    eventually(fn ->
      Map.has_key?(Envex.Providers.Kubernetes.certificates(), "whoami.k8s.localhost")
    end)

    c = Envex.Providers.Kubernetes.certificates()["whoami.k8s.localhost"]
    assert c.chain_path =~ "/.k8s/default/whoami-tls/"
    assert File.read!(c.chain_path) == X509.Certificate.to_pem(cert)

    eventually(fn ->
      Enum.all?(k8s_workloads(), &(&1.labels["edge.routes.whoami-0-0.tls"] == "true"))
    end)

    eventually(fn ->
      {out, 0} = kubectl(~w(get ingress whoami -o jsonpath={.status.loadBalancer.ingress[0].ip}))
      out == "203.0.113.7"
    end)
  end
end
