defmodule WanakaBff.Router do
  @moduledoc """
  BFF HTTP router handling JWT-backed session authentication, React-tailored
  aggregation endpoints, load-balanced REST pass-through, and live LB status.
  """

  use Plug.Router

  alias WanakaBff.Auth.SessionStore
  alias WanakaBff.Cache.Store, as: CacheStore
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
    req_headers = forward_request_id(conn, [{"content-type", "application/json"}])

    case Client.request(auth_service, :post, login_path,
           headers: req_headers,
           body: Jason.encode!(payload)
         ) do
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
    case AuthPlug.user_id(conn.assigns[:current_user]) do
      nil -> :ok
      user_id -> CacheStore.invalidate_user(user_id)
    end

    SessionStore.delete_session(conn.assigns[:session_token])

    conn
    |> delete_resp_cookie(AuthPlug.cookie_name(), AuthPlug.cookie_options(max_age: 0))
    |> send_json(200, %{ok: true})
  end

  get "/api/auth/me" do
    with_auth(conn, fn conn ->
      send_json(conn, 200, %{user: conn.assigns[:current_user]})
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

  defp extract_jwt(%{"token" => token}) when is_binary(token) and token != "", do: {:ok, token}

  defp extract_jwt(%{"access_token" => token}) when is_binary(token) and token != "",
    do: {:ok, token}

  defp extract_jwt(%{"jwt" => token}) when is_binary(token) and token != "", do: {:ok, token}
  defp extract_jwt(_), do: {:error, :missing_jwt}

  defp extract_user(%{"user" => user}, _jwt, _payload) when is_map(user), do: user

  defp extract_user(_decoded, jwt, payload) do
    case decode_jwt_claims(jwt) do
      {:ok, claims} ->
        claims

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
