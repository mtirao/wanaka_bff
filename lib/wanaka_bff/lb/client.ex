defmodule WanakaBff.LB.Client do
  @moduledoc """
  Load-balanced REST HTTP client powered by `WanakaBff.LB.Pool` and `WanakaBff.Finch`.

  Responsibilities:
  - Selects an eligible backend using the service's configured LB strategy.
  - Leases connection slots via `Pool.acquire/2` / `Pool.release/1` (`try ... after`, backed
    by `WanakaBff.LB.LeaseMonitor` for callers that are killed mid-request).
  - Allows only a limited number of concurrent probes to `:half_open` backends.
  - Measures latency and feeds success/failure signals to the circuit breaker.
  - Retries idempotent methods (`GET`, `HEAD`, `OPTIONS`) on connection errors or 502/503/504,
    excluding already-attempted nodes for that request.
  """

  alias WanakaBff.LB.Pool

  @idempotent_methods [:get, :head, :options]
  @retryable_statuses [502, 503, 504]

  @type response :: %{
          status: non_neg_integer(),
          headers: [{String.t(), String.t()}],
          body: binary(),
          backend_id: String.t(),
          latency_ms: float()
        }

  @doc """
  Dispatches an HTTP request to `service` via the load balancer.
  """
  @spec request(atom(), atom(), String.t(), keyword()) ::
          {:ok, response()} | {:error, term()}
  def request(service, method, path, opts \\ []) when is_atom(service) and is_atom(method) do
    max_retries =
      Keyword.get(opts, :max_retries, lb_opt(:max_retries, 2))

    attempts_allowed =
      if method in @idempotent_methods, do: 1 + max_retries, else: 1

    req = %{service: service, method: method, path: path, opts: opts}
    do_request(req, MapSet.new(), attempts_allowed, nil)
  end

  # `last_outcome` is the result of the previous attempt (`{:ok, response}` for a
  # retryable 502/503/504, `{:error, reason}` for a transport error). When no
  # untried backend is left, it is returned as-is so callers see the real
  # upstream status instead of a synthetic error.
  defp do_request(_req, _tried, 0, last_outcome) do
    last_outcome || {:error, :max_retries_exceeded}
  end

  defp do_request(req, tried_ids, attempts_left, last_outcome) do
    case Pool.select_backend(req.service, MapSet.to_list(tried_ids)) do
      {:error, :no_healthy_backends} when last_outcome != nil ->
        last_outcome

      {:error, reason} ->
        {:error, reason}

      {:ok, backend} ->
        next_tried = MapSet.put(tried_ids, backend.id)

        case Pool.acquire(req.service, backend) do
          {:error, :half_open_probe_in_flight} ->
            # Another request is already probing this recovering node; pick a
            # sibling without spending a retry attempt.
            do_request(req, next_tried, attempts_left, last_outcome)

          {:ok, lease} ->
            handle_dispatch(req, backend, lease, next_tried, attempts_left)
        end
    end
  end

  defp handle_dispatch(req, backend, lease, next_tried, attempts_left) do
    case dispatch_to_backend(lease, backend, req.method, req.path, req.opts) do
      {:ok, %{status: status} = resp} when status in @retryable_statuses ->
        Pool.record_failure(req.service, backend.id, {:http_status, status}, resp.latency_ms)

        if attempts_left > 1 do
          do_request(req, next_tried, attempts_left - 1, {:ok, resp})
        else
          {:ok, resp}
        end

      {:ok, %{status: status} = resp} when status >= 500 ->
        Pool.record_failure(req.service, backend.id, {:http_status, status}, resp.latency_ms)
        {:ok, resp}

      {:ok, resp} ->
        Pool.record_success(req.service, backend.id, resp.latency_ms)
        {:ok, resp}

      {:error, reason, latency_ms} ->
        Pool.record_failure(req.service, backend.id, reason, latency_ms)

        if attempts_left > 1 do
          do_request(req, next_tried, attempts_left - 1, {:error, reason})
        else
          {:error, reason}
        end
    end
  end

  defp dispatch_to_backend(lease, backend, method, path, opts) do
    url = build_url(backend.base_url, path, Keyword.get(opts, :query))
    headers = Keyword.get(opts, :headers, [])
    body = Keyword.get(opts, :body)
    timeout_ms = Keyword.get(opts, :timeout_ms, lb_opt(:request_timeout_ms, 5_000))

    started = System.monotonic_time(:microsecond)

    try do
      method
      |> Finch.build(url, headers, body)
      |> Finch.request(WanakaBff.Finch, receive_timeout: timeout_ms)
      |> case do
        {:ok, %Finch.Response{status: status, headers: resp_headers, body: resp_body}} ->
          latency_ms = elapsed_ms(started)

          {:ok,
           %{
             status: status,
             headers: resp_headers,
             body: resp_body,
             backend_id: backend.id,
             latency_ms: latency_ms
           }}

        {:error, reason} ->
          {:error, reason, elapsed_ms(started)}
      end
    after
      Pool.release(lease)
    end
  end

  defp build_url(base_url, path, nil), do: normalize_url(base_url, path)
  defp build_url(base_url, path, ""), do: normalize_url(base_url, path)

  defp build_url(base_url, path, query) when is_binary(query) do
    normalize_url(base_url, path) <> "?" <> query
  end

  defp build_url(base_url, path, query) when is_list(query) or is_map(query) do
    encoded = URI.encode_query(query)

    if encoded == "",
      do: normalize_url(base_url, path),
      else: normalize_url(base_url, path) <> "?" <> encoded
  end

  defp normalize_url(base_url, path) do
    normalized_path = if String.starts_with?(path, "/"), do: path, else: "/" <> path
    String.trim_trailing(base_url, "/") <> normalized_path
  end

  defp elapsed_ms(started) do
    (System.monotonic_time(:microsecond) - started) / 1000.0
  end

  defp lb_opt(key, default) do
    :wanaka_bff
    |> Application.get_env(:lb, [])
    |> Keyword.get(key, default)
  end
end
