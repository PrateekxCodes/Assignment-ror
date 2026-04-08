# frozen_string_literal: true

require "test_helper"

class FullFlowIntegrationTest < ActionDispatch::IntegrationTest
  # Tests the complete lifecycle: create → job execution → completion → idempotent re-submit

  test "full lifecycle: create, process, complete, and idempotent re-fetch" do
    key = SecureRandom.uuid

    # 1) Create the request
    post api_v1_processing_requests_url,
         params: { idempotency_key: key, request_type: "payment", payload: { amount: 42 } },
         as: :json

    assert_response :accepted
    request_id = response.parsed_body["id"]
    assert_equal "pending", response.parsed_body["status"]

    # 2) Verify it's persisted
    req = ProcessingRequest.find(request_id)
    assert_equal "pending", req.status
    assert_equal key, req.idempotency_key

    # 3) Execute the job (with deterministic success)
    job = ProcessRequestJob.new
    def job.simulate_downstream_call(_request)
      { processed: true, amount: 42 }
    end
    job.perform(request_id)

    # 4) Verify completed state
    req.reload
    assert_equal "completed", req.status
    assert_equal 0, req.attempts  # no failures
    assert_not_nil req.completed_at
    result = JSON.parse(req.result)
    assert_equal true, result["processed"]

    # 5) Re-submit same idempotency key — should return existing completed record
    post api_v1_processing_requests_url,
         params: { idempotency_key: key, request_type: "payment" },
         as: :json

    assert_response :ok
    assert_equal request_id, response.parsed_body["id"]
    assert_equal "completed", response.parsed_body["status"]

    # 6) Verify only one record exists
    assert_equal 1, ProcessingRequest.where(idempotency_key: key).count
  end

  test "full lifecycle: create, fail, retry, complete" do
    key = SecureRandom.uuid

    # 1) Create
    post api_v1_processing_requests_url,
         params: { idempotency_key: key, request_type: "notification", payload: { msg: "hello" } },
         as: :json

    assert_response :accepted
    request_id = response.parsed_body["id"]

    # 2) Execute job — simulate failure
    job = ProcessRequestJob.new
    def job.simulate_downstream_call(_request)
      raise ProcessRequestJob::DownstreamError, "service down"
    end
    job.perform(request_id)

    req = ProcessingRequest.find(request_id)
    assert_equal "failed", req.status
    assert_equal 1, req.attempts

    # 3) Retry via API
    post retry_api_v1_processing_request_url(req), as: :json
    assert_response :accepted

    # 4) Execute retried job — now succeeds
    job2 = ProcessRequestJob.new
    def job2.simulate_downstream_call(_request)
      { retried: true }
    end
    job2.perform(request_id)

    req.reload
    assert_equal "completed", req.status

    # 5) Can't retry a completed request
    post retry_api_v1_processing_request_url(req), as: :json
    assert_response :conflict
  end

  test "full lifecycle: create, cancel before processing" do
    key = SecureRandom.uuid

    # 1) Create
    post api_v1_processing_requests_url,
         params: { idempotency_key: key, request_type: "report" },
         as: :json

    assert_response :accepted
    request_id = response.parsed_body["id"]

    # 2) Cancel immediately
    post cancel_api_v1_processing_request_url(id: request_id), as: :json
    assert_response :ok
    assert_equal "cancelled", response.parsed_body["status"]

    # 3) Background job should skip the cancelled request
    job = ProcessRequestJob.new
    def job.simulate_downstream_call(_request)
      raise "Should never reach here"
    end
    job.perform(request_id) # should return without error

    req = ProcessingRequest.find(request_id)
    assert_equal "cancelled", req.status

    # 4) Re-submitting same key returns conflict
    post api_v1_processing_requests_url,
         params: { idempotency_key: key, request_type: "report" },
         as: :json

    assert_response :conflict
  end

  test "status polling shows progress" do
    req = ProcessingRequest.create!(
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      status: "pending"
    )

    # Check pending status
    get api_v1_processing_request_url(req), as: :json
    assert_response :ok
    assert_equal "pending", response.parsed_body["status"]

    # Transition to processing
    req.mark_processing!

    get api_v1_processing_request_url(req), as: :json
    assert_equal "processing", response.parsed_body["status"]

    # Transition to completed
    req.mark_completed!('{"done": true}')

    get api_v1_processing_request_url(req), as: :json
    assert_equal "completed", response.parsed_body["status"]
    assert_equal({ "done" => true }, response.parsed_body["result"])
  end
end
