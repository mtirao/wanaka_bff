import Config

config :logger, level: :warning

config :wanaka_bff,
  start_server: false,
  services: [],
  rate_limiter: [
    enabled: true,
    capacity: 100,
    refill_per_sec: 100.0,
    sweep_interval_ms: 60_000
  ],
  lb: [
    default_strategy: WanakaBff.LB.Strategy.RoundRobin,
    health_check_interval_ms: 60_000,
    health_check_timeout_ms: 500,
    healthy_threshold: 2,
    unhealthy_threshold: 2,
    circuit_failure_threshold: 2,
    circuit_cooldown_ms: 200,
    request_timeout_ms: 1_500,
    max_retries: 2,
    ewma_alpha: 0.3
  ]
