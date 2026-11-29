defmodule WanakaBff.Middleware.AuthPlug do
  @moduledoc """
  Authentication plugs for loading BFF sessions from signed `HttpOnly` cookies
  and enforcing authenticated access on protected routes.
  """

  import Plug.Conn
  alias WanakaBff.Auth.SessionStore

  @doc """
  Loads the current session from the configured cookie if present and valid.
  Never halts unauthenticated requests so public routes (like `/api/auth/login`)
  and rate-limiting can still run cleanly.
  """
  def load_session(conn, _opts) do
    conn = fetch_cookies(conn)
    cookie_name = cookie_name()

    case Map.get(conn.req_cookies, cookie_name) do
      nil ->
        conn

      token ->
        case SessionStore.get_session(token) do
          {:ok, session} ->
            conn
            |> assign(:current_user, session.user)
            |> assign(:upstream_jwt, session.jwt)
            |> assign(:session_token, token)

          {:error, _reason} ->
            conn
        end
    end
  end

  @doc """
  Plug that requires an authenticated session, returning `401 Unauthorized` otherwise.
  """
  def require_auth(conn, _opts) do
    if conn.assigns[:current_user] && conn.assigns[:upstream_jwt] do
      conn
    else
      body = Jason.encode!(%{error: "unauthorized", message: "Valid session required"})

      conn
      |> put_resp_content_type("application/json")
      |> send_resp(401, body)
      |> halt()
    end
  end

  @doc """
  Returns a stable identifier for a session user map (`id`, then `sub`, then
  `username`), or `nil` when none is present.
  """
  @spec user_id(map() | nil) :: term() | nil
  def user_id(%{"id" => id}) when not is_nil(id), do: id
  def user_id(%{id: id}) when not is_nil(id), do: id
  def user_id(%{"sub" => sub}) when not is_nil(sub), do: sub
  def user_id(%{"username" => username}) when not is_nil(username), do: username
  def user_id(_), do: nil

  @doc """
  Identity headers forwarded to downstream microservices for an authenticated
  user: `x-user-id`, `x-user-name` and `x-user-role` (each only when known).
  """
  @spec user_headers(map() | nil) :: [{String.t(), String.t()}]
  def user_headers(user) when is_map(user) do
    [
      {"x-user-id", user_id(user)},
      {"x-user-name", user["username"] || user["email"]},
      {"x-user-role", user["role"]}
    ]
    |> Enum.flat_map(fn
      {name, value} when is_binary(value) and value != "" ->
        [{name, value}]

      {name, value} when is_integer(value) or (is_atom(value) and not is_nil(value)) ->
        [{name, to_string(value)}]

      _ ->
        []
    end)
  end

  def user_headers(_), do: []

  @doc """
  Cookie attributes used when issuing or clearing the BFF session cookie.
  """
  @spec cookie_options(keyword()) :: keyword()
  def cookie_options(overrides \\ []) do
    cfg = Application.get_env(:wanaka_bff, :session, [])

    defaults = [
      http_only: true,
      same_site: Keyword.get(cfg, :same_site, "Lax"),
      secure: Keyword.get(cfg, :secure, false),
      path: "/",
      max_age: div(Keyword.get(cfg, :ttl_ms, 3_600_000), 1000)
    ]

    Keyword.merge(defaults, overrides)
  end

  @doc """
  Returns the configured session cookie name.
  """
  @spec cookie_name() :: String.t()
  def cookie_name do
    :wanaka_bff
    |> Application.get_env(:session, [])
    |> Keyword.get(:cookie_name, "wanaka_session")
  end
end
