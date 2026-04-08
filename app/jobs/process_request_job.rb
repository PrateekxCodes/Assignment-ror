# frozen_string_literal: true

class ProcessRequestJob < ApplicationJob
  queue_as :default

  # Sidekiq retry with exponential backoff; cap at MAX_ATTEMPTS total
  sidekiq_options retry: ProcessingRequest::MAX_ATTEMPTS

  # Discard jobs for requests that were cancelled or already completed
  discard_on ActiveRecord::RecordNotFound

  # Timeout for downstream calls (seconds)
  DOWNSTREAM_TIMEOUT = 30

  # Circuit breaker: if this many consecutive failures happen, pause processing
  CIRCUIT_BREAKER_THRESHOLD = 5
  CIRCUIT_BREAKER_COOLDOWN  = 60 # seconds

  def perform(processing_request_id)
    request = ProcessingRequest.find(processing_request_id)

    # Guard: skip if already terminal or being processed by another worker
    if request.terminal?
      logger.info { "[ProcessRequestJob] Skipping terminal request #{request.id} (status=#{request.status})" }
      return
    end

    if request.processing?
      logger.warn { "[ProcessRequestJob] Request #{request.id} already processing — possible duplicate job" }
      return
    end

    # Check circuit breaker before doing work
    if circuit_open?
      logger.warn { "[ProcessRequestJob] Circuit breaker OPEN — re-enqueuing request #{request.id} after cooldown" }
      self.class.set(wait: CIRCUIT_BREAKER_COOLDOWN).perform_later(processing_request_id)
      return
    end

    # Transition to processing (uses optimistic locking)
    begin
      request.mark_processing!
    rescue ProcessingRequest::InvalidTransition => e
      logger.warn { "[ProcessRequestJob] Transition failed for #{request.id}: #{e.message}" }
      return
    rescue ActiveRecord::StaleObjectError
      logger.warn { "[ProcessRequestJob] Stale object for request #{request.id} — another worker won the race" }
      return
    end

    # --- Execute downstream processing with timeout ---
    result = execute_with_timeout(request)

    request.mark_completed!(result.to_json)
    reset_circuit_breaker
    logger.info { "[ProcessRequestJob] Completed request #{request.id}" }
  rescue DownstreamError, DownstreamTimeoutError, Timeout::Error => e
    record_circuit_failure
    handle_failure(request, e)
  rescue StandardError => e
    handle_failure(request, e)
    raise # re-raise so Sidekiq marks the job as failed and retries
  end

  private

  def execute_with_timeout(request)
    Timeout.timeout(DOWNSTREAM_TIMEOUT, DownstreamTimeoutError) do
      simulate_downstream_call(request)
    end
  end

  # Simulates a real downstream service call (e.g., payment gateway, email API).
  # In production this would be an HTTP call, gRPC call, etc.
  def simulate_downstream_call(request)
    logger.info { "[ProcessRequestJob] Processing request #{request.id} (type=#{request.request_type})" }
    sleep(rand(1.0..3.0)) # simulate latency

    # 15% chance of downstream failure for demonstration
    if rand < 0.15
      raise DownstreamError, "Simulated downstream service failure"
    end

    { processed: true, request_type: request.request_type, processed_at: Time.current.iso8601 }
  end

  def handle_failure(request, error)
    logger.error { "[ProcessRequestJob] Failed request #{request.id}: #{error.class} — #{error.message}" }
    request.reload # get fresh state in case of concurrent update
    if request.processing?
      non_retryable = non_retryable_error?(error)
      request.mark_failed!(error.message)

      if non_retryable || request.attempts >= ProcessingRequest::MAX_ATTEMPTS
        logger.error { "[ProcessRequestJob] Request #{request.id} permanently failed (attempts=#{request.attempts}). Will NOT retry." }
      else
        logger.info { "[ProcessRequestJob] Request #{request.id} marked failed (attempt #{request.attempts}/#{ProcessingRequest::MAX_ATTEMPTS}). Retryable." }
      end
    end
  rescue ProcessingRequest::InvalidTransition => e
    logger.warn { "[ProcessRequestJob] Could not mark request #{request.id} as failed: #{e.message}" }
  end

  # Errors that should NOT be retried — permanent/logical failures
  def non_retryable_error?(error)
    case error
    when ArgumentError, ActiveRecord::RecordInvalid, NoMethodError
      true
    else
      false
    end
  end

  # -- Circuit breaker (in-memory, per-process) ---
  # In production, use Redis for shared state across workers.

  def circuit_open?
    self.class.circuit_failures >= CIRCUIT_BREAKER_THRESHOLD &&
      self.class.circuit_last_failure &&
      (Time.current - self.class.circuit_last_failure) < CIRCUIT_BREAKER_COOLDOWN
  end

  def record_circuit_failure
    self.class.circuit_failures += 1
    self.class.circuit_last_failure = Time.current
    logger.warn { "[CircuitBreaker] Failure count: #{self.class.circuit_failures}/#{CIRCUIT_BREAKER_THRESHOLD}" }
  end

  def reset_circuit_breaker
    return unless self.class.circuit_failures > 0

    logger.info { "[CircuitBreaker] Reset after successful call" }
    self.class.circuit_failures = 0
    self.class.circuit_last_failure = nil
  end

  class << self
    attr_accessor :circuit_failures, :circuit_last_failure
  end
  self.circuit_failures = 0
  self.circuit_last_failure = nil

  class DownstreamError < StandardError; end
  class DownstreamTimeoutError < StandardError; end
end
