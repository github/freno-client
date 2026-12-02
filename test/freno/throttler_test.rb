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
  end

  def test_using_the_default_identity_mapper
    block_called = false

    stub = sample_client
    stub.expects(:check?).once
      .with(app: :github, store_name: :mysqla, options: {})
      .returns(true)

    throttler = Freno::Throttler.new(client: stub, app: :github)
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

  def test_can_disable_jitter_and_use_fixed_retry_delays
    block_called = false

    stub = sample_client
    stub.expects(:check?).times(2)
      .with(app: :github, store_name: :mysqla, options: {})
      .returns(false).then.returns(true)

    throttler = Freno::Throttler.new do |t|
      t.client = stub
      t.app = :github
      t.mapper = ->(_context) { [:mysqla] }
      t.instrumenter = MemoryInstrumenter.new
      t.jitter = false
    end
    throttler.expects(:rand).never
    throttler.expects(:sleep).with(0.5).once

    throttler.throttle do
      block_called = true
    end

    assert block_called, "block should have been called"

    called_events = throttler.instrumenter.events_for("throttler.called")

    assert_equal 1, called_events.count
    assert_equal [:mysqla], called_events.first[:store_names]

    waited_events = throttler.instrumenter.events_for("throttler.waited")

    assert_equal 1, waited_events.count
    assert_equal [:mysqla], waited_events.first[:store_names]
    assert_in_delta 0.5, waited_events.first[:waited], 0.01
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
      instrumenter: MemoryInstrumenter.new
    )
    throttler.expects(:rand).twice.returns(0.0).then.returns(0.75)
    throttler.expects(:sleep).with(1.0).once
    throttler.expects(:sleep).with(2.5).once

    result = throttler.throttle(:mysqla) { :written }

    assert_equal :written, result
    waits = throttler.instrumenter.events_for("throttler.waited").map { |event| event[:waited] }

    assert_equal [1.0, 3.5], waits
    assert_in_delta 3.5, throttler.instrumenter.events_for("throttler.succeeded").first[:waited]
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
      circuit_breaker: circuit_breaker,
      instrumenter: MemoryInstrumenter.new
    )
    throttler.stubs(:rand).returns(0.75)
    throttler.expects(:sleep).with(1.25).once

    assert_raises(Freno::Throttler::WaitedTooLong) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end

    assert_in_delta 1.25, throttler.instrumenter.events_for("throttler.waited_too_long").first[:waited]
    assert_equal 1, throttler.instrumenter.count("throttler.waited")
  end

  def test_shorter_jittered_delays_allow_retries_up_to_the_budget
    client = sample_client
    client.expects(:check?).times(6).returns(false)
    throttler = Freno::Throttler.new(
      client: client,
      app: :github,
      wait_seconds: 2,
      max_wait_seconds: 5,
      instrumenter: MemoryInstrumenter.new
    )
    throttler.stubs(:rand).returns(0.0)
    throttler.expects(:sleep).with(1.0).times(5)

    assert_raises(Freno::Throttler::WaitedTooLong) do
      throttler.throttle(:mysqla) { flunk "throttled block should not run" }
    end

    assert_in_delta 5.0, throttler.instrumenter.events_for("throttler.waited_too_long").first[:waited]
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
      jitter: false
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
      jitter: false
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
