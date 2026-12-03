# frozen_string_literal: true

require "freno/client"
require "freno/throttler/errors"
require "freno/throttler/mapper"
require "freno/throttler/instrumenter"
require "freno/throttler/circuit_breaker"

module Freno
  # Freno::Throttler is the class responsible for throttling writes to a cluster
  # or a set of clusters. Throttling means to slow down the pace at which write
  # operations occur by checking with freno whether all the clusters affected by
  # the operation are in good health before allowing it. If any of the clusters
  # is not in good health, the throttler will wait some time and repeat the
  # process.
  #
  # Examples:
  #
  # Let's use the following throttler, which uses Mapper::Identity implicitly.
  # (see #initialze docs)
  #
  # ```
  # throttler = Throttler.new(client: freno_client, app: :my_app)
  # data.find_in_batches do |batch|
  #   throttler.throttle([:mysqla, :mysqlb]) do
  #     update(batch)
  #   end
  # end
  # ```
  #
  # Before each call to `update(batch)` the throttler will call freno to
  # check the health of the `mysqla` and `mysqlb` stores on behalf of :my_app;
  # and sleep if any of the stores is not ok.
  #
  class Throttler
    DEFAULT_WAIT_SECONDS = 0.5
    DEFAULT_MAX_WAIT_SECONDS = 10
    DEFAULT_MAX_RETRIES = 4
    REQUIRED_ARGS = %i[
      client
      app
      mapper
      instrumenter
      circuit_breaker
      wait_seconds
      max_wait_seconds
    ].freeze

    attr_accessor :client,
                  :app,
                  :mapper,
                  :instrumenter,
                  :circuit_breaker,
                  :wait_seconds,
                  :max_wait_seconds,
                  :jitter,
                  :backoff,
                  :max_retries

    # Initializes a new instance of the throttler
    #
    # In order to initialize a Throttler you need the following arguments:
    #
    #  - a `client`: a instance of Freno::Client
    #
    #  - an `app`: a symbol indicating the app-name for which Freno will respond
    #    checks.
    #
    # Also, you can optionally provide the following named arguments:
    #
    #  - `:mapper`: An object that responds to `call(context)` and returns a
    #     `Enumerable` of the store names for which we need to wait for
    #     replication delay. By default this is the `IdentityMapper`, which will
    #     check the stores given as context.
    #
    #     For example, if the `throttler` object used the default mapper:
    #
    #      ```
    #      throttler.throttle(:mysqlc) do
    #         update(batch)
    #      end
    #      ```
    #
    #  - `:instrumenter`: An object that responds to
    #     `instrument(event_name, context = {}, &block)` that can be used to
    #     add cross-cutting concerns like logging or stats to the throttler.
    #
    #     By default, the instrumenter is `Instrumenter::Noop`, which does
    #     nothing but yielding the block it receives.
    #
    #  - `:circuit_breaker`: An object responding to `allow_request?`,
    #     `success`, and `failure?`, compatible with `Resilient::CircuitBreaker`
    #     (see https://github.com/jnunemaker/resilient).
    #
    #     By default, the circuit breaker is `CircuitBreaker::Noop`, which
    #     always allows requests, and does not provide resiliency guarantees.
    #
    #  - `:wait_seconds`: A positive float indicating the base delay before
    #     checking again when some of the stores haven't caught up.
    #
    #  - `:jitter`: Randomize each delay around its base interval, bounded by
    #     `wait_seconds` and `max_wait_seconds`. Defaults to true.
    #
    #  - `:backoff`: Grow base intervals geometrically from `wait_seconds` to
    #     `max_wait_seconds` across the allowed retry slots. Defaults to true.
    #
    #  - `:max_retries`: The maximum retry rounds after the initial check.
    #     Defaults to 4. Set 0 to check once without retrying.
    #
    #  - `:max_wait_seconds`: A positive float indicating the maxium number of
    #     seconds the throttler will wait in total for replicas to catch-up
    #     before raising a `WaitedTooLong` error.
    #
    def initialize(
      client: nil,
      app: nil,
      mapper: Mapper::Identity,
      instrumenter: Instrumenter::Noop,
      circuit_breaker: CircuitBreaker::Noop,
      wait_seconds: DEFAULT_WAIT_SECONDS,
      max_wait_seconds: DEFAULT_MAX_WAIT_SECONDS,
      jitter: true,
      backoff: true,
      max_retries: DEFAULT_MAX_RETRIES
    )
      @client           = client
      @app              = app
      @mapper           = mapper
      @instrumenter     = instrumenter
      @circuit_breaker  = circuit_breaker
      @wait_seconds     = wait_seconds
      @max_wait_seconds = max_wait_seconds
      @jitter           = jitter
      @backoff          = backoff
      @max_retries = max_retries

      yield self if block_given?

      validate_args
    end

    # This method receives a context to infer the set of stores that it needs to
    # throttle writes to. It can also receive additional options which are
    # passed to the underlying Check request object:
    #
    # ```
    # throttler = Throttler.new(client: freno_client, app: :my_app)
    # data.find_in_batches do |batch|
    #   throttler.throttle(:mysqla, low_priority: true) do
    #     update(batch)
    #   end
    # end
    # ```
    #
    # With that information it asks freno whether all the stores are ok.
    # In case they are, it executes the given block.
    # Otherwise, it waits before trying again, starting at `wait_seconds`
    # and backing off with jitter by default. Both can be disabled independently.
    # The base interval, retry count, and wait budget reset for each call.
    #
    # If all `max_retries` retry rounds fail, it raises `RetryLimitExceeded`.
    #
    # If the next delay would exceed the remaining `max_wait_seconds` budget,
    # it raises a `WaitedTooLong` error without sleeping.
    #
    # In case there's an underlying Freno error, it raises a `ClientError`
    # error.
    #
    # In case the circuit breaker is open, it raises a `CircuitOpen` error.
    #
    # this method is instrumented, the instrumenter will receive the following
    # events:
    #
    # - "throttler.called" each time this method is called
    # - "throttler.succeeded" when the stores were ok, before yielding the block
    # - "throttler.waited" after sleeping, with the cumulative sampled delays
    # - "throttler.waited_too_long" when the retry limit or wait budget stops
    #   polling. The `reason` is `:retry_limit` or `:wait_budget`.
    # - "throttler.freno_errored" when there was an error with freno, before
    #   raising `ClientError`.
    # - "throttler.circuit_open" when the circuit breaker does not allow the
    #   next request, before raising `CircuitOpen`
    #
    def throttle(context = nil, **options)
      store_names = mapper.call(context)
      instrument(:called, store_names: store_names)
      waited = 0
      retries = 0

      while true
        unless circuit_breaker.allow_request?
          instrument(:circuit_open, store_names: store_names, waited: waited)
          raise CircuitOpen
        end

        if all_stores_ok?(store_names, **options)
          instrument(:succeeded, store_names: store_names, waited: waited)
          circuit_breaker.success
          break
        end

        if retries >= max_retries
          instrument(:waited_too_long, store_names: store_names, waited: waited, max: max_wait_seconds,
                                       reason: :retry_limit, retries: retries, max_retries: max_retries)
          circuit_breaker.failure
          raise RetryLimitExceeded.new(max_retries: max_retries, waited_seconds: waited)
        end

        retry_wait_seconds = next_wait_seconds(retries)
        if waited + retry_wait_seconds > max_wait_seconds
          instrument(:waited_too_long, store_names: store_names, waited: waited, max: max_wait_seconds,
                                       reason: :wait_budget, retries: retries, max_retries: max_retries)
          circuit_breaker.failure
          raise WaitedTooLong.new(waited_seconds: waited, max_wait_seconds: max_wait_seconds)
        else
          wait(retry_wait_seconds)
          waited += retry_wait_seconds
          retries += 1
          instrument(:waited, store_names: store_names, waited: waited, max: max_wait_seconds)
        end
      end

      yield
    end

    private

    def validate_args
      errors = []

      REQUIRED_ARGS.each do |argument|
        errors << "#{argument} must be provided" unless send(argument)
      end

      valid_wait = positive_finite_number?(wait_seconds)
      valid_max = positive_finite_number?(max_wait_seconds)
      errors << "wait_seconds must be a positive finite number" unless valid_wait
      errors << "max_wait_seconds must be a positive finite number" unless valid_max
      if valid_wait && valid_max && max_wait_seconds <= wait_seconds
        errors << "max_wait_seconds (#{max_wait_seconds}) has to be greather than wait_seconds (#{wait_seconds})"
      end
      errors << "jitter must be true or false" unless [true, false].include?(jitter)
      errors << "backoff must be true or false" unless [true, false].include?(backoff)
      errors << "max_retries must be a non-negative integer" unless max_retries.is_a?(Integer) && max_retries >= 0

      raise ArgumentError, errors.join("\n") if errors.any?
    end

    def all_stores_ok?(store_names, **options)
      store_names.all? do |store_name|
        client.check?(app: app, store_name: store_name, options: options)
      end
    rescue Freno::Error => error
      instrument(:freno_errored, store_names: store_names, error: error)
      circuit_breaker.failure
      raise ClientError, error
    end

    def positive_finite_number?(value)
      value.is_a?(Numeric) && value.real? && value.finite? && value.positive?
    end

    def base_wait_seconds(retries)
      return wait_seconds unless backoff && max_retries > 1 && retries.positive?
      return max_wait_seconds if retries == max_retries - 1

      progress = retries.fdiv(max_retries - 1)
      interval = Math.exp(((1 - progress) * Math.log(wait_seconds)) + (progress * Math.log(max_wait_seconds)))
      interval.clamp(wait_seconds, max_wait_seconds)
    end

    def next_wait_seconds(retries)
      base = base_wait_seconds(retries)
      return base unless jitter

      minimum = [wait_seconds, base * 0.5].max
      maximum = [max_wait_seconds, base * 1.5].min
      minimum + (rand * (maximum - minimum))
    end

    def wait(seconds)
      sleep seconds
    end

    def instrument(event_name, payload = {}, &block)
      instrumenter.instrument("throttler.#{event_name}", payload, &block)
    end
  end
end
