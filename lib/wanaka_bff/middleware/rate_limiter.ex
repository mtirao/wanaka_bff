defmodule WanakaBff.Middleware.RateLimiter do
  @moduledoc """
  Token-bucket rate-limiter Plug backed by `WanakaBff.Middleware.RateLimiter.Store`.

  Keys by authenticated user ID when available, falling back to client IP for
  anonymous requests. Emits `x-ratelimit-*` headers and `429 Too Many Requests`
  with `retry-after` when exhausted.
  """

  @behaviour Plug
  import Plug.Conn

  alias WanakaBff.Middleware.RateLimiter.Store

  @impl Plug
  def init(opts), do: opts

  @impl Plug
  def call(conn, _opts) do
    cfg = Application.get_env(:wanaka_bff, :rate_limiter, [])

    if Keyword.get(cfg, :enabled, true) do
      key = client_key(conn)
      capacity = Keyword.get(cfg, :capacity, 60)
      refill_per_sec = Keyword.get(cfg, :refill_per_sec, 10.0)

      case Store.check_and_consume(key, capacity, refill_per_sec) do
        {:allow, remaining, reset_sec} ->
          conn
          |> put_resp_header("x-ratelimit-limit", to_string(capacity))
          |> put_resp_header("x-ratelimit-remaining", to_string(remaining))
          |> put_resp_header("x-ratelimit-reset", to_string(reset_sec))

        {:deny, retry_after_sec, reset_sec} ->
          body =
            Jason.encode!(%{
              error: "rate_limited",
              message: "Too many requests",
              retry_after_seconds: retry_after_sec
            })

          conn
          |> put_resp_header("x-ratelimit-limit", to_string(capacity))
          |> put_resp_header("x-ratelimit-remaining", "0")
          |> put_resp_header("x-ratelimit-reset", to_string(reset_sec))
          |> put_resp_header("retry-after", to_string(retry_after_sec))
          |> put_resp_content_type("application/json")
          |> send_resp(429, body)
          |> halt()
      end
    else
      conn
    end
  end

  defdelegate reset(), to: Store
  defdelegate bucket_count(), to: Store

  defp client_key(conn) do
    case WanakaBff.Middleware.AuthPlug.user_id(conn.assigns[:current_user]) do
      nil -> {:ip, format_ip(conn.remote_ip)}
      id -> {:user, id}
    end
  end

  defp format_ip(ip) when is_tuple(ip), do: ip |> :inet.ntoa() |> to_string()
  defp format_ip(other), do: to_string(other)
end
