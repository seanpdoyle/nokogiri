# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # Section 7.7, xsl:number
      module Numbers
        LETTER_OR_DIGIT = /[\p{L}\p{Nd}]/
        ZEROS = /\A\p{Nd}\z/

        Token = Struct.new(:kind, :width, :zero, :separator)
        DEFAULT = Token.new("0", 1, 48, nil).freeze

        class << self
          # The numbers for +node+, outermost first
          def count(transformer, node, level, count, from)
            case level
            when "single" then multiple(transformer, node, count, from, 1)
            when "multiple" then multiple(transformer, node, count, from, 1024).reverse
            when "any" then any(transformer, node, count, from)
            else []
            end
          end

          def format(numbers, source, separator, group, transformer)
            prefix, tokens, suffix = tokenize(source)
            out = +prefix
            numbers.each_with_index do |number, i|
              number = (number + 0.5).floor.to_f unless number.nan? || number.infinite?
              if number < 0
                transformer.message("error\nxsl-number : negative value\n")
                number = 0.0
              end
              token = tokens[i] || tokens.last || DEFAULT
              out << (token.separator || ".") if i > 0
              out << one(number, token, separator, group)
            end
            out << suffix
          end

          # Digits of the integral part of +number+, grouped and padded to +width+
          def decimal(number, width, zero = 48, separator = nil, group = 0)
            digits = (number < 1) ? "" : number.floor.to_s
            digits = digits.rjust(width, "0")
            if separator && group > 0
              digits = digits.reverse.scan(/.{1,#{group}}/).join("\0").reverse.gsub("\0", separator)
            end
            (zero == 48) ? digits : digits.gsub(/[0-9]/) { |d| [d.ord - 48 + zero].pack("U") }
          end

          private

          def tokenize(source)
            ss = StringScanner.new(source)
            prefix = ss.scan(/[^\p{L}\p{Nd}]*/)
            tokens = []
            separator = nil
            until ss.eos?
              if (digits = ss.scan(/\p{Nd}+/))
                value = digits[-1].ord
                zero = zero_of(value)
                leading = digits[0..-2].each_char.all? { |c| c.ord == zero }
                tokens << if leading && value == zero + 1
                  Token.new("0", digits.length, zero, separator)
                else
                  Token.new("0", 1, 48, separator)
                end
              else
                tokens << Token.new(ss.scan(/[AaIi](?![\p{L}\p{Nd}])/) || "0", 1, 48, separator)
              end
              ss.skip(/[\p{L}\p{Nd}]+/)
              separator = ss.scan(/[^\p{L}\p{Nd}]+/)
            end
            [prefix, tokens, separator || ""]
          end

          # The code point of zero in the same script
          def zero_of(code)
            code -= 1 while [code - 1].pack("U").match?(ZEROS) && [code].pack("U").unicode_normalize(:nfkd) != "0"
            code
          end

          def one(number, token, separator, group)
            return "NaN" if number.nan?
            return "Infinity" if number.infinite?

            case token.kind
            when "A", "a"
              return decimal(number, 1, 48, separator, group) if number < 1

              letters = +""
              n = number.to_i
              while n > 0
                n, digit = (n - 1).divmod(26)
                letters << (digit + 65).chr
              end
              letters.reverse!
              (token.kind == "a") ? letters.downcase : letters
            when "I", "i"
              return decimal(number, 1, 48, separator, group) if number < 1 || number > 5000

              numeral = roman(number.to_i)
              (token.kind == "i") ? numeral.downcase : numeral
            else decimal(number, token.width, token.zero, separator, group)
            end
          end

          ROMAN = {
            1000 => "M", 900 => "CM", 500 => "D", 400 => "CD", 100 => "C", 90 => "XC", 50 => "L", 40 => "XL", 10 => "X",
            9 => "IX", 5 => "V", 4 => "IV", 1 => "I",
          }.freeze

          def roman(number)
            out = +""
            ROMAN.each do |value, letters|
              while number >= value
                out << letters
                number -= value
              end
            end
            out
          end

          def counted?(transformer, node, pattern, origin)
            return matches?(transformer, node, pattern) if pattern

            node._type == origin._type && node._name == origin._name && node._ns&._href == origin._ns&._href
          end

          def matches?(transformer, node, pattern)
            pattern.any? { |alternative| alternative.match?(node, transformer) }
          end

          def multiple(transformer, node, count, from, max)
            numbers = []
            ancestor = node
            while ancestor && ancestor._type != T_DOCUMENT
              break if from && matches?(transformer, ancestor, from)

              if counted?(transformer, ancestor, count, node)
                numbers << position(transformer, ancestor, count, node)
                break if numbers.length >= max
              end
              ancestor = ancestor._parent
            end
            numbers
          end

          def position(transformer, ancestor, count, node)
            return 1.0 if ancestor._type == 18

            n = 1
            sibling = ancestor
            while (sibling = sibling._prev)
              n += 1 if counted?(transformer, sibling, count, node)
            end
            n.to_f
          end

          def any(transformer, node, count, from)
            n = 0
            current = node
            while current
              n += 1 if counted?(transformer, current, count, node)
              break if from && matches?(transformer, current, from)
              break if current._type == T_DOCUMENT || current._type == T_HTML_DOCUMENT

              if current._type == T_ATTRIBUTE || current._type == 18 || (previous = previous(current)).nil?
                current = current._parent
              else
                current = previous
                current = current._last while current._type == T_ELEMENT && current._last
              end
            end
            [n.to_f]
          end

          def previous(node)
            node = node._prev
            node = node._prev while node && (node._type == T_DTD || node._type == T_XINCLUDE_START ||
              node._type == T_XINCLUDE_END)
            node
          end
        end
      end

      # Section 12.3, format-number()
      class NumberFormat
        class Malformed < StandardError; end

        MAX_EXPONENT = 308

        class << self
          # Yields if the picture is malformed; a default one is used then.
          def format(number, picture, symbols, &block)
            return symbols["NaN"] if number.nan?

            new(picture, symbols).format(number, &block)
          end
        end

        def initialize(picture, symbols)
          @picture = picture
          @symbols = symbols
          @zero = symbols["zero-digit"][0] || ""
          @digit = symbols["digit"][0] || ""
          @point = symbols["decimal-separator"][0] || ""
          @group = symbols["grouping-separator"]
          @percent = symbols["percent"][0] || ""
          @permille = symbols["per-mille"][0] || ""
          @separator = symbols["pattern-separator"][0] || ""
          @special = [@zero, @digit, @point, @group[0], @separator].compact
        end

        def format(number)
          begin
            sign = parse(number)
          rescue Malformed
            yield
            sign = number < 0
            @prefix = @suffix = ""
            @integer_hashes = 0
            @integer_digits = @fraction_digits = 1
            @fraction_hashes = 4
            @group_size = -1
            @multiplier = 1
            @force_point = true
          end
          number *= @multiplier
          return ((number < 0) ? @symbols["minus-sign"] : "") + @symbols["infinity"] if number.infinite?

          "#{@symbols["minus-sign"][0] if sign}#{@prefix}#{digits(number.abs)}#{@suffix}"
        end

        private

        def digits(number)
          limit = [@fraction_digits + @fraction_hashes, MAX_EXPONENT].min
          scale = 10.0**limit
          number += 0.5 / scale
          number -= number.remainder(1 / scale)
          zero = @zero.empty? ? 48 : @zero.ord
          group = @group.empty? ? "," : @group[0]
          out = Numbers.decimal(number.floor, @integer_digits, zero, group, @group_size)
          if @integer_digits + @integer_hashes + @fraction_digits == 0 && @fraction_hashes > 0
            @fraction_digits += 1
            @fraction_hashes -= 1
          end
          out += @zero if number.floor == 0 && @integer_digits + @fraction_digits == 0
          if @fraction_digits + @fraction_hashes == 0
            out += @point if @force_point
            return out
          end

          fraction = number - number.floor
          return out if fraction == 0 && @fraction_digits == 0

          out += @point
          fraction = (scale * fraction + 0.5).floor.to_f
          optional = @fraction_hashes
          while optional > 0 && fraction.remainder(10.0) < 1.0
            fraction /= 10.0
            optional -= 1
          end
          out + Numbers.decimal(fraction.floor, @fraction_digits + optional, zero)
        end

        # Returns whether a minus sign has to be added.
        def parse(number)
          @chars = @picture.chars
          @pos = 0
          @integer_hashes = @integer_digits = @fraction_digits = @fraction_hashes = 0
          @group_size = -1
          @multiplier = 1
          @multiplied = false
          @force_point = false
          @prefix = affix
          integer_part
          fraction_part
          @suffix = affix
          raise Malformed if char && char != @separator
          return false if number >= 0

          separator = @chars.index(@separator) or return true
          negative(separator)
          false
        end

        def char
          @chars[@pos]
        end

        def grouping?
          !@group.empty? && @chars[@pos, @group.length]&.join == @group
        end

        # Text around the digits. Quotes protect special characters.
        def affix
          text = +""
          while (c = char)
            if c == "'"
              @pos += 1
              c = char or raise Malformed
            elsif @special.include?(c)
              break
            elsif c == @percent then multiply(100)
            elsif c == @permille then multiply(1000)
            end
            text << c
            @pos += 1
          end
          text
        end

        def multiply(factor)
          raise Malformed if @multiplied

          @multiplier = factor
          @multiplied = true
        end

        def integer_part
          pending = nil
          while (c = char) && c != @point && c != @separator
            if pending
              @multiplier = pending
              @multiplied = true
              pending = nil
            end
            if c == @digit
              raise Malformed if @integer_digits > 0

              @integer_hashes += 1
              @group_size += 1 if @group_size >= 0
            elsif c == @zero
              @integer_digits += 1
              @group_size += 1 if @group_size >= 0
            elsif grouping?
              @group_size = 0
              @pos += @group.length
              next
            elsif c == @percent || c == @permille
              raise Malformed if @multiplied

              pending = (c == @percent) ? 100 : 1000
            else
              break
            end
            @pos += 1
          end
          @pending = pending
        end

        def fraction_part
          pending = @pending
          if char && char == @point
            @force_point = true
            @pos += 1
            while (c = char)
              if c == @zero
                raise Malformed if @fraction_hashes != 0

                @fraction_digits += 1
              elsif c == @digit then @fraction_hashes += 1
              elsif c == @percent || c == @permille
                raise Malformed if @multiplied

                pending = (c == @percent) ? 100 : 1000
                @pos += 1
                next
              elsif c != @group[0] then break
              end
              @pos += 1
              if pending
                @multiplier = pending
                @multiplied = true
                pending = nil
              end
            end
          end
          # a trailing percent sign belongs to the suffix
          @pos -= 1 if pending
        end

        def negative(separator)
          @pos = separator + 1
          @multiplied = false
          prefix = affix
          pending = false
          while (c = char)
            if c == @percent || c == @permille
              raise Malformed if @multiplied

              @multiplied = true
              pending = true
            elsif @special.include?(c) then pending = false
            else
              break
            end
            @pos += 1
          end
          if pending
            @multiplied = false
            @pos -= 1
          end
          suffix = char ? affix : ""
          raise Malformed if char
          return if prefix == @prefix && suffix == @suffix

          @prefix = prefix
          @suffix = suffix
        end
      end
    end
  end
end
