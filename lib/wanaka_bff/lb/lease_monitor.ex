defmodule WanakaBff.LB.LeaseMonitor do
  @moduledoc """
  Guarantees that backend connection leases are released even when the process
  holding them is killed (e.g. `Task.async_stream(..., on_timeout: :kill_task)`
  or a Bandit handler terminated on client disconnect), where `try ... after`
  never runs.

  `WanakaBff.LB.Pool.acquire/2` casts `track/2` and `WanakaBff.LB.Pool.release/1`
  casts `untrack/1`, so the request hot path never blocks on this process. Both
  casts and the eventual `:DOWN` signal travel between the same pair of
  processes, so BEAM signal ordering guarantees an `untrack` is always handled
  before the holder's `:DOWN` — a lease is never released twice.
  """

  use GenServer

  alias WanakaBff.LB.Pool

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Starts watching `holder` for the given lease.
  """
  @spec track(Pool.lease(), pid()) :: :ok
  def track(%{ref: _} = lease, holder \\ self()) do
    GenServer.cast(__MODULE__, {:track, lease, holder})
  end

  @doc """
  Stops watching a lease that was released normally.
  """
  @spec untrack(Pool.lease()) :: :ok
  def untrack(%{ref: ref}) do
    GenServer.cast(__MODULE__, {:untrack, ref})
  end

  @doc """
  Returns the number of currently tracked leases.
  """
  @spec count() :: non_neg_integer()
  def count do
    GenServer.call(__MODULE__, :count)
  end

  @impl true
  def init(_opts) do
    {:ok, %{leases: %{}, monitors: %{}}}
  end

  @impl true
  def handle_cast({:track, lease, holder}, state) do
    mref = Process.monitor(holder)

    {:noreply,
     %{
       state
       | leases: Map.put(state.leases, lease.ref, {mref, lease}),
         monitors: Map.put(state.monitors, mref, lease.ref)
     }}
  end

  def handle_cast({:untrack, ref}, state) do
    case Map.pop(state.leases, ref) do
      {nil, _} ->
        {:noreply, state}

      {{mref, _lease}, leases} ->
        Process.demonitor(mref, [:flush])
        {:noreply, %{state | leases: leases, monitors: Map.delete(state.monitors, mref)}}
    end
  end

  @impl true
  def handle_call(:count, _from, state) do
    {:reply, map_size(state.leases), state}
  end

  @impl true
  def handle_info({:DOWN, mref, :process, _pid, _reason}, state) do
    case Map.pop(state.monitors, mref) do
      {nil, _} ->
        {:noreply, state}

      {ref, monitors} ->
        {{^mref, lease}, leases} = Map.pop(state.leases, ref)
        Pool.release_counters(lease)
        {:noreply, %{state | leases: leases, monitors: monitors}}
    end
  end
end
