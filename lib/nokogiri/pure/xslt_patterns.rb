# frozen_string_literal: true

module Nokogiri
  module Pure
    # XSLT 1.0 (https://www.w3.org/TR/1999/REC-xslt-19991116).
    module XSLT
      NAMESPACE = "http://www.w3.org/1999/XSL/Transform"
      XMLNS_NAMESPACE = "http://www.w3.org/2000/xmlns/"

      # Match patterns (section 5.2).
      #
      # A pattern is a list of alternatives. An alternative is a chain of steps that starts at the
      # node being tested and leads towards the root.
      class Pattern
        class Invalid < StandardError; end

        class Step
          attr_reader :kind, :name, :uri, :predicates
          # how the *next* step in the chain is related: :parent, :ancestor or nil at the end
          attr_accessor :link

          def initialize(kind, name = nil, uri = nil)
            @kind = kind
            @name = name
            @uri = uri
            @predicates = []
            @link = nil
          end

          def test?(node, transformer)
            type = node._type
            case @kind
            when :element
              return false unless type == T_ELEMENT && node._name == @name

              ns = node._ns
              ns.nil? ? @uri.nil? : ns._href == @uri
            when :attribute
              return false unless type == T_ATTRIBUTE
              return true if @name.nil? && @uri.nil?
              return false if @name && node._name != @name

              ns = node._ns
              @uri.nil? || (!ns.nil? && ns._href == @uri)
            when :any_element then type == T_ELEMENT
            when :namespace then type == T_ELEMENT && node._ns&._href == @uri
            when :text then type == T_TEXT || type == T_CDATA
            when :comment then type == T_COMMENT
            when :pi then type == T_PI && (@name.nil? || node._name == @name)
            when :node
              type == T_ELEMENT || type == T_TEXT || type == T_CDATA || type == T_COMMENT || type == T_PI
            when :root then type == T_DOCUMENT || type == T_HTML_DOCUMENT
            when :id then type == T_ELEMENT && transformer.id?(node, @name)
            when :key then transformer.key(@uri, @name[0], @name[1], node._document).any? { |n| n.equal?(node) }
            end
          end
        end

        class Alternative
          attr_reader :steps, :namespaces
          attr_accessor :priority, :template, :mode

          def initialize(steps, namespaces, priority)
            @steps = steps
            @namespaces = namespaces
            @priority = priority
          end

          def match?(node, transformer)
            match_from?(node, 0, transformer)
          end

          private

          def match_from?(node, index, transformer)
            step = @steps[index]
            return true if step.nil? # "//x" is the same as "x"
            return false unless step.test?(node, transformer)
            return false unless step.predicates.empty? || predicates?(node, step, transformer)

            case step.link
            when nil then true
            when :parent
              parent = node._parent
              !parent.nil? && match_from?(parent, index + 1, transformer)
            else
              return true if @steps[index + 1].nil?

              while (node = node._parent)
                return true if match_from?(node, index + 1, transformer)
              end
              false
            end
          end

          def predicates?(node, step, transformer)
            if step.predicates.length == 1
              predicate = step.predicates[0]
              return transformer.predicate(predicate, @namespaces, node, 1, 1, @template&.element) unless positional?(predicate)

              positions, size = transformer.sibling_positions(node, step)
              return transformer.predicate(predicate, @namespaces, node, positions[node], size, @template&.element)
            end

            candidates = siblings(node).select { |n| step.test?(n, transformer) }
            step.predicates.each do |predicate|
              size = candidates.length
              i = 0
              candidates = candidates.select do |n|
                transformer.predicate(predicate, @namespaces, n, i += 1, size, @template&.element)
              end
              return false unless candidates.any? { |n| n.equal?(node) }
            end
            true
          end

          def positional?(predicate)
            predicate.positional? || predicate.type == :number || predicate.type == :any
          end

          def siblings(node)
            Pattern.siblings(node)
          end
        end

        class << self
          def siblings(node)
            parent = node._parent or return [node]
            return parent._attrs if node._type == T_ATTRIBUTE

            list = []
            parent._each_child { |c| list << c }
            list
          end

          # Returns a list of alternatives, or nil after reporting a problem to +log+.
          # +element+ supplies the namespaces.
          def compile(source, element, namespaces, log)
            split(source, element, log)&.map do |text|
              Compiler.new(text, element, log).alternative(namespaces)
            rescue Invalid
              log.compile_error(element, "xsltCompilePattern : failed to compile '#{text}'\n")
              return nil
            end
          end

          private

          def split(source, element, log)
            parts = []
            pos = 0
            depth = 0
            start = 0
            while pos < source.length
              case source[pos]
              when "[" then depth += 1
              when "]" then depth -= 1
              when "'", '"' then pos = source.index(source[pos], pos + 1) || source.length
              when "|"
                if depth <= 0
                  parts << source[start...pos]
                  start = pos + 1
                end
              end
              pos += 1
            end
            parts << source[start..] if start < source.length || parts.empty?
            if parts.any? { |p| p.match?(/\A[ \t\r\n]*\z/) }
              log.compile_error(element, "xsltCompilePattern : NULL pattern\n")
              return
            end
            parts
          end
        end

        class Compiler
          BLANKS = /[ \t\r\n]+/

          def initialize(source, element, log)
            @ss = StringScanner.new(source)
            @element = element
            @log = log
            @steps = []
            @link = nil
          end

          def alternative(namespaces)
            priority = nil
            blanks
            if @ss.skip("//")
              @link = :ancestor
              priority = 0.5
              relative
            elsif @ss.skip("/")
              blanks
              @steps << Step.new(:root)
              if @ss.eos?
                priority = 0.5
              else
                @link = :parent
                relative
              end
            elsif @ss.match?(/[*@]/)
              relative
            else
              name = @ss.scan(Chars::NCNAME) or fail!("xsltCompileLocationPathPattern : Name expected")
              blanks
              if @ss.check(/\(/)
                id_or_key(name, true, nil)
                relative_rest if link
              else
                step(name)
                relative_rest
              end
            end
            fail! unless @ss.eos?

            steps = @steps.reverse
            Alternative.new(steps, namespaces, priority || default_priority(steps))
          end

          private

          def default_priority(steps)
            step = steps[0]
            return 0.5 if step.link || !step.predicates.empty?

            case step.kind
            when :element then 0.0
            when :attribute
              if step.name then 0.0
              else step.uri ? -0.25 : -0.5
              end
            when :pi then step.name ? 0.0 : -0.5
            when :namespace then -0.25
            when :text, :any_element, :node, :comment then -0.5
            else 0.5
            end
          end

          def fail!(message = nil)
            @log.compile_message("error\n#{message}\n") if message
            raise Invalid
          end

          def blanks
            @ss.skip(BLANKS)
          end

          def link
            if @ss.skip("//") then @link = :ancestor
            elsif @ss.skip("/") then @link = :parent
            end
          end

          def relative
            step(nil)
            relative_rest
          end

          def relative_rest
            loop do
              if @link.nil?
                blanks
                break if @ss.eos?

                link or fail!
              end
              blanks
              step(nil)
            end
          end

          def push(step)
            step.link = @link
            @link = nil
            @steps << step
          end

          def step(token)
            blanks
            axis = nil
            if token.nil? && @ss.skip("@")
              axis = :attribute
            end
            loop do
              token ||= @ss.scan(Chars::NCNAME)
              if token.nil?
                @ss.skip("*") or fail!("xsltCompileStepPattern : Name expected")
                push(Step.new((axis == :attribute) ? :attribute : :any_element))
                break
              end
              blanks
              if @ss.check(/\(/)
                id_or_key(token, false, axis)
                break
              elsif @ss.check(/::/)
                fail!("xsltCompileStepPattern : NodeTest expected") if axis

                @ss.skip("::")
                axis = case token
                when "child" then :child
                when "attribute" then :attribute
                else fail!("xsltCompileStepPattern : 'child' or 'attribute' expected")
                end
                token = nil
                blanks
              elsif @ss.skip(":")
                prefixed(token, axis)
                break
              else
                push(Step.new((axis == :attribute) ? :attribute : :element, token))
                break
              end
            end
            predicates(@steps.last)
          end

          def prefixed(prefix, axis)
            name = @ss.scan(Chars::NCNAME)
            ns = @element._find_ns(prefix) or
              fail!("xsltCompileStepPattern : no namespace bound to prefix #{prefix}")
            if name.nil?
              @ss.skip("*") or fail!("xsltCompileStepPattern : Name expected")
              push(Step.new((axis == :attribute) ? :attribute : :namespace, nil, ns._href))
            else
              push(Step.new((axis == :attribute) ? :attribute : :element, name, ns._href))
            end
          end

          def predicates(step)
            blanks
            while @ss.skip("[")
              text = +""
              depth = 1
              until depth == 0
                piece = @ss.scan(/[^\[\]'"]+|'[^']*'|"[^"]*"|[\[\]]/) or
                  fail!("xsltCompileStepPattern : ']' expected")
                depth += 1 if piece == "["
                depth -= 1 if piece == "]"
                text << piece unless depth == 0
              end
              step.predicates << predicate(text)
              blanks
            end
          end

          # A predicate that cannot be compiled never matches; libxslt does not reject it either.
          def predicate(text)
            XPath.compile(text)
          rescue XPath::Failure => e
            @log.compile_message("#{e.message}\n")
            XPath::Literal.new("")
          end

          def literal
            blanks
            quoted = @ss.scan(/'[^']*'|"[^"]*"/) or fail!("xsltCompileIdKeyPattern : Literal expected")
            blanks
            quoted[1..-2]
          end

          def close
            @ss.skip(")") or fail!("xsltCompileIdKeyPattern : ) expected")
          end

          def id_or_key(name, first, axis)
            @ss.skip("(")
            blanks
            case name
            when "id", "key"
              fail!("xsltCompileIdKeyPattern : node type") unless first

              value = literal
              if name == "id"
                step = Step.new(:id, value)
              else
                @ss.skip(",") or fail!("xsltCompileIdKeyPattern : , expected")
                prefix, local = Pure.split_qname(value)
                uri = @element._find_ns(prefix)&._href if prefix
                step = Step.new(:key, [local, literal], uri)
              end
            when "processing-instruction" then step = Step.new(:pi, @ss.check(/\)/) ? nil : literal)
            when "text", "comment" then step = Step.new(name.to_sym)
            when "node" then step = Step.new((axis == :attribute) ? :attribute : :node)
            else
              fail!("xsltCompileIdKeyPattern : #{first ? "expecting 'key' or 'id' or node type" : "node type"}")
            end
            close
            push(step)
            predicates(step) if first
          end
        end
      end
    end
  end
end
