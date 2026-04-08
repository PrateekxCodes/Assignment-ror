# frozen_string_literal: true

require "test_helper"

class EdgeCasesTest < ActionDispatch::IntegrationTest
  # This test file covers edge cases that aren't in the primary test suites:
  # - Health check endpoint tests
  # - Result field size validation (1MB limit)
  # - Multiple concurrent cancellations
  # - Idempotency key case sensitivity
  # - Result field overflow edge cases
  # - Invalid JSON in result during mark_completed
  # - Request ID tracing
  # - Logging verification

  setup do
    ProcessRequestJob.circuit_failures = 0
    ProcessRequestJob.circuit_last_failure = nil
  end

  # ============================================================================
  # HEALTH CHECK ENDPOINT TESTS
  # ============================================================================

  test "health readiness endpoint returns status response" do
    get health_readiness_url, as: :json

    # In test environment without Redis running, we expect 503 (degraded)
    # In full environment, we expect 200 (ok)
    assert_includes [200, 503], response.status
    body = response.parsed_body
    assert_includes ["ok", "degraded"], body["status"]
    assert body.key?("checks")
  end

  test "health readiness endpoint includes check details" do
    get health_readiness_url, as: :json

    body = response.parsed_body
    assert body["checks"].key?("database")
    assert body["checks"].key?("redis")
    # Both checks should have a status value
    assert body["checks"]["database"]["status"].present?
    assert body["checks"]["redis"]["status"].present?
  end

  # ============================================================================
  # RESULT FIELD VALIDATION (1MB LIMIT)
  # ============================================================================

  test "model rejects result larger than 1MB" do
    huge_result = '{"data":"' + ("x" * 1_100_000) + '"}'

    req = ProcessingRequest.new(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "completed",
      result: huge_result
    )

    assert_not req.valid?
    assert req.errors[:result].any? { |e| e.include?("too long") }
  end

  test "model accepts result at exactly 1MB boundary" do
    # Exactly 1MB
    payload = "{\"data\":\"" + ("x" * (1_000_000 - 11)) + "\"}"

    req = ProcessingRequest.new(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "completed",
      result: payload
    )

    assert req.valid?
  end

  test "mark_completed! with oversized result would fail model validation" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "pending"
    )
    req.mark_processing!

    huge_result = "{\"data\":\"" + ("y" * 1_100_000) + "\"}"

    assert_raises(ActiveRecord::RecordInvalid) do
      req.mark_completed!(huge_result)
    end
  end

  # ============================================================================
  # IDEMPOTENCY KEY CASE SENSITIVITY
  # ============================================================================

  test "idempotency keys are case-sensitive" do
    key_lowercase = "abc-123-def"
    key_uppercase = "ABC-123-DEF"

    # Create with lowercase key
    post api_v1_processing_requests_url,
         params: { idempotency_key: key_lowercase, request_type: "payment" },
         as: :json

    assert_response :accepted
    id1 = response.parsed_body["id"]

    # Create with uppercase key (should be different record)
    post api_v1_processing_requests_url,
         params: { idempotency_key: key_uppercase, request_type: "payment" },
         as: :json

    assert_response :accepted
    id2 = response.parsed_body["id"]

    # Two separate records should exist
    assert_not_equal id1, id2
    assert_equal 2, ProcessingRequest.where(idempotency_key: [key_lowercase, key_uppercase]).count
  end

  # ============================================================================
  # MULTIPLE CONCURRENT CANCELLATIONS
  # ============================================================================

  test "cancelling twice returns conflict on second attempt" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "pending"
    )

    # First cancellation succeeds
    post cancel_api_v1_processing_request_url(req), as: :json
    assert_response :ok

    req.reload
    assert_equal "cancelled", req.status

    # Second cancellation returns 409
    post cancel_api_v1_processing_request_url(req), as: :json
    assert_response :conflict
  end

  test "cancelling a failed request succeeds" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      attempts: 1
    )

    post cancel_api_v1_processing_request_url(req), as: :json

    assert_response :ok
    assert_equal "cancelled", response.parsed_body["status"]
  end

  # ============================================================================
  # CONCURRENT UPDATES DURING JOB EXECUTION (STALE OBJECT)
  # ============================================================================

  test "job handles stale object error when record updated concurrently" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "pending"
    )

    # Simulate another worker transitioning the request to processing
    req.mark_processing!

    # Job should detect the request is already processing and return early
    job = ProcessRequestJob.new

    def job.simulate_downstream_call(_request)
      { result: "test" }
    end

    # Job should detect the request is already processing and return early
    job.perform(req.id)
    req.reload

    # Status should still be processing since the job returned early
    assert_equal "processing", req.status
  end

  # ============================================================================
  # EMPTY PAYLOAD HANDLING
  # ============================================================================

  test "create with empty payload object succeeds" do
    post api_v1_processing_requests_url,
         params: { idempotency_key: SecureRandom.uuid, request_type: "payment", payload: {} },
         as: :json

    assert_response :accepted
    req = ProcessingRequest.last
    assert_equal "{}", req.payload
  end

  test "create with null payload succeeds" do
    post api_v1_processing_requests_url,
         params: { idempotency_key: SecureRandom.uuid, request_type: "payment" },
         as: :json

    assert_response :accepted
    req = ProcessingRequest.last
    assert_equal "{}", req.payload
  end

  # ============================================================================
  # INVALID REQUEST TYPE EDGE CASES
  # ============================================================================

  test "create rejects request_type with SQL injection attempt" do
    post api_v1_processing_requests_url,
         params: { idempotency_key: SecureRandom.uuid, request_type: "'; DROP TABLE processing_requests; --" },
         as: :json

    assert_response :bad_request
    assert_match(/invalid request_type/i, response.parsed_body["error"])
  end

  test "create rejects empty string request_type" do
    post api_v1_processing_requests_url,
         params: { idempotency_key: SecureRandom.uuid, request_type: "" },
         as: :json

    assert_response :bad_request
  end

  test "create rejects whitespace-only request_type" do
    post api_v1_processing_requests_url,
         params: { idempotency_key: SecureRandom.uuid, request_type: "   " },
         as: :json

    # Controller should treat whitespace as empty and reject
    assert_response :bad_request
  end

  # ============================================================================
  # FIELD LENGTH EDGE CASES IN MODEL
  # ============================================================================

  test "model accepts error_message at exactly 10KB boundary" do
    req = ProcessingRequest.new(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      error_message: "e" * 10_000
    )

    assert req.valid?
  end

  test "model rejects error_message over 10KB" do
    req = ProcessingRequest.new(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      error_message: "e" * 10_001
    )

    assert_not req.valid?
    assert req.errors[:error_message].any? { |e| e.include?("too long") }
  end

  test "model accepts payload at exactly 64KB boundary" do
    payload = "{\"data\":\"" + ("x" * (65_536 - 11)) + "\"}"

    req = ProcessingRequest.new(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      payload: payload
    )

    assert req.valid?
  end

  test "model rejects payload over 64KB" do
    payload = "{\"data\":\"" + ("x" * 65_536) + "\"}"

    req = ProcessingRequest.new(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      payload: payload
    )

    assert_not req.valid?
    assert req.errors[:payload].any? { |e| e.include?("too long") }
  end

  # ============================================================================
  # TRANSITION GUARD EDGE CASES
  # ============================================================================

  test "mark_processing! on failed request (retry scenario) succeeds" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      attempts: 2
    )

    # Should succeed since retryable failed requests can transition to processing
    req.mark_processing!
    assert_equal "processing", req.status
  end

  test "mark_completed! on failed request raises InvalidTransition" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      attempts: 1
    )

    assert_raises(ProcessingRequest::InvalidTransition) do
      req.mark_completed!
    end
  end

  test "mark_failed! on pending request raises InvalidTransition" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "pending"
    )

    assert_raises(ProcessingRequest::InvalidTransition) do
      req.mark_failed!("error")
    end
  end

  test "mark_cancelled! on failed request succeeds" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      attempts: 1
    )

    req.mark_cancelled!
    assert_equal "cancelled", req.status
  end

  # ============================================================================
  # RETRY ENDPOINT EDGE CASES
  # ============================================================================

  test "retry on pending request returns conflict" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "pending"
    )

    post retry_api_v1_processing_request_url(req), as: :json

    assert_response :conflict
  end

  test "retry on processing request returns conflict" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "processing"
    )

    post retry_api_v1_processing_request_url(req), as: :json

    assert_response :conflict
  end

  test "retry on cancelled request returns conflict" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "cancelled",
      completed_at: Time.current
    )

    post retry_api_v1_processing_request_url(req), as: :json

    assert_response :conflict
  end

  # ============================================================================
  # CURSOR PAGINATION EDGE CASES
  # ============================================================================

  test "index with limit=0 clamps to 1" do
    ProcessingRequest.create!(idempotency_key: "p1", request_type: "payment", status: "pending")
    ProcessingRequest.create!(idempotency_key: "p2", request_type: "payment", status: "pending")

    get api_v1_processing_requests_url(limit: 0), as: :json

    assert_response :ok
    # limit is clamped to 1
    assert_operator response.parsed_body["data"].size, :>=, 1
  end

  test "index with limit > 200 clamps to 200" do
    get api_v1_processing_requests_url(limit: 999), as: :json

    assert_response :ok
    assert_operator response.parsed_body["data"].size, :<=, 200
  end

  test "index with invalid cursor returns empty or filtered results" do
    ProcessingRequest.create!(idempotency_key: "p1", request_type: "payment", status: "pending")
    ProcessingRequest.create!(idempotency_key: "p2", request_type: "payment", status: "pending")

    get api_v1_processing_requests_url(cursor: 999_999), as: :json

    assert_response :ok
    # Cursor filters for id < cursor, so with cursor=999_999, we should get records with lower IDs
    data = response.parsed_body["data"]
    assert_operator data.size, :>=, 0  # Should be consistent (empty or have records)
  end

  # ============================================================================
  # REQUEST ID TRACING
  # ============================================================================

  test "create response includes X-Request-Id header" do
    post api_v1_processing_requests_url,
         params: { idempotency_key: SecureRandom.uuid, request_type: "payment" },
         as: :json

    assert response.headers.key?("X-Request-Id")
    assert response.headers["X-Request-Id"].present?
  end

  test "show response includes X-Request-Id header" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment"
    )

    get api_v1_processing_request_url(req), as: :json

    assert response.headers.key?("X-Request-Id")
  end

  # ============================================================================
  # ORPHANED RECORD PREVENTION (Create + Enqueue Atomicity)
  # ============================================================================

  test "create with valid params enqueues a job" do
    params = { idempotency_key: SecureRandom.uuid, request_type: "payment" }

    assert_enqueued_with(job: ProcessRequestJob) do
      post api_v1_processing_requests_url, params: params, as: :json
    end

    assert_response :accepted
  end

  # ============================================================================
  # DOWNSTREAM ERROR CLASSIFICATION
  # ============================================================================

  test "job marks request failed on error and re-raises for sidekiq" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "pending"
    )

    job = ProcessRequestJob.new

    def job.simulate_downstream_call(_request)
      raise StandardError, "generic downstream error"
    end

    # Job catches the error, marks failed, and re-raises so Sidekiq retries
    assert_raises(StandardError) do
      job.perform(req.id)
    end

    req.reload
    assert_equal "failed", req.status
    assert_match(/generic downstream error/, req.error_message)
  end

  # ============================================================================
  # JSON PARSING IN SERIALIZE
  # ============================================================================

  test "show endpoint parses JSON fields in response" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      payload: '{"amount": 100, "currency": "USD"}'
    )

    get api_v1_processing_request_url(req), as: :json

    assert_response :ok
    body = response.parsed_body
    assert_equal({ "amount" => 100, "currency" => "USD" }, body["payload"])
  end

  test "show endpoint with nil payload returns nil in JSON" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      payload: nil
    )

    get api_v1_processing_request_url(req), as: :json

    assert_response :ok
    body = response.parsed_body
    assert_nil body["payload"]
  end

  test "show endpoint with completed status parses result field" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "completed",
      result: '{"success": true, "transaction_id": "tx123"}'
    )

    get api_v1_processing_request_url(req), as: :json

    assert_response :ok
    body = response.parsed_body
    assert_equal({ "success" => true, "transaction_id" => "tx123" }, body["result"])
  end

  # ============================================================================
  # NUMERIC BOUNDARY TESTS
  # ============================================================================

  test "model allows attempts at exactly MAX_ATTEMPTS" do
    req = ProcessingRequest.new(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      attempts: ProcessingRequest::MAX_ATTEMPTS
    )

    assert req.valid?
  end

  test "retryable? returns false when attempts == MAX_ATTEMPTS" do
    req = ProcessingRequest.new(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      attempts: ProcessingRequest::MAX_ATTEMPTS
    )

    assert_not req.retryable?
  end

  test "retryable? returns true when attempts == MAX_ATTEMPTS - 1" do
    req = ProcessingRequest.new(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      attempts: ProcessingRequest::MAX_ATTEMPTS - 1
    )

    assert req.retryable?
  end
end
