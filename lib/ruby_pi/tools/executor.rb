# frozen_string_literal: true

# lib/ruby_pi/tools/executor.rb
#
# RubyPi::Tools::Executor — Executes tool calls in parallel or sequentially.
#
# The Executor takes a Registry of tools and a list of tool call requests,
# dispatching each call to the appropriate tool. In `:parallel` mode it uses
# `concurrent-ruby`'s thread pool (Concurrent::Future) to run tools concurrently.
# In `:sequential` mode, tools are executed one after another.
#
# Each execution is wrapped in error handling: if a tool raises an exception,
# the error is captured in a Result with `success: false`. A configurable
# per-tool timeout (default 30 seconds) prevents runaway executions.
#
# Usage:
#   executor = RubyPi::Tools::Executor.new(registry, mode: :parallel, timeout: 30)
#   results = executor.execute([
#     { name: "create_post", arguments: { content: "Hello" } },
#     { name: "get_analytics", arguments: { period: "7d" } }
#   ])
#   # => Array of RubyPi::Tools::Result

require "concurrent"

module RubyPi
  module Tools
    class Executor
      # Default timeout for each tool execution, in seconds.
      DEFAULT_TIMEOUT = 30
      DEFAULT_MAX_CALLS = 32
      DEFAULT_MAX_CONCURRENCY = 4
      MAX_ACTIVE_EXECUTIONS = 16

      @capacity_mutex = Mutex.new
      @active_executions = 0

      class << self
        def active_execution_count
          @capacity_mutex.synchronize { @active_executions }
        end

        private

        def reserve_execution_capacity!
          @capacity_mutex.synchronize do
            if @active_executions >= MAX_ACTIVE_EXECUTIONS
              raise RubyPi::ToolExecutionCapacityError,
                    "Process already has #{MAX_ACTIVE_EXECUTIONS} active tool executions"
            end

            @active_executions += 1
          end
        end

        def release_execution_capacity!
          @capacity_mutex.synchronize { @active_executions -= 1 }
        end
      end

      # @return [Symbol] The execution mode (:parallel or :sequential).
      attr_reader :mode

      # @return [Numeric] The per-tool timeout in seconds.
      attr_reader :timeout

      # Recursively converts all string keys in a hash to symbols.
      def self.deep_symbolize_keys(obj)
        case obj
        when Hash
          obj.each_with_object({}) do |(key, value), result|
            result[key.to_sym] = deep_symbolize_keys(value)
          end
        when Array
          obj.map { |item| deep_symbolize_keys(item) }
        else
          obj
        end
      end

      # Creates a new Executor.
      #
      # @param registry [RubyPi::Tools::Registry] The registry to look up tools from.
      # @param mode [Symbol] Execution mode — :parallel or :sequential.
      # @param timeout [Numeric] Per-tool timeout in seconds (default: 30).
      # @raise [ArgumentError] If mode is not :parallel or :sequential.
      def initialize(registry, mode: :parallel, timeout: DEFAULT_TIMEOUT,
                     max_calls: DEFAULT_MAX_CALLS, max_concurrency: DEFAULT_MAX_CONCURRENCY)
        unless %i[parallel sequential].include?(mode)
          raise ArgumentError, "Mode must be :parallel or :sequential, got #{mode.inspect}"
        end

        validate_positive_numeric!(:timeout, timeout)
        validate_positive_integer!(:max_calls, max_calls)
        validate_positive_integer!(:max_concurrency, max_concurrency)

        @registry = registry
        @mode = mode
        @timeout = timeout
        @max_calls = max_calls
        @max_concurrency = max_concurrency
      end

      # Executes a list of tool calls and returns their results.
      #
      # Each call is a hash with `:name` (String or Symbol) and `:arguments` (Hash).
      # Tools are looked up in the registry; if a tool is not found, a failure
      # Result is returned for that call.
      #
      # Issue #17: Raises NoToolsRegisteredError if the registry is nil and
      # tool calls are attempted, preventing a confusing NoMethodError.
      #
      # @param calls [Array<Hash>] Tool call requests, each with :name and :arguments.
      # @return [Array<RubyPi::Tools::Result>] Results in the same order as the calls.
      # @raise [RubyPi::NoToolsRegisteredError] if registry is nil
      def execute(calls)
        unless calls.is_a?(Array)
          raise ArgumentError, "calls must be an Array, got #{calls.class}"
        end

        if calls.size > @max_calls
          raise RubyPi::ToolCallLimitError,
                "Model returned #{calls.size} tool calls; maximum is #{@max_calls} per execution"
        end

        return [] if calls.empty?

        if Executor.active_execution_count >= MAX_ACTIVE_EXECUTIONS
          raise RubyPi::ToolExecutionCapacityError,
                "Refusing tool execution while #{MAX_ACTIVE_EXECUTIONS} tools are still running"
        end

        # Issue #17: Guard against nil registry — if the LLM hallucinated tool
        # calls but no tools are registered, raise a typed error immediately
        # rather than crashing with NoMethodError on nil.find.
        if @registry.nil?
          raise RubyPi::NoToolsRegisteredError,
                "Model returned #{calls.size} tool call(s) but no tools are registered"
        end

        case @mode
        when :parallel
          execute_parallel(calls)
        when :sequential
          execute_sequential(calls)
        end
      end

      private

      # Executes tool calls sequentially, one after another.
      #
      # @param calls [Array<Hash>] The tool call requests.
      # @return [Array<RubyPi::Tools::Result>] Ordered results.
      def execute_sequential(calls)
        results = []
        calls.each_with_index do |call, index|
          result = execute_single(call)
          results << result
          next unless result.completion_unknown?

          calls.drop(index + 1).each do |skipped_call|
            name = (skipped_call[:name] || skipped_call["name"]).to_s
            results << Result.new(
              name: name,
              success: false,
              status: :skipped,
              error: "Tool '#{name}' was not started because a previous tool timed out with completion unknown"
            )
          end
          break
        end
        results
      end

      # Executes tool calls in parallel using concurrent-ruby Futures.
      #
      # Each call is dispatched as a Future on the global I/O thread pool.
      # Results are collected in order, respecting the per-tool timeout.
      #
      # Issue #10: Uses future.wait(@timeout) + future.complete? to distinguish
      # a legitimate nil return value from a timeout. Previously, the || operator
      # treated nil return values as timeouts.
      #
      # Issue #11: After detecting a timeout, attempts to cancel the future.
      # Note: Ruby threads cannot be forcibly killed safely; we use the future's
      # cancellation mechanism which sets a flag. The underlying thread may
      # continue running until it reaches a natural exit point. This is a known
      # tradeoff — hard cancellation in Ruby risks corrupted state.
      #
      # @param calls [Array<Hash>] The tool call requests.
      # @return [Array<RubyPi::Tools::Result>] Ordered results.
      def execute_parallel(calls)
        return [] if calls.empty?

        available_capacity = MAX_ACTIVE_EXECUTIONS - Executor.active_execution_count
        pool_size = [@max_concurrency, calls.size, available_capacity].min
        if pool_size <= 0
          raise RubyPi::ToolExecutionCapacityError, "No safe capacity remains for parallel tool execution"
        end

        pool = Concurrent::FixedThreadPool.new(pool_size)
        batch_started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        futures = calls.map do |call|
          Concurrent::Future.execute(executor: pool) do
            Executor.send(:reserve_execution_capacity!)
            begin
              execute_direct(call)
            ensure
              Executor.send(:release_execution_capacity!)
            end
          end
        end

        # Collect results, respecting the configured timeout for each future.
        # Zip each future with its originating call so failure Results carry
        # the real tool name — with several tools timing out in parallel,
        # "unknown" Results are indistinguishable in logs and extension events.
        calls.zip(futures).map do |call, future|
          tool_name = (call[:name] || call["name"]).to_s

          # Issue #10: Wait for the future to complete, then check its state
          # explicitly. Future#value returns nil both on timeout AND when the
          # block legitimately returned nil, so we cannot use || to distinguish.
          elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - batch_started_at
          future.wait([@timeout - elapsed, 0].max)

          if future.complete?
            if future.fulfilled?
              # Future completed successfully — return its value (which may be nil)
              future.value
            else
              # Future was rejected (raised an exception within the block).
              # This shouldn't normally happen since execute_single rescues
              # internally, but handle it defensively. The actual run time is
              # unknown here (the future failed at some point before the wait
              # elapsed), so report 0.0 rather than a misleading full-timeout
              # duration for what may have been an instant failure.
              error = future.reason
              Result.new(
                name: tool_name,
                success: false,
                error: "#{error.class}: #{error.message}",
                duration_ms: 0.0
              )
            end
          else
            # Issue #11: Future did not complete within the timeout window.
            # Attempt to cancel the future to signal the thread to stop.
            # Concurrent::Future does not support hard cancellation — the
            # underlying thread will continue until it naturally exits.
            # This is the safest approach in Ruby since Thread#raise/Thread#kill
            # can interrupt mid-mutation and corrupt shared state.
            future.cancel if future.respond_to?(:cancel)

            Result.new(
              name: tool_name,
              success: false,
              status: :timeout_unknown,
              error: "Tool '#{tool_name}' timed out after #{@timeout}s; completion and side effects are unknown",
              duration_ms: @timeout * 1000.0
            )
          end
        end
      ensure
        pool&.shutdown
      end

      # Executes a single tool call with error handling and timing.
      #
      # Issue #9: Replaced the stdlib timeout mechanism with a thread+join approach for
      # sequential mode. The stdlib timeout uses Thread#raise internally, which
      # is unsafe — it can interrupt code mid-mutation, leak file handles,
      # and corrupt state. The thread+join approach runs the tool in a
      # separate thread and waits with a timeout; if the thread doesn't
      # finish in time, we report a timeout error. The worker thread is
      # left running (it cannot be safely killed in Ruby) but its result
      # is discarded.
      #
      # @param call [Hash] A tool call with :name and :arguments keys.
      # @return [RubyPi::Tools::Result] The execution result.
      def execute_single(call)
        tool_name = (call[:name] || call["name"]).to_s
        start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        worker_result = nil

        Executor.send(:reserve_execution_capacity!)
        begin
          worker = Thread.new do
            Thread.current.report_on_exception = false
            begin
              worker_result = execute_direct(call)
            ensure
              Executor.send(:release_execution_capacity!)
            end
          end
        rescue Exception # rubocop:disable Lint/RescueException
          Executor.send(:release_execution_capacity!)
          raise
        end

        # Join with timeout — returns nil if the thread didn't finish in time
        finished = worker.join(@timeout)

        elapsed_ms = elapsed_since(start_time)

        if finished.nil?
          # Thread did not finish within the timeout. We cannot safely kill it
          # (Thread#kill can corrupt state), so we leave it running and report
          # the timeout. This matches the tradeoff documented for parallel mode.
          Result.new(
            name: tool_name,
            success: false,
            status: :timeout_unknown,
            error: "Tool '#{tool_name}' timed out after #{@timeout}s; completion and side effects are unknown",
            duration_ms: elapsed_ms
          )
        else
          worker_result
        end
      end

      # Executes a tool directly on the current thread. Parallel mode runs
      # this method on a bounded pool; sequential mode wraps it in one worker
      # solely to observe its deadline without asynchronously interrupting it.
      def execute_direct(call)
        tool_name = (call[:name] || call["name"]).to_s
        arguments = deep_symbolize_keys(call[:arguments] || call["arguments"] || {})
        tool = @registry.find(tool_name)

        unless tool
          return Result.new(
            name: tool_name,
            success: false,
            error: "Tool '#{tool_name}' not found in registry",
            duration_ms: 0.0
          )
        end

        start_time = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        value = tool.call(arguments)
        Result.new(name: tool_name, success: true, value: value, duration_ms: elapsed_since(start_time))
      rescue Exception => e # rubocop:disable Lint/RescueException
        Result.new(
          name: tool_name,
          success: false,
          error: "#{e.class}: #{e.message}",
          duration_ms: start_time ? elapsed_since(start_time) : 0.0
        )
      end

      # Calculates milliseconds elapsed since a monotonic clock timestamp.
      #
      # @param start_time [Float] The start timestamp from Process.clock_gettime.
      # @return [Float] Elapsed time in milliseconds.
      def elapsed_since(start_time)
        (Process.clock_gettime(Process::CLOCK_MONOTONIC) - start_time) * 1000.0
      end

      # Instance-method delegate so existing internal callers keep working.
      #
      # @param obj [Object] the object to transform (Hash, Array, or scalar)
      # @return [Object] the transformed object with symbolized keys
      def deep_symbolize_keys(obj)
        self.class.deep_symbolize_keys(obj)
      end

      def validate_positive_numeric!(name, value)
        valid = value.is_a?(Numeric) && !value.is_a?(Complex) && value.finite? && value.positive?
        raise ArgumentError, "#{name} must be a finite positive number, got #{value.inspect}" unless valid
      end

      def validate_positive_integer!(name, value)
        return if value.is_a?(Integer) && value.positive?

        raise ArgumentError, "#{name} must be a positive integer, got #{value.inspect}"
      end
    end
  end
end
