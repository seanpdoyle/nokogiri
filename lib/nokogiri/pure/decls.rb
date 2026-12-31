# frozen_string_literal: true

module Nokogiri
  module XML
    class ElementContent
      class << self
        undef_method :new
        undef_method :allocate

        def _new(type, occur, name = nil, prefix = nil, c1 = nil, c2 = nil)
          content = Class.instance_method(:allocate).bind_call(self)
          content._setup(type, occur, name, prefix, c1, c2)
          content
        end
      end

      PCDATA_TYPE = 1
      ELEMENT_TYPE = 2
      SEQ_TYPE = 3
      OR_TYPE = 4
      private_constant :PCDATA_TYPE, :ELEMENT_TYPE, :SEQ_TYPE, :OR_TYPE

      attr_reader :_c1, :_c2, :_name, :_prefix, :type
      attr_accessor :occur

      def _setup(type, occur, name, prefix, c1, c2)
        @type = type
        @occur = occur
        @_name = name
        @_prefix = prefix
        @_c1 = c1
        @_c2 = c2
      end

      def _own(document)
        @document = document
        @_c1&._own(document)
        @_c2&._own(document)
        self
      end

      def name
        @_name&.dup
      end

      def prefix
        @_prefix&.dup
      end

      private

      def c1
        @_c1
      end

      def c2
        @_c2
      end
    end

    class ElementDecl < Node
      class << self
        def _new(doc, name, prefix, element_type, content)
          decl = allocate
          decl._setup(Pure::T_ELEMENT_DECL, doc)
          decl._declare(name, prefix, element_type, content)
          decl
        end
      end

      attr_reader :element_type, :_prefix

      def _declare(name, prefix, element_type, content)
        @_name = name
        @_prefix = prefix
        @element_type = element_type
        @content = content&._own(@document)
      end

      def _shallow_onto(copy, doc, _level, _parent)
        copy._setup(@_type, doc)
        copy._declare(@_name, @_prefix, @element_type, @content)
        Pure.decorated(copy, doc)
      end

      # The declarations of this element's attributes
      def attribute_nodes
        found = []
        @_parent&._each_child do |decl|
          found << decl if decl._type == Pure::T_ATTRIBUTE_DECL && decl._element_name == _qname
        end
        found
      end

      def _qname
        @_prefix ? "#{@_prefix}:#{@_name}" : @_name
      end

      def content
        @content
      end

      def prefix
        @_prefix&.dup
      end
    end

    class AttributeDecl < Node
      class << self
        def _new(doc, element_name, name, prefix, attribute_type, default_kind, default, enumeration)
          decl = allocate
          decl._setup(Pure::T_ATTRIBUTE_DECL, doc)
          decl._declare(element_name, name, prefix, attribute_type, default_kind, default, enumeration)
          decl
        end
      end

      # default kinds
      NONE = 1
      REQUIRED = 2
      IMPLIED = 3
      FIXED = 4
      private_constant :NONE, :REQUIRED, :IMPLIED, :FIXED

      attr_reader :attribute_type, :_element_name, :_prefix, :_default_kind, :_default, :_enumeration

      def _declare(element_name, name, prefix, attribute_type, default_kind, default, enumeration)
        @_element_name = element_name
        @_name = name
        @_prefix = prefix
        @attribute_type = attribute_type
        @_default_kind = default_kind
        @_default = default
        @_enumeration = enumeration
      end

      def _shallow_onto(copy, doc, _level, _parent)
        copy._setup(@_type, doc)
        copy._declare(@_element_name, @_name, @_prefix, @attribute_type, @_default_kind, @_default, @_enumeration)
        Pure.decorated(copy, doc)
      end

      def _qname
        @_prefix ? "#{@_prefix}:#{@_name}" : @_name
      end

      def _required?
        @_default_kind == REQUIRED
      end

      def _fixed?
        @_default_kind == FIXED
      end

      def default
        @_default&.dup
      end

      def enumeration
        (@_enumeration || []).map(&:dup)
      end
    end

    class EntityDecl < Node
      INTERNAL_GENERAL = 1
      EXTERNAL_GENERAL_PARSED = 2
      EXTERNAL_GENERAL_UNPARSED = 3
      INTERNAL_PARAMETER = 4
      EXTERNAL_PARAMETER = 5
      INTERNAL_PREDEFINED = 6

      class << self
        def _new(doc, name, type, external_id, system_id, content, original = nil)
          decl = allocate
          decl._setup(Pure::T_ENTITY_DECL, doc)
          decl._declare(name, type, external_id, system_id, content, original)
          decl
        end
      end

      attr_reader :_external_id, :_system_id, :_original
      attr_accessor :_referenced, :_entity_type, :_uri, :_notation, :_expanded_size, :_checked, :_parsed

      def _declare(name, type, external_id, system_id, content, original)
        @_name = name
        @_entity_type = type
        @_external_id = external_id
        @_system_id = system_id
        @_content = content
        @_original = original
      end

      # The replacement text of an entity that the document refers to, as nodes.
      def _first
        if @_referenced && @_first.nil? && @_content && !@_content.empty?
          @_referenced = false
          holder = Pure.entity_nodes(self, @document)
          @_first = holder._first
          @_last = holder._last
          child = @_first
          while child
            child._parent = self
            child = child._next
          end
        end
        @_first
      end

      def _last
        _first
        @_last
      end

      def _shallow_onto(copy, doc, _level, _parent)
        copy._setup(@_type, doc)
        copy._declare(@_name, @_entity_type, @_external_id, @_system_id, @_content, @_original)
        copy._uri = @_uri
        copy._notation = @_notation
        Pure.decorated(copy, doc)
      end

      def _parameter?
        @_entity_type == INTERNAL_PARAMETER || @_entity_type == EXTERNAL_PARAMETER
      end

      def _external?
        @_entity_type == EXTERNAL_GENERAL_PARSED || @_entity_type == EXTERNAL_PARAMETER
      end

      def content
        @_content&.dup
      end

      def original_content
        @_original&.dup
      end

      def entity_type
        @_entity_type
      end

      def external_id
        @_external_id&.dup
      end

      def system_id
        @_system_id&.dup
      end
    end

    class DTD < Node
      class << self
        def _new(doc, name, external_id, system_id)
          dtd = allocate
          dtd._setup(Pure::T_DTD, doc)
          dtd._declare(name, external_id, system_id)
          Pure.decorated(dtd, doc)
        end
      end

      attr_reader :_external_id, :_system_id
      # declaration tables; nil until something is declared
      attr_reader :_entities, :_parameter_entities, :_elements, :_attlists, :_notations

      def _declare(name, external_id, system_id)
        @_name = name
        @_external_id = external_id
        @_system_id = system_id
      end

      def _add_notation(name, public_id, system_id)
        table = (@_notations ||= {})
        return if table.key?(name)

        table[name] = [name, public_id, system_id]
      end

      def _add_entity(decl)
        table = decl._parameter? ? (@_parameter_entities ||= {}) : (@_entities ||= {})
        return if table.key?(decl._name)

        table[decl._name] = decl
        _append(decl)
      end

      def _add_element(decl)
        table = (@_elements ||= {})
        return if table.key?(decl._qname)

        table[decl._qname] = decl
        _append(decl)
      end

      # Attribute declarations are indexed by element, because that is how they are looked up.
      def _add_attribute(decl)
        table = ((@_attlists ||= {})[decl._element_name] ||= {})
        return if table.key?(decl._qname)

        table[decl._qname] = decl
        _append(decl)
      end

      def _shallow_onto(copy, doc, _level, _parent)
        copy._setup(@_type, doc)
        copy._declare(@_name, @_external_id, @_system_id)
        @_notations&.each_value { |n| copy._add_notation(*n) }
        _each_child do |child|
          dup = child._copy(doc, 1)
          case child._type
          when Pure::T_ELEMENT_DECL then copy._add_element(dup)
          when Pure::T_ATTRIBUTE_DECL then copy._add_attribute(dup)
          when Pure::T_ENTITY_DECL then copy._add_entity(dup)
          else copy._append(dup)
          end
        end
        Pure.decorated(copy, doc)
      end

      def notations
        @_notations&.to_h { |name, args| [name.dup, Notation.new(*args.map { |a| a&.dup })] }
      end

      def elements
        @_elements&.to_h { |_, decl| [decl._name.dup, decl] }
      end

      def entities
        @_entities&.transform_keys(&:dup)
      end

      def attributes
        result = {}
        @_attlists&.each_value { |table| table.each_value { |decl| result[decl._name.dup] = decl } }
        result
      end

      def validate(document)
        raise TypeError, "wrong argument type #{Pure.describe(document)} (expected xmlDoc)" unless document.is_a?(Document)

        Pure::DTDValidator.new(document, nil, self).validate
      end

      def external_id
        @_external_id&.dup
      end

      def system_id
        @_system_id&.dup
      end
    end
  end

  module Pure
    class << self
      def create_entity(doc, name, type, external_id, system_id, content)
        type = type.nil? ? XML::EntityDecl::INTERNAL_GENERAL : Integer(type)
        name = name && cstr(name).dup
        external_id = external_id && cstr(external_id).dup
        system_id = system_id && cstr(system_id).dup
        content = content && cstr(content).dup
        dtd = doc._int_subset
        problem = if dtd.nil?
          [527, "xmlAddDocEntity: document without internal subset"]
        elsif name.nil?
          [527, "xmlAddEntity: invalid name"]
        elsif (table = [4, 5].include?(type) ? dtd._parameter_entities : dtd._entities) && table.key?(name)
          [527, "xmlAddEntity: #{name} already defined"]
        elsif !(1..5).cover?(type)
          [527, "xmlAddEntity: invalid type"]
        end
        if problem
          raise error(problem[1], domain: 2, code: problem[0], level: ERROR)
        end

        entity = XML::EntityDecl._new(doc, name, type, external_id, system_id, content)
        dtd._add_entity(entity)
        doc._touch
        decorated(entity, doc)
      end
    end
  end
end
