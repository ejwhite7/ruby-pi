# frozen_string_literal: true

# lib/ruby_pi/llm/base_provider.rb
#
# Abstract base class for all LLM providers. Implements shared concerns such as
# retry logic with exponential backoff and a consistent public interface. Concrete
# providers (Gemini, Anthropic, OpenAI) must subclass this and implement the
# abstract methods.

require "json"
require "time"

module RubyPi
  module LLM
    # Abstract base class that defines the contract every LLM provider must
    # fulfill. Provides built-in retry logic with exponential backoff for
    # transient errors and a unified #complete interface for both synchronous
    # and streaming completions.
    #
    # Subclasses MUST implement:
    # - #perform_complete(messages:, tools:, stream:, &block)
    # - #model_name
    # - #provider_name
    #
    # @example Subclass implementation
    #   class MyProvider < RubyPi::LLM::BaseProvider
    #     def model_name = "my-model"
    #     def provider_name = :my_provider
    #
    #     private
    #     def perform_complete(messages:, tools:, stream:, &block)
    #       # Make HTTP request and return RubyPi::LLM::Response
    #     end
    #   end
    class BaseProvider
      MAX_STREAM_OUTPUT_BYTES = 16 * 1024 * 1024
      MAX_STREAM_TOOL_ARGUMENT_BYTES = 1024 * 1024
      MAX_STREAM_TOOL_CALLS = 128
      MAX_ERROR_BODY_BYTES = 64 * 1024
      RETRY_AFTER_CEILING = 60.0
      # @return [Integer] maximum number of retry attempts
      attr_reader :max_retries

      # @return [Float] base delay in seconds for exponential backoff
      attr_reader :retry_base_delay

      # @return [Float] maximum delay in seconds between retries
      attr_reader :retry_max_delay

      # Initializes the base provider with retry configuration.
      #
      # @param config [RubyPi::Configuration, nil] optional per-agent config override.
      #   When provided, the provider uses this config instead of the global
      #   RubyPi.configuration singleton. This enables per-agent API keys,
      #   timeouts, and retry settings.
      # @param max_retries [Integer, nil] override max retries (defaults to config)
      # @param retry_base_delay [Float, nil] override base delay (defaults to config)
      # @param retry_max_delay [Float, nil] override max delay (defaults to config)
      def initialize(config: nil, max_retries: nil, retry_base_delay: nil, retry_max_delay: nil)
        @config = config || RubyPi.configuration
        @max_retries = max_retries || @config.max_retries
        @retry_base_delay = retry_base_delay || @config.retry_base_delay
        @retry_max_delay = retry_max_delay || @config.retry_max_delay

        validate_retry_configuration!
      end

      # Sends a completion request to the LLM provider with automatic retry
      # logic for transient errors. When stream is true and a block is given,
      # yields StreamEvent objects incrementally as they arrive.
      #
      # @param messages [Array<Hash>] conversation messages, each with :role and :content
      # @param tools [Array<Hash>] tool/function definitions for the model
      # @param stream [Boolean] whether to enable streaming mode
      # @yield [event] yields StreamEvent objects when streaming
      # @yieldparam event [RubyPi::LLM::StreamEvent] a stream event
      # @return [RubyPi::LLM::Response] the normalized response
      # @raise [RubyPi::AuthenticationError] on 401/403 responses
      # @raise [RubyPi::RateLimitError] on 429 responses (after retries exhausted)
      # @raise [RubyPi::ApiError] on other HTTP errors (after retries exhausted)
      # @raise [RubyPi::TimeoutError] on request timeouts
      def complete(messages:, tools: [], stream: false, &block)
        attempt = 0
        partial_chars = 0
        partial_tool_calls = false

        attempt_block = if stream && block
                          proc do |event|
                            partial_chars += event.data.to_s.length if event.text_delta?
                            partial_tool_calls = true if event.tool_call_delta?
                            block.call(event)
                          end
                        else
                          block
                        end

        begin
          attempt += 1
          perform_complete(messages: messages, tools: tools, stream: stream, &attempt_block)
        rescue RubyPi::AuthenticationError
          # Authentication errors are not retryable — raise immediately
          raise
        rescue RubyPi::RateLimitError, RubyPi::ApiError, RubyPi::TimeoutError => e
          # NOTE: RubyPi::ProviderError is intentionally NOT retried. Provider
          # errors are overwhelmingly deterministic request-construction
          # failures (missing tool_call_id, invalid tool-argument JSON, missing
          # tool name) raised by build_request_body BEFORE any HTTP call. They
          # produce the identical error on every attempt, so retrying only
          # burns the backoff schedule before surfacing the same failure.
          # Fallback wrappers still rescue RubyPi::Error (the ProviderError
          # superclass), so provider failover is unaffected.
          #
          # Retry up to max_retries times AFTER the initial attempt.
          # With max_retries: 3, attempt goes 1 (initial), 2, 3, 4 — the condition
          # `attempt <= @max_retries` allows retries on attempts 1..3, so we get
          # 3 retries + 1 initial = 4 total attempts. Previously used `< @max_retries`
          # which was off-by-one (only 2 retries with max_retries: 3).
          if retryable_error?(e) && attempt <= @max_retries
            delay = retry_delay_for(e, attempt)
            log_retry(attempt, delay, e)

            if stream && block
              block.call(StreamEvent.new(type: :retry_start, data: {
                provider: provider_name,
                error: e.message,
                attempt: attempt + 1,
                partial_output: partial_chars.positive? || partial_tool_calls,
                partial_chars: partial_chars,
                partial_tool_calls: partial_tool_calls
              }))
              partial_chars = 0
              partial_tool_calls = false
            end

            sleep(delay)
            retry
          else
            raise
          end
        end
      end

      # Returns the model name used by this provider instance.
      # Subclasses MUST override this method.
      #
      # @return [String] the model identifier
      # @raise [RubyPi::AbstractMethodError] if not overridden
      def model_name
        raise RubyPi::AbstractMethodError, :model_name
      end

      # Returns the provider identifier.
      # Subclasses MUST override this method.
      #
      # @return [Symbol] the provider identifier (e.g., :gemini, :anthropic, :openai)
      # @raise [RubyPi::AbstractMethodError] if not overridden
      def provider_name
        raise RubyPi::AbstractMethodError, :provider_name
      end

      private

      def append_stream_data!(buffer, chunk, limit:, label:)
        if buffer.bytesize + chunk.to_s.bytesize > limit
          raise RubyPi::StreamingProtocolError.new(
            "#{provider_name} #{label} exceeded #{limit} bytes",
            status_code: nil
          )
        end

        buffer << chunk
      end

      def append_error_body(error_body, chunk)
        remaining = MAX_ERROR_BODY_BYTES - error_body.bytesize
        error_body << chunk.to_s.b.byteslice(0, remaining) if remaining.positive?
      end

      def enforce_stream_tool_call_limit!(count)
        return if count <= MAX_STREAM_TOOL_CALLS

        raise RubyPi::StreamingProtocolError.new(
          "#{provider_name} stream exceeded #{MAX_STREAM_TOOL_CALLS} tool calls",
          status_code: nil
        )
      end

      # Performs the actual completion request. Subclasses MUST implement this
      # method with provider-specific HTTP logic.
      #
      # @param messages [Array<Hash>] conversation messages
      # @param tools [Array<Hash>] tool definitions
      # @param stream [Boolean] streaming mode flag
      # @yield [event] optional block for streaming events
      # @return [RubyPi::LLM::Response]
      def perform_complete(...)
        raise RubyPi::AbstractMethodError, :perform_complete
      end

      # Picks the delay before the next retry. A server-provided Retry-After
      # on a 429 takes precedence over the local exponential backoff: the
      # server knows its own cooldown window, and retrying earlier just burns
      # the retry budget against guaranteed 429s. Retry-After parsed from an
      # HTTP-date (rather than delta-seconds) arrives as 0.0 and falls through
      # to the computed backoff.
      #
      # @param error [Exception] the error that triggered the retry
      # @param attempt [Integer] the current attempt number (1-based)
      # @return [Float] delay in seconds
      def retry_delay_for(error, attempt)
        if error.is_a?(RubyPi::RateLimitError) && error.retry_after&.positive?
          [error.retry_after, RETRY_AFTER_CEILING].min
        else
          calculate_backoff(attempt)
        end
      end

      # Only transient failures should be retried. Deterministic client errors
      # (400, 404, 422, etc.) cannot improve on an identical retry and merely
      # waste quota and add the full backoff delay.
      def retryable_error?(error)
        return true if error.is_a?(RubyPi::RateLimitError) || error.is_a?(RubyPi::TimeoutError)
        return false unless error.is_a?(RubyPi::ApiError)

        status = error.status_code
        status.nil? || status == 408 || status == 409 || status == 425 || status >= 500
      end

      # Calculates the backoff delay for a given retry attempt using
      # exponential backoff with jitter.
      #
      # @param attempt [Integer] the current attempt number (1-based)
      # @return [Float] delay in seconds
      def calculate_backoff(attempt)
        base = @retry_base_delay * (2**(attempt - 1))
        jitter = rand * @retry_base_delay * 0.5
        [base + jitter, @retry_max_delay].min
      end

      # Validates constructor-level overrides. Configuration's writers perform
      # the same checks, but provider keyword overrides bypass those writers.
      # In particular, an infinite max_retries value makes the retry loop run
      # forever because every finite attempt is <= Infinity.
      def validate_retry_configuration!
        unless @max_retries.is_a?(Integer) && @max_retries >= 0
          raise ArgumentError,
                "max_retries must be a non-negative integer, got #{@max_retries.inspect}"
        end

        {
          retry_base_delay: @retry_base_delay,
          retry_max_delay: @retry_max_delay
        }.each do |name, value|
          next if value.is_a?(Numeric) && !value.is_a?(Complex) && value.finite? && value >= 0

          raise ArgumentError,
                "#{name} must be a finite non-negative number, got #{value.inspect}"
        end
      end

      # Logs a retry attempt if a logger is configured.
      #
      # @param attempt [Integer] current attempt number
      # @param delay [Float] delay before next retry
      # @param error [Exception] the error that triggered the retry
      # @return [void]
      def log_retry(attempt, delay, error)
        logger = @config.logger
        return unless logger

        logger.warn(
          "[RubyPi::#{provider_name}] Retry #{attempt}/#{@max_retries} " \
          "after #{delay.round(2)}s — #{error.class}: #{error.message}"
        )
      end

      # Builds a Faraday connection with standard settings.
      #
      # Issue #20: Removed incorrect retry-middleware claim from the
      # docstring. The faraday-retry gem was listed as a dependency but never
      # wired into the connection builder. Since retry logic is already
      # implemented in BaseProvider#complete with exponential backoff (see
      # the begin/rescue/retry block), the Faraday-level retry middleware is
      # not needed and would cause confusing double-retry behavior. The
      # faraday-retry dependency has been removed from the gemspec.
      #
      # @param base_url [String] the base URL for the API
      # @param headers [Hash] default headers for all requests
      # @return [Faraday::Connection]
      def build_connection(base_url:, headers: {})
        config = @config

        Faraday.new(url: base_url) do |conn|
          conn.headers.update(headers)
          conn.options.timeout = config.request_timeout
          conn.options.open_timeout = config.open_timeout
          conn.adapter :net_http
        end
      end

      # Wraps an HTTP block, translating Faraday transport-level exceptions
      # (DNS failures, connection resets, TLS handshakes, read/write timeouts)
      # into the RubyPi typed-error hierarchy so callers and the retry loop
      # can rescue them uniformly.
      #
      # Without this wrapper, a `Faraday::TimeoutError` or
      # `Faraday::ConnectionFailed` would propagate out of the provider as
      # the raw Faraday class. That breaks two contracts:
      #   1. The documented retry policy (BaseProvider#complete) only rescues
      #      RubyPi errors, so transport failures would not be retried —
      #      exactly the case retries exist for.
      #   2. Callers `rescue RubyPi::TimeoutError` per the documented error
      #      hierarchy and would not catch real network timeouts.
      #
      # @yield the HTTP call to wrap
      # @return [Object] whatever the block returns
      # @raise [RubyPi::TimeoutError] on Faraday::TimeoutError
      # @raise [RubyPi::ApiError] on connection failures, SSL errors, or
      #   any other Faraday::Error not otherwise classified
      def with_transport_errors
        yield
      rescue Faraday::TimeoutError => e
        raise RubyPi::TimeoutError, "#{provider_name} request timed out: #{e.message}"
      rescue Faraday::ConnectionFailed, Faraday::SSLError => e
        raise RubyPi::ApiError.new(
          "#{provider_name} transport error: #{e.class}: #{e.message}",
          status_code: nil,
          response_body: nil
        )
      rescue Faraday::Error => e
        # Catch-all for any other Faraday-level failure (parsing, adapter
        # issues, etc.) so transport problems never leak provider internals.
        raise RubyPi::ApiError.new(
          "#{provider_name} HTTP client error: #{e.class}: #{e.message}",
          status_code: nil,
          response_body: nil
        )
      end

      # Handles HTTP error responses by raising the appropriate RubyPi error.
      # When streaming with on_data, the response body is consumed by the
      # callback and response.body may be empty. Pass override_body with the
      # accumulated error chunks so the raised error contains the full body.
      #
      # @param response [Faraday::Response] the HTTP response
      # @param override_body [String, nil] optional body to use instead of response.body
      #   (used when on_data consumed the body during streaming)
      # @raise [RubyPi::AuthenticationError] on 401 or 403
      # @raise [RubyPi::RateLimitError] on 429
      # @raise [RubyPi::ApiError] on other error status codes
      def handle_error_response(response, override_body: nil)
        body = override_body || response.body
        case response.status
        when 401, 403
          raise RubyPi::AuthenticationError.new(
            "#{provider_name} authentication failed (HTTP #{response.status})",
            response_body: body
          )
        when 429
          retry_after = parse_retry_after(response.headers["retry-after"])
          raise RubyPi::RateLimitError.new(
            "#{provider_name} rate limit exceeded (HTTP 429)",
            retry_after: retry_after,
            response_body: body
          )
        else
          raise RubyPi::ApiError.new(
            "#{provider_name} API error (HTTP #{response.status})",
            status_code: response.status,
            response_body: body
          )
        end
      end

      # Parses a successful JSON response into a Hash while preserving the
      # provider error contract. A proxy can truncate a nominal HTTP 200 body;
      # treating that as a transient ApiError allows retry/fallback instead of
      # leaking JSON::ParserError or accepting an empty response.
      def parse_json_response(body)
        JSON.parse(body)
      rescue JSON::ParserError => e
        raise RubyPi::ApiError.new(
          "#{provider_name} returned malformed JSON: #{e.message}",
          status_code: nil,
          response_body: body
        )
      end

      # Parses both Retry-After forms allowed by HTTP: delta-seconds and an
      # HTTP-date. Fractional seconds are retained for compatibility with API
      # providers and fast test environments. Invalid or past dates return nil
      # so the normal exponential backoff policy applies.
      def parse_retry_after(value)
        return nil if value.nil? || value.to_s.strip.empty?

        seconds = Float(value, exception: false)
        return seconds if seconds&.finite? && seconds.positive?

        delay = Time.httpdate(value.to_s) - Time.now
        delay.positive? ? delay : nil
      rescue ArgumentError
        nil
      end

    end
  end
end
