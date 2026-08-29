# frozen_string_literal: true

require "json"

module RubyPi
  module LLM
    # Incremental, bounded Server-Sent Events decoder.
    #
    # Faraday delivers arbitrary byte chunks, including chunks split inside a
    # UTF-8 character or line ending. This decoder keeps bytes in BINARY form
    # until a complete SSE event is available, then validates UTF-8 and yields
    # the joined value of its data fields.
    class SSEParser
      DEFAULT_MAX_EVENT_BYTES = 1_048_576

      def initialize(provider:, max_event_bytes: DEFAULT_MAX_EVENT_BYTES)
        @provider = provider
        @max_event_bytes = max_event_bytes
        @buffer = (+"").force_encoding(Encoding::BINARY)
        @data_lines = []
        @event_bytes = 0
      end

      def feed(chunk, &block)
        @buffer << chunk.to_s.b
        extract_lines(finishing: false, &block)
        enforce_size!(@buffer.bytesize + @event_bytes)
      end

      def finish(&block)
        extract_lines(finishing: true, &block)

        unless @buffer.empty?
          line = @buffer.slice!(0, @buffer.bytesize)
          process_line(line, &block)
        end

        dispatch(&block)
      end

      def parse_json(payload)
        JSON.parse(payload)
      rescue JSON::ParserError => e
        raise RubyPi::StreamingProtocolError.new(
          "#{@provider} stream contained malformed JSON: #{e.message}",
          status_code: nil
        )
      end

      private

      def extract_lines(finishing:, &block)
        loop do
          line_end = next_line_ending
          break unless line_end

          if @buffer.getbyte(line_end) == 13 && line_end == @buffer.bytesize - 1 && !finishing
            break
          end

          terminator_size = if @buffer.getbyte(line_end) == 13 && @buffer.getbyte(line_end + 1) == 10
                              2
                            else
                              1
                            end
          line = @buffer.slice!(0, line_end + terminator_size)
          line = line.byteslice(0, line.bytesize - terminator_size)
          process_line(line, &block)
        end
      end

      def next_line_ending
        cr = @buffer.index("\r")
        lf = @buffer.index("\n")
        [cr, lf].compact.min
      end

      def process_line(raw_line, &block)
        line = raw_line.dup.force_encoding(Encoding::UTF_8)
        unless line.valid_encoding?
          raise RubyPi::StreamingProtocolError.new(
            "#{@provider} stream contained invalid UTF-8",
            status_code: nil
          )
        end

        if line.empty?
          dispatch(&block)
          return
        end

        return if line.start_with?(":")

        field, separator, value = line.partition(":")
        return unless field == "data"

        value = "" unless separator == ":"
        value = value.byteslice(1..) if value.start_with?(" ")
        separator_bytes = @data_lines.empty? ? 0 : 1
        prospective_bytes = @event_bytes + separator_bytes + value.bytesize
        enforce_size!(prospective_bytes)
        @data_lines << value
        @event_bytes = prospective_bytes
      end

      def dispatch
        return if @data_lines.empty?

        payload = @data_lines.join("\n")
        @data_lines.clear
        @event_bytes = 0
        yield payload
      end

      def enforce_size!(bytes)
        return if bytes <= @max_event_bytes

        raise RubyPi::StreamingProtocolError.new(
          "#{@provider} stream event exceeded #{@max_event_bytes} bytes",
          status_code: nil
        )
      end
    end
  end
end
