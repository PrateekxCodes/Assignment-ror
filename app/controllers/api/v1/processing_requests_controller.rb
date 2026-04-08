# frozen_string_literal: true

module Api
  module V1
    class ProcessingRequestsController < ApplicationController
      MAX_PAYLOAD_SIZE = 64.kilobytes
      ALLOWED_REQUEST_TYPES = %w[payment notification report webhook].freeze

      # POST /api/v1/processing_requests
      def create
        idempotency_key = request.headers["X-Idempotency-Key"].presence || params[:idempotency_key].presence

        unless idempotency_key
          render json: { error: "Missing idempotency key. Provide X-Idempotency-Key header or idempotency_key param." },
                 status: :bad_request
          return
        end

        unless params[:request_type].present?
          render json: { error: "Missing required parameter: request_type" }, status: :bad_request
          return
        end

        unless ALLOWED_REQUEST_TYPES.include?(params[:request_type])
          render json: { error: "Invalid request_type. Allowed: #{ALLOWED_REQUEST_TYPES.join(', ')}" },
                 status: :bad_request
          return
        end

        payload_json = (params[:payload] || {}).to_json
        if payload_json.bytesize > MAX_PAYLOAD_SIZE
          render json: { error: "Payload too large. Maximum size is #{MAX_PAYLOAD_SIZE} bytes." },
                 status: :bad_request
          return
        end

        # Check for existing request with same idempotency key
        existing = ProcessingRequest.find_by(idempotency_key: idempotency_key)

        if existing
          handle_existing_request(existing)
          return
        end

        # Create + enqueue atomically: if enqueue fails, the record is rolled back
        processing_request = nil
        ActiveRecord::Base.transaction do
          processing_request = ProcessingRequest.create!(
            idempotency_key: idempotency_key,
            request_type: params[:request_type],
            payload: payload_json,
            status: "pending"
          )

          ProcessRequestJob.perform_later(processing_request.id)
        end

        logger.info { "[API] Created processing request #{processing_request.id} (key=#{idempotency_key})" }
        render json: serialize(processing_request), status: :accepted

      rescue ActiveRecord::RecordNotUnique
        # Race condition: another request with same key was created between our check and insert
        existing = ProcessingRequest.find_by!(idempotency_key: idempotency_key)
        handle_existing_request(existing)
      rescue ActiveRecord::RecordInvalid => e
        render json: { error: e.message }, status: :unprocessable_entity
      end

      # GET /api/v1/processing_requests/:id
      def show
        processing_request = ProcessingRequest.find(params[:id])
        render json: serialize(processing_request), status: :ok
      end

      # GET /api/v1/processing_requests (cursor-based pagination)
      def index
        limit = params.fetch(:limit, 50).to_i.clamp(1, 200)
        scope = ProcessingRequest.order(id: :desc)
        scope = scope.where(status: params[:status]) if params[:status].present?
        scope = scope.where("id < ?", params[:cursor].to_i) if params[:cursor].present?
        records = scope.limit(limit)

        render json: {
          data: records.map { |r| serialize(r) },
          meta: {
            count: records.size,
            next_cursor: records.last&.id
          }
        }, status: :ok
      end

      # POST /api/v1/processing_requests/:id/cancel
      def cancel
        processing_request = ProcessingRequest.find(params[:id])

        if processing_request.terminal?
          render json: { error: "Request already #{processing_request.status}, cannot cancel" },
                 status: :conflict
          return
        end

        processing_request.mark_cancelled!
        logger.info { "[API] Cancelled processing request #{processing_request.id}" }
        render json: serialize(processing_request), status: :ok

      rescue ProcessingRequest::InvalidTransition => e
        render json: { error: e.message }, status: :conflict
      rescue ActiveRecord::StaleObjectError
        render json: { error: "Request was modified concurrently. Please retry." },
               status: :conflict
      end

      # POST /api/v1/processing_requests/:id/retry
      def retry_request
        processing_request = ProcessingRequest.find(params[:id])

        unless processing_request.retryable?
          render json: {
            error: "Request is not retryable (status=#{processing_request.status}, attempts=#{processing_request.attempts}/#{ProcessingRequest::MAX_ATTEMPTS})"
          }, status: :conflict
          return
        end

        ProcessRequestJob.perform_later(processing_request.id)
        logger.info { "[API] Retrying processing request #{processing_request.id}" }
        render json: serialize(processing_request), status: :accepted

      rescue ProcessingRequest::InvalidTransition => e
        render json: { error: e.message }, status: :conflict
      end

      private

      def handle_existing_request(existing)
        case existing.status
        when "completed"
          render json: serialize(existing), status: :ok
        when "pending", "processing"
          render json: serialize(existing), status: :accepted
        when "failed"
          render json: serialize(existing), status: :ok
        when "cancelled"
          render json: { error: "Request with this idempotency key was cancelled" },
                 status: :conflict
        end
      end

      def serialize(req)
        {
          id: req.id,
          idempotency_key: req.idempotency_key,
          request_type: req.request_type,
          status: req.status,
          payload: req.payload ? JSON.parse(req.payload) : nil,
          result: req.result ? JSON.parse(req.result) : nil,
          error_message: req.error_message,
          attempts: req.attempts,
          started_at: req.started_at&.iso8601,
          completed_at: req.completed_at&.iso8601,
          created_at: req.created_at.iso8601,
          updated_at: req.updated_at.iso8601
        }
      end
    end
  end
end
