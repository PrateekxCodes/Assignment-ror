# Processing Request Service

A production-grade Rails API service that accepts processing requests, handles them via background jobs, and provides robust idempotency, retry logic, concurrency safety, and cancellation support.

---

## Table of Contents

- [Architecture Overview](#architecture-overview)
- [Design Decisions](#design-decisions)
- [Setup](#setup)
- [API Reference](#api-reference)
- [Edge Case Handling](#edge-case-handling)
- [Running Tests](#running-tests)
- [Tech Stack](#tech-stack)
- [Production Considerations](#production-considerations)

---

## Architecture Overview

```
Client → API Controller → DB (create with idempotency key)
                        → Sidekiq Job (async processing)
                              ↓
                        Simulated downstream service
                              ↓
                        DB (update status: completed / failed)
```

**Request lifecycle:**

1. Client sends `POST /api/v1/processing_requests` with an `X-Idempotency-Key` header
2. Controller checks for existing request with that key (duplicate detection)
3. If new: creates record with `status: pending`, enqueues `ProcessRequestJob`
4. If duplicate: returns the existing record with appropriate status code
5. Background job transitions the request through `pending → processing → completed/failed`
6. Client can poll `GET /api/v1/processing_requests/:id` or use `cancel`/`retry` actions

---

## Design Decisions

### 1. Idempotency via Unique Key

Every request requires an `X-Idempotency-Key` header (or `idempotency_key` param). This key has a **unique database index**, guaranteeing that even under race conditions (two simultaneous requests with the same key), only one record is created. The controller handles `ActiveRecord::RecordNotUnique` gracefully.

**Why?** Client retries (network timeouts, load balancer retries) must not create duplicate work. The DB constraint is the ultimate safety net — application-level checks alone are vulnerable to TOCTOU races.

### 2. Optimistic Locking (`lock_version`)

The `ProcessingRequest` model uses Rails' built-in optimistic locking. If two workers or requests try to update the same record simultaneously, one gets an `ActiveRecord::StaleObjectError`, preventing data corruption.

**Why?** Pessimistic locking (SELECT FOR UPDATE) holds DB locks and doesn't scale well under high concurrency. Optimistic locking is conflict-free in the common case and only pays a cost during actual races.

### 3. Explicit State Machine

Status transitions are guarded by methods like `mark_processing!`, `mark_completed!`, `mark_failed!`, and `mark_cancelled!`. Each validates the current state before transitioning, raising `InvalidTransition` for illegal moves.

**Why?** Prevents bugs like completing an already-cancelled request or retrying something that's already processing. The state machine is intentionally simple (no gem dependency) since the flow is linear.

### 4. Background Job Safety

- **Guard clauses:** The job checks if the request is already terminal or processing before doing work
- **`discard_on ActiveRecord::RecordNotFound`:** If the record was deleted, the job silently exits
- **`ActiveRecord::StaleObjectError` handling:** If another worker already claimed the record, the job exits gracefully
- **Failure isolation:** Downstream errors are caught, the request is marked `failed` with the error message, and the attempt counter increments

### 5. Retry Logic

- Requests track `attempts` count (max 5 by default)
- Failed requests can be retried via `POST /api/v1/processing_requests/:id/retry`
- The retry endpoint validates `retryable?` (failed + under max attempts) before re-enqueuing
- Sidekiq's native retry mechanism provides automatic exponential backoff for transient failures

### 6. Cancellation

- `POST /api/v1/processing_requests/:id/cancel` transitions to `cancelled`
- The background job checks for terminal state before processing, so a cancelled request won't be processed even if a job was already enqueued
- Terminal requests (completed/cancelled) cannot be cancelled again → returns 409

### 7. When NOT to Retry

The system distinguishes between retryable and non-retryable scenarios:
- **Retryable:** Downstream timeouts, transient 5xx errors, network blips
- **Not retryable:** Validation errors (`ArgumentError`, `RecordInvalid`), max attempts exceeded, cancelled requests

The job's `non_retryable_error?` method classifies errors, and permanently-failed requests are logged distinctly.

### 8. Timeout Protection

All downstream calls are wrapped in `Timeout.timeout(30)` to prevent hung workers. A custom `DownstreamTimeoutError` is raised on timeout, treated identically to downstream failures — the request is marked failed and can be retried.

### 9. Circuit Breaker

A per-process circuit breaker tracks consecutive downstream failures. After 5 consecutive failures, the circuit "opens" and subsequent jobs are re-enqueued with a 60-second delay instead of hitting the failing downstream service. Success resets the counter.

**Why?** Prevents cascading failures when a downstream service is down. Instead of exhausting all retry attempts during an outage, the system backs off and tries later.

### 10. Rate Limiting (Rack::Attack)

Three throttle layers protect the API:
- **60 requests/min per IP** across all API endpoints
- **20 POST requests/min per IP** for write operations
- **5 requests/min per idempotency key** to prevent key-specific abuse

Throttled requests receive `429 Too Many Requests` with a `Retry-After` header.

### 11. Input Validation

- `request_type` must be one of: `payment`, `notification`, `report`, `webhook`
- Payload size is capped at 64KB to prevent memory abuse
- Both validations return `400 Bad Request` with descriptive errors

### 12. Transactional Create + Enqueue

The record creation and job enqueue happen inside an `ActiveRecord::Base.transaction` block. If the enqueue raises an exception, the DB record is rolled back — preventing orphaned records stuck in `pending` forever.

### 13. Request ID Tracing

Every API response includes an `X-Request-Id` header. Clients can pass their own or let the server generate one. The request ID is tagged in all log output via `config.log_tags = [:request_id]`, enabling end-to-end request tracing across API → job → downstream.

### 14. Data Integrity Validation

- `payload` and `result` are validated as syntactically correct JSON at the model level
- Field length limits: payload (64KB), result (1MB), error_message (10KB)
- Prevents storage of corrupted data and unbounded field growth

### 15. Readiness Health Check

`GET /health/readiness` verifies DB and Redis connectivity, returning `503` if either is unreachable. Separate from the liveness probe (`GET /up`) for proper Kubernetes-style health checking.

---

## Setup

### Prerequisites

- Ruby 4.0.2 (via rbenv)
- Redis (for Sidekiq)
- SQLite3

### Installation

```bash
# Clone the repo
git clone <repo-url> && cd task

# Copy environment config
cp .env.example .env

# Install dependencies
bundle install

# Create and migrate the database
bin/rails db:create db:migrate

# Run the test suite
bin/rails test

# Start the server
bin/rails server

# Start Sidekiq (in another terminal)
bundle exec sidekiq -C config/sidekiq.yml
```

---

## API Reference

### Create a Processing Request

```
POST /api/v1/processing_requests
Headers: X-Idempotency-Key: <unique-key>
Content-Type: application/json

{
  "request_type": "payment",
  "payload": { "amount": 100, "currency": "USD" }
}
```

| Response | Meaning |
|----------|---------|
| `202 Accepted` | New request created and enqueued |
| `200 OK` | Duplicate key — returning existing completed/failed request |
| `202 Accepted` | Duplicate key — existing request still pending/processing |
| `400 Bad Request` | Missing idempotency key or request_type |
| `409 Conflict` | Duplicate key for a cancelled request |

### Get Request Status

```
GET /api/v1/processing_requests/:id
```

Returns `200` with full request details including status, result, attempts, timestamps.

### List Requests

```
GET /api/v1/processing_requests?status=pending&limit=20&cursor=42
```

Cursor-based pagination. Use `meta.next_cursor` from the response for the next page.

**Response:**
```json
{
  "data": [ ... ],
  "meta": { "count": 20, "next_cursor": 22 }
}
```

### Cancel a Request

```
POST /api/v1/processing_requests/:id/cancel
```

| Response | Meaning |
|----------|---------|
| `200 OK` | Successfully cancelled |
| `409 Conflict` | Already completed/cancelled |

### Retry a Failed Request

```
POST /api/v1/processing_requests/:id/retry
```

| Response | Meaning |
|----------|---------|
| `202 Accepted` | Retry enqueued |
| `409 Conflict` | Not retryable (wrong status or max attempts) |
### Health & Readiness Check

```
GET /up              # Liveness: 200 if app booted
GET /health/readiness # Readiness: checks DB + Redis connectivity
```

**Readiness response:**
```json
{
  "status": "ok",
  "checks": {
    "database": { "status": "ok" },
    "redis": { "status": "ok" }
  }
}
```
Returns `503 Service Unavailable` if any dependency is down.
---

## Edge Case Handling

| Scenario | How It's Handled |
|----------|-----------------|
| **Duplicate requests** | Idempotency key + unique DB index. Second request returns existing record. |
| **Retry duplication** | `attempts` counter + `MAX_ATTEMPTS` cap. Background job checks state before processing. |
| **Downstream failure** | Caught and recorded. Request marked `failed` with error message. Retryable via API. |
| **User cancellation** | `cancel` endpoint transitions to `cancelled`. Job checks terminal state before work. |
| **Concurrent updates** | Optimistic locking (`lock_version`). Stale updates raise `StaleObjectError` → 409 Conflict. |
| **Race on create** | `RecordNotUnique` caught in controller. Falls back to returning existing record. |
| **Slow processing** | Async via Sidekiq. API returns `202 Accepted` immediately. Client polls for status. |
| **Data corruption** | DB-level NOT NULL constraints, status validation, guarded state transitions, JSON format validation on payload/result, field length limits. |
| **When NOT to retry** | Cancelled/completed requests, max attempts reached, validation errors → 409 Conflict. Non-retryable errors classified in job. |
| **Timeout / hung downstream** | 30-second timeout per call. `DownstreamTimeoutError` caught and recorded. |
| **Cascading failure** | Circuit breaker opens after 5 consecutive failures. Jobs re-enqueued with 60s delay. |
| **Rate limiting / abuse** | Rack::Attack throttles per IP (60/min), per POST (20/min), per key (5/min). |
| **Oversized payload** | 64KB payload limit enforced before DB insert. Returns 400. |
| **Invalid request type** | Allowlisted types only (`payment`, `notification`, `report`, `webhook`). |
| **Orphaned pending records** | Transactional create+enqueue prevents enqueue failures from leaving orphans. |

---

## Running Tests

```bash
bin/rails test                    # Run all 54 tests
bin/rails test test/models/       # Model tests only (19)
bin/rails test test/controllers/  # Controller tests only (23)
bin/rails test test/jobs/         # Job tests only (8)
bin/rails test test/integration/  # Full flow integration tests (4)
```

### Test Coverage

- **Model tests (19):** Validations, uniqueness, state transitions, guard clauses, helper methods, JSON validation, field length constraints
- **Controller tests (23):** All endpoints, idempotency, duplicate handling, cancellation, retry, error responses, payload/request_type validation, cursor pagination, concurrent create race, RecordNotUnique handling
- **Job tests (8):** Success path, skip terminal, skip cancelled, downstream failure, timeout handling, stale object (race condition), circuit breaker, missing record
- **Integration tests (4):** Full create→process→complete, create→fail→retry→complete, create→cancel→skip-job, status polling lifecycle

---

## Tech Stack

| Component | Choice | Rationale |
|-----------|--------|-----------|
| Framework | Rails 8.1 (API mode) | Standard, well-tested, fast for API services |
| Background Jobs | Sidekiq | Battle-tested, Redis-backed, native retry with backoff |
| Database | SQLite3 | Simple for development; swap to PostgreSQL for production |
| Locking | Optimistic (lock_version) | Scales well, no held DB locks |
| Idempotency | Client-provided key + DB unique index | Industry standard pattern (Stripe, AWS) |
| Rate Limiting | Rack::Attack | Lightweight, configurable per-route throttling |
| Circuit Breaker | Custom in-process | Simple, no external dependency; use Redis for multi-worker in production |

---

## Database Schema

```
processing_requests
├── id (bigint, PK)
├── idempotency_key (string, NOT NULL, UNIQUE INDEX)
├── request_type (string, NOT NULL)
├── payload (text)
├── status (string, NOT NULL, default: "pending", INDEX)
├── result (text)
├── error_message (text)
├── attempts (integer, NOT NULL, default: 0)
├── lock_version (integer, NOT NULL, default: 0)
├── started_at (datetime)
├── completed_at (datetime)
├── created_at (datetime)
└── updated_at (datetime)
```

---

## Production Considerations

### Scaling to PostgreSQL

Replace `sqlite3` with `pg` gem and set `DATABASE_URL`. Advisory locks (`SELECT FOR UPDATE NOWAIT`) can supplement optimistic locking for hot-path operations.

### Multi-Worker Circuit Breaker

The current circuit breaker is per-process. For multi-worker Sidekiq deployments, store failure counts in Redis:

```ruby
Redis.current.incr("circuit:downstream:failures")
Redis.current.expire("circuit:downstream:failures", 120)
```

### Monitoring

- **Sidekiq Web UI**: Mount at `/sidekiq` for queue visibility
- **StatsD/Prometheus**: Instrument `ProcessRequestJob` with counters for success, failure, timeout, circuit_open
- **Alerting**: Alert when `attempts >= MAX_ATTEMPTS` (permanently failed) or circuit breaker opens

### Dead Letter Queue

Sidekiq moves jobs to the Dead Set after exhausting retries. Monitor `Sidekiq::DeadSet` size and set up alerts for growth.

### Health Check

The app exposes `GET /up` (Rails built-in) for load balancer liveness probes. For readiness, verify Redis connectivity in a custom endpoint.
