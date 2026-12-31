# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      module EXSLT
        # http://exslt.org/date
        module Dates
          # The kinds of values, as combinations of the fields they have
          TIME = 1
          DAY = 2
          MONTH = 4
          YEAR = 8
          MONTH_DAY = MONTH | DAY
          YEAR_MONTH = YEAR | MONTH
          DATE = YEAR | MONTH | DAY
          DATE_TIME = DATE | TIME

          DAY_SECONDS = 86_400
          ZONE = /(?<zone>Z|[+-]\d\d:\d\d)?/
          CLOCK = /(?<hour>\d\d):(?<min>\d\d):(?<sec>\d\d(?:\.\d+)?)/
          YEAR_RE = /(?<neg>-)?(?<year>\d{4}|[1-9]\d{4,})/
          FORMATS = {
            DATE_TIME => /\A#{YEAR_RE}-(?<mon>\d\d)-(?<day>\d\d)T#{CLOCK}#{ZONE}\z/,
            DATE => /\A#{YEAR_RE}-(?<mon>\d\d)-(?<day>\d\d)#{ZONE}\z/,
            YEAR_MONTH => /\A#{YEAR_RE}-(?<mon>\d\d)#{ZONE}\z/,
            YEAR => /\A#{YEAR_RE}#{ZONE}\z/,
            TIME => /\A#{CLOCK}#{ZONE}\z/,
            DAY => /\A---(?<day>\d\d)#{ZONE}\z/,
            MONTH_DAY => /\A--(?<mon>\d\d)-(?<day>\d\d)#{ZONE}\z/,
            MONTH => /\A--(?<mon>\d\d)--#{ZONE}\z/,
          }.freeze
          DURATION = /\A(?<neg>-)?P(?=.)(?:(?<y>\d+)Y)?(?:(?<mo>\d+)M)?(?:(?<d>\d+)D)?
            (?:T(?:(?<h>\d+)H)?(?:(?<mi>\d+)M)?(?:(?<s>\d+(?:\.\d*)?|\.\d+)S)?)?\z/x

          MONTHS = [
            "January", "February", "March", "April", "May", "June", "July", "August", "September", "October", "November",
            "December",
          ].freeze
          DAYS = ["Sunday", "Monday", "Tuesday", "Wednesday", "Thursday", "Friday", "Saturday"].freeze
          MONTH_LENGTHS = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31].freeze

          # Years are astronomical: 0 is 1 BC. The zone offset is in minutes.
          Value = Struct.new(:type, :year, :mon, :day, :hour, :min, :sec, :zone, :zoned) do
            def seconds
              (hour * 3600) + (min * 60) + sec
            end

            # days since the start of year 1
            def days
              y = year - 1
              (y * 365) + (y.div(4) - y.div(100) + y.div(400)) + Dates.yday(year, mon, day)
            end

            def date?
              type & YEAR != 0
            end
          end

          Duration = Struct.new(:mon, :day, :sec)

          class << self
            def leap?(year)
              (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
            end

            def month_length(year, month)
              month == 2 && leap?(year) ? 29 : MONTH_LENGTHS[month - 1]
            end

            def yday(year, month, day)
              MONTH_LENGTHS.first(month - 1).sum + (month > 2 && leap?(year) ? 1 : 0) + day
            end

            # --- the functions ------------------------------------------------------------------

            def date_time
              format_value(now)
            end

            def date(source = nil)
              part(source, [DATE_TIME, DATE], "") { |v| format_date(v) + optional_zone(v) }
            end

            def time(source = nil)
              part(source, [DATE_TIME, TIME], "") { |v| format_time(v) + optional_zone(v) }
            end

            def year(source = nil)
              part(source, [DATE_TIME, DATE, YEAR_MONTH, YEAR]) { |v| v.year <= 0 ? v.year - 1 : v.year }
            end

            def leap_year(source = nil)
              value = source ? parse(source) : now
              value&.date? ? leap?(value.year) : Float::NAN
            end

            def month_in_year(source = nil)
              part(source, [DATE_TIME, DATE, YEAR_MONTH, MONTH, MONTH_DAY], &:mon)
            end

            def month_name(source = nil)
              month = month_in_year(source)
              month.nan? ? "" : MONTHS[month.to_i - 1]
            end

            def month_abbreviation(source = nil)
              month_name(source)[0, 3]
            end

            # ISO 8601 week number
            def week_in_year(source = nil)
              part(source, [DATE_TIME, DATE]) do |v|
                thursday = yday(v.year, v.mon, v.day) + 3 - ((weekday(v) + 6) % 7)
                length = yday(v.year, 12, 31)
                if thursday < 1 then thursday += yday(v.year - 1, 12, 31)
                elsif thursday > length then thursday -= length
                end
                ((thursday - 1) / 7) + 1
              end
            end

            def week_in_month(source = nil)
              part(source, [DATE_TIME, DATE]) do |v|
                first = v.dup
                first.day = 1
                ((v.day + ((weekday(first) + 6) % 7) - 1) / 7) + 1
              end
            end

            def day_in_year(source = nil)
              part(source, [DATE_TIME, DATE]) { |v| yday(v.year, v.mon, v.day) }
            end

            def day_in_month(source = nil)
              part(source, [DATE_TIME, DATE, MONTH_DAY, DAY], &:day)
            end

            def day_of_week_in_month(source = nil)
              part(source, [DATE_TIME, DATE]) { |v| ((v.day - 1) / 7) + 1 }
            end

            def day_in_week(source = nil)
              part(source, [DATE_TIME, DATE]) { |v| weekday(v) + 1 }
            end

            def day_name(source = nil)
              day = day_in_week(source)
              day.nan? ? "" : DAYS[day.to_i - 1]
            end

            def day_abbreviation(source = nil)
              day_name(source)[0, 3]
            end

            def hour_in_day(source = nil)
              part(source, [DATE_TIME, TIME], &:hour)
            end

            def minute_in_hour(source = nil)
              part(source, [DATE_TIME, TIME], &:min)
            end

            def second_in_minute(source = nil)
              part(source, [DATE_TIME, TIME], &:sec)
            end

            def add(source, duration)
              value = parse(source)
              duration = parse_duration(duration)
              return "" unless value&.date? && duration

              format_value(sum_date(value, duration))
            end

            def add_duration(a, b)
              a = parse_duration(a)
              b = parse_duration(b)
              return "" unless a && b

              total = add_durations(a, b)
              total ? format_duration(total) : ""
            end

            def sum(list)
              return "" if list.empty?

              total = Duration.new(0, 0, 0.0)
              list.each do |source|
                duration = parse_duration(source)
                total = duration && add_durations(total, duration) or return ""
              end
              format_duration(total)
            end

            def difference(a, b)
              a = parse(a)
              b = parse(b)
              return "" unless a&.date? && b&.date?

              format_duration(distance(a, b, false))
            end

            def seconds(source = nil)
              value = source ? parse(source) : now
              if value
                return Float::NAN unless value.date?

                epoch = Value.new(DATE_TIME, 1970, 1, 1, 0, 0, 0.0, 0, true)
                duration = distance(epoch, value, true)
              else
                duration = parse_duration(source)
                return Float::NAN if duration.nil? || duration.mon != 0
              end
              (duration.day * DAY_SECONDS) + duration.sec.to_f
            end

            def duration(source = nil)
              seconds = source ? XPath::Values.parse_number(source) : self.seconds
              return "" if seconds.nan? || seconds.infinite?

              days = (seconds / DAY_SECONDS).floor
              return "" if days.abs >= 2**63

              format_duration(Duration.new(0, days, seconds - (days * DAY_SECONDS)))
            end

            private

            def part(source, types, invalid = Float::NAN)
              value = source ? parse(source) : now
              return invalid unless value && types.include?(value.type)

              result = yield value
              result.is_a?(Integer) ? result.to_f : result
            end

            def now
              epoch = ENV["SOURCE_DATE_EPOCH"]
              time = epoch ? Time.at(epoch.to_i).utc : Time.now
              Value.new(DATE_TIME, time.year, time.month, time.day, time.hour, time.min, time.sec.to_f, time.utc_offset / 60, false)
            end

            def weekday(value)
              value.days % 7
            end

            def parse(source)
              type, match = FORMATS.each { |t, re| (m = re.match(source)) && (break [t, m]) }
              return unless type.is_a?(Integer)

              fields = match.named_captures
              year = fields["year"].to_i
              return if fields["year"] && year == 0

              year = 1 - year if fields["neg"]
              value = Value.new(
                type, year, (fields["mon"] || 1).to_i, (fields["day"] || 1).to_i, fields["hour"].to_i, fields["min"].to_i,
                fields["sec"].to_f, 0, false,
              )
              return if !value.mon.between?(1, 12) || !value.day.between?(1, 31)
              return if type & DATE == DATE && value.day > month_length(year, value.mon)
              return if value.hour > 23 || value.min > 59 || value.sec >= 60

              zone(value, fields["zone"])
            end

            def zone(value, text)
              return value if text.nil?

              value.zoned = text == "Z"
              return value if value.zoned

              hour = text[1, 2].to_i
              min = text[4, 2].to_i
              return if hour > 23 || min > 59

              value.zone = ((hour * 60) + min) * (text.start_with?("-") ? -1 : 1)
              value
            end

            def parse_duration(source)
              match = DURATION.match(source) or return
              return if source.end_with?("T") || source.end_with?("P")

              seconds = (match[:h].to_i * 3600) + (match[:mi].to_i * 60) + match[:s].to_f
              days, seconds = seconds.divmod(DAY_SECONDS)
              result = Duration.new((match[:y].to_i * 12) + match[:mo].to_i, match[:d].to_i + days, seconds.to_f)
              if match[:neg]
                result.mon = -result.mon
                result.day = -result.day
                if result.sec != 0
                  result.sec = DAY_SECONDS - result.sec
                  result.day -= 1
                end
              end
              result
            end

            def add_durations(a, b)
              carry, sec = (a.sec + b.sec).divmod(DAY_SECONDS)
              total = Duration.new(a.mon + b.mon, a.day + b.day + carry, sec.to_f)
              mixed = if total.day >= 0 then (total.day > 0 || total.sec > 0) && total.mon < 0
              else total.mon > 0
              end
              total unless mixed
            end

            def sum_date(value, duration)
              result = value.dup
              months = (value.year * 12) + value.mon - 1 + duration.mon
              result.year, month = months.divmod(12)
              result.mon = month + 1
              minutes, result.sec = (value.sec + duration.sec).divmod(60)
              hours, result.min = (value.min + minutes).divmod(60)
              days, result.hour = (value.hour + hours).divmod(24)
              day = [value.day, month_length(result.year, result.mon)].min + duration.day + days
              eras, day = (day - 1).divmod(146_097)
              result.year += eras * 400
              day += 1
              while day > (length = month_length(result.year, result.mon))
                day -= length
                result.mon += 1
                if result.mon > 12
                  result.mon = 1
                  result.year += 1
                end
              end
              result.day = day
              result.type = promoted(result)
              result
            end

            # The result has all the fields that are needed to express it.
            def promoted(value)
              return DATE_TIME if value.type == DATE_TIME || value.hour != 0 || value.min != 0 || value.sec != 0
              return DATE if value.type == DATE || value.day != 1
              return YEAR_MONTH if value.mon != 1

              value.type
            end

            def distance(from, to, exact)
              if from.type != to.type
                type = [from.type, to.type].min
                from = truncate(from, type)
                to = truncate(to, type)
              end
              if !exact && (from.type == YEAR || from.type == YEAR_MONTH)
                return Duration.new(((to.year - from.year) * 12) + to.mon - from.mon, 0, 0.0)
              end

              seconds = to.seconds - from.seconds + ((from.zone - to.zone) * 60)
              days, seconds = seconds.divmod(DAY_SECONDS)
              Duration.new(0, to.days - from.days + days, seconds.to_f)
            end

            def truncate(value, type)
              value = value.dup
              if type & TIME == 0
                value.hour = value.min = 0
                value.sec = 0.0
              end
              value.day = 1 if type & DAY == 0
              value.mon = 1 if type & MONTH == 0
              value.type = type
              value
            end

            def format_value(value)
              case value.type
              when DATE_TIME then "#{format_date(value)}T#{format_time(value)}#{format_zone(value.zone)}"
              when DATE then format_date(value) + optional_zone(value)
              when YEAR_MONTH then "#{format_year(value.year)}-#{two(value.mon)}#{optional_zone(value)}"
              else format_year(value.year) + optional_zone(value)
              end
            end

            def format_year(year)
              year <= 0 ? "-#{(1 - year).to_s.rjust(4, "0")}" : year.to_s.rjust(4, "0")
            end

            def two(number)
              number.to_s.rjust(2, "0")
            end

            def format_date(value)
              "#{format_year(value.year)}-#{two(value.mon)}-#{two(value.day)}"
            end

            def format_time(value)
              whole = value.sec.floor
              nanoseconds = [((value.sec - whole) * 1_000_000_000).round, 999_999_999].min
              "#{two(value.hour)}:#{two(value.min)}:#{two(whole)}#{fraction(nanoseconds)}"
            end

            def fraction(nanoseconds)
              nanoseconds > 0 ? ".#{nanoseconds.to_s.rjust(9, "0").sub(/0+\z/, "")}" : ""
            end

            def optional_zone(value)
              value.zoned || value.zone != 0 ? format_zone(value.zone) : ""
            end

            def format_zone(minutes)
              return "Z" if minutes == 0

              hour, min = minutes.abs.divmod(60)
              "#{minutes < 0 ? "-" : "+"}#{two(hour)}:#{two(min)}"
            end

            def format_duration(duration)
              months = duration.mon
              days = duration.day
              seconds = duration.sec
              return "P0D" if months == 0 && days == 0 && seconds == 0

              negative = days < 0 || months < 0
              if days < 0
                if seconds != 0
                  seconds = DAY_SECONDS - seconds
                  days += 1
                end
                days = -days
              end
              years, months = months.abs.divmod(12)
              out = negative ? +"-P" : +"P"
              out << years.to_s << "Y" if years > 0
              out << months.to_s << "M" if months > 0
              out << days.to_s << "D" if days > 0
              whole = seconds.floor
              nanoseconds = ((seconds - whole) * 1_000_000_000).round
              if nanoseconds >= 1_000_000_000
                nanoseconds -= 1_000_000_000
                whole += 1
              end
              return out unless whole > 0 || nanoseconds > 0

              out << "T"
              hours, whole = whole.divmod(3600)
              minutes, whole = whole.divmod(60)
              out << hours.to_s << "H" if hours > 0
              out << minutes.to_s << "M" if minutes > 0
              out << whole.to_s << fraction(nanoseconds) << "S" if whole > 0 || nanoseconds > 0
              out
            end
          end
        end
      end
    end
  end
end
