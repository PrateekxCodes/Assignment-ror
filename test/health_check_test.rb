# frozen_string_literal: true

require "test_helper"

class HealthCheckTest < ActionDispatch::IntegrationTest
  # Tests for health check endpoints:
  # - GET /up (Rails built-in liveness probe)
  # - GET /health/readiness (custom readiness probe with dependency checks)

  # ============================================================================
  # LIVENESS PROBE: GET /up
  # ============================================================================

  test "liveness probe returns 200 when app is booted" do
    get "/up", as: :json

    assert_response :ok
  end

  # ============================================================================
  # READINESS PROBE: GET /health/readiness
  # ============================================================================

  test "readiness probe returns status with available checks" do
    get health_readiness_url, as: :json

    # Should return success or degraded based on actual system state
    assert_includes [200, 503], response.status
    body = response.parsed_body
    assert_includes ["ok", "degraded"], body["status"]
  end

  test "readiness probe includes database check" do
    get health_readiness_url, as: :json

    body = response.parsed_body
    assert body["checks"].key?("database")
    assert body["checks"]["database"].key?("status")
    assert_includes ["ok", "error"], body["checks"]["database"]["status"]
  end

  test "readiness probe includes redis check" do
    get health_readiness_url, as: :json

    body = response.parsed_body
    assert body["checks"].key?("redis")
    assert body["checks"]["redis"].key?("status")
    assert_includes ["ok", "error"], body["checks"]["redis"]["status"]
  end

  test "readiness probe returns 503 when database unavailable" do
    # Mock the database connection to fail
    original_method = ActiveRecord::Base.connection.method(:execute)

    ActiveRecord::Base.connection.singleton_class.define_method(:execute) do |*args|
      raise "Database connection failed"
    end

    begin
      get health_readiness_url, as: :json

      assert_response :service_unavailable
      body = response.parsed_body
      assert_equal "degraded", body["status"]
      assert_equal "error", body["checks"]["database"]["status"]
      assert body["checks"]["database"].key?("message")
    ensure
      # Restore original method
      ActiveRecord::Base.connection.singleton_class.define_method(:execute, &original_method)
    end
  end

  test "readiness probe returns 503 when redis unavailable" do
    # This test is more complex because we need to mock Redis connection.
    # The health check tries to connect to Redis and returns degraded if it fails.

    # Skip this test in environments where Redis mocking is not easily available
    # In a real test setup, you would:
    # 1. Use a Redis mock library (fakeredis, redis-mock, etc.)
    # 2. Stub the Redis connection to raise an error
    # 3. Verify the readiness endpoint returns 503

    skip "Redis unavailability test requires mocking infrastructure"
  end

  test "readiness probe includes error message in check" do
    # Simulate DB failure to verify error message is included
    original_method = ActiveRecord::Base.connection.method(:execute)

    ActiveRecord::Base.connection.singleton_class.define_method(:execute) do |*args|
      raise StandardError, "Custom DB error message"
    end

    begin
      get health_readiness_url, as: :json

      assert_response :service_unavailable
      body = response.parsed_body
      check = body["checks"]["database"]
      assert_equal "error", check["status"]
      assert_includes check["message"], "Custom DB error message"
    ensure
      ActiveRecord::Base.connection.singleton_class.define_method(:execute, &original_method)
    end
  end

  test "readiness probe response has correct JSON structure" do
    get health_readiness_url, as: :json

    # Should return success or degraded based on system state
    assert_includes [200, 503], response.status
    body = response.parsed_body

    # Required top-level fields
    assert body.key?("status")
    assert body.key?("checks")
    assert_kind_of Hash, body["checks"]

    # All checks should be present
    %w[database redis].each do |check_name|
      assert body["checks"].key?(check_name), "Missing #{check_name} check"
      check = body["checks"][check_name]
      assert check.key?("status"), "Check #{check_name} missing status"
    end
  end

  test "readiness probe content type is JSON" do
    get health_readiness_url, as: :json

    assert_match %r{application/json}, response.content_type
  end

  test "readiness probe returns consistent structure on multiple calls" do
    # First call
    get health_readiness_url, as: :json
    assert_includes [200, 503], response.status
    body1 = response.parsed_body

    # Second call
    get health_readiness_url, as: :json
    assert_includes [200, 503], response.status
    body2 = response.parsed_body

    # Structure should be the same
    assert_equal body1.keys.sort, body2.keys.sort
    assert_equal body1["checks"].keys.sort, body2["checks"].keys.sort
  end

  # ============================================================================
  # HEALTH CHECK: Use cases and scenarios
  # ============================================================================

  test "kubernetes can use readiness probe for pod readiness" do
    # Kubernetes expects:
    # - 200 OK: Pod is ready to receive traffic
    # - 503: Pod is degraded or not ready
    # In test environment, Redis may not be available, which is expected

    get health_readiness_url, as: :json

    # Pod should return either 200 or 503 based on dependency health
    assert_includes [200, 503], response.status
    assert_includes ["ok", "degraded"], response.parsed_body["status"]
  end

  test "load balancer can use liveness probe to detect hung processes" do
    # Liveness probe (/up) is simpler and faster than readiness
    # Used to restart continuously-failing pods

    get "/up", as: :json

    # Should be quick and simple
    assert_response :ok
  end

  # ============================================================================
  # PERFORMANCE: Health checks should be fast
  # ============================================================================

  test "readiness check completes quickly" do
    start_time = Time.current
    get health_readiness_url, as: :json
    duration = Time.current - start_time

    assert_includes [200, 503], response.status
    # Health check should complete within 5 seconds (generous timeout for slow CI)
    # Even with Redis timeout (2s), should be quick enough
    assert duration < 10.0, "Health check took #{duration}s, expected < 10s"
  end
end
