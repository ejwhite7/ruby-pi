# frozen_string_literal: true

# spec/ruby_pi/context/compaction_spec.rb
#
# Tests for RubyPi::Context::Compaction — verifies token estimation,
# compaction triggering, preserve_last_n behavior, and summary injection.

require_relative "../../../lib/ruby_pi/llm/response"
require_relative "../../../lib/ruby_pi/agent/events"
require_relative "../../../lib/ruby_pi/context/compaction"

RSpec.describe RubyPi::Context::Compaction do
  let(:summary_model) { double("summary_model") }
  let(:compaction) do
    described_class.new(
      max_tokens: 100,
      summary_model: summary_model,
      preserve_last_n: 2
    )
  end

  describe "#initialize" do
    it "sets max_tokens" do
      expect(compaction.max_tokens).to eq(100)
    end

    it "sets summary_model" do
      expect(compaction.summary_model).to eq(summary_model)
    end

    it "sets preserve_last_n" do
      expect(compaction.preserve_last_n).to eq(2)
    end

    it "defaults max_tokens to 8000" do
      c = described_class.new(summary_model: summary_model)
      expect(c.max_tokens).to eq(8000)
    end

    it "defaults preserve_last_n to 4" do
      c = described_class.new(summary_model: summary_model)
      expect(c.preserve_last_n).to eq(4)
    end
  end

  describe "#estimate_tokens" do
    it "estimates tokens based on character count" do
      messages = [{ role: :user, content: "Hello world" }] # 11 chars + 40 overhead
      system_prompt = "Be helpful" # 10 chars
      # Total chars: 10 + 11 + 40 = 61, divided by 4 = 15.25, ceil = 16
      result = compaction.estimate_tokens(system_prompt, messages)
      expect(result).to eq(16)
    end

    it "handles empty messages" do
      result = compaction.estimate_tokens("System", [])
      expect(result).to eq(2) # 6 chars / 4 = 1.5, ceil = 2
    end

    it "handles nil content gracefully" do
      messages = [{ role: :tool, content: nil }]
      result = compaction.estimate_tokens("", messages)
      expect(result).to eq(10) # 0 + 0 + 40 = 40 / 4 = 10
    end

    it "accounts for per-message overhead" do
      messages = (1..5).map { |i| { role: :user, content: "msg" } }
      # system: 0, each message: 3 + 40 = 43 chars each, 5 messages = 215, / 4 = 53.75 => 54
      result = compaction.estimate_tokens("", messages)
      expect(result).to eq(54)
    end
  end

  describe "JSON-loaded string-keyed histories" do
    it "counts content and preserves role/content when compacting" do
      string_messages = [
        { "role" => "user", "content" => "old question " * 20 },
        { "role" => "assistant", "content" => "old answer " * 20 },
        { "role" => "user", "content" => "latest question" }
      ]
      allow(summary_model).to receive(:complete).and_return(
        RubyPi::LLM::Response.new(content: "Summary", finish_reason: "stop")
      )

      compacted = described_class.new(
        max_tokens: 10,
        summary_model: summary_model,
        preserve_last_n: 1
      ).compact(string_messages, "system")

      expect(compacted.size).to eq(1)
      expect(compacted.first["role"]).to eq("user")
      expect(compacted.first["content"]).to include("[Conversation Summary]")
      expect(compacted.first["content"]).to include("latest question")

      expect(summary_model).to have_received(:complete).once
    end
  end

  describe "#compact" do
    let(:system_prompt) { "Be helpful" }

    context "when under the token threshold" do
      let(:messages) do
        [{ role: :user, content: "Hi" }] # Very short — well under 100 tokens
      end

      it "returns nil (no compaction needed)" do
        result = compaction.compact(messages, system_prompt)
        expect(result).to be_nil
      end
    end

    context "when over the token threshold" do
      let(:long_content) { "x" * 200 } # 200 chars = ~50 tokens per message
      let(:messages) do
        [
          { role: :user, content: long_content },
          { role: :assistant, content: long_content },
          { role: :user, content: long_content },
          { role: :assistant, content: "Final response" }
        ]
      end

      before do
        allow(summary_model).to receive(:complete).and_return(
          RubyPi::LLM::Response.new(
            content: "Summary of earlier conversation.",
            tool_calls: [],
            usage: {},
            finish_reason: "stop"
          )
        )
      end

      it "returns a compacted message array" do
        result = compaction.compact(messages, system_prompt)
        expect(result).to be_an(Array)
        expect(result).not_to be_nil
      end

      it "preserves the last N messages" do
        result = compaction.compact(messages, system_prompt)
        # preserve_last_n is 2, so the last 2 messages' content is retained.
        # Here the first preserved message is a :user message, so the summary
        # is merged into it (to keep a single leading :user message) rather
        # than prepended separately — its content gains the summary but still
        # carries the original preserved text.
        preserved = result.last(2)
        expect(preserved[0][:content]).to include(long_content)
        expect(preserved[1][:content]).to eq("Final response")
      end

      it "prepends a summary as a :user message valid as the first Anthropic message" do
        result = compaction.compact(messages, system_prompt)
        summary_msg = result.first
        # The summary must use role :user, NOT :system or :assistant:
        # 1. :system would overwrite the real system prompt on Anthropic
        #    (which promotes the last :system message to the top-level param).
        # 2. The first message in the conversation MUST be a :user message on
        #    Anthropic — a leading :assistant message is rejected with HTTP 400
        #    "first message must use the 'user' role".
        # When the first preserved message is itself :user (as in this fixture),
        # the summary is merged into it so there is exactly one leading :user
        # message — satisfying both the first-must-be-user and no-consecutive-
        # same-role constraints.
        expect(summary_msg[:role]).to eq(:user)
        expect(summary_msg[:content]).to include("Summary of earlier conversation.")
        expect(summary_msg[:content]).to include("[Conversation Summary]")
      end

      it "does not produce consecutive messages with the same role" do
        result = compaction.compact(messages, system_prompt)
        # Verify no two consecutive messages share the same role, which
        # Anthropic's API would reject.
        result.each_cons(2) do |a, b|
          expect(a[:role]).not_to eq(b[:role]),
            "Found consecutive #{a[:role]} messages: '#{a[:content][0..40]}...' and '#{b[:content][0..40]}...'"
        end
      end

      it "uses :user summary role when first preserved message is :assistant" do
        # When the preserved tail starts with :assistant, prepending an
        # :assistant summary would create consecutive assistant messages
        # (rejected by Anthropic). The summary role must therefore be :user.
        # Construct a fixture where preserve_last_n=2 yields [assistant, user].
        long = "x" * 200
        msgs = [
          { role: :user, content: long },
          { role: :assistant, content: long },        # first preserved
          { role: :user, content: long },
          { role: :assistant, content: long },
          { role: :assistant, content: "second-to-last" }, # preserved [0]
          { role: :user, content: "last" }                  # preserved [1]
        ]
        result = compaction.compact(msgs, system_prompt)
        expect(result.first[:role]).to eq(:user)
        result.each_cons(2) do |a, b|
          expect(a[:role]).not_to eq(b[:role])
        end
      end

      it "strips orphan tool messages from the head of preserved" do
        # If preserved starts with a :tool whose matching assistant tool_calls
        # is in droppable, sending that tool message would trigger Anthropic's
        # "tool_result without preceding tool_use" error. Compaction must
        # move the orphan tool message into droppable so it's summarized,
        # not sent. The resulting preserved should not begin with :tool.
        long = "x" * 200
        msgs = [
          { role: :user, content: long },
          { role: :assistant, content: long },
          { role: :user, content: long },
          { role: :assistant, content: long, tool_calls: [{ id: "t1", name: "x", arguments: {} }] },
          { role: :tool, content: "tool result", tool_call_id: "t1", name: "x" }, # would-be preserved [0]
          { role: :assistant, content: "ack" }                                    # preserved
        ]
        result = compaction.compact(msgs, system_prompt)

        # No orphan :tool at the head of the post-compaction history.
        expect(result.find { |m| m[:role] == :tool }).to be_nil

        # Last preserved message survives as-is.
        expect(result.last[:role]).to eq(:assistant)
        expect(result.last[:content]).to eq("ack")

        # Alternation invariant still holds.
        result.each_cons(2) do |a, b|
          expect(a[:role]).not_to eq(b[:role])
        end
      end

      it "pulls assistant-with-tool_calls back into preserved when preserved starts with its tool result" do
        # Mirror case of the orphan-strip: if the boundary cuts BETWEEN an
        # assistant tool_calls and its tool result(s), but the preserve_last_n
        # window happened to keep the tool result, the fix-up logic should
        # also handle assistant_with_tool_calls being the LAST droppable.
        # In this fixture the orphan-strip path runs first; we just assert
        # the final history has no orphaned tool messages.
        long = "x" * 200
        compaction = described_class.new(
          max_tokens: 100,
          summary_model: summary_model,
          preserve_last_n: 1
        )
        msgs = [
          { role: :user, content: long },
          { role: :assistant, content: long, tool_calls: [{ id: "t1", name: "x", arguments: {} }] },
          { role: :tool, content: "r", tool_call_id: "t1", name: "x" }
        ]
        result = compaction.compact(msgs, system_prompt)
        expect(result.find { |m| m[:role] == :tool }).to be_nil
      end

      it "has fewer messages than the original" do
        result = compaction.compact(messages, system_prompt)
        # 1 summary + 2 preserved = 3, vs original 4
        expect(result.size).to be < messages.size
      end

      it "calls the summary model to generate the summary" do
        compaction.compact(messages, system_prompt)
        expect(summary_model).to have_received(:complete).once
      end
    end

    context "when nothing can be dropped" do
      let(:messages) do
        [
          { role: :user, content: "x" * 400 },
          { role: :assistant, content: "x" * 400 }
        ]
      end

      it "returns nil when preserve_last_n equals message count" do
        # With preserve_last_n=2 and 2 messages, nothing can be dropped
        result = compaction.compact(messages, "test")
        # Even if over threshold, nothing droppable
        expect(result).to be_nil
      end
    end

    context "with an emitter attached" do
      let(:long_content) { "x" * 200 }
      let(:messages) do
        [
          { role: :user, content: long_content },
          { role: :assistant, content: long_content },
          { role: :user, content: long_content },
          { role: :assistant, content: "last" }
        ]
      end

      before do
        allow(summary_model).to receive(:complete).and_return(
          RubyPi::LLM::Response.new(content: "Summary", tool_calls: [], usage: {}, finish_reason: "stop")
        )
      end

      it "emits a :compaction event with dropped_count and summary" do
        emitter = Object.new
        emitter.extend(RubyPi::Agent::EventEmitter)
        compaction.emitter = emitter

        emitted = nil
        emitter.on(:compaction) { |d| emitted = d }

        compaction.compact(messages, "test")

        expect(emitted).not_to be_nil
        expect(emitted[:dropped_count]).to eq(2)
        expect(emitted[:summary]).to eq("Summary")
      end
    end

    context "does not poison the system prompt for Anthropic" do
      let(:long_content) { "x" * 200 }
      let(:messages) do
        [
          { role: :user, content: long_content },
          { role: :assistant, content: long_content },
          { role: :user, content: long_content },
          { role: :assistant, content: "Final response" }
        ]
      end

      before do
        allow(summary_model).to receive(:complete).and_return(
          RubyPi::LLM::Response.new(
            content: "Summary of conversation.",
            tool_calls: [],
            usage: {},
            finish_reason: "stop"
          )
        )
      end

      it "does not include any :system role messages in compacted output" do
        result = compaction.compact(messages, "Be helpful")
        system_messages = result.select { |m| m[:role] == :system }
        # The compacted output should contain zero :system messages; the real system
        # prompt is prepended separately by the Loop, not by compaction.
        expect(system_messages).to be_empty
      end

      it "ensures only one :system message when loop prepends the real prompt" do
        result = compaction.compact(messages, "Be helpful")
        # Simulate what Loop#build_llm_messages does: prepend the real system prompt
        full_messages = [{ role: :system, content: "Be helpful" }] + result
        system_messages = full_messages.select { |m| m[:role] == :system }
        expect(system_messages.size).to eq(1)
        expect(system_messages.first[:content]).to eq("Be helpful")
      end
    end
  end
end
