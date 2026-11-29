defmodule WanakaBff.LB.Strategy do
  @moduledoc """
  Behaviour for pluggable load-balancing backend selection strategies.

  New strategies (e.g. Weighted Round Robin, Least Connections, P2C + EWMA)
  can implement `select/2` and be configured per service without changing callers.
  """

  alias WanakaBff.LB.Backend

  @callback select(service :: atom(), eligible_backends :: [Backend.t()]) ::
              {:ok, Backend.t()} | {:error, :no_healthy_backends}
end
