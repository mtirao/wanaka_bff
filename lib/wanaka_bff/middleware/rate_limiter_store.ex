defmodule WanakaBff.Middleware.RateLimiter.Store do
  @moduledoc """
  GenServer owning the ETS token-bucket table for `WanakaBff.Middleware.RateLimiter`.
  """

  use GenServer

  @table :wanaka_rate_limits

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Checks and consumes 1 token from `key`'s bucket.
  """
  @spec check_and_consume(term(), pos_integer(), number()) ::
          {:allow, non_neg_integer(), non_neg_integer()}
          | {:deny, pos_integer(), non_neg_integer()}
  def check_and_consume(key, capacity, refill_per_sec) do
    GenServer.call(__MODULE__, {:consume, key, capacity, refill_per_sec})
  end

  @doc """
  Clears all rate-limit buckets (used in tests).
  """
  @spec reset() :: :ok
  def reset do
    GenServer.call(__MODULE__, :reset)
  end

  @doc """
  Returns the number of tracked client buckets.
  """
  @spec bucket_count() :: non_neg_integer()
  def bucket_count do
    if :ets.whereis(@table) == :undefined, do: 0, else: :ets.info(@table, :size)
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :protected])
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_call({:consume, key, capacity, refill_per_sec}, _from, state) do
    now_ms = System.monotonic_time(:millisecond)

    {tokens, last_ms} =
      case :ets.lookup(@table, key) do
        [{^key, t, l}] -> {t, l}
        [] -> {capacity * 1.0, now_ms}
      end

    elapsed_sec = max((now_ms - last_ms) / 1000.0, 0.0)
    refilled = min(capacity * 1.0, tokens + elapsed_sec * refill_per_sec)

    if refilled >= 1.0 do
      next_tokens = refilled - 1.0
      :ets.insert(@table, {key, next_tokens, now_ms})
      reset_sec = ceil_positive((capacity - next_tokens) / max(refill_per_sec, 0.001))
      {:reply, {:allow, trunc(Float.floor(next_tokens)), reset_sec}, state}
    else
      :ets.insert(@table, {key, refilled, now_ms})
      needed = 1.0 - refilled
      retry_after = max(1, ceil_positive(needed / max(refill_per_sec, 0.001)))
      reset_sec = ceil_positive((capacity - refilled) / max(refill_per_sec, 0.001))
      {:reply, {:deny, retry_after, reset_sec}, state}
    end
  end

  def handle_call(:reset, _from, state) do
    :ets.delete_all_objects(@table)
    {:reply, :ok, state}
  end

  @impl true
  def handle_info(:sweep, state) do
    now_ms = System.monotonic_time(:millisecond)
    stale_cutoff = now_ms - 600_000

    @table
    |> :ets.tab2list()
    |> Enum.each(fn {key, _tokens, last_ms} ->
      if last_ms < stale_cutoff, do: :ets.delete(@table, key)
    end)

    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep do
    interval =
      :wanaka_bff
      |> Application.get_env(:rate_limiter, [])
      |> Keyword.get(:sweep_interval_ms, 60_000)

    Process.send_after(self(), :sweep, interval)
  end

  defp ceil_positive(val) when val <= 0, do: 0
  defp ceil_positive(val), do: trunc(Float.ceil(val))
end
