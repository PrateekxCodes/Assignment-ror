# frozen_string_literal: true

class ApplicationController < ActionController::API
  # Order matters: Rails checks rescue_from in reverse declaration order.
  # Broadest handler first so specific ones take precedence.
  rescue_from StandardError do |e|
    logger.error { "[Unhandled] #{e.class}: #{e.message}\n#{e.backtrace&.first(10)&.join("\n")}" }
    render json: { error: "Internal server error" }, status: :internal_server_error
  end

  rescue_from ActiveRecord::StaleObjectError do
    render json: { error: "Resource was modified concurrently. Please retry." }, status: :conflict
  end

  rescue_from ActiveRecord::RecordNotFound do |e|
    render json: { error: "Resource not found" }, status: :not_found
  end
end
