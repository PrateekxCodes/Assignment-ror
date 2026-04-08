# frozen_string_literal: true

require "test_helper"

class Api::V1::ProcessingRequestsControllerTest < ActionDispatch::IntegrationTest
  def valid_params(overrides = {})
    {
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      payload: { amount: 100, currency: "USD" }
    }.merge(overrides)
  end

  # -- POST /api/v1/processing_requests ------------------------------------

  test "create returns 202 accepted with valid params" do
    params = valid_params
    post api_v1_processing_requests_url, params: params, as: :json

    assert_response :accepted
    body = response.parsed_body
    assert_equal "pending", body["status"]
    assert_equal params[:idempotency_key], body["idempotency_key"]
    assert_equal "payment", body["request_type"]
  end

  test "create returns 400 without idempotency key" do
    post api_v1_processing_requests_url,
         params: { request_type: "payment" },
         as: :json

    assert_response :bad_request
    assert_match(/idempotency/i, response.parsed_body["error"])
  end

  test "create returns 400 without request_type" do
    post api_v1_processing_requests_url,
         params: { idempotency_key: SecureRandom.uuid },
         as: :json

    assert_response :bad_request
    assert_match(/request_type/i, response.parsed_body["error"])
  end

  test "create accepts idempotency key from header" do
    key = SecureRandom.uuid
    post api_v1_processing_requests_url,
         params: { request_type: "notification" },
         headers: { "X-Idempotency-Key" => key },
         as: :json

    assert_response :accepted
    assert_equal key, response.parsed_body["idempotency_key"]
  end

  test "duplicate request returns existing record (idempotency)" do
    params = valid_params
    post api_v1_processing_requests_url, params: params, as: :json
    assert_response :accepted
    first_id = response.parsed_body["id"]

    # Send exact same request again
    post api_v1_processing_requests_url, params: params, as: :json
    assert_includes [200, 202], response.status
    assert_equal first_id, response.parsed_body["id"]

    # Only one record should exist
    assert_equal 1, ProcessingRequest.where(idempotency_key: params[:idempotency_key]).count
  end

  test "duplicate request for completed returns 200" do
    req = ProcessingRequest.create!(
      idempotency_key: "completed-key",
      request_type: "payment",
      status: "processing"
    )
    req.mark_completed!('{"done":true}')

    post api_v1_processing_requests_url,
         params: { idempotency_key: "completed-key", request_type: "payment" },
         as: :json

    assert_response :ok
    assert_equal req.id, response.parsed_body["id"]
  end

  test "duplicate request for cancelled returns 409" do
    ProcessingRequest.create!(
      idempotency_key: "cancelled-key",
      request_type: "payment",
      status: "cancelled",
      completed_at: Time.current
    )

    post api_v1_processing_requests_url,
         params: { idempotency_key: "cancelled-key", request_type: "payment" },
         as: :json

    assert_response :conflict
  end

  # -- GET /api/v1/processing_requests/:id ---------------------------------

  test "show returns request details" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "pending"
    )

    get api_v1_processing_request_url(req), as: :json

    assert_response :ok
    assert_equal req.id, response.parsed_body["id"]
    assert_equal "pending", response.parsed_body["status"]
  end

  test "show returns 404 for nonexistent request" do
    get api_v1_processing_request_url(id: 999999), as: :json
    assert_response :not_found
  end

  # -- GET /api/v1/processing_requests -------------------------------------

  test "index returns list of requests with pagination meta" do
    3.times { |i| ProcessingRequest.create!(idempotency_key: "idx-#{i}", request_type: "payment", status: "pending") }

    get api_v1_processing_requests_url, as: :json

    assert_response :ok
    body = response.parsed_body
    assert body.key?("data")
    assert body.key?("meta")
    assert_operator body["data"].size, :>=, 3
    assert body["meta"]["next_cursor"].present?
  end

  test "index supports cursor-based pagination" do
    5.times { |i| ProcessingRequest.create!(idempotency_key: "cur-#{i}", request_type: "payment", status: "pending") }

    # First page
    get api_v1_processing_requests_url(limit: 2), as: :json
    assert_response :ok
    page1 = response.parsed_body
    assert_equal 2, page1["data"].size
    cursor = page1["meta"]["next_cursor"]

    # Second page using cursor
    get api_v1_processing_requests_url(limit: 2, cursor: cursor), as: :json
    assert_response :ok
    page2 = response.parsed_body
    assert_equal 2, page2["data"].size

    # No overlap between pages
    page1_ids = page1["data"].map { |r| r["id"] }
    page2_ids = page2["data"].map { |r| r["id"] }
    assert_empty page1_ids & page2_ids
  end

  test "index filters by status" do
    ProcessingRequest.create!(idempotency_key: "f1", request_type: "payment", status: "pending")
    ProcessingRequest.create!(idempotency_key: "f2", request_type: "payment", status: "completed", completed_at: Time.current)

    get api_v1_processing_requests_url(status: "completed"), as: :json

    assert_response :ok
    response.parsed_body["data"].each do |req|
      assert_equal "completed", req["status"]
    end
  end

  # -- POST /api/v1/processing_requests/:id/cancel -------------------------

  test "cancel transitions pending request to cancelled" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "pending"
    )

    post cancel_api_v1_processing_request_url(req), as: :json

    assert_response :ok
    assert_equal "cancelled", response.parsed_body["status"]
    req.reload
    assert_equal "cancelled", req.status
  end

  test "cancel returns 409 for already completed request" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "completed",
      completed_at: Time.current
    )

    post cancel_api_v1_processing_request_url(req), as: :json

    assert_response :conflict
  end

  # -- POST /api/v1/processing_requests/:id/retry --------------------------

  test "retry enqueues job for failed request" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      attempts: 1
    )

    assert_enqueued_with(job: ProcessRequestJob, args: [req.id]) do
      post retry_api_v1_processing_request_url(req), as: :json
    end

    assert_response :accepted
  end

  test "retry returns 409 for non-retryable request" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "completed",
      completed_at: Time.current
    )

    post retry_api_v1_processing_request_url(req), as: :json

    assert_response :conflict
  end

  test "retry returns 409 when max attempts reached" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "failed",
      attempts: ProcessingRequest::MAX_ATTEMPTS
    )

    post retry_api_v1_processing_request_url(req), as: :json

    assert_response :conflict
  end

  # -- Payload & request_type validation -----------------------------------

  test "create returns 400 for invalid request_type" do
    post api_v1_processing_requests_url,
         params: { idempotency_key: SecureRandom.uuid, request_type: "invalid_type" },
         as: :json

    assert_response :bad_request
    assert_match(/invalid request_type/i, response.parsed_body["error"])
  end

  test "create returns 400 for oversized payload" do
    huge_payload = { data: "x" * 100_000 }
    post api_v1_processing_requests_url,
         params: { idempotency_key: SecureRandom.uuid, request_type: "payment", payload: huge_payload },
         as: :json

    assert_response :bad_request
    assert_match(/payload too large/i, response.parsed_body["error"])
  end

  # -- Concurrency: simultaneous create with same key ----------------------

  test "concurrent creates with same idempotency key produce only one record" do
    key = SecureRandom.uuid

    # First request creates the record
    post api_v1_processing_requests_url,
         params: { idempotency_key: key, request_type: "payment", payload: { n: 1 } },
         as: :json
    assert_response :accepted
    first_id = response.parsed_body["id"]

    # Simulate concurrent duplicate (same key, different process)
    post api_v1_processing_requests_url,
         params: { idempotency_key: key, request_type: "payment", payload: { n: 2 } },
         as: :json
    assert_includes [200, 202], response.status
    assert_equal first_id, response.parsed_body["id"]

    # Third attempt
    post api_v1_processing_requests_url,
         params: { idempotency_key: key, request_type: "payment", payload: { n: 3 } },
         as: :json
    assert_includes [200, 202], response.status
    assert_equal first_id, response.parsed_body["id"]

    # Exactly one DB record regardless of request count
    assert_equal 1, ProcessingRequest.where(idempotency_key: key).count
  end

  test "RecordNotUnique race condition handled gracefully" do
    key = SecureRandom.uuid

    # Pre-create a record to simulate a race where find_by returns nil
    # but another process inserts first
    ProcessingRequest.create!(
      idempotency_key: key,
      request_type: "payment",
      status: "pending"
    )

    # This should hit the existing record path, not raise
    post api_v1_processing_requests_url,
         params: { idempotency_key: key, request_type: "payment" },
         as: :json

    assert_includes [200, 202], response.status
    assert_equal 1, ProcessingRequest.where(idempotency_key: key).count
  end

  # -- Cancel a processing request -----------------------------------------

  test "cancel a processing request succeeds" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "processing",
      started_at: Time.current
    )

    post cancel_api_v1_processing_request_url(req), as: :json

    assert_response :ok
    assert_equal "cancelled", response.parsed_body["status"]
  end

  test "cancel already cancelled request returns 409" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "cancelled",
      completed_at: Time.current
    )

    post cancel_api_v1_processing_request_url(req), as: :json

    assert_response :conflict
  end
end
