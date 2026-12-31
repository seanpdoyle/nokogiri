# frozen_string_literal: true

module Nokogiri
  module Pure
    # XML Schema Part 2: Datatypes. Lexical and value spaces of the built-in types, facets, and the
    # regular expression dialect. Shared by XML Schema and RELAX NG.
    module XSD
      NAMESPACE = "http://www.w3.org/2001/XMLSchema"
      INSTANCE_NAMESPACE = "http://www.w3.org/2001/XMLSchema-instance"

      # Returned in place of a value when the text is not in a type's lexical space.
      FAIL = Object.new.freeze
      BUILTIN_LISTS = [:ENTITIES, :IDREFS, :NMTOKENS].freeze

      # Translates an XSD regular expression into an equivalent Regexp.
      class Pattern
        class Invalid < StandardError; end

        NAME_START = '[:A-Z_a-z\u00C0-\u00D6\u00D8-\u00F6\u00F8-\u02FF\u0370-\u037D\u037F-\u1FFF\u200C\u200D\u2070-\u218F' \
          '\u2C00-\u2FEF\u3001-\uD7FF\uF900-\uFDCF\uFDF0-\uFFFD\u{10000}-\u{EFFFF}]'
        NAME_CHAR = '[\-.0-9:A-Z_a-z\u00B7\u00C0-\u00D6\u00D8-\u00F6\u00F8-\u037D\u037F-\u1FFF\u200C\u200D\u203F\u2040' \
          '\u2070-\u218F\u2C00-\u2FEF\u3001-\uD7FF\uF900-\uFDCF\uFDF0-\uFFFD\u{10000}-\u{EFFFF}]'
        CLASSES = Ractor.make_shareable({
          "s" => '[ \t\n\r]', "S" => '[^ \t\n\r]',
          "i" => NAME_START, "I" => "[^#{NAME_START}]",
          "c" => NAME_CHAR, "C" => "[^#{NAME_CHAR}]",
          "d" => '\p{Nd}', "D" => '\P{Nd}',
          "w" => '[^\p{P}\p{Z}\p{C}]', "W" => '[\p{P}\p{Z}\p{C}]',
        })
        CONTROLS = { "n" => '\n', "r" => '\r', "t" => '\t' }.freeze
        PUNCTUATION = %q(\|.?*+(){}-[]^!"#$%,/:;=>@`~)
        MAX_REPEAT = 100_000 # the largest bound that Regexp accepts

        class << self
          # nil if +source+ is not a valid expression
          def compile(source)
            new(source).to_regexp
          rescue Invalid, RegexpError
            nil
          end
        end

        def initialize(source)
          @chars = source.chars
          @pos = 0
        end

        def to_regexp
          body = alternatives
          raise Invalid unless @pos == @chars.length

          Regexp.new("\\A(?:#{body})\\z")
        end

        private

        def peek = @chars[@pos]

        def take
          char = @chars[@pos] or raise Invalid
          @pos += 1
          char
        end

        def expect(char)
          raise Invalid unless take == char
        end

        def alternatives
          out = +""
          loop do
            branch(out)
            break unless peek == "|"

            out << take
          end
          out
        end

        def branch(out)
          while (char = peek)
            case char
            when "|", ")" then return
            when "("
              take
              out << "(?:" << alternatives << ")"
              expect(")")
            when "[" then out << character_class
            when "."
              take
              out << '[^\n\r]'
            when "\\" then out << escape
            when "?", "*", "+", "{", "}", "]" then raise Invalid
            else out << Regexp.escape(take)
            end
            quantifier(out)
          end
        end

        def quantifier(out)
          case peek
          when "?", "*", "+" then out << take
          when "{"
            take
            min = number
            max = min
            if peek == ","
              take
              max = (peek == "}") ? nil : number
            end
            expect("}")
            raise Invalid if max && max < min

            # a grouped repeat keeps Regexp from reading a following "?" or "+" as a modifier
            min = [min, MAX_REPEAT].min
            max = nil if max && max > MAX_REPEAT
            out << ((max == min) ? "{#{min}}" : "{#{min},#{max}}")
          else return
          end
          raise Invalid if ["?", "*", "+", "{"].include?(peek)
        end

        def number
          digits = +""
          digits << take while peek&.match?(/[0-9]/)
          raise Invalid if digits.empty?

          digits.to_i
        end

        def escape
          expect("\\")
          char = take
          case char
          when "p", "P" then property(char)
          when "n", "r", "t" then CONTROLS[char]
          when "s", "S", "i", "I", "c", "C", "d", "D", "w", "W" then CLASSES[char]
          else
            raise Invalid unless PUNCTUATION.include?(char)

            char.match?(/[A-Za-z0-9]/) ? char : "\\#{char}"
          end
        end

        def property(kind)
          expect("{")
          name = +""
          name << take until peek == "}" || peek.nil?
          expect("}")
          if (block = name[/\AIs([A-Za-z0-9-]+)\z/, 1])
            name = "In#{BLOCK_NAMES.fetch(block, block).delete("-")}"
          elsif !name.match?(/\A(?:L[ultmo]?|M[nce]?|N[dlo]?|P[cdseifo]?|Z[slp]?|S[mcko]?|C[cfon]?)\z/)
            raise Invalid
          end
          "\\#{kind}{#{name}}"
        end

        # Blocks that were renamed after Unicode 3.1, which is what XSD 1.0 refers to.
        BLOCK_NAMES = {
          "Greek" => "GreekandCoptic",
          "CombiningMarksforSymbols" => "CombiningDiacriticalMarksforSymbols",
          "PrivateUse" => "PrivateUseArea",
        }.freeze

        def character_class
          expect("[")
          out = +"["
          if peek == "^"
            take
            out << "^"
          end
          first = true
          subtraction = nil
          loop do
            char = peek
            raise Invalid if char.nil?

            if char == "]"
              raise Invalid if first

              take
              break
            elsif char == "-" && @chars[@pos + 1] == "["
              raise Invalid if first

              take
              subtraction = character_class
              expect("]")
              break
            end
            class_member(out)
            first = false
          end
          out << "]"
          # intersect as a nested pair, so that a leading "^" applies only to its own group
          subtraction ? "[#{out}&&[^#{subtraction}]]" : out
        end

        def class_member(out)
          low = class_atom
          if low.length > 1 && low.start_with?("[", '\p', '\P')
            out << low
            return
          end
          if peek == "-" && @chars[@pos + 1] && !["]", "["].include?(@chars[@pos + 1])
            take
            high = class_atom
            raise Invalid if high.length > 1 && high.start_with?("[", '\p', '\P')

            out << low << "-" << high
          else
            out << low
          end
        end

        def class_atom
          char = peek
          return escape if char == "\\"
          raise Invalid if char == "[" || char == "]"

          take
          char.match?(/[-&^\\]/) ? "\\#{char}" : char
        end
      end

      # A point in (possibly recurring) time. +seconds+ counts from midnight; +zone+ is in minutes, or
      # nil when the text has none.
      DateTime = Data.define(:kind, :year, :month, :day, :seconds, :zone) do
        def days
          y = (month <= 2) ? year - 1 : year
          era = y.div(400)
          yoe = y - era * 400
          doy = (153 * (month + ((month > 2) ? -3 : 9)) + 2) / 5 + day - 1
          era * 146_097 + yoe * 365 + yoe / 4 - yoe / 100 + doy - 719_468
        end

        def instant(offset = zone)
          days * 86_400 + seconds - (offset || 0) * 60
        end

        def normalized
          return self if zone.nil? || zone == 0

          total = instant
          date = XSD.civil(total.div(86_400))
          with(year: date[0], month: date[1], day: date[2], seconds: total % 86_400, zone: 0)
        end

        # nil when the order is indeterminate, which happens if only one side has a time zone
        def compare(other)
          return unless kind == other.kind
          return instant <=> other.instant if zone.nil? == other.zone.nil?

          if zone
            return -1 if instant < other.instant(840)
            return 1 if instant > other.instant(-840)
          else
            return -1 if instant(-840) < other.instant
            return 1 if instant(840) > other.instant
          end
          nil
        end
      end

      Duration = Data.define(:months, :seconds) do
        def compare(other)
          return seconds <=> other.seconds if months == other.months

          orders = Duration::REFERENCES.map { |start| after(start) <=> other.after(start) }.uniq
          (orders.length == 1) ? orders.first : nil
        end

        def after(start)
          total = start[0] * 12 + start[1] - 1 + months
          DateTime.new(:dateTime, total.div(12), total % 12 + 1, 1, 0, nil).instant + seconds
        end
      end
      Duration::REFERENCES = Ractor.make_shareable([[1696, 9], [1697, 2], [1903, 3], [1903, 7]])

      SingleFloat = Data.define(:value)
      QNameValue = Data.define(:uri, :name)
      HexBinary = Data.define(:text) do
        def length = text.length / 2
      end
      Base64Binary = Data.define(:text) do
        def length = text.length / 4 * 3 - text[/=*\z/].length
      end

      class ListValue < Array; end

      class << self
        def civil(days)
          z = days + 719_468
          era = z.div(146_097)
          doe = z - era * 146_097
          yoe = (doe - doe / 1460 + doe / 36_524 - doe / 146_096) / 365
          doy = doe - (365 * yoe + yoe / 4 - yoe / 100)
          mp = (5 * doy + 2) / 153
          month = mp + ((mp < 10) ? 3 : -9)
          [yoe + era * 400 + ((month <= 2) ? 1 : 0), month, doy - (153 * mp + 2) / 5 + 1]
        end

        # -1, 0, 1, or nil if the values cannot be ordered
        def compare(a, b)
          case a
          when Numeric then (b.is_a?(Numeric) && a.is_a?(Float) == b.is_a?(Float)) ? order_numbers(a, b) : nil
          when SingleFloat then b.is_a?(SingleFloat) ? order_numbers(a.value, b.value) : nil
          when DateTime then b.is_a?(DateTime) ? a.compare(b) : nil
          when Duration then b.is_a?(Duration) ? a.compare(b) : nil
          else equal?(a, b) ? 0 : nil
          end
        end

        def equal?(a, b)
          case a
          when Numeric, SingleFloat, DateTime, Duration then compare(a, b) == 0
          when ListValue
            b.is_a?(ListValue) && a.length == b.length && a.each_with_index.all? { |item, i| equal?(item, b[i]) }
          else a == b
          end
        end

        # The text that error messages use for a value.
        def canonical(value)
          case value
          when nil then ""
          when Integer, true, false then value.to_s
          when Rational then decimal(value)
          when Float then float(value)
          when SingleFloat then float(value.value)
          when DateTime then date_time(value.normalized)
          when Duration then duration(value)
          when QNameValue then value.uri ? "{#{value.uri}}#{value.name}" : value.name
          when HexBinary, Base64Binary then value.text
          when ListValue then value.map { |item| canonical(item) }.join(" ")
          else value.to_s
          end
        end

        private

        def order_numbers(a, b)
          return a <=> b unless a.is_a?(Float) && (a.nan? || b.nan?)
          return 0 if a.nan? && b.nan?

          a.nan? ? 1 : -1
        end

        def decimal(value)
          sign = (value < 0) ? "-" : ""
          value = value.abs
          whole = value.floor
          rest = value - whole
          digits = +""
          while rest != 0
            rest *= 10
            digits << rest.floor.to_s
            rest -= rest.floor
          end
          "#{sign}#{whole}.#{digits.empty? ? "0" : digits}"
        end

        def float(value)
          return "nan" if value.nan?
          return (value > 0) ? "inf" : "-inf" if value.infinite?

          format("%01.14e", value)
        end

        def date_time(value)
          zone = value.zone ? "Z" : ""
          case value.kind
          when :gYear then format("%04d", value.year)
          when :gMonth then format("--%02d", value.month)
          when :gDay then format("---%02d", value.day)
          when :gMonthDay then format("--%02d-%02d", value.month, value.day)
          when :gYearMonth then "#{format("%04d", value.year)}-#{format("%02d", value.month)}"
          when :date then format("%04d-%02d-%02d", value.year, value.month, value.day) + zone
          when :time then clock(value.seconds) + zone
          else "#{format("%04d-%02d-%02d", value.year, value.month, value.day)}T#{clock(value.seconds)}#{zone}"
          end
        end

        def clock(seconds)
          format("%02d:%02d:%02.14g", seconds.div(3600), seconds.div(60) % 60, seconds % 60)
        end

        def duration(value)
          months = value.months.abs
          seconds = value.seconds.abs
          format(
            "%sP%dY%dM%dDT%dH%dM%.14gS", (value.months < 0 || value.seconds < 0) ? "-" : "",
            months / 12, months % 12, seconds.div(86_400), seconds.div(3600) % 24, seconds.div(60) % 60, seconds % 60
          )
        end
      end

      # Maps text, already normalized for white space, to values.
      module Lexical
        ZONE = '(Z|[+-](?:0\d|1[0-3]):[0-5]\d|[+-]14:00)?'
        YEAR = '(-?(?:[1-9]\d{3,}|0\d{3}))'
        MONTH = "(0[1-9]|1[0-2])"
        DAY = '(0[1-9]|[12]\d|3[01])'
        CLOCK = '(?:([01]\d|2[0-3]):([0-5]\d):([0-5]\d(?:\.\d+)?)|24:00:00(?:\.0+)?)'
        DATE_TIMES = Ractor.make_shareable({
          dateTime: [/\A#{YEAR}-#{MONTH}-#{DAY}T#{CLOCK}#{ZONE}\z/o, [:year, :month, :day, :hour, :minute, :second, :zone]],
          date: [/\A#{YEAR}-#{MONTH}-#{DAY}#{ZONE}\z/o, [:year, :month, :day, :zone]],
          time: [/\A#{CLOCK}#{ZONE}\z/o, [:hour, :minute, :second, :zone]],
          gYearMonth: [/\A#{YEAR}-#{MONTH}#{ZONE}\z/o, [:year, :month, :zone]],
          gYear: [/\A#{YEAR}#{ZONE}\z/o, [:year, :zone]],
          gMonthDay: [/\A--#{MONTH}-#{DAY}#{ZONE}\z/o, [:month, :day, :zone]],
          gDay: [/\A---#{DAY}#{ZONE}\z/o, [:day, :zone]],
          gMonth: [/\A--#{MONTH}#{ZONE}\z/o, [:month, :zone]],
        })
        DURATION = /\A(-)?P(?=[\dT])(?:(\d+)Y)?(?:(\d+)M)?(?:(\d+)D)?(?:T(?=\d)(?:(\d+)H)?(?:(\d+)M)?(?:(\d+(?:\.\d*)?)S)?)?\z/
        MONTH_DAYS = [31, 28, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31].freeze
        FLOAT = /\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)(?:[eE][+-]?\d+)?\z/
        LANGUAGE = /\A[a-zA-Z]{1,8}(?:-[a-zA-Z0-9]{1,8})*\z/
        NCNAME = /\A#{Chars::NCNAME}\z/o
        NAME = /\A#{Chars::NAME}\z/o
        NMTOKEN = /\A#{Chars::NMTOKEN}\z/o
        QNAME = /\A(?:(#{Chars::NCNAME}):)?(#{Chars::NCNAME})\z/o
        INTEGERS = Ractor.make_shareable({
          integer: [nil, nil],
          nonPositiveInteger: [nil, 0],
          negativeInteger: [nil, -1],
          nonNegativeInteger: [0, nil],
          positiveInteger: [1, nil],
          long: [-2**63, 2**63 - 1],
          int: [-2**31, 2**31 - 1],
          short: [-2**15, 2**15 - 1],
          byte: [-128, 127],
          unsignedLong: [0, 2**64 - 1],
          unsignedInt: [0, 2**32 - 1],
          unsignedShort: [0, 65_535],
          unsignedByte: [0, 255],
        })

        class << self
          def parse(kind, text)
            case kind
            when :string, :anySimpleType, :normalizedString, :token then text
            when :boolean
              case text
              when "true", "1" then true
              when "false", "0" then false
              else FAIL
              end
            when :decimal then text.match?(/\A[+-]?(?:\d+(?:\.\d*)?|\.\d+)\z/) ? to_rational(text) : FAIL
            when :float then float(text) { |value| SingleFloat.new([value].pack("e").unpack1("e")) }
            when :double then float(text) { |value| value }
            when :duration then duration(text)
            when :hexBinary then text.match?(/\A(?:[0-9a-fA-F]{2})*\z/) ? HexBinary.new(text.upcase) : FAIL
            when :base64Binary then base64(text)
            when :anyURI then uri?(text) ? text : FAIL
            when :language then text.match?(LANGUAGE) ? text : FAIL
            when :Name then text.match?(NAME) ? text : FAIL
            when :NMTOKEN then text.match?(NMTOKEN) ? text : FAIL
            when :NCName, :ID, :IDREF, :ENTITY then text.match?(NCNAME) ? text : FAIL
            when :QName, :NOTATION then text.match?(QNAME) ? text : FAIL
            else
              if (bounds = INTEGERS[kind])
                return FAIL unless text.match?(/\A[+-]?\d+\z/)

                value = text.to_i
                ((bounds[0] && value < bounds[0]) || (bounds[1] && value > bounds[1])) ? FAIL : value
              else
                date_time(kind, text)
              end
            end
          end

          def uri?(text)
            escaped = text.gsub(/[^\x21-\x7E]|[<>"{}|\\^`']/) { |char| char.b.unpack("C*").map { |b| format("%%%02X", b) }.join }
            # without a scheme, there can be no colon before the first slash
            !escaped.match?(%r{\A(?![A-Za-z][A-Za-z0-9+.-]*:)[^/?#]*:}) && URIs.valid?(escaped)
          end

          private

          # String#to_r also reads fractions and exponents, but the caller has ruled those out
          def to_rational(text)
            text.end_with?(".") ? text.chop.to_r : text.sub(/\A([+-]?)\./, '\10.').to_r
          end

          def float(text)
            value = case text
            when "INF" then Float::INFINITY
            when "-INF" then -Float::INFINITY
            when "NaN" then Float::NAN
            when FLOAT then text.to_s.sub(/\.(?=[eE]|\z)/, "").sub(/\A([+-]?)\./, '\10.').to_f
            else return FAIL
            end
            yield value
          end

          def base64(text)
            text = text.delete(" ")
            return FAIL unless text.length % 4 == 0 && text.match?(%r{\A[A-Za-z0-9+/]*={0,2}\z})
            return FAIL if text.end_with?("==") ? !text.match?(/[AQgw]==\z/) : text.end_with?("=") && !text.match?(/[AEIMQUYcgkosw048]=\z/)

            Base64Binary.new(text)
          end

          def duration(text)
            match = DURATION.match(text) or return FAIL
            sign = match[1] ? -1 : 1
            Duration.new(
              sign * (match[2].to_i * 12 + match[3].to_i),
              sign * (match[4].to_i * 86_400 + match[5].to_i * 3600 + match[6].to_i * 60 + match[7].to_s.to_r),
            )
          end

          def date_time(kind, text)
            pattern, fields = DATE_TIMES.fetch(kind)
            match = pattern.match(text) or return FAIL
            values = fields.each_with_index.to_h { |field, index| [field, match[index + 1]] }
            year = values[:year] ? values[:year].to_i : 2000
            return FAIL if year == 0

            month = (values[:month] || 1).to_i
            day = (values[:day] || 1).to_i
            limit = (month == 2 && leap?(year)) ? 29 : MONTH_DAYS[month - 1]
            return FAIL if day > limit

            seconds = 0
            if values.key?(:hour)
              seconds = values[:hour] ? values[:hour].to_i * 3600 + values[:minute].to_i * 60 + values[:second].to_r : 86_400
            end
            if seconds == 86_400
              seconds = 0
              if kind == :dateTime
                year, month, day = XSD.civil(DateTime.new(kind, year, month, day, 0, nil).days + 1)
              end
            end
            DateTime.new(kind, year, month, day, seconds, zone(values[:zone]))
          end

          def leap?(year)
            (year % 4 == 0 && year % 100 != 0) || year % 400 == 0
          end

          def zone(text)
            return if text.nil?
            return 0 if text == "Z"

            minutes = text[1, 2].to_i * 60 + text[4, 2].to_i
            text.start_with?("-") ? -minutes : minutes
          end
        end
      end

      Facet = Struct.new(:type, :text, :node, :fixed, :value, :regexp) do
        def space = WHITE_SPACE.index(text)
      end
      WHITE_SPACE = ["preserve", "replace", "collapse"].freeze
      PRESERVE = 0
      REPLACE = 1
      COLLAPSE = 2

      class SimpleType
        attr_accessor :name, :ns, :node, :base, :variety, :item, :members, :facets, :facet_set, :global,
          :final, :white_space, :normalized_values, :builtin, :base_ref, :item_ref, :member_refs,
          :restriction, :stage, :has_facets

        def initialize(name, ns, node)
          @name = name
          @ns = ns
          @node = node
          @facets = []
          @facet_set = []
          @final = []
          @white_space = PRESERVE
          @stage = 0
        end

        def simple? = true
        def complex? = false
        def atomic? = @variety == :atomic
        def list? = @variety == :list
        def union? = @variety == :union
        def extension? = false
        def restriction? = @restriction

        # The nearest built-in type
        def basic
          type = self
          type = type.base until type.builtin
          type
        end

        def primitive
          type = basic
          type = type.base while type.base && type.base.builtin != :anySimpleType && type.base.is_a?(SimpleType)
          type
        end

        def union_members
          type = self
          type = type.base until type.members || type.base.nil?
          type.members || []
        end

        def list_item
          type = self
          type = type.base until type.item || type.base.nil?
          type.item
        end

        def derived_from_builtin?(kind)
          type = self
          while type.is_a?(SimpleType)
            return true if type.builtin == kind

            type = type.base
          end
          false
        end

        def normalize(text)
          case @white_space
          when COLLAPSE then text.match?(/[\t\n\r]|\A |  | \z/) ? text.tr("\t\n\r", " ").squeeze(" ").delete_prefix(" ").delete_suffix(" ") : text
          when REPLACE then text.tr("\t\n\r", " ")
          else text
          end
        end
      end

      BUILTINS = begin
        root = SimpleType.new("anySimpleType", NAMESPACE, nil)
        types = { "anySimpleType" => root }
        define = lambda do |base, names, space|
          names.each do |name|
            type = types[name] = SimpleType.new(name, NAMESPACE, nil)
            type.base = types.fetch(base)
            type.white_space = space
          end
        end
        define.call(
          "anySimpleType",
          ["string", "decimal", "date", "dateTime", "time", "gYear", "gYearMonth", "gMonth", "gMonthDay", "gDay", "duration",
            "float", "double", "boolean", "anyURI", "hexBinary", "base64Binary", "NOTATION", "QName",], COLLAPSE
        )
        types["string"].white_space = PRESERVE
        define.call("decimal", ["integer"], COLLAPSE)
        define.call("integer", ["nonPositiveInteger", "nonNegativeInteger", "long"], COLLAPSE)
        define.call("nonPositiveInteger", ["negativeInteger"], COLLAPSE)
        define.call("nonNegativeInteger", ["positiveInteger", "unsignedLong"], COLLAPSE)
        [["long", "int"], ["int", "short"], ["short", "byte"], ["unsignedLong", "unsignedInt"], ["unsignedInt", "unsignedShort"],
          ["unsignedShort", "unsignedByte"],].each { |base, name| define.call(base, [name], COLLAPSE) }
        define.call("string", ["normalizedString"], REPLACE)
        define.call("normalizedString", ["token"], COLLAPSE)
        define.call("token", ["language", "Name", "NMTOKEN"], COLLAPSE)
        define.call("Name", ["NCName"], COLLAPSE)
        define.call("NCName", ["ID", "IDREF", "ENTITY"], COLLAPSE)
        define.call("anySimpleType", ["ENTITIES", "IDREFS", "NMTOKENS"], COLLAPSE)
        types.each_value do |type|
          type.builtin = type.name.to_sym
          type.variety = :atomic
          type.global = true
          type.stage = 2
        end
        root.variety = :absent
        [["ENTITIES", "ENTITY"], ["IDREFS", "IDREF"], ["NMTOKENS", "NMTOKEN"]].each do |list, item|
          types[list].variety = :list
          types[list].item = types[item]
        end
        types.each_value { |type| Ractor.make_shareable(type) }
        types.freeze
      end

      # Checks text against simple types. The including class says how to resolve prefixes and what to
      # do with errors:
      #
      #   lookup_namespace(prefix, node), notation?(uri, name), entity?(name), claim_id(value, node),
      #   simple_type_error(code, value, type, node), facet_error(code, value, length, type, facet, node)
      module SimpleTypeChecker
        CODES = { atomic: 1824, list: 1825, union: 1826 }.freeze

        # The value, or FAIL. Errors are reported only if +report+ is set. +normalize+ asks for white
        # space to be normalized before the text appears in any message.
        def check_simple_type(type, text, report: true, normalize: false, normalized: false, node: nil)
          case type.variety
          when :atomic, :absent then check_atomic(type, text, report, normalize, normalized, node)
          when :list then check_list(type, text, report, normalize, normalized, node)
          else check_union(type, text, report, node)
          end
        end

        private

        def check_atomic(type, text, report, normalize, normalized, node)
          text = type.normalize(text) if !normalized && (normalize || type.normalized_values)
          basic = type.basic
          value = check_basic(basic.builtin, basic.normalize(text), node, report)
          if FAIL.equal?(value)
            simple_type_error(1824, text, type, node) if report
            return FAIL
          end
          return value unless type.has_facets

          check_facets(type, type.normalize(text), value, 0, report, node, text) ? value : FAIL
        end

        def check_basic(kind, text, node, report)
          value = Lexical.parse(kind, text)
          return value if FAIL.equal?(value)

          case kind
          when :QName, :NOTATION
            prefix, name = text.include?(":") ? text.split(":", 2) : [nil, text]
            uri = lookup_namespace(prefix, node)
            if prefix && uri.nil?
              qname_error(text, node) if report && kind == :QName
              return FAIL
            end
            return FAIL if kind == :NOTATION && !notation?(uri, name)

            QNameValue.new(uri, name)
          when :ENTITY then entity?(value) ? value : FAIL
          when :ID then claim_id(value, node) ? value : FAIL
          else value
          end
        end

        def check_list(type, text, report, normalize, normalized, node)
          text = type.normalize(text) if !normalized && (normalize || type.normalized_values)
          item = type.list_item
          values = ListValue.new
          failed = false
          text.split(/[ \t\n\r]+/).each do |part|
            next if part.empty?

            value = check_simple_type(item, part, report: report, normalized: true, node: node)
            if FAIL.equal?(value)
              failed = true
              break
            end
            values << value
          end
          failed ||= values.empty? && BUILTIN_LISTS.include?(type.builtin)
          failed = !check_facets(type, type.normalize(text), values, values.length, report, node, text) unless failed || !type.has_facets
          return values unless failed

          simple_type_error(1825, type.normalize(text), type, node) if report
          FAIL
        end

        def check_union(type, text, report, node)
          value = FAIL
          member = type.union_members.find do |candidate|
            value = check_simple_type(candidate, text, report: false, normalize: true, node: node)
            !FAIL.equal?(value)
          end
          if member
            text = member.normalize(text)
            return value if !type.has_facets || check_facets(type, text, value, 0, report, node, text)
          end
          simple_type_error(1826, text, type, node) if report
          FAIL
        end

        def check_facets(type, text, value, length, report, node, shown)
          valid = true
          unless type.union?
            type.facet_set.each do |facet|
              case facet.type
              when "whiteSpace", "pattern", "enumeration" then next
              when "length", "minLength", "maxLength"
                size = type.list? ? length : value_length(value, text)
                next if size.nil?
              end
              code = facet_violation(facet, value, size, shown) or next
              return false unless report

              facet_error(code, shown, size, type, facet, node)
              valid = false
            end
          end

          level = type
          level = level.base until level.builtin || level.facets.any? { |facet| facet.type == "enumeration" }
          unless level.builtin || level.facets.any? { |facet| facet.type == "enumeration" && XSD.equal?(facet.value, value) }
            return false unless report

            facet_error(1840, shown, 0, type, nil, node)
            valid = false
          end

          # patterns in one derivation step are alternatives; every step must match
          level = type
          until level.builtin
            patterns = level.facets.select { |facet| facet.type == "pattern" }
            unless patterns.empty? || patterns.any? { |facet| facet.regexp.match?(text) }
              return false unless report

              facet_error(1839, shown, 0, type, patterns.last, node)
              valid = false
              break
            end
            level = level.base
          end
          valid
        end

        def value_length(value, text)
          case value
          when HexBinary, Base64Binary then value.length
          when QNameValue then nil
          else text.length
          end
        end

        def facet_violation(facet, value, size, text)
          limit = facet.value
          case facet.type
          when "length" then 1830 if size != limit
          when "minLength" then 1831 if size < limit
          when "maxLength" then 1832 if size > limit
          when "minInclusive" then 1833 unless [0, 1].include?(XSD.compare(value, limit))
          when "maxInclusive" then 1834 unless [0, -1].include?(XSD.compare(value, limit))
          when "minExclusive" then 1835 unless XSD.compare(value, limit) == 1
          when "maxExclusive" then 1836 unless XSD.compare(value, limit) == -1
          when "totalDigits", "fractionDigits"
            _, whole, fraction = text.strip.match(/\A[+-]?0*(\d*)(?:\.(\d*?)0*)?\z/).to_a
            fraction = fraction.to_s
            if facet.type == "totalDigits"
              count = whole.to_s.length + fraction.length
              1837 if count > limit
            elsif fraction.length > limit
              1838
            end
          end
        end
      end

      # The wording that XML Schema errors share between schema documents and instances.
      module Messages
        private

        def qname(ns, name)
          ns ? "{#{ns}}#{name}" : name.to_s
        end

        def describe_type(type)
          text = type.global ? +"the " : +"the local "
          text << "#{type.variety} type" unless type.variety == :absent
          text << " '#{type.builtin ? "xs:#{type.name}" : qname(type.ns, type.name)}'" if type.global
          text
        end

        def enumeration_set(type)
          type = type.base until type.builtin || type.facets.any? { |facet| facet.type == "enumeration" }
          type.facets.select { |facet| facet.type == "enumeration" }.map { |facet| "'#{XSD.canonical(facet.value)}'" }.join(", ")
        end

        def facet_text(code, value, length, type, facet, attribute)
          text = "[facet '#{(code == 1840) ? "enumeration" : facet.type}'] "
          limit = facet && ((facet.value.is_a?(Integer) && facet.type.match?(/ength/)) ? facet.value : facet.text)
          text + case code
          when 1830, 1831, 1832
            problem = {
              1830 => "this differs from the allowed length of",
              1831 => "this underruns the allowed minimum length of",
              1832 => "this exceeds the allowed maximum length of",
            }[code]
            "The value #{"'#{value}' " if attribute}has a length of '#{length}'; #{problem} '#{limit}'."
          when 1833 then "The value '#{value}' is less than the minimum value allowed ('#{limit}')."
          when 1834 then "The value '#{value}' is greater than the maximum value allowed ('#{limit}')."
          when 1835 then "The value '#{value}' must be greater than '#{limit}'."
          when 1836 then "The value '#{value}' must be less than '#{limit}'."
          when 1837 then "The value '#{value}' has more digits than are allowed ('#{limit}')."
          when 1838 then "The value '#{value}' has more fractional digits than are allowed ('#{limit}')."
          when 1839 then "The value '#{value}' is not accepted by the pattern '#{limit}'."
          else "The value '#{value}' is not an element of the set {#{enumeration_set(type)}}."
          end
        end
      end
    end
  end
end
