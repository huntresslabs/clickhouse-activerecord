# frozen_string_literal: true

# ClickHouse answers 200 and streams rows before a query finishes. These queries fail after enough rows that the server
# has already flushed part of the body, so the exception can only arrive inside the body (or as a cut connection).
RSpec.describe 'Exceptions raised after ClickHouse starts streaming the response' do
  let(:connection) { ActiveRecord::Base.connection }

  def failing_query(columns)
    "SELECT #{columns} FROM numbers(40000) WHERE throwIf(number = 30000, 'boom') = 0 SETTINGS max_block_size = 1000"
  end

  def with_exception_in_output_format(value, &)
    connection.with_settings(http_write_exception_in_output_format: value, &)
  end

  context 'when the server writes the exception into the output format' do
    it 'raises instead of returning the exception as a row of a multi-column result' do
      expect {
        with_exception_in_output_format(1) { connection.select_all(failing_query('number, randomPrintableASCII(300) AS pad')) }
      }.to raise_error(ActiveRecord::ActiveRecordError, include('FUNCTION_THROW_IF_VALUE_IS_NON_ZERO'))
    end

    it 'raises instead of returning the exception as the last row of a one-column, non-string result' do
      expect {
        with_exception_in_output_format(1) { connection.select_all(failing_query('number * 1000000000 AS n')) }
      }.to raise_error(ActiveRecord::ActiveRecordError, include('FUNCTION_THROW_IF_VALUE_IS_NON_ZERO'))
    end

    it 'raises instead of returning the "exception" key of a JSONCompact body' do
      expect {
        with_exception_in_output_format(1) do
          connection.execute(failing_query('number, randomPrintableASCII(300) AS pad'), format: 'JSONCompact')
        end
      }.to raise_error(ActiveRecord::ActiveRecordError, include('FUNCTION_THROW_IF_VALUE_IS_NON_ZERO'))
    end
  end

  context 'when the server does not write the exception into the output format' do
    # Older servers append the exception as text and end the response normally. Newer ones cut the connection, which
    # `execute` passes on as the EOFError Net::HTTP raises.
    let(:failed) { a_kind_of(ActiveRecord::ActiveRecordError).or(a_kind_of(EOFError)) }

    it 'raises for JSONCompactEachRowWithNamesAndTypes' do
      expect {
        with_exception_in_output_format(0) { connection.select_all(failing_query('number, randomPrintableASCII(300) AS pad')) }
      }.to raise_error(failed)
    end

    it 'raises for JSONCompact' do
      expect {
        with_exception_in_output_format(0) do
          connection.execute(failing_query('number, randomPrintableASCII(300) AS pad'), format: 'JSONCompact')
        end
      }.to raise_error(failed)
    end
  end

  it 'returns a one-column string result whose last value is an exception message' do
    message = "Code: 241. DB::Exception: memory limit exceeded. (MEMORY_LIMIT_EXCEEDED) (version 24.9.3.128 (official build))"

    result = connection.select_all("SELECT arrayJoin(['first', #{connection.quote(message)}]) AS exception")

    expect(result.rows).to eq([['first'], [message]])
  end

  describe 'connection settings' do
    let(:config) { ActiveRecord::Base.connection_db_config.configuration_hash }

    after { ActiveRecord::Base.establish_connection(:default) }

    def setting_value(name)
      ActiveRecord::Base.connection.select_value("SELECT getSetting('#{name}')")
    end

    it 'sends the configured settings with every request, under per-query settings' do
      ActiveRecord::Base.establish_connection(config.merge(settings: { http_write_exception_in_output_format: 0 }))

      expect(setting_value('http_write_exception_in_output_format')).to be(false)
      ActiveRecord::Base.connection.with_settings(http_write_exception_in_output_format: 1) do
        expect(setting_value('http_write_exception_in_output_format')).to be(true)
      end
    end
  end
end
