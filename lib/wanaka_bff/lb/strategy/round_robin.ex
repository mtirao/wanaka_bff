defmodule WanakaBff.LB.Strategy.RoundRobin do
  @moduledoc """
  Lock-free Round Robin load-balancing strategy backed by `:atomics`.

  Each service gets a dedicated atomic counter stored in ETS so concurrent
  requests rotate evenly across sorted eligible backends without blocking.
  """

  @behaviour WanakaBff.LB.Strategy

  @counters_table :wanaka_lb_rr_counters

  @doc """
  Initializes the ETS table holding per-service `:atomics` counters.
  """
  @spec init_table() :: :ets.tid()
  def init_table do
    case :ets.whereis(@counters_table) do
      :undefined ->
        :ets.new(@counters_table, [
          :named_table,
          :set,
          :public,
          read_concurrency: true
        ])

      tid ->
        tid
    end
  end

  @doc """
  Resets the round-robin sequence counter for a service (useful in tests).
  """
  @spec reset(atom()) :: :ok
  def reset(service) do
    if :ets.whereis(@counters_table) != :undefined do
      :ets.delete(@counters_table, service)
    end

    :ok
  end

  @impl true
  def select(_service, []), do: {:error, :no_healthy_backends}

  def select(service, backends) when is_atom(service) and is_list(backends) do
    sorted = Enum.sort_by(backends, & &1.id)
    counter = get_or_create_counter(service)
    seq = :atomics.add_get(counter, 1, 1)
    idx = rem(seq - 1, length(sorted))
    {:ok, Enum.at(sorted, idx)}
  end

  defp get_or_create_counter(service) do
    init_table()

    case :ets.lookup(@counters_table, service) do
      [{^service, ref}] ->
        ref

      [] ->
        ref = :atomics.new(1, signed: false)
        # insert_new avoids overwriting if two callers initialize simultaneously
        if :ets.insert_new(@counters_table, {service, ref}) do
          ref
        else
          [{^service, existing}] = :ets.lookup(@counters_table, service)
          existing
        end
    end
  end
end
