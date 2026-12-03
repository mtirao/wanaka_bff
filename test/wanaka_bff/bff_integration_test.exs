defmodule WanakaBff.BffIntegrationTest do
  use ExUnit.Case, async: false
  import Plug.Test
  import Plug.Conn

  alias WanakaBff.Auth.SessionStore
  alias WanakaBff.Cache.Store, as: CacheStore
  alias WanakaBff.Endpoint
  alias WanakaBff.LB.Pool
  alias WanakaBff.Middleware.{AuthPlug, RateLimiter}
  alias WanakaBff.Simulator

  @endpoint_opts Endpoint.init([])

  setup do
    SessionStore.clear_all()
    CacheStore.clear()
    RateLimiter.reset()

    {:ok, auth1} = Simulator.start_node(id: "auth-1", service: :auth, port: 0)
    {:ok, users1} = Simulator.start_node(id: "users-1", service: :users, port: 0)
    {:ok, users2} = Simulator.start_node(id: "users-2", service: :users, port: 0)
    {:ok, orders1} = Simulator.start_node(id: "orders-1", service: :orders, port: 0)

    :ok =
      Pool.register_service(:auth,
        start_health_checker: false,
        nodes: [%{id: auth1.id, base_url: auth1.base_url}]
      )

    :ok =
      Pool.register_service(:users,
        start_health_checker: false,
        nodes: [
          %{id: users1.id, base_url: users1.base_url},
          %{id: users2.id, base_url: users2.base_url}
        ]
      )

    :ok =
      Pool.register_service(:orders,
        start_health_checker: false,
        nodes: [%{id: orders1.id, base_url: orders1.base_url}]
      )

    on_exit(fn ->
      Pool.unregister_service(:auth)
      Pool.unregister_service(:users)
      Pool.unregister_service(:orders)
      Simulator.stop_node(auth1)
      Simulator.stop_node(users1)
      Simulator.stop_node(users2)
      Simulator.stop_node(orders1)
    end)

    %{orders1: orders1, users1: users1, users2: users2}
  end

  defp login!(username) do
    login =
      conn(:post, "/api/auth/login", Jason.encode!(%{username: username, password: "secret"}))
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call(@endpoint_opts)

    assert login.status == 200
    login.resp_cookies[AuthPlug.cookie_name()].value
  end

  defp authed(method, path, cookie) do
    conn(method, path)
    |> put_req_cookie(AuthPlug.cookie_name(), cookie)
    |> Endpoint.call(@endpoint_opts)
  end

  test "full BFF auth, dashboard aggregation + caching, round-robin proxy, and logout flow" do
    # 1. Protected routes reject unauthenticated requests
    unauth = conn(:get, "/api/auth/me") |> Endpoint.call(@endpoint_opts)
    assert unauth.status == 401

    # 2. Invalid credentials forwarded from auth microservice
    bad_login =
      conn(:post, "/api/auth/login", Jason.encode!(%{username: "alice", password: "wrong"}))
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call(@endpoint_opts)

    assert bad_login.status == 401

    # 3. Valid login stores JWT server-side in ETS and sets HttpOnly cookie (no raw JWT returned)
    login =
      conn(:post, "/api/auth/login", Jason.encode!(%{username: "alice", password: "secret"}))
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call(@endpoint_opts)

    assert login.status == 200
    login_body = Jason.decode!(login.resp_body)
    assert login_body["user"]["username"] == "alice"
    refute Map.has_key?(login_body, "token")

    cookie = login.resp_cookies[AuthPlug.cookie_name()]
    assert cookie.http_only == true
    session_cookie_val = cookie.value

    # 4. /api/auth/me works with session cookie
    me =
      conn(:get, "/api/auth/me")
      |> put_req_cookie(AuthPlug.cookie_name(), session_cookie_val)
      |> Endpoint.call(@endpoint_opts)

    assert me.status == 200
    assert Jason.decode!(me.resp_body)["user"]["username"] == "alice"

    # 5. /api/bff/dashboard aggregates users + orders concurrently and caches result
    dash1 =
      conn(:get, "/api/bff/dashboard")
      |> put_req_cookie(AuthPlug.cookie_name(), session_cookie_val)
      |> Endpoint.call(@endpoint_opts)

    assert dash1.status == 200
    assert get_resp_header(dash1, "x-cache") == ["MISS"]
    d1_body = Jason.decode!(dash1.resp_body)
    assert d1_body["degraded"] == false
    assert d1_body["profile"]["username"] == "alice"
    assert length(d1_body["orders"]["items"]) == 2

    dash2 =
      conn(:get, "/api/bff/dashboard")
      |> put_req_cookie(AuthPlug.cookie_name(), session_cookie_val)
      |> Endpoint.call(@endpoint_opts)

    assert dash2.status == 200
    assert get_resp_header(dash2, "x-cache") == ["HIT"]

    # 6. /api/services/users/profile rotates across users-1 and users-2 via Round Robin
    p1 =
      conn(:get, "/api/services/users/profile")
      |> put_req_cookie(AuthPlug.cookie_name(), session_cookie_val)
      |> Endpoint.call(@endpoint_opts)

    p2 =
      conn(:get, "/api/services/users/profile")
      |> put_req_cookie(AuthPlug.cookie_name(), session_cookie_val)
      |> Endpoint.call(@endpoint_opts)

    assert p1.status == 200
    assert p2.status == 200
    # The dashboard call above already advanced the users round-robin counter,
    # so assert rotation rather than a fixed starting node.
    [b1] = get_resp_header(p1, "x-upstream-backend")
    [b2] = get_resp_header(p2, "x-upstream-backend")
    assert Enum.sort([b1, b2]) == ["users-1", "users-2"]

    # 7. /internal/lb/status exposes live topology and cache metrics
    status = conn(:get, "/internal/lb/status") |> Endpoint.call(@endpoint_opts)
    assert status.status == 200
    status_body = Jason.decode!(status.resp_body)
    assert status_body["cache"]["hits"] == 1
    assert status_body["services"]["users"]["total_count"] == 2

    # 8. Logout invalidates the ETS session
    logout =
      conn(:post, "/api/auth/logout")
      |> put_req_cookie(AuthPlug.cookie_name(), session_cookie_val)
      |> Endpoint.call(@endpoint_opts)

    assert logout.status == 200

    after_logout =
      conn(:get, "/api/auth/me")
      |> put_req_cookie(AuthPlug.cookie_name(), session_cookie_val)
      |> Endpoint.call(@endpoint_opts)

    assert after_logout.status == 401
  end

  test "dashboard degrades gracefully when orders microservice fails", %{orders1: orders1} do
    Simulator.control_node(orders1, %{fail_requests: true})

    login =
      conn(:post, "/api/auth/login", Jason.encode!(%{username: "bob", password: "secret"}))
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call(@endpoint_opts)

    session_cookie_val = login.resp_cookies[AuthPlug.cookie_name()].value

    dash =
      conn(:get, "/api/bff/dashboard")
      |> put_req_cookie(AuthPlug.cookie_name(), session_cookie_val)
      |> Endpoint.call(@endpoint_opts)

    assert dash.status == 200
    body = Jason.decode!(dash.resp_body)
    assert body["degraded"] == true
    assert body["profile"]["username"] == "bob"
    assert body["orders"] == []
    assert Map.has_key?(body["errors"], "orders")
  end

  test "proxy forwards session user identity headers downstream" do
    cookie = login!("carol")

    resp =
      conn(:get, "/api/services/users/whoami")
      # Client-supplied identity headers must never reach upstream services
      |> put_req_header("x-user-id", "spoofed")
      |> put_req_cookie(AuthPlug.cookie_name(), cookie)
      |> Endpoint.call(@endpoint_opts)

    assert resp.status == 200

    assert Jason.decode!(resp.resp_body)["forwarded_user"] == %{
             "id" => "user-42",
             "name" => "carol",
             "role" => "member"
           }
  end

  test "opt-in proxy caching is user-scoped, GET-only, and cleared on logout", ctx do
    :ok =
      Pool.register_service(:users,
        start_health_checker: false,
        cache: [ttl_ms: 5_000, scope: :user],
        nodes: [
          %{id: ctx.users1.id, base_url: ctx.users1.base_url},
          %{id: ctx.users2.id, base_url: ctx.users2.base_url}
        ]
      )

    cookie = login!("dave")

    miss = authed(:get, "/api/services/users/items?page=1", cookie)
    assert miss.status == 200
    assert get_resp_header(miss, "x-cache") == ["MISS"]

    hit = authed(:get, "/api/services/users/items?page=1", cookie)
    assert get_resp_header(hit, "x-cache") == ["HIT"]
    assert hit.resp_body == miss.resp_body

    # Different query string is a different cache entry
    other = authed(:get, "/api/services/users/items?page=2", cookie)
    assert get_resp_header(other, "x-cache") == ["MISS"]

    # Dashboard entry is user-scoped too
    dash = authed(:get, "/api/bff/dashboard", cookie)
    assert get_resp_header(dash, "x-cache") == ["MISS"]
    assert CacheStore.stats().entries == 3

    # Logout drops every cached entry for that user
    assert authed(:post, "/api/auth/logout", cookie).status == 200
    assert CacheStore.stats().entries == 0
  end

  test "proxied writes clear the service's cached GETs for every user", ctx do
    :ok =
      Pool.register_service(:users,
        start_health_checker: false,
        cache: [ttl_ms: 5_000, scope: :user],
        nodes: [
          %{id: ctx.users1.id, base_url: ctx.users1.base_url},
          %{id: ctx.users2.id, base_url: ctx.users2.base_url}
        ]
      )

    frank = login!("frank")
    grace = login!("grace")

    # The simulator gives every login the id "user-42", so seed an entry owned
    # by a different user to prove writes clear other users' entries too.
    CacheStore.put(CacheStore.user_key("other-user", "/api/services/users/items", ""), :stale)
    # Entries outside the users service (incl. a lookalike prefix) must survive
    CacheStore.put(CacheStore.public_key("/api/services/users2/items"), :keep)
    dash = authed(:get, "/api/bff/dashboard", grace)
    assert get_resp_header(dash, "x-cache") == ["MISS"]

    assert get_resp_header(authed(:get, "/api/services/users/items", frank), "x-cache") == [
             "MISS"
           ]

    assert get_resp_header(authed(:get, "/api/services/users/items", frank), "x-cache") == ["HIT"]
    assert get_resp_header(authed(:get, "/api/services/users", frank), "x-cache") == ["MISS"]

    # A write is never cached and clears every cached users GET, for all users
    for method <- [:post, :put, :patch, :delete] do
      authed(:get, "/api/services/users/items", frank)
      write = authed(method, "/api/services/users/items", frank)
      assert write.status == 200
      assert get_resp_header(write, "x-cache") == []

      assert CacheStore.get(CacheStore.user_key("user-42", "/api/services/users/items", "")) ==
               :miss
    end

    assert CacheStore.get(CacheStore.user_key("user-42", "/api/services/users", "")) == :miss

    assert CacheStore.get(CacheStore.user_key("other-user", "/api/services/users/items", "")) ==
             :miss

    assert CacheStore.get(CacheStore.public_key("/api/services/users2/items")) == {:ok, :keep}

    assert {:ok, _} =
             CacheStore.get(CacheStore.user_key("user-42", "/api/bff/dashboard", ""))

    # Next read goes back upstream
    assert get_resp_header(authed(:get, "/api/services/users/items", frank), "x-cache") == [
             "MISS"
           ]
  end

  test "upstream errors on cached proxy routes are passed through, not cached", ctx do
    :ok =
      Pool.register_service(:users,
        start_health_checker: false,
        cache: [ttl_ms: 5_000, scope: :public],
        nodes: [%{id: ctx.users1.id, base_url: ctx.users1.base_url}]
      )

    Simulator.control_node(ctx.users1, %{fail_requests: true})
    cookie = login!("erin")

    failed = authed(:get, "/api/services/users/items", cookie)
    # Single node: the retry finds no sibling, so the real upstream 503 is passed through
    assert failed.status == 503
    assert get_resp_header(failed, "x-cache") == []
    assert CacheStore.stats().entries == 0
  end

  # Logs in like wanaka_authentication (Basic auth, JWT with `sub` = "tenant-<username>").
  defp use_basic_auth(_context) do
    previous = Application.get_env(:wanaka_bff, :auth)

    Application.put_env(:wanaka_bff, :auth,
      service: :auth,
      login_path: "/api/wanaka/accounts/login",
      credentials: :basic
    )

    on_exit(fn ->
      if previous,
        do: Application.put_env(:wanaka_bff, :auth, previous),
        else: Application.delete_env(:wanaka_bff, :auth)
    end)
  end

  describe "Basic-auth login (wanaka_authentication style)" do
    setup :use_basic_auth

    defp basic_login(params) do
      conn(:post, "/api/auth/login", Jason.encode!(params))
      |> put_req_header("content-type", "application/json")
      |> Endpoint.call(@endpoint_opts)
    end

    test "sends Basic credentials, keeps the accesstoken server-side, builds the user from the JWT" do
      login = basic_login(%{username: "alice", password: "secret"})

      assert login.status == 200
      body = Jason.decode!(login.resp_body)
      assert body["user"]["id"] == "tenant-alice"
      assert body["user"]["sub"] == "tenant-alice"
      assert body["user"]["username"] == "alice"
      refute Map.has_key?(body, "accesstoken")

      cookie = login.resp_cookies[AuthPlug.cookie_name()].value
      me = authed(:get, "/api/auth/me", cookie)
      assert me.status == 200
      assert Jason.decode!(me.resp_body)["user"]["id"] == "tenant-alice"
    end

    test "uses `email` as the username when `username` is absent" do
      login = basic_login(%{email: "bob@example.com", password: "secret"})

      assert login.status == 200
      assert Jason.decode!(login.resp_body)["user"]["username"] == "bob@example.com"
    end

    test "passes the auth service's 401 error envelope through" do
      login = basic_login(%{username: "alice", password: "wrong"})

      assert login.status == 401
      assert Jason.decode!(login.resp_body)["errorCode"] == "INVALID_CREDENTIALS"
      assert login.resp_cookies[AuthPlug.cookie_name()] == nil
    end
  end

  describe "GET /api/profile (wanaka_profiles style, served by the simulated users nodes)" do
    setup :use_basic_auth

    defp login_cookie(username) do
      login =
        conn(:post, "/api/auth/login", Jason.encode!(%{username: username, password: "secret"}))
        |> put_req_header("content-type", "application/json")
        |> Endpoint.call(@endpoint_opts)

      assert login.status == 200
      login.resp_cookies[AuthPlug.cookie_name()].value
    end

    test "requires a session" do
      assert (conn(:get, "/api/profile") |> Endpoint.call(@endpoint_opts)).status == 401
    end

    test "returns the profile of the session's JWT subject" do
      resp = authed(:get, "/api/profile", login_cookie("alice"))

      assert resp.status == 200
      profile = Jason.decode!(resp.resp_body)
      assert profile["firstname"] == "Alice"
      assert profile["email"] == "alice@example.com"
      assert [_backend] = get_resp_header(resp, "x-upstream-backend")
    end

    test "passes 404 PROFILE_NOT_FOUND through and keeps the session" do
      cookie = login_cookie("noprofile")
      resp = authed(:get, "/api/profile", cookie)

      assert resp.status == 404
      assert Jason.decode!(resp.resp_body)["errorCode"] == "PROFILE_NOT_FOUND"
      assert authed(:get, "/api/auth/me", cookie).status == 200
    end

    test "an upstream 401 for a live token (e.g. TOKEN_OUTDATED) keeps the session: 502, no login loop" do
      cookie = login_cookie("outdated")
      resp = authed(:get, "/api/profile", cookie)

      assert resp.status == 502
      body = Jason.decode!(resp.resp_body)
      assert body["error"] == "upstream_auth_rejected"
      assert body["upstream"]["errorCode"] == "TOKEN_OUTDATED"
      assert body["message"] =~ "TOKEN_OUTDATED"
      assert resp.resp_cookies[AuthPlug.cookie_name()] == nil
      assert authed(:get, "/api/auth/me", cookie).status == 200
    end

    test "an upstream 401 for an expired token ends the BFF session" do
      cookie = login_cookie("expired")
      resp = authed(:get, "/api/profile", cookie)

      assert resp.status == 401
      body = Jason.decode!(resp.resp_body)
      assert body["error"] == "session_expired"
      assert body["upstream"]["errorCode"] == "TOKEN_EXPIRED"
      assert resp.resp_cookies[AuthPlug.cookie_name()].max_age == 0
      assert authed(:get, "/api/auth/me", cookie).status == 401
    end

    @profile %{
      "firstname" => "Grace",
      "lastname" => "Hopper",
      "email" => "grace@example.com",
      "cellphone" => "+1 555 0199",
      "phone" => "",
      "gender" => "",
      "address" => "2 Navy Way",
      "city" => "Arlington"
    }

    defp write_profile(method, cookie, body) do
      conn(method, "/api/profile", Jason.encode!(body))
      |> put_req_header("content-type", "application/json")
      |> put_req_cookie(AuthPlug.cookie_name(), cookie)
      |> Endpoint.call(@endpoint_opts)
    end

    test "creates a profile for a user without one, then reads it back" do
      cookie = login_cookie("create-#{System.unique_integer([:positive])}-noprofile")
      assert authed(:get, "/api/profile", cookie).status == 404

      # Extra fields are not forwarded (the simulator would still accept them).
      assert write_profile(:post, cookie, Map.put(@profile, "role", "admin")).status == 204

      resp = authed(:get, "/api/profile", cookie)
      assert resp.status == 200
      assert Jason.decode!(resp.resp_body) == @profile
    end

    test "create is 409 when the profile exists; update replaces it" do
      cookie = login_cookie("update-#{System.unique_integer([:positive])}")

      conflict = write_profile(:post, cookie, @profile)
      assert conflict.status == 409
      assert Jason.decode!(conflict.resp_body)["errorCode"] == "PROFILE_ALREADY_EXISTS"

      assert write_profile(:put, cookie, @profile).status == 204
      assert Jason.decode!(authed(:get, "/api/profile", cookie).resp_body)["firstname"] == "Grace"
    end

    test "update is 404 without a profile and 400 for an incomplete body" do
      cookie = login_cookie("upd-#{System.unique_integer([:positive])}-noprofile")
      assert write_profile(:put, cookie, @profile).status == 404

      bad = write_profile(:post, cookie, Map.delete(@profile, "city"))
      assert bad.status == 400
      assert Jason.decode!(bad.resp_body)["errorCode"] == "INVALID_REQUEST_BODY"
    end

    test "writes require a session and an upstream 401 ends it" do
      unauth =
        conn(:put, "/api/profile", Jason.encode!(@profile))
        |> put_req_header("content-type", "application/json")
        |> Endpoint.call(@endpoint_opts)

      assert unauth.status == 401

      cookie = login_cookie("expired")
      resp = write_profile(:put, cookie, @profile)
      assert resp.status == 401
      assert Jason.decode!(resp.resp_body)["error"] == "session_expired"
      assert authed(:get, "/api/auth/me", cookie).status == 401
    end
  end
end
