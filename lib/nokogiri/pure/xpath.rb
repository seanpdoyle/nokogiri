# frozen_string_literal: true

require "strscan"

module Nokogiri
  module Pure
    # XPath 1.0 (https://www.w3.org/TR/1999/REC-xpath-19991116/).
    #
    # Expressions are compiled once into a tree of small objects, which is cached by source text and
    # shared between contexts. Values are Float, String, true/false and Array (a node-set).
    module XPath
      MESSAGES = {
        1202 => "Unfinished literal", 1203 => "Start of literal", 1204 => "Expected $ for variable reference",
        1205 => "Undefined variable", 1206 => "Invalid predicate", 1207 => "Invalid expression",
        1208 => "Missing closing curly brace", 1209 => "Unregistered function", 1210 => "Invalid operand",
        1211 => "Invalid type", 1212 => "Invalid number of arguments", 1213 => "Invalid context size",
        1214 => "Invalid context position", 1219 => "Undefined namespace prefix", 1223 => "Stack usage error",
        1226 => "Recursion limit exceeded",
      }.freeze

      class Failure < StandardError
        attr_reader :code, :position

        def initialize(code, position = nil)
          @code = code
          @position = position
          super(MESSAGES[code])
        end
      end

      NOKOGIRI_URI = "http://www.nokogiri.org/default_ns/ruby/extensions_functions"
      BUILTIN_URI = "https://www.nokogiri.org/default_ns/ruby/builtins"

      # What an expression may refer to: namespaces, variables, functions.
      class Env
        attr_reader :variables
        # +mixed+ is true when node-sets may span several documents, :documents if all of their nodes
        # are known to be attached to one
        attr_accessor :doc, :handler, :mixed, :current, :host, :namespaces, :functions

        def initialize(doc)
          @doc = doc
          @namespaces = { "xml" => XML_NS }
          @variables = {}
          @functions = nil
          @handler = nil
          @mixed = false
        end

        def functions!
          @functions ||= {}
        end

        def uri(prefix)
          @namespaces[prefix] || raise(Failure, 1219)
        end

        def function(uri, name)
          @functions&.dig(uri, name)
        end

        def variable(uri, name)
          return host.xpath_variable(uri, name) if @host

          key = uri ? [uri, name] : name
          @variables.fetch(key) { raise(Failure, 1205) }
        end
      end

      # A namespace node: unlike a declaration, it belongs to exactly one element.
      class NamespaceNode < XML::Namespace
        attr_accessor :_parent, :_document, :_rank

        class << self
          def for(namespace, element, rank = 0)
            node = _new(namespace._prefix, namespace._href, element._document)
            node._rank = rank
            node._parent = element
            node._document = element._document
            node
          end
        end

        def _type
          18
        end

        def _name
          @_prefix || ""
        end

        def _ns
          nil
        end

        def _order
          @_parent._order + 0.5 + (@_rank * 0.0001)
        end

        def _first
        end

        def _attrs
        end

        def _content
          @_href
        end
      end

      module Values
        module_function

        def string_value(node)
          case node._type
          when T_TEXT, T_CDATA, T_COMMENT, T_PI, 18 then node._content || ""
          when T_ATTRIBUTE then node._value
          else node._text_content
          end
        end

        def string(value)
          case value
          when String then value
          when Float then number_to_string(value)
          when true then "true"
          when false then "false"
          when Array then value.empty? ? "" : string_value(first_in_order(value))
          else value.to_s
          end
        end

        NUMBER = /\A[ \t\r\n]*(-?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?)[ \t\r\n]*\z/

        def number(value)
          case value
          when Float then value
          when true then 1.0
          when false then 0.0
          when String then parse_number(value)
          when Array then parse_number(string(value))
          else parse_number(value.to_s)
          end
        end

        def parse_number(str)
          match = NUMBER.match(str) or return Float::NAN
          text = match[1]
          text = "0#{text}" if text.start_with?(".")
          text = "-0#{text[1..]}" if text.start_with?("-.")
          text.sub(/\.(?=[eE]|\z)/, "").to_f
        end

        def boolean(value)
          case value
          when true, false then value
          when Float then !(value.nan? || value == 0.0)
          else !value.empty?
          end
        end

        def number_to_string(number)
          return "NaN" if number.nan?
          return (number > 0) ? "Infinity" : "-Infinity" if number.infinite?
          return "0" if number == 0
          return number.to_i.to_s if number.abs < 2_147_483_648 && number == number.floor

          magnitude = number.abs
          if magnitude > 1e9 || magnitude < 1e-5
            mantissa, exponent = format("%.14e", number).split("e")
            "#{strip_zeros(mantissa)}e#{exponent}"
          else
            integer_digits = Math.log10(magnitude).floor + 1
            strip_zeros(format("%.#{15 - integer_digits}f", number))
          end
        end

        def strip_zeros(str)
          str.include?(".") ? str.sub(/\.?0+\z/, "") : str
        end

        def first_in_order(nodes)
          return nodes[0] if nodes.length < 2

          # node-sets are kept in document order wherever they are produced
          nodes[0]
        end

        # Section 3.4
        def equal?(a, b)
          if a.is_a?(Array)
            return equal?(b, a) if b.is_a?(Array) && b.length < a.length

            case b
            when Array
              return false if a.empty?

              if a.length == 1
                value = string_value(a[0])
                return b.any? { |n| string_value(n) == value }
              end
              seen = a.to_h { |n| [string_value(n), true] }
              b.any? { |n| seen.key?(string_value(n)) }
            when String then a.any? { |n| string_value(n) == b }
            when Float then a.any? { |n| parse_number(string_value(n)) == b }
            else !a.empty? == b
            end
          elsif b.is_a?(Array) then equal?(b, a)
          elsif a == true || a == false || b == true || b == false then boolean(a) == boolean(b)
          elsif a.is_a?(Float) || b.is_a?(Float) then number(a) == number(b)
          else a == b
          end
        end

        def not_equal?(a, b)
          if a.is_a?(Array)
            case b
            when Array
              return false if a.empty? || b.empty?

              first = string_value(a[0])
              a.any? { |n| string_value(n) != first } || b.any? { |n| string_value(n) != first }
            when String then a.any? { |n| string_value(n) != b }
            when Float then a.any? { |n| parse_number(string_value(n)) != b }
            else a.empty? == b
            end
          elsif b.is_a?(Array) then not_equal?(b, a)
          else
            !equal?(a, b)
          end
        end

        def compare(a, b, operator)
          if a.is_a?(Array) && (b == true || b == false) || b.is_a?(Array) && (a == true || a == false)
            return number(boolean(a)).public_send(operator, number(boolean(b)))
          end

          if a.is_a?(Array)
            if b.is_a?(Array)
              return false if a.empty? || b.empty?

              x = a.map { |n| parse_number(string_value(n)) }.reject(&:nan?)
              y = b.map { |n| parse_number(string_value(n)) }.reject(&:nan?)
              return false if x.empty? || y.empty?

              ascending = operator == :< || operator == :<=
              return (ascending ? x.min : x.max).public_send(operator, ascending ? y.max : y.min)
            end
            b = number(b)
            a.any? { |n| parse_number(string_value(n)).public_send(operator, b) }
          elsif b.is_a?(Array)
            a = number(a)
            b.any? { |n| a.public_send(operator, parse_number(string_value(n))) }
          else
            number(a).public_send(operator, number(b))
          end
        end

        def expanded_name(node)
          type = node._type
          return "" unless type == T_ELEMENT || type == T_ATTRIBUTE || type == T_PI || type == 18

          prefix = node._ns&._prefix
          prefix ? "#{prefix}:#{node._name}" : node._name
        end
      end

      # Sorting into document order.
      module Order
        class << self
          def sort(nodes, mixed = false)
            return nodes if nodes.length < 2
            return sort_mixed(nodes, mixed == :documents) if mixed

            root = root_of(nodes[0])
            number(root)
            nodes.sort_by(&:_order)
          end

          def sort!(nodes, mixed = false)
            (nodes.length < 2) ? nodes : nodes.replace(sort(nodes, mixed))
          end

          private

          def root_of(node)
            while (parent = node._parent)
              node = parent
            end
            node
          end

          def number(root)
            doc = root._document
            return if doc._order_valid && doc._order_root.equal?(root)

            if root.equal?(doc)
              Pure.number_document(doc)
            else
              n = 0
              root._order = 0
              root._attrs&.each { |a| a._order = (n += 1) }
              unless root._type == T_ATTRIBUTE
                root._each_descendant do |node|
                  node._order = (n += 1)
                  node._attrs&.each { |a| a._order = (n += 1) }
                end
              end
              doc._order_valid = true
            end
            doc._order_root = root
          end

          def sort_mixed(nodes, attached)
            if attached
              doc = nodes[0]._document
              if nodes.all? { |n| n._document.equal?(doc) }
                number(doc)
                return nodes.sort_by(&:_order)
              end
              return nodes.group_by(&:_document).flat_map do |document, group|
                number(document)
                group.sort_by(&:_order)
              end
            end

            groups = nodes.group_by { |n| root_of(n) }
            groups.sort_by { |root, _| root._document.__id__ }.flat_map do |root, group|
              number(root)
              group.sort_by(&:_order)
            end
          end
        end
      end

      # --- expression tree ------------------------------------------------------------------------

      class Expression
        # :nodeset, :string, :number, :boolean or :any
        def type
          :any
        end

        # Does the value depend on position() or last()?
        def positional?
          false
        end

        def boolean(env, node, position, size)
          Values.boolean(value(env, node, position, size))
        end
      end

      class Literal < Expression
        attr_reader :literal

        def initialize(value)
          @literal = value
          super()
        end

        def type
          @literal.is_a?(Float) ? :number : :string
        end

        def value(_env, _node, _position, _size)
          @literal
        end
      end

      class Variable < Expression
        def initialize(prefix, name)
          @prefix = prefix
          @name = name
          super()
        end

        def value(env, _node, _position, _size)
          env.variable(@prefix && env.uri(@prefix), @name)
        end
      end

      class Binary < Expression
        def initialize(left, right)
          @left = left
          @right = right
          super()
        end

        def positional?
          @left.positional? || @right.positional?
        end
      end

      class Or < Binary
        def type = :boolean

        def value(env, node, position, size)
          @left.boolean(env, node, position, size) || @right.boolean(env, node, position, size)
        end
        alias_method :boolean, :value
      end

      class And < Binary
        def type = :boolean

        def value(env, node, position, size)
          @left.boolean(env, node, position, size) && @right.boolean(env, node, position, size)
        end
        alias_method :boolean, :value
      end

      class Equal < Binary
        def type = :boolean

        def value(env, node, position, size)
          Values.equal?(@left.value(env, node, position, size), @right.value(env, node, position, size))
        end
        alias_method :boolean, :value
      end

      class NotEqual < Binary
        def type = :boolean

        def value(env, node, position, size)
          Values.not_equal?(@left.value(env, node, position, size), @right.value(env, node, position, size))
        end
        alias_method :boolean, :value
      end

      class Relational < Binary
        def initialize(operator, left, right)
          @operator = operator
          super(left, right)
        end

        def type = :boolean

        def value(env, node, position, size)
          Values.compare(@left.value(env, node, position, size), @right.value(env, node, position, size), @operator)
        end
        alias_method :boolean, :value
      end

      class Arithmetic < Binary
        def initialize(operator, left, right)
          @operator = operator
          super(left, right)
        end

        def type = :number

        def value(env, node, position, size)
          a = Values.number(@left.value(env, node, position, size))
          b = Values.number(@right.value(env, node, position, size))
          case @operator
          when :+ then a + b
          when :- then a - b
          when :* then a * b
          when :div then a / b
          else
            # remainder of a truncating division, which has the sign of the dividend
            if b == 0 || a.infinite? || a.nan? || b.nan?
              Float::NAN
            else
              (b.infinite? ? a : a.remainder(b))
            end
          end
        end
      end

      class Negate < Expression
        def initialize(operand)
          @operand = operand
          super()
        end

        def type = :number
        def positional? = @operand.positional?

        def value(env, node, position, size)
          -Values.number(@operand.value(env, node, position, size))
        end
      end

      class Union < Binary
        def type = :nodeset

        def value(env, node, position, size)
          a = @left.value(env, node, position, size)
          b = @right.value(env, node, position, size)
          raise Failure, 1211 unless a.is_a?(Array) && b.is_a?(Array)
          return b if a.empty?
          return a if b.empty?

          seen = {}.compare_by_identity
          a.each { |n| seen[n] = true }
          Order.sort(a + b.reject { |n| seen.key?(n) }, env.mixed)
        end
      end

      class Call < Expression
        def initialize(prefix, name, args)
          @prefix = prefix
          @name = name
          @args = args
          @core = CORE[name] if prefix.nil?
          super()
        end

        attr_reader :name, :args

        TYPES = {
          "last" => :number, "position" => :number, "count" => :number, "sum" => :number, "number" => :number,
          "floor" => :number, "ceiling" => :number, "round" => :number, "string-length" => :number,
          "id" => :nodeset, "boolean" => :boolean, "not" => :boolean, "true" => :boolean, "false" => :boolean,
          "contains" => :boolean, "starts-with" => :boolean, "lang" => :boolean,
        }.freeze

        def type
          return :any unless @core

          TYPES[@name] || :string
        end

        def positional?
          (@core && (@name == "position" || @name == "last")) || @args.any?(&:positional?)
        end

        def last?
          @core && @name == "last" && @args.empty?
        end

        def value(env, node, position, size)
          if @core
            range, code = @core
            raise Failure, 1212 unless range.cover?(@args.length)

            return code.call(env, node, position, size, *@args.map { |a| a.value(env, node, position, size) })
          end
          uri = env.uri(@prefix) if @prefix
          args = @args.map { |a| a.value(env, node, position, size) }
          if uri == BUILTIN_URI && (builtin = BUILTINS[@name])
            raise Failure, 1212 unless args.length == builtin[0]

            return builtin[1].call(node, *args)
          end
          if (function = env.function(uri, @name))
            return function.call(env, node, position, size, *args)
          end
          raise Failure, 1209 unless env.handler&.respond_to?(@name)

          call_handler(env, uri, args)
        end

        private

        def call_handler(env, uri, args)
          if uri.nil?
            warn(
              "A custom XPath or CSS handler function named '#{@name}' is being invoked without a namespace. " \
                "Please update your query to reference this function as 'nokogiri:#{@name}'. Invoking custom " \
                "handler functions without a namespace is deprecated and will become an error in Nokogiri v1.17.0.",
              category: :deprecated,
            )
          end
          XPath.call_ruby(env, env.handler, @name, args)
        end
      end

      # An expression followed by predicates, which count positions in document order.
      class Filter < Expression
        def initialize(expression, predicates)
          @expression = expression
          @predicates = predicates
          super()
        end

        def type = :nodeset
        def positional? = @expression.positional?

        def value(env, node, position, size)
          nodes = @expression.value(env, node, position, size)
          raise Failure, 1211 unless nodes.is_a?(Array)

          @predicates.each { |p| nodes = Predicates.apply(p, nodes, env) }
          nodes
        end
      end

      module Predicates
        class << self
          def apply(predicate, nodes, env)
            return nodes if nodes.empty?

            size = nodes.length
            case predicate.type
            when :number
              if predicate.is_a?(Literal)
                n = predicate.literal
                return (n >= 1 && n <= size && n == n.floor) ? [nodes[n.to_i - 1]] : []
              elsif predicate.is_a?(Call) && predicate.last?
                return [nodes.last]
              end
              i = 0
              nodes.select { |n| predicate.value(env, n, i += 1, size) == i }
            when :any
              i = 0
              nodes.select do |n|
                value = predicate.value(env, n, i += 1, size)
                value.is_a?(Float) ? value == i : Values.boolean(value)
              end
            else
              i = 0
              nodes.select { |n| predicate.boolean(env, n, i += 1, size) }
            end
          end
        end
      end

      class Step
        FORWARD = [:child, :descendant, :"descendant-or-self", :following, :"following-sibling", :attribute, :namespace,
          :self,].freeze

        attr_reader :axis, :test, :prefix, :name, :predicates

        # +test+ is :name, :any (a "*"), :node, :text, :comment or :pi
        def initialize(axis, test, prefix, name, predicates)
          @axis = axis
          @test = test
          @prefix = prefix
          @name = name
          @predicates = predicates
          @simple_name = test == :name && prefix.nil?
          @principal = case axis
          when :attribute then T_ATTRIBUTE
          when :namespace then 18
          else T_ELEMENT
          end
          @reverse = !FORWARD.include?(axis)
          freeze
        end

        def reverse?
          @reverse
        end

        def positional_predicates?
          @predicates.any? { |p| p.type == :number || p.type == :any || p.positional? }
        end

        def with_axis(axis)
          Step.new(axis, @test, @prefix, @name, @predicates)
        end

        def any_node?
          @test == :node && @predicates.empty?
        end

        def uri(env)
          (@prefix && @prefix != "*") ? env.uri(@prefix) : nil
        end

        def match?(node, uri)
          case @test
          when :name
            return false unless node._type == @principal && node._name == @name
            return node._ns.nil? if @prefix.nil?
            return @principal == T_ELEMENT if @prefix == "*" # an extension, for elements only

            (ns = node._ns) && ns._href == uri || false
          when :any
            return false unless node._type == @principal
            return true if uri.nil?

            (ns = node._ns) && ns._href == uri || false
          when :node
            type = node._type
            type != T_DTD && type != T_ENTITY_REF && type != T_XINCLUDE_START && type != T_XINCLUDE_END
          when :text then node._type == T_TEXT || node._type == T_CDATA
          when :comment then node._type == T_COMMENT
          when :pi then node._type == T_PI && (@name.nil? || node._name == @name)
          end
        end

        # Append the matching nodes on this axis of +node+, nearest first.
        def collect(node, uri, out)
          case @axis
          when :child
            return if node._type == T_ATTRIBUTE

            child = node._first
            if @simple_name
              name = @name
              while child
                out << child if child._type == 1 && child._name == name && child._ns.nil?
                child = child._next
              end
            else
              while child
                out << child if match?(child, uri)
                child = child._next
              end
            end
          when :descendant then descendants(node, uri, out)
          when :"descendant-or-self"
            out << node if match?(node, uri)
            descendants(node, uri, out)
          when :attribute
            attrs = node._attrs or return
            return unless node._type == T_ELEMENT

            if @simple_name
              name = @name
              attrs.each { |a| out << a if a._name == name && a._ns.nil? }
            else
              attrs.each { |a| out << a if match?(a, uri) }
            end
          when :self then out << node if match?(node, uri)
          when :parent
            parent = node._parent
            out << parent if parent && match?(parent, uri)
          when :ancestor, :"ancestor-or-self"
            out << node if @axis == :"ancestor-or-self" && match?(node, uri)
            while (node = node._parent)
              out << node if match?(node, uri)
            end
          when :"following-sibling"
            return if node._type == T_ATTRIBUTE || node._type == 18

            while (node = node._next)
              out << node if match?(node, uri)
            end
          when :"preceding-sibling"
            return if node._type == T_ATTRIBUTE || node._type == 18

            while (node = node._prev)
              out << node if match?(node, uri)
            end
          when :following then following(node, uri, out)
          when :preceding then preceding(node, uri, out)
          when :namespace then namespaces(node, uri, out)
          end
        end

        private

        def descendants(root, uri, out)
          return if root._type == T_ATTRIBUTE

          node = root._first or return
          simple = @simple_name
          name = @name
          while node
            type = node._type
            if simple
              out << node if type == 1 && node._name == name && node._ns.nil?
            elsif match?(node, uri)
              out << node
            end
            if type == 1 && (child = node._first)
              node = child
            else
              until (nxt = node._next)
                node = node._parent
                return if node.equal?(root) || node.nil?
              end
              node = nxt
            end
          end
        end

        def following(node, uri, out)
          node = node._parent if (from_attribute = node._type == T_ATTRIBUTE || node._type == 18)
          descendants(node, uri, out) if from_attribute && node
          while node
            sibling = node
            while (sibling = sibling._next)
              out << sibling if match?(sibling, uri)
              descendants(sibling, uri, out) if sibling._type == T_ELEMENT
            end
            node = node._parent
          end
        end

        def preceding(node, uri, out)
          node = node._parent if node._type == T_ATTRIBUTE || node._type == 18
          while node
            sibling = node
            while (sibling = sibling._prev)
              below = []
              below << sibling if match?(sibling, uri)
              descendants(sibling, uri, below) if sibling._type == T_ELEMENT
              out.concat(below.reverse!)
            end
            node = node._parent
          end
        end

        def namespaces(element, uri, out)
          return unless element._type == T_ELEMENT

          seen = {}
          found = []
          node = element
          while node
            if node._type == T_ELEMENT
              node._nsdefs&.each do |ns|
                next if seen.key?(ns._prefix)

                seen[ns._prefix] = true
                found << ns unless ns._href.nil? || ns._href.empty?
              end
            end
            node = node._parent
          end
          found << element._document._xml_ns
          found.reverse!.each_with_index do |ns, i|
            candidate = NamespaceNode.for(ns, element, i)
            out << candidate if match?(candidate, uri)
          end
        end
      end

      class Path < Expression
        attr_reader :start, :steps

        # +start+ is nil (the context node), :root or an expression
        def initialize(start, steps)
          @start = start
          @steps = simplify(steps)
          super()
        end

        def type = :nodeset
        def positional? = @start.is_a?(Expression) && @start.positional?

        def value(env, node, position, size)
          nodes = case @start
          when nil then [node]
          when :root then [env.root(node)]
          else
            list = @start.value(env, node, position, size)
            raise Failure, 1211 unless list.is_a?(Array)

            list
          end
          return nodes if @steps.empty?

          sorted = true # nodes are in document order
          flat = nodes.length < 2 # no node in the list is an ancestor of another
          @steps.each do |step|
            uri = step.uri(env)
            return nodes if nodes.empty?

            nodes, sorted, flat = advance(step, uri, nodes, sorted, flat, env)
          end
          sorted ? nodes : Order.sort(nodes, env.mixed)
        end

        # An existence test does not need the whole node-set.
        def boolean(env, node, position, size)
          if @start.nil? && @steps.length == 1
            step = @steps[0]
            if step.predicates.empty? && step.axis == :attribute
              attrs = node._attrs
              return false if attrs.nil? || node._type != T_ELEMENT

              uri = step.uri(env)
              return attrs.any? { |a| step.match?(a, uri) }
            end
          end
          !value(env, node, position, size).empty?
        end

        private

        # descendant-or-self::node()/child::x is descendant::x, unless something counts positions
        def simplify(steps)
          result = []
          i = 0
          while i < steps.length
            step = steps[i]
            following = steps[i + 1]
            if step.axis == :"descendant-or-self" && step.any_node? && following && !following.positional_predicates? &&
                [:child, :descendant].include?(following.axis)
              result << following.with_axis(:descendant)
              i += 2
            else
              result << step
              i += 1
            end
          end
          result.freeze
        end

        def advance(step, uri, nodes, sorted, flat, env)
          axis = step.axis
          predicates = step.predicates
          if nodes.length == 1
            out = []
            step.collect(nodes[0], uri, out)
            predicates.each { |p| out = Predicates.apply(p, out, env) }
            out.reverse! if step.reverse?
            return [out, true, !(axis == :descendant || axis == :"descendant-or-self" || axis == :ancestor ||
              axis == :"ancestor-or-self" || axis == :following || axis == :preceding),]
          end

          result = []
          nodes.each do |node|
            if predicates.empty?
              step.collect(node, uri, result)
            else
              out = []
              step.collect(node, uri, out)
              predicates.each { |p| out = Predicates.apply(p, out, env) }
              result.concat(out)
            end
          end
          case axis
          when :attribute, :self, :namespace then [result, sorted, flat]
          when :child then [result, sorted && flat, flat]
          when :descendant, :"descendant-or-self"
            flat ? [result, sorted, false] : [unique(result), false, false]
          else [unique(result), false, false]
          end
        end

        def unique(nodes)
          seen = {}.compare_by_identity
          nodes.each { |n| seen[n] = true }
          (seen.length == nodes.length) ? nodes : seen.keys
        end
      end

      class Env
        def root(node)
          return @doc if !@mixed && (@doc.equal?(node._document) || node._document.nil?)

          node._document
        end
      end

      # --- function library -------------------------------------------------------------------------

      V = Values
      node_arg = Ractor.make_shareable(lambda do |args, node|
        return node if args.empty?
        raise Failure, 1211 unless args[0].is_a?(Array)

        args[0].first
      end)
      set = Ractor.make_shareable(lambda do |value|
        raise Failure, 1211 unless value.is_a?(Array)

        value
      end)
      round = Ractor.make_shareable(lambda do |x|
        if x.nan? || x.infinite? then x
        elsif x >= -0.5 && x < 0 then -0.0
        else
          floor = x.floor
          ((x - floor >= 0.5) ? floor + 1 : floor).to_f
        end
      end)

      # name => [arity, implementation]; implementations get (env, node, position, size, *arguments)
      CORE = Ractor.make_shareable({
        "last" => [0..0, ->(_e, _n, _p, size) { size ? size.to_f : raise(Failure, 1213) }],
        "position" => [0..0, ->(_e, _n, position, _s) { position ? position.to_f : raise(Failure, 1214) }],
        "count" => [1..1, ->(_e, _n, _p, _s, a) { set.call(a).length.to_f }],
        "id" => [1..1, ->(env, node, _p, _s, a) { XPath.elements_by_id(env, node, a) }],
        "local-name" => [0..1, lambda { |_e, node, _p, _s, *args|
          n = node_arg.call(args, node)
          (n && [T_ELEMENT, T_ATTRIBUTE, T_PI, 18].include?(n._type)) ? n._name : ""
        },],
        "namespace-uri" => [0..1, lambda { |_e, node, _p, _s, *args|
          n = node_arg.call(args, node)
          (n && [T_ELEMENT, T_ATTRIBUTE].include?(n._type) && n._ns) ? n._ns._href : ""
        },],
        "name" => [0..1, lambda { |_e, node, _p, _s, *args|
          n = node_arg.call(args, node)
          n ? V.expanded_name(n) : ""
        },],
        "string" => [0..1, ->(_e, node, _p, _s, *args) { args.empty? ? V.string_value(node) : V.string(args[0]) }],
        "concat" => [2.., ->(_e, _n, _p, _s, *args) { args.map { |a| V.string(a) }.join }],
        "starts-with" => [2..2, ->(_e, _n, _p, _s, a, b) { V.string(a).start_with?(V.string(b)) }],
        "contains" => [2..2, ->(_e, _n, _p, _s, a, b) { V.string(a).include?(V.string(b)) }],
        "substring-before" => [2..2, lambda { |_e, _n, _p, _s, a, b|
          str = V.string(a)
          (i = str.index(V.string(b))) ? str[0, i] : ""
        },],
        "substring-after" => [2..2, lambda { |_e, _n, _p, _s, a, b|
          str = V.string(a)
          sep = V.string(b)
          (i = str.index(sep)) ? str[(i + sep.length)..] : ""
        },],
        "substring" => [2..3, lambda { |_e, _n, _p, _s, a, from, length = nil|
          str = V.string(a)
          first = round.call(V.number(from))
          last = length ? first + round.call(V.number(length)) : Float::INFINITY
          if first.nan? || last.nan? || last <= 1 || first > str.length || last <= first then ""
          else
            start = (first < 1) ? 0 : first.to_i - 1
            stop = (last > str.length) ? str.length : last.to_i - 1
            str[start, [stop - start, 0].max] || ""
          end
        },],
        "string-length" => [0..1, lambda { |_e, node, _p, _s, *args|
          (args.empty? ? V.string_value(node) : V.string(args[0])).length.to_f
        },],
        "normalize-space" => [0..1, lambda { |_e, node, _p, _s, *args|
          str = args.empty? ? V.string_value(node) : V.string(args[0])
          str.gsub(/[ \t\r\n]+/, " ").delete_prefix(" ").delete_suffix(" ")
        },],
        "translate" => [3..3, lambda { |_e, _n, _p, _s, a, b, c|
          str = V.string(a)
          to = V.string(c).chars
          map = {}
          V.string(b).each_char.with_index { |ch, i| map[ch] = to[i] || "" unless map.key?(ch) }
          str.each_char.map { |ch| map.fetch(ch, ch) }.join
        },],
        "boolean" => [1..1, ->(_e, _n, _p, _s, a) { V.boolean(a) }],
        "not" => [1..1, ->(_e, _n, _p, _s, a) { !V.boolean(a) }],
        "true" => [0..0, ->(_e, _n, _p, _s) { true }],
        "false" => [0..0, ->(_e, _n, _p, _s) { false }],
        "lang" => [1..1, lambda { |_e, node, _p, _s, a|
          wanted = V.string(a).downcase
          node = node._parent if node._type != T_ELEMENT && node._parent
          lang = node&.lang&.downcase
          !lang.nil? && (lang == wanted || lang.start_with?("#{wanted}-"))
        },],
        "number" => [0..1, lambda { |_e, node, _p, _s, *args|
          args.empty? ? V.parse_number(V.string_value(node)) : V.number(args[0])
        },],
        "sum" => [1..1, ->(_e, _n, _p, _s, a) { set.call(a).sum(0.0) { |n| V.parse_number(V.string_value(n)) } }],
        "floor" => [1..1, lambda { |_e, _n, _p, _s, a|
          x = V.number(a)
          (x.nan? || x.infinite?) ? x : x.floor.to_f
        },],
        "ceiling" => [1..1, lambda { |_e, _n, _p, _s, a|
          x = V.number(a)
          next x if x.nan? || x.infinite?

          up = x.ceil.to_f
          (up == 0 && x < 0) ? -0.0 : up
        },],
        "round" => [1..1, ->(_e, _n, _p, _s, a) { round.call(V.number(a)) }],
      })

      BUILTINS = Ractor.make_shareable({
        "css-class" => [2, lambda { |_node, haystack, needle|
          haystack = V.string(haystack)
          needle = V.string(needle)
          if needle.empty? then true
          elsif !haystack.include?(needle) then false
          elsif haystack.length == needle.length then true
          else haystack.split(/[ \t\r\n\f\v]+/).include?(needle)
          end
        },],
        "local-name-is" => [1, ->(node, name) { node._name == V.string(name) }],
      })

      class << self
        def elements_by_id(env, node, value)
          ids = value.is_a?(Array) ? value.flat_map { |n| V.string_value(n).split } : V.string(value).split
          return [] if ids.empty?

          doc = env.root(node)
          found = []
          index = nil
          ids.uniq.each do |id|
            index ||= id_index(doc)
            found << index[id] if index[id]
          end
          Order.sort(found.uniq, env.mixed)
        end

        # value => element, for every attribute of type ID
        # Call a method that somebody provides as an XPath function.
        def call_ruby(env, receiver, name, args)
          args = args.map do |a|
            case a
            when Array then XML::NodeSet._wrap(a.dup, env.doc)
            when String then a.dup
            else a
            end
          end
          result = receiver.__send__(name, *args)
          case result
          when Integer, Float then result.to_f
          when String then Pure.cstr(result).dup
          when true, false then result
          when nil then raise Failure, 1223
          when Array then XML::NodeSet.new(env.doc, result).to_a
          when XML::NodeSet then Order.sort(result.to_a, env.mixed)
          else raise "Invalid return type"
          end
        end

        def id_index(doc)
          index = {}
          html = doc._type == T_HTML_DOCUMENT
          lists = [doc._int_subset&._attlists, doc._ext_subset&._attlists].compact
          doc._each_descendant do |element|
            next unless element._type == T_ELEMENT && element._attrs

            element._attrs.each do |attr|
              name = attr._name
              prefix = attr._ns&._prefix
              id = if prefix == "xml" then name == "id"
              elsif html then name == "id" || (name == "name" && element._name == "a")
              else
                qname = prefix ? "#{prefix}:#{name}" : name
                lists.any? { |l| l.dig(element._name, qname)&.attribute_type == 2 }
              end
              index[attr._value] ||= element if id
            end
          end
          index
        end

        CACHE_LIMIT = 1000

        def compile(source)
          cache = (Ractor.current[:nokogiri_xpath_cache] ||= {})
          cache[source] || begin
            cache.clear if cache.length >= CACHE_LIMIT
            cache[source.dup.freeze] = Parser.new(source).parse
          end
        end

        # Evaluate +source+ and raise the errors that callers of the native bindings expect.
        def evaluate(source, env, node, position = nil, size = nil)
          compile(source).value(env, node, position, size)
        rescue Failure => e
          raise syntax_error(e.code, source, e.position || source.bytesize)
        rescue SystemStackError
          raise syntax_error(1226, source, source.bytesize)
        end

        def syntax_error(code, source, position)
          Pure.error(
            MESSAGES[code] || "Unknown error",
            domain: Domain::XPATH, code: code, level: ERROR, str1: source.dup, int1: position,
            klass: XML::XPath::SyntaxError
          )
        end
      end

      # --- parser -------------------------------------------------------------------------------------

      class Parser
        AXES = %w[
          ancestor ancestor-or-self attribute child descendant descendant-or-self following following-sibling
          namespace parent preceding preceding-sibling self
        ].to_h { |a| [a, a.to_sym] }.freeze
        NODE_TYPES = {
          "node" => :node, "text" => :text, "comment" => :comment, "processing-instruction" => :pi,
        }.freeze
        WS = /[ \t\r\n]+/
        MAX_DEPTH = 5000

        def initialize(source)
          @source = source
          @s = StringScanner.new(source)
          @depth = 0
        end

        def parse
          expr = or_expr
          ws
          fail!(1207) unless @s.eos?
          expr
        end

        # XSLT attribute value templates and patterns embed expressions in larger strings
        def parse_prefix
          expr = or_expr
          ws
          [expr, @s.pos]
        end

        private

        def fail!(code, position = @s.pos)
          raise Failure.new(code, position)
        end

        def ws
          @s.skip(WS)
        end

        def or_expr
          @depth += 1
          fail!(1226) if @depth > MAX_DEPTH
          left = and_expr
          ws
          while @s.skip(/or/)
            left = Or.new(left, and_expr)
            ws
          end
          @depth -= 1
          left
        end

        def and_expr
          left = equality
          ws
          while @s.skip(/and/)
            left = And.new(left, equality)
            ws
          end
          left
        end

        def equality
          left = relational
          ws
          while (op = @s.scan(/=|!=/))
            right = relational
            left = (op == "=") ? Equal.new(left, right) : NotEqual.new(left, right)
            ws
          end
          left
        end

        def relational
          left = additive
          ws
          while (op = @s.scan(/<=|>=|<|>/))
            left = Relational.new(op.to_sym, left, additive)
            ws
          end
          left
        end

        def additive
          left = multiplicative
          ws
          while (op = @s.scan(/[+-]/))
            left = Arithmetic.new(op.to_sym, left, multiplicative)
            ws
          end
          left
        end

        def multiplicative
          left = unary
          ws
          while (op = @s.scan(/\*|div|mod/))
            left = Arithmetic.new(op.to_sym, left, unary)
            ws
          end
          left
        end

        def unary
          ws
          minus = 0
          while @s.skip(/-/)
            minus += 1
            ws
          end
          expr = union
          if minus.zero?
            expr
          else
            (minus.odd? ? Negate.new(expr) : Negate.new(Negate.new(expr)))
          end
        end

        def union
          left = path
          ws
          while @s.skip(/\|/)
            left = Union.new(left, path)
            ws
          end
          left
        end

        def path
          ws
          if filter_start?
            expr = primary
            predicates = parse_predicates
            expr = Filter.new(expr, predicates) unless predicates.empty?
            ws
            if @s.skip(%r{//})
              steps = [Step.new(:"descendant-or-self", :node, nil, nil, []), *relative]
              return Path.new(expr, steps)
            elsif @s.skip(%r{/})
              return Path.new(expr, relative)
            end
            return expr
          end

          if @s.skip(%r{//})
            Path.new(:root, [Step.new(:"descendant-or-self", :node, nil, nil, []), *relative])
          elsif @s.skip(%r{/})
            ws
            @s.match?(/[.@*]|#{Chars::NCNAME}/o) ? Path.new(:root, relative) : Path.new(:root, [])
          else
            Path.new(nil, relative)
          end
        end

        def filter_start?
          return true if @s.match?(/[$("'0-9]|\.[0-9]/)
          return false unless @s.match?(/(#{Chars::NCNAME})(?::#{Chars::NCNAME})?[ \t\r\n]*\(/o)

          !NODE_TYPES.key?(@s.matched.sub(/[ \t\r\n]*\(\z/, ""))
        end

        def primary
          if @s.skip(/\$/)
            ws
            prefix, name = qname
            fail!(1204) if name.nil?
            Variable.new(prefix, name)
          elsif @s.skip(/\(/)
            expr = or_expr
            ws
            fail!(1207) unless @s.skip(/\)/)
            expr
          elsif @s.match?(/["']/) then Literal.new(literal)
          elsif (number = @s.scan(/(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?/))
            Literal.new(Values.parse_number(number))
          else function_call
          end
        end

        def literal
          quote = @s.scan(/["']/) or fail!(1203)
          value = @s.scan((quote == '"') ? /[^"]*/ : /[^']*/)
          fail!(1202) unless @s.skip((quote == '"') ? /"/ : /'/)
          value.freeze
        end

        def qname
          first = @s.scan(Chars::NCNAME) or return
          if @s.match?(/:#{Chars::NCNAME}/o)
            @s.pos += 1
            [-first, -@s.scan(Chars::NCNAME)]
          else
            [nil, -first]
          end
        end

        def function_call
          prefix, name = qname
          ws
          fail!(1207) unless @s.skip(/\(/)
          args = []
          ws
          until @s.skip(/\)/)
            args << or_expr
            ws
            next if @s.match?(/\)/)
            fail!(1207) unless @s.skip(/,/)

            ws
            fail!(1207) if @s.match?(/\)/)
          end
          Call.new(prefix, name, args.freeze)
        end

        def relative
          steps = []
          loop do
            ws
            steps << step
            ws
            if @s.skip(%r{//}) then steps << Step.new(:"descendant-or-self", :node, nil, nil, [])
            elsif !@s.skip(%r{/}) then return steps
            end
          end
        end

        def step
          return Step.new(:parent, :node, nil, nil, []) if @s.skip(/\.\./)
          return Step.new(:self, :node, nil, nil, []) if @s.skip(/\./)

          axis = :child
          if @s.skip(/@/)
            axis = :attribute
          elsif @s.check(/(#{Chars::NCNAME})[ \t\r\n]*::/o)
            name = @s[1]
            axis = AXES[name] or fail!(1207, @s.pos + name.bytesize + 1)
            @s.pos += @s.matched_size
          end
          ws
          test, prefix, name = node_test
          Step.new(axis, test, prefix, name, parse_predicates.freeze)
        end

        def node_test
          if @s.skip(/\*/)
            return [:any, nil, nil] unless @s.skip(/:/)

            local = @s.scan(Chars::NCNAME)
            return [:none, nil, nil] if local.nil? && @s.skip(/\*/) # libxml2 accepts "*:*" but never matches it

            fail!(1207) if local.nil?
            return [:name, "*", -local]
          end

          name = @s.scan(Chars::NCNAME) or fail!(1207)
          if @s.match?(/[ \t\r\n]*\(/)
            ws
            type = NODE_TYPES[name] or fail!(1207)
            @s.pos += 1
            ws
            target = nil
            if type == :pi && !@s.match?(/\)/)
              target = literal
              ws
            end
            fail!(1208) unless @s.skip(/\)/)
            return [type, nil, target]
          end
          if @s.skip(/:/)
            return [:any, -name, nil] if @s.skip(/\*/)

            local = @s.scan(Chars::NCNAME) or fail!(1207)
            return [:name, -name, -local]
          end
          [:name, nil, -name]
        end

        def parse_predicates
          predicates = []
          ws
          while @s.skip(/\[/)
            ws
            predicates << or_expr
            ws
            fail!(1206) unless @s.skip(/\]/)
            ws
          end
          predicates
        end
      end
    end
  end

  module XML
    class Document
      attr_accessor :_order_root
    end

    class XPathContext
      class << self
        undef_method :allocate

        def new(node)
          context = Class.instance_method(:allocate).bind_call(self)
          context._setup(node)
          context
        end
      end

      attr_reader :_env

      def _setup(node)
        check_node(node)
        @_node = node
        @_env = Pure::XPath::Env.new(node._document)
        @_env.namespaces["nokogiri"] = Pure::XPath::NOKOGIRI_URI
        @_env.namespaces["nokogiri-builtin"] = Pure::XPath::BUILTIN_URI
      end

      def node=(node)
        check_node(node)
        @_node = node
        @_env.doc = node._document
      end

      def register_ns(prefix, uri)
        prefix = Pure.cstr(prefix).dup
        if uri.nil?
          @_env.namespaces.delete(prefix)
        else
          @_env.namespaces[prefix] = Pure.cstr(uri).dup
        end
        self
      end

      def register_variable(name, value)
        name = Pure.cstr(name).dup
        if value.nil?
          @_env.variables.delete(name)
        else
          @_env.variables[name] = Pure.cstr(value).dup
        end
        self
      end

      def evaluate(expression, handler = nil)
        previous = @_env.handler
        @_env.handler = handler
        case (result = Pure::XPath.evaluate(Pure.cstr(expression), @_env, @_node))
        when Array
          if expression.include?("namespace")
            result = result.map do |n|
              n.is_a?(Pure::XPath::NamespaceNode) ? Namespace._new(n._prefix, n._href, @_env.doc) : n
            end
          end
          NodeSet._wrap(result, @_env.doc)
        when String then result.dup
        else result
        end
      ensure
        @_env.handler = previous
      end

      private

      def check_node(node)
        return if node.is_a?(Node)

        raise TypeError, "expected a Nokogiri::XML::Node, received #{node.class}"
      end
    end
  end
end
