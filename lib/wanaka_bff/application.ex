defmodule WanakaBff.Application do
  @moduledoc """
  OTP Application supervisor tree for WanakaBff.
  """

  use Application

  @impl true
  def start(_type, _args) do
    base_children = [
      {Finch, name: WanakaBff.Finch},
      WanakaBff.Cache.Store,
      WanakaBff.Auth.SessionStore,
      WanakaBff.Middleware.RateLimiter.Store,
      WanakaBff.LB.Supervisor
    ]

    children =
      if Application.get_env(:wanaka_bff, :start_server, true) do
        port = Application.get_env(:wanaka_bff, :port, 4000)
        base_children ++ [{Bandit, plug: WanakaBff.Endpoint, port: port}]
      else
        base_children
      end

    opts = [strategy: :one_for_one, name: WanakaBff.Supervisor]
    Supervisor.start_link(children, opts)
  end
end
