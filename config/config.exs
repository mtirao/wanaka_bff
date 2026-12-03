import Config

config :wanaka_bff,
  port: 4000,
  start_server: true,
  cors_allowed_origins: ["http://localhost:5173", "http://127.0.0.1:5173"],
  session: [
    cookie_name: "wanaka_session",
    secret_key_base:
      "dev-only-secret-change-in-production-at-least-64-bytes-long-0123456789abcdef",
    ttl_ms: 3_600_000,
    sweep_interval_ms: 60_000,
    secure: false,
    same_site: "Lax"
  ],
  rate_limiter: [
    enabled: true,
    capacity: 60,
    refill_per_sec: 10.0,
    sweep_interval_ms: 60_000
  ],
  cache: [
    default_ttl_ms: 15_000,
    sweep_interval_ms: 30_000,
    # Max time a request waits for another request already loading the same key
    inflight_timeout_ms: 30_000
  ],
  auth: [
    service: :auth,
    login_path: "/login"
  ],
  # GET /api/profile is served from this service/path. The simulated `users`
  # nodes mimic wanaka_profiles; config/dev.exs points it at the real service.
  profile: [
    service: :users,
    path: "/api/wanaka/profile/me"
  ],
  # /api/assets, /api/expenses, /api/preferences and /api/net-worth are served
  # from this service (wanaka_financial in dev; a simulated node otherwise).
  finance: [service: :financial],
  # Exchange rates for /api/fx/rates and the net-worth summary: units of each
  # currency per 1 USD. Fixed sample values, NOT market data.
  fx: [
    source: "Sample rates (BFF config)",
    per_usd: %{
      "USD" => 1.0,
      "EUR" => 0.92,
      "GBP" => 0.79,
      "ARS" => 1050.0,
      "BRL" => 5.4,
      "MXN" => 18.5,
      "CAD" => 1.38,
      "AUD" => 1.52,
      "CHF" => 0.88,
      "JPY" => 150.0
    }
  ],
  lb: [
    default_strategy: WanakaBff.LB.Strategy.RoundRobin,
    health_check_interval_ms: 5_000,
    health_check_timeout_ms: 1_500,
    healthy_threshold: 2,
    unhealthy_threshold: 2,
    circuit_failure_threshold: 3,
    circuit_cooldown_ms: 10_000,
    # Concurrent requests allowed to a :half_open backend while it proves recovery
    half_open_max_probes: 1,
    request_timeout_ms: 5_000,
    max_retries: 2,
    ewma_alpha: 0.3
  ],
  services: [
    auth: [
      strategy: WanakaBff.LB.Strategy.RoundRobin,
      health_path: "/health",
      nodes: [
        %{id: "auth-1", base_url: "http://127.0.0.1:4101", weight: 1},
        %{id: "auth-2", base_url: "http://127.0.0.1:4102", weight: 1}
      ]
    ],
    users: [
      strategy: WanakaBff.LB.Strategy.RoundRobin,
      health_path: "/health",
      # Optional: cache successful proxied GETs (/api/services/users/*).
      # scope: :user caches per session user; :public shares one entry for everyone.
      # cache: [ttl_ms: 5_000, scope: :user],
      nodes: [
        %{id: "users-1", base_url: "http://127.0.0.1:4201", weight: 1},
        %{id: "users-2", base_url: "http://127.0.0.1:4202", weight: 1}
      ]
    ],
    # Simulated wanaka_financial: read-only sample assets/valuations (see Simulator).
    financial: [
      strategy: WanakaBff.LB.Strategy.RoundRobin,
      health_path: "/health",
      nodes: [
        %{id: "financial-1", base_url: "http://127.0.0.1:4401", weight: 1}
      ]
    ],
    orders: [
      strategy: WanakaBff.LB.Strategy.RoundRobin,
      health_path: "/health",
      nodes: [
        %{id: "orders-1", base_url: "http://127.0.0.1:4301", weight: 1},
        %{id: "orders-2", base_url: "http://127.0.0.1:4302", weight: 1}
      ]
    ]
  ]

import_config "#{config_env()}.exs"
