# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # The extension modules of http://exslt.org that libexslt implements, and a few Saxon functions
      module EXSLT
        COMMON = "http://exslt.org/common"
        MATH = "http://exslt.org/math"
        SETS = "http://exslt.org/sets"
        FUNC = "http://exslt.org/functions"
        STRINGS = "http://exslt.org/strings"
        DYNAMIC = "http://exslt.org/dynamic"
        DATES = "http://exslt.org/dates-and-times"
        XT = "http://www.jclark.com/xt"
        LIBXSLT = "http://xmlsoft.org/XSLT/namespace"
        SAXON = "http://icl.com/saxon"

        V = XPath::Values
        MAX_NESTING = 200

        # func:function
        Function = Struct.new(:params, :content)

        class << self
          def define_function(style, compiler, element)
            name = element._attr_ns("name", nil)&._value
            prefix, local = Pure.split_qname(name) if name
            return style.log.compile_message("func:function: not a QName\n") if prefix.nil?

            ns = element._find_ns(prefix)
            return style.log.compile_message("func:function: undeclared prefix #{prefix}\n") if ns.nil?

            content = compiler.content(element)
            params = content.take_while { |c| c.is_a?(Instructions::Parameter) }
            if style.functions.key?([ns._href, local])
              return style.error(element, "Failed to register function {#{ns._href}}#{local}\n")
            end

            style.functions[[ns._href, local]] = Function.new(params, content.drop(params.length))
          end

          # URI => name => callable for the functions declared in the stylesheet
          def declared(transformer)
            table = {}
            transformer.style.chain.each do |style|
              style.functions.each do |(uri, name), function|
                (table[uri] ||= {})[name] ||= lambda do |env, _n, _p, _s, *args|
                  env.host.call_function(function, "{#{uri}}#{name}", args)
                end
              end
            end
            table
          end

          # A document of its own for nodes made by a function
          def container
            XML::Document._blank
          end

          def element(name, text, doc)
            element = Pure.new_element(+name, doc)
            element._append(Pure.new_text(+text, doc)) unless text.empty?
            doc._append(element)
            element
          end

          def text(string)
            doc = container
            text = Pure.new_text(+string, doc)
            doc._append(text)
            [text]
          end

          def set(value)
            raise XPath::Failure, 1211 unless value.is_a?(Array)

            value
          end

          def number(value)
            V.number(value)
          end

          def string(value)
            V.string(value)
          end

          # Namespace nodes are made on the fly, so different objects can be the same node.
          def identity(node)
            (node._type == 18) ? [node._parent.__id__, node._prefix] : node.__id__
          end

          def identities(nodes)
            nodes.to_h { |n| [identity(n), true] }
          end

          def numbers(nodes)
            list = set(nodes).map { |n| V.parse_number(V.string_value(n)) }
            list.any?(&:nan?) ? [] : list
          end

          def extreme(nodes, kind)
            numbers = numbers(nodes)
            best = numbers.public_send(kind)
            nodes.each_index.select { |i| numbers[i] == best && best }.map { |i| nodes[i] }
          end

          CONSTANTS = {
            "PI" => "3.1415926535897932384626433832795028841971693993751",
            "E" => "2.71828182845904523536028747135266249775724709369996",
            "SQRRT2" => "1.41421356237309504880168872420969807856967187537694",
            "LN2" => "0.69314718055994530941723212145817656807550013436025",
            "LN10" => "2.30258509299404568402",
            "LOG2E" => "1.4426950408889634074",
            "SQRT1_2" => "0.70710678118654752440",
          }.freeze

          def constant(name, precision)
            digits = CONSTANTS[name]
            return Float::NAN if digits.nil? || precision.nan? || precision < 1

            V.parse_number((precision <= digits.length) ? digits[0, precision.to_i] : digits)
          end

          def math(*arguments)
            yield(*arguments).to_f
          rescue Math::DomainError
            Float::NAN
          end

          # nodes before (or after) the first node of +other+
          def partition(nodes, other, after)
            return nodes if set(other).empty?

            index = set(nodes).index { |n| n.equal?(other[0]) } or return []
            after ? nodes[(index + 1)..] : nodes[0, index]
          end

          def tokenize(str, delimiters)
            doc = container
            tokens = if delimiters.empty? then str.chars
            else str.split(/[#{Regexp.escape(delimiters)}]/).reject(&:empty?)
            end
            tokens.map { |token| element("token", token, doc) }
          end

          def split(str, delimiter)
            doc = container
            tokens = if delimiter.empty? then str.chars
            else str.split(/#{Regexp.escape(delimiter)}/i).reject(&:empty?)
            end
            tokens.map { |token| element("token", token, doc) }
          end

          def encode_uri(str, all, encoding)
            return "" unless encoding == "UTF-8"

            kept = all ? /[^A-Za-z0-9\-_.!~*'()@]/n : %r{[^A-Za-z0-9\-_.!~*'();/?:@&=+$,\[\]]}n
            str.b.gsub(kept) { |c| format("%%%02X", c.ord) }.force_encoding(Encoding::UTF_8)
          end

          def decode_uri(str, encoding)
            return "" unless encoding == "UTF-8"

            result = str.b.gsub(/%(\h\h)/n) { ::Regexp.last_match(1).hex.chr }.force_encoding(Encoding::UTF_8)
            result.valid_encoding? ? result[/\A[^\0]*/] : ""
          end

          def padding(length, str)
            str = " " if str.empty?
            length = if length.nan? || length < 0 then 0
            else [length, 100_000].min.to_i
            end
            (str * ((length / str.length) + 1))[0, length]
          end

          def align(str, padding, alignment)
            return str[0, padding.length] if str.length >= padding.length

            missing = padding.length - str.length
            case alignment
            when "right" then padding[0, missing] + str
            when "center"
              left = missing / 2
              padding[0, left] + str + padding[(left + str.length)..]
            else str + padding[str.length..]
            end
          end

          def replace(str, search, replacement)
            search = search.is_a?(Array) ? search.map { |n| V.string_value(n) } : [string(search)]
            replacement = replacement.is_a?(Array) ? replacement.map { |n| V.string_value(n) } : [string(replacement)]
            pairs = {}
            search.each_with_index { |s, i| pairs[s] ||= replacement[i] || "" }
            filler = pairs.delete("")
            filler = nil if filler && filler.empty?
            return text(str) if pairs.empty? && filler.nil?

            out = +""
            pattern = Regexp.union(pairs.keys.sort_by { |s| -s.bytesize }) unless pairs.empty?
            ss = StringScanner.new(str)
            plain = false
            until ss.eos?
              if pattern && (match = ss.scan(pattern))
                out << pairs[match]
                plain = false
              else
                out << filler if filler && plain
                out << ss.getch
                plain = true
              end
            end
            text(out)
          end

          def evaluate(env, node, position, size, source)
            source = string(source)
            return [] if source.empty?

            # Every level gives up at once when the nesting is too deep.
            depth = Thread.current[:nokogiri_dyn_depth] || 0
            raise XPath::Failure, 1226 if depth >= MAX_NESTING

            begin
              Thread.current[:nokogiri_dyn_depth] = depth + 1
              XPath.compile(source).value(env, node, position, size)
            ensure
              Thread.current[:nokogiri_dyn_depth] = depth
            end
          rescue XPath::Failure => e
            raise if e.code == 1226 && depth > 0

            env.host.message("#{e.message}\n") unless e.is_a?(Transformer::Reported)
            env.host.message("dyn:evaluate() : unable to evaluate expression '#{source}'\n")
            []
          end

          def map(env, nodes, source)
            source = string(source)
            set(nodes)
            return [] if source.empty?

            expression = XPath.compile(source)
            depth = Thread.current[:nokogiri_dyn_depth] || 0
            raise XPath::Failure, 1226 if depth >= MAX_NESTING

            Thread.current[:nokogiri_dyn_depth] = depth + 1
            doc = container
            result = []
            nodes = XPath::Order.sort(nodes, env.mixed)
            nodes.each_with_index do |node, i|
              case (value = expression.value(env, node, i + 1, nodes.length))
              when Array then result.concat(value)
              when true then result << typed("boolean", "true", doc)
              when false then result << typed("boolean", "", doc)
              when Float then result << typed("number", V.string(value), doc)
              else result << typed("string", value, doc)
              end
            end
            result.uniq(&:__id__)
          ensure
            Thread.current[:nokogiri_dyn_depth] = depth if depth
          end

          def typed(name, value, doc)
            element = element(name, value, doc)
            element._ns = element._define_ns("exsl", COMMON)
            element
          end

          def line_number(nodes)
            node = nodes[0] or return -1.0
            node = node._parent if node._type == 18
            node._line.to_f
          end

          private

          # Drop the context and check the number of arguments.
          def function(range, &block)
            code = Ractor.make_shareable(block)
            lambda do |_env, _node, _position, _size, *args|
              raise XPath::Failure, 1212 unless range.cover?(args.length)

              code.call(*args)
            end
          end

          def contextual(range, &block)
            code = Ractor.make_shareable(block)
            lambda do |env, node, position, size, *args|
              raise XPath::Failure, 1212 unless range.cover?(args.length)

              code.call(env, node, position, size, *args)
            end
          end
        end

        numeric = ->(name) { function(1..1) { |x| math(number(x)) { |n| Math.public_send(name, n) } } }

        # func:result
        class Result < Instructions::Instruction
          def compile(style)
            check(style)
            source = @element._attr_ns("select", nil)&._value or return
            @select = style.expression(source)
            style.log.errors += 1 if @select.nil?
          end

          def run(transformer)
            slot = transformer.result_slot
            if slot.nil? then nil
            elsif slot.any?
              transformer.message("func:result already instanciated\n")
              slot[1] = true
            elsif @select
              if @content.empty?
                value = transformer.evaluate(@select, @namespaces)
                value.nil? ? transformer.message("exsltFuncResultElem: ret == NULL\n") : slot[0] = value
              else
                transformer.message("func:result content must be empty if the function has a select attribute\n")
                slot[1] = true
              end
            else
              slot[0] = @content.empty? ? "" : transformer.fragment(@content)
            end
          end

          private

          def check(style)
            sibling = @element
            while (sibling = sibling._next)
              next if sibling._type != T_ELEMENT || XSLT.element?(sibling, "fallback")

              return problem(style, "exsltFuncResultElem: only xsl:fallback is allowed to follow func:result")
            end
            parent = @element
            while (parent = parent._parent)
              if XSLT.element?(parent, "stylesheet")
                return problem(style, "func:result element not a descendant of a func:function")
              elsif parent._type == T_ELEMENT && parent._ns&._href == FUNC
                return if parent._name == "function"

                if parent._name == "result"
                  return problem(style, "func:result element not allowed within another func:result element")
                end
              elsif XSLT.element?(parent, "variable") || XSLT.element?(parent, "param")
                return problem(style, "func:result element not allowed within a variable binding element")
              end
            end
          end

          def problem(style, message)
            style.log.compile_message("#{message}\n")
            style.log.errors += 1
          end
        end

        NODE_SET = Ractor.make_shareable(lambda do |env, _n, _p, _s, *args|
          problem = if args.length != 1 then "node-set() : expects one result-tree arg\n"
          elsif !args[0].is_a?(Array) then "node-set() invalid arg expecting a result tree\n"
          end
          if problem
            env.host.error(nil, problem)
            raise Transformer::Reported
          end

          [*args[0]]
        end)

        date = ->(range, name) { function(range) { |*args| Dates.public_send(name, *args.map { |a| string(a) }) } }

        FUNCTIONS = Ractor.make_shareable({
          COMMON => {
            "node-set" => function(1..1) { |a| a.is_a?(Array) ? [*a] : text(string(a)) },
            "object-type" => function(1..1) do |a|
              case a
              when Fragment then "RTF"
              when Array then "node-set"
              when String then "string"
              when Float then "number"
              when true, false then "boolean"
              else "external"
              end
            end,
          },
          MATH => {
            "min" => function(1..1) { |a| numbers(a).min || Float::NAN },
            "max" => function(1..1) { |a| numbers(a).max || Float::NAN },
            "highest" => function(1..1) { |a| extreme(a, :max) },
            "lowest" => function(1..1) { |a| extreme(a, :min) },
            "constant" => function(2..2) { |name, precision| constant(string(name), number(precision)) },
            "random" => function(0..0) { rand },
            "abs" => function(1..1) { |a| number(a).abs },
            "power" => function(2..2) do |a, b|
              math(number(a), number(b)) { |x, y| (r = x**y).is_a?(Complex) ? Float::NAN : r }
            end,
            "atan2" => function(2..2) { |a, b| Math.atan2(number(a), number(b)) },
            **["sqrt", "log", "sin", "cos", "tan", "asin", "acos", "atan", "exp"].to_h { |n| [n, numeric.call(n)] },
          },
          SETS => {
            "difference" => function(2..2) do |a, b|
              other = identities(set(b))
              set(a).reject { |n| other.key?(identity(n)) }
            end,
            "intersection" => function(2..2) do |a, b|
              other = identities(set(b))
              set(a).select { |n| other.key?(identity(n)) }
            end,
            "distinct" => function(1..1) { |a| set(a).uniq { |n| V.string_value(n) } },
            "has-same-node" => function(2..2) do |a, b|
              other = identities(set(b))
              set(a).any? { |n| other.key?(identity(n)) }
            end,
            "leading" => function(2..2) { |a, b| partition(a, b, false) },
            "trailing" => function(2..2) { |a, b| partition(a, b, true) },
          },
          STRINGS => {
            "tokenize" => function(1..2) { |a, b = "\t\r\n "| tokenize(string(a), string(b)) },
            "split" => function(1..2) { |a, b = " "| split(string(a), string(b)) },
            "encode-uri" => function(2..3) { |a, all, enc = "UTF-8"| encode_uri(string(a), V.boolean(all), string(enc)) },
            "decode-uri" => function(1..2) { |a, enc = "UTF-8"| decode_uri(string(a), string(enc)) },
            "padding" => function(1..2) { |a, b = " "| padding(number(a), string(b)) },
            "align" => function(2..3) { |a, b, c = ""| align(string(a), string(b), string(c)) },
            "concat" => function(1..1) { |a| set(a).map { |n| V.string_value(n) }.join },
            "replace" => function(3..3) { |a, b, c| replace(string(a), b, c) },
          },
          DYNAMIC => {
            "evaluate" => contextual(1..1) { |env, node, position, size, a| evaluate(env, node, position, size, a) },
            "map" => contextual(2..2) { |env, _n, _p, _s, a, b| map(env, a, b) },
          },
          DATES => {
            "add" => date.call(2..2, :add),
            "add-duration" => date.call(2..2, :add_duration),
            "date" => date.call(0..1, :date),
            "date-time" => date.call(0..0, :date_time),
            "day-abbreviation" => date.call(0..1, :day_abbreviation),
            "day-in-month" => date.call(0..1, :day_in_month),
            "day-in-week" => date.call(0..1, :day_in_week),
            "day-in-year" => date.call(0..1, :day_in_year),
            "day-name" => date.call(0..1, :day_name),
            "day-of-week-in-month" => date.call(0..1, :day_of_week_in_month),
            "difference" => date.call(2..2, :difference),
            "duration" => date.call(0..1, :duration),
            "hour-in-day" => date.call(0..1, :hour_in_day),
            "leap-year" => date.call(0..1, :leap_year),
            "minute-in-hour" => date.call(0..1, :minute_in_hour),
            "month-abbreviation" => date.call(0..1, :month_abbreviation),
            "month-in-year" => date.call(0..1, :month_in_year),
            "month-name" => date.call(0..1, :month_name),
            "second-in-minute" => date.call(0..1, :second_in_minute),
            "seconds" => date.call(0..1, :seconds),
            "sum" => function(1..1) { |a| Dates.sum(set(a).map { |n| V.string_value(n) }) },
            "time" => date.call(0..1, :time),
            "week-in-month" => date.call(0..1, :week_in_month),
            "week-in-year" => date.call(0..1, :week_in_year),
            "year" => date.call(0..1, :year),
          },
          LIBXSLT => { "node-set" => NODE_SET },
          XT => { "node-set" => NODE_SET },
          SAXON => {
            "node-set" => NODE_SET,
            "expression" => function(1..1) { |a| XPath.compile(string(a)) },
            "eval" => contextual(1..1) do |env, node, position, size, a|
              raise XPath::Failure, 1211 unless a.is_a?(XPath::Expression)

              a.value(env, node, position, size)
            end,
            "evaluate" => contextual(1..1) do |env, node, position, size, a|
              XPath.compile(string(a)).value(env, node, position, size)
            end,
            "line-number" => contextual(0..1) { |_e, node, _p, _s, a = [node]| line_number(set(a)) },
            "systemId" => contextual(0..0) { |env, *| env.doc._url || "" },
          },
        })
      end
    end
  end
end
