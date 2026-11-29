defmodule WanakaBff.Simulator do
  @moduledoc """
  Local REST microservice simulator for hands-on testing of load balancing,
  JWT-backed BFF sessions, retries, circuit breaking, caching, and rate limiting.

  Supports both standalone `mix wanaka.sim` execution and ephemeral port
  node spawning inside ExUnit tests.
  """

  defmodule NodeState do
    @moduledoc false
    use Agent

    def start_link(opts) do
      Agent.start_link(fn ->
        %{
          id: Keyword.fetch!(opts, :id),
          service: Keyword.fetch!(opts, :service),
          healthy: Keyword.get(opts, :healthy, true),
          fail_requests: Keyword.get(opts, :fail_requests, false),
          delay_ms: Keyword.get(opts, :delay_ms, 0),
          request_count: 0
        }
      end)
    end

    def get(agent), do: Agent.get(agent, & &1)

    def bump_requests(agent) do
      Agent.get_and_update(agent, fn state ->
        next = %{state | request_count: state.request_count + 1}
        {next, next}
      end)
    end

    def update(agent, attrs) do
      Agent.update(agent, &Map.merge(&1, attrs))
    end
  end

  defmodule NodePlug do
    @moduledoc false
    use Plug.Router

    plug Plug.Parsers,
      parsers: [:json],
      pass: ["application/json"],
      json_decoder: Jason

    plug :match
    plug :dispatch

    @impl true
    def init(opts), do: opts

    @impl true
    def call(conn, opts) do
      conn = assign(conn, :sim_agent, Keyword.fetch!(opts, :agent))
      super(conn, opts)
    end

    get "/health" do
      state = NodeState.get(conn.assigns.sim_agent)

      if state.healthy do
        send_json(conn, 200, %{status: "ok", node: state.id, service: state.service})
      else
        send_json(conn, 503, %{status: "unhealthy", node: state.id})
      end
    end

    post "/_sim/control" do
      attrs =
        %{}
        |> maybe_put_bool(:healthy, conn.body_params["healthy"])
        |> maybe_put_bool(:fail_requests, conn.body_params["fail_requests"])
        |> maybe_put_int(:delay_ms, conn.body_params["delay_ms"])

      NodeState.update(conn.assigns.sim_agent, attrs)
      send_json(conn, 200, NodeState.get(conn.assigns.sim_agent))
    end

    post "/login" do
      state = NodeState.bump_requests(conn.assigns.sim_agent)
      maybe_delay(conn, state)

      if state.fail_requests do
        send_json(conn, 503, %{error: "simulated_failure", node: state.id})
      else
        username = conn.body_params["username"] || conn.body_params["email"]
        password = conn.body_params["password"]

        if is_binary(username) and username != "" and is_binary(password) and password not in ["", "wrong"] do
          user = %{"id" => "user-42", "username" => username, "role" => "member"}
          jwt = build_mock_jwt(user)

          send_json(conn, 200, %{
            token: jwt,
            user: user,
            served_by: state.id
          })
        else
          send_json(conn, 401, %{error: "invalid_credentials", served_by: state.id})
        end
      end
    end

    get "/profile" do
      with_sim_checks(conn, fn conn, state ->
        user = decode_bearer_claims(conn)

        send_json(conn, 200, %{
          id: user["id"] || "user-42",
          username: user["username"] || "demo",
          tier: "pro",
          served_by: state.id,
          request_count: state.request_count
        })
      end)
    end

    get "/orders" do
      with_sim_checks(conn, fn conn, state ->
        user = decode_bearer_claims(conn)

        send_json(conn, 200, %{
          user_id: user["id"] || "user-42",
          items: [
            %{id: "ord-101", total: 49.50, status: "shipped"},
            %{id: "ord-102", total: 19.00, status: "processing"}
          ],
          served_by: state.id,
          request_count: state.request_count
        })
      end)
    end

    match _ do
      with_sim_checks(conn, fn conn, state ->
        send_json(conn, 200, %{
          service: state.service,
          served_by: state.id,
          method: conn.method,
          path: conn.request_path,
          query: conn.query_string,
          request_count: state.request_count,
          forwarded_user: %{
            id: conn |> get_req_header("x-user-id") |> List.first(),
            name: conn |> get_req_header("x-user-name") |> List.first(),
            role: conn |> get_req_header("x-user-role") |> List.first()
          }
        })
      end)
    end

    defp with_sim_checks(conn, fun) do
      state = NodeState.bump_requests(conn.assigns.sim_agent)
      maybe_delay(conn, state)

      cond do
        state.fail_requests ->
          send_json(conn, 503, %{error: "simulated_failure", served_by: state.id})

        not has_bearer_token?(conn) ->
          send_json(conn, 401, %{error: "missing_bearer_token", served_by: state.id})

        true ->
          fun.(conn, state)
      end
    end

    defp has_bearer_token?(conn) do
      case get_req_header(conn, "authorization") do
        ["Bearer " <> token | _] -> token != ""
        _ -> false
      end
    end

    defp decode_bearer_claims(conn) do
      with ["Bearer " <> jwt | _] <- get_req_header(conn, "authorization"),
           [_, payload_b64, _] <- String.split(jwt, "."),
           {:ok, json} <- Base.url_decode64(payload_b64, padding: false),
           {:ok, claims} <- Jason.decode(json) do
        claims
      else
        _ -> %{}
      end
    end

    defp maybe_delay(conn, state) do
      conn = fetch_query_params(conn)

      delay =
        case conn.query_params["delay_ms"] do
          nil -> state.delay_ms
          val -> String.to_integer(val)
        end

      if delay > 0, do: Process.sleep(delay)
    end

    defp build_mock_jwt(claims) do
      header = Base.url_encode64(~s({"alg":"HS256","typ":"JWT"}), padding: false)
      payload = claims |> Jason.encode!() |> Base.url_encode64(padding: false)
      "#{header}.#{payload}.mock-signature"
    end

    defp maybe_put_bool(map, key, val) when is_boolean(val), do: Map.put(map, key, val)
    defp maybe_put_bool(map, _key, _val), do: map

    defp maybe_put_int(map, key, val) when is_integer(val) and val >= 0, do: Map.put(map, key, val)
    defp maybe_put_int(map, _key, _val), do: map

    defp send_json(conn, status, data) do
      conn
      |> put_resp_content_type("application/json")
      |> send_resp(status, Jason.encode!(data))
    end
  end

  @doc """
  Starts a single simulated microservice node (pass `port: 0` for an ephemeral port).
  Returns `{:ok, %{id: id, base_url: url, port: actual_port, server_pid: pid, agent: agent}}`.
  """
  @spec start_node(keyword()) :: {:ok, map()}
  def start_node(opts) do
    id = Keyword.fetch!(opts, :id)
    service = Keyword.get(opts, :service, :generic)
    port = Keyword.get(opts, :port, 0)

    {:ok, agent} =
      NodeState.start_link(
        id: id,
        service: service,
        healthy: Keyword.get(opts, :healthy, true),
        fail_requests: Keyword.get(opts, :fail_requests, false),
        delay_ms: Keyword.get(opts, :delay_ms, 0)
      )

    {:ok, server_pid} =
      Bandit.start_link(
        plug: {NodePlug, agent: agent},
        port: port,
        ip: {127, 0, 0, 1},
        startup_log: false
      )

    {:ok, {_ip, actual_port}} = ThousandIsland.listener_info(server_pid)

    {:ok,
     %{
       id: id,
       service: service,
       port: actual_port,
       base_url: "http://127.0.0.1:#{actual_port}",
       server_pid: server_pid,
       agent: agent
     }}
  end

  @doc """
  Stops a simulated microservice node cleanly.
  """
  @spec stop_node(map()) :: :ok
  def stop_node(%{server_pid: server_pid, agent: agent}) do
    # Nodes are linked to their starter (e.g. an ExUnit test process), so by the
    # time `on_exit` callbacks run they may already be shutting down. Stopping is
    # therefore best-effort and tolerates processes that exit concurrently.
    safe_stop(server_pid, &Supervisor.stop(&1, :normal))
    safe_stop(agent, &Agent.stop(&1, :normal))
    :ok
  end

  defp safe_stop(pid, stop_fun) do
    if Process.alive?(pid) do
      try do
        stop_fun.(pid)
      catch
        :exit, _reason -> :ok
      end
    end

    :ok
  end

  @doc """
  Updates runtime behavior (`healthy`, `fail_requests`, `delay_ms`) on a simulated node.
  """
  @spec control_node(map(), map()) :: :ok
  def control_node(%{agent: agent}, attrs) when is_map(attrs) do
    NodeState.update(agent, attrs)
  end

  @doc """
  Starts all nodes configured under `:wanaka_bff, :services`.
  """
  @spec start_configured_cluster() :: [map()]
  def start_configured_cluster do
    services = Application.get_env(:wanaka_bff, :services, [])

    for {service, opts} <- services,
        node <- Keyword.get(opts, :nodes, []) do
      uri = URI.parse(node.base_url)
      {:ok, started} = start_node(id: node.id, service: service, port: uri.port)
      started
    end
  end
end
