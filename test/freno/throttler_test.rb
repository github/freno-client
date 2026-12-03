# frozen_string_literal: true

require "test_helper"

class FrenoThrottlerTest < ThrottlerTest
  def test_validations
    ex = assert_raises(ArgumentError) do
      Freno::Throttler.new(wait_seconds: 1, max_wait_seconds: 0.5)
    end
    assert_includes ex.message, "app must be provided"
    assert_includes ex.message, "client must be provided"
    assert_includes ex.message, "max_wait_seconds (0.5) has to be greather than wait_seconds (1)"

    ex = assert_raises(ArgumentError) do
      Freno::Throttler.new(client: sample_client, app: :github, jitter: "false")
    end
    assert_includes ex.message, "jitter must be true or false"

    ex = assert_raises(ArgumentError) do
      Freno::Throttler.new(client: sample_client, app: :github, backoff: "false")
    end
    assert_includes ex.message, "backoff must be true or false"

    [0, -1, Float::INFINITY, "0.5"].each do |interval|
      ex = assert_raises(ArgumentError) do
        Freno::Throttler.new(client: sample_client, app: :github, wait_seconds: interval)
      end
      assert_includes ex.message, "wait_seconds must be a positive finite number"
    end

    ex = assert_raises(ArgumentError) do
      Freno::Throttler.new(client: sample_client, app: :github, max_wait_seconds: Float::INFINITY)
    end
    assert_includes ex.message, "max_wait_seconds must be a positive finite number"

    [-1, 1.5, "4", nil].each do |limit|
      ex = assert_raises(ArgumentError) do
        Freno::Throttler.new(client: sample_client, app: :github, max_retries: limit)
      end
      assert_includes ex.message, "max_retries must be a non-negative integer"
    end
  end

  def test_using_the_default_identity_mapper
    block_called = false

    stub = sample_client
    stub.expects(:check?).once
      .with(app: :github, store_name: :mysqla, options: {})
      .returns(true)

    throttler = Freno::Throttler.new(client: stub, app: :github, max_retries: 0)
    throttler.expects(:rand).never
    throttler.expects(:sleep).never

    throttler.throttle(:mysqla) do
      block_called = true
    end

    assert block_called, "block should have been called"
  end

  def test_throttle_checks_with_low_priority
    block_called = false

    stub = sample_client
    stub.expects(:check?).once
      .with(app: :github, store_name: :mysqla, options: { low_priority: true })
      .returns(true)

    throttler = Freno::Throttler.new(client: stub, app: :github)

    throttler.throttle(:mysqla, low_priority: true) do
      block_called = true
    end

    assert block_called, "block should have been called"
  end

  def test_throttle_runs_the_block_when_all_stores_have_caught_up
    block_called = false

    throttler = Freno::Throttler.new do |t|
      t.client = sample_client
      t.app = :github
      t.mapper = ->(_context) { [] }
      t.instrumenter = MemoryInstrumenter.new
    end

    throttler.throttle(:wadus) do
      block_called = true
    end

    assert block_called, "block should have been called"

    assert_equal 1, throttler.instrumenter.count("throttler.called")
    assert_empty throttler.instrumenter.events_for("throttler.called")
                   .first[:store_names]

    assert_equal 1, throttler.instrumenter.count("throttler.succeeded")
    assert_empty throttler.instrumenter.events_for("throttler.succeeded")
                   .first[:store_names]

    assert_equal 0, throttler.instrumenter.count("throttler.waited")
    assert_equal 0, throttler.instrumenter.count("throttler.waited_too_long")
    assert_equal 0, throttler.instrumenter.count("throttler.freno_errored")
    assert_equal 0, throttler.instrumenter.count("throttler.circuit_open")
  end

  def test_can_disable_jitter_and_backoff_for_fixed_retry_delays
    block_called = false

    stub = sample_client
    stub.expects(:check?).times(3)
      .with(app: :github, store_name: :mysqla, options: {})
      .returns(false).then.returns(false).then.returns(true)

    throttler = Freno::Throttler.new do |t|
      t.client = stub
      t.app = :github
      t.mapper = ->(_context) { [:mysqla] }
      t.instrumenter = MemoryInstrumenter.new
      t.jitter = false
      t.backoff = false
    end
    throttler.expects(:rand).never
    throttler.expects(:sleep).with(0.5).twice

    throttler.throttle do
      block_called = true
    end

    assert block_called, "block should have been called"

    called_events = throttler.instrumenter.events_for("throttler.called")

    assert_equal 1, called_events.count
    assert_equal [:mysqla], called_events.first[:store_names]

    waited_events = throttler.instrumenter.events_for("throttler.waited")

    assert_equal 2, waited_events.count
    assert_equal [:mysqla], waited_events.first[:store_names]
    assert_in_delta 0.5, waited_events.first[:waited], 0.01
    assert_in_delta 1.0, waited_events.last[:waited], 0.01
    assert_equal 10, waited_events.first[:max]

    assert_equal 0, throttler.instrumenter.count("throttler.waited_too_long")
    assert_equal 0, throttler.instrumenter.count("throttler.freno_errored")
    assert_equal 0, throttler.instrumenter.count("throttler.circuit_open")
  end

  def test_jitters_each_retry_and_records_the_sampled_waits
    client = sample_client
    client.expects(:check?).times(3).returns(false).then.returns(false).then.returns(true)
    throttler = Freno::Throttler.new(
      client: client,
      app: :github,
      wait_seconds: 2,
      backoff: false,
      instrumenter: MemoryInstrumenter.new
    )
    throttler.expects(:rand).twice.returns(0.0).then.returns(0.75)
    throttler.expects(:sleep).with(2.0).once
    throttler.expects(:sleep).with(2.75).once

    result = throttler.throttle(:mysqla) { :written }

    assert_equal :written, result
    waits = throttler.instrumenter.events_for("throttler.waited").map { |event| event[:waited] }

    assert_equal [2.0, 4.75], waits
    assert_in_delta 4.75, throttler.instrumenter.events_for("throttler.succeeded").first[:waited]
  end

  def test_does_not_sleep_when_the_sampled_delay_would_exceed_the_budget
    client = sample_client
    client.expects(:check?).twice.returns(false)
    circuit_breaker = mock
    circuit_breaker.stubs(:allow_request?).returns(true)
    circuit_breaker.expects(:failure).once
    throttler = Freno::Throttler.new(
      client: client,
      app: :github,
      wait_seconds: 1,
      max_wait_seconds: 2,
      backoff: false,
      circuit_breaker: circuit_breaker,
      instrumenter: MemoryInstrumenter.new
    )
    throttler.stubs(:rand).returns(0.75)
    throttler.expects(:sleep).with(1.375).once

    assert_raises(Freno::Throttler::WaitedTooLong) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end

    assert_in_delta 1.375, throttler.instrumenter.events_for("throttler.waited_too_long").first[:waited]
    assert_equal 1, throttler.instrumenter.count("throttler.waited")
  end

  def test_jitter_never_sleeps_below_the_configured_initial_interval
    client = sample_client
    client.expects(:check?).times(3).returns(false)
    throttler = Freno::Throttler.new(
      client: client,
      app: :github,
      wait_seconds: 2,
      max_wait_seconds: 5,
      backoff: false,
      max_retries: 6,
      instrumenter: MemoryInstrumenter.new
    )
    throttler.stubs(:rand).returns(0.0)
    throttler.expects(:sleep).with(2.0).twice

    assert_raises(Freno::Throttler::WaitedTooLong) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end

    assert_in_delta 4.0, throttler.instrumenter.events_for("throttler.waited_too_long").first[:waited]
  end

  def test_backoff_progression_uses_the_configured_lower_and_upper_bounds
    client = sample_client
    client.expects(:check?).times(5).returns(false, false, false, false, true)
    throttler = Freno::Throttler.new(
      client: client,
      app: :github,
      wait_seconds: 1,
      max_wait_seconds: 27,
      instrumenter: MemoryInstrumenter.new
    )
    throttler.expects(:rand).times(4).returns(0.0)
    throttler.expects(:sleep).with(1.0).once
    throttler.expects(:sleep).with { |delay| (delay - 1.5).abs < 0.000001 }.once
    throttler.expects(:sleep).with { |delay| (delay - 4.5).abs < 0.000001 }.once
    throttler.expects(:sleep).with(13.5).once

    result = throttler.throttle(:mysqla) { :written }
    waits = throttler.instrumenter.events_for("throttler.waited").map { |event| event[:waited] }

    assert_equal :written, result
    assert_equal 4, waits.length
    [1.0, 2.5, 7.0, 20.5].zip(waits).each do |expected, actual|
      assert_in_delta expected, actual
    end
  end

  def test_samples_fresh_jitter_from_each_growing_bounded_interval
    client = sample_client
    client.expects(:check?).times(4).returns(false, false, false, true)
    throttler = Freno::Throttler.new(
      client: client,
      app: :github,
      wait_seconds: 1,
      max_wait_seconds: 27,
      instrumenter: MemoryInstrumenter.new
    )
    throttler.expects(:rand).times(3).returns(0.0, 0.5, 0.75)
    throttler.expects(:sleep).with(1.0).once
    throttler.expects(:sleep).with { |delay| (delay - 3.0).abs < 0.000001 }.once
    throttler.expects(:sleep).with { |delay| (delay - 11.25).abs < 0.000001 }.once

    result = throttler.throttle(:mysqla) { :written }

    assert_equal :written, result
    assert_in_delta 15.25, throttler.instrumenter.events_for("throttler.succeeded").first[:waited]
  end

  def test_backoff_stops_when_the_next_delay_would_exceed_the_total_budget
    client = sample_client
    client.expects(:check?).times(4).returns(false)
    throttler = Freno::Throttler.new(
      client: client, app: :github, wait_seconds: 1, max_wait_seconds: 8,
      jitter: false, instrumenter: MemoryInstrumenter.new
    )
    throttler.expects(:rand).never
    throttler.expects(:sleep).with(1.0).once
    throttler.expects(:sleep).with { |delay| (delay - 2.0).abs < 0.000001 }.once
    throttler.expects(:sleep).with { |delay| (delay - 4.0).abs < 0.000001 }.once

    assert_raises(Freno::Throttler::WaitedTooLong) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end

    assert_in_delta 7.0, throttler.instrumenter.events_for("throttler.waited_too_long").first[:waited]
  end

  def test_backoff_reduces_checks_for_a_one_second_interval_and_thirty_second_budget
    client = sample_client
    client.expects(:check?).times(5).returns(false)
    throttler = Freno::Throttler.new(
      client: client,
      app: :github,
      wait_seconds: 1,
      max_wait_seconds: 30,
      instrumenter: MemoryInstrumenter.new
    )
    throttler.expects(:rand).times(4).returns(0.0)
    throttler.expects(:sleep).with(1.0).once
    throttler.expects(:sleep).with { |delay| delay.between?(1.553, 1.554) }.once
    throttler.expects(:sleep).with { |delay| delay.between?(4.827, 4.828) }.once
    throttler.expects(:sleep).with(15.0).once

    assert_raises(Freno::Throttler::RetryLimitExceeded) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end

    assert_in_delta 22.381, throttler.instrumenter.events_for("throttler.waited_too_long").first[:waited], 0.001
  end

  def test_backoff_restarts_after_a_previous_call_exhausts_its_budget
    client = sample_client
    client.expects(:check?).times(6).returns(false, false, false, false, false, true)
    throttler = Freno::Throttler.new(client: client, app: :github, max_wait_seconds: 2, jitter: false)
    throttler.expects(:rand).never
    throttler.expects(:sleep).with(0.5).twice
    throttler.expects(:sleep).with { |delay| delay.between?(0.793, 0.794) }.twice

    assert_raises(Freno::Throttler::WaitedTooLong) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end

    assert_equal :second, throttler.throttle(:mysqla) { :second }
  end

  def test_configuration_block_overrides_change_the_backoff_progression
    client = sample_client
    client.expects(:check?).times(3).returns(false, false, true)
    throttler = Freno::Throttler.new(client: client, app: :github, jitter: false) do |t|
      t.wait_seconds = 10
      t.max_wait_seconds = 30
    end
    throttler.expects(:sleep).with(10).once
    throttler.expects(:sleep).with { |delay| delay.between?(14.42, 14.43) }.once

    assert_equal :written, throttler.throttle(:mysqla) { :written }
  end

  def test_stops_after_four_retries_even_when_wait_budget_remains
    client = sample_client
    client.expects(:check?).times(5).returns(false)
    circuit_breaker = mock
    circuit_breaker.stubs(:allow_request?).returns(true)
    circuit_breaker.expects(:failure).once
    throttler = Freno::Throttler.new(
      client: client,
      app: :github,
      circuit_breaker: circuit_breaker,
      instrumenter: MemoryInstrumenter.new
    )
    throttler.expects(:rand).times(4).returns(0.0)
    throttler.expects(:sleep).with(0.5).once
    throttler.expects(:sleep).with { |delay| delay.between?(0.678, 0.679) }.once
    throttler.expects(:sleep).with { |delay| delay.between?(1.842, 1.843) }.once
    throttler.expects(:sleep).with(5.0).once

    error = assert_raises(Freno::Throttler::RetryLimitExceeded) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end
    event = throttler.instrumenter.events_for("throttler.waited_too_long").first

    assert_includes error.message, "Retry limit of 4 reached"
    assert_equal :retry_limit, event[:reason]
    assert_equal 4, event[:retries]
    assert_equal 4, event[:max_retries]
    assert_in_delta 8.02062, event[:waited], 0.00001
    assert_equal 10, event[:max]
    assert_equal 1, throttler.instrumenter.count("throttler.waited_too_long")
  end

  def test_can_succeed_on_the_fourth_retry
    client = sample_client
    client.expects(:check?).times(5).returns(false, false, false, false, true)
    throttler = Freno::Throttler.new(client: client, app: :github)
    throttler.expects(:rand).times(4).returns(0.0)
    throttler.expects(:sleep).with(0.5).once
    throttler.expects(:sleep).with { |delay| delay.between?(0.678, 0.679) }.once
    throttler.expects(:sleep).with { |delay| delay.between?(1.842, 1.843) }.once
    throttler.expects(:sleep).with(5.0).once

    assert_equal :written, throttler.throttle(:mysqla) { :written }
  end

  def test_zero_retries_still_checks_once_without_sleeping
    client = sample_client
    client.expects(:check?).once.returns(false)
    throttler = Freno::Throttler.new(client: client, app: :github, max_retries: 0)
    throttler.expects(:rand).never
    throttler.expects(:sleep).never

    assert_raises(Freno::Throttler::RetryLimitExceeded) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end
  end

  def test_single_retry_uses_the_configured_initial_interval
    client = sample_client
    client.expects(:check?).twice.returns(false, true)
    throttler = Freno::Throttler.new(client: client, app: :github, wait_seconds: 2, max_retries: 1, jitter: false)
    throttler.expects(:rand).never
    throttler.expects(:sleep).with(2).once

    assert_equal :written, throttler.throttle(:mysqla) { :written }
  end

  def test_retry_limit_applies_when_jitter_and_backoff_are_disabled
    client = sample_client
    client.expects(:check?).times(5).returns(false)
    throttler = Freno::Throttler.new(client: client, app: :github, jitter: false, backoff: false)
    throttler.expects(:rand).never
    throttler.expects(:sleep).with(0.5).times(4)

    assert_raises(Freno::Throttler::RetryLimitExceeded) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end
  end

  def test_retry_count_and_backoff_restart_after_exhausting_the_retry_limit
    client = sample_client
    client.expects(:check?).times(7).returns(false, false, false, false, false, false, true)
    throttler = Freno::Throttler.new(client: client, app: :github)
    throttler.expects(:rand).times(5).returns(0.0)
    throttler.expects(:sleep).with(0.5).twice
    throttler.expects(:sleep).with { |delay| delay.between?(0.678, 0.679) }.once
    throttler.expects(:sleep).with { |delay| delay.between?(1.842, 1.843) }.once
    throttler.expects(:sleep).with(5.0).once

    assert_raises(Freno::Throttler::RetryLimitExceeded) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end

    assert_equal :recovered, throttler.throttle(:mysqla) { :recovered }
  end

  def test_raises_waited_too_long_if_freno_checks_failed_consistenly
    block_called = false

    stub = sample_client
    stub.expects(:check?).at_least(3)
      .with(app: :github, store_name: :mysqla, options: {})
      .returns(false)

    throttler = Freno::Throttler.new do |t|
      t.client = stub
      t.app = :github
      t.mapper = ->(_context) { [:mysqla] }
      t.instrumenter = MemoryInstrumenter.new
      t.wait_seconds = 1
      t.max_wait_seconds = 3
      t.jitter = false
      t.backoff = false
    end

    throttler.expects(:wait).times(3)

    assert_raises(Freno::Throttler::WaitedTooLong) do
      throttler.throttle do
        block_called = true
      end
    end

    refute block_called, "block should not have been called"

    assert_equal 1, throttler.instrumenter.count("throttler.called")
    assert_equal 0, throttler.instrumenter.count("throttler.succeeded")
    assert_equal 3, throttler.instrumenter.count("throttler.waited")

    waited_too_long_events =
      throttler.instrumenter.events_for("throttler.waited_too_long")

    assert_equal 1, waited_too_long_events.count
    assert_equal [:mysqla], waited_too_long_events.first[:store_names]
    assert_equal 3, waited_too_long_events.first[:max]
    assert_equal 3, waited_too_long_events.first[:waited]

    assert_equal 0, throttler.instrumenter.count("throttler.freno_errored")
    assert_equal 0, throttler.instrumenter.count("throttler.circuit_open")
  end

  def test_raises_a_specific_error_in_case_freno_itself_errored
    block_called = false

    stub = sample_client
    stub.expects(:check?).raises(Freno::Error)

    throttler = Freno::Throttler.new do |t|
      t.client = stub
      t.app = :github
      t.mapper = ->(_context) { [:mysqla] }
      t.instrumenter = MemoryInstrumenter.new
      t.wait_seconds = 0.1
      t.max_wait_seconds = 0.3
    end

    throttler.expects(:wait).never

    assert_raises(Freno::Throttler::ClientError) do
      throttler.throttle do
        block_called = true
      end
    end

    refute block_called, "block should not have been called"

    assert_equal 1, throttler.instrumenter.count("throttler.called")
    assert_equal 0, throttler.instrumenter.count("throttler.succeeded")
    assert_equal 0, throttler.instrumenter.count("throttler.waited")
    assert_equal 0, throttler.instrumenter.count("throttler.waited_too_long")

    freno_errored_events =
      throttler.instrumenter.events_for("throttler.freno_errored")

    assert_equal 1, freno_errored_events.count
    assert_equal [:mysqla], freno_errored_events.first[:store_names]
    assert_kind_of Freno::Error, freno_errored_events.first[:error]

    assert_equal 0, throttler.instrumenter.count("throttler.circuit_open")
  end

  def test_circuit_breaker
    block_called = false

    stub = sample_client
    stub.expects(:check?).raises(Freno::Error)

    throttler = Freno::Throttler.new do |t|
      t.client = stub
      t.app = :github
      t.mapper = ->(_context) { [:mysqla] }
      t.instrumenter = MemoryInstrumenter.new
      t.circuit_breaker = SingleFailureAllowedCircuitBreaker.new
    end

    assert_raises(Freno::Throttler::ClientError) do
      throttler.throttle do
        block_called = true
      end
    end

    refute block_called, "block should not have been called"

    assert_raises(Freno::Throttler::CircuitOpen) do
      throttler.throttle do
        block_called = true
      end
    end

    refute block_called, "block should not have been called"

    assert_equal 2, throttler.instrumenter.count("throttler.called")
    assert_equal 0, throttler.instrumenter.count("throttler.succeeded")
    assert_equal 0, throttler.instrumenter.count("throttler.waited")
    assert_equal 0, throttler.instrumenter.count("throttler.waited_too_long")
    assert_equal 1, throttler.instrumenter.count("throttler.freno_errored")

    circuit_breaker_events =
      throttler.instrumenter.events_for("throttler.circuit_open")

    assert_equal 1, circuit_breaker_events.count
    assert_equal [:mysqla], circuit_breaker_events.first[:store_names]
    assert_equal 0, circuit_breaker_events.first[:waited]
  end

  def test_does_not_swallow_stop_iteration
    throttler = Freno::Throttler.new(client: sample_client, app: :github)
    assert_raises(StopIteration) do
      throttler.throttle do
        raise StopIteration
      end
    end
  end

  def test_throttles_an_enumerator
    array = [1, 2, 3]
    enumerator = array.each
    result = []

    throttler = Freno::Throttler.new(client: sample_client, app: :github)

    begin
      Timeout.timeout(0.1) do
        loop do
          throttler.throttle do
            result << enumerator.next
          end
        end
      end
    rescue Timeout::Error
      flunk "Throttling an enumerator caused an infinite loop."
    end

    assert_equal array, result
  end

  # This test ensures that a throttle call will not wait if that wait would
  # not be followed by another check, making that wait time useless. For
  # example, consider a throttler with 1s wait time and 3s max wait time:
  #
  # C = check all stores
  # - = 100ms of wait time
  # X = raise waited too long
  #
  #       0s         1s         2s         3s         4s
  #       ├──────────┼──────────┼──────────┼──────────┤
  # v0.8: C----------C----------C----------C----------X
  # v0.9: C----------C----------C----------CX
  #
  def test_does_not_wait_longer_than_needed
    block_called = false
    client = sample_client

    throttler = Freno::Throttler.new(
      client: client,
      app: :github,
      wait_seconds: 1,
      max_wait_seconds: 3,
      jitter: false,
      backoff: false
    )

    # We expect to check four times with three
    # one-second waits between the attempts.
    client.stubs(:check?).times(4).returns(false)
    throttler.expects(:wait).times(3)

    assert_raises(Freno::Throttler::WaitedTooLong) do
      throttler.throttle(:mysqla) do
        block_called = true
      end
    end

    refute block_called, "block should not have been called"
  end

  # This test ensures that a throttle call will not wait longer than the
  # configured maximum wait time, even when that maximum doesn't divide by
  # the configured wait time evenly. For example, consider a throttler with
  # 2s wait time and 5s max wait time:
  #
  # C = check all stores
  # - = 100ms of wait time
  # X = raise waited too long
  #                                             max_wait_seconds ↴
  #       0s         1s         2s         3s         4s         5s         6s
  #       ├──────────┼──────────┼──────────┼──────────┼──────────┼──────────┤
  # v0.8: C---------------------C---------------------C---------------------CX
  # v0.9: C---------------------C---------------------CX
  #
  def test_does_not_exceed_max_wait_time
    block_called = false
    client = sample_client

    throttler = Freno::Throttler.new(
      client: client,
      app: :github,
      wait_seconds: 2,
      max_wait_seconds: 5,
      jitter: false,
      backoff: false
    )

    # We expect to check four times with three
    # one-second waits between the attempts.
    client.stubs(:check?).times(3).returns(false)
    throttler.expects(:wait).times(2)

    assert_raises(Freno::Throttler::WaitedTooLong) do
      throttler.throttle(:mysqla) do
        block_called = true
      end
    end

    refute block_called, "block should not have been called"
  end
end
