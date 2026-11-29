defmodule WanakaBff.LBTest do
  use ExUnit.Case, async: false

  alias WanakaBff.LB.{Backend, Client, HealthChecker, Pool}
  alias WanakaBff.Simulator

  setup do
    on_exit(fn ->
      Pool.unregister_service(:lb_test)
    end)

    :ok
  end

  test "RoundRobin rotates deterministically across healthy nodes" do
    {:ok, n1} = Simulator.start_node(id: "node-1", service: :lb_test, port: 0)
    {:ok, n2} = Simulator.start_node(id: "node-2", service: :lb_test, port: 0)
    {:ok, n3} = Simulator.start_node(id: "node-3", service: :lb_test, port: 0)

    on_exit(fn ->
      Simulator.stop_node(n1)
      Simulator.stop_node(n2)
      Simulator.stop_node(n3)
    end)

    :ok =
      Pool.register_service(:lb_test,
        start_health_checker: false,
        nodes: [
          %{id: n1.id, base_url: n1.base_url},
          %{id: n2.id, base_url: n2.base_url},
          %{id: n3.id, base_url: n3.base_url}
        ]
      )

    selected =
      for _ <- 1..6 do
        {:ok, %Backend{id: id}} = Pool.select_backend(:lb_test)
        id
      end

    assert selected == ["node-1", "node-2", "node-3", "node-1", "node-2", "node-3"]
  end

  test "retries idempotent GET on 503 failure and trips circuit breaker after threshold" do
    {:ok, n1} =
      Simulator.start_node(id: "node-1", service: :lb_test, port: 0, fail_requests: true)

    {:ok, n2} = Simulator.start_node(id: "node-2", service: :lb_test, port: 0)

    on_exit(fn ->
      Simulator.stop_node(n1)
      Simulator.stop_node(n2)
    end)

    :ok =
      Pool.register_service(:lb_test,
        start_health_checker: false,
        nodes: [
          %{id: n1.id, base_url: n1.base_url},
          %{id: n2.id, base_url: n2.base_url}
        ]
      )

    headers = [{"authorization", "Bearer test-jwt"}]

    # First GET hits node-1 (503) and retries onto node-2 (200)
    assert {:ok, %{status: 200, backend_id: "node-2"}} =
             Client.request(:lb_test, :get, "/profile", headers: headers)

    # After 2 failures (test.exs circuit_failure_threshold = 2), node-1 circuit opens
    assert {:ok, %{status: 200, backend_id: "node-2"}} =
             Client.request(:lb_test, :get, "/profile", headers: headers)

    assert {:ok, %{status: 200, backend_id: "node-2"}} =
             Client.request(:lb_test, :get, "/profile", headers: headers)

    backends = Map.new(Pool.list_backends(:lb_test), &{&1.id, &1})
    assert backends["node-1"].circuit == :open
    assert backends["node-1"].active_conns == 0
    assert backends["node-2"].circuit == :closed
    assert backends["node-2"].active_conns == 0

    # Recover node-1 and wait past test.exs circuit_cooldown_ms (200ms)
    Simulator.control_node(n1, %{fail_requests: false})
    Process.sleep(230)

    # Cooldown transitions node-1 to :half_open; successful probe closes it again
    results =
      for _ <- 1..2 do
        {:ok, resp} = Client.request(:lb_test, :get, "/profile", headers: headers)
        resp.backend_id
      end

    assert "node-1" in results
    recovered = Enum.find(Pool.list_backends(:lb_test), &(&1.id == "node-1"))
    assert recovered.circuit == :closed
  end

  test "returns the real upstream 503 when retries run out of sibling nodes" do
    {:ok, n1} =
      Simulator.start_node(id: "node-1", service: :lb_test, port: 0, fail_requests: true)

    on_exit(fn -> Simulator.stop_node(n1) end)

    :ok =
      Pool.register_service(:lb_test,
        start_health_checker: false,
        nodes: [%{id: n1.id, base_url: n1.base_url}]
      )

    assert {:ok, %{status: 503, backend_id: "node-1", body: body}} =
             Client.request(:lb_test, :get, "/profile",
               headers: [{"authorization", "Bearer test-jwt"}]
             )

    assert Jason.decode!(body)["error"] == "simulated_failure"
  end

  test "returns the last real response when a transport error precedes a 503" do
    {:ok, n2} =
      Simulator.start_node(id: "node-2", service: :lb_test, port: 0, fail_requests: true)

    on_exit(fn -> Simulator.stop_node(n2) end)

    # node-1 points at a closed port (connection refused); node-2 answers 503
    :ok =
      Pool.register_service(:lb_test,
        start_health_checker: false,
        nodes: [
          %{id: "node-1", base_url: "http://127.0.0.1:1"},
          %{id: n2.id, base_url: n2.base_url}
        ]
      )

    assert {:ok, %{status: 503, backend_id: "node-2"}} =
             Client.request(:lb_test, :get, "/profile",
               headers: [{"authorization", "Bearer test-jwt"}]
             )
  end

  test "non-idempotent POST does not retry on 503" do
    {:ok, n1} =
      Simulator.start_node(id: "node-1", service: :lb_test, port: 0, fail_requests: true)

    {:ok, n2} = Simulator.start_node(id: "node-2", service: :lb_test, port: 0)

    on_exit(fn ->
      Simulator.stop_node(n1)
      Simulator.stop_node(n2)
    end)

    :ok =
      Pool.register_service(:lb_test,
        start_health_checker: false,
        nodes: [
          %{id: n1.id, base_url: n1.base_url},
          %{id: n2.id, base_url: n2.base_url}
        ]
      )

    assert {:ok, %{status: 503, backend_id: "node-1"}} =
             Client.request(:lb_test, :post, "/orders",
               headers: [{"authorization", "Bearer test-jwt"}],
               body: "{}"
             )
  end

  test "active HealthChecker applies healthy and unhealthy hysteresis thresholds" do
    {:ok, n1} = Simulator.start_node(id: "node-1", service: :lb_test, port: 0, healthy: false)
    {:ok, n2} = Simulator.start_node(id: "node-2", service: :lb_test, port: 0, healthy: true)

    on_exit(fn ->
      Simulator.stop_node(n1)
      Simulator.stop_node(n2)
    end)

    :ok =
      Pool.register_service(:lb_test,
        start_health_checker: false,
        nodes: [
          %{id: n1.id, base_url: n1.base_url},
          %{id: n2.id, base_url: n2.base_url}
        ]
      )

    # 1st failed probe (unhealthy_threshold = 2) keeps node-1 healthy
    HealthChecker.run_probe_pass(:lb_test, 500)
    assert Enum.find(Pool.list_backends(:lb_test), &(&1.id == "node-1")).health == :healthy

    # 2nd failed probe marks node-1 unhealthy
    HealthChecker.run_probe_pass(:lb_test, 500)
    assert Enum.find(Pool.list_backends(:lb_test), &(&1.id == "node-1")).health == :unhealthy

    # Recover health endpoint: requires 2 consecutive passes (healthy_threshold = 2)
    Simulator.control_node(n1, %{healthy: true})
    HealthChecker.run_probe_pass(:lb_test, 500)
    assert Enum.find(Pool.list_backends(:lb_test), &(&1.id == "node-1")).health == :unhealthy

    HealthChecker.run_probe_pass(:lb_test, 500)
    assert Enum.find(Pool.list_backends(:lb_test), &(&1.id == "node-1")).health == :healthy
  end

  defp backend(id), do: Enum.find(Pool.list_backends(:lb_test), &(&1.id == id))

  defp eventually(fun, attempts \\ 50) do
    cond do
      fun.() -> true
      attempts == 0 -> flunk("condition not met in time")
      true -> Process.sleep(10) && eventually(fun, attempts - 1)
    end
  end

  test "half-open backend admits only one concurrent probe request" do
    {:ok, n1} =
      Simulator.start_node(id: "node-1", service: :lb_test, port: 0, fail_requests: true)

    {:ok, n2} = Simulator.start_node(id: "node-2", service: :lb_test, port: 0)

    on_exit(fn ->
      Simulator.stop_node(n1)
      Simulator.stop_node(n2)
    end)

    :ok =
      Pool.register_service(:lb_test,
        start_health_checker: false,
        nodes: [%{id: n1.id, base_url: n1.base_url}, %{id: n2.id, base_url: n2.base_url}]
      )

    # Trip node-1 (threshold 2), recover it, and let the 200ms cooldown elapse
    for _ <- 1..2, do: Pool.record_failure(:lb_test, "node-1", :boom)
    assert backend("node-1").circuit == :open
    Simulator.control_node(n1, %{fail_requests: false})
    Process.sleep(230)
    :ok = Pool.advance_expired_circuits(:lb_test)
    half_open = backend("node-1")
    assert half_open.circuit == :half_open

    # Hold the single probe permit: all traffic must go to node-2
    {:ok, probe_lease} = Pool.acquire(:lb_test, half_open)
    assert probe_lease.kind == :probe
    assert backend("node-1").probes_in_flight == 1
    assert {:error, :half_open_probe_in_flight} = Pool.acquire(:lb_test, half_open)

    headers = [{"authorization", "Bearer test-jwt"}]

    for _ <- 1..4 do
      assert {:ok, %{status: 200, backend_id: "node-2"}} =
               Client.request(:lb_test, :get, "/profile", headers: headers)
    end

    # Releasing the permit lets the next request probe (and close) node-1
    :ok = Pool.release(probe_lease)
    assert backend("node-1").probes_in_flight == 0

    results =
      for _ <- 1..2 do
        {:ok, resp} = Client.request(:lb_test, :get, "/profile", headers: headers)
        resp.backend_id
      end

    assert "node-1" in results
    assert backend("node-1").circuit == :closed
    assert backend("node-1").active_conns == 0
  end

  test "killed callers never leak active_conns" do
    {:ok, n1} = Simulator.start_node(id: "node-1", service: :lb_test, port: 0, delay_ms: 2_000)

    on_exit(fn -> Simulator.stop_node(n1) end)

    :ok =
      Pool.register_service(:lb_test,
        start_health_checker: false,
        nodes: [%{id: n1.id, base_url: n1.base_url}]
      )

    # Mimics Task.async_stream(on_timeout: :kill_task): `try ... after` never runs
    caller =
      spawn(fn ->
        Client.request(:lb_test, :get, "/profile", headers: [{"authorization", "Bearer t"}])
      end)

    eventually(fn -> backend("node-1").active_conns == 1 end)
    Process.exit(caller, :kill)

    eventually(fn -> backend("node-1").active_conns == 0 end)
    eventually(fn -> WanakaBff.LB.LeaseMonitor.count() == 0 end)
  end

  test "normally released leases are untracked and not double-released" do
    {:ok, n1} = Simulator.start_node(id: "node-1", service: :lb_test, port: 0)

    on_exit(fn -> Simulator.stop_node(n1) end)

    :ok =
      Pool.register_service(:lb_test,
        start_health_checker: false,
        nodes: [%{id: n1.id, base_url: n1.base_url}]
      )

    # Hold one lease in this process, then have a short-lived process acquire,
    # release and exit: its :DOWN must not decrement our still-active lease.
    {:ok, mine} = Pool.acquire(:lb_test, backend("node-1"))

    task =
      Task.async(fn ->
        {:ok, lease} = Pool.acquire(:lb_test, backend("node-1"))
        Pool.release(lease)
      end)

    Task.await(task)
    eventually(fn -> WanakaBff.LB.LeaseMonitor.count() == 1 end)
    assert backend("node-1").active_conns == 1

    :ok = Pool.release(mine)
    eventually(fn -> WanakaBff.LB.LeaseMonitor.count() == 0 end)
    assert backend("node-1").active_conns == 0
  end
end
