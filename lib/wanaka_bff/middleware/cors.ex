defmodule WanakaBff.Middleware.Cors do
  @moduledoc """
  CORS middleware configured for the React SPA with `Access-Control-Allow-Credentials: true`
  so `HttpOnly` session cookies are sent on cross-origin requests during local development.
  """

  @behaviour Plug
  import Plug.Conn

  @impl true
  def init(opts), do: opts

  @impl true
  def call(conn, _opts) do
    allowed_origins = Application.get_env(:wanaka_bff, :cors_allowed_origins, [])
    origin = conn |> get_req_header("origin") |> List.first()

    conn =
      if origin && origin in allowed_origins do
        conn
        |> put_resp_header("access-control-allow-origin", origin)
        |> put_resp_header("access-control-allow-credentials", "true")
        |> put_resp_header(
          "access-control-allow-methods",
          "GET, POST, PUT, PATCH, DELETE, OPTIONS"
        )
        |> put_resp_header(
          "access-control-allow-headers",
          "content-type, authorization, x-request-id"
        )
        |> put_resp_header("vary", "Origin")
      else
        conn
      end

    if conn.method == "OPTIONS" do
      conn
      |> send_resp(204, "")
      |> halt()
    else
      conn
    end
  end
end
