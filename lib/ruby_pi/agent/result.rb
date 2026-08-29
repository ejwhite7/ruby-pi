# frozen_string_literal: true

# lib/ruby_pi/agent/result.rb
#
# RubyPi::Agent::Result — Immutable value object encapsulating the outcome of
# an agent run. Contains the final text content, full conversation history,
# tool calls that were executed, token usage, turn count, and any error that
# occurred. The agent loop returns a Result when it completes (either by
# receiving a stop signal from the LLM or hitting the max iteration limit).

module RubyPi
  module Agent
    # Value object returned by Agent::Core#run and Agent::Core#continue.
    # Captures everything about the completed agent interaction in a single,
    # inspectable object.
    #
    # @example Inspecting an agent result
    #   result = agent.run("Hello")
    #   if result.success?
    #     puts result.content
    #     puts "Used #{result.turns} turns"
    #     result.tool_calls_made.each { |tc| puts "  Called: #{tc[:tool_name]}" }
    #   else
    #     puts "Error: #{result.error.message}"
    #   end
    #
    # @example Checking for truncation (Issue #19)
    #   result = agent.run("Complex task")
    #   if result.truncated?
    #     puts "Warning: agent hit max iterations — result may be incomplete"
    #   end
    class Result
      # @return [String, nil] the final text content from the assistant
      attr_reader :content

      # @return [Array<Hash>] the full conversation history (all messages)
      attr_reader :messages

      # @return [Array<Hash>] tool calls that were executed, each with
      #   :tool_name, :arguments, and :result keys
      attr_reader :tool_calls_made

      # @return [Hash] aggregate token usage with :input_tokens and
      #   :output_tokens keys
      attr_reader :usage

      # @return [Integer] the number of think-act-observe cycles completed
      attr_reader :turns

      # @return [RubyPi::Error, StandardError, nil] the error if the run failed
      attr_reader :error

      # @return [Symbol] the reason the agent stopped — :complete, :max_iterations,
      #   :max_tokens, :safety, :content_filter, :unknown_provider_stop, or
      #   :error. Allows callers to distinguish a clean finish from truncation
      #   or provider-enforced termination.
      #
      # Issue #19: Added stop_reason to distinguish between a natural stop
      # (LLM signaled completion) and hitting the max iteration limit. Previously,
      # max_iterations produced a Result with no error, making success? return
      # true even though the agent was forcibly stopped.
      attr_reader :stop_reason

      # Creates a new Result instance.
      #
      # @param content [String, nil] the final assistant text
      # @param messages [Array<Hash>] full conversation history
      # @param tool_calls_made [Array<Hash>] executed tool call records
      # @param usage [Hash] token usage statistics
      # @param turns [Integer] number of completed cycles
      # @param error [Exception, nil] error if the run failed
      # @param stop_reason [Symbol] why the agent stopped (:complete, :max_iterations, :error)
      def initialize(content: nil, messages: [], tool_calls_made: [], usage: {}, turns: 0, error: nil, stop_reason: :complete)
        @content = deep_frozen_copy(content)
        @messages = deep_frozen_copy(Array(messages))
        @tool_calls_made = deep_frozen_copy(Array(tool_calls_made))
        @usage = deep_frozen_copy(usage)
        @turns = turns
        @error = error
        @stop_reason = stop_reason
      end

      # Returns true if the agent run completed without error AND was not
      # truncated by the max iteration limit.
      #
      # Issue #19: Previously returned true when max_iterations was reached
      # (because error was nil). Now returns false for truncated runs so
      # callers can detect incomplete results.
      #
      # @return [Boolean] true only if the run completed naturally without error
      def success?
        @error.nil? && @stop_reason == :complete
      end

      # Returns true if the agent was stopped by an agent iteration limit or
      # a provider token limit rather than completing naturally.
      #
      # Issue #19: Provides a convenient predicate for checking truncation
      # without inspecting stop_reason directly.
      #
      # @return [Boolean] true if the run was truncated by an iteration/token limit
      def truncated?
        %i[max_iterations max_tokens].include?(@stop_reason)
      end

      # Returns a hash representation of the result for serialization.
      # Includes both the error class name and message for full diagnostic
      # context when an error is present.
      #
      # @return [Hash]
      def to_h
        {
          content: @content,
          messages: @messages,
          tool_calls_made: @tool_calls_made,
          usage: @usage,
          turns: @turns,
          error: @error ? { class: @error.class.name, message: @error.message } : nil,
          success: success?,
          stop_reason: @stop_reason,
          truncated: truncated?
        }
      end

      # Returns a human-readable string representation of the result.
      #
      # @return [String]
      def to_s
        status = success? ? "success" : "error"
        parts = ["status=#{status}", "turns=#{@turns}", "stop_reason=#{@stop_reason}"]
        parts << "tools=#{@tool_calls_made.size}" unless @tool_calls_made.empty?
        parts << "content=#{@content&.slice(0, 80).inspect}" if @content
        parts << "error=#{@error.class}: #{@error.message}" if @error
        parts << "truncated=true" if truncated?
        "#<RubyPi::Agent::Result #{parts.join(', ')}>"
      end

      alias_method :inspect, :to_s

      private

      # Agent::Result is documented as immutable. Freezing only the outer
      # arrays still allowed callers (or later State mutations) to rewrite
      # nested messages, tool arguments, usage, and content in place.
      def deep_frozen_copy(value)
        copy = case value
               when Hash
                 value.each_with_object({}) do |(key, item), result|
                   result[deep_frozen_copy(key)] = deep_frozen_copy(item)
                 end
               when Array
                 value.map { |item| deep_frozen_copy(item) }
               when String
                 value.dup
               else
                 begin
                   value.dup
                 rescue TypeError
                   # Immutable scalar values (nil, symbols, numerics, booleans)
                   # cannot be duplicated and are already safe to share.
                   value
                 end
               end
        copy.freeze
      end
    end
  end
end
