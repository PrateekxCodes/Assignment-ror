# frozen_string_literal: true

class Rack::Attack
  # -- Throttle all API requests by IP ---
  # Allow 60 requests per minute per IP
  throttle("api/ip", limit: 60, period: 60) do |req|
    req.ip if req.path.start_with?("/api/")
  end

  # -- Throttle POST (create) requests more aggressively ---
  # Allow 20 create requests per minute per IP
  throttle("api/ip/create", limit: 20, period: 60) do |req|
    req.ip if req.path.start_with?("/api/") && req.post?
  end

  # -- Throttle by idempotency key to prevent abuse ---
  # Same key can only be submitted 5 times per minute
  throttle("api/idempotency_key", limit: 5, period: 60) do |req|
    if req.path.start_with?("/api/") && req.post?
      req.get_header("HTTP_X_IDEMPOTENCY_KEY")
    end
  end

  # -- Custom throttled response ---
  self.throttled_responder = lambda do |req|
    retry_after = (req.env["rack.attack.match_data"] || {})[:period]
    [
      429,
      { "Content-Type" => "application/json", "Retry-After" => retry_after.to_s },
      [{ error: "Rate limit exceeded. Retry after #{retry_after} seconds." }.to_json]
    ]
  end
end
