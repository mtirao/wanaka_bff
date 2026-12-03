import Config

config :logger, level: :info

# PORT=4010 mix run --no-halt runs a second BFF next to one on :4000.
config :wanaka_bff, port: String.to_integer(System.get_env("PORT", "4000"))

# Auth upstream: the real wanaka_authentication service (Haskell, default
# http://127.0.0.1:3001, override with WANAKA_AUTH_URL). Its login is
# `GET /api/wanaka/accounts/login` with HTTP Basic credentials, returning
# `{"accesstoken": <JWT>, ...}`. `/api/wanaka/openapi.json` is its only public
# route that needs no database, so it doubles as the health check.
#
# Profiles: the real wanaka_profiles service (Haskell, default
# http://127.0.0.1:3002, override with WANAKA_PROFILES_URL), serving
# `GET /api/wanaka/profile/me` for the JWT's `sub`. It only accepts JWTs from
# wanaka_authentication, so it is switched together with auth.
#
# Financial: the real wanaka_financial service (see `financial` below); it also
# only accepts real auth JWTs.
#
# Set WANAKA_AUTH=sim to use the simulated auth nodes (4101/4102), the
# simulated profile route on the users nodes and the simulated financial node
# (4401, read-only sample data) instead.
if System.get_env("WANAKA_AUTH") != "sim" do
  config :wanaka_bff,
    profile: [service: :profiles, path: "/api/wanaka/profile/me"],
    auth: [
      service: :auth,
      login_path: "/api/wanaka/accounts/login",
      credentials: :basic
    ],
    services: [
      auth: [
        # No periodic probing: with one node there is nothing to fail over to, and
        # probing every 5 s floods the service's request log with openapi.json
        # calls. Failures are still caught per request by the circuit breaker.
        # To re-enable, set start_health_checker: true (and e.g.
        # health_check_interval_ms: 60_000).
        start_health_checker: false,
        health_path: "/api/wanaka/openapi.json",
        nodes: [
          %{
            id: "wanaka-auth-1",
            base_url: System.get_env("WANAKA_AUTH_URL", "http://127.0.0.1:3001"),
            weight: 1,
            external: true
          }
        ]
      ],
      # wanaka_financial (Haskell, default http://127.0.0.1:3003, override with
      # WANAKA_FINANCIAL_URL): assets/debts, valuations, expenses, preferences.
      financial: [
        strategy: WanakaBff.LB.Strategy.RoundRobin,
        start_health_checker: false,
        health_path: "/api/wanaka/openapi.json",
        nodes: [
          %{
            id: "wanaka-financial-1",
            base_url: System.get_env("WANAKA_FINANCIAL_URL", "http://127.0.0.1:3003"),
            weight: 1,
            external: true
          }
        ]
      ],
      profiles: [
        strategy: WanakaBff.LB.Strategy.RoundRobin,
        start_health_checker: false,
        health_path: "/api/wanaka/openapi.json",
        nodes: [
          %{
            id: "wanaka-profiles-1",
            base_url: System.get_env("WANAKA_PROFILES_URL", "http://127.0.0.1:3002"),
            weight: 1,
            external: true
          }
        ]
      ]
    ]
end
