defmodule WanakaBff.Cache.Store do
  @moduledoc """
  ETS-backed TTL response cache for BFF endpoints.

  Tracks hit/miss statistics atomically, coalesces concurrent misses for the same
  key (in-flight deduplication) and periodically prunes expired entries.

  Keys are arbitrary terms; `user_key/3` and `public_key/2` build the standard
  user-scoped (`{:user, user_id, path, query}`) and shared (`{:public, path, query}`)
  keys used by the router.
  """

  use GenServer

  @table :wanaka_cache
  @stats_table :wanaka_cache_stats
  @stats [:hits, :misses, :coalesced]

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Fetches a cached entry by `key`, or computes and caches it on a miss.

  `loader` should return `{:ok, value}` to cache the result, or `{:error, reason}`
  to bypass caching.

  Concurrent misses for the same key are coalesced: the first caller runs
  `loader` while the others wait for its result instead of hitting upstream
  services themselves. Coalesced callers receive `{:miss, value}` (or the
  leader's `{:error, reason}`). If the leader crashes, waiters retry and one of
  them takes over. Hits never touch the GenServer.
  """
  @spec fetch(term(), pos_integer() | nil, (-> {:ok, term()} | {:error, term()})) ::
          {:hit, term()} | {:miss, term()} | {:error, term()}
  def fetch(key, ttl_ms \\ nil, loader) when is_function(loader, 0) do
    case get(key) do
      {:ok, value} ->
        increment_stat(:hits)
        {:hit, value}

      :miss ->
        fetch_coalesced(key, ttl_ms, loader)
    end
  end

  defp fetch_coalesced(key, ttl_ms, loader) do
    case join(key) do
      :lead ->
        increment_stat(:misses)
        run_as_leader(key, ttl_ms, loader)

      {:cached, value} ->
        increment_stat(:hits)
        {:hit, value}

      {:done, result} ->
        increment_stat(:coalesced)
        result

      :retry ->
        fetch(key, ttl_ms, loader)

      :unavailable ->
        # Coordinator unreachable or the wait timed out: compute directly.
        increment_stat(:misses)
        run_loader(key, ttl_ms, loader)
    end
  end

  defp join(key) do
    GenServer.call(__MODULE__, {:join, key, self()}, cache_opt(:inflight_timeout_ms, 30_000))
  catch
    :exit, _ -> :unavailable
  end

  defp run_as_leader(key, ttl_ms, loader) do
    result =
      try do
        run_loader(key, ttl_ms, loader)
      catch
        kind, reason ->
          GenServer.cast(__MODULE__, {:complete, key, self(), :retry})
          :erlang.raise(kind, reason, __STACKTRACE__)
      end

    GenServer.cast(__MODULE__, {:complete, key, self(), {:done, result}})
    result
  end

  defp run_loader(key, ttl_ms, loader) do
    case loader.() do
      {:ok, value} ->
        put(key, value, ttl_ms)
        {:miss, value}

      {:error, _} = err ->
        err
    end
  end

  @doc """
  Builds a user-scoped cache key for a BFF request.
  """
  @spec user_key(term(), String.t(), String.t() | nil) :: {:user, term(), String.t(), String.t()}
  def user_key(user_id, path, query \\ ""), do: {:user, user_id, path, query || ""}

  @doc """
  Builds a cache key shared by all users for a BFF request.
  """
  @spec public_key(String.t(), String.t() | nil) :: {:public, String.t(), String.t()}
  def public_key(path, query \\ ""), do: {:public, path, query || ""}

  @doc """
  Removes every user-scoped and public entry whose request path satisfies
  `path_matches?` (e.g. all cached GETs of a service after a write to it).
  Returns the number of entries removed.
  """
  @spec invalidate_paths((String.t() -> boolean())) :: non_neg_integer()
  def invalidate_paths(path_matches?) when is_function(path_matches?, 1) do
    :ets.foldl(
      fn
        {{:user, _uid, path, _q} = key, _v, _exp}, acc when is_binary(path) ->
          if path_matches?.(path), do: [key | acc], else: acc

        {{:public, path, _q} = key, _v, _exp}, acc when is_binary(path) ->
          if path_matches?.(path), do: [key | acc], else: acc

        _other, acc ->
          acc
      end,
      [],
      @table
    )
    |> Enum.reduce(0, fn key, n ->
      :ets.delete(@table, key)
      n + 1
    end)
  end

  @doc """
  Removes every user-scoped entry belonging to `user_id` (e.g. on logout).
  """
  @spec invalidate_user(term()) :: :ok
  def invalidate_user(user_id) do
    :ets.match_delete(@table, {{:user, user_id, :_, :_}, :_, :_})
    :ok
  end

  @doc """
  Retrieves a non-expired value from ETS.
  """
  @spec get(term()) :: {:ok, term()} | :miss
  def get(key) do
    now_ms = System.monotonic_time(:millisecond)

    case :ets.lookup(@table, key) do
      [{^key, value, expires_at_ms}] when now_ms < expires_at_ms ->
        {:ok, value}

      [{^key, _value, _expired}] ->
        :ets.delete(@table, key)
        :miss

      [] ->
        :miss
    end
  end

  @doc """
  Stores a value in ETS with a TTL in milliseconds.
  """
  @spec put(term(), term(), pos_integer() | nil) :: :ok
  def put(key, value, ttl_ms \\ nil) do
    effective_ttl = ttl_ms || cache_opt(:default_ttl_ms, 15_000)
    expires_at_ms = System.monotonic_time(:millisecond) + effective_ttl
    :ets.insert(@table, {key, value, expires_at_ms})
    :ok
  end

  @doc """
  Deletes a single key from the cache.
  """
  @spec invalidate(term()) :: :ok
  def invalidate(key) do
    :ets.delete(@table, key)
    :ok
  end

  @doc """
  Clears all cached entries and resets hit/miss counters (used in tests).
  """
  @spec clear() :: :ok
  def clear do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)

    if :ets.whereis(@stats_table) != :undefined do
      Enum.each(@stats, &:ets.insert(@stats_table, {&1, 0}))
    end

    :ok
  end

  @doc """
  Returns cache size plus hit, miss and coalesced-wait counts.
  """
  @spec stats() :: map()
  def stats do
    entries = if :ets.whereis(@table) == :undefined, do: 0, else: :ets.info(@table, :size)

    @stats
    |> Map.new(&{&1, lookup_stat(&1)})
    |> Map.put(:entries, entries)
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    :ets.new(@stats_table, [:named_table, :set, :public, write_concurrency: true])
    Enum.each(@stats, &:ets.insert(@stats_table, {&1, 0}))

    schedule_sweep()
    # inflight: key => %{leader: pid, mref: reference, waiters: [GenServer.from()]}
    {:ok, %{inflight: %{}}}
  end

  @impl true
  def handle_call({:join, key, pid}, from, state) do
    case Map.fetch(state.inflight, key) do
      {:ok, entry} ->
        entry = %{entry | waiters: [from | entry.waiters]}
        {:noreply, put_in(state.inflight[key], entry)}

      :error ->
        # The value may have landed between the caller's ETS miss and this call.
        case get(key) do
          {:ok, value} ->
            {:reply, {:cached, value}, state}

          :miss ->
            entry = %{leader: pid, mref: Process.monitor(pid), waiters: []}
            {:reply, :lead, put_in(state.inflight[key], entry)}
        end
    end
  end

  @impl true
  def handle_cast({:complete, key, pid, reply}, state) do
    case Map.fetch(state.inflight, key) do
      {:ok, %{leader: ^pid} = entry} ->
        Process.demonitor(entry.mref, [:flush])
        Enum.each(entry.waiters, &GenServer.reply(&1, reply))
        {:noreply, %{state | inflight: Map.delete(state.inflight, key)}}

      _ ->
        {:noreply, state}
    end
  end

  @impl true
  def handle_info({:DOWN, mref, :process, _pid, _reason}, state) do
    case Enum.find(state.inflight, fn {_key, entry} -> entry.mref == mref end) do
      {key, entry} ->
        # Leader died without completing: let waiters retry (one becomes leader).
        Enum.each(entry.waiters, &GenServer.reply(&1, :retry))
        {:noreply, %{state | inflight: Map.delete(state.inflight, key)}}

      nil ->
        {:noreply, state}
    end
  end

  def handle_info(:sweep, state) do
    now_ms = System.monotonic_time(:millisecond)

    @table
    |> :ets.tab2list()
    |> Enum.each(fn {key, _val, expires_at_ms} ->
      if now_ms >= expires_at_ms, do: :ets.delete(@table, key)
    end)

    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep do
    interval = cache_opt(:sweep_interval_ms, 30_000)
    Process.send_after(self(), :sweep, interval)
  end

  defp increment_stat(stat) do
    if :ets.whereis(@stats_table) != :undefined do
      :ets.update_counter(@stats_table, stat, {2, 1}, {stat, 0})
    end
  end

  defp lookup_stat(stat) do
    if :ets.whereis(@stats_table) == :undefined do
      0
    else
      case :ets.lookup(@stats_table, stat) do
        [{^stat, val}] -> val
        [] -> 0
      end
    end
  end

  defp cache_opt(key, default) do
    :wanaka_bff
    |> Application.get_env(:cache, [])
    |> Keyword.get(key, default)
  end
end
