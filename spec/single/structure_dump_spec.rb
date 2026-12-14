# frozen_string_literal: true

require 'spec_helper'
require 'tempfile'
require 'clickhouse-activerecord/tasks'

RSpec.describe 'Structure dump round-trip' do
  # Enough tables, with a view named among them, that an unstable sort would reorder them
  tables = (0..15).map { |i| format('sd_t%02d', i) }
  all_tables = ['sd_a_view', 'sd_buffer', 'sd_merge', *tables]

  let(:connection) { ActiveRecord::Base.connection }
  let(:tasks) { ClickhouseActiverecord::Tasks.new(ActiveRecord::Base.connection_db_config) }
  let(:file) { Tempfile.new(['structure', '.sql']) }

  def dump
    tasks.structure_dump(file.path)
    File.read(file.path)
  end

  def dumped_statement(name)
    dump.split(";\n\n").find { |statement| statement.match?(/\ACREATE (?:OR REPLACE )?(?:FUNCTION|TABLE|VIEW) #{name}\b/) }
  end

  before do
    connection.execute('CREATE FUNCTION IF NOT EXISTS sd_test_fn AS x -> x + 1')
    tables.each { |table| connection.execute("CREATE TABLE #{table} (`a` UInt8) ENGINE = MergeTree ORDER BY a") }
    connection.execute("CREATE TABLE sd_buffer (`a` UInt8) ENGINE = Buffer(currentDatabase(), 'sd_t00', 1, 10, 100, 10000, 1000000, 10000000, 100000000)")
    connection.execute("CREATE TABLE sd_merge (`a` UInt8) ENGINE = Merge(currentDatabase(), '^sd_t')")
    connection.execute('CREATE VIEW sd_a_view AS SELECT a FROM sd_t00')
  end

  after do
    all_tables.each { |table| connection.execute("DROP TABLE IF EXISTS #{table}") }
    connection.execute('DROP FUNCTION IF EXISTS sd_test_fn')
    file.close!
  end

  it 'loads back into a database whose server already has the functions, and dumps the same file' do
    first = dump
    all_tables.each { |table| connection.execute("DROP TABLE #{table}") }

    tasks.structure_load(file.path)

    expect(dump).to eq(first)
  end

  it 'writes functions as CREATE OR REPLACE' do
    expect(dumped_statement('sd_test_fn')).to eq('CREATE OR REPLACE FUNCTION sd_test_fn AS x -> (x + 1)')
  end

  it 'writes Buffer and Merge engines against currentDatabase()' do
    expect(dumped_statement('sd_buffer')).to eq(<<~SQL.chomp)
      CREATE TABLE sd_buffer
      (
          `a` UInt8
      )
      ENGINE = Buffer(currentDatabase(), 'sd_t00', 1, 10, 100, 10000, 1000000, 10000000, 100000000)
    SQL
    expect(dumped_statement('sd_merge')).to eq(<<~SQL.chomp)
      CREATE TABLE sd_merge
      (
          `a` UInt8
      )
      ENGINE = Merge(currentDatabase(), '^sd_t')
    SQL
  end

  it 'lists tables by name, then views' do
    names = dump.scan(/^CREATE (?:TABLE|VIEW) (sd_\w+)/).flatten

    expect(names).to eq(['sd_buffer', 'sd_merge', *tables, 'sd_a_view'])
  end
end
