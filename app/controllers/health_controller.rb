# frozen_string_literal: true

require "redis"

class HealthController < ApplicationController
  # GET /health/readiness
  # Checks that the app can reach its critical dependencies (DB, Redis)
  def readiness
    checks = {
      database: check_database,
      redis: check_redis
    }

    healthy = checks.values.all? { |c| c[:status] == "ok" }

    render json: { status: healthy ? "ok" : "degraded", checks: checks },
           status: healthy ? :ok : :service_unavailable
  end

  private

  def check_database
    ActiveRecord::Base.connection.execute("SELECT 1")
    { status: "ok" }
  rescue StandardError => e
    { status: "error", message: e.message }
  end

  def check_redis
    redis_url = ENV.fetch("REDIS_URL", "redis://localhost:6379/0")
    redis = Redis.new(url: redis_url, timeout: 2)
    redis.ping
    { status: "ok" }
  rescue StandardError => e
    { status: "error", message: e.message }
  ensure
    redis&.close
  end
end
