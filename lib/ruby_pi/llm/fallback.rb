# frozen_string_literal: true

# lib/ruby_pi/llm/fallback.rb
#
# Provides automatic failover between LLM providers. Wraps a primary provider
# with one or more fallback providers. If the primary fails with a retryable
# error, the Fallback wrapper automatically routes the request to the next
# available provider.

module RubyPi
  module LLM
    # A resilient provider wrapper that tries a primary provider first and
    # automatically falls back to an alternative provider on failure. Both
    # providers must conform to the BaseProvider interface.
    #
    # Authentication errors are NOT retried with the fallback since they
    # indicate a configuration problem rather than a transient failure.
    #
    # Issue #23 + Issue #12: When streaming, events flow from the primary
    # provider directly to the consumer in real time (no buffering), preserving
    # the streaming UX on the happy path. If the primary fails mid-stream, a
    # :fallback_start StreamEvent is emitted before the fallback takes over, so
    # the consumer can discard any partial output already rendered from the
    # failed primary. (The agent loop translates :fallback_start into a
    # :provider_fallback event; raw Fallback consumers should handle
    # :fallback_start themselves.)
    #
    # @example Setting up a fallback chain
    #   primary  = RubyPi::LLM.model(:gemini, "gemini-2.0-flash")
    #   backup   = RubyPi::LLM.model(:openai, "gpt-4o")
    #   provider = RubyPi::LLM::Fallback.new(primary: primary, fallback: backup)
    #
    #   # If Gemini fails, automatically retries with OpenAI
    #   response = provider.complete(messages: messages)
    class Fallback < BaseProvider
      # @return [RubyPi::LLM::BaseProvider] the primary provider
      attr_reader :primary

      # @return [RubyPi::LLM::BaseProvider] the fallback provider
      attr_reader :fallback

      # Creates a new Fallback wrapper with a primary and fallback provider.
      #
      # @param primary [RubyPi::LLM::BaseProvider] the preferred provider
      # @param fallback [RubyPi::LLM::BaseProvider] the backup provider
      # @param options [Hash] additional options passed to BaseProvider
      def initialize(primary:, fallback:, **options)
        super(**options)
        @primary = primary
        @fallback = fallback
      end

      # Returns the model name of the primary provider.
      #
      # @return [String]
      def model_name
        @primary.model_name
      end

      # Returns :fallback as the provider identifier.
      #
      # @return [Symbol]
      def provider_name
        :fallback
      end

      # Overrides BaseProvider#complete to skip the outer retry wrapper.
      #
      # Without this override, Fallback inherits BaseProvider#complete which
      # wraps perform_complete in a retry loop. Since perform_complete calls
      # @primary.complete (which has its own retry loop) and @fallback.complete
      # (also with retries), the retry layers compose multiplicatively:
      #   outer_retries x (primary_retries + fallback_retries)
      # With default max_retries=3, that's 4 x (4 + 4) = 32 total attempts
      # instead of the expected 4 + 4 = 8.
      #
      # This override calls perform_complete directly — no outer retry loop.
      # Each inner provider handles its own retries independently.
      #
      # @param messages [Array<Hash>] conversation messages
      # @param tools [Array<Hash>] tool/function definitions
      # @param stream [Boolean] whether to enable streaming mode
      # @yield [event] yields StreamEvent objects when streaming
      # @return [RubyPi::LLM::Response]
      def complete(messages:, tools: [], stream: false, &block)
        perform_complete(messages: messages, tools: tools, stream: stream, &block)
      end

      private

      # Attempts the completion with the primary provider. If it fails with
      # a retryable error (ApiError, RateLimitError, TimeoutError, ProviderError),
      # the request is retried with the fallback provider. Authentication errors
      # propagate immediately since they indicate misconfiguration.
      #
      # Each inner provider handles its own retries via BaseProvider#complete,
      # so this method does NOT add an additional retry layer.
      #
      # Issue #23 + Issue #12: When streaming with a block, events are
      # delivered to the consumer in real-time (no buffering). If the
      # primary fails mid-stream, a :fallback_start event is emitted
      # so the consumer can clear partial state, then the fallback
      # provider streams directly to the consumer.
      #
      # @param messages [Array<Hash>] conversation messages
      # @param tools [Array<Hash>] tool definitions
      # @param stream [Boolean] streaming mode flag
      # @yield [event] optional block for streaming events
      # @return [RubyPi::LLM::Response]
      def perform_complete(messages:, tools:, stream:, &block)
        if stream && block_given?
          perform_complete_with_streaming_fallback(messages: messages, tools: tools, &block)
        else
          perform_complete_without_streaming(messages: messages, tools: tools, stream: stream, &block)
        end
      end

      # Non-streaming fallback — simple try primary, rescue, try fallback.
      #
      # @param messages [Array<Hash>] conversation messages
      # @param tools [Array<Hash>] tool definitions
      # @param stream [Boolean] streaming mode flag
      # @yield [event] optional block for streaming events
      # @return [RubyPi::LLM::Response]
      def perform_complete_without_streaming(messages:, tools:, stream:, &block)
        @primary.complete(messages: messages, tools: tools, stream: stream, &block)
      rescue RubyPi::AuthenticationError
        # Configuration errors should not trigger fallback
        raise
      rescue RubyPi::Error => e
        log_fallback(e)
        @fallback.complete(messages: messages, tools: tools, stream: stream, &block)
      end

      # Streaming fallback with real-time event delivery.
      #
      # Issue #23 + Issue #12: Stream events directly to the consumer in
      # real-time (no buffering on the happy path). If the primary provider
      # fails mid-stream, emit a :fallback_start event so the consumer can
      # reset any partial state, then stream from the fallback provider.
      #
      # This preserves the streaming UX: consumers see tokens as they arrive
      # instead of waiting for the entire response to complete. The tradeoff
      # is that on primary failure, the consumer receives a :fallback_start
      # signal and is responsible for clearing partial output.
      #
      # @param messages [Array<Hash>] conversation messages
      # @param tools [Array<Hash>] tool definitions
      # @yield [event] the consumer's streaming block
      # @return [RubyPi::LLM::Response]
      def perform_complete_with_streaming_fallback(messages:, tools:, &block)
        # Count the characters of text already delivered to the consumer from
        # the primary. If the primary fails mid-stream AFTER yielding text,
        # the fallback streams a complete fresh response — a consumer that
        # merely appends deltas would render the primary's partial text
        # followed by the full fallback text. The :fallback_start payload
        # carries partial_output/partial_chars so consumers can deterministically
        # truncate what they already rendered.
        partial_chars = 0
        partial_tool_calls = false
        counting_block = proc do |event|
          if event.retry_start?
            # The provider tells consumers to discard its previous attempt,
            # so only count text from the current attempt for a later fallback.
            partial_chars = 0
            partial_tool_calls = false
          elsif event.text_delta?
            partial_chars += event.data.to_s.length
          elsif event.tool_call_delta?
            partial_tool_calls = true
          end
          block.call(event)
        end

        begin
          # Stream primary events directly to the consumer for real-time UX.
          # No buffering — tokens appear immediately as they arrive.
          response = @primary.complete(
            messages: messages,
            tools: tools,
            stream: true,
            &counting_block
          )

          response
        rescue RubyPi::AuthenticationError
          # Configuration errors should not trigger fallback
          raise
        rescue RubyPi::Error => e
          log_fallback(e)

          # Signal the consumer that the primary failed mid-stream and a
          # fallback provider is taking over. Consumers MUST use this event
          # to clear any partial output from the failed primary:
          #   partial_output — true when the primary yielded any text deltas
          #   partial_chars  — how many characters were yielded (truncate by
          #                    this amount if appending to a shared buffer)
          block.call(StreamEvent.new(type: :fallback_start, data: {
            failed_provider: @primary.provider_name,
            error: safe_error_message(e),
            fallback_provider: @fallback.provider_name,
            partial_output: partial_chars.positive? || partial_tool_calls,
            partial_chars: partial_chars,
            partial_tool_calls: partial_tool_calls
          }))

          # Stream directly from the fallback to the consumer's block.
          @fallback.complete(
            messages: messages,
            tools: tools,
            stream: true,
            &block
          )
        end
      end

      # Logs the fallback event if a logger is configured.
      #
      # @param error [Exception] the error that triggered the fallback
      # @return [void]
      def log_fallback(error)
        logger = @config.logger
        return unless logger

        logger.warn(
          "[RubyPi::Fallback] Primary provider (#{@primary.provider_name}/#{@primary.model_name}) " \
          "failed with #{error.class}: #{safe_error_message(error)}. " \
          "Falling back to #{@fallback.provider_name}/#{@fallback.model_name}."
        )
      end

      def safe_error_message(error)
        error.message.to_s.gsub(/[[:cntrl:]]+/, " ").slice(0, 512)
      end
    end
  end
end
