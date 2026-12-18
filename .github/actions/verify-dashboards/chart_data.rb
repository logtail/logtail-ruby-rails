# frozen_string_literal: true

module VerifyDashboards
  # The rows of one chart as text for the step log: avg, min, max and the number of datapoints of every series, or the
  # rows as they are when they have no time (tables, hierarchy charts).
  class ChartData
    # Columns that place a value, or repeat the series as a number (heatmaps).
    NOT_VALUES = %w[time series series_seconds].freeze
    MARKDOWN_LINK = /\[([^\]]*)\]\([^)]*\)/

    # `settings` are those of the chart, with its unit and the units of its columns.
    def initialize(rows, settings = {})
      @rows = rows
      @unit = settings['unit']
      @column_units = settings['column_units'] || {}
    end

    def size
      return count(@rows.size, 'row') unless over_time?

      "#{count(series.sum { _2.size }, 'datapoint')}, #{series.size} series"
    end

    def lines
      return [] if @rows.empty?

      over_time? ? series_table : rows_table
    end

    private

    def count(number, word) = "#{number} #{word}#{'s' unless number == 1}"

    def value_columns
      @value_columns ||= @rows.flat_map { |row| row.select { |column, value| value.is_a?(Numeric) && !NOT_VALUES.include?(column) }.keys }.uniq
    end

    def over_time? = value_columns.any? && @rows.any? { _1.key?('time') }

    def series_table
      rows = series.sort_by { |_, values| -(values.max || -Float::INFINITY) }.map do |name, values|
        stats = values.empty? ? %w[- - -] : [values.sum / values.size.to_f, values.min, values.max].map { show(_1, @unit) }
        [cut(name, 80), *stats, values.size.to_s]
      end
      table(%w[series avg min max datapoints], rows, [false, true, true, true, true])
    end

    def rows_table
      columns = @rows.flat_map(&:keys).uniq
      table(columns, @rows.map { |row| columns.map { cell(row[_1], _1) } }, columns.map { value_columns.include?(_1) })
    end

    def cell(value, column)
      case value
      when nil, '' then '-'
      when Numeric then show(value, @column_units.dig(column, 'unit') || @unit)
      else cut(value.to_s.gsub(MARKDOWN_LINK, '\1').gsub(/\s+/, ' '), 50)
      end
    end

    # The columns in line: text to the left, numbers to the right.
    def table(header, rows, right)
      lines = [header, *rows]
      widths = header.each_index.map { |index| lines.map { _1[index].size }.max }
      lines.map do |cells|
        "     #{cells.each_with_index.map { |text, index| right[index] ? text.rjust(widths[index]) : text.ljust(widths[index]) }.join('   ').rstrip}"
      end
    end

    # In the middle, because long names often differ only at the end.
    def cut(text, max) = text.size > max ? "#{text[0, max / 2]}…#{text[-(max / 2 - 1)..]}" : text

    # Series name => its values. A series with gaps only has none.
    def series
      @series ||= begin
        found = Hash.new { |all, name| all[name] = [] }
        @rows.each { |row| value_columns.each { |column| found[series_name(row, column)].concat([row[column]].compact) } }
        without_host(found)
      end
    end

    # Without a series column, another text column names the series, or else the column of the value.
    def series_name(row, column)
      name = row['series'] || row.find { |key, value| key != 'time' && value.is_a?(String) }&.last
      name = nil if name == ''
      [name, (column if name.nil? || value_columns.size > 1)].compact.join(' ')
    end

    # On Hosts, every series starts with the name of the one host.
    def without_host(found)
      hosts = found.keys.filter_map { _1[/\A.+? - /] }.uniq
      hosts.size == 1 ? found.transform_keys { _1.delete_prefix(hosts.first) } : found
    end

    def show(value, unit)
      case unit
      when 'percent' then "#{digits(value * 100)} %"
      when 'B_si' then scaled(value, 1000, %w[B kB MB GB TB PB])
      when 'B_si/s' then "#{scaled(value, 1000, %w[B kB MB GB TB PB])}/s"
      when 'kB' then scaled(value * 1000, 1000, %w[B kB MB GB TB PB])
      when 'MB' then scaled(value * 1_000_000, 1000, %w[B kB MB GB TB PB])
      when 'B_iec' then scaled(value, 1024, %w[B KiB MiB GiB TiB PiB])
      when 's' then seconds(value)
      when 'ms' then seconds(value / 1000.0)
      when 'ns' then seconds(value / 1e9)
      when 'rps' then "#{digits(value)} req/s"
      when 'e/s' then "#{digits(value)}/s"
      else scaled(value, 1000, ['', 'k', 'M', 'G', 'T', 'P', 'E'])
      end
    end

    def seconds(value)
      size = value.abs
      return "#{digits(value)} s" if size.zero? || size >= 1

      size >= 1e-3 ? "#{digits(value * 1e3)} ms" : "#{digits(value * 1e6)} µs"
    end

    def scaled(value, base, units)
      index = 0
      while value.abs >= base && index < units.size - 1
        value /= base.to_f
        index += 1
      end
      "#{digits(value)} #{units[index]}".strip
    end

    def digits(value)
      size = value.abs
      return '0' if size.zero?
      return value.round.to_s if size >= 100
      return format('%.1g', value) if size < 0.01

      value.round(size >= 10 ? 1 : 2).to_s.delete_suffix('.0')
    end
  end
end
