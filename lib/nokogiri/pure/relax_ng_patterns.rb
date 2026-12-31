# frozen_string_literal: true

module Nokogiri
  module Pure
    module RNG
      # Sets of names: [:name, ns, local], [:ns, ns, except], [:any, except] or [:choice, list]. The
      # empty string stands for no namespace.
      module NameClass
        class << self
          def include?(names, ns, name)
            case names[0]
            when :name then names[2] == name && names[1] == ns
            when :any then names[1].nil? || !include?(names[1], ns, name)
            when :ns then names[1] == ns && (names[2].nil? || !include?(names[2], ns, name))
            else names[1].any? { |other| include?(other, ns, name) }
            end
          end

          # Two classes overlap if they share one of the names that tell them apart (James Clark, "An
          # algorithm for RELAX NG validation").
          def overlap?(one, other)
            (representatives(one) + representatives(other)).any? do |ns, name|
              include?(one, ns, name) && include?(other, ns, name)
            end
          end

          private

          ELSEWHERE = "\u0000"
          private_constant :ELSEWHERE

          def representatives(names)
            case names[0]
            when :name then [[names[1], names[2]]]
            when :any then [[ELSEWHERE, ELSEWHERE]] + (names[1] ? representatives(names[1]) : [])
            when :ns then [[names[1], ELSEWHERE]] + (names[2] ? representatives(names[2]) : [])
            else names[1].flat_map { |other| representatives(other) }
            end
          end
        end
      end

      # Validation by derivatives: the derivative of a pattern with respect to a piece of a document is
      # the pattern that the rest of the document has to match.
      #
      # Every pattern is created only once, so patterns can be compared by identity and derivatives can
      # be remembered.
      class Patterns
        class Pattern
          attr_reader :id, :type, :one, :other
          attr_accessor :nullable

          def initialize(id, type, one, other)
            @id = id
            @type = type
            @one = one
            @other = other
          end

          def inspect = "#<Pattern #{@type}>"
          def eql?(other) = equal?(other)
          def ==(other) = equal?(other)
          def hash = @id
        end

        # The content of an element is only worked out when a document has such an element, which is also
        # what allows patterns to be recursive.
        class ElementPattern < Pattern
          def content
            @other = @other.call if @other.is_a?(Proc)
            @other
          end
        end

        MEMO_LIMIT = 50_000

        attr_reader :empty, :not_allowed, :text

        def initialize
          @count = 0
          @table = {}
          @opened = {}
          @closed = {}
          @empty = create(Pattern, :empty)
          @not_allowed = create(Pattern, :not_allowed)
          @text = create(Pattern, :text)
          @empty.nullable = @text.nullable = true
        end

        #### constructors

        def choice(one, other)
          return other if one.equal?(@not_allowed) || one.equal?(other)
          return one if other.equal?(@not_allowed)

          list = members(one) | members(other)
          list.sort_by!(&:id)
          return list.first if list.length == 1

          intern(:choice, list, nil, list.map(&:id), list.any?(&:nullable))
        end

        def group(one, other)
          return @not_allowed if one.equal?(@not_allowed) || other.equal?(@not_allowed)
          return other if one.equal?(@empty)
          return one if other.equal?(@empty)

          intern(:group, one, other, [one.id, other.id], one.nullable && other.nullable)
        end

        def interleave(one, other)
          return @not_allowed if one.equal?(@not_allowed) || other.equal?(@not_allowed)
          return other if one.equal?(@empty)
          return one if other.equal?(@empty)

          one, other = other, one if one.id > other.id
          intern(:interleave, one, other, [one.id, other.id], one.nullable && other.nullable)
        end

        def one_or_more(one)
          return one if one.equal?(@not_allowed) || one.equal?(@empty) || one.type == :one_or_more

          intern(:one_or_more, one, nil, one.id, one.nullable)
        end

        def after(one, other)
          return @not_allowed if one.equal?(@not_allowed) || other.equal?(@not_allowed)

          intern(:after, one, other, [one.id, other.id], false)
        end

        def list(one)
          one.equal?(@not_allowed) ? one : intern(:list, one, nil, one.id, false)
        end

        def attribute(names, value)
          value.equal?(@not_allowed) ? value : intern(:attribute, names, value, [names, value.id], false)
        end

        # +test+ is called with text and a Checker
        def data(test, except) = create(Pattern, :data, test, except)
        def value(test) = create(Pattern, :value, test)
        def element(names, &content) = create(ElementPattern, :element, names, content)

        #### derivatives

        # <name
        def descend(pattern, ns, name)
          case pattern.type
          when :empty, :not_allowed, :text, :data, :value, :list, :attribute then return @not_allowed
          when :element
            return NameClass.include?(pattern.one, ns, name) ? after(pattern.content, @empty) : @not_allowed
          end

          key = [pattern.id, ns, name]
          known = @opened[key]
          return known if known

          result = case pattern.type
          when :choice then pattern.one.reduce(@not_allowed) { |sum, member| choice(sum, descend(member, ns, name)) }
          when :group
            one, other = pattern.one, pattern.other
            first = extend_after(descend(one, ns, name)) { |rest| group(rest, other) }
            one.nullable ? choice(first, descend(other, ns, name)) : first
          when :interleave
            one, other = pattern.one, pattern.other
            choice(
              extend_after(descend(one, ns, name)) { |rest| interleave(rest, other) },
              extend_after(descend(other, ns, name)) { |rest| interleave(one, rest) },
            )
          when :one_or_more
            again = choice(pattern, @empty)
            extend_after(descend(pattern.one, ns, name)) { |rest| group(rest, again) }
          else
            extend_after(descend(pattern.one, ns, name)) { |rest| after(rest, pattern.other) }
          end
          @opened.clear if @opened.length > MEMO_LIMIT
          @opened[key] = result
        end

        def attribute_seen(pattern, ns, name, text, checker)
          case pattern.type
          when :choice then pattern.one.reduce(@not_allowed) { |sum, member| choice(sum, attribute_seen(member, ns, name, text, checker)) }
          when :after then after(attribute_seen(pattern.one, ns, name, text, checker), pattern.other)
          when :group, :interleave
            one, other = pattern.one, pattern.other
            combine = pattern.type
            choice(
              send(combine, attribute_seen(one, ns, name, text, checker), other),
              send(combine, one, attribute_seen(other, ns, name, text, checker)),
            )
          when :one_or_more then group(attribute_seen(pattern.one, ns, name, text, checker), choice(pattern, @empty))
          when :attribute
            (NameClass.include?(pattern.one, ns, name) && matches_text?(pattern.other, text, checker)) ? @empty : @not_allowed
          else @not_allowed
          end
        end

        # >
        def close(pattern)
          case pattern.type
          when :attribute then return @not_allowed
          when :empty, :not_allowed, :text, :data, :value, :list, :element then return pattern
          end

          known = @closed[pattern]
          return known if known

          result = case pattern.type
          when :choice then pattern.one.reduce(@not_allowed) { |sum, member| choice(sum, close(member)) }
          when :one_or_more then one_or_more(close(pattern.one))
          when :after then after(close(pattern.one), pattern.other)
          else send(pattern.type, close(pattern.one), close(pattern.other))
          end
          @closed.clear if @closed.length > MEMO_LIMIT
          @closed[pattern] = result
        end

        def text_seen(pattern, text, checker)
          case pattern.type
          when :text then pattern
          when :choice then pattern.one.reduce(@not_allowed) { |sum, member| choice(sum, text_seen(member, text, checker)) }
          when :after then after(text_seen(pattern.one, text, checker), pattern.other)
          when :interleave
            one, other = pattern.one, pattern.other
            choice(interleave(text_seen(one, text, checker), other), interleave(one, text_seen(other, text, checker)))
          when :group
            one, other = pattern.one, pattern.other
            first = group(text_seen(one, text, checker), other)
            one.nullable ? choice(first, text_seen(other, text, checker)) : first
          when :one_or_more then group(text_seen(pattern.one, text, checker), choice(pattern, @empty))
          when :value then pattern.one.call(text, checker) ? @empty : @not_allowed
          when :data
            (pattern.one.call(text, checker) && !(pattern.other && matches_text?(pattern.other, text, checker))) ? @empty : @not_allowed
          when :list
            rest = text.split(/[ \t\n\r]+/).reject(&:empty?).reduce(pattern.one) { |left, word| text_seen(left, word, checker) }
            rest.nullable ? @empty : @not_allowed
          else @not_allowed
          end
        end

        # </name>
        def finish(pattern)
          case pattern.type
          when :choice then pattern.one.reduce(@not_allowed) { |sum, member| choice(sum, finish(member)) }
          when :after then pattern.one.nullable ? pattern.other : @not_allowed
          else @not_allowed
          end
        end

        def matches_text?(pattern, text, checker)
          (pattern.nullable && blank?(text)) || text_seen(pattern, text, checker).nullable
        end

        def blank?(text) = text.match?(/\A[ \t\n\r]*\z/)

        #### for messages

        # The patterns for elements and data that could come next
        def upcoming(pattern, found = [])
          case pattern.type
          when :element, :data, :value, :list, :text then found << pattern
          when :choice then pattern.one.each { |member| upcoming(member, found) }
          when :one_or_more, :after then upcoming(pattern.one, found)
          when :interleave
            upcoming(pattern.one, found)
            upcoming(pattern.other, found)
          when :group
            upcoming(pattern.one, found)
            upcoming(pattern.other, found) if pattern.one.nullable || pattern.one.type == :attribute
          end
          found
        end

        def attribute_allowed?(pattern, ns, name)
          case pattern.type
          when :attribute then NameClass.include?(pattern.one, ns, name)
          when :choice then pattern.one.any? { |member| attribute_allowed?(member, ns, name) }
          when :one_or_more, :after then attribute_allowed?(pattern.one, ns, name)
          when :group, :interleave then attribute_allowed?(pattern.one, ns, name) || attribute_allowed?(pattern.other, ns, name)
          else false
          end
        end

        private

        def members(pattern) = (pattern.type == :choice) ? pattern.one : [pattern]

        def create(kind, type, one = nil, other = nil)
          kind.new(@count += 1, type, one, other)
        end

        def intern(type, one, other, key, nullable)
          known = (@table[type] ||= {})[key]
          return known if known

          pattern = create(Pattern, type, one, other)
          pattern.nullable = nullable
          @table[type][key] = pattern
        end

        def extend_after(pattern, &block)
          case pattern.type
          when :after then after(pattern.one, yield(pattern.other))
          when :choice then pattern.one.reduce(@not_allowed) { |sum, member| choice(sum, extend_after(member, &block)) }
          else @not_allowed
          end
        end
      end
    end
  end
end
