# frozen_string_literal: true

module Nokogiri
  module Pure
    # The validity constraints of XML 1.0 (https://www.w3.org/TR/xml/#sec-valid)
    class DTDValidator
      # An element's content model as a set of positions (the Glushkov construction). XML requires
      # content models to be deterministic, which means that at most one position matches next.
      class ContentModel
        class << self
          def for(decl)
            decl._model ||= new(decl.content)
          end

          def describe(content, group = true)
            text = case content.type
            when 1 then +"#PCDATA"
            when 2 then +(content._prefix ? "#{content._prefix}:#{content._name}" : content._name)
            else
              left = content._c1
              right = content._c2
              other = (content.type == 3) ? 4 : 3
              describe(left, left.type >= 3) << ((content.type == 3) ? " , " : " | ") <<
                describe(right, right.type != 2 && (right.type == other || right.occur != 1))
            end
            text = +"(" << text << ")" if group
            text << ["", "", "?", "*", "+"][content.occur]
          end
        end

        def initialize(content)
          @names = []
          @follow = []
          first, @last, @nullable = build(content)
          @start = index(first)
          @next = @follow.map { |positions| index(positions) }
          @last = @last.to_h { |position| [position, true] }
        end

        def deterministic?
          @ambiguous.nil?
        end

        # Yields nothing: the caller feeds names one at a time and keeps the state.
        def advance(state, name)
          (state ? @next[state] : @start)[name]
        end

        def accepts?(state)
          state ? @last.key?(state) : @nullable
        end

        private

        def index(positions)
          table = {}
          positions.each do |position|
            name = @names[position]
            @ambiguous = true if table.key?(name) && table[name] != position
            table[name] ||= position
          end
          table
        end

        def build(content)
          case content.type
          when 2
            position = @names.length
            @names << (content._prefix ? "#{content._prefix}:#{content._name}" : content._name)
            @follow << []
            first = [position]
            last = [position]
            nullable = false
          when 1
            first = last = []
            nullable = true
          else
            # sequences and choices are nested to the right, and can be long
            parts = [build(content._c1)]
            rest = content._c2
            while rest.type == content.type && rest.occur == 1
              parts << build(rest._c1)
              rest = rest._c2
            end
            parts << build(rest)
            if content.type == 4
              first = parts.flat_map { |p| p[0] }
              last = parts.flat_map { |p| p[1] }
              nullable = parts.any? { |p| p[2] }
            else
              first, last, nullable = parts.shift
              parts.each do |f, l, n|
                last.each { |position| @follow[position] |= f }
                first += f if nullable
                last = n ? last + l : l
                nullable &&= n
              end
            end
          end
          last.each { |position| @follow[position] |= first } if content.occur >= 3
          [first, last, nullable || content.occur == 2 || content.occur == 3]
        end
      end

      # Attribute types
      CDATA = 1
      ID = 2
      IDREF = 3
      IDREFS = 4
      ENTITY = 5
      ENTITIES = 6
      NMTOKEN = 7
      NMTOKENS = 8
      ENUMERATION = 9
      NOTATION = 10

      NAME = /\A#{Chars::NAME}\z/
      NAMES = /\A#{Chars::NAME}(?:\x20#{Chars::NAME})*\z/
      NMTOKEN_PATTERN = /\A#{Chars::NMTOKEN}\z/
      NMTOKENS_PATTERN = /\A\s*#{Chars::NMTOKEN}(?:\x20#{Chars::NMTOKEN})*\s*\z/

      class << self
        def syntax?(type, value)
          case type
          when ID, IDREF, ENTITY, NOTATION then value.match?(NAME)
          when IDREFS, ENTITIES then value.match?(NAMES)
          when NMTOKEN then value.match?(NMTOKEN_PATTERN)
          when NMTOKENS, ENUMERATION then value.match?(NMTOKENS_PATTERN)
          else true
          end
        end
      end

      def initialize(doc, internal, external = nil, &report)
        @doc = doc
        @subsets = [internal, external].compact
        @internal = internal
        @external = external
        @errors = []
        @report = report || proc { |error| @errors << error }
        @ids = {}
        @references = []
      end

      # Validate the whole document. Returns the errors.
      def validate
        root = @doc.root
        if root.nil?
          error(525, "no root element", node: nil)
        elsif root_name?(root)
          node = root
          while node
            if node._type == T_ELEMENT
              element(node)
              attributes(node)
            end
            if node._type == T_ELEMENT && node._first
              node = node._first
            else
              node = node._parent until node.equal?(root) || node._next
              break if node.equal?(root)

              node = node._next
            end
          end
          references
        end
        @errors
      end

      # --- declarations ---------------------------------------------------------------------------

      def declaration_added(decl)
        case decl._type
        when T_ELEMENT_DECL then element_declaration(decl)
        when T_ATTRIBUTE_DECL then attribute_declaration(decl)
        end
      end

      # Constraints that depend on all of the declarations
      def finish_declarations
        @subsets.each do |dtd|
          dtd._attlists&.each_value do |table|
            table.each_value do |decl|
              if decl.attribute_type.between?(ENTITY, ENTITIES) || decl.attribute_type == NOTATION
                special_value(decl._name, decl.attribute_type, decl._default, @doc) if decl._default
                decl._enumeration&.each { |value| special_value(decl._name, decl.attribute_type, value, @doc) }
              end
              notation_attribute(decl) if decl.attribute_type == NOTATION
            end
          end
          dtd._entities&.each_value do |entity|
            next unless entity._entity_type == 3 && entity._notation && !notation?(entity._notation)

            error(537, "NOTATION #{entity._notation} is not declared", entity._notation, node: @doc)
          end
        end
      end

      def root_name?(root)
        name = @internal&._name
        return true if name.nil? || name == root._name || name == qname(root) || (name == "HTML" && root._name == "html")

        error(531, "root and DTD name do not match '#{root._name}' and '#{name}'", root._name, name, node: root)
        false
      end

      # --- elements -------------------------------------------------------------------------------

      def element(node)
        name = node._name
        decl, external = declaration(node)
        type = decl&.element_type
        return error(534, "No declaration for element #{name}", name, node: node) if type.nil? || type == 0

        case type
        when 1
          error(528, "Element #{name} was declared EMPTY this one has content", name, node: node) if node._first
        when 3 then mixed(node, decl)
        when 4
          if external && @doc._standalone == 1 && blank_text?(node)
            error(
              532, "standalone: #{name} declared in the external subset contains white spaces nodes", name, node: node
            )
          end
          content(node, decl)
        end
        required_attributes(node, decl)
      end

      def attributes(node)
        node._attrs&.each { |attr| attribute(node, attr) }
        node._nsdefs&.each { |ns| namespace(node, ns) }
      end

      # IDREFs can refer to elements that come later, so they are checked at the end.
      def references
        @references.each do |node, attr_name, id, type|
          next if @ids.key?(id)

          error(536, "#{type} attribute #{attr_name} references an unknown ID \"#{id}\"", attr_name, id, node: node)
        end
      end

      private

      def error(code, message, str1 = nil, str2 = nil, str3 = nil, node:, level: ERROR, int1: 0)
        url = node&._document&._url
        @report.call(
          Pure.error(
            message, domain: Domain::VALID, code: code, level: level, file: url,
            line: line_of(node), path: node && path_of(node),
            str1: str1, str2: str2, str3: str3, int1: int1
          ),
        )
        nil
      end

      def path_of(node)
        (declaration?(node) || node._type == T_DOCUMENT) ? "/" : node.path
      end

      def line_of(node)
        return 0 if node.nil?

        (declaration?(node) || node._type == T_DOCUMENT) ? -1 : node._line || 0
      end

      def declaration?(node)
        node._type == T_ELEMENT_DECL || node._type == T_ATTRIBUTE_DECL
      end

      def qname(node)
        prefix = node._ns&._prefix
        prefix ? "#{prefix}:#{node._name}" : node._name
      end

      def declaration(node)
        [qname(node), node._name].uniq.each do |name|
          @subsets.each do |dtd|
            decl = dtd._elements&.[](name)
            return [decl, dtd.equal?(@external)] if decl
          end
        end
        nil
      end

      def attribute_declarations(node)
        [qname(node), node._name].uniq.flat_map { |name| @subsets.filter_map { |dtd| dtd._attlists&.[](name) } }
      end

      def notation?(name)
        @subsets.any? { |dtd| dtd._notations&.key?(name) }
      end

      # Yields the nodes that make up an element's content, looking through entity references.
      def each_content(node, &block)
        child = node._first
        while child
          if child._type == T_ENTITY_REF && child._first&._first then each_content(child._first, &block)
          else yield child
          end
          child = child._next
        end
      end

      def blank?(text)
        text.nil? || !text.match?(/[^ \t\r\n]/)
      end

      def blank_text?(node)
        node._each_child { |child| return true if child._type == T_TEXT && blank?(child._content) }
        false
      end

      def mixed(node, decl)
        name = node._name
        if decl.content.type == 1
          each_content(node) do |child|
            next if [T_TEXT, T_CDATA, T_COMMENT, T_PI, T_ENTITY_REF].include?(child._type)

            return error(529, "Element #{name} was declared #PCDATA but contains non text nodes", name, node: node)
          end
          return
        end

        allowed = decl._allowed_children
        node._each_child do |child|
          next if child._type != T_ELEMENT || allowed.key?(qname(child)) || allowed.key?(child._name)

          error(
            515, "Element #{child._name} is not declared in #{name} list of possible children",
            child._name, name, node: node
          )
        end
      end

      def content(node, decl)
        model = ContentModel.for(decl)
        unless model.deterministic?
          unless decl._reported
            decl._reported = true
            text = ContentModel.describe(decl.content)
            error(505, "Content model of #{decl._name} is not deterministic: #{text}", decl._name, text, node: decl)
          end
          return
        end

        state = nil
        valid = true
        each_content(node) do |child|
          case child._type
          when T_ELEMENT
            state = model.advance(state, qname(child))
            valid = false if state.nil?
          when T_TEXT then valid = false unless blank?(child._content)
          when T_CDATA then valid = false
          end
          break unless valid
        end
        return if valid && model.accepts?(state)

        expected = limit(ContentModel.describe(decl.content))
        found = node._first ? found_content(node) : ""
        error(
          504, "Element #{decl._name} content does not follow the DTD, expecting #{expected}, got #{found}",
          decl._name, expected, found, node: node
        )
      end

      def limit(text)
        (text.bytesize > 4950) ? text.byteslice(0, 4950).scrub("") << " ..." : text
      end

      def found_content(node)
        out = +"("
        node._each_child do |child|
          return out << " ..." if out.bytesize > 4950

          case child._type
          when T_ELEMENT then out << qname(child)
          when T_TEXT
            next if blank?(child._content)

            out << "CDATA"
          when T_CDATA, T_ENTITY_REF then out << "CDATA"
          else next
          end
          out << " " if child._next
        end
        out << ")"
      end

      # --- attributes -----------------------------------------------------------------------------

      def required_attributes(node, decl)
        name = node._name
        decls = @subsets.filter_map { |dtd| dtd._attlists&.[](decl._qname) }
        seen = {} if decls.length > 1
        decls.each do |table|
          table.each_value do |attr|
            next if seen && (seen.key?(attr._qname) || (seen[attr._qname] = nil))

            namespace_prefix = if attr._prefix == "xmlns" then attr._name
            elsif attr._prefix.nil? && attr._name == "xmlns" then ""
            end
            if attr._required?
              if namespace_prefix
                next if node._nsdefs&.any? { |ns| (ns._prefix || "") == namespace_prefix }
              elsif (problem = carried(node, attr)) == :found
                next
              end
              if problem
                error(
                  problem[0], "Element #{name} required attribute #{attr._qname} has #{problem[1]} prefix",
                  name, attr._prefix, attr._name, node: node, level: WARNING
                )
              else
                strings = attr._prefix ? [attr._prefix, attr._name] : [attr._name]
                error(518, "Element #{name} does not carry attribute #{attr._qname}", name, *strings, node: node)
              end
            elsif attr._fixed? && namespace_prefix
              ns = node._nsdefs&.find { |n| (n._prefix || "") == namespace_prefix }
              next if ns.nil? || (ns._href || "") == attr._default

              if ns._prefix
                error(
                  508, "Element #{name} namespace name for #{ns._prefix} does not match the DTD",
                  name, ns._prefix, node: node
                )
              else
                error(507, "Element #{name} namespace name for default namespace does not match the DTD", name, node: node)
              end
            end
          end
        end
      end

      def carried(node, decl)
        problem = nil
        node._attrs&.each do |attr|
          next unless attr._name == decl._name
          return :found if decl._prefix.nil?

          ns = attr._ns || node._ns
          return :found if ns && ns._prefix == decl._prefix

          problem = ns ? [506, "different"] : problem || [524, "no"]
        end
        problem
      end

      def attribute(node, attr)
        name = attr._name
        qualified = attr._ns&._prefix ? "#{attr._ns._prefix}:#{name}" : name
        decl = nil
        attribute_declarations(node).each { |table| decl ||= table[qualified] }
        if decl.nil?
          return error(
            533, "No declaration for attribute #{name} of element #{node._name}", name, node._name, node: node
          )
        end

        value = attr._value
        type = decl.attribute_type
        unless syntax?(type, value)
          error(502, "Syntax of value for attribute #{name} of #{node._name} is not valid", name, node._name, node: node)
        end
        if decl._fixed? && value != decl._default
          error(
            500, "Value for attribute #{name} of #{node._name} is different from default \"#{decl._default}\"",
            name, node._name, decl._default, node: node
          )
        end
        identifiers(node, name, type, value)
        enumerated(node, name, decl, value)
        if decl._fixed? && value != decl._default
          error(
            502, "Value for attribute #{name} of #{node._name} must be \"#{decl._default}\"",
            name, node._name, decl._default, node: node
          )
        end
        special_value(name, type, value, @doc)
      end

      def identifiers(node, name, type, value)
        case type
        when ID
          if @ids.key?(value) then error(513, "ID #{value} already defined", value, node: node)
          else @ids[value] = true
          end
        when IDREF then @references << [node, name, value, "IDREF"]
        when IDREFS then value.split(/[ \t\r\n]+/).each { |id| @references << [node, name, id, "IDREFS"] }
        end
      end

      def enumerated(node, name, decl, value, label = name)
        type = decl.attribute_type
        return unless type == NOTATION || type == ENUMERATION

        strings = [value, *((name == label) ? [name] : [name].compact), node._name]
        if type == NOTATION && !notation?(value)
          error(
            537, "Value \"#{value}\" for attribute #{label} of #{node._name} is not a declared Notation",
            *strings, node: node
          )
        end
        return if decl._enumeration.nil? || decl._enumeration.empty? || decl._enumeration.include?(value)

        set = (type == NOTATION) ? "notations" : "set"
        error(
          (type == NOTATION) ? 527 : 502,
          "Value \"#{value}\" for attribute #{label} of #{node._name} is not among the enumerated #{set}",
          *strings, node: node
        )
      end

      def namespace(node, ns)
        prefix = ns._prefix
        label = prefix ? "xmlns:#{prefix}" : "xmlns"
        decl = nil
        attribute_declarations(node).each { |table| decl ||= table[label] }
        strings = [prefix, node._name].compact
        if decl.nil?
          return error(533, "No declaration for attribute #{label} of element #{node._name}", *strings, node: node)
        end

        value = ns._href || ""
        type = decl.attribute_type
        unless syntax?(type, value)
          error(516, "Syntax of value for attribute #{label} of #{node._name} is not valid", *strings, node: node)
        end
        if decl._fixed? && value != decl._default
          error(
            500, "Value for attribute #{label} of #{node._name} is different from default \"#{decl._default}\"",
            *strings, decl._default, node: node
          )
        end
        enumerated(node, prefix, decl, value, label)
        if decl._fixed? && value != decl._default
          error(
            508, "Value for attribute #{label} of #{node._name} must be \"#{decl._default}\"",
            *strings, decl._default, node: node
          )
        end
        special_value(prefix || "xmlns", type, value, @doc)
      end

      def syntax?(type, value)
        self.class.syntax?(type, value)
      end

      # Values that name something declared in the DTD
      def special_value(name, type, value, node)
        case type
        when ENTITY then entity_value(name, "ENTITY", value, node)
        when ENTITIES
          value.split(/[ \t\r\n]+/).each { |part| entity_value(name, "ENTITIES", part, node) }
        when NOTATION
          return if notation?(value)

          error(537, "NOTATION attribute #{name} reference an unknown notation \"#{value}\"", name, value, node: node)
        end
      end

      def entity_value(name, kind, value, node)
        entity = nil
        @subsets.each { |dtd| entity ||= dtd._entities&.[](value) }
        if entity.nil?
          error(535, "#{kind} attribute #{name} reference an unknown entity \"#{value}\"", name, value, node: node)
        elsif entity._entity_type != 3
          error(511, "#{kind} attribute #{name} reference an entity \"#{value}\" of wrong type", name, value, node: node)
        end
      end

      # --- declarations ---------------------------------------------------------------------------

      def element_declaration(decl)
        return unless decl.element_type == 3

        seen = {}
        names = decl._child_names
        names.each_with_index do |name, i|
          following = names[(i + 1)..]
          following.each_with_index do |other, j|
            next unless name == other

            preposition = (i + 1 + j == names.length - 1) ? "of" : "to"
            error(503, "Definition of #{decl._name} has duplicate references #{preposition} #{name}", decl._name, name, node: decl)
          end
          seen[name] = true
        end
      end

      def attribute_declaration(decl)
        name = decl._name
        element = decl._element_name
        default = decl._default
        if default && !syntax?(decl.attribute_type, default)
          error(500, "Syntax of default value for attribute #{name} of #{element} is not valid", name, element, node: decl)
        end
        if decl.attribute_type == ID
          if decl._default_kind != 2 && decl._default_kind != 3
            error(
              512, "ID attribute #{name} of #{element} is not valid must be #IMPLIED or #REQUIRED",
              name, element, node: decl
            )
          end
          count = @internal&._attlists&.[](element)&.count { |_, d| d.attribute_type == ID } || 0
          if count > 1
            error(
              514, "Element #{element} has #{count} ID attribute defined in the internal subset : #{name}",
              element, name, node: decl, int1: count
            )
          end
        end
        return if default.nil? || decl._enumeration.nil? || decl._enumeration.empty? || decl._enumeration.include?(default)

        error(
          502, "Default value \"#{default}\" for attribute #{name} of #{element} is not among the enumerated set",
          default, name, element, node: decl
        )
      end

      def notation_attribute(decl)
        element = nil
        @subsets.each { |dtd| element ||= dtd._elements&.[](decl._element_name) }
        name = decl._name
        if element&.element_type == 1
          error(
            510, "NOTATION attribute #{name} declared for EMPTY element #{decl._element_name}",
            name, decl._element_name, node: nil
          )
        end
      end
    end

    # Validates a document while it is being parsed, so that errors carry the parser's position.
    class ValidatingTreeBuilder < TreeBuilder
      def declaration(decl, dtd)
        validator(dtd.equal?(@doc._int_subset) ? nil : dtd).declaration_added(decl)
      end

      def start_element(entry, namespace, decls, attrs, line, empty)
        first = @current.equal?(@doc)
        super
        @at = @parser.ss.pos - (empty ? 2 : 1)
        start_validation if first && @validation.nil?
        @validation&.attributes(@current)
        @at = nil
      end

      def end_element(entry, namespace)
        @validation&.element(@current)
        super
      end

      def end_document
        super
        @finished = true
        @validation&.references
      end

      private

      def start_validation
        internal = @doc._int_subset
        external = @doc._ext_subset
        if external.nil? && !(internal && (internal._elements || internal._attlists || internal._entities || internal._notations))
          @parser.report(ERROR, 522, "Validation failed: no DTD found !", domain: Domain::DTD, pos: @at)
          @validation = nil
          return
        end

        @validation = validator(external)
        @validation.finish_declarations
        @validation.root_name?(@current)
      end

      def validator(external)
        DTDValidator.new(@doc, @doc._int_subset, external) do |e|
          next @errors << e if @finished

          @parser.report(
            e.level, e.code, Pure.raw_message(e), domain: Domain::VALID, pos: @at || @parser.ss.pos,
            str1: e.str1, str2: e.str2, str3: e.str3, int1: e.int1, path: e.path
          )
        end
      end
    end
  end

  module XML
    class ElementDecl
      attr_accessor :_model, :_reported

      # Names in a mixed content model
      def _child_names
        names = []
        content = @content
        while content
          part = (content.type == 4) ? content._c1 : content
          names << (part._prefix ? "#{part._prefix}:#{part._name}" : part._name) if part.type == 2
          content = (content.type == 4) ? content._c2 : nil
        end
        names
      end

      def _allowed_children
        @_allowed_children ||= _child_names.to_h { |name| [name, true] }
      end
    end
  end
end
