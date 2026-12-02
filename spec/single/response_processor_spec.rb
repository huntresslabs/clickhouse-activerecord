# frozen_string_literal: true

RSpec.describe ActiveRecord::ConnectionAdapters::Clickhouse::Statement::ResponseProcessor do
  let(:format) { 'JSONCompactEachRowWithNamesAndTypes' }

  def process(body, code: '200')
    described_class.new(Struct.new(:code, :body).new(code, body), format, 'DESCRIBE TABLE `events`').process
  end

  context 'when ClickHouse fails after it has started streaming a 200 response' do
    # ClickHouse cannot change the status once rows are on the wire, so it
    # writes the exception as the last row of the result instead.
    it 'raises instead of returning the exception as a data row' do
      body = <<~BODY
        ["name","type","default_type","default_expression"]
        ["String","String","String","String"]
        ["id","UInt64","",""]
        ["Code: 241. DB::Exception: (total) memory limit exceeded: would use 320.44 GiB. (MEMORY_LIMIT_EXCEEDED) (version 26.6.1.2455 (official build))"]
      BODY

      expect { process(body) }.to raise_error(ActiveRecord::ActiveRecordError, /MEMORY_LIMIT_EXCEEDED/)
    end

    it 'raises when the exception is written as plain text after the rows' do
      body = <<~BODY
        ["name","type","default_type","default_expression"]
        ["String","String","String","String"]
        ["id","UInt64","",""]
        Code: 394. DB::Exception: Query was cancelled. (QUERY_WAS_CANCELLED) (version 26.6.1.2455 (official build))
      BODY

      expect { process(body) }.to raise_error(ActiveRecord::ActiveRecordError, /QUERY_WAS_CANCELLED/)
    end
  end

  it 'returns rows from a single-column result whose value looks like an exception' do
    body = <<~BODY
      ["exception"]
      ["String"]
      ["Code: 241. DB::Exception: memory limit exceeded. (MEMORY_LIMIT_EXCEEDED)"]
    BODY

    expect(process(body)['data']).to eq([['Code: 241. DB::Exception: memory limit exceeded. (MEMORY_LIMIT_EXCEEDED)']])
  end

  it 'returns rows whose values mention an exception' do
    body = <<~BODY
      ["id","message"]
      ["UInt64","String"]
      [1,"Code: 241. DB::Exception: memory limit exceeded. (MEMORY_LIMIT_EXCEEDED)"]
    BODY

    expect(process(body)['data']).to eq([[1, 'Code: 241. DB::Exception: memory limit exceeded. (MEMORY_LIMIT_EXCEEDED)']])
  end
end
