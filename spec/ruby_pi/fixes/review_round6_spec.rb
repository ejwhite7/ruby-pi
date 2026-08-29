# frozen_string_literal: true

# spec/ruby_pi/fixes/review_round6_spec.rb
#
# Regression specs for adversarial review round 6:
#
# 1. BaseProvider honors a server-provided Retry-After on 429 instead of
#    always using local exponential backoff.
# 2. Parallel executor timeout/rejection Results carry the real tool name
#    (previously hardcoded "unknown").
# 3. Tool blocks declared with keyword parameters work (previously every
#    call raised "missing keyword").
# 4. Tool names are validated against provider constraints at definition time.
# 5. The :compaction event emitter is wired by the Loop, so subscribers
#    actually receive the documented event.
# 6. The :fallback_start payload reports how much primary text was already
#    yielded (partial_output / partial_chars).
# 7. Configuration rejects negative numeric settings at assignment time.
# 8. Streaming text deltas are valid UTF-8 even though chunks arrive as
#    binary, and the SSE buffer survives multi-byte characters.
# 9. Every lib file referencing JSON requires "json" itself (composability).

require "spec_helper"

RSpec.describe "Review round 6 fixes" do
  describe "1. Retry-After is honored on 429" do
    let(:provider) { RubyPi::LLM::Anthropic.new(model: "claude-test") }

    it "uses the server's Retry-After as the retry delay" do
      error = RubyPi::RateLimitError.new("rate limited", retry_after: 7.5)
      expect(provider.send(:retry_delay_for, error, 1)).to eq(7.5)
    end

    it "caps a pathological Retry-After at the ceiling" do
      error = RubyPi::RateLimitError.new("rate limited", retry_after: 86_400.0)
      expect(provider.send(:retry_delay_for, error, 1))
        .to eq(RubyPi::LLM::BaseProvider::RETRY_AFTER_CEILING)
    end

    it "falls back to exponential backoff when Retry-After is absent" do
      error = RubyPi::RateLimitError.new("rate limited", retry_after: nil)
      delay = provider.send(:retry_delay_for, error, 1)
      # backoff = base * 2^0 + jitter, capped at retry_max_delay
      expect(delay).to be_between(0, RubyPi.configuration.retry_max_delay)
    end

    it "parses a future HTTP-date Retry-After value" do
      future = Time.now + 30
      delay = provider.send(:parse_retry_after, future.httpdate)
      expect(delay).to be_between(28.0, 30.0)
    end

    it "falls back to backoff for invalid or expired Retry-After values" do
      expect(provider.send(:parse_retry_after, "not-a-date")).to be_nil
      expect(provider.send(:parse_retry_after, (Time.now - 30).httpdate)).to be_nil

      error = RubyPi::RateLimitError.new("rate limited", retry_after: nil)
      expect(provider).to receive(:calculate_backoff).with(2).and_return(0.01)
      expect(provider.send(:retry_delay_for, error, 2)).to eq(0.01)
    end

    it "uses backoff (not Retry-After) for non-rate-limit errors" do
      error = RubyPi::ApiError.new("boom", status_code: 500)
      expect(provider).to receive(:calculate_backoff).with(1).and_return(0.01)
      expect(provider.send(:retry_delay_for, error, 1)).to eq(0.01)
    end

    it "sleeps for the Retry-After duration when retrying a real 429" do
      stub_request(:post, "https://api.anthropic.com/v1/messages")
        .to_return(
          { status: 429, headers: { "Retry-After" => "0.02" }, body: "rate limited" },
          {
            status: 200,
            headers: { "Content-Type" => "application/json" },
            body: JSON.generate(
              id: "msg_1", type: "message", role: "assistant",
              content: [{ type: "text", text: "ok" }],
              stop_reason: "end_turn",
              usage: { input_tokens: 1, output_tokens: 1 }
            )
          }
        )

      expect(provider).to receive(:sleep).with(0.02)
      response = provider.complete(messages: [{ role: :user, content: "hi" }])
      expect(response.content).to eq("ok")
    end
  end

  describe "2. Parallel executor failure Results carry the tool name" do
    let(:registry) { RubyPi::Tools::Registry.new }

    it "reports the real tool name when a parallel tool times out" do
      registry.register(
        RubyPi::Tool.define(name: "slow_tool", description: "sleeps") { |_args| sleep(0.2) }
      )
      registry.register(
        RubyPi::Tool.define(name: "fast_tool", description: "returns") { |_args| "done" }
      )

      executor = RubyPi::Tools::Executor.new(registry, mode: :parallel, timeout: 0.05)
      results = executor.execute([
                                   { name: "slow_tool", arguments: {} },
                                   { name: "fast_tool", arguments: {} }
                                 ])

      timed_out = results[0]
      expect(timed_out.success?).to be(false)
      expect(timed_out.name).to eq("slow_tool")
      expect(timed_out.error).to include("slow_tool")
      expect(timed_out.error).to include("timed out")

      expect(results[1].name).to eq("fast_tool")
      expect(results[1].success?).to be(true)
    end
  end

  describe "3. Keyword-parameter tool blocks" do
    it "splats arguments to a block with required keywords" do
      tool = RubyPi::Tool.define(name: "kw_tool", description: "kw") do |content:|
        content.upcase
      end
      expect(tool.call(content: "hi")).to eq("HI")
    end

    it "splats arguments to a block with optional keywords and **rest" do
      tool = RubyPi::Tool.define(name: "kw_rest", description: "kw") do |content:, platform: "x", **rest|
        [content, platform, rest]
      end
      expect(tool.call(content: "a", extra: 1)).to eq(["a", "x", { extra: 1 }])
    end

    it "still passes a single positional Hash to positional-style blocks" do
      tool = RubyPi::Tool.define(name: "pos_tool", description: "pos") do |args|
        args[:content]
      end
      expect(tool.call(content: "hello")).to eq("hello")
    end
  end

  describe "4. Tool name validation" do
    it "rejects names with characters providers refuse" do
      ["send.email", "create post!", "a b", "tool/x"].each do |bad|
        expect do
          RubyPi::Tool.define(name: bad, description: "d") { |a| a }
        end.to raise_error(ArgumentError, /invalid/)
      end
    end

    it "rejects names longer than 64 characters" do
      expect do
        RubyPi::Tool.define(name: "a" * 65, description: "d") { |a| a }
      end.to raise_error(ArgumentError, /invalid/)
    end

    it "accepts provider-safe names" do
      %w[send_email tool-1 Get_Analytics2].each do |good|
        expect do
          RubyPi::Tool.define(name: good, description: "d") { |a| a }
        end.not_to raise_error
      end
    end
  end

  describe "5. :compaction event emitter wiring" do
    let(:model) { double("model") }
    let(:emitter) { Class.new { include RubyPi::Agent::EventEmitter }.new }
    let(:state) do
      RubyPi::Agent::State.new(system_prompt: "test", model: model)
    end

    it "wires the loop's emitter into the compaction strategy" do
      compaction = RubyPi::Context::Compaction.new(summary_model: model)
      expect(compaction.emitter).to be_nil

      RubyPi::Agent::Loop.new(state: state, emitter: emitter, compaction: compaction)
      expect(compaction.emitter).to be(emitter)
    end

    it "does not overwrite an explicitly assigned emitter" do
      compaction = RubyPi::Context::Compaction.new(summary_model: model)
      custom = double("custom emitter")
      compaction.emitter = custom

      RubyPi::Agent::Loop.new(state: state, emitter: emitter, compaction: compaction)
      expect(compaction.emitter).to be(custom)
    end
  end

  describe "6. :fallback_start reports partial output" do
    let(:primary) { double("primary", provider_name: :primary, model_name: "p") }
    let(:backup) { double("backup", provider_name: :backup, model_name: "b") }
    let(:provider) { RubyPi::LLM::Fallback.new(primary: primary, fallback: backup) }
    let(:fallback_response) do
      RubyPi::LLM::Response.new(content: "ok", tool_calls: [], usage: {}, finish_reason: "stop")
    end

    before do
      allow(backup).to receive(:complete) do |**_args, &block|
        block.call(RubyPi::LLM::StreamEvent.new(type: :text_delta, data: "ok"))
        fallback_response
      end
    end

    it "counts the characters already yielded by the failed primary" do
      allow(primary).to receive(:complete) do |**_args, &block|
        block.call(RubyPi::LLM::StreamEvent.new(type: :text_delta, data: "The answer "))
        block.call(RubyPi::LLM::StreamEvent.new(type: :text_delta, data: "is"))
        raise RubyPi::ApiError.new("primary died mid-stream", status_code: 500)
      end

      events = []
      provider.complete(messages: [], tools: [], stream: true) { |e| events << e }

      start = events.find { |e| e.type == :fallback_start }
      expect(start.data[:partial_output]).to be(true)
      expect(start.data[:partial_chars]).to eq("The answer is".length)
    end

    it "reports no partial output when the primary failed before yielding text" do
      allow(primary).to receive(:complete).and_raise(
        RubyPi::ApiError.new("immediate failure", status_code: 500)
      )

      events = []
      provider.complete(messages: [], tools: [], stream: true) { |e| events << e }

      start = events.find { |e| e.type == :fallback_start }
      expect(start.data[:partial_output]).to be(false)
      expect(start.data[:partial_chars]).to eq(0)
    end
  end

  describe "7. Configuration validates numeric settings" do
    let(:config) { RubyPi::Configuration.new }

    it "rejects negative values" do
      expect { config.max_retries = -1 }.to raise_error(ArgumentError, /max_retries/)
      expect { config.retry_base_delay = -0.5 }.to raise_error(ArgumentError, /retry_base_delay/)
      expect { config.retry_max_delay = -1 }.to raise_error(ArgumentError, /retry_max_delay/)
      expect { config.request_timeout = -10 }.to raise_error(ArgumentError, /request_timeout/)
      expect { config.open_timeout = -1 }.to raise_error(ArgumentError, /open_timeout/)
    end

    it "rejects non-numeric values" do
      expect { config.max_retries = "three" }.to raise_error(ArgumentError, /max_retries/)
    end

    it "accepts zero and positive values" do
      expect { config.max_retries = 0 }.not_to raise_error
      expect { config.retry_base_delay = 0.01 }.not_to raise_error
      expect(config.retry_base_delay).to eq(0.01)
    end
  end

  describe "8. Streaming UTF-8 safety" do
    let(:provider) { RubyPi::LLM::Anthropic.new(model: "claude-test") }
    let(:emoji_text) { "Hello 👋 wörld" }
    let(:sse_body) do
      [
        %(data: {"type":"message_start","message":{"usage":{"input_tokens":5}}}\n\n),
        %(data: {"type":"content_block_start","index":0,"content_block":{"type":"text"}}\n\n),
        %(data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":#{JSON.generate(emoji_text)}}}\n\n),
        %(data: {"type":"message_delta","delta":{"stop_reason":"end_turn"},"usage":{"output_tokens":3}}\n\n),
        %(data: {"type":"message_stop"}\n\n)
      ].join.b # deliver as binary, like a real socket
    end

    it "yields multi-byte text deltas as valid UTF-8" do
      stub_request(:post, "https://api.anthropic.com/v1/messages")
        .to_return(status: 200, headers: { "Content-Type" => "text/event-stream" }, body: sse_body)

      deltas = []
      response = provider.complete(messages: [{ role: :user, content: "hi" }], stream: true) do |event|
        deltas << event.data if event.text_delta?
      end

      text = deltas.join
      expect(text).to eq(emoji_text)
      expect(text.encoding).to eq(Encoding::UTF_8)
      expect(text.valid_encoding?).to be(true)
      expect(response.content).to eq(emoji_text)
    end
  end

  describe "9. JSON is required where it is used" do
    it "every lib file that references JSON requires json itself" do
      lib_root = File.expand_path("../../../lib", __dir__)
      offenders = Dir[File.join(lib_root, "**", "*.rb")].select do |file|
        src = File.read(file)
        src.match?(/\bJSON\.(parse|generate)/) && !src.match?(/^require "json"$/)
      end
      expect(offenders).to be_empty,
                           "files use JSON without requiring it: #{offenders.inspect}"
    end
  end
end
