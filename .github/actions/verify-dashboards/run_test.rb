# frozen_string_literal: true

# Unit tests of run.rb (no network):  ruby .github/actions/verify-dashboards/run_test.rb
require 'minitest/autorun'
require 'stringio'
require_relative 'run'

class VerifyDashboardsTest < Minitest::Test
  V = VerifyDashboards

  # Answers a query with the rows of the first pattern it matches.
  class FakeClient
    attr_reader :queries

    def initialize(answers)
      @answers = answers
      @queries = []
    end

    def query(sql, _start_time)
      @queries << sql
      @answers.find { |pattern, _| sql.match?(pattern) }&.last || [[], nil]
    end
  end

  VARIABLES = {
    'source' => { 'variable_type' => 'source', 'values' => [] },
    'start_time' => { 'variable_type' => 'datetime', 'values' => ['now-3h'] },
    'host' => { 'variable_type' => 'select_with_sql', 'values' => [], 'allow_multiple_values' => true },
    'HTTP target' => { 'variable_type' => 'select_with_sql', 'values' => ['/it\'s'] },
    'grouping' => { 'variable_type' => 'select_value', 'values' => ['destination'] },
  }.freeze

  def chart(name, sql) = { 'name' => name, 'chart_type' => 'line_chart', 'chart_queries' => [{ 'query_type' => 'sql_expression', 'sql_query' => sql }] }

  def dashboard(charts, may_be_empty: {}, must_show: {}, variables: [])
    V::Dashboard.new({ 'id' => 1, 'name' => 'Demo', 'may_be_empty' => may_be_empty, 'must_show' => must_show },
                     { 'preset' => { 'preset_variables' => variables }, 'charts' => charts })
  end

  def test_the_variables_of_the_query_api_stay
    sql = 'SELECT {{time}} FROM {{source}} WHERE dt > {{start_time}}'
    assert_equal sql, V.fill(sql, VARIABLES)
  end

  def test_an_optional_block_goes_away_without_a_value_and_stays_with_one
    assert_equal 'a  b', V.fill("a [[ AND match(h, {{host}}) ]] b", VARIABLES)
    assert_equal "a  AND t = '/it\\'s'  b", V.fill('a [[ AND t = {{HTTP target}} ]] b', VARIABLES)
  end

  def test_a_value_after_in_is_a_list
    assert_equal "'source' IN ('destination')", V.fill("'source' IN {{grouping}}", VARIABLES)
    assert_equal "g = 'destination'", V.fill('g = {{grouping}}', VARIABLES)
  end

  def test_a_required_variable_without_a_value_fails
    assert_raises(V::Failure) { V.fill('h = {{host}}', VARIABLES) }
  end

  def test_a_row_needs_a_value_besides_time_and_series
    refute V.data?([])
    refute V.data?([{ 'time' => '2026-12-15', 'series' => 'a', 'value' => nil }])
    assert V.data?([{ 'time' => '2026-12-15', 'series' => 'a', 'value' => 0 }])
  end

  def test_a_chart_that_shows_only_a_hint_has_no_data
    demo = dashboard([chart('Memory', 'memory'), chart('New errors', 'errors')])
    demo.run(FakeClient.new(/memory/ => [[{ 'time' => '10:00', 'p50' => nil, 'show_error' => 'Set up your site' }], nil],
                            /errors/ => [[{ 'show_error' => nil, 'New errors' => 4 }], nil]))
    assert_equal ['Demo: Memory: no data, the chart says "Set up your site"'], demo.pending.map(&:text)
  end

  def test_one_query_of_a_chart_may_be_empty
    memory = chart('Memory', 'used').tap { _1['chart_queries'] << { 'query_type' => 'sql_expression', 'sql_query' => 'swap' } }
    demo = dashboard([memory], may_be_empty: { 'Memory (query 2)' => 'no swap here' })
    assert_empty demo.warnings
    demo.run(FakeClient.new({}))
    assert_equal ['Demo: Memory (query 1): no data'], demo.pending.map(&:text)
    assert_equal ['Memory (query 3)'], dashboard([memory], may_be_empty: { 'Memory (query 3)' => 'gone' }).warnings.map { _1[/"(.*)"/, 1] }
  end

  def test_a_chart_passes_with_data_or_when_it_may_be_empty
    demo = dashboard([chart('Full', 'full'), chart('Empty', 'empty'), chart('Rare', 'rare')], may_be_empty: { 'Rare' => 'nothing fails here' })
    demo.run(FakeClient.new(/full/ => [[{ 'value' => 1 }], nil]))
    assert_equal ['Empty'], demo.pending.map(&:name)
    assert_equal 'Demo: Rare: no data, as expected: nothing fails here', demo.charts.last.text
  end

  def test_a_chart_that_must_show_a_series_waits_for_it
    demo = dashboard([chart('Requests', 'requests')], must_show: { 'Requests' => 'web' })
    demo.run(FakeClient.new(/requests/ => [[{ 'series' => 'db', 'value' => 1 }, { 'series' => 'web', 'value' => nil }], nil]))
    assert_equal ['Demo: Requests: no data for web'], demo.pending.map(&:text)
    demo.run(FakeClient.new(/requests/ => [[{ 'series' => 'db', 'value' => 1 }, { 'series' => 'web', 'value' => 2 }], nil]))
    assert_empty demo.pending
  end

  def test_the_summary_names_the_dashboard_once
    demo = dashboard([chart('Full', 'full'), chart('Rare', 'rare')], may_be_empty: { 'Rare' => 'nothing fails here' })
    demo.run(FakeClient.new(/full/ => [[{ 'value' => 1 }], nil]))
    assert_equal <<~MARKDOWN, V.summary([demo], '7', nil)
      Dashboard templates on source 7

      - ✅ Demo: 1 of 2 chart queries have data
        - ➖ Rare: no data, as expected: nothing fails here
    MARKDOWN
  end

  def test_a_failed_query_fails_the_chart_that_may_be_empty_too
    demo = dashboard([chart('Rare', 'rare')], may_be_empty: { 'Rare' => 'nothing fails here' })
    demo.run(FakeClient.new(/rare/ => [nil, 'HTTP 400: Unknown identifier']))
    assert_equal ['Demo: Rare: the query failed: HTTP 400: Unknown identifier'], demo.pending.map(&:text)
  end

  def test_only_charts_that_did_not_pass_run_again
    demo = dashboard([chart('Full', 'full'), chart('Empty', 'empty')])
    client = FakeClient.new(/full/ => [[{ 'value' => 1 }], nil])
    2.times { demo.run(client) }
    assert_equal %w[full empty empty], client.queries
  end

  def printed
    stdout = $stdout
    $stdout = StringIO.new
    yield
    $stdout.string
  ensure
    $stdout = stdout
  end

  # Runs verify without waiting between the rounds, and returns what it printed.
  def verify(dashboard, client, deadline_seconds)
    V.define_singleton_method(:sleep) { |_| nil }
    printed { V.verify([dashboard], client, deadline_seconds) }
  ensure
    V.singleton_class.remove_method(:sleep)
  end

  def test_the_log_lists_every_chart_with_its_values
    requests = chart('Requests', 'requests').merge('settings' => { 'unit' => 'rps' })
    demo = dashboard([requests, chart('Rare', 'rare')], may_be_empty: { 'Rare' => 'nothing fails here' })
    demo.run(FakeClient.new(/requests/ => [[{ 'time' => '10:00', 'series' => 'web', 'value' => 1 }, { 'time' => '10:01', 'series' => 'web', 'value' => 2 }], nil]))
    assert_equal <<~LOG, printed { V.report([demo]) }

      Demo: 1 of 2 chart queries have data
      ✅ Requests: 2 datapoints, 1 series
           series         avg       min       max   datapoints
           web      1.5 req/s   1 req/s   2 req/s            2
      ➖ Rare: no data, as expected: nothing fails here

    LOG
  end

  def test_a_chart_whose_data_comes_late_passes_in_a_later_round
    demo = dashboard([chart('Full', 'full'), chart('Late', 'late')])
    client = FakeClient.new(/full/ => [[{ 'value' => 1 }], nil])
    client.define_singleton_method(:query) do |sql, start_time|
      answer = super(sql, start_time)
      sql == 'late' && queries.count('late') == 3 ? [[{ 'value' => 1 }], nil] : answer
    end
    assert_equal 2, verify(demo, client, 60).scan('1 of 2 chart queries have no data yet').size
    assert_empty demo.pending
    assert_equal %w[full late late late], client.queries
  end

  def test_the_deadline_ends_the_rounds
    demo = dashboard([chart('Empty', 'empty')])
    verify(demo, FakeClient.new({}), 0)
    assert_equal ['Empty'], demo.pending.map(&:name)
  end

  def test_the_selected_filter_fills_its_variable
    show = { 'name' => 'show', 'variable_type' => 'select_predefined_sql', 'values' => [],
             'structured_value' => { 'selected_label' => 'B', 'filters' => [{ 'label' => 'A', 'sql' => 'list a' }, { 'label' => 'B', 'sql' => 'list b' }] } }
    demo = dashboard([chart('One', 'c IN {{show}}')], variables: [show])
    client = FakeClient.new(/list b/ => [[{ 'c' => 'web' }, { 'c' => nil }, { 'c' => 'db' }], nil])
    demo.run(client)
    assert_equal ['list b', "c IN ('web','db')"], client.queries
  end

  def test_a_chart_without_sql_fails_and_a_text_chart_is_left_out
    text = { 'name' => 'Note', 'chart_type' => 'static_text_chart', 'chart_queries' => [{ 'query_type' => 'static_text', 'sql_query' => nil }] }
    demo = dashboard([text, chart('PromQL', nil)])
    demo.run(FakeClient.new({}))
    assert_equal ['Demo: PromQL: the query failed: it has no SQL, and this check runs only SQL'], demo.charts.map(&:text)
  end

  def test_a_renamed_chart_gives_a_warning
    assert_equal ['Demo has no chart "Old" any more, remove it from must_show'], dashboard([chart('New', 'new')], must_show: { 'Old' => 'web' }).warnings
    assert_equal ['Demo has no chart "Old" any more, remove it from may_be_empty'], dashboard([chart('New', 'new')], may_be_empty: { 'Old' => 'why' }).warnings
  end

  def test_a_wrong_dashboards_input_fails
    ['{}', '[]', '[{"id": 1}]', '[{"id": 1, "name": "a", "may_be_empty": ["x"]}]', '[{"id": 1, "name": "a", "must_show": {"x": ""}}]', 'x'].each do |json|
      assert_raises(V::Failure) { V.parse_dashboards(json) }
    end
    assert_equal 1, V.parse_dashboards('[{"id": 1, "name": "a", "may_be_empty": {"x": "why"}}]').size
  end
end

class ChartDataTest < Minitest::Test
  def data(rows, settings = {}) = VerifyDashboards::ChartData.new(rows, settings)

  def names(rows) = data(rows).lines.drop(1).map { _1.strip.split(/ {3,}/).first }

  def test_a_series_with_gaps_only_is_listed_last_and_gaps_are_no_datapoints
    rows = [{ 'time' => 1, 'series' => 'eth0', 'value' => nil }, { 'time' => 1, 'series' => 'lo', 'value' => 0 }, { 'time' => 2, 'series' => 'lo', 'value' => 3 }]
    assert_equal '2 datapoints, 2 series', data(rows).size
    assert_equal ['     series   avg   min   max   datapoints',
                  '     lo       1.5     0     3            2',
                  '     eth0       -     -     -            0'], data(rows).lines
  end

  def test_a_chart_without_a_series_column_names_its_series_by_text_or_by_the_column
    assert_equal ['GET /'], names([{ 'time' => 1, 'duration' => 1, 'span' => 'GET /' }])
    assert_equal ['Apdex score'], names([{ 'time' => 1, 'Apdex score' => 1 }])
    assert_equal ['web Used', 'web Free'], names([{ 'time' => 1, 'series' => 'web', 'Free' => 1, 'Used' => 2 }])
  end

  def test_the_name_of_the_only_host_is_left_out
    assert_equal %w[eth0 lo], names([{ 'time' => 1, 'series' => 'a - eth0', 'value' => 2 }, { 'time' => 1, 'series' => 'a - lo', 'value' => 1 }])
    assert_equal ['a - lo', 'b - lo'], names([{ 'time' => 1, 'series' => 'a - lo', 'value' => 2 }, { 'time' => 1, 'series' => 'b - lo', 'value' => 1 }])
  end

  def test_a_long_name_is_cut_in_the_middle
    assert_equal ["#{'a' * 40}…#{'b' * 39}"], names([{ 'time' => 1, 'series' => ('a' * 60) + ('b' * 60), 'value' => 1 }])
  end

  def test_rows_without_a_time_are_printed_as_they_are
    rows = [{ 'Host' => '[web](?host=web)', 'CPU' => 0.125, 'Uptime' => 90, 'IP' => nil }]
    assert_equal '1 row', data(rows).size
    assert_equal ['     Host      CPU   Uptime   IP',
                  '     web    12.5 %     90 s   -'], data(rows, 'unit' => 'shortened', 'column_units' => { 'CPU' => { 'unit' => 'percent' }, 'Uptime' => { 'unit' => 's' } }).lines
  end

  def test_the_units
    { [0.1234, 'percent'] => '12.3 %', [1500, 'B_si'] => '1.5 kB', [1536, 'B_iec'] => '1.5 KiB', [2_000_000, 'B_si/s'] => '2 MB/s', [0.0123, 's'] => '12.3 ms',
      [0.00002, 's'] => '20 µs', [250, 'ms'] => '250 ms', [68_000_000, 'ns'] => '68 ms', [7930, 'MB'] => '7.93 GB', [143, 'kB'] => '143 kB', [0.5, 'rps'] => '0.5 req/s', [3, 'e/s'] => '3/s', [4_194_304, nil] => '4.19 M', [0.0012, nil] => '0.001' }.each do |(value, unit), text|
      assert_includes data([{ 'time' => 1, 'series' => 'a', 'value' => value }], 'unit' => unit).lines.last, " #{text} "
    end
  end
end
