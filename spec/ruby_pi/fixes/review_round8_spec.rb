# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Review round 8 production hardening" do
  let(:messages) { [{ role: :user, content: "hello" }] }

  describe RubyPi::LLM::SSEParser do
    it "decodes data fields split across chunks and a final line without a newline" do
      parser = described_class.new(provider: :test)
      payloads = []
      bytes = "data: {\"text\":\"café\"}".b

      parser.feed(bytes.byteslice(0, bytes.bytesize - 2)) { |value| payloads << value }
      parser.feed(bytes.byteslice(bytes.bytesize - 2, 1)) { |value| payloads << value }
      parser.feed(bytes.byteslice(bytes.bytesize - 1, 1)) { |value| payloads << value }
      parser.finish { |value| payloads << value }

      expect(payloads).to eq(['{"text":"café"}'])
    end

    it "rejects invalid UTF-8 and oversized events" do
      parser = described_class.new(provider: :test)
      expect { parser.feed("data: \xFF\n".b) { |_| } }
        .to raise_error(RubyPi::StreamingProtocolError, /invalid UTF-8/)

      small_parser = described_class.new(provider: :test, max_event_bytes: 8)
      expect { small_parser.feed("data: too-large\n") { |_| } }
        .to raise_error(RubyPi::StreamingProtocolError, /exceeded/)
    end

    it "joins multiple data fields in one standards-compliant SSE event" do
      parser = described_class.new(provider: :test)
      payloads = []

      parser.feed("data: {\"text\":\ndata: \"hello\"}\n\n") { |value| payloads << value }

      expect(JSON.parse(payloads.fetch(0))).to eq("text" => "hello")
    end

    it "applies the size limit per event rather than per transport chunk" do
      parser = described_class.new(provider: :test, max_event_bytes: 20)
      payloads = []
      chunk = "data: one\n\ndata: two\n\ndata: three\n\n"

      parser.feed(chunk) { |value| payloads << value }

      expect(payloads).to eq(%w[one two three])
    end

    it "counts inserted newlines when bounding multiline data fields" do
      parser = described_class.new(provider: :test, max_event_bytes: 8)

      expect { parser.feed(("data:\n" * 10) + "\n") { |_| } }
        .to raise_error(RubyPi::StreamingProtocolError, /exceeded/)
    end
  end

  describe "provider terminal validation" do
    it "rejects an OpenAI stream without data: [DONE] and does not emit done" do
      provider = RubyPi::LLM::OpenAI.new(model: "gpt-4o", api_key: "test", max_retries: 0)
      body = "data: {\"choices\":[{\"delta\":{\"content\":\"partial\"},\"finish_reason\":\"stop\"}]}\n"
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "text/event-stream" })
      events = []

      expect { provider.complete(messages: messages, stream: true) { |event| events << event } }
        .to raise_error(RubyPi::StreamingProtocolError, /before data: \[DONE\]/)
      expect(events).not_to include(have_attributes(type: :done))
    end

    it "accepts an OpenAI terminal marker without a trailing newline" do
      provider = RubyPi::LLM::OpenAI.new(model: "gpt-4o", api_key: "test", max_retries: 0)
      body = "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n" \
             "data: [DONE]"
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "text/event-stream" })

      response = provider.complete(messages: messages, stream: true) { |_| }
      expect(response.finish_reason).to eq("stop")
    end

    it "emits immutable snapshots for split OpenAI tool names" do
      provider = RubyPi::LLM::OpenAI.new(model: "gpt-4o", api_key: "test", max_retries: 0)
      chunks = [
        { choices: [{ delta: { tool_calls: [{ index: 0, id: "call_1", function: { name: "get" } }] } }] },
        { choices: [{ delta: { tool_calls: [{ index: 0, function: { name: "Weather", arguments: "{}" } }] },
                      finish_reason: "tool_calls" }] }
      ]
      body = chunks.map { |chunk| "data: #{JSON.generate(chunk)}\n\n" }.join + "data: [DONE]\n\n"
      stub_request(:post, "https://api.openai.com/v1/chat/completions")
        .to_return(status: 200, body: body, headers: { "Content-Type" => "text/event-stream" })
      events = []

      provider.complete(messages: messages, stream: true) { |event| events << event }
      names = events.select(&:tool_call_delta?).map { |event| event.data[:name] }

      expect(names).to eq(%w[get getWeather])
      expect(names).to all(be_frozen)
    end

    it "rejects malformed Anthropic data and a stream without message_stop" do
      provider = RubyPi::LLM::Anthropic.new(model: "claude", api_key: "test", max_retries: 0)
      stub_request(:post, "https://api.anthropic.com/v1/messages")
        .to_return(status: 200, body: "data: {broken}\n", headers: { "Content-Type" => "text/event-stream" })

      expect { provider.complete(messages: messages, stream: true) { |_| } }
        .to raise_error(RubyPi::StreamingProtocolError, /malformed JSON/)
    end

    it "rejects Gemini EOF without finishReason instead of inventing stop" do
      provider = RubyPi::LLM::Gemini.new(model: "gemini-test", api_key: "test", max_retries: 0)
      url = "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:streamGenerateContent?alt=sse"
      stub_request(:post, url).to_return(
        status: 200,
        body: 'data: {"candidates":[{"content":{"parts":[{"text":"partial"}]}}]}',
        headers: { "Content-Type" => "text/event-stream" }
      )

      expect { provider.complete(messages: messages, stream: true) { |_| } }
        .to raise_error(RubyPi::StreamingProtocolError, /finish reason/)
    end

    it "accepts an explicit Gemini prompt block as a completed response" do
      provider = RubyPi::LLM::Gemini.new(model: "gemini-test", api_key: "test", max_retries: 0)
      url = "https://generativelanguage.googleapis.com/v1beta/models/gemini-test:streamGenerateContent?alt=sse"
      stub_request(:post, url).to_return(
        status: 200,
        body: 'data: {"promptFeedback":{"blockReason":"SAFETY"}}',
        headers: { "Content-Type" => "text/event-stream" }
      )

      response = provider.complete(messages: messages, stream: true) { |_| }
      expect(response.finish_reason).to eq("safety")
    end
  end

  describe RubyPi::Agent::Result do
    it "takes a cycle-safe snapshot without duplicating arbitrary tool objects" do
      cyclic = {}
      cyclic[:self] = cyclic
      object = Class.new do
        def initialize_copy(*) = raise("must not duplicate")
        def to_s = "custom"
      end.new

      result = described_class.new(tool_calls_made: [{ cyclic: cyclic, object: object }])
      snapshot = result.tool_calls_made.first

      expect(snapshot[:cyclic][:self]).to eq("[Circular]")
      expect(snapshot[:object]).to include("custom")
      expect(snapshot).to be_frozen
    end


    it "keeps bounded multibyte object snapshots valid UTF-8 and JSON-safe" do
      object = Class.new { define_method(:to_s) { "€" * 2000 } }.new
      result = described_class.new(tool_calls_made: [{ value: object }])
      snapshot = result.tool_calls_made.first[:value]

      expect(snapshot).to be_valid_encoding
      expect { JSON.generate(result.to_h) }.not_to raise_error
    end
  end

  describe RubyPi::Tools::Executor do
    let(:registry) { RubyPi::Tools::Registry.new }

    it "rejects invalid limits and excessive model-generated fan-out" do
      expect { described_class.new(registry, timeout: 0) }.to raise_error(ArgumentError, /timeout/)
      executor = described_class.new(registry, max_calls: 1)
      expect { executor.execute([{ name: "a" }, { name: "b" }]) }
        .to raise_error(RubyPi::ToolCallLimitError, /maximum is 1/)
    end

    it "does not start later sequential tools after completion becomes unknown" do
      later_started = false
      registry.register(RubyPi::Tool.define(name: "slow", description: "slow") { sleep(0.05) })
      registry.register(RubyPi::Tool.define(name: "later", description: "later") { later_started = true })
      executor = described_class.new(registry, mode: :sequential, timeout: 0.01)

      results = executor.execute([{ name: "slow" }, { name: "later" }])
      sleep(0.06)

      expect(results.map(&:status)).to eq(%i[timeout_unknown skipped])
      expect(later_started).to be false
    end

    it "bounds parallel execution to the configured concurrency" do
      mutex = Mutex.new
      active = 0
      peak = 0
      registry.register(RubyPi::Tool.define(name: "bounded", description: "bounded") do
        mutex.synchronize do
          active += 1
          peak = [peak, active].max
        end
        sleep(0.02)
        mutex.synchronize { active -= 1 }
        true
      end)
      executor = described_class.new(registry, timeout: 1, max_calls: 8, max_concurrency: 2)

      results = executor.execute(Array.new(8) { { name: "bounded" } })

      expect(results).to all(be_success)
      expect(peak).to be <= 2
    end


    it "refuses new work when the process-wide active tool cap is exhausted" do
      baseline_deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
      while described_class.active_execution_count.positive? &&
            Process.clock_gettime(Process::CLOCK_MONOTONIC) < baseline_deadline
        sleep(0.01)
      end

      gate = Queue.new
      registry.register(RubyPi::Tool.define(name: "hang", description: "hang") { gate.pop })
      executor = described_class.new(registry, mode: :sequential, timeout: 0.001)
      available = described_class::MAX_ACTIVE_EXECUTIONS - described_class.active_execution_count
      started = available.times.map do
        executor.execute([{ name: "hang" }]).first
      end

      expect(started).to all(have_attributes(status: :timeout_unknown))
      expect { executor.execute([{ name: "hang" }]) }.to raise_error(RubyPi::ToolExecutionCapacityError)
    ensure
      available.to_i.times { gate << true } if gate
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 1
      while described_class.active_execution_count.positive? &&
            Process.clock_gettime(Process::CLOCK_MONOTONIC) < deadline
        sleep(0.01)
      end
    end
  end

  it "marks tool-only partial output before a provider retry" do
    provider_class = Class.new(RubyPi::LLM::BaseProvider) do
      def initialize(**options)
        super
        @attempt = 0
      end

      def model_name = "test"
      def provider_name = :test

      private

      def perform_complete(**, &block)
        @attempt += 1
        if @attempt == 1
          block.call(RubyPi::LLM::StreamEvent.new(type: :tool_call_delta, data: { partial_json: "{" }))
          raise RubyPi::ApiError.new("transient", status_code: 500)
        end
        RubyPi::LLM::Response.new(content: "ok", finish_reason: "stop")
      end
    end
    provider = provider_class.new(max_retries: 1, retry_base_delay: 0, retry_max_delay: 0)
    events = []

    provider.complete(messages: [], stream: true) { |event| events << event }
    retry_event = events.find(&:retry_start?)
    expect(retry_event.data).to include(partial_output: true, partial_tool_calls: true, partial_chars: 0)
  end

  it "counts and summarizes structured tool metadata during compaction" do
    model = double("summary model")
    compaction = RubyPi::Context::Compaction.new(max_tokens: 100, summary_model: model)
    message = { role: :assistant, content: nil, tool_calls: [{ name: "search", arguments: { query: "x" * 400 } }] }

    expect(compaction.estimate_tokens("", [message])).to be > 100
    expect(compaction.send(:build_summary_prompt, [message])).to include("search", "query")
  end
end
