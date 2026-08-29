# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Review round 7 fixes" do
  let(:provider_class) do
    Class.new(RubyPi::LLM::BaseProvider) do
      attr_reader :calls

      def initialize(outcomes:, **options)
        super(**options)
        @outcomes = outcomes
        @calls = 0
      end

      def model_name = "test-model"
      def provider_name = :test

      private

      def perform_complete(messages:, tools:, stream:, &block)
        @calls += 1
        outcome = @outcomes.fetch(@calls - 1)
        outcome.call(block)
      end
    end
  end

  it "signals consumers to discard partial streaming output before a retry" do
    response = RubyPi::LLM::Response.new(content: "complete", finish_reason: "stop")
    provider = provider_class.new(
      outcomes: [
        ->(stream) do
          stream.call(RubyPi::LLM::StreamEvent.new(type: :text_delta, data: "partial"))
          raise RubyPi::ApiError.new("transient", status_code: 500)
        end,
        ->(stream) do
          stream.call(RubyPi::LLM::StreamEvent.new(type: :text_delta, data: "complete"))
          response
        end
      ],
      max_retries: 1,
      retry_base_delay: 0,
      retry_max_delay: 0
    )

    events = []
    actual = provider.complete(messages: [], stream: true) { |event| events << event }

    expect(actual).to be(response)
    expect(events.map(&:type)).to eq(%i[text_delta retry_start text_delta])
    expect(events[1].data).to include(attempt: 2, partial_output: true, partial_chars: 7)
  end

  it "does not retry deterministic client errors" do
    provider = provider_class.new(
      outcomes: [->(_stream) { raise RubyPi::ApiError.new("bad request", status_code: 400) }],
      max_retries: 3,
      retry_base_delay: 0,
      retry_max_delay: 0
    )

    expect { provider.complete(messages: []) }.to raise_error(RubyPi::ApiError)
    expect(provider.calls).to eq(1)
  end

  it "wraps malformed successful JSON as a retryable typed error" do
    provider = provider_class.new(outcomes: [], max_retries: 0)

    expect { provider.send(:parse_json_response, "{truncated") }
      .to raise_error(RubyPi::ApiError, /malformed JSON/)
  end

  it "rejects invalid constructor-level retry overrides" do
    expect { provider_class.new(outcomes: [], max_retries: Float::INFINITY) }
      .to raise_error(ArgumentError, /max_retries/)
    expect { provider_class.new(outcomes: [], retry_base_delay: Float::NAN) }
      .to raise_error(ArgumentError, /retry_base_delay/)
  end
end
