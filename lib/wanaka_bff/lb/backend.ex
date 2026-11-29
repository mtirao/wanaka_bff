defmodule WanakaBff.LB.Backend do
  @moduledoc """
  Represents a single upstream REST microservice node managed by the load balancer.
  """

  @type health_status :: :healthy | :unhealthy
  @type circuit_state :: :closed | :open | :half_open

  @type t :: %__MODULE__{
          service: atom(),
          id: String.t(),
          base_url: String.t(),
          weight: pos_integer(),
          health: health_status(),
          circuit: circuit_state(),
          active_conns: non_neg_integer(),
          probes_in_flight: non_neg_integer(),
          total_requests: non_neg_integer(),
          total_errors: non_neg_integer(),
          consecutive_failures: non_neg_integer(),
          consecutive_successes: non_neg_integer(),
          ewma_latency_ms: float(),
          opened_at_ms: integer() | nil,
          last_checked_at_ms: integer() | nil,
          last_error: term()
        }

  @enforce_keys [:service, :id, :base_url]
  defstruct [
    :service,
    :id,
    :base_url,
    :opened_at_ms,
    :last_checked_at_ms,
    :last_error,
    weight: 1,
    health: :healthy,
    circuit: :closed,
    active_conns: 0,
    probes_in_flight: 0,
    total_requests: 0,
    total_errors: 0,
    consecutive_failures: 0,
    consecutive_successes: 0,
    ewma_latency_ms: 0.0
  ]

  @doc """
  Returns true when the backend can receive traffic.
  """
  @spec eligible?(t()) :: boolean()
  def eligible?(%__MODULE__{health: :healthy, circuit: circuit})
      when circuit in [:closed, :half_open],
      do: true

  def eligible?(%__MODULE__{}), do: false

  @doc """
  Converts a backend struct into a JSON-serializable map for status inspection.
  """
  @spec to_map(t()) :: map()
  def to_map(%__MODULE__{} = b) do
    %{
      id: b.id,
      service: b.service,
      base_url: b.base_url,
      weight: b.weight,
      health: b.health,
      circuit: b.circuit,
      active_conns: b.active_conns,
      probes_in_flight: b.probes_in_flight,
      total_requests: b.total_requests,
      total_errors: b.total_errors,
      consecutive_failures: b.consecutive_failures,
      consecutive_successes: b.consecutive_successes,
      ewma_latency_ms: Float.round(b.ewma_latency_ms, 2),
      last_error: inspect_error(b.last_error)
    }
  end

  defp inspect_error(nil), do: nil
  defp inspect_error(err), do: inspect(err)
end
