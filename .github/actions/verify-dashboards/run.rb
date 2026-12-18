#!/usr/bin/env ruby
# frozen_string_literal: true

# Runs every chart query of dashboard templates on the data one E2E run stored, and fails when a query fails or a
# chart stays empty. It catches a metric that an agent renamed or stopped sending, a template edit that broke a query,
# and a change of ours that broke chart SQL. Chart alerts run the query of their chart, so they are covered too.
#
# A template is read from the API at every run, so the check always tests the template a new customer gets. The query
# API fills {{source}}, {{time}}, {{start_time}} and the like. The dashboard's own variables are filled here the way
# the dashboard fills them when it is first opened: with their saved values, and without the optional [[ ... ]] blocks
# of variables that have none.
#
# Queries run again every 10 s until every chart passed or the deadline is over: agents need a minute or two to send
# the second sample of a rate. Then the log lists every chart with the values of its series. Writes <out>/summary.md on
# every exit path and adds it to the job summary.
# Env: INPUT_API_TOKEN, INPUT_SOURCE_ID, INPUT_DASHBOARDS, INPUT_OUT (default out), INPUT_DEADLINE_SECONDS (default 300).
require 'fileutils'
require 'json'
require 'net/http'
require_relative 'chart_data'

Encoding.default_external = Encoding::UTF_8
Encoding.default_internal = Encoding::UTF_8

module VerifyDashboards
  API = 'https://telemetry.betterstack.com'
  POLL_SECONDS = 10
  OPTIONAL_BLOCK = /\[\[(.*?)\]\]/m
  VARIABLE = /\{\{\s*([^{}]+?)\s*\}\}/
  IN_OPERATOR = /\bIN\s*\z/i
  # Columns that say where a value belongs. A row with nothing else in it draws nothing.
  AXIS_COLUMNS = %w[time series].freeze
  # The text a chart shows in place of its values, such as how to set up what it needs.
  HINT_COLUMN = 'show_error'
  TEXT_ONLY = 'static_text'

  class Failure < StandardError; end

  Chart = Struct.new(:dashboard, :name, :sql, :may_be_empty, :must_show, :settings, :status, :rows, :note, :sent_sql, keyword_init: true) do
    def label = "#{dashboard}: #{name}"
    def ok? = status == :data || (status == :empty && !may_be_empty.nil?)

    def text = "#{label}: #{state}"

    def data = ChartData.new(rows, settings)

    def state
      case status
      when :data then data.size
      when :empty
        return "no data, as expected: #{may_be_empty}" if may_be_empty

        hint = rows.filter_map { _1[HINT_COLUMN] }.first
        return "no data, the chart says \"#{hint}\"" if hint

        must_show && rows.any? ? "no data for #{must_show}" : 'no data'
      else "the query failed: #{note}"
      end
    end

    def icon
      return '❌' unless ok?

      status == :data ? '✅' : '➖'
    end
  end

  module_function

  def quote(value) = "'#{value.to_s.gsub('\\') { '\\\\' }.gsub("'") { "\\'" }}'"

  def list(values) = values.empty? ? '(NULL)' : "(#{values.map { quote(_1) }.join(',')})"

  # The saved values of a dashboard variable as SQL, nil when it has none.
  def variable_sql(variable, in_list:)
    values = (variable['values'] || []).reject { _1.nil? || _1 == '' }
    return nil if values.empty?
    return values.first.to_s if %w[number float boolean sql_expression].include?(variable['variable_type'])
    return list(values) if in_list
    return quote(values.first) if values.size == 1 || !variable['allow_multiple_values']

    quote("(#{values.join('|')})")
  end

  # Fills the dashboard's own variables. `resolved` holds the SQL of the variables whose values come from a query.
  # What is not a variable of the dashboard stays, the query API fills it or says that it does not know it.
  def fill(sql, variables, resolved = {})
    own = variables.reject { |_, variable| %w[source date datetime].include?(variable['variable_type']) }
    value = lambda do |name, before|
      resolved[name] || variable_sql(own.fetch(name), in_list: before.match?(IN_OPERATOR))
    end
    replace = lambda do |text|
      text.gsub(VARIABLE) do |placeholder|
        name = Regexp.last_match(1)
        next placeholder unless own.key?(name)

        value.call(name, Regexp.last_match.pre_match) || raise(Failure, "the variable #{placeholder} has no saved value")
      end
    end
    without_unset_blocks = sql.gsub(OPTIONAL_BLOCK) do
      block = Regexp.last_match(1)
      name = block[VARIABLE, 1]
      own.key?(name) && value.call(name, '').nil? ? '' : block
    end
    replace.call(without_unset_blocks)
  end

  # `series` narrows it to the rows of one series.
  def data?(rows, series = nil)
    rows.any? do |row|
      next if series && row['series'] != series

      row.any? { |column, value| !AXIS_COLUMNS.include?(column) && column != HINT_COLUMN && !value.nil? && value != '' }
    end
  end

  def parse_dashboards(json)
    dashboards = JSON.parse(json)
    valid = dashboards.is_a?(Array) && dashboards.any? && dashboards.all? do |dashboard|
      dashboard.is_a?(Hash) && dashboard['id'].to_s.match?(/\A\d+\z/) && dashboard['name'].is_a?(String) &&
        %w[may_be_empty must_show].all? do |key|
          (dashboard[key] || {}).then { |charts| charts.is_a?(Hash) && charts.values.all? { _1.is_a?(String) && !_1.empty? } }
        end
    end
    raise Failure, 'dashboards is not a JSON array of {"id", "name", optional "may_be_empty": {"<chart>": "<why>"}, optional "must_show": {"<chart>": "<series>"}} objects' unless valid

    dashboards
  rescue JSON::ParserError => e
    raise Failure, "dashboards is not JSON: #{e.message}"
  end

  class Client
    def initialize(token, source_id)
      @token = token
      @source_id = source_id
    end

    def template(id)
      code, body = request(Net::HTTP::Get, "/api/v2/dashboards/#{id}/export")
      raise Failure, "reading the template #{id} failed: HTTP #{code}: #{body[0, 300]}" unless code == 200

      JSON.parse(body).fetch('data')
    end

    # [rows, nil], or [nil, what went wrong]
    def query(sql, start_time)
      code, body = request(Net::HTTP::Post, '/api/v3/query',
                           { source_id: @source_id, source_type: 'metrics', query: sql, start_time: start_time, end_time: 'now' })
      return [nil, "HTTP #{code}: #{body[0, 600].gsub(/\s+/, ' ')}"] unless code == 200

      rows = JSON.parse(body).dig('data', 'attributes', 'rows')
      rows.is_a?(Array) ? [rows, nil] : [nil, "no rows in the answer: #{body[0, 300]}"]
    rescue JSON::ParserError
      [nil, "the answer is not JSON: #{body[0, 300]}"]
    end

    private

    # Network errors answer as HTTP 0, so that the next round tries again.
    def request(type, path, body = nil)
      uri = URI(API + path)
      request = type.new(uri, 'Authorization' => "Bearer #{@token}", 'Content-Type' => 'application/json')
      request.body = JSON.generate(body) if body
      response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 15, read_timeout: 90) { _1.request(request) }
      [response.code.to_i, response.body.to_s.dup.force_encoding(Encoding::UTF_8).scrub]
    rescue SystemCallError, SocketError, IOError, Timeout::Error, OpenSSL::SSL::SSLError => e
      [0, "#{e.class}: #{e.message}"]
    end
  end

  # One dashboard template and the state of its charts.
  class Dashboard
    attr_reader :name, :charts

    def initialize(config, export)
      @name = config['name']
      @variables = export.dig('preset', 'preset_variables').to_h { [_1['name'], _1] }
      @start_time = @variables.dig('start_time', 'values', 0) || 'now-3h'
      lists = %w[may_be_empty must_show].to_h { [_1, config[_1] || {}] }
      @charts = export.fetch('charts').flat_map { charts_of(_1, lists) }
      raise Failure, "the template #{config['id']} (#{@name}) has no charts" if @charts.empty?

      @unknown = lists.transform_values { _1.keys - export['charts'].map { |chart| chart['name'] } - @charts.map(&:name) }
    end

    def warnings
      @unknown.flat_map { |list, names| names.map { "#{@name} has no chart \"#{_1}\" any more, remove it from #{list}" } }
    end

    def pending = @charts.reject(&:ok?)

    def run(client)
      resolved = resolve(client)
      pending.each { run_chart(client, _1, resolved) }
    end

    private

    def charts_of(chart, lists)
      queries = chart['chart_queries'].reject { _1['query_type'] == TEXT_ONLY }
      queries.each_with_index.map do |query, index|
        name = chart['name'].to_s.empty? ? "(unnamed #{chart['chart_type']})" : chart['name']
        name += " (query #{index + 1})" if queries.size > 1
        may_be_empty, must_show = lists.values_at('may_be_empty', 'must_show').map { _1[name] || _1[chart['name']] }
        Chart.new(dashboard: @name, name: name, sql: query['sql_query'], may_be_empty: may_be_empty, must_show: must_show,
                  settings: chart['settings'] || {}, status: :error, rows: [], note: 'it did not run yet')
      end
    end

    # A select_predefined_sql variable lists what the query of its selected filter returns.
    def resolve(client)
      @variables.values.select { _1['variable_type'] == 'select_predefined_sql' }.to_h do |variable|
        selected = variable.dig('structured_value', 'selected_label')
        filter = (variable.dig('structured_value', 'filters') || []).find { _1['label'] == selected }
        raise Failure, "#{@name}: the variable {{#{variable['name']}}} has no selected filter" unless filter

        rows, error = client.query(VerifyDashboards.fill(filter['sql'], @variables), @start_time)
        puts "#{@name}: the query of {{#{variable['name']}}} failed: #{error}" if error
        [variable['name'], VerifyDashboards.list((rows || []).map { _1.values.first }.compact)]
      end
    end

    def run_chart(client, chart, resolved)
      raise Failure, 'it has no SQL, and this check runs only SQL' if chart.sql.to_s.strip.empty?

      chart.sent_sql = VerifyDashboards.fill(chart.sql, @variables, resolved)
      rows, error = client.query(chart.sent_sql, @start_time)
      chart.rows = rows || []
      chart.note = error
      chart.status = if error then :error
      elsif VerifyDashboards.data?(rows, chart.must_show) then :data
      else :empty
      end
    rescue Failure => e
      chart.status = :error
      chart.note = e.message
    end
  end

  def title(dashboard)
    "#{dashboard.name}: #{dashboard.charts.count { _1.status == :data }} of #{dashboard.charts.size} chart queries have data"
  end

  def summary(dashboards, source_id, failure)
    lines = ["Dashboard templates on source #{source_id}", '']
    dashboards.each do |dashboard|
      lines << "- #{dashboard.pending.empty? ? '✅' : '❌'} #{title(dashboard)}"
      dashboard.charts.reject { _1.status == :data }.each { lines << "  - #{_1.icon} #{_1.name}: #{_1.state}" }
    end
    lines << "- ❌ #{failure}" if failure && dashboards.all? { _1.pending.empty? }
    "#{lines.join("\n")}\n"
  end

  def verify(dashboards, client, deadline_seconds)
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + deadline_seconds
    loop do
      dashboards.each { _1.run(client) }
      pending = dashboards.sum { _1.pending.size }
      break if pending.zero? || Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

      puts "#{pending} of #{dashboards.sum { _1.charts.size }} chart queries have no data yet, running them again in #{POLL_SECONDS} s"
      sleep POLL_SECONDS
    end
  end

  def report(dashboards)
    dashboards.each do |dashboard|
      puts '', title(dashboard)
      dashboard.charts.each { puts "#{_1.icon} #{_1.name}: #{_1.state}", *_1.data.lines }
    end
    puts ''
    failed = dashboards.flat_map(&:pending)
    failed.select(&:sent_sql).each { puts "::group::SQL of #{_1.label}", _1.sent_sql, '::endgroup::' }
    return if failed.empty?

    raise Failure, "#{failed.size} chart queries of the dashboard templates fail or have no data: #{failed.map { _1.text }.join('; ')}"
  end

  def main(env)
    $stdout.sync = true
    dashboards = []
    out = env.fetch('INPUT_OUT', '').then { _1.empty? ? 'out' : _1 }
    client = Client.new(env.fetch('INPUT_API_TOKEN'), env.fetch('INPUT_SOURCE_ID'))
    parse_dashboards(env.fetch('INPUT_DASHBOARDS')).each { dashboards << Dashboard.new(_1, client.template(_1['id'])) }
    dashboards.flat_map(&:warnings).each { puts "::warning::#{_1}" }
    verify(dashboards, client, env.fetch('INPUT_DEADLINE_SECONDS', '').then { _1.empty? ? 300 : Integer(_1) })
    report(dashboards)
    puts 'every chart query ran, and every chart that must have data has it'
  rescue Failure => e
    failure = e.message
    puts "::error::#{failure.gsub("\n", ' ')}"
    exit 1
  ensure
    FileUtils.mkdir_p(out)
    File.write(File.join(out, 'summary.md'), summary(dashboards, env['INPUT_SOURCE_ID'], failure))
    File.write(env['GITHUB_STEP_SUMMARY'], File.read(File.join(out, 'summary.md')), mode: 'a') if env['GITHUB_STEP_SUMMARY']
  end
end

VerifyDashboards.main(ENV) if $PROGRAM_NAME == __FILE__
