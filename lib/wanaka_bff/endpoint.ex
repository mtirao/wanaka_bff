defmodule WanakaBff.Endpoint do
  @moduledoc """
  Top-level HTTP Plug pipeline for WanakaBff.
  """

  use Plug.Builder

  plug(Plug.RequestId)
  plug(Plug.Logger)
  plug(WanakaBff.Middleware.Cors)

  plug(Plug.Parsers,
    parsers: [:json],
    pass: ["application/json"],
    json_decoder: Jason
  )

  plug(:load_session)
  plug(WanakaBff.Middleware.RateLimiter)
  plug(WanakaBff.Router)

  defp load_session(conn, opts) do
    WanakaBff.Middleware.AuthPlug.load_session(conn, opts)
  end
end
