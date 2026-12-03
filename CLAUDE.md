# CLAUDE.md

Guidance for working in this repository. `PLAN.md` is the original design; this file records what is actually built, how to run it, and decisions made since.

## What this is

**WanakaBff** — an Elixir/OTP **Backend-for-Frontend** for a React SPA, with a **from-scratch Layer-7 REST load balancer**. No proxy/LB framework: LB, retries, circuit breaking, sessions, rate limiting and caching are implemented with `GenServer`, `ETS`, `:atomics`, `Task.async_stream` and Plug/Bandit. Dependencies are only `bandit`, `plug`, `finch` (HTTP connection pooling only) and `jason`.

All state is **in-memory, single node** (ETS). Restarting the BFF drops sessions, cache and LB metrics.

## Commands

Requires Elixir `~> 1.20` (developed on Elixir 1.20.5 / OTP 29, installed via Homebrew).

```bash
mix deps.get                         # fetch dependencies
mix compile --warnings-as-errors     # must stay warning-free
mix format                           # format before finishing a change
mix test                             # full suite (~3s)
mix test test/wanaka_bff/lb_test.exs # one file
mix test test/wanaka_bff/lb_test.exs:15   # one test by line

mix wanaka.sim                       # terminal 1: simulated users/orders (+ auth with WANAKA_AUTH=sim)
mix run --no-halt                    # terminal 2: the BFF on http://localhost:4000 (auth → wanaka_authentication :3001)
WANAKA_AUTH=sim mix run --no-halt    # BFF with the simulated auth nodes instead
iex -S mix                           # BFF with an interactive shell
```

`mix wanaka.sim` only starts the simulated nodes (it does not start the BFF); `mix run --no-halt` starts the BFF and expects the upstreams on the ports in `config/config.exs`.

## Architecture

Request pipeline (`lib/wanaka_bff/endpoint.ex`):

```
Plug.RequestId → Plug.Logger → Cors → Plug.Parsers(JSON) → load_session → RateLimiter → Router
```

Note: the session is loaded **before** the rate limiter (the plan had it after) so buckets can be keyed by user id instead of IP.

Supervision tree (`lib/wanaka_bff/application.ex`), started in order:

1. `Finch` pool `WanakaBff.Finch`
2. `Cache.Store` — ETS cache + sweeper + in-flight coordinator
3. `Auth.SessionStore` — ETS sessions + expiry sweeper
4. `Middleware.RateLimiter.Store` — ETS token buckets
5. `LB.Supervisor` (`:rest_for_one`): `HealthCheckerSupervisor` (DynamicSupervisor) → `LB.Pool` → `LB.LeaseMonitor`
6. `Bandit` serving `WanakaBff.Endpoint` (skipped when `start_server: false`, i.e. in tests)

### Module map

| Path | Responsibility |
|---|---|
| `lb/backend.ex` | `Backend` struct: health, circuit, counters, `ewma_latency_ms`, `probes_in_flight` |
| `lb/strategy.ex`, `lb/strategy/round_robin.ex` | Strategy behaviour; lock-free `:atomics` Round Robin (only strategy implemented) |
| `lb/pool.ex` | Service registry, backend state in ETS, `select_backend/2`, leases (`acquire/2`, `release/1`), failure/success recording, `status_snapshot/0` |
| `lb/client.ex` | Load-balanced Finch client: retries, half-open probe handling, latency measurement |
| `lb/circuit_breaker.ex` | Pure transitions `:closed → :open → :half_open → :closed`, EWMA |
| `lb/health_checker.ex` | One GenServer per service probing `health_path`, with hysteresis |
| `lb/lease_monitor.ex` | Releases connection leases of processes killed mid-request |
| `auth/session_store.ex` | Random session ids, HMAC-SHA256 signed cookie, JWT kept server-side |
| `middleware/auth_plug.ex` | `load_session/2`, `require_auth/2`, `user_id/1`, `user_headers/1`, cookie options |
| `middleware/rate_limiter*.ex` | Token bucket keyed by user id or IP; `x-ratelimit-*`, `429` + `retry-after` |
| `middleware/cors.ex` | Credentialed CORS for configured origins; answers every `OPTIONS` with 204 |
| `cache/store.ex` | TTL cache, in-flight dedup, `user_key/3`, `public_key/2`, `invalidate_user/1`, `invalidate_paths/1` |
| `router.ex` | All HTTP routes |
| `simulator.ex`, `lib/mix/tasks/wanaka.sim.ex` | Mock microservices for dev and tests |

### Key behaviours (and why)

- **Auth (token-handler pattern):** `POST /api/auth/login` (JSON `{username | email, password}`) calls the `:auth` service's `login_path`, takes the JWT from `token` / `access_token` / `jwt` / `accesstoken`, stores it in ETS and sets the `wanaka_session` cookie (`HttpOnly; SameSite=Lax`, value `session_id.hmac`). The browser never sees the JWT. Downstream calls get `Authorization: Bearer <jwt>`.
  - `auth: [credentials: :json]` (default, simulator): `POST login_path` with the JSON body as received.
  - `auth: [credentials: :basic]` (**wanaka_authentication**): `GET login_path` with `Authorization: Basic base64(username:password)` (`username`, else `email`).
  - The session `user` is the response's `user` if present; otherwise the JWT claims plus `id` (= `sub`) and the `username` used to log in (wanaka_authentication returns only `aud`/`sub`/`exp`).
  - Logout only deletes the BFF session; wanaka_authentication has no revoke endpoint.
- **Profile (`GET` / `POST` / `PUT /api/profile`):** forwards the session's bearer JWT to the `profile` service/path (dev: **wanaka_profiles** `/api/wanaka/profile/me` on :3002, which resolves the user from the JWT `sub`) with the same method. Writes forward **only** the 8 profile fields (`cellphone email firstname lastname phone gender address city`). Statuses pass through: GET 200 / 404 `PROFILE_NOT_FOUND` (no profile yet); POST (create) 204 / 409 `PROFILE_ALREADY_EXISTS`; PUT (update) 204 / 404; 400 `INVALID_REQUEST_BODY` (every field is required, as strings); 502 when unreachable. An upstream **401** ends the BFF session (`drop_session/1`: session deleted, user cache cleared, cookie expired; `401 {"error":"session_expired"}`) **only when the token really expired** (`errorCode` `TOKEN_EXPIRED`, or the JWT's own `exp` is past). Any other 401 for a live token (`TOKEN_OUTDATED`, `INVALID_TOKEN`, …) keeps the session and returns `502 {"error":"upstream_auth_rejected", "service", "message", "upstream"}` plus a log warning — signing in again would get the same kind of token, so ending the session caused a login loop.
- **Financial data (wanaka_financial):** `/api/assets[/*]`, `/api/expenses[/*]` and `/api/preferences` are proxied to the `finance` service (dev: **wanaka_financial** on :3003) under `/api/wanaka/…`, forwarding method, query string, JSON body (`{}` for empty writes) and the session JWT (the service scopes rows to its `sub`). Statuses/bodies pass through (201/204, 409, 422 `VALIDATION_FAILED` …); 401s get the same session handling as the profile (`send_user_upstream/3`).
- **`GET /api/fx/rates?base=`:** `WanakaBff.Fx` re-bases the configured `:fx` `per_usd` sample rates (NOT market data); unknown base → empty `rates`.
- **`GET /api/net-worth?currency=`:** `WanakaBff.NetWorth` builds the SPA's `NetWorthSummary` from wanaka_financial `GET /api/wanaka/assets` + `GET /api/wanaka/valuations` (two concurrent calls) and `Fx` rates: current totals, `byCategory`, `history` (one point per valuation date, each item at its latest value on/before that date), `missingRates`. Amounts rounded to 2 decimals, today's rates throughout.
- **Identity headers:** authenticated downstream calls also carry `x-user-id`, `x-user-name`, `x-user-role`, built from the server-side session only. Client request headers are **not** forwarded, so these cannot be spoofed.
- **Retries:** only `GET`/`HEAD`/`OPTIONS`, up to `max_retries`, on transport errors or 502/503/504, never re-using a node within one request. When no untried node remains, the **last real upstream outcome is returned** (e.g. a single failing node yields its actual `503`, not a synthetic `502`). A `502 bad_gateway` from the BFF means no upstream answered at all.
- **Circuit breaker:** `circuit_failure_threshold` consecutive failures (transport error or 5xx) open the circuit; after `circuit_cooldown_ms` it becomes `:half_open` (lazily on selection, or by the health checker). A `:half_open` node admits at most `half_open_max_probes` concurrent requests (permit in counter slot 5); others skip it without consuming a retry. A success closes it, a failure re-opens it.
- **Health checks:** `unhealthy_threshold` consecutive failed probes mark a node `:unhealthy` (excluded from traffic); `healthy_threshold` passes restore it.
- **Connection leases:** `Pool.acquire/2` returns a lease that `Client` releases in `try … after`. Because `after` does not run when a process is killed (e.g. `Task.async_stream(on_timeout: :kill_task)`), `LeaseMonitor` monitors lease holders and releases on `:DOWN`. Track/untrack are casts, so the hot path never blocks; BEAM signal ordering prevents double release.
- **Counter rows** in `:wanaka_lb_counters`: `{{service, id}, active_conns, total_requests, total_errors, half_open_probes}`. Keep all patterns 5-tuples.
- **Cache:**
  - Hits are pure ETS reads. Concurrent misses on the same key are coalesced: one leader runs the loader, waiters get its result (`coalesced` stat); if the leader dies, waiters retry.
  - Keys: `{:user, user_id, request_path, query}` and `{:public, request_path, query}`.
  - `GET /api/bff/dashboard` is always cached per user (`cache.default_ttl_ms`).
  - Proxied GETs are cached only if the service opts in: `cache: [ttl_ms: 5_000, scope: :user | :public]`. Only 2xx responses are cached; responses carry `x-cache: HIT|MISS`.
  - Any proxied `POST/PUT/PATCH/DELETE` to a cache-enabled service clears all cached GETs under `/api/services/<service>` for all users, whatever the write's outcome.
  - Logout clears all of that user's entries.
- **Dashboard** fans out `users:/profile` and `orders:/orders` concurrently; if one fails it still returns 200 with `degraded: true` and an `errors` map. It returns 502 only if every call failed.

## Configuration

Everything is under `config :wanaka_bff` in `config/config.exs`; `config/test.exs` overrides for tests (no server, no configured services, short cooldowns, `circuit_failure_threshold: 2`).

- `port` (4000), `start_server`, `cors_allowed_origins` (`http://localhost:5173`, `http://127.0.0.1:5173`)
- `session`: `cookie_name`, `secret_key_base` (**dev value — replace in production**), `ttl_ms`, `secure`, `same_site`
- `rate_limiter`: `enabled`, `capacity` (60), `refill_per_sec` (10.0)
- `cache`: `default_ttl_ms`, `sweep_interval_ms`, `inflight_timeout_ms`
- `auth`: `service` (`:auth`), `login_path` (`/login`), `credentials` (`:json` | `:basic`)
- `finance`: `service` (`:financial`; config.exs registers a simulated node on 4401 serving read-only sample assets/valuations, writes echo) — `config/dev.exs` points it at **wanaka_financial** `http://127.0.0.1:3003` (`WANAKA_FINANCIAL_URL` overrides; no health probing)
- `fx`: `source`, `per_usd` (units per 1 USD) — sample rates for `/api/fx/rates` and net worth
- `profile`: `service` (`:users` in config.exs — the simulated users nodes serve the wanaka_profiles-style route; `:profiles` in dev), `path` (`/api/wanaka/profile/me`)
- **`config/dev.exs`** runs the real auth and profiles nodes with `start_health_checker: false`: single nodes have nothing to fail over to, and a 5 s probe of `/api/wanaka/openapi.json` flooded the services' request logs. Failures are still handled per request by the circuit breaker. Re-enable with `start_health_checker: true` (+ e.g. `health_check_interval_ms: 60_000`).
- **`config/dev.exs`** also registers `profiles` → wanaka_profiles `http://127.0.0.1:3002` (`WANAKA_PROFILES_URL` overrides; health `/api/wanaka/openapi.json`, `external: true`). `WANAKA_AUTH=sim` switches auth **and** profile back to the simulator (the real profiles service only accepts real auth JWTs). `PORT` overrides 4000 in dev, e.g. to run a second BFF.
- **`config/dev.exs`** points `auth` at the real **wanaka_authentication** (`~/Workspace/haskell/wanaka_authentication`): node `http://127.0.0.1:3001` (`WANAKA_AUTH_URL` overrides), `login_path: "/api/wanaka/accounts/login"`, `credentials: :basic`, `health_path: "/api/wanaka/openapi.json"` (its only public route that needs no DB). Set `WANAKA_AUTH=sim` to keep the simulated auth nodes. Nodes with `external: true` are skipped by `mix wanaka.sim`.
- `lb`: `health_check_interval_ms`, `health_check_timeout_ms`, `healthy_threshold`, `unhealthy_threshold`, `circuit_failure_threshold`, `circuit_cooldown_ms`, `half_open_max_probes`, `request_timeout_ms`, `max_retries`, `ewma_alpha`
- `services`: per service `strategy`, `health_path`, `nodes: [%{id, base_url, weight}]`, optional `cache`

Default simulated topology: `auth` on 4101/4102, `users` on 4201/4202, `orders` on 4301/4302.

## HTTP API

| Method & path | Auth | Description |
|---|---|---|
| `GET /health` | no | BFF liveness: `{"status":"ok"}` |
| `POST /api/auth/login` | no | JSON `{"username","password"}` → `200 {"user":…}` + cookie; upstream errors (e.g. 401) passed through |
| `POST /api/auth/logout` | cookie | Deletes the session and cached entries, clears the cookie |
| `GET /api/auth/me` | cookie | `{"user":…}` or `401` |
| `GET /api/profile` | cookie | Profile of the session's JWT `sub` from the `profile` service; upstream 401 ends the session (`session_expired`) |
| `ANY /api/assets[/*]`, `/api/expenses[/*]`, `/api/preferences` | cookie | Proxied to wanaka_financial `/api/wanaka/…` (method, query, body, JWT) |
| `GET /api/fx/rates?base=` | cookie | Configured sample exchange rates re-based to `base` |
| `GET /api/net-worth?currency=` | cookie | Net-worth summary aggregated from wanaka_financial |
| `POST` / `PUT /api/profile` | cookie | Create / replace that profile (JSON with the 8 profile fields; others dropped) → `204`; same 401 handling |
| `GET /api/bff/dashboard` | cookie | Aggregated profile + orders, `x-cache` header |
| `ANY /api/services/:service/*path` | cookie | Load-balanced pass-through; `x-upstream-backend` header; `404 unknown_service`, `405` for unsupported methods |
| `GET /internal/lb/status` | **none** | Live JSON: services, backends (health, circuit, conns, probes, errors, EWMA), cache stats, session and bucket counts |

## Manual testing with curl

The complete step-by-step guide with expected results is in [`TEST.md`](TEST.md); the essentials are below.

Start `mix wanaka.sim` and `mix run --no-halt` in two terminals. The simulator accepts **any username with any password except empty or `"wrong"`**, and always returns user `{"id":"user-42","role":"member"}`.

```bash
# Auth flow (cookie jar keeps the HttpOnly session cookie)
curl -i -c jar.txt -X POST localhost:4000/api/auth/login \
  -H 'content-type: application/json' -d '{"username":"alice","password":"secret"}'
curl -b jar.txt localhost:4000/api/auth/me
curl -i -X POST localhost:4000/api/auth/login \
  -H 'content-type: application/json' -d '{"username":"alice","password":"wrong"}'   # 401

# Aggregation + cache: first MISS, then HIT
curl -i -b jar.txt localhost:4000/api/bff/dashboard
curl -si -b jar.txt localhost:4000/api/bff/dashboard | grep -i x-cache

# Proxy + round robin: x-upstream-backend alternates users-1 / users-2.
# The simulator's catch-all route echoes method, path, query and forwarded_user.
curl -i -b jar.txt 'localhost:4000/api/services/users/anything?x=1'
curl -i -b jar.txt -X POST localhost:4000/api/services/orders/orders \
  -H 'content-type: application/json' -d '{"item":"abc"}'

# Live LB state
curl -s localhost:4000/internal/lb/status | python3 -m json.tool
```

Fault injection: `POST /_sim/control` on a simulated node, with any of `fail_requests` (node answers 503), `healthy` (`/health` answers 503) and `delay_ms`:

```bash
# Circuit breaker + retry: requests keep succeeding on users-2; after 3 failures users-1 shows "circuit":"open"
curl -X POST 127.0.0.1:4201/_sim/control -H 'content-type: application/json' -d '{"fail_requests":true}'
for i in 1 2 3 4; do curl -si -b jar.txt localhost:4000/api/services/users/x | grep -i x-upstream; done
curl -X POST 127.0.0.1:4201/_sim/control -H 'content-type: application/json' -d '{"fail_requests":false}'
# wait > circuit_cooldown_ms (10s): users-1 becomes half_open, the next request to it closes the circuit

# Active health checks: after 2 failed probes (~10s at 5s interval) users-2 is "unhealthy" and gets no traffic
curl -X POST 127.0.0.1:4202/_sim/control -H 'content-type: application/json' -d '{"healthy":false}'
curl -X POST 127.0.0.1:4202/_sim/control -H 'content-type: application/json' -d '{"healthy":true}'

# Latency (per request via query string, or persistently via delay_ms in /_sim/control)
curl -s -o /dev/null -w '%{time_total}\n' -b jar.txt 'localhost:4000/api/services/users/x?delay_ms=300'

# Dashboard degradation: fail both orders nodes → 200 with "degraded": true
curl -X POST 127.0.0.1:4301/_sim/control -H 'content-type: application/json' -d '{"fail_requests":true}'
curl -X POST 127.0.0.1:4302/_sim/control -H 'content-type: application/json' -d '{"fail_requests":true}'
curl -X POST localhost:4000/api/auth/logout -b jar.txt -c jar.txt   # also clears the cached dashboard
# …log in again, then GET /api/bff/dashboard

# Rate limiting: capacity 60, refill 10/s → expect some 429s with retry-after
for i in $(seq 1 70); do curl -s -o /dev/null -w '%{http_code}\n' localhost:4000/health; done | sort | uniq -c

# CORS preflight from the React dev origin
curl -i -X OPTIONS localhost:4000/api/auth/me \
  -H 'Origin: http://localhost:5173' -H 'Access-Control-Request-Method: GET'
```

### Postman / Insomnia

- Base URL `http://localhost:4000`. Send `POST /api/auth/login` with a raw JSON body; the client's cookie jar stores `wanaka_session` for `localhost` automatically, so later requests are authenticated. Delete the cookie or call logout to test `401`.
- Inspect the response headers `x-cache`, `x-upstream-backend`, `x-request-id` and `x-ratelimit-*`.
- Keep a `GET /internal/lb/status` request open in a second tab while toggling nodes through `POST http://127.0.0.1:<node-port>/_sim/control`.
- From a browser SPA, use `fetch(url, { credentials: "include" })` from an allowed origin.

## Tests

ExUnit, all `async: false` (shared named ETS tables). Tests start real simulator nodes on ephemeral ports (`Simulator.start_node(port: 0)`), register them with `Pool.register_service(name, start_health_checker: false, nodes: …)`, and call `Pool.unregister_service/1` / `Simulator.stop_node/1` in `on_exit`. Reset shared state in `setup` with `SessionStore.clear_all/0`, `CacheStore.clear/0` and `RateLimiter.reset/0`.

- `test/wanaka_bff/lb_test.exs` — round robin, retries + circuit open/recovery, single-node 503 pass-through, no retry on POST, health hysteresis, half-open probe limit, lease release when a caller is killed.
- `test/wanaka_bff/middleware_test.exs` — sessions (tampering, expiry), cache (TTL, dedup, shared errors, leader crash, `invalidate_user`), rate limiter, CORS.
- `test/wanaka_bff/bff_integration_test.exs` — end-to-end through `WanakaBff.Endpoint`: login/me/logout, dashboard caching and degradation, round-robin proxy, identity headers (incl. anti-spoofing), opt-in proxy cache, invalidation on writes.

When asserting round-robin order, assert rotation, not a fixed first node: earlier calls in the same test advance the per-service counter.

## Change log (beyond the original plan)

1. Fixed test teardown races (`Simulator.stop_node/1` tolerates already-exiting nodes) and an order-dependent round-robin assertion.
2. Downstream identity headers `x-user-*` from the session.
3. Cache in-flight deduplication (`coalesced` stat).
4. Standard user/public cache keys, opt-in per-service proxy GET caching, cache cleared on logout.
5. Half-open probe limit (`half_open_max_probes`, `probes_in_flight` in status).
6. `LeaseMonitor`, so killed callers never leak `active_conns`; `Pool.acquire/2` now returns a lease and `Pool.release/1` takes it.
7. Retry exhaustion returns the last real upstream response (503 passes through instead of becoming 502).
8. Proxied writes clear the target service's cached GETs for all users.
9. Login adapter for wanaka_authentication: `credentials: :basic` (GET + Basic auth), `accesstoken` field, claims-based user gets `id`/`username`; dev config targets :3001; `external: true` nodes; simulator route `GET /api/wanaka/accounts/login` mirrors the real service for tests.
10. `GET /api/profile` backed by wanaka_profiles (dev) / simulated users nodes (default + tests); upstream 401 ends the session; `PORT` override in dev.
11. `POST` / `PUT /api/profile` (create / update, profile fields only); the simulator's profile routes are stateful (`Simulator.ProfileStore`, an unlinked named Agent shared by all simulated nodes — restart `mix wanaka.sim` to reset it).
12. Fixes: profile 401 for a live token → 502 `upstream_auth_rejected` instead of ending the session (login loop when wanaka_authentication predated `token_use`); no active health probing of the real services in dev (openapi.json request flood).
13. wanaka_financial: `/api/assets…`, `/api/expenses…`, `/api/preferences` proxy, `/api/fx/rates` (config sample rates), `/api/net-worth` aggregation (`Fx`, `NetWorth` modules); simulated financial node; `send_user_upstream/3` shared 401 handling.

## Known gaps / open items

- Proxy forwards JSON bodies only (re-encoded from `body_params`); form/binary bodies are dropped. Request headers other than auth/request-id/`x-user-*` are not forwarded; only `content-type` is copied back from upstream.
- Health-probe hysteresis and the circuit breaker share `consecutive_failures`/`consecutive_successes` on `Backend`, so each resets the other's count.
- `Cors` answers every `OPTIONS` with 204, so `OPTIONS` is never proxied upstream.
- `/internal/lb/status` is unauthenticated.
- Simulator lives in `lib/`, so it is compiled into production builds.
- A GET already in flight when a write clears the cache can re-cache stale data until its TTL expires.
- Only Round Robin exists. Weighted RR, Least Connections and P2C+EWMA (and their tests listed in the plan) are not implemented.
- Missing tests: rate-limiter refill over time. `lib/wanaka_bff.ex` and `test/wanaka_bff_test.exs` are still the `mix new` `hello` scaffold.
- The project is not a git repository yet.
