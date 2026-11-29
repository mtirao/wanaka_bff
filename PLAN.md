# Implementation Plan: WanakaBff (Elixir/OTP BFF & From-Scratch Load Balancer)

## Goal Description
Build **`WanakaBff`** at `/Users/mtirao/Workspace/elixir/wanaka_bff`: a Backend-for-Frontend (BFF) for a React SPA written in **Elixir/OTP**, paired with a **from-scratch Layer-7 REST load balancer**.

The project deliberately avoids black-box proxy/LB frameworks so every core load-balancing and BFF mechanic is implemented transparently using BEAM/OTP primitives (`GenServer`, `Supervisor`, `ETS`, `:atomics`, `Task.async_stream`, and `Plug`/`Bandit` for raw HTTP transport).

### Architecture Overview
```mermaid
flowchart LR
  React["React SPA"] -->|"HTTPS / Cookies"| Bandit["Bandit + Plug Pipeline"]
  subgraph BFF["WanakaBff (Elixir / OTP)"]
    Bandit --> CORS["CORS + RequestId"]
    CORS --> RL["Rate Limiter (ETS Token Bucket)"]
    RL --> Auth["Session Auth (Signed Cookie + ETS)"]
    Auth --> Cache["Response Cache (ETS TTL)"]
    Cache --> Router["BFF Router & Aggregator"]
    Router -->|"Task.async_stream"| LB["Load Balancer Core"]
    LB -->|"Round Robin / Least Conn / P2C"| Pool["ETS Backend Table"]
    HC["HealthChecker GenServers"] -.->|"Periodic /health & Circuit Reset"| Pool
  end
  LB -->|"Finch HTTP Pool"| S1["Users Nodes (e.g. :4001, :4002)"]
  LB -->|"Finch HTTP Pool"| S2["Orders Nodes (e.g. :4003, :4004)"]
```

---

## User Review Required

> [!IMPORTANT]
> **Elixir Toolchain Prerequisite:** Environment inspection found Erlang (`OTP 29`) at `/opt/homebrew/bin/erl`, but `elixir` and `mix` are not currently installed on `PATH`, and `/Users/mtirao/Workspace/elixir/wanaka_bff` is an empty directory. Before execution begins, we will need to install Elixir (for example via `brew install elixir`) and verify `mix` works with Hex.

> [!NOTE]
> **In-Memory OTP State (Single-Node Design):** Sessions, rate-limit buckets, response cache, and backend health metrics are designed around **ETS** and **`:atomics`** rather than external Redis/Postgres. This keeps the project zero-dependency, fast, and ideal for learning OTP concurrency. If you later scale `WanakaBff` horizontally across multiple BFF instances, ETS stores can be swapped behind behaviour boundaries for Redis or distributed Erlang/Mnesia.

> [!NOTE]
> **BFF Auth Model for React (Token-Handler / JWT-in-ETS):** Authentication delegates username/password verification to your downstream `auth` REST microservice, stores the returned **JWT token + user metadata server-side in ETS**, and issues an **`HttpOnly`, `SameSite=Lax`, HMAC-signed session cookie** to the React SPA. On subsequent requests, the BFF resolves the cookie from ETS and attaches `Authorization: Bearer <jwt>` to downstream microservice calls—keeping JWTs completely out of browser storage.

---

## Resolved Decisions

1. **Elixir Toolchain:** Install Elixir via Homebrew (`brew install elixir`) as the initial setup step.
2. **Upstream Microservices:** Include the built-in local simulator (`mix wanaka.sim`) with mock `auth`, `users`, and `orders` nodes so everything can be exercised immediately while your real microservices are being finalized.
3. **Auth Flow:** `POST /api/auth/login` calls the downstream `auth` service (`username`/`password` -> JWT) through the load balancer, stores the JWT in the ETS session store, and injects `Authorization: Bearer <jwt>` on downstream proxied/aggregated requests.
4. **Load Balancing Strategy:** Implement a pluggable `WanakaBff.LB.Strategy` behaviour configured per service, starting with **`RoundRobin`** in v1 while keeping backend metrics (`active_conns`, `weight`, `ewma_latency_ms`) structured for easy future strategies (e.g., Least Connections, Weighted Round Robin, P2C+EWMA).

---

## Proposed Changes

### 1. Project Bootstrap & OTP Supervision Tree
Initialize a standard Mix supervision project (`mix new wanaka_bff --sup`) with minimal dependencies:
- `bandit` + `plug` — lightweight pure-Elixir HTTP server and middleware pipeline (no Phoenix overhead).
- `finch` — HTTP/1.1 & HTTP/2 connection pooling only (all routing, retries, and LB logic stay in our code).
- `jason` — JSON encoding/decoding for REST aggregation and BFF payloads.

#### [NEW] [mix.exs](file:///Users/mtirao/Workspace/elixir/wanaka_bff/mix.exs)
Define project dependencies (`bandit`, `plug`, `finch`, `jason`), Elixir version constraint, and dev/test paths.

#### [NEW] [application.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/application.ex)
Boot the OTP supervision tree in deterministic dependency order:
1. `Finch` HTTP connection pool (`WanakaBff.Finch`)
2. `WanakaBff.Cache.Store` (ETS cache owner + periodic TTL sweeper)
3. `WanakaBff.Auth.SessionStore` (ETS session store + expiry sweeper)
4. `WanakaBff.Middleware.RateLimiter` (ETS token bucket store + cleanup)
5. `WanakaBff.LB.Supervisor` (initializes backend ETS tables, `:atomics` counters, and per-service `HealthChecker` workers)
6. `Bandit` HTTP server serving `WanakaBff.Endpoint`

#### [NEW] [config.exs](file:///Users/mtirao/Workspace/elixir/wanaka_bff/config/config.exs) & [dev.exs](file:///Users/mtirao/Workspace/elixir/wanaka_bff/config/dev.exs)
Configure upstream service definitions (node URLs, weights, health check paths/intervals, circuit-breaker thresholds, default LB strategy, CORS origin for React e.g. `http://localhost:5173`, rate limits, and session secret).

---

### 2. Load Balancer Core (From Scratch)
All backend metadata and fast-path metrics live in an ETS table (`:wanaka_lb_backends`) with `read_concurrency: true` and `write_concurrency: true`, keyed by `{service_name, node_id}`.

#### [NEW] [backend.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/lb/backend.ex)
Struct representing each upstream instance:
- `service`, `id`, `base_url`, `weight`
- `health`: `:healthy | :unhealthy`
- `circuit`: `:closed | :open | :half_open`
- `active_conns`: atomic/ETS counter (`:ets.update_counter/4`)
- `ewma_latency_ms`: exponentially weighted moving average updated after every response
- `consecutive_failures`, `consecutive_successes`, `opened_at_ms`

#### [NEW] [strategy.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/lb/strategy.ex)
Behaviour (`@callback select(service :: atom(), backends :: [Backend.t()]) :: {:ok, Backend.t()} | {:error, :no_healthy_backends}`) configured per service in application config so algorithms can be swapped cleanly in the future:
- **v1 Implemented:** `WanakaBff.LB.Strategy.RoundRobin` — lock-free index via `:atomics.add_get/3` modulo healthy backend count.
- **Future Drop-In Strategies:** `WeightedRoundRobin`, `LeastConnections`, and `P2CEwma` (enabled directly by the `weight`, `active_conns`, and `ewma_latency_ms` fields already maintained on `Backend`).

#### [NEW] [pool.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/lb/pool.ex)
Public API for backend selection, atomic connection leasing (`acquire/2` + `release/3` wrapped in `try ... after` so crashed caller processes never leak `active_conns`), EWMA latency recording, and live status snapshots.

#### [NEW] [client.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/lb/client.ex)
REST request dispatcher using `WanakaBff.Finch`:
- Selects an eligible backend (`:closed`, or `:half_open` probe allowance).
- Acquires/releases `active_conns` around the HTTP call.
- Measures round-trip latency and reports `:ok` / `:error` to the circuit breaker.
- Retries **idempotent methods (`GET`, `HEAD`, `OPTIONS`)** up to `max_retries` on transport errors or `502`/`503`/`504`, excluding previously tried nodes for that request.

---

### 3. Active Health Checking & Circuit Breaker
```mermaid
stateDiagram-v2
  [*] --> Closed
  Closed --> Open: "consecutive_failures >= failure_threshold"
  Open --> HalfOpen: "now - opened_at >= cooldown_ms"
  HalfOpen --> Closed: "probe succeeds"
  HalfOpen --> Open: "probe fails"
```

#### [NEW] [health_checker.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/lb/health_checker.ex)
One supervised `GenServer` per service that:
- Periodically probes each node's `health_path` (e.g. `GET /health`) with a short timeout.
- Uses hysteresis (`unhealthy_threshold` consecutive failures to mark `:unhealthy`, `healthy_threshold` consecutive passes to recover) to avoid flapping.
- Transitions `:open` circuits to `:half_open` once the cooldown expires so traffic can cautiously probe recovery.

#### [NEW] [circuit_breaker.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/lb/circuit_breaker.ex)
Passive failure detector invoked on every upstream response:
- Treats transport timeouts, connection refused, and `5xx` responses as failures.
- Trips `:closed -> :open` when `consecutive_failures >= threshold`.
- Updates `ewma_latency_ms` (`alpha * sample + (1 - alpha) * prev`).

---

### 4. BFF Middleware: CORS, Auth/Sessions, Rate Limiting & Cache
#### [NEW] [cors.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/middleware/cors.ex)
Custom Plug (or `cors_plug`) configured for the React SPA origin with `Access-Control-Allow-Credentials: true`, preflight `OPTIONS` handling, and allowed headers.

#### [NEW] [rate_limiter.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/middleware/rate_limiter.ex)
ETS-backed **Token Bucket** Plug:
- Keyed by authenticated `user_id` (or `remote_ip` for anonymous traffic).
- Refills tokens lazily based on elapsed monotonic time (`capacity`, `refill_per_sec`).
- Emits `x-ratelimit-limit`, `x-ratelimit-remaining`, and `x-ratelimit-reset`.
- Returns `429 Too Many Requests` with `retry-after` when exhausted.

#### [NEW] [session_store.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/auth/session_store.ex) & [auth_plug.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/middleware/auth_plug.ex)
- Generates cryptographic random `session_id`s stored in ETS (`{session_id, user_map, expires_at_ms}`).
- Signs session cookie values with HMAC-SHA256 (`:crypto.mac/4`) + constant-time verification (`Plug.Crypto.secure_compare/2`) in an `HttpOnly; SameSite=Lax` cookie (`wanaka_session`).
- `AuthPlug` loads `conn.assigns[:current_user]`; protected routes enforce authentication with `401 Unauthorized`.

#### [NEW] [cache_store.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/cache/store.ex)
ETS-backed BFF response cache:
- `fetch(key, ttl_ms, fun)` with simple in-flight deduplication or TTL expiration (`expires_at_ms`).
- Supports user-scoped keys (`{:user, user_id, path, query}`) and shared public keys.
- Adds `x-cache: HIT | MISS` response header and periodic expired-entry pruning.

---

### 5. BFF Endpoint, Aggregation Routes & LB Inspection API
#### [NEW] [endpoint.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/endpoint.ex)
Plug pipeline: `RequestId` -> `Plug.Logger` -> `CORS` -> `Plug.Parsers (JSON)` -> `RateLimiter` -> `SessionLoader` -> `WanakaBff.Router`.

#### [NEW] [router.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/router.ex)
REST endpoints tailored for the React frontend:
- `POST /api/auth/login` — authenticates (against upstream `users`/`auth` service or dev fixture), creates ETS session, sets signed `HttpOnly` cookie.
- `POST /api/auth/logout` — deletes ETS session and clears cookie.
- `GET /api/auth/me` — returns current authenticated user from session.
- `GET /api/bff/dashboard` — **BFF fan-out aggregation** using `Task.async_stream/3` to concurrently query multiple services (e.g., `:users` + `:orders`) via `WanakaBff.LB.Client`, cached per user in ETS, with graceful degradation if a non-critical microservice is down.
- `match /api/services/:service/*path` — authenticated reverse-proxy pass-through to any configured REST microservice through the load balancer.
- `GET /internal/lb/status` — returns live JSON snapshot of every backend's health, circuit state, `active_conns`, `ewma_latency_ms`, and cache/rate-limit stats so you can observe the LB live.

---

### 6. Local Microservice Simulator (For Hands-On LB Learning)
#### [NEW] [simulator.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/wanaka_bff/simulator.ex) & [wanaka_sim.ex](file:///Users/mtirao/Workspace/elixir/wanaka_bff/lib/mix/tasks/wanaka.sim.ex)
A lightweight dev-only Mix task (`mix wanaka.sim`) that launches multiple local `Bandit` HTTP REST instances (e.g., `users` on `:4001`, `:4002` and `orders` on `:4003`, `:4004`) with query/admin switches to inject artificial latency (`?delay_ms=300`), force 500 errors, or toggle `/health` failure—letting you watch Round Robin, Least Connections, Retries, Circuit Breaking, Caching, and Rate Limiting happen in real time.

---

## Verification Plan

### Automated Tests (`ExUnit`)
Run `mix test` covering:
1. **LB Strategy Unit Tests:** Verify Round Robin, Smooth Weighted Round Robin, Least Connections, and P2C+EWMA distribution and tie-breaking across simulated backends.
2. **Active Health Check & Circuit Breaker Tests:** Spin up local `Bandit` test servers on ephemeral ports; verify failing nodes trip `:open`, traffic avoids them, retries succeed on healthy siblings, and recovery transitions `:open -> :half_open -> :closed`.
3. **Middleware Tests:**
   - Rate limiter enforces token bucket limits, refills over time, and returns `429` + `retry-after`.
   - Session store & AuthPlug reject tampered cookies, enforce `401` on protected routes, and forward user headers downstream.
   - Cache store returns `HIT` within TTL and `MISS` after expiry/invalidation.
4. **End-to-End BFF Integration Tests:** Full HTTP requests through `WanakaBff.Endpoint` exercising `/api/auth/login`, `/api/bff/dashboard` concurrent aggregation + partial failure handling, and `/api/services/:service/*path` proxying.

### Manual Verification
1. Start simulated microservices + BFF in two terminals (`mix wanaka.sim` and `mix run --no-halt`).
2. Inspect `GET http://localhost:4000/internal/lb/status` while sending concurrent `curl` requests or connecting your React app.
3. Kill or toggle `/health` on one simulated node and observe retries, circuit breaker opening, and recovery in logs and `/internal/lb/status`.
4. Rapid-fire requests to confirm `x-cache: HIT` and `429 Too Many Requests` rate limiting.
