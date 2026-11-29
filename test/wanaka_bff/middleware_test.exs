defmodule WanakaBff.MiddlewareTest do
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias WanakaBff.Auth.SessionStore
  alias WanakaBff.Cache.Store, as: CacheStore
  alias WanakaBff.Middleware.{Cors, RateLimiter}

  setup do
    SessionStore.clear_all()
    CacheStore.clear()
    RateLimiter.reset()
    :ok
  end

  test "SessionStore creates, verifies, rejects tampered tokens, and expires sessions" do
    {:ok, token, _session} = SessionStore.create_session("jwt.abc.123", %{"id" => "u1"}, 5_000)

    assert {:ok, %{jwt: "jwt.abc.123", user: %{"id" => "u1"}}} = SessionStore.get_session(token)
    assert {:error, :invalid} = SessionStore.get_session(token <> "tamper")

    :ok = SessionStore.delete_session(token)
    assert {:error, :not_found} = SessionStore.get_session(token)

    {:ok, short_token, _} = SessionStore.create_session("jwt.short", %{"id" => "u2"}, 15)
    Process.sleep(30)
    assert {:error, :expired} = SessionStore.get_session(short_token)
  end

  test "Cache.Store tracks HIT, MISS, and TTL expiration" do
    assert {:miss, %{v: 1}} = CacheStore.fetch(:k1, 60, fn -> {:ok, %{v: 1}} end)
    assert {:hit, %{v: 1}} = CacheStore.fetch(:k1, 60, fn -> flunk("should not recompute") end)

    stats = CacheStore.stats()
    assert stats.hits == 1
    assert stats.misses == 1

    Process.sleep(80)
    assert {:miss, %{v: 2}} = CacheStore.fetch(:k1, 60, fn -> {:ok, %{v: 2}} end)
  end

  test "RateLimiter enforces token bucket capacity and emits retry headers" do
    prev_cfg = Application.get_env(:wanaka_bff, :rate_limiter)

    on_exit(fn ->
      Application.put_env(:wanaka_bff, :rate_limiter, prev_cfg)
    end)

    Application.put_env(:wanaka_bff, :rate_limiter,
      enabled: true,
      capacity: 2,
      refill_per_sec: 1.0
    )

    c1 = conn(:get, "/health") |> RateLimiter.call([])
    assert c1.status == nil
    assert get_resp_header(c1, "x-ratelimit-limit") == ["2"]
    assert get_resp_header(c1, "x-ratelimit-remaining") == ["1"]

    c2 = conn(:get, "/health") |> RateLimiter.call([])
    assert c2.status == nil
    assert get_resp_header(c2, "x-ratelimit-remaining") == ["0"]

    c3 = conn(:get, "/health") |> RateLimiter.call([])
    assert c3.halted
    assert c3.status == 429
    assert get_resp_header(c3, "retry-after") != []
  end

  test "Cors sets credentialed headers for allowed React origin and handles OPTIONS preflight" do
    c =
      conn(:options, "/api/auth/me")
      |> put_req_header("origin", "http://localhost:5173")
      |> Cors.call([])

    assert c.halted
    assert c.status == 204
    assert get_resp_header(c, "access-control-allow-origin") == ["http://localhost:5173"]
    assert get_resp_header(c, "access-control-allow-credentials") == ["true"]
  end

  test "Cache.Store coalesces concurrent misses into a single loader call" do
    calls = :counters.new(1, [])

    loader = fn ->
      :counters.add(calls, 1, 1)
      Process.sleep(100)
      {:ok, :fresh}
    end

    tasks = for _ <- 1..5, do: Task.async(fn -> CacheStore.fetch(:dedup, 1_000, loader) end)
    results = Task.await_many(tasks)

    assert :counters.get(calls, 1) == 1
    assert Enum.all?(results, &(&1 == {:miss, :fresh}))
    assert CacheStore.stats().misses == 1
    assert CacheStore.stats().coalesced == 4
    assert {:hit, :fresh} = CacheStore.fetch(:dedup, 1_000, fn -> flunk("cached") end)
  end

  test "Cache.Store shares loader errors with waiters without caching them" do
    loader = fn ->
      Process.sleep(50)
      {:error, :boom}
    end

    results =
      for(_ <- 1..3, do: Task.async(fn -> CacheStore.fetch(:err_key, 1_000, loader) end))
      |> Task.await_many()

    assert Enum.all?(results, &(&1 == {:error, :boom}))
    assert CacheStore.stats().entries == 0
  end

  test "Cache.Store waiters take over when the leader process dies" do
    parent = self()

    leader =
      spawn(fn ->
        CacheStore.fetch(:crash_key, 1_000, fn ->
          send(parent, :leading)
          Process.sleep(:infinity)
        end)
      end)

    assert_receive :leading

    waiter =
      Task.async(fn -> CacheStore.fetch(:crash_key, 1_000, fn -> {:ok, :recovered} end) end)

    # Give the waiter time to queue behind the leader, then kill the leader
    Process.sleep(50)
    Process.exit(leader, :kill)

    assert Task.await(waiter) == {:miss, :recovered}
  end

  test "Cache.Store invalidate_user only drops that user's entries" do
    CacheStore.put(CacheStore.user_key("u1", "/a"), 1)
    CacheStore.put(CacheStore.user_key("u1", "/b", "x=1"), 2)
    CacheStore.put(CacheStore.user_key("u2", "/a"), 3)
    CacheStore.put(CacheStore.public_key("/a"), 4)

    :ok = CacheStore.invalidate_user("u1")

    assert CacheStore.get(CacheStore.user_key("u1", "/a")) == :miss
    assert CacheStore.get(CacheStore.user_key("u1", "/b", "x=1")) == :miss
    assert CacheStore.get(CacheStore.user_key("u2", "/a")) == {:ok, 3}
    assert CacheStore.get(CacheStore.public_key("/a")) == {:ok, 4}
  end
end
