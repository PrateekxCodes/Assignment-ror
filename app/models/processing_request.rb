# frozen_string_literal: true

class ProcessingRequest < ApplicationRecord
  # -- Status constants -------------------------------------------------------
  STATUSES = %w[pending processing completed failed cancelled].freeze

  # -- Validations ------------------------------------------------------------
  validates :idempotency_key, presence: true, uniqueness: true
  validates :request_type, presence: true
  validates :status, presence: true, inclusion: { in: STATUSES }
  validates :payload, length: { maximum: 65_536 }, allow_nil: true
  validates :result, length: { maximum: 1_000_000 }, allow_nil: true
  validates :error_message, length: { maximum: 10_000 }, allow_nil: true
  validate :payload_is_valid_json, if: -> { payload.present? }
  validate :result_is_valid_json, if: -> { result.present? }

  # -- Scopes -----------------------------------------------------------------
  scope :active, -> { where(status: %w[pending processing]) }
  scope :retryable, -> { where(status: "failed").where("attempts < ?", max_attempts) }

  # -- Optimistic locking via lock_version column -----------------------------

  # -- Configuration ----------------------------------------------------------
  MAX_ATTEMPTS = 5

  def self.max_attempts
    MAX_ATTEMPTS
  end

  # -- Status helpers ---------------------------------------------------------
  def pending?    = status == "pending"
  def processing? = status == "processing"
  def completed?  = status == "completed"
  def failed?     = status == "failed"
  def cancelled?  = status == "cancelled"

  def terminal?
    completed? || cancelled?
  end

  def retryable?
    failed? && attempts < MAX_ATTEMPTS
  end

  # -- State transitions (with guard clauses) ---------------------------------
  def mark_processing!
    raise InvalidTransition, "Cannot process a #{status} request" unless pending? || retryable?

    update!(status: "processing", started_at: Time.current, error_message: nil)
  end

  def mark_completed!(result_data = nil)
    raise InvalidTransition, "Cannot complete a #{status} request" unless processing?

    update!(status: "completed", result: result_data, completed_at: Time.current)
  end

  def mark_failed!(error_msg)
    raise InvalidTransition, "Cannot fail a #{status} request" unless processing?

    update!(status: "failed", error_message: error_msg, attempts: attempts + 1)
  end

  def mark_cancelled!
    raise InvalidTransition, "Cannot cancel a #{status} request" if terminal?

    update!(status: "cancelled", completed_at: Time.current)
  end

  # -- Custom error classes ---------------------------------------------------
  class InvalidTransition < StandardError; end

  private

  def payload_is_valid_json
    JSON.parse(payload)
  rescue JSON::ParserError
    errors.add(:payload, "must be valid JSON")
  end

  def result_is_valid_json
    JSON.parse(result)
  rescue JSON::ParserError
    errors.add(:result, "must be valid JSON")
  end
end
