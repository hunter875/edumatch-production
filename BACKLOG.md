# EduMatch Backlog (Local Drafts)

> Pilot mode: External issue publishing (GitHub/GitLab) is disabled by default. All out-of-scope bugs, cloud staging findings, and P2 improvements are recorded here first.

---

## [BUG-CLOUD-001] `auth-service` returns HTTP 500 on malformed JSON and unsupported HTTP methods

- **Severity:** P1
- **Confidence:** High
- **Category:** bug
- **Location:** `POST|PUT|PATCH|DELETE /api/auth/login` (`backend-java/auth-service`)

### Trigger & Reproduction
1. `curl -sk -X POST -H "Content-Type: application/json" -d '{bad-json' https://localhost/api/auth/login`
2. Observed: `HTTP 500` with `{"success":false,"message":"An unexpected error occurred"}` and `JsonParseException` stack trace in `edumatch-staging-auth-service-1`. Same `HTTP 500` observed in Nginx gateway logs for `PUT`, `PATCH`, `DELETE /api/auth/login`.
3. Expected: `HTTP 400 Bad Request` for malformed JSON; `HTTP 405 Method Not Allowed` for unsupported HTTP methods.

### Real Impact
- Pollutes 5xx alerting/observability metrics with client-side bad requests and masks real server outages.

### Root Cause
- Global exception handler in `auth-service` catches broad `Exception` without explicit mappings for `HttpMessageNotReadableException` (`400`) and `HttpRequestMethodNotSupportedException` (`405`).

### Proposed Options
- **Option A (Root Fix):** Add dedicated `@ExceptionHandler` methods for `HttpMessageNotReadableException` (`400`) and `HttpRequestMethodNotSupportedException` (`405`) in `auth-service`'s `@RestControllerAdvice` + add regression unit tests.

---

## [BUG-CLOUD-002] `GET /api/auth/me` returns empty body on HTTP 401 and logs client 401s at ERROR level

- **Severity:** P2
- **Confidence:** High
- **Category:** bug
- **Location:** `GET /api/auth/me` (`JwtAuthenticationEntryPoint` & `JwtTokenProvider` in `backend-java/auth-service`)

### Trigger & Reproduction
1. `curl -sk -H "Authorization: Bearer invalid.jwt.token" https://localhost/api/auth/me`
2. Observed: `HTTP 401` with 0-byte empty body; `auth-service` logs `ERROR` for `Invalid JWT signature or format` and `Unauthorized error`.
3. Expected: Consistent JSON error envelope (`{"status":401,"code":"UNAUTHORIZED","message":"..."}`) and `WARN`/`DEBUG` log level for expected invalid client tokens.

### Real Impact
- Frontend/clients calling `response.json()` on 401 can throw JSON parse errors; `ERROR` logs create false-positive alarms.

### Root Cause
- `JwtAuthenticationEntryPoint` sends empty 401 response and logs with `logger.error(...)`.

---

## [BUG-CLOUD-003] `nginx-gateway` exposes server version, lacks HSTS/CSP, and `/health` routing is inconsistent

- **Severity:** P2
- **Confidence:** High
- **Category:** security
- **Location:** `nginx-gateway/` (`https://localhost/` and `/health`, `/api/matching/health`)

### Trigger & Reproduction
1. `curl -skI https://localhost/` -> returns `Server: nginx/1.31.6`, missing `Strict-Transport-Security` and `Content-Security-Policy`.
2. `GET /health` routes directly to `Matching Service` instead of an aggregated gateway health endpoint; `GET /api/matching/health` returns `404 {"detail":"Not Found"}`.

### Real Impact
- Exposes exact Nginx version to scanners; missing standard browser security headers; confusing health endpoint mapping for monitoring probes.

### Root Cause
- Missing `server_tokens off;` and HSTS/CSP headers in Nginx config; `/health` proxy rule points directly to matching-service.

---

## [BUG-CLOUD-004] `matching-consumer` lacks Docker healthcheck and races RabbitMQ on cold boot

- **Severity:** P2
- **Confidence:** High
- **Category:** cloud
- **Location:** `edumatch-staging-matching-consumer-1` (`docker-compose.yml` / `matching-service`)

### Trigger & Reproduction
1. Cold-boot EC2 `edumatch-aws-staging` and inspect `docker ps` + `docker logs edumatch-staging-matching-consumer-1`.
2. Observed: Container shows no `(healthy)` status and logs `pika.exceptions.AMQPConnectionError: ConnectionRefusedError(111)` before eventually reconnecting.

### Real Impact
- Container orchestration cannot detect a dead/stuck consumer; noisy startup errors on every deploy/reboot.

### Root Cause
- Missing `depends_on: rabbitmq: condition: service_healthy` and missing container `healthcheck`.

---

## [BUG-CLOUD-005] CI/Cloud JVM version drift (Java 17 in CI vs Java 21 in Staging) & zero swap on EC2

- **Severity:** P2
- **Confidence:** High
- **Category:** cloud
- **Location:** `.github/workflows/ci.yml` & `edumatch-aws-staging` (`i-019a0c2a898eb9800`)

### Trigger & Reproduction
1. `.github/workflows/ci.yml` sets up `java-version: "17"`, while staging `scholarship-service` boots on `Java 21.0.12.1`.
2. `free -m` on EC2 shows `7783 MB` RAM and `Swap: 0` while running 13 containers (3 JVMs + 4 DBs + Redis + RabbitMQ + Next.js + Python).
3. Java services log `spring.jpa.open-in-view is enabled by default`.

### Real Impact
- Subtle JVM runtime differences between CI and Cloud; OOM-killer risk under load spikes; held DB connections during view rendering.

### Root Cause
- Toolchain version mismatch between CI workflow and Dockerfiles; EC2 instance provisioned without swapfile; default Spring JPA setting not disabled.

---

## [BUG-CLOUD-006] `scholarship-service` returns HTTP 500 on invalid `sort` query parameter

- **Severity:** P1
- **Confidence:** High
- **Category:** bug
- **Location:** `GET /api/scholarships?sort=nonexistentField,desc` (`backend-java/scholarship-service`)

### Trigger & Reproduction
1. `curl -sk "https://localhost/api/scholarships?sort=nonexistentField,desc"`
2. Observed: `HTTP 500` `{"status":500,"code":"INTERNAL_ERROR","message":"Unexpected server error."}`
3. Expected: `HTTP 400 Bad Request` (or whitelist allowed sort properties).

### Real Impact
- Any malformed client sort parameter triggers an unhandled 500 error and pollutes 5xx alerts.

### Root Cause
- Spring Data JPA `PropertyReferenceException` is not caught or mapped to `400` in `scholarship-service` `GlobalExceptionHandler` (and sort fields are not allowlisted).

---

## [BUG-CLOUD-007] `chat-service` returns HTTP 500 on unsupported HTTP methods

- **Severity:** P1
- **Confidence:** High
- **Category:** bug
- **Location:** `DELETE /api/v1/chat/health` (`backend-java/chat-service`)

### Trigger & Reproduction
1. `curl -sk -X DELETE https://localhost/api/v1/chat/health`
2. Observed: `HTTP 500` `{"status":500,"code":"INTERNAL_ERROR","message":"An unexpected error occurred"}`
3. Expected: `HTTP 405 Method Not Allowed`.

### Real Impact
- Unsupported HTTP methods trigger 5xx server error alerts instead of standard 405 client responses.

### Root Cause
- Missing `HttpRequestMethodNotSupportedException` handler in `chat-service` `GlobalExceptionHandler`.

---

## [BUG-CLOUD-008] `auth-service` container runs at 72% memory limit at idle (`370MiB / 512MiB`)

- **Severity:** P2
- **Confidence:** High
- **Category:** cloud
- **Location:** `edumatch-staging-auth-service-1` (`docker-compose.yml` memory limits)

### Trigger & Reproduction
1. Run `docker stats --no-stream` on `edumatch-aws-staging` at idle (`0.12%` CPU).
2. Observed: `edumatch-staging-auth-service-1` uses `370.3MiB / 512MiB` (`72.33%`), while `scholarship-service` and `chat-service` have `768MiB` limits; `rabbitmq-1` is at `156.9MiB / 256MiB` (`61.30%`).

### Real Impact
- High risk of OOMKill (exit 137) on `auth-service` under concurrent login/token traffic spikes, especially with `Swap: 0` on EC2.

### Root Cause
- Tight `512MiB` container memory limit for a Spring Boot JVM service without explicit `-Xmx` headroom alignment.

---

## [BUG-UI-001] Frontend API calls target unreachable `https://edumatch.staging.local` instead of relative `/api/...`

- **Severity:** P0
- **Confidence:** High
- **Category:** bug
- **Location:** Frontend API client (`frontend/src/...`, observed on `https://47.129.217.79/user/scholarships`)

### Trigger & Reproduction
1. Open `https://47.129.217.79/user/scholarships` in browser.
2. Observed: Browser sends `POST https://edumatch.staging.local/api/auth/refresh` and `GET https://edumatch.staging.local/api/v1/scholarships?isPublic=true&currentDate=2026-12-16&page=0&size=12` -> `net::ERR_CONNECTION_REFUSED` + console `TypeError: Failed to fetch`. Page stays stuck on `scholarshipList.loading` with `0` scholarships and empty filter lists.
3. Expected: API calls use same-origin relative `/api/...` paths so staging works via Public IP or any domain.

### Real Impact
- Public scholarship discovery and auth refresh are completely broken on AWS staging when accessed via Public IP.

---

## [BUG-UI-002] Broken `/scholarships`, `/terms`, and `/privacy` links return HTTP 404

- **Severity:** P1
- **Confidence:** High
- **Category:** ux
- **Location:** Mobile nav menu `"Học bổng"`, footer `"Khám phá học bổng"`, `/terms`, `/privacy`

### Trigger & Reproduction
1. Open mobile menu on `/` (`390x844`) and click `"Học bổng"` (links to `/scholarships` instead of `/user/scholarships`), or click `/terms` / `/privacy`.
2. Observed: `HTTP 404 Not Found` (`This page could not be found.`).

---

## [BUG-UI-003] Desktop header collapses to hamburger on subpages (`1280x800`) & mobile menu omits links

- **Severity:** P1
- **Confidence:** High
- **Category:** ux
- **Location:** Shared Navbar component (`frontend/src/components/...`)

### Trigger & Reproduction
1. Visit `/user/scholarships`, `/auth/login`, `/auth/register` at `1280x800` -> desktop navigation collapses into hamburger icon.
2. On mobile `/` (`390x844`), menu omits `Giới thiệu` and `Liên hệ`.

---

## [BUG-UI-004] `/auth/register` & `/auth/login` empty-submit validation and visual defects

- **Severity:** P2
- **Confidence:** High
- **Category:** ux
- **Location:** `/auth/register` & `/auth/login`

### Trigger & Reproduction
1. Submit empty `/auth/register` -> duplicate validation messages (1 red, 1 black) under 5 fields; black error text on `Giới tính` & Terms; leading icons drop onto bottom input border.
2. Submit empty `/auth/login` -> shows inline required errors AND pops misleading toast `"Email hoặc mật khẩu không đúng. Vui lòng thử lại."`; top `E` logo is white-on-white invisible.

---

## [BUG-UI-005] Raw i18n keys, concatenated VI/EN footer headings, `$0 - $0` default chip & mobile search squeeze

- **Severity:** P2
- **Confidence:** High
- **Category:** ux
- **Location:** Footer & `/user/scholarships`

### Trigger & Reproduction
1. Raw i18n keys visible: `footer.allRights`, `scholarshipList.loading`.
2. Footer headings concatenate VI+EN (`"Liên kết nhanhQuick Links"`, `"Hỗ trợSupport"`, `"Liên lạc với chúng tôiGet in Touch"`).
3. `/user/scholarships` initializes with active `$0 - $0` filter chip (`Bộ lọc đang hoạt động (1)`); on `390x844` mobile, search input is squeezed to ~100px (`"Tìm kiế..."`) beside `"Lọc Nâng Cao 1"`.
