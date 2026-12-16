# frozen_string_literal: true

require 'tempfile'

module ActiveRecord
  module ConnectionAdapters
    module Clickhouse
      class Statement
        class ResponseProcessor

          DB_EXCEPTION_REGEXP = /\ACode:\s+\d+\.\s+DB::Exception:/.freeze

          # ClickHouse answers 200 and streams rows before a query finishes, so a query that fails after that writes its
          # exception into the body instead of the status. Depending on the server version and
          # `http_write_exception_in_output_format`, the body then ends in:
          #   - plain `Code: N. DB::Exception: ...` text after the last row,
          #   - an `"exception"` key (JSONCompact), or
          #   - one extra row holding only the message (JSONCompactEachRowWithNamesAndTypes).
          # Newer servers with the setting off cut the connection instead, which Net::HTTP raises as EOFError.
          # Returning any of these as data hands the caller a short result, or a record whose columns are all nil.
          MID_STREAM_EXCEPTION_REGEXP = /Code:\s+\d+\.\s+DB::Exception:/.freeze

          # @param [Net::HTTPResponse] raw_response
          # @param [String, nil] format
          # @param [String] sql
          def initialize(raw_response, format, sql)
            @raw_response = raw_response
            @format = format
            @sql = sql
          end

          # @return [String, Hash, Array, nil]
          def process
            @body = @raw_response.body
            if success?
              process_successful_response
            else
              raise_database_error!
            end
          rescue JSON::ParserError
            @body
          end

          # @return [Tempfile]
          def streaming_process
            file = Tempfile.new('clickhouse-activerecord', binmode: true)
            if success?
              @raw_response.read_body do |chunk|
                file.write(chunk)
              end
              file.rewind
              file
            else
              @body = @raw_response.body
              raise_database_error!
            end
          end

          private

          def success?
            @raw_response.code.to_i == 200
          end

          # @return [String, Hash, Array]
          def process_successful_response
            raise_generic!(@sql) if @body.include?('DB::Exception') && @body.match?(DB_EXCEPTION_REGEXP)

            format_body_response
          end

          def raise_generic!(sql = nil)
            raise ActiveRecord::ActiveRecordError, "Response code: #{@raw_response.code}:\n#{@body}#{"\nQuery: #{sql}" if sql}"
          end

          def format_body_response
            return @body if @body.blank?

            case @format
            when 'JSONCompact'
              format_from_json_compact(@body)
            when 'JSONCompactEachRowWithNamesAndTypes'
              format_from_json_compact_each_row_with_names_and_types(@body)
            else
              @body
            end
          rescue JSON::ParserError
            exception_at = @body.rindex(MID_STREAM_EXCEPTION_REGEXP)
            raise_mid_stream_exception!(@body[exception_at..]) if exception_at
            @body
          end

          def format_from_json_compact(body)
            data = parse_json_payload(body)
            raise_mid_stream_exception!(data['exception']) if data.is_a?(Hash) && data['exception']

            data
          end

          def format_from_json_compact_each_row_with_names_and_types(body)
            rows = body.each_line.map { |row| parse_json_payload(row) }
            names, types, *data = rows
            verify_rows!(names, types, data)

            meta = names.zip(types).map do |name, type|
              {
                'name' => name,
                'type' => type
              }
            end

            {
              'meta' => meta,
              'data' => data
            }
          end

          # The exception row has one element, so it only differs in width from a multi-column result. In a one-column
          # result it is recognised by the message in the last row, unless the column is a string: a String column can
          # hold that text as data (`SELECT exception FROM system.query_log`). For those, send
          # `http_write_exception_in_output_format: 0` through the connection's `settings`.
          def verify_rows!(names, types, data)
            last_row = data.last
            if last_row.is_a?(Array) && last_row.size == 1 && last_row.first.is_a?(String) &&
               last_row.first.match?(DB_EXCEPTION_REGEXP) && !types.first.to_s.match?(/String/)
              raise_mid_stream_exception!(last_row.first)
            end

            width = Array(names).size
            data.each_with_index do |row, index|
              next if row.is_a?(Array) && row.size == width

              raise_mid_stream_exception!("row #{index} does not match the #{width} result columns: #{row.inspect[0, 500]}")
            end
          end

          def raise_mid_stream_exception!(message)
            raise ActiveRecord::ActiveRecordError,
                  "ClickHouse failed after it started sending the response: #{message.to_s.strip}" \
                  "#{"\nQuery: #{@sql}" if @sql}"
          end

          def parse_json_payload(payload)
            JSON.parse(payload, decimal_class: BigDecimal)
          end

          def raise_database_error!
            case @body
            when /DB::Exception:.*\(UNKNOWN_DATABASE\)/
              raise ActiveRecord::NoDatabaseError
            when /DB::Exception:.*\(DATABASE_ALREADY_EXISTS\)/
              raise ActiveRecord::DatabaseAlreadyExists
            else
              raise_generic!
            end
          end

        end
      end
    end
  end
end
