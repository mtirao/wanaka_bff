defmodule WanakaBff.Auth.SessionStore do
  @moduledoc """
  Server-side ETS session store for the BFF token-handler pattern.

  Stores downstream JWTs and user metadata in ETS keyed by a cryptographic
  random `session_id`, while issuing HMAC-SHA256 signed cookies to the React
  client so raw JWTs never leave the server.
  """

  use GenServer

  @table :wanaka_sessions

  @type session :: %{
          session_id: String.t(),
          jwt: String.t(),
          user: map(),
          expires_at_ms: integer()
        }

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc """
  Creates a new ETS session and returns `{:ok, signed_cookie_token, session}`.
  """
  @spec create_session(String.t(), map(), pos_integer() | nil) ::
          {:ok, String.t(), session()}
  def create_session(jwt, user, ttl_ms \\ nil) when is_binary(jwt) and is_map(user) do
    session_id = :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
    effective_ttl = ttl_ms || session_opt(:ttl_ms, 3_600_000)
    expires_at_ms = System.system_time(:millisecond) + effective_ttl

    session = %{
      session_id: session_id,
      jwt: jwt,
      user: user,
      expires_at_ms: expires_at_ms
    }

    :ets.insert(@table, {session_id, session})
    {:ok, sign_session_id(session_id), session}
  end

  @doc """
  Verifies a signed cookie token and fetches the active ETS session.
  """
  @spec get_session(String.t()) :: {:ok, session()} | {:error, :invalid | :not_found | :expired}
  def get_session(signed_token) when is_binary(signed_token) do
    with {:ok, session_id} <- verify_signed_token(signed_token),
         [{^session_id, session}] <- :ets.lookup(@table, session_id) do
      if System.system_time(:millisecond) < session.expires_at_ms do
        {:ok, session}
      else
        :ets.delete(@table, session_id)
        {:error, :expired}
      end
    else
      [] -> {:error, :not_found}
      {:error, _} = err -> err
    end
  end

  def get_session(_), do: {:error, :invalid}

  @doc """
  Deletes a session by its signed cookie token.
  """
  @spec delete_session(String.t() | nil) :: :ok
  def delete_session(signed_token) when is_binary(signed_token) do
    case verify_signed_token(signed_token) do
      {:ok, session_id} ->
        :ets.delete(@table, session_id)
        :ok

      {:error, _} ->
        :ok
    end
  end

  def delete_session(_), do: :ok

  @doc """
  Removes all sessions (used in tests).
  """
  @spec clear_all() :: :ok
  def clear_all do
    if :ets.whereis(@table) != :undefined, do: :ets.delete_all_objects(@table)
    :ok
  end

  @doc """
  Returns the current number of stored sessions.
  """
  @spec count() :: non_neg_integer()
  def count do
    if :ets.whereis(@table) == :undefined, do: 0, else: :ets.info(@table, :size)
  end

  @doc """
  Signs a session ID using HMAC-SHA256.
  """
  @spec sign_session_id(String.t()) :: String.t()
  def sign_session_id(session_id) do
    sig = compute_mac(session_id)
    session_id <> "." <> sig
  end

  @doc """
  Verifies an HMAC-SHA256 signed session token using constant-time comparison.
  """
  @spec verify_signed_token(String.t()) :: {:ok, String.t()} | {:error, :invalid}
  def verify_signed_token(token) when is_binary(token) do
    case String.split(token, ".", parts: 2) do
      [session_id, provided_sig] when session_id != "" and provided_sig != "" ->
        expected_sig = compute_mac(session_id)

        if Plug.Crypto.secure_compare(expected_sig, provided_sig) do
          {:ok, session_id}
        else
          {:error, :invalid}
        end

      _ ->
        {:error, :invalid}
    end
  end

  # --- GenServer Callbacks ---

  @impl true
  def init(_opts) do
    :ets.new(@table, [:named_table, :set, :public, read_concurrency: true])
    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    now_ms = System.system_time(:millisecond)

    @table
    |> :ets.tab2list()
    |> Enum.each(fn {session_id, session} ->
      if now_ms >= session.expires_at_ms, do: :ets.delete(@table, session_id)
    end)

    schedule_sweep()
    {:noreply, state}
  end

  defp schedule_sweep do
    interval = session_opt(:sweep_interval_ms, 60_000)
    Process.send_after(self(), :sweep, interval)
  end

  defp compute_mac(session_id) do
    secret = session_opt(:secret_key_base, "fallback-secret")

    :crypto.mac(:hmac, :sha256, secret, session_id)
    |> Base.url_encode64(padding: false)
  end

  defp session_opt(key, default) do
    :wanaka_bff
    |> Application.get_env(:session, [])
    |> Keyword.get(key, default)
  end
end
