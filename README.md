# WanakaBff

An Elixir/OTP **Backend-for-Frontend (BFF)** with a **from-scratch Layer-7 REST load balancer** designed for a React SPA sitting in front of REST microservices.

## Key Features
- **From-Scratch Load Balancer (`WanakaBff.LB`)**
  - Pluggable `WanakaBff.LB.Strategy` behaviour (configured per service; starts with lock-free `:atomics`-backed `RoundRobin` and stores `weight`, `active_conns`, and `ewma_latency_ms` on `Backend` for future strategies).
  - Active `/health` probing (`HealthChecker`) with healthy/unhealthy hysteresis thresholds.
  - Passive circuit breaker (`:closed` -> `:open` -> `:half_open`) and EWMA latency tracking.
  - Idempotent retries (`GET`, `HEAD`, `OPTIONS`) across healthy sibling nodes on transport errors or `502`/`503`/`504`.
- **BFF Token-Handler Auth (`WanakaBff.Auth.SessionStore`)**
  - `POST /api/auth/login` delegates username/password authentication to your downstream `:auth` REST microservice, stores the returned JWT in ETS, and issues an `HttpOnly; SameSite=Lax` HMAC-signed cookie to React.
  - Authenticated BFF routes automatically attach `Authorization: Bearer <jwt>` to downstream microservice calls.
- **Caching, Rate Limiting & CORS**
  - `WanakaBff.Cache.Store`: ETS TTL cache (`x-cache: HIT | MISS`) for BFF aggregation routes.
  - `WanakaBff.Middleware.RateLimiter`: ETS token-bucket limiter (`429` + `retry-after`, `x-ratelimit-*` headers).
  - `WanakaBff.Middleware.Cors`: Credentialed CORS for local React development (`http://localhost:5173`).
- **Built-in Microservice Simulator (`mix wanaka.sim`)**
  - Local mock `auth`, `users`, and `orders` REST nodes with runtime fault/latency injection for learning and testing.

## Quick Start

1. Fetch dependencies and run tests:
   ```bash
   mix deps.get
   mix test
   ```

2. Terminal 1 — start the simulated REST microservices:
   ```bash
   mix wanaka.sim
   ```

3. Terminal 2 — start `WanakaBff` on port `4000`:
   ```bash
   mix run --no-halt
   ```

4. Inspect live load balancer metrics:
   ```bash
   curl http://localhost:4000/internal/lb/status
   ```

## Connecting Real Microservices
Update `:wanaka_bff, :services` and `:wanaka_bff, :auth` in `config/config.exs` (or add `config/runtime.exs` for environment variables). To add a new load-balancing algorithm later (e.g., Least Connections), implement `WanakaBff.LB.Strategy` and set `strategy: YourModule` per service.
