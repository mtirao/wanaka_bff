defmodule WanakaBff.LB.Supervisor do
  @moduledoc """
  Supervises the load balancer dynamic health-checker pool and ETS state manager.
  """

  use Supervisor

  def start_link(opts \\ []) do
    Supervisor.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @impl true
  def init(_opts) do
    children = [
      {DynamicSupervisor, name: WanakaBff.LB.HealthCheckerSupervisor, strategy: :one_for_one},
      WanakaBff.LB.Pool,
      # Started after Pool: with :rest_for_one, a Pool restart (which recreates the
      # counter tables) also restarts the monitor, discarding now-stale leases.
      WanakaBff.LB.LeaseMonitor
    ]

    Supervisor.init(children, strategy: :rest_for_one)
  end
end
