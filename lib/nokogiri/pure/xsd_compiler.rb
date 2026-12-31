# frozen_string_literal: true

module Nokogiri
  module Pure
    # XML Schema Part 1: Structures. Schema components, and the compiler that builds them from schema
    # documents and checks them against the constraints on schemas.
    module XSD
      UNBOUNDED = Float::INFINITY

      # A reference by name to a component of the given kind, resolved once every document is read.
      Reference = Struct.new(:kind, :ns, :name, :node, :target)
      Particle = Struct.new(:node, :min, :max, :term) do
        def emptiable?
          return true if min == 0 || term.nil?

          term.is_a?(ModelGroup) && term.emptiable?
        end
      end
      AttributeUse = Struct.new(:node, :required, :decl, :value, :fixed) do
        def name = decl.name
        def ns = decl.ns
        def type = decl.type

        # [text, fixed?], or nil if there is no value constraint
        def constraint
          return [value, fixed] if value

          [decl.value, decl.fixed] if decl.value
        end
      end
      Prohibition = Struct.new(:node, :ns, :name, :by_reference)
      Notation = Struct.new(:name, :ns, :node)
      Redefinition = Struct.new(:document, :item, :ns, :name, :reference, :target)

      class ModelGroup
        attr_reader :kind, :node, :particles

        def initialize(kind, node, particles = [])
          @kind = kind
          @node = node
          @particles = particles
        end

        def emptiable?
          (@kind == :choice) ? @particles.any?(&:emptiable?) : @particles.all?(&:emptiable?)
        end
      end

      class GroupDefinition
        attr_accessor :name, :ns, :node, :model, :redefined, :marked

        def initialize(name, ns, node)
          @name = name
          @ns = ns
          @node = node
        end
      end

      class AttributeGroup
        attr_accessor :name, :ns, :node, :uses, :wildcard, :redefined, :marked, :expanded, :references

        def initialize(name, ns, node)
          @name = name
          @ns = ns
          @node = node
          @uses = []
        end
      end

      class Wildcard
        SKIP = 1
        LAX = 2
        STRICT = 3

        attr_accessor :node, :any, :namespaces, :except, :process

        def initialize(node)
          @node = node
          @any = false
          @namespaces = nil # an array of allowed namespaces
          @except = nil # a one-element array, holding the only disallowed one
          @process = STRICT
        end

        def self.any(process)
          wildcard = new(nil)
          wildcard.any = true
          wildcard.process = process
          wildcard
        end

        def initialize_copy(other)
          super
          @namespaces = @namespaces.dup
          @except = @except.dup
        end

        def allows?(ns)
          return true if @any
          return @namespaces.include?(ns) if @namespaces && !@namespaces.empty?

          @except && !ns.nil? && @except.first != ns
        end

        def constrain(other)
          @any = other.any
          @namespaces = other.namespaces.dup
          @except = other.except.dup
        end

        def same_constraint?(other)
          return false unless @any == other.any && @namespaces.nil? == other.namespaces.nil? && @except.nil? == other.except.nil?
          return false if @except && @except != other.except

          @namespaces.nil? || (!@namespaces.empty? && (@namespaces - other.namespaces).empty?)
        end

        # false if the result cannot be expressed
        def unite(other)
          if @any || other.any
            constrain(self.class.any(nil))
          elsif @namespaces && other.namespaces
            @namespaces = (other.namespaces - @namespaces).reverse + @namespaces
          elsif @except && other.except
            @except = [nil] if @except != other.except
          else
            list = @namespaces || other.namespaces
            except = (@except || other.except).first
            absent = list.include?(nil)
            if except.nil?
              absent ? constrain(self.class.any(nil)) : exclude(nil)
            elsif list.include?(except)
              absent ? constrain(self.class.any(nil)) : exclude(nil)
            elsif absent
              return false
            else
              exclude(except)
            end
          end
          true
        end

        def intersect(other)
          if @any
            constrain(other)
          elsif other.any
            true
          elsif @namespaces && other.namespaces
            @namespaces &= other.namespaces
          elsif @except && other.except
            return true if @except == other.except
            return false unless @except == [nil] || other.except == [nil]

            @except = other.except.dup if @except == [nil]
          else
            except = @except || other.except
            @namespaces = (@namespaces || other.namespaces) - [nil] - except
            @except = nil
          end
          true
        end

        def subset?(other)
          return true if other.any
          return true if @except && @except == other.except
          return false unless @namespaces
          return !@namespaces.empty? && (@namespaces - other.namespaces).empty? if other.namespaces

          other.except ? !@namespaces.include?(other.except.first) : false
        end

        private

        def exclude(ns)
          @any = false
          @namespaces = nil
          @except = [ns]
        end
      end

      class ComplexType
        attr_accessor :name, :ns, :node, :global, :base, :base_ref, :derivation, :mixed, :abstract, :block, :final,
          :particle, :content, :simple_type, :uses, :wildcard, :facets, :model, :stage, :marked, :invalid, :redefined

        def initialize(name, ns, node)
          @name = name
          @ns = ns
          @node = node
          @block = []
          @final = []
          @uses = []
          @facets = []
          @content = :unknown
          @stage = 0
        end

        def simple? = false
        def complex? = true
        def builtin = nil
        def extension? = @derivation == :extension
        def restriction? = @derivation == :restriction

        def uses_by_name
          @uses_by_name ||= @uses.to_h { |use| [[use.ns, use.name], use] }
        end
      end

      class SimpleType
        attr_accessor :redefined
      end

      ANY_TYPE = begin
        type = ComplexType.new("anyType", NAMESPACE, nil)
        type.base = type
        type.global = true
        type.mixed = true
        type.content = :mixed
        type.derivation = :restriction
        any = Particle.new(nil, 0, UNBOUNDED, Wildcard.any(Wildcard::LAX))
        type.particle = Particle.new(nil, 1, 1, ModelGroup.new(:sequence, nil, [any]))
        type.wildcard = Wildcard.any(Wildcard::LAX)
        type.stage = 2
        type.uses_by_name
        Ractor.make_shareable(type)
      end

      ElementDeclaration = Struct.new(
        :name, :ns, :node, :global, :type, :type_ref, :head, :head_ref, :value, :fixed, :nillable, :abstract, :block,
        :final, :constraints, :substitutes, :checked, :resolved, :marked
      ) do
        def inspect = "#<ElementDeclaration #{name}>"
        def eql?(other) = equal?(other)
        def hash = object_id
      end
      AttributeDeclaration = Struct.new(:name, :ns, :node, :global, :type, :type_ref, :value, :fixed, :resolved)
      IdentityConstraint = Struct.new(:kind, :name, :ns, :node, :selector, :fields, :refer) do
        def eql?(other) = equal?(other)
        def hash = object_id
      end

      # Everything a validator needs. Components are found by [kind, namespace, name].
      class Definitions
        attr_reader :components

        def initialize
          @components = {}
        end

        def type(ns, name)
          (@components[[:type, ns, name]] unless ns == NAMESPACE) || builtin(ns, name)
        end

        def element(ns, name) = @components[[:element, ns, name]]
        def attribute(ns, name) = @components[[:attribute, ns, name]]
        def notation(ns, name) = @components[[:notation, ns, name]]

        private

        def builtin(ns, name)
          return unless ns == NAMESPACE

          (name == "anyType") ? ANY_TYPE : BUILTINS[name]
        end
      end

      class Compiler
        include Messages
        include SimpleTypeChecker

        CONTENT = {
          "annotation" => "(annotation?)",
          :all => "(annotation?, (annotation?, element*)",
          :group => "(annotation?, (element | group | choice | sequence | any)*)",
        }.freeze
        FACETS = ["minInclusive", "minExclusive", "maxInclusive", "maxExclusive", "totalDigits", "fractionDigits", "pattern",
          "enumeration", "whiteSpace", "length", "maxLength", "minLength",].freeze
        SIMPLE_RESTRICTION = "simpleType?, (minExclusive | minInclusive | maxExclusive | maxInclusive | totalDigits | " \
          "fractionDigits | length | minLength | maxLength | enumeration | whiteSpace | pattern)*"
        MODEL_GROUPS = { "all" => :all, "choice" => :choice, "sequence" => :sequence }.freeze

        # One schema document
        class Document
          attr_accessor :location, :doc, :root, :namespace, :own_namespace, :imported, :parsed, :globals, :relations,
            :qualified_elements, :qualified_attributes, :final, :block, :ids, :added

          def initialize(location, doc)
            @location = location
            @doc = doc
            @globals = []
            @relations = [] # [kind, namespace, document]
            @final = []
            @block = []
            @ids = {}
          end
        end

        attr_reader :errors, :definitions

        def initialize(options)
          @options = options
          @errors = []
          @failures = 0
          @definitions = Definitions.new
          @documents = []
          @pending = []
          @redefinitions = []
          @shared = {} # document => redefinition under way
        end

        # nil if the schema is not valid
        def compile(doc)
          catch(:stop) do
            main = register(doc, doc._url || "in_memory_buffer", nil, :main)
            if main
              parse_document(main)
              fix(main) if @failures == 0
            end
          end
          @definitions if @failures == 0
        end

        private

        #### errors

        def error(code, node, message, level = ERROR)
          @failures += 1 if level == ERROR
          element = node
          element = element._parent while element && element._type != T_ELEMENT
          @errors << Pure.error(
            message, domain: Domain::SCHEMASP, code: code, level: level,
            file: node&.document&._url, line: element ? element.line : 0, path: node && Pure.node_path(node)
          )
        end

        def node_name(node) = qname(node._ns&._href, node._name)

        def prefix(node)
          return "" if node.nil?
          return "Element '#{node_name(node._parent)}', attribute '#{node_name(node)}': " if node._type == T_ATTRIBUTE

          (node._type == T_ELEMENT) ? "Element '#{node_name(node)}': " : ""
        end

        def owner(node)
          prefix(node).delete_suffix(": ")
        end

        def node_error(code, node, message) = error(code, node, "#{prefix(node)}#{message}.")

        def item_error(code, item, message, node = item.is_a?(Facet) ? nil : item.node)
          error(code, node, "#{report(item)}: #{message}.")
        end

        def warning(code, node, message)
          error(code, node, "#{prefix(node)}#{message}.", WARNING)
        end

        # How a message introduces the component that it is about
        def report(item)
          case item
          when SimpleType, ComplexType
            return "#{(item.variety == :absent) ? "simple" : item.variety} type 'xs:#{item.name}'" if item.builtin

            kind = item.complex? ? "complex type" : "#{item.variety || "simple"} type"
            item.global ? "#{kind} '#{item.name}'" : "local #{kind}"
          when AttributeUse
            return "attribute use (unknown)" if item.decl.is_a?(Reference)

            "attribute use '#{qname(item.ns, item.name)}'"
          when AttributeDeclaration then "attribute decl. '#{qname(item.ns, item.name)}'"
          when ElementDeclaration then "element decl. '#{qname(item.ns, item.name)}'"
          when GroupDefinition then "model group def. '#{qname(item.ns, item.name)}'"
          when IdentityConstraint then "#{(item.kind == :keyref) ? "keyRef" : item.kind} '#{item.name}'"
          when Facet then "facet '#{item.type}'"
          when Wildcard then "#{{ 1 => "skip", 2 => "lax", 3 => "strict" }[item.process]} wildcard"
          else designation(item)
          end
        end

        KINDS = {
          type: "type definition",
          simple_type: "simple type definition",
          element: "element declaration",
          attribute: "attribute declaration",
          attribute_group: "attribute group definition",
          group: "model group definition",
          key: "key identity-constraint",
        }.freeze

        def kind_name(item)
          case item
          when SimpleType then "simple type definition"
          when ComplexType then "complex type definition"
          when ElementDeclaration then "element declaration"
          when AttributeUse
            return "attribute use (unknown)" if item.decl.is_a?(Reference)

            "attribute use"
          when AttributeDeclaration then "attribute declaration"
          when GroupDefinition then "model group definition"
          when AttributeGroup then "attribute group definition"
          when Notation then "notation declaration"
          when IdentityConstraint then "#{item.kind} identity-constraint"
          when ModelGroup then "model group (#{item.kind})"
          end
        end

        def component_name(item)
          (item.ns.nil? && item.name.nil?) ? "(NULL)" : qname(item.ns, item.name || "(NULL)")
        end

        def designation(item) = "#{kind_name(item)} '#{component_name(item)}'"

        def illegal_attribute(attr)
          error(3035, attr, "#{prefix(attr._parent)}The attribute '#{node_name(attr)}' is not allowed.")
        end

        def missing_attribute(node, name)
          error(3036, node, "#{owner(node)}: The attribute '#{name}' is required but missing.")
        end

        def exclusive_attributes(code, attr, first, second, owner = nil)
          error(code, attr, "#{owner ? report(owner) : self.owner(attr._parent)}: The attributes '#{first}' and '#{second}' are mutually exclusive.")
        end

        def attribute_error(code, attr, message)
          error(code, attr, "#{owner(attr._parent)}, attribute '#{attr._name}': #{message}.")
        end

        def content_error(node, child, expected = nil, code: 3033, message: nil)
          message ||= "The content is not valid. Expected is #{expected}"
          error(code, child || node, "#{owner(node)}: #{message}.")
        end

        def expected_error(attr, expected, code = 3037)
          error(code, attr, "#{prefix(attr)}The value '#{attr._value}' is not valid. Expected is '#{expected}'.")
        end

        def unresolved(ref, attribute, owner: nil, node: ref.node, kind: nil)
          text = owner ? report(owner) : self.owner(node)
          error(
            3004, node, "#{text}, attribute '#{attribute}': The QName value '#{qname(ref.ns, ref.name)}' does not resolve to a(n) " \
              "#{kind || KINDS.fetch(ref.kind)}."
          )
        end

        #### what SimpleTypeChecker needs

        def lookup_namespace(prefix, node)
          return if node.nil?

          node = node._parent if node._type == T_ATTRIBUTE
          href = node._find_ns(prefix)&._href
          href unless href == ""
        end

        def notation?(uri, name)
          !@definitions.notation(uri, name).nil?
        end

        def entity?(_name) = false
        def claim_id(_value, _node) = true

        def qname_error(text, node)
          error(1824, node, "#{prefix(node)}The QName value '#{text}' has no corresponding namespace declaration in scope.")
        end

        def simple_type_error(code, value, type, node)
          error(code, node, "#{prefix(node)}'#{value}' is not a valid value of #{describe_type(type)}.")
        end

        def facet_error(code, value, length, type, facet, node)
          error(code, node, prefix(node) + facet_text(code, value, length, type, facet, node && node._type == T_ATTRIBUTE))
        end

        #### reading schema documents

        def schema_element?(node, name)
          node && node._type == T_ELEMENT && node._name == name && node._ns&._href == NAMESPACE
        end

        def children(node)
          list = []
          node._each_child do |child|
            case child._type
            when T_ELEMENT, T_CDATA then list << child
            when T_TEXT then list << child unless child._content.match?(/\A[ \t\n\r]*\z/) && !preserved?(child)
            end
          end
          list
        end

        def preserved?(node)
          while (node = node._parent) && node._type == T_ELEMENT
            attr = node._attrs&.find { |a| a._name == "space" && a._ns&._href == XML_NS }
            return attr._value == "preserve" if attr && ["preserve", "default"].include?(attr._value)
          end
          false
        end

        def attribute(node, name)
          node._attrs&.find { |attr| attr._name == name && attr._ns.nil? }
        end

        def value(node, name) = attribute(node, name)&._value

        def allow_attributes(node, *names)
          node._attrs&.each do |attr|
            if attr._ns.nil? ? !names.include?(attr._name) : attr._ns._href == NAMESPACE
              illegal_attribute(attr)
            end
          end
        end

        def shift_annotation(kids)
          annotation(kids.shift) if schema_element?(kids.first, "annotation")
        end

        def annotation(node)
          allow_attributes(node, "id")
          check_id(node)
          barked = false
          children(node).each do |child|
            if schema_element?(child, "appinfo")
              allow_attributes(child, "source")
              check_builtin(attribute(child, "source"), "anyURI")
            elsif schema_element?(child, "documentation")
              child._attrs&.each do |attr|
                href = attr._ns&._href
                illegal_attribute(attr) if href ? href == NAMESPACE || (attr._name == "lang" && href != XML_NS) : attr._name != "source"
              end
              check_builtin(attribute(child, "source"), "anyURI")
              check_builtin(child._attrs&.find { |attr| attr._name == "lang" && attr._ns&._href == XML_NS }, "language")
            else
              content_error(node, child, "(appinfo | documentation)*") unless barked
              barked = true
            end
          end
        end

        def check_builtin(attr, type)
          return true if attr.nil?

          type = BUILTINS[type]
          return true unless FAIL.equal?(Lexical.parse(type.builtin, type.normalize(attr._value)))

          simple_type_error(1824, attr._value, type, attr)
          false
        end

        def check_id(node)
          attr = attribute(node, "id") or return
          text = BUILTINS["ID"].normalize(attr._value)
          if !text.match?(Lexical::NCNAME)
            error(3037, attr, "#{prefix(attr)}The value '#{attr._value}' of simple type 'xs:ID' is not a valid 'xs:NCName'.")
          elsif !(@document.ids[text] ||= attr).equal?(attr)
            error(3037, attr, "#{prefix(attr)}Duplicate value '#{text}' of simple type 'xs:ID'.")
          end
        end

        # The name attribute as an NCName, or nil after reporting what is wrong with it
        def declared_name(node)
          attr = attribute(node, "name")
          if attr.nil?
            missing_attribute(node, "name")
            return
          end
          BUILTINS["NCName"].normalize(attr._value) if check_builtin(attr, "NCName")
        end

        # A Reference, or nil after reporting what is wrong with the value
        def reference(kind, attr, node, text = attr._value)
          collapsed = BUILTINS["QName"].normalize(text)
          match = Lexical::QNAME.match(collapsed)
          if match.nil?
            simple_type_error(3037, text, BUILTINS["QName"], attr)
            return
          end
          ns = attr._parent._find_ns(match[1])&._href
          ns = nil if ns == ""
          if match[1].nil?
            ns ||= @document.namespace if @converting
          elsif ns.nil?
            error(3037, attr, "#{prefix(attr)}The value '#{text}' of simple type 'xs:QName' has no corresponding namespace declaration in scope.")
            return
          end
          Reference.new(kind, ns, match[2], node)
        end

        def attribute_reference(kind, node, name)
          attr = attribute(node, name)
          attr && reference(kind, attr, node)
        end

        # Is the namespace this schema's own, or one that it imports?
        def visible?(ref, attr)
          ns = ref&.ns
          return true if ns == @document.namespace || ns == NAMESPACE
          return true if @document.relations.any? { |kind, namespace| kind == :import && namespace == ns }

          where = ns ? "the namespace '#{ns}'" : "no namespace"
          node_error(3004, attr, "References from this schema to components in #{where} are not allowed, since not indicated by an import statement")
          false
        end

        def occurs(node, name, max: UNBOUNDED, min: 0, expected: "xs:nonNegativeInteger")
          attr = attribute(node, name) or return 1
          text = attr._value
          return UNBOUNDED if name == "maxOccurs" && text == "unbounded" && max == UNBOUNDED

          if (digits = text[/\A[ \t\n\r]*(\d+)[ \t\n\r]*\z/, 1])
            number = digits.to_i
            return number if number.between?(min, max)
          end
          expected_error(attr, expected)
          1
        end

        def occurrences(node)
          range = [occurs(node, "minOccurs"), occurs(node, "maxOccurs", expected: "(xs:nonNegativeInteger | unbounded)")]
          check_range(node, *range)
          range
        end

        def check_range(node, min, max)
          return if max == 0 && min == 0

          if max < 1
            attribute_error(3044, attribute(node, "maxOccurs"), "The value must be greater than or equal to 1")
          elsif min > max
            attribute_error(3043, attribute(node, "minOccurs") || attribute(node, "maxOccurs"), "The value must not be greater than the value of 'maxOccurs'")
          end
        end

        def boolean(node, name)
          attr = attribute(node, name) or return false
          case attr._value
          when "true", "1" then true
          when "false", "0" then false
          else
            simple_type_error(1714, attr._value, BUILTINS["boolean"], attr)
            false
          end
        end

        # A set of derivation methods, or the default if the attribute is missing or wrong
        def derivation_set(attr, default, allowed, expected)
          return default & allowed if attr.nil?

          text = attr._value
          return allowed if text == "#all"

          list = text.split.map(&:to_sym)
          return list if (list - allowed).empty?

          expected_error(attr, expected)
          default & allowed
        end

        #### finding documents

        def resolve_location(location, node)
          base = XInclude.base_uri(node) || node.document._url
          URIs.join(location, base) || location
        end

        def find_document(location)
          @documents.find { |document| document.location == location }
        end

        # Returns the document at +location+. Returns nil if it could not be found, and false after an
        # error that ends the enclosing declaration.
        def load(kind, location, node, namespace = nil)
          code = { import: 3082, include: 3050, redefine: 3081 }.fetch(kind)
          known = location && find_document(location)
          if known && known.equal?(@document)
            node_error(code, node, "The schema must not import/include/redefine itself")
            return known
          end
          relation = [kind, namespace, nil]
          @document.relations << relation
          return if location.nil?

          if kind == :import
            if known
              relation[2] = known
              return known
            end
            known = @documents.find { |document| document.imported && document.own_namespace == namespace }
            if known
              relation[2] = known
              warning(
                3083, node, "Skipping import of schema located at '#{location}' for the namespace '#{namespace || "(null)"}', since this namespace " \
                  "was already imported with the schema located at '#{known.location}'"
              )
              return known
            end
          elsif known
            if known.own_namespace.nil? && known.namespace != @document.namespace
              # a schema with no target namespace takes on that of each schema that includes it
              known = @documents.find do |document|
                document.location == location && document.own_namespace.nil? && document.namespace == @document.namespace
              end
            end
            return relation[2] = known if known
          end

          doc = read(location, node) or return doc
          relation[2] = register(doc, location, node, kind)
        end

        def read(location, node)
          bytes, code, message = ExternalLoader.fetch(location, @options)
          if bytes.nil?
            @errors << Pure.error(message, domain: Domain::IO, code: code, level: WARNING)
            return
          end
          doc = TreeBuilder.parse_document(XML::Document, bytes, location, nil, ParseFlags::NOENT | ParseFlags::RECOVER)
          @errors.concat(doc.errors)
          return doc if doc.errors.none? { |e| e.level == FATAL }

          node_error(3067, node, "Failed to parse the XML resource '#{location}'")
          false
        end

        def register(doc, location, node, kind)
          root = doc.root
          if root.nil?
            node_error(1759, node, "The document '#{location}' has no document element")
            return false
          end
          unless schema_element?(root, "schema")
            node_error(1772, node, "The XML document '#{location}' is not a schema document")
            return false
          end
          document = Document.new(location, doc)
          document.root = root
          document.namespace = document.own_namespace = value(root, "targetNamespace")
          document.imported = kind == :main || kind == :import
          @documents << document
          document
        end

        def parse_document(document)
          outer = [@document, @type, @redefinition, @redefining]
          @document = document
          @type = @redefinition = @redefining = nil
          document.parsed = true
          failures = @failures
          schema_attributes(document.root)
          kids = children(document.root)
          return if @failures != failures || kids.empty?

          composition(kids) && declarations(document.root, kids)
        ensure
          @document, @type, @redefinition, @redefining = outer
        end

        def schema_attributes(root)
          check_id(root)
          return unless check_builtin(attribute(root, "targetNamespace"), "anyURI")

          @document.qualified_elements = form(attribute(root, "elementFormDefault"), 1705)
          @document.qualified_attributes = form(attribute(root, "attributeFormDefault"), 1701)
          @document.final = derivation_set(
            attribute(root, "finalDefault"), [], [:extension, :restriction, :list, :union],
            "(#all | List of (extension | restriction | list | union))"
          )
          @document.block = derivation_set(
            attribute(root, "blockDefault"), [], [:extension, :restriction, :substitution],
            "(#all | List of (extension | restriction | substitution))"
          )
        end

        def form(attr, code = 3037)
          return false if attr.nil?
          return true if attr._value == "qualified"

          expected_error(attr, "(qualified | unqualified)", code) unless attr._value == "unqualified"
          false
        end

        # The part of a schema that names other schemas. False if there was an error.
        def composition(kids)
          while (child = kids.first)
            failures = @failures
            if schema_element?(child, "annotation") then annotation(child)
            elsif schema_element?(child, "import") then import(child)
            elsif schema_element?(child, "include") then include_schema(child, :include)
            elsif schema_element?(child, "redefine") then include_schema(child, :redefine)
            else return true
            end
            kids.shift
            return false if @failures != failures && !schema_element?(child, "annotation")
          end
          true
        end

        def declarations(root, kids)
          kids.each do |child|
            if schema_element?(child, "complexType") then complex_type(child, global: true)
            elsif schema_element?(child, "simpleType") then simple_type(child, global: true)
            elsif schema_element?(child, "element") then global_element(child)
            elsif schema_element?(child, "attribute") then global_attribute(child)
            elsif schema_element?(child, "attributeGroup") then attribute_group(child)
            elsif schema_element?(child, "group") then group_definition(child)
            elsif schema_element?(child, "notation") then notation(child)
            elsif schema_element?(child, "annotation") && !child.equal?(kids.first) then annotation(child)
            else
              content_error(
                root, child, "((include | import | redefine | annotation)*, (((simpleType | complexType | group | attributeGroup) " \
                  "| element | attribute | notation), annotation*)*)"
              )
            end
          end
        end

        def import(node)
          allow_attributes(node, "id", "namespace", "schemaLocation")
          ["namespace", "schemaLocation"].each do |name|
            attr = attribute(node, name)
            next if check_builtin(attr, "anyURI")

            error(3037, node, "#{prefix(node)}The character content is not a valid value of the atomic type 'xs:anyURI'.")
            return
          end
          namespace = value(node, "namespace")
          kids = children(node)
          kids.shift if schema_element?(kids.first, "annotation")
          content_error(node, kids.first, "(annotation?)") if kids.first

          own = @document.own_namespace
          if namespace && namespace == own
            error(3064, node, "#{owner(node)}: The value of the attribute 'namespace' must not match the target namespace '#{own}' of the importing schema.")
            return
          elsif namespace.nil? && own.nil?
            error(3065, node, "#{owner(node)}: The attribute 'namespace' must be existent if the importing schema has no target namespace.")
            return
          end
          location = value(node, "schemaLocation")
          location &&= resolve_location(location, node)
          document = load(:import, location, node, namespace)
          return if document == false

          if document.nil?
            warning(3084, node, "Failed to locate a schema at location '#{location}'. Skipping the import") if location
          elsif !document.parsed
            parse_document(document)
          end
        end

        def include_schema(node, kind)
          allow_attributes(node, "id", "schemaLocation")
          check_id(node)
          attr = attribute(node, "schemaLocation")
          return missing_attribute(node, "schemaLocation") if attr.nil?
          return unless check_builtin(attr, "anyURI")

          code = (kind == :include) ? 3050 : 3081
          location = resolve_location(attr._value, node)
          if location == @document.location
            error(code, node, "#{owner(node)}: The schema document '#{location}' cannot #{kind} itself..")
            return
          end
          document = load(kind, location, node)
          return if document == false

          if document.nil?
            node_error(code, node, "Failed to load the document '#{location}' for #{(kind == :include) ? "inclusion" : "redefinition"}")
            return
          end
          chameleon = false
          if document.own_namespace
            if @document.namespace.nil?
              return node_error(
                3050, node, "The target namespace of the included/redefined schema '#{location}' has to be absent, since the " \
                  "including/redefining schema has no target namespace"
              )
            elsif document.own_namespace != @document.namespace
              return error(
                3050, node, "#{owner(node)}: The target namespace '#{document.own_namespace}' of the included/redefined schema " \
                  "'#{location}' differs from '#{@document.namespace}' of the including/redefining schema."
              )
            end
          elsif @document.namespace
            chameleon = true
            document.namespace = @document.namespace
          end
          unless document.parsed
            converting = @converting
            @converting ||= chameleon
            parse_document(document)
            @converting = converting
          end

          kids = children(node)
          if kind == :redefine
            @redefining = document
            while (child = kids.first)
              if schema_element?(child, "annotation") then nil
              elsif schema_element?(child, "simpleType") then simple_type(child, global: true)
              elsif schema_element?(child, "complexType") then complex_type(child, global: true)
              elsif schema_element?(child, "group") then group_definition(child)
              elsif schema_element?(child, "attributeGroup") then attribute_group(child)
              else break
              end
              kids.shift
            end
            @redefining = @redefinition = nil
            content_error(node, kids.first, "(annotation | (simpleType | complexType | group | attributeGroup))*") if kids.first
          else
            kids.shift if schema_element?(kids.first, "annotation")
            content_error(node, kids.first, "(annotation?)") if kids.first
          end
        end

        def add_global(item)
          @document.globals << item
          return unless @redefining && !item.is_a?(IdentityConstraint)

          @redefinition = Redefinition.new(@redefining, item, item.ns, item.name)
          @redefinitions << @redefinition
        end

        #### types

        def simple_type(node, global: false)
          if global
            name = declared_name(node) or return
            if @document.namespace == NAMESPACE
              return node_error(3081, node, "Redefinition of built-in simple types is not supported") if @redefining
              return BUILTINS[name] if BUILTINS[name]
            end
          end
          type = SimpleType.new(name, @document.namespace, node)
          type.global = global
          add_global(type) if global
          @pending << type
          allow_attributes(node, *(global ? ["id", "name", "final"] : ["id"]))
          if global
            type.final = derivation_set(
              attribute(node, "final"), @document.final, [:restriction, :list, :union], "(#all | List of (list | union | restriction)"
            )
          end
          check_id(node)

          outer = @type
          @type = type
          kids = children(node)
          shift_annotation(kids)
          expected = "(annotation?, (restriction | list | union))"
          child = kids.first
          if child.nil?
            content_error(node, nil, expected, code: 3034)
          elsif schema_element?(child, "restriction") then restriction(kids.shift, :simple)
          elsif schema_element?(child, "list") then list(kids.shift)
          elsif schema_element?(child, "union") then union(kids.shift)
          end
          content_error(node, kids.first, expected) if kids.first
          if global && @redefining && !schema_element?(child, "restriction")
            error(3081, node, "#{owner(node)}: This is a redefinition, thus the <simpleType> must have a <restriction> child.")
          end
          @type = outer
          type
        end

        def list(node)
          type = @type
          type.variety = :list
          type.base = BUILTINS["anySimpleType"]
          allow_attributes(node, "id", "itemType")
          check_id(node)
          type.item_ref = attribute_reference(:simple_type, node, "itemType")
          visible?(type.item_ref, attribute(node, "itemType")) if type.item_ref
          kids = children(node)
          shift_annotation(kids)
          either = "Either the attribute 'itemType' or the <simpleType> child must be present"
          if schema_element?(kids.first, "simpleType")
            if type.item_ref
              content_error(node, kids.first, code: 3000, message: "The attribute 'itemType' and the <simpleType> child are mutually exclusive")
            else
              type.item = simple_type(kids.first)
            end
            kids.shift
          elsif type.item_ref.nil?
            error(3000, node, "#{owner(node)}: #{either}.")
          end
          content_error(node, kids.first, "(annotation?, simpleType?)") if kids.first
          error(3000, node, "#{owner(node)}: #{either}.") if type.item_ref.nil? && type.item.nil? && attribute(node, "itemType").nil?
        end

        def union(node)
          type = @type
          type.variety = :union
          type.base = BUILTINS["anySimpleType"]
          allow_attributes(node, "id", "memberTypes")
          check_id(node)
          attr = attribute(node, "memberTypes")
          type.member_refs = attr ? attr._value.split(/[ \t\n\r]+/).reject(&:empty?).filter_map { |name| reference(:simple_type, attr, node, name) } : []
          type.member_refs.each { |ref| visible?(ref, attr) }
          kids = children(node)
          shift_annotation(kids)
          type.members = []
          while schema_element?(kids.first, "simpleType")
            member = simple_type(kids.shift)
            type.members << member if member
          end
          content_error(node, kids.first, "(annotation?, simpleType*)") if kids.first
          return if attr || !type.members.empty?

          error(3007, node, "#{owner(node)}: Either the attribute 'memberTypes' or at least one <simpleType> child must be present.")
        end

        def restriction(node, parent)
          type = @type
          type.is_a?(SimpleType) ? type.restriction = true : type.derivation = :restriction
          allow_attributes(node, "id", "base")
          check_id(node)
          attr = attribute(node, "base")
          type.base_ref = attr && reference(:simple_type, attr, node)
          if attr.nil?
            missing_attribute(node, "base") if type.complex? || (@redefining && type.global)
          elsif type.base_ref
            if !visible?(type.base_ref, attr) then nil
            elsif @redefining && type.global && (type.base_ref.name != type.name || type.base_ref.ns != type.ns)
              error(
                3081, node, "#{owner(node)}: This is a redefinition, but the QName value '#{qname(type.base_ref.ns, type.base_ref.name)}' of the " \
                  "'base' attribute does not match the type's designation '#{component_name(type)}'."
              )
              type.base_ref = nil
            end
          end
          kids = children(node)
          shift_annotation(kids)
          case parent
          when :simple
            if schema_element?(kids.first, "simpleType")
              if attr
                content_error(node, kids.first, code: 3005, message: "The attribute 'base' and the <simpleType> child are mutually exclusive")
              else
                type.base = simple_type(kids.first)
              end
              kids.shift
            elsif attr.nil?
              content_error(node, kids.first, code: 3005, message: "Either the attribute 'base' or a <simpleType> child must be present")
            end
          when :complex_content then content_particle(type, kids)
          when :simple_content
            if schema_element?(kids.first, "simpleType")
              type.simple_type = simple_type(kids.shift) or return
            end
          end
          unless parent == :complex_content
            while FACETS.any? { |name| schema_element?(kids.first, name) }
              facet = facet(kids.shift)
              type.facets << facet if facet
            end
            type.facet_set = type.facets.dup if type.simple?
          end
          attribute_uses(type, kids, :restriction) if type.complex?
          return if kids.empty?

          content_error(
            node, kids.first, case parent
                              when :complex_content
                                "annotation?, (group | all | choice | sequence)?, ((attribute | attributeGroup)*, anyAttribute?))"
                              when :simple_content
                                "(annotation?, (#{SIMPLE_RESTRICTION})?, ((attribute | attributeGroup)*, anyAttribute?))"
                              else "(annotation?, (#{SIMPLE_RESTRICTION}))"
                              end
          )
        end

        def extension(node, parent)
          type = @type
          type.derivation = :extension
          allow_attributes(node, "id", "base")
          check_id(node)
          attr = attribute(node, "base")
          type.base_ref = attr && reference(:simple_type, attr, node)
          missing_attribute(node, "base") if attr.nil?
          visible?(type.base_ref, attr) if type.base_ref
          kids = children(node)
          shift_annotation(kids)
          content_particle(type, kids) if parent == :complex_content
          attribute_uses(type, kids, :extension)
          return if kids.empty?

          content_error(
            node, kids.first, (parent == :complex_content) ? "(annotation?, ((group | all | choice | sequence)?, ((attribute | attributeGroup)*, anyAttribute?)))" : "(annotation?, ((attribute | attributeGroup)*, anyAttribute?))"
          )
        end

        def facet(node)
          name = node._name
          text = value(node, "value")
          if text.nil?
            error(1708, node, "Facet #{name} has no value")
            return
          end
          check_id(node)
          fixed = value(node, "fixed") == "true" unless ["pattern", "enumeration"].include?(name)
          kids = children(node)
          shift_annotation(kids)
          error(1740, kids.first, "Facet #{name} has unexpected child content") if kids.first
          Facet.new(name, text, node, fixed)
        end

        def complex_type(node, global: false)
          if global
            name = declared_name(node) or return
          end
          type = ComplexType.new(name, @document.namespace, node)
          type.global = global
          add_global(type) if global
          @pending << type
          allow_attributes(node, "id", "mixed", *(global ? ["name", "abstract", "final", "block"] : []))
          check_id(node)
          type.mixed = boolean(node, "mixed")
          expected = "(#all | List of (extension | restriction))"
          type.final = derivation_set(attribute(node, "final"), @document.final, [:extension, :restriction], expected) if global || attribute(node, "final").nil?
          type.block = derivation_set(attribute(node, "block"), @document.block, [:extension, :restriction], "#{expected} ") if global || attribute(node, "block").nil?
          type.abstract = global && boolean(node, "abstract")

          outer = @type
          @type = type
          kids = children(node)
          shift_annotation(kids)
          derived = false
          if schema_element?(kids.first, "simpleContent")
            type.mixed = false
            type.content = :simple
            derived = derived_content(kids.shift, :simple_content)
          elsif schema_element?(kids.first, "complexContent")
            type.content = :empty
            derived = derived_content(kids.shift, :complex_content)
          else
            type.base = ANY_TYPE
            type.derivation = :restriction
            content_particle(type, kids)
            attribute_uses(type, kids, :restriction)
          end
          if kids.first
            content_error(
              node, kids.first, "(annotation?, (simpleContent | complexContent | ((group | all | choice | sequence)?, ((attribute | " \
                "attributeGroup)*, anyAttribute?))))"
            )
          end
          if global && @redefining && !derived
            error(
              3081, node, "#{owner(node)}: This is a redefinition, thus the <complexType> must have a <restriction> or <extension> grand-child."
            )
          end
          @type = outer
          type
        end

        def derived_content(node, kind)
          (kind == :complex_content) ? allow_attributes(node, "id", "mixed") : allow_attributes(node, "id")
          check_id(node)
          @type.mixed = true if kind == :complex_content && boolean(node, "mixed")
          kids = children(node)
          shift_annotation(kids)
          expected = "(annotation?, (restriction | extension))"
          content_error(node, nil, expected, code: 3034) if kids.empty?
          derived = true
          if schema_element?(kids.first, "restriction") then restriction(kids.shift, kind)
          elsif schema_element?(kids.first, "extension") then extension(kids.shift, kind)
          else derived = false
          end
          content_error(node, kids.first, expected) if kids.first
          derived
        end

        #### content

        def content_particle(type, kids)
          child = kids.first or return
          MODEL_GROUPS.each do |name, kind|
            next unless schema_element?(child, name)

            type.particle = model_group(kids.shift, kind)
            return
          end
          type.particle = group_reference(kids.shift) if schema_element?(child, "group")
        end

        def model_group(node, kind, particle: true)
          group = ModelGroup.new(kind, node)
          @pending << group
          if particle
            if kind == :all
              min = occurs(node, "minOccurs", max: 1, expected: "(0 | 1)")
              max = occurs(node, "maxOccurs", min: 1, max: 1, expected: "1")
              check_range(node, min, max)
            else
              min, max = occurrences(node)
            end
            allow_attributes(node, "id", "minOccurs", "maxOccurs")
          else
            allow_attributes(node, "id")
          end
          check_id(node)
          kids = children(node)
          shift_annotation(kids)
          if kind == :all
            all_members(group, kids)
          else
            while (child = kids.first)
              part = if schema_element?(child, "element") then local_element(child)
              elsif schema_element?(child, "group") then group_member(child)
              elsif schema_element?(child, "any") then any(child)
              elsif schema_element?(child, "choice") then model_group(child, :choice)
              elsif schema_element?(child, "sequence") then model_group(child, :sequence)
              else break
              end
              group.particles << part if part
              kids.shift
            end
          end
          content_error(node, kids.first, CONTENT[(kind == :all) ? :all : :group]) if kids.first
          return group unless particle

          Particle.new(node, min, max, group) unless max == 0 && min == 0
        end

        def all_members(group, kids)
          while schema_element?(kids.first, "element")
            child = kids.shift
            part = local_element(child) or next
            if part.min > 1
              error(3091, child, "#{owner(child)}: Invalid value for minOccurs (must be 0 or 1).")
              part.min = 1
            end
            if part.max > 1
              error(3091, child, "#{owner(child)}: Invalid value for maxOccurs (must be 0 or 1).")
              part.max = 1
            end
            group.particles << part
          end
        end

        def group_member(node)
          part = group_reference(node) or return
          ref = part.term
          redefinition = @redefinition
          return part unless @redefining && redefinition && redefinition.item.is_a?(GroupDefinition) &&
            ref.name == redefinition.name && ref.ns == redefinition.ns

          name = qname(ref.ns, ref.name)
          if redefinition.reference
            node_error(3081, node, "The redefining model group definition '#{name}' must not contain more than one reference to the redefined definition")
            return
          elsif part.min != 1 || part.max != 1
            node_error(
              3081, node, "The redefining model group definition '#{name}' must not contain a reference to the redefined definition " \
                "with a maxOccurs/minOccurs other than 1"
            )
            return
          end
          redefinition.reference = part
        end

        def group_reference(node)
          attr = attribute(node, "ref")
          return missing_attribute(node, "ref") && nil if attr.nil?

          ref = reference(:group, attr, node) or return
          visible?(ref, attr)
          min, max = occurrences(node)
          allow_attributes(node, "ref", "id", "minOccurs", "maxOccurs")
          check_id(node)
          only_annotation(node)
          Particle.new(node, min, max, ref) unless min == 0 && max == 0
        end

        def only_annotation(node)
          kids = children(node)
          shift_annotation(kids)
          content_error(node, kids.first, "(annotation?)") if kids.first
        end

        def group_definition(node)
          name = declared_name(node) or return
          group = GroupDefinition.new(name, @document.namespace, node)
          add_global(group)
          @pending << group
          allow_attributes(node, "name", "id")
          check_id(node)
          kids = children(node)
          shift_annotation(kids)
          MODEL_GROUPS.each do |element, kind|
            if schema_element?(kids.first, element)
              group.model = model_group(kids.shift, kind, particle: false)
              break
            end
          end
          content_error(node, kids.first, "(annotation?, (all | choice | sequence)?)") if kids.first
          group
        end

        def any(node)
          allow_attributes(node, "id", "minOccurs", "maxOccurs", "namespace", "processContents")
          check_id(node)
          max = occurs(node, "maxOccurs", expected: "(xs:nonNegativeInteger | unbounded)")
          min = occurs(node, "minOccurs")
          check_range(node, min, max)
          wildcard = Wildcard.new(node)
          wildcard_attributes(wildcard, node)
          only_annotation(node)
          Particle.new(node, min, max, wildcard) unless min == 0 && max == 0
        end

        def any_attribute(node)
          wildcard = Wildcard.new(node)
          allow_attributes(node, "id", "namespace", "processContents")
          check_id(node)
          return unless wildcard_attributes(wildcard, node)

          only_annotation(node)
          wildcard
        end

        def wildcard_attributes(wildcard, node)
          valid = true
          process = value(node, "processContents")
          wildcard.process = { nil => Wildcard::STRICT, "strict" => Wildcard::STRICT, "lax" => Wildcard::LAX, "skip" => Wildcard::SKIP }[process]
          if wildcard.process.nil?
            wildcard.process = Wildcard::STRICT
            error(3037, node, "#{prefix(node)}The character content is not valid. Expected is '(strict | skip | lax)'.")
            valid = false
          end
          attr = attribute(node, "namespace")
          case (text = attr&._value)
          when nil, "##any" then wildcard.any = true
          when "##other" then wildcard.except = [@document.namespace]
          else
            wildcard.namespaces = []
            text.split(/[ \t\n\r]+/).each do |item|
              case item
              when "" then next
              when "##other", "##any"
                error(
                  1792, attr, "#{prefix(attr)}The value '#{item}' is not valid. Expected is " \
                    "'((##any | ##other) | List of (xs:anyURI | (##targetNamespace | ##local)))'."
                )
                valid = false
                next
              when "##targetNamespace" then item = @document.namespace
              when "##local" then item = nil
              else
                simple_type_error(1824, item, BUILTINS["anyURI"], attr) unless Lexical.uri?(item)
              end
              wildcard.namespaces << item unless wildcard.namespaces.include?(item)
            end
          end
          valid
        end

        #### elements

        def local_element(node)
          attr = attribute(node, "ref")
          return missing_attribute(node, "name") && nil if attr.nil? && attribute(node, "name").nil?

          check_id(node)
          kids = children(node)
          shift_annotation(kids)
          min, max = occurrences(node)
          if attr.nil?
            decl = element(node, kids, false) or return
            return Particle.new(node, min, max, decl) unless min == 0 && max == 0

            return
          end

          ref = reference(:element, attr, node)
          visible?(ref, attr) if ref
          exclusive_attributes(3039, attribute(node, "name"), "ref", "name") if attribute(node, "name")
          node._attrs.each do |other|
            if other._ns.nil?
              next if ["ref", "name", "id", "maxOccurs", "minOccurs"].include?(other._name)

              attribute_error(3040, other, "Only the attributes 'minOccurs', 'maxOccurs' and 'id' are allowed in addition to 'ref'")
              break
            elsif other._ns._href == NAMESPACE
              illegal_attribute(other)
            end
          end
          content_error(node, kids.first, "(annotation?)") if kids.first
          Particle.new(node, min, max, ref) unless ref.nil? || (min == 0 && max == 0)
        end

        def global_element(node)
          return missing_attribute(node, "name") if attribute(node, "name").nil?

          check_id(node)
          kids = children(node)
          shift_annotation(kids)
          element(node, kids, true)
        end

        def element(node, kids, global)
          name = declared_name(node) or return
          decl = ElementDeclaration.new(name, nil, node, global)
          if global
            decl.ns = @document.namespace
          elsif (attr = attribute(node, "form"))
            decl.ns = @document.namespace if form(attr)
          elsif @document.qualified_elements
            decl.ns = @document.namespace
          end
          decl.constraints = []
          decl.substitutes = []
          decl.final = []
          add_global(decl) if global
          @pending << decl
          allow_attributes(
            node, "name", "type", "id", "default", "fixed", "block", "nillable",
            *(global ? ["final", "abstract", "substitutionGroup"] : ["maxOccurs", "minOccurs", "form"])
          )
          if global
            decl.head_ref = attribute_reference(:element, node, "substitutionGroup")
            visible?(decl.head_ref, attribute(node, "substitutionGroup")) if decl.head_ref
            decl.abstract = boolean(node, "abstract")
            decl.final = derivation_set(
              attribute(node, "final"), @document.final, [:extension, :restriction], "(#all | List of (extension | restriction))"
            )
          end
          decl.block = derivation_set(
            attribute(node, "block"), @document.block, [:extension, :restriction, :substitution],
            "(#all | List of (extension | restriction | substitution))"
          )
          decl.nillable = boolean(node, "nillable")
          type = attribute(node, "type")
          if type
            decl.type_ref = reference(:type, type, node)
            visible?(decl.type_ref, type) if decl.type_ref
          end
          decl.value = value(node, "default")
          if (fixed = attribute(node, "fixed"))
            if decl.value
              exclusive_attributes(3038, fixed, "default", "fixed")
            else
              decl.fixed = true
              decl.value = fixed._value
            end
          end

          ["complexType", "simpleType"].each do |kind|
            next unless schema_element?(kids.first, kind)

            if type
              content_error(node, kids.first, code: 3041, message: "The attribute 'type' and the <#{kind}> child are mutually exclusive")
            else
              decl.type = (kind == "complexType") ? complex_type(kids.first) : simple_type(kids.first)
            end
            kids.shift
            break
          end
          while (kind = ["unique", "key", "keyref"].find { |candidate| schema_element?(kids.first, candidate) })
            constraint = identity_constraint(kids.shift, kind.to_sym, decl.ns)
            decl.constraints << constraint if constraint
          end
          content_error(node, kids.first, "(annotation?, ((simpleType | complexType)?, (unique | key | keyref)*))") if kids.first
          decl
        end

        def identity_constraint(node, kind, ns)
          allow_attributes(node, "id", "name", *((kind == :keyref) ? ["refer"] : []))
          name = declared_name(node) or return
          item = IdentityConstraint.new(kind, name, ns, node)
          item.fields = []
          add_global(item)
          @pending << item if kind == :keyref
          check_id(node)
          if kind == :keyref
            attr = attribute(node, "refer")
            if attr.nil?
              missing_attribute(node, "refer")
            else
              item.refer = reference(:key, attr, node)
              visible?(item.refer, attr)
            end
          end
          kids = children(node)
          shift_annotation(kids)
          expected = "(annotation?, (selector, field+))"
          content_error(node, nil, code: 3034, message: "A child element is missing") if kids.empty?
          if schema_element?(kids.first, "selector")
            item.selector = path(kids.shift, false)
            if schema_element?(kids.first, "field")
              item.fields << path(kids.shift, true) while schema_element?(kids.first, "field")
            else
              content_error(node, kids.first, expected)
            end
          end
          content_error(node, kids.first, expected) if kids.first
          item
        end

        def path(node, field)
          allow_attributes(node, "id", "xpath")
          attr = attribute(node, "xpath")
          if attr.nil?
            missing_attribute(node, "name")
          else
            path = IdentityPath.parse(attr._value, field) { |prefix| lookup_namespace(prefix, attr) }
            error(3037, attr, "#{owner(attr)}: The XPath expression '#{attr._value}' could not be compiled.") if path.nil?
          end
          check_id(node)
          only_annotation(node)
          path
        end

        def notation(node)
          name = value(node, "name")
          if name.nil?
            error(1723, node, "Notation has no name")
            return
          end
          add_global(Notation.new(name, @document.namespace, node))
          check_id(node)
          only_annotation(node)
        end

        #### attributes

        def attribute_uses(type, kids, parent)
          while (child = kids.first)
            if schema_element?(child, "attribute")
              item = local_attribute(child, type.uses, parent)
            elsif schema_element?(child, "attributeGroup")
              item = attribute_group_reference(child)
              type.references = true if item && type.is_a?(AttributeGroup)
            else
              break
            end
            type.uses << item if item
            kids.shift
          end
          type.wildcard = any_attribute(kids.shift) if schema_element?(kids.first, "anyAttribute")
        end

        def local_attribute(node, uses, parent)
          ref_attr = attribute(node, "ref")
          if ref_attr
            ref = reference(:attribute, ref_attr, node) or return
            return unless visible?(ref, ref_attr)
          end
          failures = @failures
          ns = nil
          type_ref = nil
          usage = "optional"
          text = nil
          fixed = false
          node._attrs&.each do |attr|
            if attr._ns
              illegal_attribute(attr) if attr._ns._href == NAMESPACE
              next
            end
            case attr._name
            when "id" then check_id(node)
            when "ref" then illegal_attribute(attr) unless ref
            when "use"
              if ["optional", "prohibited", "required"].include?(attr._value)
                usage = attr._value
              else
                expected_error(attr, "(optional | prohibited | required)", 1774)
              end
            when "default", "fixed"
              if text
                exclusive_attributes(3051, attr, "default", "fixed")
              else
                text = attr._value
                fixed = attr._name == "fixed"
              end
            when "name" then illegal_attribute(attr) if ref
            when "type"
              if ref
                illegal_attribute(attr)
              else
                type_ref = reference(:simple_type, attr, node)
                visible?(type_ref, attr) if type_ref
              end
            when "form"
              if ref
                illegal_attribute(attr)
              elsif form(attr)
                ns = @document.namespace
              end
            else illegal_attribute(attr)
            end
          end
          if text && !fixed && usage != "optional"
            error(3052, node, "#{prefix(node)}The value of the attribute 'use' must be 'optional' if the attribute 'default' is present.")
          end
          return if @failures != failures

          unless ref
            ns = @document.namespace if attribute(node, "form").nil? && @document.qualified_attributes
            if ns == INSTANCE_NAMESPACE
              node_error(3057, node, "The target namespace must not match '#{INSTANCE_NAMESPACE}'")
            end
            name = attribute_name(node) or return
          end

          if usage == "prohibited"
            only_annotation(node)
            return prohibition(node, ref, ns, name, uses, parent)
          end

          use = AttributeUse.new(node, usage == "required")
          kids = children(node)
          if ref
            @pending << use
            use.decl = ref
            use.value = text
            use.fixed = fixed
            shift_annotation(kids)
            content_error(node, kids.first, "(annotation?)", code: schema_element?(kids.first, "simpleType") ? 3054 : 3033) if kids.first
          else
            decl = AttributeDeclaration.new(name, ns, node, false, nil, type_ref, text, fixed)
            @pending << decl
            use.decl = decl
            shift_annotation(kids)
            attribute_type(node, decl, kids)
          end
          use
        end

        def attribute_name(node)
          name = declared_name(node) or return
          return name unless name == "xmlns"

          attr = attribute(node, "name")
          error(3056, attr, "#{prefix(attr)}The value of the attribute must not match 'xmlns'.")
          nil
        end

        def attribute_type(node, decl, kids)
          if schema_element?(kids.first, "simpleType")
            if decl.type_ref
              content_error(node, kids.first, code: 3055, message: "The attribute 'type' and the <simpleType> child are mutually exclusive")
            else
              decl.type = simple_type(kids.first)
            end
            kids.shift
          end
          content_error(node, kids.first, "(annotation?, simpleType?)") if kids.first
        end

        def prohibition(node, ref, ns, name, uses, parent)
          if parent == :attribute_group
            warning(3086, node, "Skipping attribute use prohibition, since it is pointless inside an <attributeGroup>")
            return
          elsif parent == :extension
            warning(3086, node, "Skipping attribute use prohibition, since it is pointless when extending a type")
            return
          end
          ns, name = ref.ns, ref.name if ref
          if uses.any? { |use| use.is_a?(Prohibition) && use.name == name && use.ns == ns }
            warning(3086, node, "Skipping duplicate attribute use prohibition '#{qname(ns, name)}'")
            return
          end
          prohibition = Prohibition.new(node, ns, name, !ref.nil?)
          @pending << prohibition if ref
          prohibition
        end

        def global_attribute(node)
          name = attribute_name(node) or return
          if @document.namespace == INSTANCE_NAMESPACE
            node_error(3057, node, "The target namespace must not match '#{INSTANCE_NAMESPACE}'")
          end
          decl = AttributeDeclaration.new(name, @document.namespace, node, true)
          add_global(decl)
          @pending << decl
          allow_attributes(node, "id", "default", "fixed", "name", "type")
          decl.type_ref = attribute_reference(:simple_type, node, "type")
          visible?(decl.type_ref, attribute(node, "type")) if decl.type_ref
          check_id(node)
          decl.value = value(node, "fixed")
          decl.fixed = !decl.value.nil?
          if (attr = attribute(node, "default"))
            decl.fixed ? exclusive_attributes(3051, attr, "default", "fixed", decl) : decl.value = attr._value
          end
          kids = children(node)
          shift_annotation(kids)
          attribute_type(node, decl, kids)
        end

        def attribute_group(node)
          name = declared_name(node) or return
          group = AttributeGroup.new(name, @document.namespace, node)
          add_global(group)
          @pending << group
          allow_attributes(node, "name", "id")
          check_id(node)
          kids = children(node)
          shift_annotation(kids)
          attribute_uses(group, kids, :attribute_group)
          content_error(node, kids.first, "(annotation?, ((attribute | attributeGroup)*, anyAttribute?))") if kids.first
        end

        def attribute_group_reference(node)
          attr = attribute(node, "ref")
          return missing_attribute(node, "ref") && nil if attr.nil?

          ref = reference(:attribute_group, attr, node)
          return if ref.nil? || !visible?(ref, attr)

          allow_attributes(node, "ref", "id")
          check_id(node)
          only_annotation(node)
          redefinition = @redefinition
          if @redefining && redefinition && redefinition.item.is_a?(AttributeGroup) && ref.name == redefinition.name && ref.ns == redefinition.ns
            if redefinition.reference
              return node_error(
                3081, node, "The redefining attribute group definition '#{qname(ref.ns, ref.name)}' must not contain more than one " \
                  "reference to the redefined definition"
              ) && nil
            end
            return redefinition.reference = ref
          end
          @pending << ref
          ref
        end

        #### putting components together

        def fix(main)
          redefine
          add_components(main)
          phase { |item| resolve(item) }
          each_pending do |item|
            check_circular(item)
            throw(:stop) if @failures > 0
          end
          phase { |item| expand_groups(item) if item.is_a?(ModelGroup) && item.kind != :all }
          phase { |item| expand_attribute_group(item) if item.is_a?(AttributeGroup) }
          phase { |item| fix_variety(item) if item.is_a?(SimpleType) }
          phase { |item| check_circular_union(item) if item.is_a?(SimpleType) && item.union? && item.members }
          phase { |item| fix_simple_type(item) if item.is_a?(SimpleType) }
          phase { |item| check_attribute(item) if item.is_a?(AttributeDeclaration) }
          phase { |item| check_attribute_use(item) if item.is_a?(AttributeUse) }
          phase { |item| check_uses(item, item.node) if item.is_a?(AttributeGroup) }
          check_redefinitions
          throw(:stop) if @failures > 0
          phase { |item| fix_complex_type(item) if item.is_a?(ComplexType) }
          phase { |item| check_element(item) if item.is_a?(ElementDeclaration) }
          phase { |item| build_model(item) if item.is_a?(ComplexType) }
        end

        # Checking may add components, which later phases also have to see.
        def each_pending
          index = 0
          while (item = @pending[index])
            yield item
            index += 1
          end
        end

        def phase(&block)
          each_pending(&block)
          throw(:stop) if @failures > 0
        end

        def table(item)
          case item
          when SimpleType, ComplexType then :type
          when ElementDeclaration then :element
          when AttributeDeclaration then :attribute
          when AttributeGroup then :attribute_group
          when GroupDefinition then :group
          when IdentityConstraint then :key
          when Notation then :notation
          end
        end

        def add_components(document)
          return if document.added

          document.added = true
          document.globals.each do |item|
            next if item.respond_to?(:redefined) && item.redefined

            key = [table(item), document.namespace, item.name]
            if @definitions.components.key?(key)
              node_error(1761, item.node, "A global #{kind_name(item)} '#{component_name(item)}' does already exist")
            else
              @definitions.components[key] = item
            end
          end
          document.relations.each { |_, _, other| add_components(other) if other }
        end

        def find_in_graph(document, item, seen = {})
          return if seen[document]

          seen[document] = true
          kind = table(item)
          found = document.globals.find { |other| table(other) == kind && other.name == item.name && other.ns == item.ns }
          return found if found

          document.relations.each do |relation, _, other|
            next if other.nil? || relation == :import

            found = find_in_graph(other, item, seen)
            return found if found
          end
          nil
        end

        def redefine
          @redefinitions.each do |redefinition|
            item = redefinition.item
            previous = find_in_graph(redefinition.document, item)
            node = redefinition.reference ? redefinition.reference.node : item.node
            if previous.nil?
              node_error(3081, node, "The #{kind_name(item)} '#{qname(redefinition.ns, redefinition.name)}' to be redefined could not be found in the redefined schema")
              next
            elsif previous.redefined
              node_error(3081, node, "The referenced #{designation(previous)} was already redefined. Multiple redefinition of the same component is not supported")
              next
            end
            previous.redefined = true
            case item
            when SimpleType, ComplexType then item.base = previous
            when GroupDefinition
              redefinition.reference.term = previous if redefinition.reference
            when AttributeGroup
              if redefinition.reference
                redefinition.reference.target = previous
              else
                redefinition.target = previous
              end
            end
          end
        end

        def check_redefinitions
          @redefinitions.each do |redefinition|
            target = redefinition.target or next
            item = redefinition.item
            check_restricted_uses("redefined", item, target, item.uses, target.uses, item.wildcard, target.wildcard)
          end
        end

        def find(ref)
          case ref.kind
          when :type, :simple_type then @definitions.type(ref.ns, ref.name)
          else @definitions.components[[ref.kind, ref.ns, ref.name]]
          end
        end

        def resolve(item)
          case item
          when ElementDeclaration then resolve_element(item)
          when SimpleType, ComplexType then resolve_type(item)
          when AttributeDeclaration
            return if item.type

            if item.type_ref
              type = find(item.type_ref)
              return unresolved(item.type_ref, "type", owner: item, node: item.node) unless type&.simple?

              item.type = type
            else
              item.type = BUILTINS["anySimpleType"]
            end
          when AttributeUse
            ref = item.decl
            return unless ref.is_a?(Reference)

            decl = find(ref)
            if decl
              item.decl = decl
            else
              unresolved(ref, "ref", owner: item, node: item.node)
            end
          when Reference
            item.target ||= find(item)
            unresolved(item, "ref") if item.target.nil?
          when ModelGroup then resolve_particles(item)
          when IdentityConstraint then resolve_key(item)
          when Prohibition
            ref = Reference.new(:attribute, item.ns, item.name, item.node)
            unresolved(ref, "ref") if find(ref).nil?
          end
        end

        def resolve_element(decl)
          return if decl.resolved

          decl.resolved = true
          if decl.type.nil? && decl.type_ref
            decl.type = find(decl.type_ref)
            unresolved(decl.type_ref, "type", owner: decl, node: decl.node) if decl.type.nil?
          end
          if decl.head_ref
            head = find(decl.head_ref)
            if head.nil?
              unresolved(decl.head_ref, "substitutionGroup", owner: decl, node: nil)
            else
              resolve_element(head)
              decl.head = head
              decl.type ||= head.type || ANY_TYPE
            end
          end
          decl.type ||= ANY_TYPE if decl.type_ref.nil? && decl.head_ref.nil?
        end

        def resolve_type(type)
          if type.base.nil?
            type.base = type.base_ref && find(type.base_ref)
            if type.base.nil?
              ref = type.base_ref || Reference.new(:simple_type, nil, "(NULL)")
              return unresolved(ref, "base", owner: type, node: type.node)
            end
          end
          if type.simple?
            if type.union? && type.members
              refs = type.member_refs.filter_map do |ref|
                member = find(ref)
                next member if member&.simple?

                unresolved(ref, "memberTypes", owner: type, node: type.node)
                nil
              end
              type.members = refs + type.members
            elsif type.list? && type.item.nil? && type.item_ref
              item = find(type.item_ref)
              return unresolved(type.item_ref, "itemType", owner: type, node: type.node) unless item&.simple?

              type.item = item
            end
          elsif type.particle&.term.is_a?(Reference)
            ref = type.particle.term
            group = find(ref)
            if group.nil?
              unresolved(ref, "ref", node: type.particle.node)
              type.particle = nil
            elsif group.model.nil?
              type.particle = nil
            else
              type.particle.term = group.model
              if group.model.kind == :all && type.particle.max != 1
                node_error(3091, type.particle.node, "The particle's {max occurs} must be 1, since the reference resolves to an 'all' model group")
              end
            end
          end
        end

        def resolve_particles(group)
          group.particles.each do |particle|
            ref = particle.term
            next unless ref.is_a?(Reference)

            particle.term = nil
            item = find(ref)
            if item.nil?
              unresolved(ref, "ref", node: particle.node)
            elsif item.is_a?(GroupDefinition)
              next if item.model.nil?

              if item.model.kind == :all
                node_error(
                  3091, particle.node, "A model group definition is referenced, but it contains an 'all' model group, which cannot be " \
                    "contained by model groups"
                )
              else
                particle.term = item
              end
            else
              particle.term = item
            end
          end
        end

        def resolve_key(constraint)
          ref = constraint.refer
          return if ref.nil?

          key = find(ref)
          if key.nil?
            unresolved(ref, "refer", owner: constraint, node: constraint.node)
          elsif key.kind == :keyref
            item_error(3080, constraint, "The keyref references a keyref")
          elsif key.fields.length != constraint.fields.length
            item_error(
              3080, constraint, "The cardinality of the keyref differs from the cardinality of the referenced key/unique " \
                "'#{component_name(key)}'"
            )
          else
            ref.target = key
          end
        end

        def check_circular(item)
          case item
          when SimpleType, ComplexType
            seen = {}.compare_by_identity
            type = item.base
            while type && !type.builtin && !type.equal?(ANY_TYPE) && !seen[type]
              if type.equal?(item)
                item_error(3009, item, "The definition is circular")
                break
              end
              seen[type] = true
              type = type.base
            end
          when GroupDefinition
            particle = item.model && circular_group(item, item.model.particles, {}.compare_by_identity)
            if particle
              error(
                3075, particle.node, "#{owner(particle.node)}: Circular reference to the model group definition '#{component_name(item)}' defined."
              )
            end
          when AttributeGroup
            ref = circular_attribute_group(item, item.uses, {}.compare_by_identity)
            if ref
              error(3073, ref.node, "#{owner(ref.node)}: Circular reference to the attribute group '#{component_name(item)}' defined.")
            end
          end
        end

        def circular_group(group, particles, seen)
          particles.each do |particle|
            case (term = particle.term)
            when GroupDefinition
              return particle if term.equal?(group)
              next if seen[term] || term.model.nil?

              seen[term] = true
              found = circular_group(group, term.model.particles, seen)
            when ModelGroup then found = circular_group(group, term.particles, seen)
            end
            return found if found
          end
          nil
        end

        def circular_attribute_group(group, uses, seen)
          uses.each do |use|
            next unless use.is_a?(Reference) && (target = use.target)
            return use if target.equal?(group)
            next if seen[target]

            seen[target] = true
            found = circular_attribute_group(group, target.uses, seen)
            return found if found
          end
          nil
        end

        def check_circular_union(type)
          return unless circular_union?(type, type.members, {}.compare_by_identity)

          item_error(3003, type, "The union type definition is circular")
        end

        def circular_union?(type, members, seen)
          members.any? do |member|
            while member && !member.builtin
              break true if member.equal?(type)

              if member.union? && !seen[member]
                seen[member] = true
                break true if circular_union?(type, member.union_members, seen)
              end
              member = member.base
            end == true
          end
        end

        def expand_groups(group)
          group.particles.each do |particle|
            particle.term = particle.term.model if particle.term.is_a?(GroupDefinition)
          end
        end

        def expand_attribute_group(group)
          return if group.expanded || !group.references

          group.expanded = true
          expand_uses(group, nil)
        end

        # Replaces references to attribute groups by the uses in them, and moves prohibitions out.
        def expand_uses(item, prohibitions)
          own_wildcard = !item.wildcard.nil?
          item.uses = item.uses.flat_map do |use|
            case use
            when Prohibition
              prohibitions << use
              []
            when Reference
              group = use.target
              expand_attribute_group(group)
              if group.wildcard
                if item.wildcard.nil?
                  item.wildcard = group.wildcard
                else
                  item.wildcard = item.wildcard.dup unless own_wildcard
                  own_wildcard = true
                  item.wildcard.intersect(group.wildcard) or
                    error(1793, item.wildcard.node, "The intersection of the wildcard is not expressible.")
                end
              end
              group.uses
            else [use]
            end
          end
          prohibitions&.reverse_each do |prohibition|
            next unless item.uses.any? { |use| use.name == prohibition.name && use.ns == prohibition.ns }

            warning(
              3086, prohibition.node, "Skipping pointless attribute use prohibition '#{qname(prohibition.ns, prohibition.name)}', since a " \
                "corresponding attribute use exists already in the type definition"
            )
            prohibitions.delete(prohibition)
          end
        end

        #### simple types

        def fix_variety(type)
          return if type.variety || type.builtin || !type.base.simple?

          fix_variety(type.base)
          type.variety = type.base.variety unless type.base.variety == :absent
          type.item = type.base.item if type.list?
        end

        def fix_type(type)
          type.simple? ? fix_simple_type(type) : fix_complex_type(type)
        end

        def fix_simple_type(type)
          return if type.stage >= 2

          type.stage = 2
          fix_type(type.base)
          if type.members
            # a union of unions has the members of each
            type.members = type.members.flat_map { |member| member.union? ? member.union_members : [member] }
          end
          return unless check_derivation(type) && check_restrictions(type) && check_facet_values(type)

          derive_facets(type) unless type.facet_set.empty? && (!type.base.simple? || type.base.facet_set.empty?)
          fix_white_space(type)
          type.has_facets = type.base.has_facets || type.facets.any? { |facet| facet.type != "whiteSpace" }
          type.normalized_values = type.base.normalized_values || type.facets.any? { |facet| ["pattern", "enumeration"].include?(facet.type) }
        end

        def check_derivation(type)
          base = type.base
          message = if !base.simple? then "The base type '#{component_name(base)}' is not a simple type"
          elsif (type.list? || type.union?) && !type.restriction? && base.builtin && base.builtin != :anySimpleType
            "A type, derived by list or union, must have the simple ur-type definition as base type, not '#{component_name(base)}'"
          elsif type.variety.nil? then "The variety is absent"
          end
          if message
            item_error(3008, type, message)
            return false
          end
          return true unless base.final.include?(:restriction)

          item_error(3010, type, "The 'final' of its base type '#{component_name(base)}' must not contain 'restriction'")
          false
        end

        ORDERED = ["pattern", "enumeration", "whiteSpace", "maxInclusive", "maxExclusive", "minInclusive", "minExclusive"].freeze
        LENGTHS = ["length", "minLength", "maxLength", "pattern", "enumeration", "whiteSpace"].freeze
        ALLOWED_FACETS = Ractor.make_shareable(Hash.new(ORDERED).merge(
          string: LENGTHS, hexBinary: LENGTHS, base64Binary: LENGTHS, anyURI: LENGTHS, QName: LENGTHS, NOTATION: LENGTHS,
          boolean: ["pattern", "whiteSpace"], decimal: ORDERED + ["totalDigits", "fractionDigits"]
        ))

        def check_restrictions(type)
          base = type.base
          failures = @failures
          case type.variety
          when :atomic
            unless base.atomic?
              return item_error(3011, type, "The base type '#{component_name(base)}' is not an atomic simple type") && false
            end

            primitive = type.primitive
            allowed = ALLOWED_FACETS.fetch(primitive.builtin, ORDERED)
            type.facets.each do |facet|
              next if allowed.include?(facet.type)

              item_error(3013, type, "The facet '#{facet.type}' is not allowed on types derived from the type #{report(primitive)}")
            end
          when :list then check_list_type(type, base)
          when :union then check_union_type(type, base)
          end
          @failures == failures
        end

        def check_list_type(type, base)
          item = type.item
          fix_type(item)
          if !item.atomic? && !item.union?
            return item_error(3015, type, "The item type '#{component_name(item)}' does not have a variety of atomic or union")
          elsif item.union? && (member = item.union_members.find { |candidate| !candidate.atomic? })
            return item_error(
              3015, type, "The item type is a union type, but the member type '#{component_name(member)}' of this item type is not atomic"
            )
          end
          if base.builtin == :anySimpleType
            if item.final.include?(:list)
              return item_error(3016, type, "The final of its item type '#{component_name(item)}' must not contain 'list'")
            end

            facet = type.facets.find { |candidate| candidate.type != "whiteSpace" }
            item_error(3017, type, "The facet '#{facet.type}' is not allowed") if facet
          else
            return item_error(3018, type, "The base type '#{component_name(base)}' must be a list type") unless base.list?

            base_item = base.item
            if !item.equal?(base_item) && !simple_derivation_ok?(item, base_item, [])
              return item_error(
                3020, type, "The item type '#{component_name(item)}' is not validly derived from the item type '#{component_name(base_item)}' " \
                  "of the base type '#{component_name(base)}'"
              )
            end
            type.facets.each do |candidate|
              item_error(3021, type, "The facet '#{candidate.type}' is not allowed") unless LENGTHS.include?(candidate.type)
            end
          end
        end

        def check_union_type(type, base)
          members = type.members || []
          members.each do |member|
            fix_type(member)
            next if member.atomic? || member.list?

            return item_error(3023, type, "The member type '#{component_name(member)}' is neither an atomic, nor a list type")
          end
          if base.builtin == :anySimpleType
            member = members.find { |candidate| candidate.final.include?(:union) }
            return item_error(3024, type, "The 'final' of member type '#{component_name(member)}' contains 'union'") if member

            item_error(3025, type, "No facets allowed") unless type.facet_set.empty?
          else
            type.facets.each do |facet|
              item_error(3029, type, "The facet '#{facet.type}' is not allowed") unless ["pattern", "enumeration"].include?(facet.type)
            end
          end
        end

        def check_facet_values(type)
          failures = @failures
          type.facets.each do |facet|
            case facet.type
            when "minInclusive", "minExclusive", "maxInclusive", "maxExclusive", "enumeration"
              base = type.base
              facet.value = check_simple_type(base, facet.text, normalize: true, node: facet.node)
              if FAIL.equal?(facet.value)
                node_error(1717, facet.node, "The value '#{facet.text}' of the facet does not validate against the base type '#{component_name(base)}'")
              end
            when "pattern"
              facet.regexp = Pattern.compile(facet.text)
              if facet.regexp.nil?
                node_error(1756, facet.node, "The value '#{facet.text}' of the facet 'pattern' is not a valid regular expression")
              end
            when "whiteSpace"
              facet.value = facet.space
              node_error(1717, facet.node, "The value '#{facet.text}' of the facet 'whitespace' is not valid") if facet.value.nil?
            else
              kind = (facet.type == "totalDigits") ? "positiveInteger" : "nonNegativeInteger"
              facet.value = Lexical.parse(kind.to_sym, BUILTINS[kind].normalize(facet.text))
              if FAIL.equal?(facet.value)
                node_error(1717, facet.node, "The value '#{facet.text}' of the facet '#{facet.type}' is not a valid '#{kind}'")
              end
            end
          end
          @failures == failures
        end

        # [facet, other, does the other belong to the base type?, the orders of the two that are errors, wording]
        FACET_ORDERS = [
          ["length", "length", true, [-1, 1], "equal to"],
          ["minLength", "minLength", true, [-1], "greater than or equal to"],
          ["maxLength", "maxLength", true, [1], "less than or equal to"],
          ["length", "minLength", false, [-1], "greater than or equal to"],
          ["length", "maxLength", false, [1], "less than or equal to"],
          ["maxInclusive", "minInclusive", false, [-1], "greater than or equal to"],
          ["maxInclusive", "maxInclusive", true, [1], "less than or equal to"],
          ["maxInclusive", "maxExclusive", true, [0, 1, nil], "less than"],
          ["maxInclusive", "minInclusive", true, [-1], "greater than or equal to"],
          ["maxInclusive", "minExclusive", true, [0, -1, nil], "greater than"],
          ["maxExclusive", "minExclusive", false, [-1], "greater than or equal to"],
          ["maxExclusive", "maxExclusive", true, [1], "less than or equal to"],
          ["maxExclusive", "maxInclusive", true, [1], "less than or equal to"],
          ["maxExclusive", "minInclusive", true, [0, -1, nil], "greater than"],
          ["maxExclusive", "minExclusive", true, [0, -1, nil], "greater than"],
          ["minExclusive", "maxInclusive", false, [0, 1, nil], "less than"],
          ["minExclusive", "minExclusive", true, [-1], "greater than or equal to"],
          ["minExclusive", "maxInclusive", true, [1], "less than or equal to"],
          ["minExclusive", "minInclusive", true, [-1], "greater than or equal to"],
          ["minExclusive", "maxExclusive", true, [0, 1, nil], "less than"],
          ["minInclusive", "maxExclusive", false, [0, 1, nil], "less than"],
          ["minInclusive", "minInclusive", true, [-1], "greater than or equal to"],
          ["minInclusive", "maxInclusive", true, [1], "less than or equal to"],
          ["minInclusive", "minExclusive", true, [0, -1, nil], "greater than"],
          ["minInclusive", "maxExclusive", true, [0, 1, nil], "less than"],
          ["totalDigits", "totalDigits", true, [1], "less than or equal to"],
          ["fractionDigits", "fractionDigits", true, [1], "less than or equal to"],
          ["fractionDigits", "totalDigits", false, [1], "less than or equal to"],
        ].freeze
        private_constant :FACET_ORDERS

        def derive_facets(type)
          own = type.facet_set.to_h { |facet| [facet.type, facet] }
          inherited = type.base.facet_set.to_h { |facet| [facet.type, facet] }
          if own["length"] && (own["minLength"] || own["maxLength"])
            item_error(
              1717, own["length"], "It is an error for both 'length' and either of 'minLength' or 'maxLength' to be specified on the same type definition",
              own["length"].node
            )
          end
          [["maxInclusive", "maxExclusive"], ["minInclusive", "minExclusive"]].each do |first, second|
            next unless own[first] && own[second]

            item_error(1717, own[first], "It is an error for both '#{first}' and '#{second}' to be specified on the same type definition", own[first].node)
          end
          FACET_ORDERS.each do |name, other, of_base, wrong, relation|
            facet = own[name]
            if !of_base && ["length", "fractionDigits"].include?(name)
              facet ||= inherited[name]
              limit = own[other] || inherited[other]
            else
              limit = of_base ? inherited[other] : own[other]
            end
            next if facet.nil? || limit.nil?

            order = XSD.compare(facet.value, limit.value)
            item_error(1717, facet, "'#{name}' has to be #{relation} '#{other}'#{" of the base type" if of_base}") if wrong.include?(order)
            if of_base && name == other && order != 0 && limit.fixed
              item_error(1717, facet, "The base type's facet is 'fixed', thus the value must not differ")
            end
          end
          type.base.facet_set.each do |facet|
            next if ["pattern", "enumeration"].include?(facet.type)

            override = own[facet.type]
            if override.nil?
              type.facet_set += [facet]
            elsif facet.type == "whiteSpace"
              if override.value < facet.value
                item_error(1717, override, "The 'whitespace' value has to be equal to or stronger than the 'whitespace' value of the base type")
              end
              if facet.fixed && override.value != facet.value
                item_error(1717, override, "The base type's facet is 'fixed', thus the value must not differ")
              end
            end
          end
        end

        def fix_white_space(type)
          type.white_space = if type.list? then COLLAPSE
          elsif type.union? then PRESERVE
          else
            facet = type.facet_set.find { |candidate| candidate.type == "whiteSpace" }
            facet ? facet.value : type.basic.white_space
          end
        end

        #### type derivation

        def derived_from?(type, kind) = type&.simple? && type.derived_from_builtin?(kind)

        def simple_derivation_ok?(type, base, blocked) = XSD.simple_derivation_ok?(type, base, blocked)

        #### attributes

        def check_attribute(decl)
          return if decl.value.nil? || decl.type.nil?

          if derived_from?(decl.type, :ID)
            item_error(3090, decl, "Value constraints are not allowed if the type definition is or is derived from xs:ID")
          elsif FAIL.equal?(check_simple_type(decl.type, decl.value, normalize: true, node: decl.node))
            item_error(3079, decl, "The value of the value constraint is not valid")
          end
        end

        def check_attribute_use(use)
          return if use.value.nil?

          decl = use.decl
          if decl.value && decl.fixed && !use.fixed
            item_error(
              3078, use, "The attribute declaration has a 'fixed' value constraint , thus the attribute use must also have a 'fixed' value constraint"
            )
          end
        end

        def check_uses(item, node)
          seen_id = false
          index = item.uses.length
          while (index -= 1) >= 0
            use = item.uses[index]
            message = if item.uses.first(index).any? { |other| other.name == use.name && other.ns == use.ns }
              "Duplicate #{designation(use)}"
            elsif derived_from?(use.type, :ID)
              if seen_id
                "There must not exist more than one attribute declaration of type 'xs:ID' (or derived from 'xs:ID'). The " \
                  "#{designation(use)} violates this constraint"
              else
                seen_id = true
                nil
              end
            end
            next if message.nil?

            item.is_a?(AttributeGroup) ? node_error(3087, node, message) : item_error(3087, item, message)
            item.uses.delete_at(index)
          end
        end

        def check_restricted_uses(action, item, base, uses, base_uses, wildcard, base_wildcard)
          base_name = "#{action} #{designation(base)}"
          uses.each do |use|
            corresponding = base_uses.find { |other| other.name == use.name && other.ns == use.ns }
            if corresponding.nil?
              next if base_wildcard&.allows?(use.ns)

              code = 1790
              message = "Neither a matching attribute use, nor a matching wildcard exists in the #{base_name}"
            elsif !use.required && corresponding.required
              code = 1788
              message = "The 'optional' attribute use is inconsistent with the corresponding 'required' attribute use of the #{base_name}"
            elsif !simple_derivation_ok?(use.type, corresponding.type, [])
              code = 1789
              message = "The attribute declaration's #{designation(use.type)} is not validly derived from the corresponding " \
                "#{designation(corresponding.type)} of the attribute declaration in the #{base_name}"
            else
              next
            end
            error(code, item.node, "#{report(item)}, #{report(use)}: #{message}.")
          end
          base_uses.each do |use|
            next if !use.required || uses.any? { |other| other.name == use.name && other.ns == use.ns }

            item_error(1791, item, "A matching attribute use for the 'required' #{designation(use)} of the #{base_name} is missing")
          end
          return if wildcard.nil?

          if base_wildcard.nil?
            item_error(1797, item, "The #{kind_name(item)} has an attribute wildcard, but the #{base_name} does not have one")
          elsif !wildcard.subset?(base_wildcard)
            item_error(1798, item, "The attribute wildcard is not a valid subset of the wildcard in the #{base_name}")
          elsif !base.equal?(ANY_TYPE) && wildcard.process < base_wildcard.process
            item_error(1799, base, "The {process contents} of the attribute wildcard is weaker than the one in the #{base_name}")
          end
        end

        #### complex types

        def fix_complex_type(type)
          return if type.stage >= 2

          type.stage = 2
          base = type.base
          fix_type(base)
          return if base.complex? && base.invalid

          failures = @failures
          if check_source(type, base)
            (type.content == :simple) ? fix_simple_content(type, base) : fix_complex_content(type, base)
            inherit_attributes(type, base)
            check_complex_type(type, base) if @failures == failures
          end
          type.invalid = true if @failures != failures
        end

        def check_source(type, base)
          base_name = component_name(base)
          if type.content != :simple
            return true if base.complex?

            item_error(3076, type, "If using <complexContent>, the base type is expected to be a complex type. The base type '#{base_name}' is a simple type")
            return false
          end
          if base.simple?
            return true if type.extension?

            item_error(
              3076, type, "If using <simpleContent> and <restriction>, the base type must be a complex type. The base type '#{base_name}' is a simple type"
            )
            return false
          end
          return true if base.content == :simple

          if base.content == :mixed && type.restriction? && base.particle.nil? | base.particle&.emptiable?
            return true if type.simple_type

            item_error(
              3076, type, "A <simpleType> is expected among the children of <restriction>, if <simpleContent> is used and the base type " \
                "'#{base_name}' is a complex type"
            )
          elsif type.restriction?
            item_error(
              3076, type, "If <simpleContent> and <restriction> is used, the base type must be a simple type or a complex type with mixed content " \
                "and particle emptiable. The base type '#{base_name}' is none of those"
            )
          else
            item_error(
              3076, type, "If <simpleContent> and <extension> is used, the base type must be a simple type. The base type '#{base_name}' is a complex type"
            )
          end
          false
        end

        def fix_simple_content(type, base)
          if base.simple?
            type.simple_type = base
          elsif type.extension?
            type.simple_type = base.simple_type
          elsif base.simple_type || !type.facets.empty?
            content = SimpleType.new(nil, type.ns, type.node)
            content.base = type.simple_type || base.simple_type
            content.restriction = true
            content.facets = type.facets
            content.facet_set = type.facets.dup
            type.simple_type = content
            fix_type(content.base)
            fix_variety(content)
            fix_simple_type(content)
          end
        end

        def fix_complex_content(type, base)
          particle = type.particle
          group = particle&.term
          dummy = false
          empty = particle.nil? || (group.is_a?(ModelGroup) && group.particles.empty? && (group.kind != :choice || particle.min == 0))
          if empty && type.mixed
            if particle.nil? || group.kind != :sequence
              type.particle = Particle.new(type.node, 1, 1, ModelGroup.new(:sequence, type.node))
            end
            dummy = true
          end
          type.content = (empty && !type.mixed) ? :empty : :elements

          if type.restriction?
            type.content = :mixed if type.content != :empty && type.mixed
          elsif type.content == :empty
            type.content = base.content
            type.particle = base.particle
            type.simple_type = base.simple_type
          else
            type.content = :mixed if type.mixed
            return if base.content == :empty

            all = "model group; 'all' model groups are not allowed to appear inside other model groups"
            if type.particle.term.is_a?(ModelGroup) && type.particle.term.kind == :all
              node_error(
                3091, type.node, "The type has an 'all' model group in its {content type} and thus cannot be derived from a non-empty type, since " \
                  "this would produce a 'sequence' model group containing the 'all' #{all}"
              )
            elsif base.particle&.term.is_a?(ModelGroup) && base.particle.term.kind == :all
              node_error(
                3091, type.node, "A type cannot be derived by extension from a type which has an 'all' model group in its {content type}, since this " \
                  "would produce a 'sequence' model group containing the 'all' #{all}"
              )
            else
              own = (dummy || base.particle.nil?) ? [base.particle].compact : [base.particle, type.particle]
              type.particle = Particle.new(type.node, 1, 1, ModelGroup.new(:sequence, type.node, own))
            end
          end
        end

        def inherit_attributes(type, base)
          prohibitions = type.restriction? ? [] : nil
          expand_uses(type, prohibitions)
          inherited = base.complex? ? base.uses : []
          if type.restriction?
            own = type.uses
            type.uses += inherited.reject do |use|
              prohibitions.any? { |other| other.name == use.name && other.ns == use.ns } ||
                own.any? { |other| other.name == use.name && other.ns == use.ns }
            end
          else
            type.uses += inherited
            if base.complex? && base.wildcard
              if type.wildcard
                type.wildcard = type.wildcard.dup
                type.wildcard.unite(base.wildcard) or error(1794, type.wildcard.node, "The union of the wildcard is not expressible.")
              else
                type.wildcard = base.wildcard
              end
            end
          end
        end

        def check_complex_type(type, base)
          check_uses(type, type.node)
          type.extension? ? check_extension(type, base) : check_restriction(type, base)
        end

        def check_extension(type, base)
          if base.final.include?(:extension)
            return item_error(3063, type, "The 'final' of the base type definition contains 'extension'")
          end
          return if base.simple?
          return if type.simple_type && type.simple_type.equal?(base.simple_type)
          return if type.content == :empty && base.content == :empty

          if type.particle.nil?
            item_error(3063, type, "The content type must specify a particle")
          elsif base.content != :empty && (type.content != base.content || ![:mixed, :elements].include?(type.content))
            item_error(3063, type, "The content type of both, the type and its base type, must either 'mixed' or 'element-only'")
          end
        end

        def check_restriction(type, base)
          if base.simple?
            return node_error(1787, type.node, "The base type must be a complex type")
          elsif base.final.include?(:restriction)
            return node_error(1787, type.node, "The 'final' of the base type definition contains 'restriction'")
          end

          check_restricted_uses("base", type, base, type.uses, base.uses, type.wildcard, base.wildcard)
          return if base.equal?(ANY_TYPE)

          emptiable = base.particle.nil? || base.particle.emptiable?
          case type.content
          when :simple
            if base.content == :simple
              unless simple_derivation_ok?(type.simple_type, base.simple_type, [])
                item_error(
                  1787, type, "The {content type} #{designation(type.simple_type)} is not validly derived from the base type's {content type} " \
                    "#{designation(base.simple_type)}"
                )
              end
            elsif base.content != :mixed || !emptiable
              item_error(1787, type, "The content type of the base type must be either a simple type or 'mixed' and an emptiable particle")
            end
          when :empty
            unless base.content == :empty || ([:elements, :mixed].include?(base.content) && emptiable)
              item_error(
                1787, type, "The content type of the base type must be either empty or 'mixed' (or 'elements-only') and an emptiable particle"
              )
            end
          when :mixed
            if base.content != :mixed
              item_error(1787, type, "If the content type is 'mixed', then the content type of the base type must also be 'mixed'")
            end
          end
        end

        #### elements

        def check_element(decl)
          return if decl.checked

          decl.checked = true
          failures = @failures
          head = decl.head
          if head
            check_element(head)
            circular = head.equal?(decl) ? head : head.head && circular_substitution(head)
            if circular
              item_error(
                3049, circular, "The element declaration '#{component_name(circular)}' defines a circular substitution group to element " \
                  "declaration '#{component_name(head)}'"
              )
            end
            if !decl.type.equal?(head.type) && !XSD.derivation_ok?(decl.type, head.type, head.final)
              item_error(
                3047, decl, "The type definition '#{component_name(decl.type)}' was either rejected by the substitution group affiliation " \
                  "'#{component_name(head)}', or not validly derived from its type definition '#{component_name(head.type)}'"
              )
            end
          end
          check_default(decl) if decl.value
          add_substitute(decl) if @failures == failures
        end

        def circular_substitution(head)
          seen = {}
          decl = head
          while decl.head && !seen[decl]
            return decl if decl.head.equal?(head)

            seen[decl] = true
            decl = decl.head
          end
          nil
        end

        def check_default(decl)
          type = decl.type
          simple = type.simple? ? type : (type.simple_type if type.content == :simple)
          if derived_from?(simple, :ID)
            item_error(
              3048, decl, "The type definition (or type definition's content type) is or is derived from ID; value constraints are not " \
                "allowed in conjunction with such a type definition"
            )
          elsif simple
            check_simple_type(simple, decl.value, normalize: true, node: attribute(decl.node, decl.fixed ? "fixed" : "default"))
          elsif type.content != :mixed || !(type.particle.nil? || type.particle.emptiable?)
            item_error(
              3059, type, "For a string to be a valid default, the type definition must be a simple type or a complex type with mixed content " \
                "and a particle emptiable", type.node
            )
          end
        end

        def add_substitute(decl)
          return if decl.abstract

          seen = {}
          head = decl
          while (head = head.head) && !seen[head]
            seen[head] = true
            next if head.block.include?(:substitution)

            head.substitutes << decl if decl.type.equal?(head.type) || !XSD.substitution_blocked?(decl.type, head)
          end
        end

        def build_model(type)
          return if type.model || ![:elements, :mixed].include?(type.content)

          type.model = ContentModel.new(type.particle)
          return if type.model.deterministic?

          item_error(3070, type, "The content model is not determinist")
        end
      end

      class << self
        def derivation_ok?(type, base, blocked)
          type.simple? ? simple_derivation_ok?(type, base, blocked) : complex_derivation_ok?(type, base, blocked)
        end

        def simple_derivation_ok?(type, base, blocked)
          return true if type.equal?(base)
          return false if type.nil? || base.nil? || blocked.include?(:restriction)

          parent = type.base || ANY_TYPE
          return false if parent.final.include?(:restriction)
          return true if parent.equal?(base)
          return true if !parent.equal?(ANY_TYPE) && simple_derivation_ok?(parent, base, blocked)
          return true if base.simple? && base.builtin == :anySimpleType && (type.list? || type.union?)

          base.simple? && base.union? && base.union_members.any? { |member| simple_derivation_ok?(type, member, blocked) }
        end

        def complex_derivation_ok?(type, base, blocked)
          return true if type.equal?(base)
          return false if blocked.include?(type.derivation)

          parent = type.base
          return true if parent.equal?(base)
          return false if parent.equal?(ANY_TYPE)

          derivation_ok?(parent, base, blocked)
        end

        # Do the element, or the types between, rule out the way in which +type+ derives from the head's?
        def substitution_blocked?(type, head)
          methods = []
          current = type
          until current.nil? || current.equal?(head.type) || current.equal?(ANY_TYPE)
            method = current.simple? ? (:restriction if current.restriction?) : current.derivation
            methods << method if method && !methods.include?(:restriction)
            current = current.base
          end
          blocked = head.block & [:restriction, :extension]
          current = type.base
          while current&.complex?
            blocked |= current.block
            break if current.equal?(head.type) || current.equal?(ANY_TYPE)

            current = current.base
          end
          blocked.any? { |method| methods.include?(method) }
        end
      end
    end
  end
end
