defmodule WanakaBff.LB.HealthChecker do
  @moduledoc """
  Periodic active health-checker GenServer for a single logical microservice.

  Probes every backend node's `health_path` concurrently and reports outcomes to
  `WanakaBff.LB.Pool` (which applies hysteresis and circuit cooldown transitions).
  """

  use GenServer

  alias WanakaBff.LB.Pool

  defstruct [:service, :interval_ms, :timeout_ms, :timer_ref]

  def start_link(opts) do
    service = Keyword.fetch!(opts, :service)
    GenServer.start_link(__MODULE__, opts, name: via(service))
  end

  @doc """
  Triggers an immediate synchronous health check pass for `service`.
  """
  @spec check_now(atom()) :: :ok
  def check_now(service) do
    GenServer.call(via(service), :check_now)
  end

  @doc """
  Executes a single health-probe pass for `service` without needing a running GenServer.
  """
  @spec run_probe_pass(atom(), pos_integer()) :: :ok
  def run_probe_pass(service, timeout_ms \\ 1_500) do
    case Pool.get_service(service) do
      {:ok, %{health_path: health_path}} ->
        backends = Pool.list_backends(service)

        backends
        |> Task.async_stream(
          fn backend -> probe_backend(backend, health_path, timeout_ms) end,
          max_concurrency: max(length(backends), 1),
          timeout: timeout_ms + 500,
          on_timeout: :kill_task
        )
        |> Enum.each(fn
          {:ok, {id, result, latency_ms}} ->
            Pool.record_health_probe(service, id, result, latency_ms)

          {:exit, _reason} ->
            :ok
        end)

      {:error, :unknown_service} ->
        :ok
    end
  end

  defp via(service), do: {:global, {__MODULE__, service}}

  @impl true
  def init(opts) do
    service = Keyword.fetch!(opts, :service)
    interval_ms = Keyword.get(opts, :interval_ms, 5_000)
    timeout_ms = Keyword.get(opts, :timeout_ms, 1_500)

    state = %__MODULE__{
      service: service,
      interval_ms: interval_ms,
      timeout_ms: timeout_ms
    }

    {:ok, schedule_next(state)}
  end

  @impl true
  def handle_call(:check_now, _from, state) do
    run_probe_pass(state.service, state.timeout_ms)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:check, state) do
    run_probe_pass(state.service, state.timeout_ms)
    {:noreply, schedule_next(state)}
  end

  defp schedule_next(state) do
    if state.timer_ref, do: Process.cancel_timer(state.timer_ref)
    ref = Process.send_after(self(), :check, state.interval_ms)
    %{state | timer_ref: ref}
  end

  defp probe_backend(backend, health_path, timeout_ms) do
    url = backend.base_url <> health_path
    started = System.monotonic_time(:microsecond)

    result =
      :get
      |> Finch.build(url)
      |> Finch.request(WanakaBff.Finch, receive_timeout: timeout_ms)
      |> case do
        {:ok, %Finch.Response{status: status}} when status in 200..299 ->
          :ok

        {:ok, %Finch.Response{status: status}} ->
          {:error, {:unexpected_status, status}}

        {:error, reason} ->
          {:error, reason}
      end

    latency_ms = (System.monotonic_time(:microsecond) - started) / 1000.0
    {backend.id, result, latency_ms}
  end
end
