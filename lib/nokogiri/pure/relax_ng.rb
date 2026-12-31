# frozen_string_literal: true

module Nokogiri
  module Pure
    module RNG
      class Validator
        Frame = Struct.new(:node, :children, :index)

        def initialize(patterns, start)
          @patterns = patterns
          @start = start
        end

        def validate(doc)
          @doc = doc
          @errors = []
          @checker = Checker.new(doc)
          root = doc.root
          if root.nil?
            error(35, nil, "Extra data in the document")
          else
            walk(root)
          end
          @errors
        end

        private

        def error(code, node, message)
          @errors << Pure.error(
            message, domain: Domain::RELAXNGV, code: code, level: ERROR, file: @doc._url, line: node ? node.line : 0,
            path: node && Pure.node_path(node)
          )
          nil
        end

        # Stops at the first thing that does not match, since nothing after it can be judged.
        def walk(root)
          pattern = descend(@start, root, nil) or return
          stack = [Frame.new(root, children(root), 0)]
          until stack.empty?
            frame = stack.last
            child = frame.children[frame.index]
            frame.index += 1
            if child.nil?
              pattern = finish(pattern, frame) or return
              stack.pop
            elsif child.is_a?(String)
              pattern = text(pattern, child, frame) or return
            else
              pattern = descend(pattern, child, frame.node) or return
              stack << Frame.new(child, children(child), 0)
            end
          end
        end

        # Elements and runs of text. Text of only white space does not count next to elements.
        def children(node)
          list = []
          node._each_child do |child|
            case child._type
            when T_ELEMENT then list << child
            when T_TEXT, T_CDATA, T_ENTITY_REF
              content = (child._type == T_ENTITY_REF) ? child._text_content : child._content
              list.last.is_a?(String) ? list[-1] += content : list << content
            end
          end
          list.reject! { |child| child.is_a?(String) && @patterns.blank?(child) } if list.length > 1
          list
        end

        def descend(pattern, node, parent)
          ns = node._ns&._href || ""
          name = node._name
          opened = @patterns.descend(pattern, ns, name)
          return unexpected(pattern, node, parent, ns, name) if opened.equal?(@patterns.not_allowed)

          @checker.node = node
          node._attrs&.each do |attr|
            attr_ns = attr._ns&._href || ""
            left = @patterns.attribute_seen(opened, attr_ns, attr._name, attr._value, @checker)
            if left.equal?(@patterns.not_allowed)
              if @patterns.attribute_allowed?(opened, attr_ns, attr._name)
                return error(24, node, "Element #{name} failed to validate attributes")
              end

              return error(27, node, "Invalid attribute #{attr._name} for element #{name}")
            end
            opened = left
          end
          closed = @patterns.close(opened)
          return error(24, node, "Element #{name} failed to validate attributes") if closed.equal?(@patterns.not_allowed)

          closed
        end

        def unexpected(pattern, node, parent, ns, name)
          wanted = @patterns.upcoming(pattern).select { |candidate| candidate.type == :element }.uniq(&:one)
          names = wanted.first.one if wanted.length == 1
          return error(38, node, "Did not expect element #{name} there") if names.nil? || (parent && nullable_content?(pattern))

          if names[0] == :name && names[2] != name
            error(13, node, "Expecting element #{names[2]}, got #{name}")
          elsif names[0] == :name && names[1] != ns
            if names[1].empty? then error(19, node, "Expecting no namespace for element #{name}")
            elsif ns.empty? then error(15, node, "Expecting a namespace for element #{name}")
            else error(17, node, "Element #{name} has wrong namespace: expecting #{names[1]}")
            end
          else
            return error(38, node, "Did not expect element #{name} there")
          end
          error(25, node, "Element #{parent._name} failed to validate content") if parent
        end

        def nullable_content?(pattern)
          !@patterns.finish(pattern).equal?(@patterns.not_allowed)
        end

        def text(pattern, text, frame)
          @checker.node = frame.node
          seen = @patterns.text_seen(pattern, text, @checker)
          if frame.children.length == 1 && @patterns.blank?(text)
            seen = @patterns.choice(pattern, seen)
          end
          return seen unless seen.equal?(@patterns.not_allowed)

          name = frame.node._name
          return error(39, frame.node, "Did not expect text in element #{name} content") if @patterns.upcoming(pattern).empty?

          error(25, frame.node, "Element #{name} failed to validate content")
        end

        def finish(pattern, frame)
          # no content is the same as an empty string
          if frame.children.empty?
            @checker.node = frame.node
            pattern = @patterns.choice(pattern, @patterns.text_seen(pattern, "", @checker))
          end
          finished = @patterns.finish(pattern)
          return finished unless finished.equal?(@patterns.not_allowed)

          wanted = @patterns.upcoming(pattern)
          if wanted.any? { |candidate| candidate.type == :element }
            names = wanted.first.one if wanted.length == 1
            return error(22, frame.node, "Expecting an element #{names[2] if names && names[0] == :name}, got nothing")
          end
          error(25, frame.node, "Element #{frame.node._name} failed to validate content")
        end
      end
    end
  end

  module XML
    class RelaxNG < Schema
      class << self
        def from_document(document, parse_options = nil)
          load_schema(document, parse_options) do |doc, options|
            compiler = Pure::RNG::Compiler.new(options)
            start = compiler.compile(doc)
            [start && [compiler.patterns, start], compiler.errors]
          end
        end
      end

      private

      def validate_document(document)
        Pure::RNG::Validator.new(*@definitions).validate(document)
      end
    end
  end
end
