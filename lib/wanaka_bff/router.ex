defmodule WanakaBff.Router do
  @moduledoc """
  BFF HTTP router handling JWT-backed session authentication, React-tailored
  aggregation endpoints, load-balanced REST pass-through, and live LB status.
  """

  use Plug.Router

  require Logger

  alias WanakaBff.Auth.SessionStore
  alias WanakaBff.Cache.Store, as: CacheStore
  alias WanakaBff.{Fx, NetWorth}
  alias WanakaBff.LB.{Client, Pool}
  alias WanakaBff.Middleware.{AuthPlug, RateLimiter}

  plug(:match)
  plug(:dispatch)

  get "/health" do
    send_json(conn, 200, %{status: "ok"})
  end

  post "/api/auth/login" do
    auth_cfg = Application.get_env(:wanaka_bff, :auth, [])
    auth_service = Keyword.get(auth_cfg, :service, :auth)
    login_path = Keyword.get(auth_cfg, :login_path, "/login")

    payload = normalize_body_params(conn.body_params)
    {method, req_headers, req_body} = login_request(auth_cfg, payload, conn)

    case Client.request(auth_service, method, login_path, headers: req_headers, body: req_body) do
      {:ok, %{status: status, body: resp_body, backend_id: backend_id}} when status in 200..299 ->
        with {:ok, decoded} <- Jason.decode(resp_body),
             {:ok, jwt} <- extract_jwt(decoded) do
          user = extract_user(decoded, jwt, payload)
          {:ok, signed_token, _session} = SessionStore.create_session(jwt, user)

          conn
          |> put_resp_cookie(AuthPlug.cookie_name(), signed_token, AuthPlug.cookie_options())
          |> put_resp_header("x-upstream-backend", backend_id)
          |> send_json(200, %{user: user})
        else
          _ ->
            send_json(conn, 502, %{
              error: "invalid_auth_response",
              message: "Upstream auth service did not return a valid JWT"
            })
        end

      {:ok, %{status: status, body: resp_body, backend_id: backend_id}} ->
        conn
        |> put_resp_header("x-upstream-backend", backend_id)
        |> put_resp_content_type("application/json")
        |> send_resp(status, resp_body)

      {:error, reason} ->
        send_json(conn, 502, %{error: "auth_unavailable", detail: inspect(reason)})
    end
  end

  post "/api/auth/logout" do
    conn
    |> drop_session()
    |> send_json(200, %{ok: true})
  end

  get "/api/auth/me" do
    with_auth(conn, fn conn ->
      send_json(conn, 200, %{user: conn.assigns[:current_user]})
    end)
  end

  # The signed-in user's profile. The profiles service (wanaka_profiles:
  # `/api/wanaka/profile/me`) identifies the user by the JWT's `sub`, so the BFF
  # only forwards the session's bearer token (and, for writes, the profile
  # fields). Upstream statuses pass through: GET 200 / 404 PROFILE_NOT_FOUND
  # (no profile yet), POST (create) 204 / 409 PROFILE_ALREADY_EXISTS, PUT
  # (update) 204 / 404, 400 INVALID_REQUEST_BODY. An upstream 401 means the
  # stored JWT is no longer accepted (expired / issued before `token_use`), so
  # the BFF session is ended too and the SPA is told to sign in again.
  get "/api/profile" do
    with_auth(conn, &profile_request(&1, :get, nil))
  end

  post "/api/profile" do
    with_auth(conn, &profile_request(&1, :post, profile_body(&1)))
  end

  put "/api/profile" do
    with_auth(conn, &profile_request(&1, :put, profile_body(&1)))
  end

  # --- Financial data: wanaka_financial (assets/debts, valuations, expenses,
  # preferences). The SPA's paths are kept; the BFF prefixes them with
  # /api/wanaka and forwards method, query string, JSON body and the session
  # JWT (the service scopes every row to the JWT's `sub`). Upstream statuses
  # and bodies pass through; 401 handling as for the profile.
  match "/api/assets" do
    financial_proxy(conn, "/api/wanaka/assets")
  end

  match "/api/assets/*rest" do
    financial_proxy(conn, "/api/wanaka/assets/" <> Enum.join(rest, "/"))
  end

  match "/api/expenses" do
    financial_proxy(conn, "/api/wanaka/expenses")
  end

  match "/api/expenses/*rest" do
    financial_proxy(conn, "/api/wanaka/expenses/" <> Enum.join(rest, "/"))
  end

  match "/api/preferences" do
    financial_proxy(conn, "/api/wanaka/preferences")
  end

  # Exchange rates for ?base= (default USD): configured sample rates (WanakaBff.Fx).
  get "/api/fx/rates" do
    with_auth(conn, fn conn ->
      conn = fetch_query_params(conn)
      send_json(conn, 200, Fx.rates(conn.query_params["base"] || "USD"))
    end)
  end

  # Net-worth summary in ?currency= (default USD), aggregated here from the
  # user's assets and all their valuations (two concurrent calls).
  get "/api/net-worth" do
    with_auth(conn, fn conn ->
      conn = fetch_query_params(conn)
      currency = conn.query_params["currency"] || "USD"
      service = financial_service()
      headers = upstream_headers(conn)

      [assets, valuations] =
        ["/api/wanaka/assets", "/api/wanaka/valuations"]
        |> Enum.map(fn path ->
          Task.async(fn -> Client.request(service, :get, path, headers: headers) end)
        end)
        |> Task.await_many(10_000)

      case {assets, valuations} do
        {{:ok, %{status: 200, body: assets_body}}, {:ok, %{status: 200, body: valuations_body}}} ->
          case {Jason.decode(assets_body), Jason.decode(valuations_body)} do
            {{:ok, asset_list}, {:ok, valuation_list}}
            when is_list(asset_list) and is_list(valuation_list) ->
              send_json(
                conn,
                200,
                NetWorth.summarize(asset_list, valuation_list, currency, Fx.rates(currency))
              )

            _ ->
              send_json(conn, 502, %{
                error: "invalid_upstream_response",
                service: Atom.to_string(service)
              })
          end

        _ ->
          # the first failed call (non-200 or transport error) decides the response
          send_user_upstream(conn, service, first_failure(assets, valuations))
      end
    end)
  end

  get "/api/bff/dashboard" do
    with_auth(conn, fn conn ->
      user_id = AuthPlug.user_id(conn.assigns[:current_user]) || "anonymous"
      cache_key = CacheStore.user_key(user_id, conn.request_path, conn.query_string)
      headers = upstream_headers(conn)

      case CacheStore.fetch(cache_key, nil, fn -> aggregate_dashboard(headers) end) do
        {:hit, payload} ->
          conn
          |> put_resp_header("x-cache", "HIT")
          |> send_json(200, payload)

        {:miss, payload} ->
          conn
          |> put_resp_header("x-cache", "MISS")
          |> send_json(200, payload)

        {:error, reason} ->
          send_json(conn, 502, %{error: "upstream_unavailable", detail: inspect(reason)})
      end
    end)
  end

  match "/api/services/:service/*path" do
    with_auth(conn, fn conn ->
      case resolve_registered_service(service) do
        {:error, :unknown_service} ->
          send_json(conn, 404, %{error: "unknown_service", service: service})

        {:ok, service_atom} ->
          forward_to_service(conn, service_atom, path)
      end
    end)
  end

  get "/internal/lb/status" do
    snapshot =
      Pool.status_snapshot()
      |> Map.merge(%{
        cache: CacheStore.stats(),
        active_sessions: SessionStore.count(),
        rate_limiter_buckets: RateLimiter.bucket_count()
      })

    send_json(conn, 200, snapshot)
  end

  match _ do
    send_json(conn, 404, %{error: "not_found"})
  end

  # --- Private Helpers ---

  @profile_fields ~w(cellphone email firstname lastname phone gender address city)

  # Only the profile fields are forwarded; anything else in the body is dropped.
  defp profile_body(conn) do
    conn.body_params |> normalize_body_params() |> Map.take(@profile_fields) |> Jason.encode!()
  end

  defp profile_request(conn, method, body) do
    cfg = Application.get_env(:wanaka_bff, :profile, [])
    service = Keyword.get(cfg, :service, :profiles)
    path = Keyword.get(cfg, :path, "/api/wanaka/profile/me")

    headers =
      if body,
        do: [{"content-type", "application/json"} | upstream_headers(conn)],
        else: upstream_headers(conn)

    send_user_upstream(
      conn,
      service,
      Client.request(service, method, path, headers: headers, body: body)
    )
  end

  # Sends an upstream response for a call made with the session's JWT. A 401
  # ends the session only when the token really expired; any other 401 for a
  # live token (e.g. TOKEN_OUTDATED from an auth service that predates
  # `token_use`, or INVALID_TOKEN from a JWT secret mismatch) keeps the session
  # and becomes 502 upstream_auth_rejected — signing in again would just get the
  # same kind of token, so ending the session would lock the user out in a loop.
  defp send_user_upstream(conn, service, {:ok, %{status: 401, body: resp_body}}) do
    upstream = decode_json_or_raw(resp_body)

    if session_token_expired?(conn, upstream) do
      conn
      |> drop_session()
      |> send_json(401, %{
        error: "session_expired",
        message: "Your session has expired. Please sign in again.",
        upstream: upstream
      })
    else
      code = upstream_error_code(upstream)

      Logger.warning(
        "#{service} rejected a live session token (#{code || "401"}); check that " <>
          "wanaka_authentication and #{service} are current and share the JWT secret"
      )

      send_json(conn, 502, %{
        error: "upstream_auth_rejected",
        service: Atom.to_string(service),
        message:
          "The #{service} service rejected your session token (#{code || "401"}). " <>
            "Signing out and in again may help; if not, the services' auth setup needs fixing.",
        upstream: upstream
      })
    end
  end

  defp send_user_upstream(conn, service, result), do: send_upstream(conn, service, result, nil)

  # The session really is over when the upstream says the token expired, or
  # the JWT's own `exp` claim is in the past.
  defp session_token_expired?(conn, upstream) do
    upstream_error_code(upstream) == "TOKEN_EXPIRED" or
      case decode_jwt_claims(conn.assigns[:upstream_jwt] || "") do
        {:ok, %{"exp" => exp}} when is_integer(exp) -> exp <= System.os_time(:second)
        _ -> false
      end
  end

  defp upstream_error_code(%{"errorCode" => code}) when is_binary(code), do: code
  defp upstream_error_code(_), do: nil

  defp financial_service do
    :wanaka_bff |> Application.get_env(:finance, []) |> Keyword.get(:service, :financial)
  end

  defp financial_proxy(conn, upstream_path) do
    with_auth(conn, fn conn ->
      case method_to_atom(conn.method) do
        {:ok, method} ->
          service = financial_service()

          # Writes always carry a JSON body ({} when empty) so PATCH {} stays valid upstream.
          {headers, body} =
            if method in [:post, :put, :patch] do
              {[{"content-type", "application/json"} | upstream_headers(conn)],
               conn.body_params |> normalize_body_params() |> Jason.encode!()}
            else
              {upstream_headers(conn), nil}
            end

          result =
            Client.request(service, method, upstream_path,
              headers: headers,
              body: body,
              query: conn.query_string
            )

          send_user_upstream(conn, service, result)

        {:error, :unsupported_method} ->
          send_json(conn, 405, %{error: "method_not_allowed"})
      end
    end)
  end

  defp first_failure({:ok, %{status: 200}}, other), do: other
  defp first_failure(failure, _other), do: failure

  # Deletes the server-side session and the user's cached entries, and clears the cookie.
  defp drop_session(conn) do
    case AuthPlug.user_id(conn.assigns[:current_user]) do
      nil -> :ok
      user_id -> CacheStore.invalidate_user(user_id)
    end

    SessionStore.delete_session(conn.assigns[:session_token])
    delete_resp_cookie(conn, AuthPlug.cookie_name(), AuthPlug.cookie_options(max_age: 0))
  end

  defp with_auth(conn, fun) do
    case AuthPlug.require_auth(conn, []) do
      %Plug.Conn{halted: true} = halted_conn -> halted_conn
      authed_conn -> fun.(authed_conn)
    end
  end

  defp aggregate_dashboard(headers) do
    calls = [
      {:profile, :users, "/profile"},
      {:orders, :orders, "/orders"}
    ]

    results =
      calls
      |> Task.async_stream(
        fn {key, service, path} ->
          {key, Client.request(service, :get, path, headers: headers)}
        end,
        max_concurrency: 2,
        timeout: 6_000,
        on_timeout: :kill_task
      )
      |> Enum.reduce(%{data: %{}, errors: %{}, backends: %{}}, fn
        {:ok, {key, {:ok, %{status: status, body: body, backend_id: backend_id}}}}, acc
        when status in 200..299 ->
          parsed = decode_json_or_raw(body)

          %{
            acc
            | data: Map.put(acc.data, key, parsed),
              backends: Map.put(acc.backends, key, backend_id)
          }

        {:ok, {key, {:ok, %{status: status, backend_id: backend_id}}}}, acc ->
          %{
            acc
            | errors: Map.put(acc.errors, key, %{status: status}),
              backends: Map.put(acc.backends, key, backend_id)
          }

        {:ok, {key, {:error, reason}}}, acc ->
          %{acc | errors: Map.put(acc.errors, key, %{error: inspect(reason)})}

        {:exit, reason}, acc ->
          %{acc | errors: Map.put(acc.errors, :task, %{error: inspect(reason)})}
      end)

    if map_size(results.data) == 0 and map_size(results.errors) > 0 do
      {:error, results.errors}
    else
      {:ok,
       %{
         profile: Map.get(results.data, :profile),
         orders: Map.get(results.data, :orders, []),
         degraded: map_size(results.errors) > 0,
         errors: results.errors,
         backends: results.backends
       }}
    end
  end

  defp forward_to_service(conn, service_atom, path_segments) do
    with {:ok, method} <- method_to_atom(conn.method) do
      upstream_path = "/" <> Enum.join(path_segments, "/")

      headers =
        conn
        |> upstream_headers()
        |> maybe_add_content_type(conn)

      body = encode_forward_body(method, conn.body_params)

      request = fn ->
        Client.request(service_atom, method, upstream_path,
          headers: headers,
          body: body,
          query: conn.query_string
        )
      end

      case proxy_cache(conn, service_atom, method) do
        nil ->
          result = request.()
          maybe_invalidate_service_cache(service_atom, method)
          send_upstream(conn, service_atom, result, nil)

        {cache_key, ttl_ms} ->
          loader = fn ->
            case request.() do
              {:ok, %{status: status} = resp} when status in 200..299 -> {:ok, resp}
              other -> {:error, {:uncacheable, other}}
            end
          end

          case CacheStore.fetch(cache_key, ttl_ms, loader) do
            {:hit, resp} -> send_upstream(conn, service_atom, {:ok, resp}, "HIT")
            {:miss, resp} -> send_upstream(conn, service_atom, {:ok, resp}, "MISS")
            {:error, {:uncacheable, result}} -> send_upstream(conn, service_atom, result, nil)
          end
      end
    else
      {:error, :unsupported_method} ->
        send_json(conn, 405, %{error: "method_not_allowed"})
    end
  end

  # Returns `{cache_key, ttl_ms}` when the service opted into caching (see the
  # `:cache` service option) and the request is a GET; otherwise `nil`.
  defp proxy_cache(conn, service_atom, :get) do
    case Pool.get_service(service_atom) do
      {:ok, %{cache: %{scope: scope, ttl_ms: ttl_ms}}} ->
        key =
          case scope do
            :public ->
              CacheStore.public_key(conn.request_path, conn.query_string)

            :user ->
              user_id = AuthPlug.user_id(conn.assigns[:current_user]) || "anonymous"
              CacheStore.user_key(user_id, conn.request_path, conn.query_string)
          end

        {key, ttl_ms}

      _ ->
        nil
    end
  end

  defp proxy_cache(_conn, _service_atom, _method), do: nil

  # A write may change anything the service serves, so after any non-safe
  # request (whatever its outcome — a failed write may still have partially
  # applied) drop every cached GET for that service, across all users.
  defp maybe_invalidate_service_cache(service_atom, method)
       when method in [:post, :put, :patch, :delete] do
    case Pool.get_service(service_atom) do
      {:ok, %{cache: %{}}} ->
        base = "/api/services/" <> Atom.to_string(service_atom)
        CacheStore.invalidate_paths(&(&1 == base or String.starts_with?(&1, base <> "/")))

      _ ->
        0
    end

    :ok
  end

  defp maybe_invalidate_service_cache(_service_atom, _method), do: :ok

  defp send_upstream(conn, _service_atom, {:ok, resp}, cache_status) do
    %{status: status, headers: resp_headers, body: resp_body, backend_id: backend_id} = resp

    content_type =
      Enum.find_value(resp_headers, "application/json", fn {k, v} ->
        if String.downcase(k) == "content-type", do: v
      end)

    conn
    |> put_resp_header("x-upstream-backend", backend_id)
    |> maybe_put_cache_header(cache_status)
    |> put_resp_content_type(content_type, nil)
    |> send_resp(status, resp_body)
  end

  defp send_upstream(conn, service_atom, {:error, reason}, _cache_status) do
    send_json(conn, 502, %{
      error: "bad_gateway",
      service: Atom.to_string(service_atom),
      detail: inspect(reason)
    })
  end

  defp maybe_put_cache_header(conn, nil), do: conn
  defp maybe_put_cache_header(conn, status), do: put_resp_header(conn, "x-cache", status)

  # Headers sent with every authenticated downstream call: the session's JWT,
  # the request id, and the user's identity (`x-user-*`) taken from the
  # server-side session, never from client-supplied headers.
  defp upstream_headers(conn) do
    forward_request_id(
      conn,
      [
        {"authorization", "Bearer " <> conn.assigns[:upstream_jwt]},
        {"accept", "application/json"}
      ] ++ AuthPlug.user_headers(conn.assigns[:current_user])
    )
  end

  defp resolve_registered_service(service_name) do
    Pool.list_services()
    |> Enum.find_value({:error, :unknown_service}, fn {atom_name, _meta} ->
      if Atom.to_string(atom_name) == service_name, do: {:ok, atom_name}
    end)
  end

  defp method_to_atom("GET"), do: {:ok, :get}
  defp method_to_atom("POST"), do: {:ok, :post}
  defp method_to_atom("PUT"), do: {:ok, :put}
  defp method_to_atom("PATCH"), do: {:ok, :patch}
  defp method_to_atom("DELETE"), do: {:ok, :delete}
  defp method_to_atom("HEAD"), do: {:ok, :head}
  defp method_to_atom("OPTIONS"), do: {:ok, :options}
  defp method_to_atom(_), do: {:error, :unsupported_method}

  defp encode_forward_body(method, _params) when method in [:get, :head, :options, :delete],
    do: nil

  defp encode_forward_body(_method, %Plug.Conn.Unfetched{}), do: nil
  defp encode_forward_body(_method, params) when map_size(params) == 0, do: nil
  defp encode_forward_body(_method, params), do: Jason.encode!(params)

  defp normalize_body_params(%Plug.Conn.Unfetched{}), do: %{}
  defp normalize_body_params(params) when is_map(params), do: params
  defp normalize_body_params(_), do: %{}

  # How credentials reach the auth service (`auth: [credentials: ...]`):
  #   :json  (default) POST login_path with the JSON body as received
  #   :basic GET login_path with `Authorization: Basic base64(username:password)`
  #          (wanaka_authentication's `GET /api/wanaka/accounts/login`)
  defp login_request(auth_cfg, payload, conn) do
    case Keyword.get(auth_cfg, :credentials, :json) do
      :basic ->
        basic = Base.encode64(login_username(payload) <> ":" <> string_param(payload["password"]))

        headers =
          forward_request_id(conn, [
            {"authorization", "Basic " <> basic},
            {"accept", "application/json"}
          ])

        {:get, headers, nil}

      :json ->
        {:post, forward_request_id(conn, [{"content-type", "application/json"}]),
         Jason.encode!(payload)}
    end
  end

  defp login_username(payload),
    do: string_param(payload["username"]) |> blank_to(string_param(payload["email"]))

  defp string_param(value) when is_binary(value), do: value
  defp string_param(_), do: ""

  defp blank_to("", fallback), do: fallback
  defp blank_to(value, _fallback), do: value

  defp extract_jwt(%{"token" => token}) when is_binary(token) and token != "", do: {:ok, token}

  defp extract_jwt(%{"access_token" => token}) when is_binary(token) and token != "",
    do: {:ok, token}

  defp extract_jwt(%{"jwt" => token}) when is_binary(token) and token != "", do: {:ok, token}

  # wanaka_authentication: {"accesstoken", "tokentype", "refreshtoken"}
  defp extract_jwt(%{"accesstoken" => token}) when is_binary(token) and token != "",
    do: {:ok, token}

  defp extract_jwt(_), do: {:error, :missing_jwt}

  defp extract_user(%{"user" => user}, _jwt, _payload) when is_map(user), do: user

  defp extract_user(_decoded, jwt, payload) do
    case decode_jwt_claims(jwt) do
      # Claims-only responses (e.g. wanaka_authentication: aud/sub/exp) carry no
      # profile, so the user is the token subject plus the name used to log in.
      {:ok, claims} ->
        claims
        |> Map.put_new("id", claims["sub"])
        |> Map.put_new("username", blank_to(login_username(payload), nil))

      :error ->
        %{
          "username" => payload["username"] || payload["email"] || "user"
        }
    end
  end

  defp decode_jwt_claims(jwt) do
    with [_header, payload_b64, _sig] <- String.split(jwt, "."),
         {:ok, json} <- Base.url_decode64(payload_b64, padding: false),
         {:ok, claims} when is_map(claims) <- Jason.decode(json) do
      {:ok, claims}
    else
      _ -> :error
    end
  end

  defp forward_request_id(conn, headers) do
    case get_resp_header(conn, "x-request-id") do
      [req_id | _] -> [{"x-request-id", req_id} | headers]
      [] -> headers
    end
  end

  defp maybe_add_content_type(headers, %Plug.Conn{method: method})
       when method in ["POST", "PUT", "PATCH"] do
    [{"content-type", "application/json"} | headers]
  end

  defp maybe_add_content_type(headers, _conn), do: headers

  defp decode_json_or_raw(body) do
    case Jason.decode(body) do
      {:ok, decoded} -> decoded
      {:error, _} -> body
    end
  end

  defp send_json(conn, status, data) do
    conn
    |> put_resp_content_type("application/json")
    |> send_resp(status, Jason.encode!(data))
  end
end
