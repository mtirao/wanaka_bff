# Manual testing with curl

Step-by-step checks for WanakaBff using `curl`. Each step lists the command and what you should see.

## 0. Start everything

Run each in its own terminal, from the project root:

```bash
WANAKA_AUTH=sim mix wanaka.sim       # terminal 1: simulated auth, users and orders services
WANAKA_AUTH=sim mix run --no-halt    # terminal 2: the BFF on http://localhost:4000
```

`WANAKA_AUTH=sim` is needed for this guide: without it the dev config sends logins to the real
wanaka_authentication service on :3001 (see "Real auth service" at the end).

The simulator starts these nodes:

| Service | Nodes |
|---|---|
| auth | `auth-1` :4101, `auth-2` :4102 |
| users | `users-1` :4201, `users-2` :4202 |
| orders | `orders-1` :4301, `orders-2` :4302 |

Notes:

- The simulator accepts **any username with any password except empty or `"wrong"`**, and always returns the user `{"id":"user-42","role":"member"}`.
- `-c jar.txt` saves the `HttpOnly` session cookie; `-b jar.txt` sends it back. Run the commands from the same directory so they share the jar.
- `python3 -m json.tool` only pretty-prints JSON; drop it if you prefer raw output.

---

## 1. Liveness

```bash
curl http://localhost:4000/health
```

Expected: `{"status":"ok"}`

## 2. Unauthenticated access is rejected

```bash
curl -i http://localhost:4000/api/auth/me
```

Expected: `HTTP/1.1 401 Unauthorized`, body `{"error":"unauthorized",...}`

## 3. Login with bad credentials

```bash
curl -i -X POST http://localhost:4000/api/auth/login \
  -H 'content-type: application/json' \
  -d '{"username":"alice","password":"wrong"}'
```

Expected: `401`, body `{"error":"invalid_credentials","served_by":"auth-1"}` (the auth service's own response is passed through).

## 4. Login

```bash
curl -i -c jar.txt -X POST http://localhost:4000/api/auth/login \
  -H 'content-type: application/json' \
  -d '{"username":"alice","password":"secret"}'
```

Expected:

- `200 OK`, body `{"user":{"id":"user-42","role":"member","username":"alice"}}`
- No JWT in the body (it stays on the server).
- `set-cookie: wanaka_session=...; HttpOnly; SameSite=Lax`
- `x-upstream-backend: auth-1` or `auth-2`, plus `x-ratelimit-*` headers

## 5. Current user

```bash
curl -b jar.txt http://localhost:4000/api/auth/me
```

Expected: `{"user":{"id":"user-42","role":"member","username":"alice"}}`

## 6. Dashboard aggregation and caching

```bash
curl -i -b jar.txt http://localhost:4000/api/bff/dashboard
curl -si -b jar.txt http://localhost:4000/api/bff/dashboard | grep -i x-cache
```

Expected:

- First call: `x-cache: MISS`. The body combines `profile` (from users) and `orders` (from orders), with `"degraded": false` and a `backends` map showing which nodes answered.
- Second call: `x-cache: HIT` (cached per user for 15 s by default).

## 7. Proxy through the load balancer (round robin)

```bash
for i in 1 2 3 4; do
  curl -si -b jar.txt 'http://localhost:4000/api/services/users/anything?x=1' | grep -iE 'x-upstream|^\{'
done
```

Expected:

- `x-upstream-backend` alternates between `users-1` and `users-2`.
- The simulator echoes the request: `method`, `path` (`/anything`), `query` (`x=1`).
- `forwarded_user` is `{"id":"user-42","name":"alice","role":"member"}`. These are the `x-user-*` identity headers the BFF adds from the session.

Writes are proxied too:

```bash
curl -i -b jar.txt -X POST http://localhost:4000/api/services/orders/orders \
  -H 'content-type: application/json' -d '{"item":"abc"}'
```

Unknown service:

```bash
curl -i -b jar.txt http://localhost:4000/api/services/nope/x
```

Expected: `404`, body `{"error":"unknown_service","service":"nope"}`

## 8. Spoofed identity headers are ignored

```bash
curl -s -b jar.txt -H 'x-user-id: hacker' http://localhost:4000/api/services/users/whoami | python3 -m json.tool
```

Expected: `forwarded_user.id` is still `"user-42"`.

## 9. Live load-balancer state

```bash
curl -s http://localhost:4000/internal/lb/status | python3 -m json.tool
```

Expected: every service with its backends, each showing `health`, `circuit`, `active_conns`, `probes_in_flight`, `total_requests`, `total_errors` and `ewma_latency_ms`. Also shows `cache` stats (`hits`, `misses`, `coalesced`, `entries`), `active_sessions` and `rate_limiter_buckets`.

Handy one-liner to watch just the users nodes:

```bash
curl -s http://localhost:4000/internal/lb/status | python3 -c \
  "import sys,json; [print(b['id'], b['health'], b['circuit'], 'errors=', b['total_errors']) for b in json.load(sys.stdin)['services']['users']['backends']]"
```

---

## Fault injection

Each simulated node has a control endpoint: `POST http://127.0.0.1:<port>/_sim/control` with any of:

| Field | Effect |
|---|---|
| `"fail_requests": true` | Node answers every request with `503` |
| `"healthy": false` | Node's `/health` answers `503` (requests still work) |
| `"delay_ms": 300` | Adds latency to every request |

### 10. Retries and circuit breaker

```bash
# Make users-1 fail
curl -X POST http://127.0.0.1:4201/_sim/control -H 'content-type: application/json' -d '{"fail_requests":true}'

for i in 1 2 3 4; do
  curl -si -b jar.txt http://localhost:4000/api/services/users/x | grep -iE '^HTTP|x-upstream'
done
```

Expected:

- Every request returns `200` from `users-2`: GETs that hit `users-1` are retried on the other node.
- After 3 failures, the status page (step 9) shows `users-1` with `"circuit": "open"` and no traffic is sent to it.

Recover:

```bash
curl -X POST http://127.0.0.1:4201/_sim/control -H 'content-type: application/json' -d '{"fail_requests":false}'
sleep 11   # circuit cooldown is 10 s
for i in 1 2; do curl -si -b jar.txt http://localhost:4000/api/services/users/x | grep -i x-upstream; done
```

Expected: `users-1` gets a single test request while `half_open`, and its circuit returns to `closed`. Traffic alternates between both nodes again.

### 11. All nodes failing: the real status is passed through

```bash
curl -X POST http://127.0.0.1:4201/_sim/control -H 'content-type: application/json' -d '{"fail_requests":true}'
curl -X POST http://127.0.0.1:4202/_sim/control -H 'content-type: application/json' -d '{"fail_requests":true}'

curl -i -b jar.txt http://localhost:4000/api/services/users/x
```

Expected: `503` with the upstream body `{"error":"simulated_failure",...}`, not a made-up `502`. You get `502 bad_gateway` only when no upstream answered at all (for example, the simulator is stopped).

Restore both nodes:

```bash
curl -X POST http://127.0.0.1:4201/_sim/control -H 'content-type: application/json' -d '{"fail_requests":false}'
curl -X POST http://127.0.0.1:4202/_sim/control -H 'content-type: application/json' -d '{"fail_requests":false}'
```

Wait about 10 s for the circuits to recover before the next test.

### 12. Active health checks

```bash
curl -X POST http://127.0.0.1:4202/_sim/control -H 'content-type: application/json' -d '{"healthy":false}'
sleep 12   # 2 failed probes at a 5 s interval
```

Expected: the status page shows `users-2` as `"health": "unhealthy"`, and all users traffic goes to `users-1`.

Recover. It needs 2 passing probes, so wait about 10 s:

```bash
curl -X POST http://127.0.0.1:4202/_sim/control -H 'content-type: application/json' -d '{"healthy":true}'
```

### 13. Latency

Per request, through the query string:

```bash
curl -s -o /dev/null -w 'total: %{time_total}s\n' -b jar.txt 'http://localhost:4000/api/services/users/x?delay_ms=300'
```

Expected: about `0.30s`.

Persistent, on one node:

```bash
curl -X POST http://127.0.0.1:4201/_sim/control -H 'content-type: application/json' -d '{"delay_ms":250}'
```

After a few requests, `users-1`'s `ewma_latency_ms` on the status page rises to about 250. Reset it with `{"delay_ms":0}`.

### 14. Dashboard degradation

```bash
curl -X POST http://127.0.0.1:4301/_sim/control -H 'content-type: application/json' -d '{"fail_requests":true}'
curl -X POST http://127.0.0.1:4302/_sim/control -H 'content-type: application/json' -d '{"fail_requests":true}'

# Logout clears the cached dashboard; then log in again
curl -s -b jar.txt -c jar.txt -X POST http://localhost:4000/api/auth/logout
curl -s -c jar.txt -X POST http://localhost:4000/api/auth/login \
  -H 'content-type: application/json' -d '{"username":"alice","password":"secret"}'

curl -s -b jar.txt http://localhost:4000/api/bff/dashboard | python3 -m json.tool
```

Expected: `200` with `"degraded": true`, the `profile` still present, `"orders": []`, and an `errors.orders` entry.

Restore:

```bash
curl -X POST http://127.0.0.1:4301/_sim/control -H 'content-type: application/json' -d '{"fail_requests":false}'
curl -X POST http://127.0.0.1:4302/_sim/control -H 'content-type: application/json' -d '{"fail_requests":false}'
```

---

## 15. Rate limiting

The default bucket holds 60 requests and refills at 10 per second.

```bash
for i in $(seq 1 70); do curl -s -o /dev/null -w '%{http_code}\n' http://localhost:4000/health; done | sort | uniq -c
curl -si http://localhost:4000/health | grep -iE '^HTTP|retry-after|x-ratelimit'
```

Expected: mostly `200` plus a few `429`. A limited response has `retry-after` and `x-ratelimit-remaining: 0`. Wait a second and requests succeed again.

## 16. CORS preflight (React dev origin)

```bash
curl -i -X OPTIONS http://localhost:4000/api/auth/me \
  -H 'Origin: http://localhost:5173' \
  -H 'Access-Control-Request-Method: GET'
```

Expected: `204` with `access-control-allow-origin: http://localhost:5173` and `access-control-allow-credentials: true`. A different origin gets no `access-control-*` headers.

## 17. Proxy caching (optional, needs a config change)

Proxy caching is off by default. To try it, uncomment this line under `users:` in `config/config.exs` and restart the BFF:

```elixir
cache: [ttl_ms: 5_000, scope: :user],
```

Log in again (step 4), then:

```bash
curl -si -b jar.txt 'http://localhost:4000/api/services/users/items?page=1' | grep -i x-cache   # MISS
curl -si -b jar.txt 'http://localhost:4000/api/services/users/items?page=1' | grep -i x-cache   # HIT
curl -si -b jar.txt -X POST http://localhost:4000/api/services/users/items | grep -i x-cache    # (none)
curl -si -b jar.txt 'http://localhost:4000/api/services/users/items?page=1' | grep -i x-cache   # MISS again
```

Expected: the write clears the users service's cached GETs, so the next read goes back upstream.

## 18. Logout

```bash
curl -i -b jar.txt -c jar.txt -X POST http://localhost:4000/api/auth/logout
curl -i -b jar.txt http://localhost:4000/api/auth/me
```

Expected:

- Logout returns `200 {"ok":true}` and clears the cookie (`max-age=0`).
- `/me` then returns `401`.
- The user's cached entries are cleared too.

---

## Postman / Insomnia

- Base URL: `http://localhost:4000`. Send `POST /api/auth/login` with a raw JSON body. The client's cookie jar stores `wanaka_session` automatically, so later requests are authenticated.
- Watch the response headers `x-cache`, `x-upstream-backend`, `x-request-id` and `x-ratelimit-*`.
- Keep `GET /internal/lb/status` in a second tab while you toggle nodes through `POST http://127.0.0.1:<port>/_sim/control`.

## Reset

To get back to a clean state, restart the BFF (`Ctrl+C` twice, then `mix run --no-halt`). All sessions, cache and LB metrics are in memory. Restarting `mix wanaka.sim` resets every node's fault flags.

---

## Real auth service (wanaka_authentication)

Without `WANAKA_AUTH=sim`, `config/dev.exs` points the `auth` service at wanaka_authentication
(`http://127.0.0.1:3001`, override with `WANAKA_AUTH_URL`). Start it first, then:

```bash
mix wanaka.sim       # optional: users/orders only (the external auth node is not simulated)
mix run --no-halt

# Health: the auth backend should become "healthy" (probe: GET /api/wanaka/openapi.json)
curl -s localhost:4000/internal/lb/status | python3 -m json.tool | grep -A12 wanaka-auth-1

# Wrong credentials: the service's own envelope is passed through
curl -i -X POST localhost:4000/api/auth/login \
  -H 'content-type: application/json' -d '{"username":"nobody","password":"nope"}'
# Expected: 401 {"errorCode":"INVALID_CREDENTIALS",...}

# Real tenant (needs a row in wanaka_authentication's `tenants` table)
curl -i -c jar.txt -X POST localhost:4000/api/auth/login \
  -H 'content-type: application/json' -d '{"username":"<user_name>","password":"<password>"}'
# Expected: 200 {"user":{"id":"<user_id>","sub":"<user_id>","username":"<user_name>","aud":...,"exp":...}}
curl -b jar.txt localhost:4000/api/auth/me
```

`email` is accepted in place of `username`.

### Profile (wanaka_profiles on :3002)

With the real services, `GET /api/profile` forwards the session JWT to wanaka_profiles
(`GET /api/wanaka/profile/me`, user = JWT `sub`):

```bash
curl -s localhost:4000/internal/lb/status | python3 -m json.tool | grep -A12 wanaka-profiles-1   # healthy
curl -i localhost:4000/api/profile                  # 401 without a session
curl -i -b jar.txt localhost:4000/api/profile       # 200 profile, or 404 PROFILE_NOT_FOUND

# Create (204; 409 PROFILE_ALREADY_EXISTS if there is one) / update (204; 404 if there is none).
# All 8 fields are required by wanaka_profiles (empty strings are fine); other fields are dropped.
P='{"firstname":"Ada","lastname":"Lovelace","email":"ada@example.com","cellphone":"","phone":"","gender":"","address":"","city":"London"}'
curl -i -b jar.txt -X POST localhost:4000/api/profile -H 'content-type: application/json' -d "$P"
curl -i -b jar.txt -X PUT  localhost:4000/api/profile -H 'content-type: application/json' -d "$P"
```

Note: these write to the developer's `wanaka_profiles` database.

If wanaka_profiles answers 401 `TOKEN_EXPIRED` (or the JWT's `exp` has passed), the BFF ends the
session: `401 {"error":"session_expired",...}` and the cookie is cleared. Any other 401 for a live
token (e.g. `TOKEN_OUTDATED` when wanaka_authentication runs a build from before `token_use`, or
`INVALID_TOKEN` when the JWT secrets differ) keeps the session and returns
`502 {"error":"upstream_auth_rejected",...}`; restart/rebuild the services to fix the cause.

In dev the real services are not health-probed (`start_health_checker: false`), so
`/internal/lb/status` shows them `healthy` until requests fail.

In simulator mode (`WANAKA_AUTH=sim`) the users nodes serve the same routes (GET/POST/PUT),
keeping saved profiles in memory until `mix wanaka.sim` restarts. Without a saved one, subjects
ending in `noprofile` have no profile (GET/PUT 404, POST creates) and others get a generated one
(POST 409); subjects ending in `expired` get 401 `TOKEN_EXPIRED` (session ends) and in `outdated`
401 `TOKEN_OUTDATED` (BFF answers 502, session kept). JSON-mode simulator logins are all
`user-42`, who has a generated profile.

### Financial data (wanaka_financial on :3003)

```bash
curl -i localhost:4000/api/assets                               # 401 without a session
curl -s -b jar.txt localhost:4000/api/assets                    # [] for a new user
curl -s -b jar.txt -X POST localhost:4000/api/expenses -H 'content-type: application/json' \
  -d '{"date":"2026-12-01","amount":12.5,"currency":"USD","category":"transportation","description":"Uber"}'
curl -s -b jar.txt 'localhost:4000/api/expenses?from=2026-12-01&to=2026-12-31'
curl -s -b jar.txt -X PUT localhost:4000/api/preferences -H 'content-type: application/json' -d '{"baseCurrency":"EUR"}'
curl -s -b jar.txt 'localhost:4000/api/fx/rates?base=EUR'
curl -s -b jar.txt 'localhost:4000/api/net-worth?currency=USD' | python3 -m json.tool
```

These write to the developer's `wanaka_financial` database. In simulator mode the financial node
serves fixed sample assets/valuations (net worth −108,306.52 USD, `missingRates: ["XYZ"]`) and
echoes writes.
