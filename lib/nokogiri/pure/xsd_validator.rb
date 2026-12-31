# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSD
      # The subset of XPath that selectors and fields of identity constraints use.
      #
      # Each alternative is [descendant?, steps, attribute]; a step is [namespace, name], where either
      # may be :any.
      class IdentityPath
        attr_reader :source, :alternatives

        NAME = "(?:(?<prefix>[^\\s:|/@*()\\[\\]]+)\\s*:\\s*)?(?<name>\\*|[^\\s:|/@*()\\[\\]]+)"
        STEP = /\A\s*(?:child\s*::\s*)?#{NAME}\s*\z/
        ATTRIBUTE = /\A\s*(?:@|attribute\s*::)\s*#{NAME}\s*\z/
        private_constant :NAME, :STEP, :ATTRIBUTE

        class << self
          # nil if the path is not allowed
          def parse(source, field, &lookup)
            alternatives = source.split("|", -1).map do |text|
              alternative(text, field, &lookup) or return
            end
            new(source, alternatives) unless alternatives.empty?
          end

          private

          def alternative(text, field, &lookup)
            descendant = !text.sub!(%r{\A\s*\.\s*//}, "").nil? if (text = text.dup)
            attribute = nil
            steps = []
            parts = text.split("/", -1)
            return if parts.empty?

            parts.each_with_index do |part, index|
              if part.strip == "." then next
              elsif (match = STEP.match(part)) then steps << (test(match, &lookup) or return)
              elsif field && index == parts.length - 1 && (match = ATTRIBUTE.match(part))
                attribute = test(match, &lookup) or return
              else
                return
              end
            end
            [descendant, steps, attribute]
          end

          def test(match)
            prefix, name = match[:prefix], match[:name]
            return if name != "*" && !name.match?(Lexical::NCNAME)

            if prefix
              ns = yield(prefix) or return
              return [ns, (name == "*") ? :any : name]
            end
            (name == "*") ? [:any, :any] : [nil, name]
          end
        end

        def initialize(source, alternatives)
          @source = source
          @alternatives = alternatives
        end

        # Does the path lead from the element at +from+ to that at the end of +frames+?
        def element?(frames, from)
          @alternatives.any? { |descendant, steps, attribute| attribute.nil? && leads?(frames, from, descendant, steps) }
        end

        def attribute?(frames, from, ns, name)
          @alternatives.any? do |descendant, steps, attribute|
            attribute && accepts?(attribute, ns, name) && leads?(frames, from, descendant, steps)
          end
        end

        private

        def accepts?(test, ns, name)
          (test[0] == :any || test[0] == ns) && (test[1] == :any || test[1] == name)
        end

        def leads?(frames, from, descendant, steps)
          distance = frames.length - 1 - from
          return false if descendant ? distance < steps.length : distance != steps.length

          first = frames.length - steps.length
          steps.each_with_index.all? { |step, index| accepts?(step, frames[first + index].ns, frames[first + index].name) }
        end
      end

      class Validator
        include Messages
        include SimpleTypeChecker

        class Frame
          attr_accessor :node, :ns, :name, :decl, :type, :local_type, :nilled, :empty, :bad, :unexpected, :state,
            :text, :value, :value_needed, :matchers, :matches, :tables, :keyrefs, :untyped

          def initialize(node, ns, name)
            @node = node
            @ns = ns
            @name = name
            @empty = true
            @value = FAIL
          end
        end

        # The progress of one identity constraint within one element
        Matcher = Struct.new(:definition, :depth, :targets, :index)
        # Looks for the nodes that a selector or a field leads to. A field belongs to a +record+, the
        # list of keys of one node that the selector found.
        Search = Struct.new(:matcher, :path, :depth, :field, :records)
        Target = Struct.new(:keys, :node, :name)
        Table = Struct.new(:nodes, :duplicates)

        def initialize(definitions, located: true)
          @definitions = definitions
          @located = located
        end

        def validate(doc)
          @doc = doc
          @errors = []
          @frames = []
          @searches = []
          @keyref_depths = {}
          @ids = {}
          @skip = nil
          root = doc.root
          if root.nil?
            @errors << error_at(1, nil, "The document has no document element.")
          else
            catch(:stop) { walk(root) }
          end
          @errors
        end

        private

        #### errors

        def error_at(code, node, message, line = nil)
          element = node && ((node._type == T_ATTRIBUTE) ? node._parent : node)
          Pure.error(
            message, domain: Domain::SCHEMASV, code: code, level: ERROR, file: @doc._url, line: line || (element ? element.line : 0),
            path: (element && @located) ? Pure.node_path(element) : nil
          )
        end

        def error(code, message, node = nil)
          node ||= @frames.last.node
          @errors << error_at(code, node, "#{prefix(node)}#{message}")
        end

        def prefix(node)
          attribute = node._type == T_ATTRIBUTE
          element = attribute ? node._parent : node
          text = "Element '#{qname(element._ns&._href, element._name)}'"
          text += ", attribute '#{qname(node._ns&._href, node._name)}'" if attribute
          "#{text}: "
        end

        def expected(names)
          return "" if names.empty?

          " Expected is #{"one of " if names.length > 1}( #{names.join(", ")} )."
        end

        #### what SimpleTypeChecker needs

        def lookup_namespace(prefix, node)
          node ||= @frames.last.node
          node = node._parent if node._type == T_ATTRIBUTE
          return XML_NS if prefix == "xml"

          href = node._find_ns(prefix)&._href
          href unless href == ""
        end

        def notation?(uri, name)
          !@definitions.notation(uri, name).nil?
        end

        def entity?(name)
          entity = @doc._entity(name)
          !entity.nil? && entity.etype == XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
        end

        def claim_id(value, node)
          node ||= @frames.last.node
          (@ids[value] ||= node).equal?(node)
        end

        def qname_error(text, node)
          error(1824, "The QName value '#{text}' has no corresponding namespace declaration in scope.", node)
        end

        def simple_type_error(code, value, type, node)
          error(code, "'#{value}' is not a valid value of #{describe_type(type)}.", node)
        end

        def facet_error(code, value, length, type, facet, node)
          node ||= @frames.last.node
          error(code, facet_text(code, value, length, type, facet, node._type == T_ATTRIBUTE), node)
        end

        #### walking the tree

        def walk(root)
          node = root
          while true
            descend = false
            unless @skip && @frames.length >= @skip
              case node._type
              when T_ELEMENT
                @frames << Frame.new(node, node._ns&._href, node._name)
                descend = element(@frames.last)
                pop if !descend || node._first.nil?
              when T_TEXT, T_CDATA then text(node)
              when T_ENTITY_REF
                entity_reference
                throw(:stop)
              end
              if descend && node._first
                node = node._first
                next
              end
            end
            until node._next
              return if node.equal?(root)

              node = node._parent
              pop
            end
            return if node.equal?(root)

            node = node._next
          end
        end

        def entity_reference
          error(
            1818, "Internal error: xmlSchemaVDocWalk, there is at least one entity reference in the node-tree currently being " \
              "validated. Processing of entities with this XML Schema processor is not supported (yet). Please substitute entities " \
              "before validation."
          )
        end

        # Returns whether the content of the element needs to be looked at.
        def element(frame)
          attributes = frame.node._attrs
          if @frames.length > 1
            case child(frame, @frames[-2])
            when :unexpected
              frame.unexpected = true
              return false
            when :stop then return false
            end
          else
            frame.decl = @definitions.element(frame.ns, frame.name)
            if frame.decl.nil?
              error(1845, "No matching global declaration available for the validation root.")
              return false
            end
          end

          if frame.decl.is_a?(Wildcard)
            return false unless wildcard(frame)
          end
          return false if frame.decl && !declaration(frame)

          type = frame.type
          if type.nil?
            error(1875, "The type definition is absent.")
            return false
          elsif type.complex? && type.abstract
            frame.untyped = true
            error(1876, "The type definition is abstract.")
            return false
          end
          search_element(frame) unless @searches.empty?
          if type.complex?
            complex_attributes(frame, type) if attributes || !type.uses.empty?
          else
            attributes&.each { |attr| illegal_attribute(1827, attr) unless meta?(attr) }
          end
          true
        end

        # Finds the declaration or type of an element from the type of its parent.
        def child(frame, parent)
          parent.empty = false
          type = parent.type
          if parent.nilled
            error(1848, "Neither character nor element content is allowed, because the element was 'nilled'.", parent.node)
          elsif type.equal?(ANY_TYPE)
            frame.decl = @definitions.element(frame.ns, frame.name)
            if frame.decl.nil?
              attr = meta(frame, "type")
              frame.type = attr ? instance_type(attr, nil) : ANY_TYPE
              return :stop if frame.type.nil?
            end
            return
          elsif type.simple?
            error(1828, "Element content is not allowed, because the type definition is simple.", parent.node)
          elsif type.content == :empty
            error(1841, "Element content is not allowed, because the content type is empty.", parent.node)
          elsif type.content == :simple
            error(1842, "Element content is not allowed, because the content type is a simple type definition.", parent.node)
          else
            parent.state ||= type.model.start
            state, item = type.model.step(parent.state, frame.ns, frame.name)
            if state
              parent.state = state
              frame.decl = item
              return
            end
            error(1871, "This element is not expected.#{expected(type.model.expected(parent.state, tried: true))}")
          end
          # the rest of the parent's content cannot be judged
          parent.bad = true
          :unexpected
        end

        def wildcard(frame)
          process = frame.decl.process
          frame.decl = nil
          return false if process == Wildcard::SKIP

          frame.decl = @definitions.element(frame.ns, frame.name)
          return true if frame.decl

          if process == Wildcard::STRICT
            error(1845, "No matching global element declaration available, but demanded by the strict wildcard.")
            return false
          end
          attr = meta(frame, "type")
          frame.type = attr ? instance_type(attr, nil) : ANY_TYPE
          true
        end

        def declaration(frame)
          decl = frame.decl
          if decl.abstract
            error(1846, "The element declaration is abstract.")
            return false
          end
          type = decl.type
          if (attr = meta(frame, "nil"))
            value = check_simple_type(BUILTINS["boolean"], attr._value, node: attr)
            if FAIL.equal?(value) then nil
            elsif !decl.nillable
              error(1847, "The element is not 'nillable'.")
            elsif value && decl.fixed
              error(1849, "The element cannot be 'nilled' because there is a fixed value constraint defined for it.")
            else
              frame.nilled = value
            end
          end
          if (attr = meta(frame, "type")) && (local = instance_type(attr, decl))
            frame.local_type = true
            type = local
          end
          frame.type = type
          identity_constraints(frame, decl.constraints) unless decl.constraints.empty?
          true
        end

        def meta(frame, name)
          frame.node._attrs&.find { |attr| attr._name == name && attr._ns&._href == INSTANCE_NAMESPACE }
        end

        def meta?(attr)
          attr._ns&._href == INSTANCE_NAMESPACE && ["type", "nil", "schemaLocation", "noNamespaceSchemaLocation"].include?(attr._name)
        end

        # The type that xsi:type asks for
        def instance_type(attr, decl)
          text = attr._value
          match = Lexical::QNAME.match(BUILTINS["QName"].normalize(text))
          if match.nil?
            simple_type_error(1824, text, BUILTINS["QName"], attr)
            return
          end
          ns = lookup_namespace(match[1], attr)
          if match[1] && ns.nil?
            error(1824, "The QName value '#{text}' has no corresponding namespace declaration in scope.", attr)
            return
          end
          type = @definitions.type(ns, match[2])
          if type.nil?
            error(1851, "The QName value '#{qname(ns, match[2])}' of the xsi:type attribute does not resolve to a type definition.", attr)
            return
          end
          return type if decl.nil?

          blocked = decl.block & [:extension, :restriction]
          blocked |= decl.type.block if decl.type.complex?
          return type if XSD.derivation_ok?(type, decl.type, blocked)

          error(
            1852, "The type definition '#{qname(type.ns, type.name)}', specified by xsi:type, is blocked or not validly derived from the " \
              "type definition of the element declaration.", attr
          )
          nil
        end

        def text(node)
          frame = @frames.last
          frame.empty = false
          type = frame.type
          content = node._content
          if frame.nilled
            error(1848, "Neither character nor element content is allowed because the element is 'nilled'.")
          elsif type.complex? && type.content == :empty
            error(1841, "Character content is not allowed, because the content type is empty.")
          elsif type.complex? && type.content == :elements
            return if node._type == T_TEXT && content.match?(/\A[ \t\n\r]*\z/)

            error(1843, "Character content other than whitespace is not allowed because the content type is 'element-only'.")
          elsif type.complex? && type.content == :mixed && frame.decl&.value.nil?
            nil
          else
            frame.text = frame.text ? frame.text + content : content
          end
        end

        #### attributes

        def illegal_attribute(code, attr)
          error(code, "The attribute '#{qname(attr._ns&._href, attr._name)}' is not allowed.", attr)
        end

        def complex_attributes(frame, type)
          problems = []
          found = 0
          id_seen = false
          uses = type.uses_by_name
          frame.node._attrs&.each do |attr|
            next if meta?(attr)

            ns = attr._ns&._href
            use = uses[[ns, attr._name]]
            if use
              found += 1
              check_attribute(attr, ns, use.decl, use, problems)
            elsif type.wildcard.nil?
              problems << -> { illegal_attribute(1866, attr) }
            elsif !type.wildcard.allows?(ns)
              problems << -> { illegal_attribute(1867, attr) }
            elsif type.wildcard.process != Wildcard::SKIP
              decl = @definitions.attribute(ns, attr._name)
              if decl.nil?
                next unless type.wildcard.process == Wildcard::STRICT

                problems << lambda do
                  error(1878, "No matching global attribute declaration available, but demanded by the strict wildcard.", attr)
                end
              elsif decl.type.derived_from_builtin?(:ID) && (id_seen || uses.any? { |_, other| other.type.derived_from_builtin?(:ID) })
                next
              else
                id_seen = true if decl.type.derived_from_builtin?(:ID)
                check_attribute(attr, ns, decl, nil, problems)
              end
            end
          end
          if found < uses.length
            type.uses.each do |use|
              next unless use.required || (use.constraint && !@searches.empty?)
              next if frame.node._attrs&.any? { |attr| attr._name == use.name && attr._ns&._href == use.ns }

              if use.required
                problems << -> { error(1868, "The attribute '#{qname(use.ns, use.name)}' is required but missing.") }
              else
                default_attribute(use)
              end
            end
          end
          problems.each(&:call)
        end

        def check_attribute(attr, ns, decl, use, problems)
          fixed = decl.fixed || use&.fixed
          matches = @searches.empty? ? [] : field_matches(ns, decl.name)
          text = attr._value
          value = check_simple_type(decl.type, text, normalize: fixed || !matches.empty?, node: attr)
          if fixed && !FAIL.equal?(value)
            constraint = use&.value || decl.value
            required = check_simple_type(decl.type, constraint, report: false, normalize: true, node: attr)
            unless FAIL.equal?(required) || XSD.equal?(value, required)
              problems << -> { error(1874, "The value '#{text}' does not match the fixed value constraint '#{constraint}'.", attr) }
            end
          end
          matches.reverse_each { |search| add_key(search, search.records.last, decl.type, value, attr) }
        end

        def default_attribute(use)
          matches = field_matches(use.ns, use.name)
          return if matches.empty?

          value = check_simple_type(use.type, use.constraint.first, report: false, normalize: true)
          matches.reverse_each { |search| add_key(search, search.records.last, use.type, value, nil) }
        end

        #### the end of an element

        def pop
          frame = @frames.last
          content(frame) if frame.type && !frame.unexpected && !frame.untyped
          if frame.unexpected
            @skip = @frames.length - 1 # the parent's remaining content
          elsif @skip == @frames.length
            @skip = nil
          end
          finish_searches(frame) if frame.matches
          if frame.matchers
            fill_tables(frame)
            check_keyrefs(frame) if frame.keyrefs
          end
          bubble(frame) if frame.tables && @frames.length > 1
          depth = @frames.length - 1
          @searches.reject! { |search| search.depth == depth } unless @searches.empty?
          @keyref_depths.reject! { |_, other| other == depth } unless @keyref_depths.empty?
          @frames.pop
        end

        def content(frame)
          type = frame.type
          decl = frame.decl
          complex = type.complex?
          if complex && [:mixed, :elements].include?(type.content)
            if !type.equal?(ANY_TYPE) && !frame.bad && !frame.nilled
              state = frame.state || type.model.start
              unless state.final
                frame.bad = true
                error(1871, "Missing child element(s).#{expected(type.model.expected(state))}")
              end
            end
            return if type.content == :elements
          end

          simple = complex ? (type.simple_type if type.content == :simple) : type
          if decl.nil?
            check_value(frame, simple, frame.text) if simple
          elsif decl.value && frame.empty && !frame.nilled
            if frame.local_type && simple.nil? && !(type.content == :mixed && (type.particle.nil? || type.particle.emptiable?))
              error(
                3059, "For a string to be a valid default, the type definition must be a simple type or a complex type with simple " \
                  "content or mixed content and a particle emptiable."
              )
            elsif simple
              frame.value_needed ||= frame.local_type
              check_value(frame, simple, decl.value)
            end
          elsif !frame.nilled
            return if simple && !check_value(frame, simple, frame.text)

            fixed_value(frame, decl, type) if decl.fixed
          end
        end

        def check_value(frame, type, text)
          value = check_simple_type(type, text || "", normalize: frame.value_needed)
          frame.value = value if frame.value_needed
          !FAIL.equal?(value)
        end

        def fixed_value(frame, decl, type)
          text = frame.text
          return if text == decl.value

          # Like libxml2, this compares the text and not the values.
          if type.complex? && type.content == :mixed
            error(1857, "The initial value '#{text}' does not match the fixed value constraint '#{decl.value}'.")
          else
            error(1858, "The actual value '#{text}' does not match the fixed value constraint '#{decl.value}'.")
          end
        end

        #### identity constraints

        def identity_constraints(frame, constraints)
          depth = @frames.length - 1
          frame.matchers = constraints.map do |definition|
            if definition.kind == :keyref && definition.refer&.target
              frame.keyrefs = true
              target = definition.refer.target
              @keyref_depths[target] = depth unless @keyref_depths[target]&.<=(depth)
            end
            matcher = Matcher.new(definition, depth, [], {})
            @searches << Search.new(matcher, definition.selector, depth, nil, []) if definition.selector
            matcher
          end
        end

        # Notes which selectors and fields lead to the element that has just been opened.
        def search_element(frame)
          depth = @frames.length - 1
          index = 0
          # fields that a selector adds may lead to the same element
          while (search = @searches[index])
            index += 1
            next unless search.path.element?(@frames, search.depth)

            (frame.matches ||= []) << search
            if search.field
              frame.value_needed = true
            else
              record = Array.new(search.matcher.definition.fields.length)
              search.records << record
              search.matcher.definition.fields.each_with_index do |path, field|
                @searches << Search.new(search.matcher, path, depth, field, [record])
              end
            end
          end
        end

        def field_matches(ns, name)
          @searches.select { |search| search.field && search.path.attribute?(@frames, search.depth, ns, name) }
        end

        def constraint_name(definition)
          "#{definition.kind} identity-constraint '#{qname(definition.ns, definition.name)}'"
        end

        def add_key(search, record, type, value, node)
          definition = search.matcher.definition
          if type.nil?
            error(1877, "The XPath '#{search.path.source}' of a field of #{constraint_name(definition)} does evaluate to a node of non-simple type.", node)
          elsif FAIL.equal?(value)
            error(1877, "Warning: No precomputed value available, the value was either invalid or something strange happened.", node)
          elsif record[search.field]
            error(
              1877, "The XPath '#{search.path.source}' of a field of #{constraint_name(definition)} evaluates to a node-set with more than " \
                "one member.", node
            )
          else
            record[search.field] = [value, type]
          end
        end

        def finish_searches(frame)
          type = frame.type
          simple = type.simple? ? type : (type.simple_type if type.content == :simple)
          frame.matches.reverse_each do |search|
            if search.field
              add_key(search, search.records.last, simple, frame.value, nil)
            else
              select(search.matcher, search.records.pop)
            end
          end
        end

        def select(matcher, keys)
          definition = matcher.definition
          if keys.any?(&:nil?)
            error(1877, "Not all fields of #{constraint_name(definition)} evaluate to a node.") if definition.kind == :key
            return
          end
          target = Target.new(keys, @frames.last.node, qname(@frames.last.ns, @frames.last.name))
          unless definition.kind == :keyref
            bucket = (matcher.index[key_hash(keys)] ||= [])
            if bucket.any? { |other| same_keys?(other, target) }
              error(1877, "Duplicate key-sequence #{key_sequence(keys)} in #{constraint_name(definition)}.")
              return
            end
            bucket << target
          end
          matcher.targets << target
        end

        def key_hash(keys) = keys.map { |value, _| XSD.canonical(value) }
        def key_sequence(keys) = "[#{keys.map { |value, _| "'#{XSD.canonical(value)}'" }.join(", ")}]"

        def same_keys?(one, other)
          one.keys.each_with_index.all? do |(value, type), index|
            other_value, other_type = other.keys[index]
            (type.builtin == :anySimpleType) == (other_type.builtin == :anySimpleType) && XSD.equal?(value, other_value)
          end
        end

        # Tables of the nodes that keyrefs can refer to are only kept where there is such a keyref.
        def fill_tables(frame)
          frame.matchers.each do |matcher|
            definition = matcher.definition
            next if definition.kind == :keyref || matcher.targets.empty? || !@keyref_depths[definition]

            merge(frame, definition, matcher.targets, own: true)
          end
        end

        def merge(frame, definition, targets, own: false)
          table = ((frame.tables ||= {})[definition] ||= Table.new({}, {}))
          targets.each do |target|
            key = key_hash(target.keys)
            next if table.duplicates[key]&.any? { |other| same_keys?(other, target) }

            existing = table.nodes[key]&.find { |other| same_keys?(other, target) }
            if existing
              table.nodes[key].delete_if { |other| other.equal?(existing) }
              (table.duplicates[key] ||= []) << existing
            else
              (table.nodes[key] ||= []) << target
            end
          end
          table
        end

        def bubble(frame)
          depth = @frames.length - 1
          parent = @frames[-2]
          frame.tables.each do |definition, table|
            next unless @keyref_depths[definition]&.<(depth)

            if parent.tables&.key?(definition)
              merge(parent, definition, table.nodes.values.flatten(1))
            else
              (parent.tables ||= {})[definition] = table
            end
          end
        end

        def check_keyrefs(frame)
          frame.matchers.each do |matcher|
            definition = matcher.definition
            next unless definition.kind == :keyref

            table = frame.tables && frame.tables[definition.refer.target]
            matcher.targets.each do |target|
              key = key_hash(target.keys)
              next if table && table.nodes[key]&.any? { |other| same_keys?(other, target) }

              name = qname(definition.ns, definition.name)
              message = if table && table.duplicates[key]&.any? { |other| same_keys?(other, target) }
                "More than one match found for key-sequence #{key_sequence(target.keys)} of keyref '#{name}'."
              else
                "No match found for key-sequence #{key_sequence(target.keys)} of keyref '#{name}'."
              end
              @errors << error_at(1877, nil, "Element '#{target.name}': #{message}", target.node.line)
            end
          end
        end
      end
    end
  end
end
