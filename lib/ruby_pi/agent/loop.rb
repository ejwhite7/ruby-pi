# frozen_string_literal: true

# lib/ruby_pi/agent/loop.rb
#
# RubyPi::Agent::Loop — Implements the think-act-observe agentic cycle.
#
# The Loop drives the core agent behavior: calling the LLM (think), executing
# any tool calls (act), feeding results back into the conversation (observe),
# and repeating until the LLM signals completion or the max iteration limit
# is reached. It handles streaming, lifecycle events, compaction, and all
# pre/post tool call hooks.

require "json"

module RubyPi
  module Agent
    # Executes the think-act-observe cycle against a given State, emitting
    # events through the provided EventEmitter-compatible emitter. Returns
    # an Agent::Result when the cycle terminates.
    #
    # The cycle:
    #   1. THINK — Call the LLM with current messages and tools. Apply
    #      transform_context if present. Emit :turn_start and stream
    #      :text_delta events.
    #   2. ACT — If the LLM returned tool calls, execute them via
    #      Tools::Executor. Fire before_tool_call / after_tool_call hooks
    #      and emit :tool_execution_start / :tool_execution_end events.
    #   3. OBSERVE — Append tool results to messages and loop back to THINK.
    #   4. DONE — Return when finish_reason == "stop" (no more tool calls)
    #      or max_iterations is reached.
    #
    # @example Running the loop directly
    #   loop = RubyPi::Agent::Loop.new(state: state, emitter: agent)
    #   result = loop.run
    class Loop
      # Issue #18: Programming errors that should NOT be rescued by the loop.
      # These indicate bugs in the calling code, not LLM/provider/tool failures.
      # Rescuing them would silently swallow real bugs like typos or type mismatches.
      PROGRAMMING_ERRORS = [
        NoMethodError,
        NameError,
        ArgumentError,
        TypeError
      ].freeze

      # Creates a new Loop bound to the given state and event emitter.
      #
      # @param state [RubyPi::Agent::State] mutable agent state
      # @param emitter [#emit] object that responds to `emit(event, data)`
      # @param compaction [RubyPi::Context::Compaction, nil] optional compaction
      #   strategy for managing context window size
      # @param execution_mode [Symbol] tool execution mode (:parallel or
      #   :sequential, default: :parallel)
      # @param tool_timeout [Numeric] per-tool execution timeout in seconds
      #   (default: 30)
      def initialize(state:, emitter:, compaction: nil, execution_mode: :parallel, tool_timeout: 30)
        @state = state
        @emitter = emitter
        @compaction = compaction
        # Wire the loop's emitter into the compaction strategy so the
        # documented :compaction event actually reaches agent subscribers.
        # Compaction#emitter defaults to nil and nothing else ever sets it —
        # without this, `agent.on(:compaction)` never fires. An emitter that
        # was already assigned explicitly is left untouched.
        if @compaction.respond_to?(:emitter=) && @compaction.respond_to?(:emitter) && @compaction.emitter.nil?
          @compaction.emitter = emitter
        end
        @execution_mode = execution_mode
        @tool_timeout = tool_timeout
        @tool_calls_made = []
        @total_usage = { input_tokens: 0, output_tokens: 0 }
      end

      # Runs the think-act-observe cycle until completion or max iterations.
      # Returns an Agent::Result capturing the final content, messages, tool
      # calls, usage, and turn count.
      #
      # Issue #18: Re-raises programming errors (NoMethodError, NameError,
      # ArgumentError, TypeError) instead of swallowing them. Only LLM/provider/
      # tool errors are caught and wrapped in a failed Result.
      #
      # Issue #19: When max_iterations is reached, the Result now includes
      # stop_reason: :max_iterations and success? returns false. Previously,
      # the Result had no error set, so success? returned true even though
      # the agent was forcibly stopped.
      #
      # @return [RubyPi::Agent::Result] the outcome of the agent run
      def run
        loop do
          # Check iteration limit before starting a new turn
          if @state.max_iterations_reached?
            return build_result(
              content: last_assistant_content,
              stop_reason: :max_iterations
            )
          end

          # Apply context compaction if configured and needed
          compact_if_needed!

          # THINK: Call the LLM
          response = think

          # Track usage from this turn
          accumulate_usage(response.usage)

          # Increment iteration counter
          @state.increment_iteration!

          if response.tool_calls?
            # ACT: Execute tool calls
            act(response)

            # OBSERVE: Tool results have been added to messages; loop continues
            @emitter.emit(:turn_end, turn: @state.iteration, has_tool_calls: true)
          else
            # No tool calls — the LLM is done
            @emitter.emit(:turn_end, turn: @state.iteration, has_tool_calls: false)
            return build_result(
              content: response.content,
              stop_reason: agent_stop_reason(response.finish_reason)
            )
          end
        end
      rescue *PROGRAMMING_ERRORS
        # Issue #18: Re-raise programming errors immediately. These are bugs
        # in the calling code (typos, wrong argument counts, type mismatches)
        # that should never be silently swallowed.
        raise
      rescue StandardError => e
        @emitter.emit(:error, error: e, source: :agent_loop)
        Result.new(
          content: nil,
          messages: @state.messages,
          tool_calls_made: @tool_calls_made,
          usage: @total_usage,
          turns: @state.iteration,
          error: e,
          stop_reason: :error
        )
      end

      private

      # THINK phase: applies transforms, calls the LLM, and streams text
      # deltas and tool call deltas back through the emitter.
      #
      # @return [RubyPi::LLM::Response] the LLM response
      def think
        # Apply transform_context hook before the LLM call
        @state.transform_context&.call(@state)

        @emitter.emit(:turn_start, turn: @state.iteration + 1)

        # Build the messages array for the LLM call, prepending the system prompt
        messages = build_llm_messages

        # Build tools array for the LLM
        tools = build_tools_array

        # Call the LLM with streaming. The recorded assistant message uses
        # the returned Response#content (already the final, authoritative
        # text), so there is no need to accumulate deltas here — we only
        # re-emit them for subscribers.
        response = @state.model.complete(
          messages: messages,
          tools: tools,
          stream: true
        ) do |event|
          if event.text_delta?
            @emitter.emit(:text_delta, content: event.data)
          elsif event.tool_call_delta?
            # Emit tool call delta events so subscribers can observe partial
            # tool call data as it streams in (e.g. for progress indicators
            # or incremental JSON parsing).
            @emitter.emit(:tool_call_delta, data: event.data)
          elsif event.fallback_start?
            # The primary LLM provider failed mid-stream and a Fallback
            # provider is now taking over. Surface a :provider_fallback event
            # so subscribers can clear any UI state they rendered from the
            # discarded primary deltas. The recorded response is unaffected:
            # it comes from the fallback provider's returned Response#content,
            # never from the failed primary's partial text.
            @emitter.emit(:provider_fallback, **event.data)
          elsif event.retry_start?
            @emitter.emit(:provider_retry, **event.data)
          end
        end

        # Add the assistant's response to conversation history
        assistant_message = { role: :assistant, content: response.content }
        if response.tool_calls?
          assistant_message[:tool_calls] = response.tool_calls.map(&:to_h)
        end
        @state.add_message(**assistant_message)

        response
      end

      # ACT phase: executes each tool call from the LLM response, firing
      # lifecycle hooks and events around each execution. Uses the
      # execution_mode and tool_timeout configured on the Loop.
      #
      # Issue #17: Checks for nil/empty tools before creating the Executor.
      # If the LLM hallucinates tool calls but no tools are registered,
      # raises NoToolsRegisteredError instead of crashing with NoMethodError.
      #
      # @param response [RubyPi::LLM::Response] the LLM response with tool calls
      # @return [void]
      def act(response)
        # Issue #17: Guard against nil tools — if the model returned tool calls
        # but no tools are registered, raise a clear typed error.
        if @state.tools.nil?
          raise RubyPi::NoToolsRegisteredError,
                "Model returned #{response.tool_calls.size} tool call(s) but no tools are registered"
        end

        executor = RubyPi::Tools::Executor.new(
          @state.tools,
          mode: @execution_mode,
          timeout: @tool_timeout
        )

        # Normalize each tool call's arguments to symbol keys ONCE, up front,
        # by rebuilding the ToolCall objects. Every downstream consumer — the
        # executor (which invokes the tool block), the before/after_tool_call
        # hooks (which receive the ToolCall directly), the emitted
        # :tool_execution_start event, and the recorded `tool_calls_made`
        # payload — then observes the identical symbol-keyed shape. Carrying
        # the symbolized form on the ToolCall itself (rather than in a side
        # array) is what keeps the hooks consistent with everything else;
        # previously hooks saw raw string keys while events/records saw symbols.
        tool_calls = response.tool_calls.map do |tc|
          RubyPi::LLM::ToolCall.new(
            id: tc.id,
            name: tc.name,
            arguments: RubyPi::Tools::Executor.deep_symbolize_keys(tc.arguments)
          )
        end

        # Prepare call hashes for the executor
        calls = tool_calls.map do |tc|
          { name: tc.name, arguments: tc.arguments }
        end

        # Fire before_tool_call hooks and emit start events
        tool_calls.each do |tc|
          @state.before_tool_call&.call(tc)
          @emitter.emit(:tool_execution_start, tool_name: tc.name, arguments: tc.arguments)
        end

        # Execute all tool calls
        results = executor.execute(calls)

        # Fire after_tool_call hooks, emit end events, and add results to messages
        tool_calls.each_with_index do |tc, idx|
          result = results[idx]

          @state.after_tool_call&.call(tc, result)
          @emitter.emit(:tool_execution_end,
                        tool_name: tc.name,
                        result: result,
                        success: result.success?,
                        duration_ms: result.duration_ms)

          # Record the tool call for the final result, using the symbolized
          # arguments so callers see the same shape the tool itself received.
          @tool_calls_made << {
            tool_name: tc.name,
            arguments: tc.arguments,
            result: result.to_h
          }

          # Add tool result to conversation as a tool-role message. Tools may
          # return values containing types JSON cannot natively serialize
          # (Time, Date, custom objects). JSON.generate would raise and abort
          # the agent run, so fall back to a string representation in that
          # case rather than crashing the loop.
          result_content = if result.success?
                             begin
                               JSON.generate(result.value)
                             rescue JSON::GeneratorError, TypeError
                               result.value.to_s
                             end
                           else
                             # Exception messages frequently contain database
                             # details, paths, signed URLs, tokens, or PII. The
                             # full error remains available locally through the
                             # Result and lifecycle event, but it must not be
                             # copied into the next request to the LLM provider.
                             "Error: Tool '#{tc.name}' failed. See local diagnostics."
                           end
          @state.add_message(
            role: :tool,
            content: result_content,
            tool_call_id: tc.id,
            name: tc.name
          )
        end
      end

      # Builds the messages array for the LLM, prepending the system prompt
      # as the first message.
      #
      # @return [Array<Hash>] messages formatted for the LLM provider
      def build_llm_messages
        system_message = { role: :system, content: @state.system_prompt }
        [system_message] + @state.messages
      end

      # Converts the tool registry into an array of tool definition hashes
      # suitable for the LLM call. Returns an empty array if no tools are
      # registered.
      #
      # @return [Array<Hash>] tool definitions
      def build_tools_array
        return [] unless @state.tools

        @state.tools.all
      end

      # Accumulates token usage from a single LLM response into the running
      # total.
      #
      # @param usage [Hash] usage from one response
      # @return [void]
      def accumulate_usage(usage)
        return unless usage.is_a?(Hash)

        @total_usage[:input_tokens] += (usage[:prompt_tokens] || usage[:input_tokens] || 0)
        @total_usage[:output_tokens] += (usage[:completion_tokens] || usage[:output_tokens] || 0)
      end

      # Converts provider finish reasons into agent-level outcome semantics.
      # Only an explicit normal stop is a successful completion; accepting a
      # max-token, safety, content-filter, or unknown stop as success risks
      # downstream publication or action on incomplete output.
      def agent_stop_reason(finish_reason)
        case finish_reason.to_s
        when "stop" then :complete
        when "max_tokens", "length" then :max_tokens
        when "safety" then :safety
        when "content_filter", "recitation", "prohibited_content" then :content_filter
        else :unknown_provider_stop
        end
      end

      # Triggers context compaction if a compaction strategy is configured
      # and the estimated token count exceeds the threshold.
      #
      # @return [void]
      def compact_if_needed!
        return unless @compaction

        compacted = @compaction.compact(@state.messages, @state.system_prompt)
        return unless compacted # nil means no compaction was needed

        @state.messages = compacted
      end

      # Extracts the last assistant message content from the conversation
      # history. Used as the final content when max iterations are reached.
      #
      # @return [String, nil] the last assistant content or nil
      def last_assistant_content
        @state.messages
              .select { |m| m[:role] == :assistant }
              .last
              &.dig(:content)
      end

      # Constructs the final Agent::Result from the current state.
      #
      # @param content [String, nil] the final text content
      # @param stop_reason [Symbol] why the agent stopped (:complete, :max_iterations, :error)
      # @return [RubyPi::Agent::Result]
      def build_result(content:, stop_reason: :complete)
        Result.new(
          content: content,
          messages: @state.messages,
          tool_calls_made: @tool_calls_made,
          usage: @total_usage,
          turns: @state.iteration,
          stop_reason: stop_reason
        )
      end
    end
  end
end
