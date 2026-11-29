defmodule WanakaBff.LB.Pool do
  @moduledoc """
  Manages service registrations, backend state in ETS, atomic connection counters,
  circuit-breaker transitions, and pluggable strategy selection.

  Hot-path reads (`list_backends/1`, `select_backend/2`) and connection counters
  run directly against ETS without blocking the GenServer. State transitions
  (health probes, circuit trips, registrations) are serialized here to prevent races.
  """

  use GenServer

  alias WanakaBff.LB.{Backend, CircuitBreaker, LeaseMonitor}
  alias WanakaBff.LB.Strategy.RoundRobin

  @backends_table :wanaka_lb_backends
  @counters_table :wanaka_lb_counters
  @services_table :wanaka_lb_services

  # --- Client API ---

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Registers (or replaces) a service and its backend nodes in the pool.
  """
  @spec register_service(atom(), keyword()) :: :ok
  def register_service(service, opts) when is_atom(service) and is_list(opts) do
    GenServer.call(__MODULE__, {:register_service, service, opts})
  end

  @doc """
  Removes a service and its backends from the pool and stops any health checker.
  """
  @spec unregister_service(atom()) :: :ok
  def unregister_service(service) when is_atom(service) do
    GenServer.call(__MODULE__, {:unregister_service, service})
  end

  @doc """
  Returns all registered service configurations.
  """
  @spec list_services() :: [{atom(), map()}]
  def list_services do
    :ets.tab2list(@services_table)
  end

  @doc """
  Returns metadata for a single registered service.
  """
  @spec get_service(atom()) :: {:ok, map()} | {:error, :unknown_service}
  def get_service(service) when is_atom(service) do
    case :ets.lookup(@services_table, service) do
      [{^service, meta}] -> {:ok, meta}
      [] -> {:error, :unknown_service}
    end
  end

  @doc """
  Returns all backends for a service, hydrated with live atomic counters.
  """
  @spec list_backends(atom()) :: [Backend.t()]
  def list_backends(service) when is_atom(service) do
    @backends_table
    |> :ets.match_object({{service, :_}, :_})
    |> Enum.map(fn {_key, backend} -> hydrate_counters(backend) end)
    |> Enum.sort_by(& &1.id)
  end

  @doc """
  Selects an eligible backend using the service's configured strategy.
  """
  @spec select_backend(atom(), [String.t()]) ::
          {:ok, Backend.t()} | {:error, :unknown_service | :no_healthy_backends}
  def select_backend(service, exclude_ids \\ []) when is_atom(service) do
    case get_service(service) do
      {:error, :unknown_service} ->
        {:error, :unknown_service}

      {:ok, %{strategy: strategy}} ->
        maybe_advance_expired_circuits(service)

        eligible =
          service
          |> list_backends()
          |> Enum.filter(fn b -> Backend.eligible?(b) and b.id not in exclude_ids end)

        strategy.select(service, eligible)
    end
  end

  @typedoc """
  A connection lease returned by `acquire/2` and handed back to `release/1`.
  `kind` is `:probe` when the lease also holds a half-open probe permit.
  """
  @type lease :: %{ref: reference(), service: atom(), id: String.t(), kind: :normal | :probe}

  @doc """
  Leases a connection slot on `backend`, atomically incrementing `active_conns`
  and `total_requests`.

  When the backend's circuit is `:half_open`, at most `:half_open_max_probes`
  (default 1) concurrent requests may be in flight; further callers get
  `{:error, :half_open_probe_in_flight}` and should pick another node.

  The lease is tracked by `WanakaBff.LB.LeaseMonitor`, so its counters are
  released even if the calling process is killed before calling `release/1`.
  """
  @spec acquire(atom(), Backend.t()) :: {:ok, lease()} | {:error, :half_open_probe_in_flight}
  def acquire(service, %Backend{id: id, circuit: :half_open}) do
    key = {service, id}
    max_probes = lb_opt(:half_open_max_probes, 1)

    if :ets.update_counter(@counters_table, key, {5, 1}, counter_default(key)) <= max_probes do
      {:ok, start_lease(service, id, :probe)}
    else
      :ets.update_counter(@counters_table, key, {5, -1, 0, 0}, counter_default(key))
      {:error, :half_open_probe_in_flight}
    end
  end

  def acquire(service, %Backend{id: id}) do
    {:ok, start_lease(service, id, :normal)}
  end

  @doc """
  Releases a lease obtained from `acquire/2`.
  """
  @spec release(lease()) :: :ok
  def release(lease) do
    LeaseMonitor.untrack(lease)
    release_counters(lease)
  end

  @doc false
  # Decrements a lease's counters (clamped at 0). Called by `release/1`, and by
  # `LeaseMonitor` when a lease holder dies without releasing.
  @spec release_counters(lease()) :: :ok
  def release_counters(%{service: service, id: id, kind: kind}) do
    key = {service, id}

    ops =
      case kind do
        :probe -> [{2, -1, 0, 0}, {5, -1, 0, 0}]
        :normal -> [{2, -1, 0, 0}]
      end

    :ets.update_counter(@counters_table, key, ops, counter_default(key))
    :ok
  rescue
    # Counter table gone (Pool restarting): nothing left to release.
    ArgumentError -> :ok
  end

  defp start_lease(service, id, kind) do
    key = {service, id}
    :ets.update_counter(@counters_table, key, [{2, 1}, {3, 1}], counter_default(key))
    lease = %{ref: make_ref(), service: service, id: id, kind: kind}
    LeaseMonitor.track(lease)
    lease
  end

  @doc """
  Records a successful request against a backend.
  """
  @spec record_success(atom(), String.t(), number()) :: :ok
  def record_success(service, id, latency_ms) do
    GenServer.call(__MODULE__, {:record_success, service, id, latency_ms})
  end

  @doc """
  Records a failed request against a backend and updates circuit-breaker state.
  """
  @spec record_failure(atom(), String.t(), term(), number() | nil) :: :ok
  def record_failure(service, id, reason, latency_ms \\ nil) do
    key = {service, id}
    :ets.update_counter(@counters_table, key, {4, 1}, counter_default(key))
    GenServer.call(__MODULE__, {:record_failure, service, id, reason, latency_ms})
  end

  @doc """
  Applies an active health check result with hysteresis thresholds.
  """
  @spec record_health_probe(atom(), String.t(), :ok | {:error, term()}, number() | nil) :: :ok
  def record_health_probe(service, id, result, latency_ms \\ nil) do
    GenServer.call(__MODULE__, {:record_health_probe, service, id, result, latency_ms})
  end

  @doc """
  Transitions any `:open` circuits for `service` whose cooldown elapsed to `:half_open`.
  """
  @spec advance_expired_circuits(atom()) :: :ok
  def advance_expired_circuits(service) do
    GenServer.call(__MODULE__, {:advance_expired_circuits, service})
  end

  @doc """
  Returns a JSON-serializable snapshot of all services and backend states.
  """
  @spec status_snapshot() :: map()
  def status_snapshot do
    services =
      list_services()
      |> Enum.sort_by(fn {name, _} -> to_string(name) end)
      |> Enum.map(fn {service, meta} ->
        backends = service |> list_backends() |> Enum.map(&Backend.to_map/1)

        {to_string(service),
         %{
           strategy: inspect(meta.strategy),
           health_path: meta.health_path,
           healthy_count: Enum.count(backends, &(&1.health == :healthy and &1.circuit != :open)),
           total_count: length(backends),
           backends: backends
         }}
      end)
      |> Map.new()

    %{services: services}
  end

  # --- Server Callbacks ---

  @impl true
  def init(_opts) do
    :ets.new(@backends_table, [:named_table, :set, :protected, read_concurrency: true])

    :ets.new(@counters_table, [
      :named_table,
      :set,
      :public,
      read_concurrency: true,
      write_concurrency: true
    ])

    :ets.new(@services_table, [:named_table, :set, :protected, read_concurrency: true])
    RoundRobin.init_table()

    # Defer booting configured services/health checkers until after supervision tree starts
    send(self(), :bootstrap_configured_services)

    {:ok, %{health_checkers: %{}}}
  end

  @impl true
  def handle_info(:bootstrap_configured_services, state) do
    services = Application.get_env(:wanaka_bff, :services, [])

    next_state =
      Enum.reduce(services, state, fn {service, opts}, acc ->
        {_, acc} = do_register_service(service, opts, acc)
        acc
      end)

    {:noreply, next_state}
  end

  @impl true
  def handle_call({:register_service, service, opts}, _from, state) do
    {:ok, next_state} = do_register_service(service, opts, state)
    {:reply, :ok, next_state}
  end

  def handle_call({:unregister_service, service}, _from, state) do
    state = stop_health_checker(service, state)
    :ets.delete(@services_table, service)
    :ets.match_delete(@backends_table, {{service, :_}, :_})
    :ets.match_delete(@counters_table, {{service, :_}, :_, :_, :_, :_})
    RoundRobin.reset(service)
    {:reply, :ok, state}
  end

  def handle_call({:record_success, service, id, latency_ms}, _from, state) do
    alpha = lb_opt(:ewma_alpha, 0.3)

    update_backend(service, id, fn backend ->
      CircuitBreaker.on_success(backend, latency_ms, alpha)
    end)

    {:reply, :ok, state}
  end

  def handle_call({:record_failure, service, id, reason, latency_ms}, _from, state) do
    threshold = lb_opt(:circuit_failure_threshold, 3)
    alpha = lb_opt(:ewma_alpha, 0.3)
    now_ms = System.monotonic_time(:millisecond)

    update_backend(service, id, fn backend ->
      CircuitBreaker.on_failure(backend, reason, latency_ms, threshold, now_ms, alpha)
    end)

    {:reply, :ok, state}
  end

  def handle_call({:record_health_probe, service, id, result, latency_ms}, _from, state) do
    healthy_threshold = lb_opt(:healthy_threshold, 2)
    unhealthy_threshold = lb_opt(:unhealthy_threshold, 2)
    cooldown_ms = lb_opt(:circuit_cooldown_ms, 10_000)
    now_ms = System.monotonic_time(:millisecond)

    update_backend(service, id, fn backend ->
      backend =
        apply_probe(backend, result, latency_ms, healthy_threshold, unhealthy_threshold, now_ms)

      CircuitBreaker.maybe_half_open(backend, cooldown_ms, now_ms)
    end)

    {:reply, :ok, state}
  end

  def handle_call({:advance_expired_circuits, service}, _from, state) do
    cooldown_ms = lb_opt(:circuit_cooldown_ms, 10_000)
    now_ms = System.monotonic_time(:millisecond)

    @backends_table
    |> :ets.match_object({{service, :_}, :_})
    |> Enum.each(fn {key, backend} ->
      updated = CircuitBreaker.maybe_half_open(backend, cooldown_ms, now_ms)
      if updated != backend, do: :ets.insert(@backends_table, {key, updated})
    end)

    {:reply, :ok, state}
  end

  # --- Private Helpers ---

  defp do_register_service(service, opts, state) do
    state = stop_health_checker(service, state)
    :ets.match_delete(@backends_table, {{service, :_}, :_})
    :ets.match_delete(@counters_table, {{service, :_}, :_, :_, :_, :_})
    RoundRobin.reset(service)

    strategy = Keyword.get(opts, :strategy, lb_opt(:default_strategy, RoundRobin))
    health_path = Keyword.get(opts, :health_path, "/health")
    nodes = Keyword.get(opts, :nodes, [])
    start_hc? = Keyword.get(opts, :start_health_checker, true)
    cache = normalize_cache_opts(Keyword.get(opts, :cache))

    :ets.insert(
      @services_table,
      {service, %{strategy: strategy, health_path: health_path, cache: cache}}
    )

    Enum.each(nodes, fn node ->
      id = Map.fetch!(node, :id)
      base_url = String.trim_trailing(Map.fetch!(node, :base_url), "/")
      weight = Map.get(node, :weight, 1)

      backend = %Backend{
        service: service,
        id: id,
        base_url: base_url,
        weight: weight
      }

      :ets.insert(@backends_table, {{service, id}, backend})
      :ets.insert(@counters_table, {{service, id}, 0, 0, 0, 0})
    end)

    state =
      if start_hc? do
        start_health_checker(service, opts, state)
      else
        state
      end

    {:ok, state}
  end

  defp start_health_checker(service, opts, state) do
    hc_sup = WanakaBff.LB.HealthCheckerSupervisor

    if Process.whereis(hc_sup) do
      hc_opts =
        [
          service: service,
          interval_ms:
            Keyword.get(opts, :health_check_interval_ms, lb_opt(:health_check_interval_ms, 5_000)),
          timeout_ms:
            Keyword.get(opts, :health_check_timeout_ms, lb_opt(:health_check_timeout_ms, 1_500))
        ]

      spec = %{
        id: {WanakaBff.LB.HealthChecker, service},
        start: {WanakaBff.LB.HealthChecker, :start_link, [hc_opts]},
        restart: :transient
      }

      case DynamicSupervisor.start_child(hc_sup, spec) do
        {:ok, pid} ->
          %{state | health_checkers: Map.put(state.health_checkers, service, pid)}

        {:error, {:already_started, pid}} ->
          %{state | health_checkers: Map.put(state.health_checkers, service, pid)}

        _ ->
          state
      end
    else
      state
    end
  end

  defp stop_health_checker(service, state) do
    case Map.pop(state.health_checkers, service) do
      {nil, next_map} ->
        %{state | health_checkers: next_map}

      {pid, next_map} ->
        if Process.alive?(pid) and Process.whereis(WanakaBff.LB.HealthCheckerSupervisor) do
          _ = DynamicSupervisor.terminate_child(WanakaBff.LB.HealthCheckerSupervisor, pid)
        end

        %{state | health_checkers: next_map}
    end
  end

  defp maybe_advance_expired_circuits(service) do
    cooldown_ms = lb_opt(:circuit_cooldown_ms, 10_000)
    now_ms = System.monotonic_time(:millisecond)

    needs_advance? =
      @backends_table
      |> :ets.match_object({{service, :_}, :_})
      |> Enum.any?(fn {_key, b} ->
        b.circuit == :open and is_integer(b.opened_at_ms) and
          now_ms - b.opened_at_ms >= cooldown_ms
      end)

    if needs_advance?, do: advance_expired_circuits(service)
  end

  defp update_backend(service, id, fun) do
    key = {service, id}

    case :ets.lookup(@backends_table, key) do
      [{^key, backend}] ->
        updated = fun.(backend)
        :ets.insert(@backends_table, {key, updated})
        :ok

      [] ->
        :ok
    end
  end

  defp apply_probe(
         %Backend{} = backend,
         :ok,
         _latency_ms,
         healthy_threshold,
         _unhealthy_threshold,
         now_ms
       ) do
    next_successes = backend.consecutive_successes + 1

    next_health =
      if backend.health == :unhealthy and next_successes >= healthy_threshold do
        :healthy
      else
        backend.health
      end

    %Backend{
      backend
      | health: next_health,
        consecutive_successes: next_successes,
        consecutive_failures: 0,
        last_checked_at_ms: now_ms,
        last_error: nil
    }
  end

  defp apply_probe(
         %Backend{} = backend,
         {:error, reason},
         _latency_ms,
         _healthy_threshold,
         unhealthy_threshold,
         now_ms
       ) do
    next_failures = backend.consecutive_failures + 1

    next_health =
      if backend.health == :healthy and next_failures >= unhealthy_threshold do
        :unhealthy
      else
        backend.health
      end

    %Backend{
      backend
      | health: next_health,
        consecutive_failures: next_failures,
        consecutive_successes: 0,
        last_checked_at_ms: now_ms,
        last_error: reason
    }
  end

  # Counter rows: {key, active_conns, total_requests, total_errors, half_open_probes}
  defp counter_default(key), do: {key, 0, 0, 0, 0}

  defp hydrate_counters(%Backend{service: service, id: id} = backend) do
    case :ets.lookup(@counters_table, {service, id}) do
      [{{^service, ^id}, active, total_req, total_err, probes}] ->
        %Backend{
          backend
          | active_conns: active,
            total_requests: total_req,
            total_errors: total_err,
            probes_in_flight: probes
        }

      [] ->
        backend
    end
  end

  # Opt-in response caching for proxied GETs: `cache: [ttl_ms: 5_000, scope: :user | :public]`.
  defp normalize_cache_opts(nil), do: nil

  defp normalize_cache_opts(opts) when is_list(opts) do
    scope = Keyword.get(opts, :scope, :user)

    unless scope in [:user, :public] do
      raise ArgumentError, "service cache :scope must be :user or :public, got: #{inspect(scope)}"
    end

    %{ttl_ms: Keyword.get(opts, :ttl_ms), scope: scope}
  end

  defp lb_opt(key, default) do
    :wanaka_bff
    |> Application.get_env(:lb, [])
    |> Keyword.get(key, default)
  end
end
