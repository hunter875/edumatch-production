# Spec: BUG-CLOUD-001 — Fix `auth-service` HTTP 500 on Malformed JSON & Unsupported HTTP Methods

- **Declared Risk:** R3 (auto-enforced by `backend-java/auth-service/**`)
- **Goal:** Map standard Spring Web client request errors in `auth-service` `GlobalExceptionHandler` to proper 4xx status codes (`400`, `405`, `415`) instead of falling through to `HTTP 500`.
- **Non-Goals:** Do not change JWT authentication logic, `SecurityConfig`, refresh token rotation, or `JwtAuthenticationEntryPoint` (tracked separately in `BUG-CLOUD-002`).
- **File Scope:**
  - `backend-java/auth-service/src/main/java/com/example/jwt/example/exception/GlobalExceptionHandler.java`
  - `backend-java/auth-service/src/test/java/com/example/jwt/example/exception/GlobalExceptionHandlerTest.java`
- **Rollback Plan (Required for R3):** Revert `GlobalExceptionHandler.java` and remove `GlobalExceptionHandlerTest.java` via `git revert <commit>`; zero DB/schema impact.

## Immutable Acceptance Criteria

| AC | Given / Condition | Required Outcome |
| :--- | :--- | :--- |
| AC-01 | `POST /api/auth/login` with malformed JSON (`{bad-json`) | Returns `HTTP 400 Bad Request` with JSON `{"success":false,"message":"..."}` (no 500, no stack trace leaked) |
| AC-02 | `PUT`, `PATCH`, or `DELETE /api/auth/login` | Returns `HTTP 405 Method Not Allowed` with JSON `{"success":false,"message":"..."}` |
| AC-03 | `POST /api/auth/login` with unsupported `Content-Type: text/plain` | Returns `HTTP 415 Unsupported Media Type` with JSON `{"success":false,"message":"..."}` |
| AC-04 | `MethodArgumentNotValidException` with 0 field errors (object-level error only) | Returns `HTTP 400 Bad Request` safely without throwing `IndexOutOfBoundsException` |
| AC-05 | Unexpected internal `RuntimeException` | Still returns `HTTP 500 Internal Server Error` with generic `{"success":false,"message":"An unexpected error occurred"}` |
