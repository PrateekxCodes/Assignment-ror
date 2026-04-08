# frozen_string_literal: true

require "test_helper"

class ProcessingRequestTest < ActiveSupport::TestCase
  def build_request(attrs = {})
    ProcessingRequest.new({
      idempotency_key: SecureRandom.uuid,
      request_type: "payment",
      payload: '{"amount": 100}',
      status: "pending"
    }.merge(attrs))
  end

  # -- Validations ----------------------------------------------------------

  test "valid request saves successfully" do
    req = build_request
    assert req.save
  end

  test "requires idempotency_key" do
    req = build_request(idempotency_key: nil)
    assert_not req.valid?
    assert_includes req.errors[:idempotency_key], "can't be blank"
  end

  test "requires request_type" do
    req = build_request(request_type: nil)
    assert_not req.valid?
  end

  test "enforces unique idempotency_key at DB level" do
    key = SecureRandom.uuid
    build_request(idempotency_key: key).save!

    assert_raises(ActiveRecord::RecordInvalid) do
      build_request(idempotency_key: key).save!
    end
  end

  test "rejects invalid status" do
    req = build_request(status: "invalid_status")
    assert_not req.valid?
  end

  # -- State transitions ----------------------------------------------------

  test "mark_processing! transitions from pending" do
    req = build_request
    req.save!
    req.mark_processing!
    assert_equal "processing", req.status
    assert_not_nil req.started_at
  end

  test "mark_processing! raises on completed request" do
    req = build_request(status: "processing")
    req.save!
    req.mark_completed!('{"done":true}')

    assert_raises(ProcessingRequest::InvalidTransition) { req.mark_processing! }
  end

  test "mark_completed! transitions from processing" do
    req = build_request
    req.save!
    req.mark_processing!
    req.mark_completed!('{"ok": true}')

    assert_equal "completed", req.status
    assert_not_nil req.completed_at
    assert_equal '{"ok": true}', req.result
  end

  test "mark_failed! increments attempts" do
    req = build_request
    req.save!
    req.mark_processing!
    req.mark_failed!("timeout")

    assert_equal "failed", req.status
    assert_equal 1, req.attempts
    assert_equal "timeout", req.error_message
  end

  test "mark_cancelled! works on pending request" do
    req = build_request
    req.save!
    req.mark_cancelled!

    assert_equal "cancelled", req.status
    assert_not_nil req.completed_at
  end

  test "mark_cancelled! raises on completed request" do
    req = build_request(status: "processing")
    req.save!
    req.mark_completed!

    assert_raises(ProcessingRequest::InvalidTransition) { req.mark_cancelled! }
  end

  # -- Helper methods -------------------------------------------------------

  test "terminal? returns true for completed and cancelled" do
    assert build_request(status: "completed").terminal?
    assert build_request(status: "cancelled").terminal?
    assert_not build_request(status: "pending").terminal?
    assert_not build_request(status: "failed").terminal?
  end

  test "retryable? returns true for failed under max attempts" do
    req = build_request(status: "failed", attempts: 2)
    assert req.retryable?
  end

  test "retryable? returns false when max attempts reached" do
    req = build_request(status: "failed", attempts: ProcessingRequest::MAX_ATTEMPTS)
    assert_not req.retryable?
  end

  # -- JSON validation -------------------------------------------------------

  test "rejects invalid JSON in payload" do
    req = build_request(payload: "not valid json")
    assert_not req.valid?
    assert_includes req.errors[:payload], "must be valid JSON"
  end

  test "accepts valid JSON in payload" do
    req = build_request(payload: '{"key": "value"}')
    assert req.valid?
  end

  test "rejects invalid JSON in result" do
    req = build_request(status: "completed", result: "broken{json")
    assert_not req.valid?
    assert_includes req.errors[:result], "must be valid JSON"
  end

  # -- Field length constraints ----------------------------------------------

  test "rejects oversized payload" do
    req = build_request(payload: "{\"data\": \"#{'x' * 70_000}\"}")
    assert_not req.valid?
    assert req.errors[:payload].any? { |e| e.include?("too long") }
  end

  test "rejects oversized error_message" do
    req = build_request(error_message: "e" * 11_000)
    assert_not req.valid?
    assert req.errors[:error_message].any? { |e| e.include?("too long") }
  end
end
