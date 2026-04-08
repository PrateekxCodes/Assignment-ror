# frozen_string_literal: true

require "test_helper"

class ProcessRequestJobTest < ActiveJob::TestCase
  def create_request(attrs = {})
    ProcessingRequest.create!({
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      payload: '{"amount": 100}',
      status: "pending"
    }.merge(attrs))
  end

  # Reset circuit breaker state before each test to prevent pollution
  setup do
    ProcessRequestJob.circuit_failures = 0
    ProcessRequestJob.circuit_last_failure = nil
  end

  test "processes a pending request to completion" do
    req = create_request

    job = ProcessRequestJob.new
    # Override the downstream call to always succeed
    def job.simulate_downstream_call(_request)
      { processed: true }
    end

    job.perform(req.id)

    req.reload
    assert_equal "completed", req.status
    assert_not_nil req.completed_at
  end

  test "skips already completed request" do
    req = create_request(status: "processing")
    req.mark_completed!('{"done":true}')

    # Should not raise, just return early
    ProcessRequestJob.perform_now(req.id)

    req.reload
    assert_equal "completed", req.status
  end

  test "skips cancelled request" do
    req = create_request(status: "cancelled", completed_at: Time.current)

    ProcessRequestJob.perform_now(req.id)

    req.reload
    assert_equal "cancelled", req.status
  end

  test "handles downstream failure and marks request as failed" do
    req = create_request

    job = ProcessRequestJob.new
    # Override the downstream call to simulate failure
    def job.simulate_downstream_call(_request)
      raise ProcessRequestJob::DownstreamError, "service unavailable"
    end

    job.perform(req.id)

    req.reload
    assert_equal "failed", req.status
    assert_equal 1, req.attempts
    assert_match(/service unavailable/, req.error_message)
  end

  test "discards job when record is not found" do
    # Should not raise — discard_on handles it
    assert_nothing_raised do
      ProcessRequestJob.perform_now(999_999)
    end
  end

  test "handles timeout from downstream call" do
    req = create_request

    job = ProcessRequestJob.new
    def job.simulate_downstream_call(_request)
      raise ProcessRequestJob::DownstreamTimeoutError, "execution expired"
    end

    job.perform(req.id)

    req.reload
    assert_equal "failed", req.status
    assert_match(/execution expired/, req.error_message)
  end

  test "does not process request if another worker claimed it (stale object)" do
    req = create_request

    # Simulate another worker having already transitioned this request
    req.mark_processing!

    # A second job attempting the same request should bail out
    job = ProcessRequestJob.new
    job.perform(req.id)

    req.reload
    assert_equal "processing", req.status # unchanged
  end

  test "circuit breaker opens after repeated failures" do
    req = create_request

    # Simulate hitting threshold
    ProcessRequestJob.circuit_failures = ProcessRequestJob::CIRCUIT_BREAKER_THRESHOLD
    ProcessRequestJob.circuit_last_failure = Time.current

    job = ProcessRequestJob.new
    job.perform(req.id)

    # Request should still be pending — circuit breaker stopped processing
    req.reload
    assert_equal "pending", req.status
  end
end
