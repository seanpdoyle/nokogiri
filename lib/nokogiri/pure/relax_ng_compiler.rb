# frozen_string_literal: true

module Nokogiri
  module Pure
    # RELAX NG (ISO/IEC 19757-2): the XML syntax, its simplification and its restrictions. The validator
    # is in terms of the patterns of RNG::Patterns.
    module RNG
      NAMESPACE = "http://relaxng.org/ns/structure/1.0"
      DATATYPES = "http://www.w3.org/2001/XMLSchema-datatypes"
      XMLNS = "http://www.w3.org/2000/xmlns"

      # An element of a schema, without foreign elements, comments, white space and <div>
      Item = Struct.new(:name, :node, :attributes, :parent, :children, :text, :ns, :included, :external) do
        def [](attribute) = attributes[attribute]
        def root? = parent.nil?
      end

      # A pattern as written, with the kinds as they are in the full syntax
      Definition = Struct.new(:kind, :node, :name, :names, :content, :data, :grammar, :depth, :attributes, :pattern) do
        def inspect = "#<Definition #{kind} #{name}>"
      end

      Grammar = Struct.new(:parent, :starts, :definitions, :references, :start)

      # Says whether text has a certain type, for one document or, without one, for a schema
      class Checker
        include XSD::SimpleTypeChecker

        attr_accessor :node

        def initialize(doc, node = nil, default_ns = nil)
          @doc = doc
          @node = node
          @default_ns = default_ns
          @ids = {}
        end

        def value(type, text)
          check_simple_type(type, text, report: false, node: @node)
        end

        private

        # The prefix of a QName in a schema may be left out, which means the namespace that the ns
        # attribute gives.
        def lookup_namespace(prefix, node)
          return @default_ns unless prefix || @default_ns.nil? || @default_ns.empty?
          return XML_NS if prefix == "xml"

          href = node&._find_ns(prefix)&._href
          href unless href == ""
        end

        def notation?(_uri, _name) = true

        def entity?(name)
          return true if @doc.nil?

          entity = @doc._entity(name)
          !entity.nil? && entity.etype == XML::EntityDecl::EXTERNAL_GENERAL_UNPARSED
        end

        def claim_id(value, node)
          @doc.nil? || (@ids[value] ||= node).equal?(node)
        end
      end

      class Compiler
        ATTRIBUTE_OWNERS = Ractor.make_shareable({
          "name" => ["element", "attribute", "ref", "parentRef", "param", "define"],
          "type" => ["value", "data"],
          "href" => ["externalRef", "include"],
          "combine" => ["start", "define"],
        })
        REPEATS = { "zeroOrMore" => :zero_or_more, "oneOrMore" => :one_or_more, "optional" => :optional }.freeze
        LISTS = { "choice" => :choice, "group" => :group, "list" => :list }.freeze

        attr_reader :errors, :patterns

        def initialize(options)
          @options = options
          @errors = []
          @failed = false
          @loading = []
          @externals = {}
          @interleaves = []
          @patterns = Patterns.new
        end

        # The pattern for a document, or nil if the schema is not valid
        def compile(doc)
          root = doc.root
          if root.nil? || root._ns&._href != NAMESPACE
            error(1022, nil, "xmlRelaxNGParse: schemas is empty", -1)
            return
          end
          item = simplify(root, nil)
          return if item.nil?

          start = document(item, nil)
          check_start(start) if start
          return if @failed

          @interleaves.each { |interleave| check_interleave(interleave) }
          return if @failed

          start ? pattern(start) : @patterns.not_allowed
        end

        private

        def error(code, node, message, line = node ? node.line : 0)
          @failed = true
          @errors << Pure.error(
            message, domain: Domain::RELAXNGP, code: code, level: ERROR, file: node&.document&._url, line: line,
            path: node && Pure.node_path(node)
          )
          nil
        end

        def item_error(code, item, message) = error(code, item.node, message)

        #### simplification

        def simplify(node, parent, inherited = nil)
          item = Item.new(node._name, node, {}, parent, [], +"")
          read_attributes(item)
          item.ns = item["ns"] || inherited
          return unless load_reference(item)

          add_children(item, node, item.ns)
          override(item) if item.name == "include"
          if ["element", "attribute"].include?(item.name) && (name = item["name"])
            item.ns ||= "" if item.name == "element"
            child = Item.new("name", node, {}, item, [], name)
            child.ns = item["ns"] || ((item.name == "attribute") ? "" : item.ns)
            resolve_name(child)
            item.children.unshift(child)
          elsif item.name == "name"
            resolve_name(item)
          end
          item
        end

        def add_children(item, node, ns)
          node._each_child do |child|
            case child._type
            when T_TEXT, T_CDATA then item.text << child._content
            when T_ENTITY_REF then item.text << child._text_content
            when T_ELEMENT
              if child._ns&._href != NAMESPACE
                if ["name", "value", "param"].include?(item.name)
                  error(1035, child, "element #{item.name} doesn't allow foreign elements")
                end
              elsif child._name == "div"
                div = Item.new("div", child, {}, item)
                read_attributes(div)
                add_children(item, child, div["ns"] || ns)
              else
                part = simplify(child, item, ns)
                item.children << part if part
              end
            end
          end
        end

        def read_attributes(item)
          item.node._attrs&.each do |attr|
            next if attr._ns && attr._ns._href != NAMESPACE

            name = attr._name
            value = attr._value
            item.attributes[name] = value
            if (owners = ATTRIBUTE_OWNERS[name])
              item_error(1034, item, "Attribute #{name} is not allowed on #{item.name}") unless owners.include?(item.name)
            elsif name == "datatypeLibrary"
              next if value.empty?

              if !URIs.valid?(value) then item_error(1050, item, "Attribute #{name} contains invalid URI #{value}")
              else
                item_error(1118, item, "Attribute #{name} URI #{value} is not absolute") unless value.match?(/\A[A-Za-z][A-Za-z0-9+.-]*:/)
                item_error(1117, item, "Attribute #{name} URI #{value} has a fragment ID") if value.include?("#")
              end
            elsif name != "ns"
              item_error(1113, item, "Unknown attribute #{name} on #{item.name}")
            end
          end
        end

        def resolve_name(item)
          prefix, name = item.text.split(":", 2)
          return if name.nil? || prefix.strip.empty? || name.empty?

          ns = item.node._find_ns(prefix.strip)
          return item_error(1097, item, "xmlRelaxNGParse: no namespace for prefix #{prefix}") if ns.nil?

          item.ns = ns._href
          item.text = name
        end

        def load_reference(item)
          return true unless ["externalRef", "include"].include?(item.name)

          href = item["href"]
          return item_error(1052, item, "xmlRelaxNGParse: #{item.name} has no href attribute") if href.nil?

          if item.name == "externalRef"
            return item_error(1041, item, "Incorrect URI for externalRef #{href}") unless URIs.valid?(href)
            return item_error(1041, item, "Fragment forbidden in URI for externalRef #{href}") if href.include?("#")
          end
          base = XInclude.base_uri(item.node) || item.node.document._url
          url = URIs.join(href, base)
          return item_error(1041, item, "Failed to compute URL for #{item.name} #{href}") if url.nil?

          if item.name == "externalRef"
            item.external = load(url, item, "an externalRef") or return item_error(1032, item, "Failed to load externalRef #{url}")
          else
            root = load(url, item, "an Include")
            if root && root.name != "grammar"
              root = item_error(1038, item, "xmlRelaxNG: included document #{url} root is not a grammar")
            end
            return item_error(1043, item, "Failed to load include #{url}") if root.nil?

            item.included = root
            item.external = url
          end
          true
        end

        def load(url, item, kind)
          if @loading.include?(url)
            return error((kind == "an Include") ? 1044 : 1033, nil, "Detected #{kind} recursion for #{url}")
          end

          bytes, code, message = ExternalLoader.fetch(url, @options)
          if bytes.nil?
            @errors << Pure.error(message, domain: Domain::IO, code: code, level: WARNING)
            return item_error(1065, item, "xmlRelaxNG: could not load #{url}")
          end
          doc = TreeBuilder.parse_document(XML::Document, bytes, url, nil, ParseFlags::NOENT | ParseFlags::RECOVER)
          @errors.concat(doc.errors)
          if doc.root.nil? || doc.errors.any? { |e| e.level == FATAL }
            return item_error(1065, item, "xmlRelaxNG: could not load #{url}")
          end

          @loading.push(url)
          root = simplify(doc.root, nil, item.ns)
          @loading.pop
          root
        end

        #### building definitions

        def define(kind, item, content = [])
          Definition.new(kind, item.node, nil, nil, content)
        end

        def document(item, outer)
          return grammar(item, outer) if item.name == "grammar"

          grammar = Grammar.new(outer, [], {}, [])
          @grammar, saved = grammar, @grammar
          start([item], item)
          @grammar = saved
          grammar.start = grammar.starts.first&.last
        end

        def grammar(item, outer)
          grammar = Grammar.new(outer, [], {}, [])
          @grammar, saved = grammar, @grammar
          if item.children.empty?
            error(1037, nil, "grammar has no children")
          else
            grammar_content(item.children)
          end
          first = item.children.first&.node
          if grammar.starts.none? { |_, definition| definition }
            error(1039, first, "Element <grammar> has no <start>")
          else
            grammar.start = combine_starts(grammar)
          end
          grammar.definitions.each { |name, list| combine_definitions(name, list) }
          reported = {}
          grammar.references.each do |reference|
            if (list = grammar.definitions[reference.name])
              reference.data = list.first
            elsif !reported[reference.name]
              reported[reference.name] = true
              error(1101, reference.node, "Reference #{reference.name} has no matching definition")
            end
          end
          @grammar = saved
          grammar.start
        end

        def grammar_content(children)
          children.each do |child|
            case child.name
            when "start"
              child.children.empty? ? item_error(1106, child, "start has no children") : start(child.children, child)
            when "define" then definition(child)
            when "include"
              grammar_content(child.included.children)
              grammar_content(child.children)
            else item_error(1036, child, "grammar has unexpected child #{child.name}")
            end
          end
        end

        def override(item)
          item.children.each do |child|
            case child.name
            when "start"
              unless remove(item.included, "start", nil)
                item_error(1107, item, "xmlRelaxNG: include #{item.external} has a start but not the included grammar")
              end
            when "define"
              if child["name"].nil?
                item_error(1053, item, "xmlRelaxNG: include #{item.external} has define without name")
              elsif !remove(item.included, "define", child["name"].strip)
                item_error(
                  1013, item, "xmlRelaxNG: include #{item.external} has a define #{child["name"].strip} but not the included grammar"
                )
              end
            end
          end
        end

        # Removes what an <include> redefines. Returns whether there was anything to remove.
        def remove(root, kind, name)
          found = false
          root.children.reject! do |child|
            if child.name == "include"
              found |= remove(child.included, kind, name)
              found |= remove(child, kind, name)
              next false
            end
            next false unless child.name == kind && (name.nil? || child["name"]&.strip == name)

            found = true
          end
          found
        end

        def start(children, item)
          @grammar.starts << [item, group_of(patterns_in(children), item)]
          item_error(1105, children[1], "start more than one children") if children.length > 1
        end

        def definition(item)
          name = item["name"]&.strip
          return item_error(1014, item, "define has no name") if name.nil?

          item_error(1049, item, "define name '#{name}' is not an NCName") unless ncname?(name)
          definition = define(:definition, item)
          definition.name = name
          if item.children.empty?
            item_error(1012, item, "define has no children")
          else
            definition.content = patterns_in(item.children)
          end
          definition.data = item["combine"]
          (@grammar.definitions[name] ||= []) << definition
        end

        def ncname?(text) = text.match?(XSD::Lexical::NCNAME)

        def combine_starts(grammar)
          starts = grammar.starts.select(&:last)
          return starts.first.last if grammar.starts.length == 1

          kind = combination(grammar.starts.map { |item, _| item["combine"] }, "<start>", grammar.starts.first.first.node, true)
          join(kind, starts.map(&:last), starts.first.first.node)
        end

        def combine_definitions(name, list)
          return if list.length == 1

          kind = combination(list.map(&:data), name, list.first.node, false)
          parts = list.map { |definition| (definition.content.length == 1) ? definition.content.first : make(:group, definition.node, definition.content) }
          list.first.content = [join(kind, parts, list.first.node)]
        end

        def combination(methods, name, node, start)
          kind = nil
          missing = 0
          methods.each do |method|
            case method
            when nil
              missing += 1
              next if missing == 1

              error(1054, node, start ? "Some <start> element miss the combine attribute" : "Some defines for #{name} needs the combine attribute")
            when "choice", "interleave"
              if kind && kind != method.to_sym
                error(
                  start ? 1104 : 1010, node, "#{start ? name : "Defines for #{name}"} use both 'choice' and 'interleave'"
                )
              end
              kind ||= method.to_sym
            else
              error(1114, node, "#{start ? "<start> uses" : "Defines for #{name} use"} unknown combine value '#{method}''")
            end
          end
          kind || :interleave
        end

        def join(kind, parts, node)
          joined = make(kind, node, parts)
          @interleaves << joined if kind == :interleave
          joined
        end

        def make(kind, node, content) = Definition.new(kind, node, nil, nil, content)

        #### patterns

        def patterns_in(items) = items.filter_map { |item| build(item) }

        def group_of(list, item)
          (list.length > 1) ? make(:group, item.node, list) : list.first
        end

        def build(item)
          case item.name
          when "element" then element(item)
          when "attribute" then attribute(item)
          when "empty"
            item_error(1025, item, "empty: had a child node") unless bare?(item)
            define(:empty, item)
          when "text"
            item_error(1109, item, "text: had a child node") unless bare?(item)
            define(:text, item)
          when "notAllowed"
            item_error(1055, item, "xmlRelaxNGParse: notAllowed element is not empty") unless bare?(item)
            define(:not_allowed, item)
          when *REPEATS.keys then filled(item, REPEATS[item.name])
          when *LISTS.keys then filled(item, LISTS[item.name])
          when "interleave" then interleave(item)
          when "mixed" then mixed(item)
          when "data" then data(item)
          when "value" then value(item)
          when "ref" then reference(item, :reference, @grammar)
          when "parentRef"
            return item_error(1063, item, "Use of parentRef without a parent grammar") if @grammar.parent.nil?

            reference(item, :parent_reference, @grammar.parent)
          when "externalRef"
            external = define(:external, item)
            @externals[item.external.node.document] ||= [document(item.external, nil)]
            content = @externals[item.external.node.document].first
            external.content = [content] if content
            external
          when "grammar" then grammar(item, @grammar)
          else item_error(1115, item, "Unexpected node #{item.name} is not a pattern")
          end
        end

        def bare?(item) = item.children.empty? && item.text.match?(/\A[ \t\n\r]*\z/)

        def filled(item, kind)
          definition = define(kind, item)
          if item.children.empty?
            item_error(1023, item, "Element #{item.name} is empty")
          else
            definition.content = patterns_in(item.children)
          end
          definition
        end

        def interleave(item)
          definition = define(:interleave, item, patterns_in(item.children))
          @interleaves << definition
          item_error(1048, item, "Element interleave is empty") if definition.content.empty?
          definition
        end

        def mixed(item)
          return item_error(1023, item, "Mixed is empty") if item.children.empty?

          content = group_of(patterns_in(item.children), item)
          definition = define(:interleave, item, [define(:text, item), content].compact)
          @interleaves << definition
          definition
        end

        def reference(item, kind, grammar)
          definition = define(kind, item)
          label = (kind == :reference) ? "ref" : "parentRef"
          name = definition.name = item["name"]&.strip
          if name.nil?
            return item_error((kind == :reference) ? 1102 : 1062, item, "#{label} has no name")
          elsif !ncname?(name)
            item_error((kind == :reference) ? 1100 : 1061, item, "#{label} name '#{name}' is not an NCName")
          end
          item_error((kind == :reference) ? 1103 : 1064, item, "#{label} is not empty") unless bare?(item)
          grammar.references << definition
          definition
        end

        def element(item)
          definition = define(:element, item)
          return item_error(1017, item, "xmlRelaxNGParseElement: element has no children") || definition if item.children.empty?

          rest = item.children
          definition.names = names(rest.first, item)
          definition.name = simple_name(definition.names)
          rest = rest.drop(1) if definition.names
          if rest.empty?
            item_error(1020, item, "xmlRelaxNGParseElement: element has no content")
            return definition
          end
          parts = patterns_in(rest)
          definition.attributes, definition.content = parts.partition { |part| part.kind == :attribute }
          definition.data = parts
          definition
        end

        def attribute(item)
          definition = define(:attribute, item)
          if item.children.empty?
            item_error(1004, item, "xmlRelaxNGParseattribute: attribute has no children")
            return definition
          end
          @in_attribute, outer = true, @in_attribute
          rest = item.children
          definition.names = names(rest.first, item)
          definition.name = simple_name(definition.names)
          rest = rest.drop(1) if definition.names
          definition.content = [build(rest.first)].compact if rest.any?
          item_error(1002, item, "attribute has multiple children") if rest.length > 1
          @in_attribute = outer
          definition
        end

        def simple_name(names) = (names && names[0] == :name) ? names[2] : nil

        #### name classes

        def names(item, owner, except = nil)
          case item.name
          when "name"
            name = item.text.strip
            item_error(1019, item, "Element #{owner.name} name '#{name}' is not an NCName") unless ncname?(name)
            ns = item.ns || ""
            if @in_attribute
              item_error(1122, item, "Attribute with namespace '#{ns}' is not allowed") if ns == XMLNS
              item_error(1121, item, "Attribute with QName 'xmlns' is not allowed") if ns == "" && name == "xmlns"
            end
            [:name, ns, name]
          when "anyName"
            if except
              code, kind = (except == :any) ? [1066, "anyName"] : [1084, "nsName"]
              item_error(code, item, "Found #{kind}/except//anyName forbidden construct")
            end
            [:any, excepted(item, :any)]
          when "nsName"
            item_error(1085, item, "Found nsName/except//nsName forbidden construct") if except == :ns
            ns = item.ns || ""
            item_error(1122, item, "Attribute with namespace '#{ns}' is not allowed") if @in_attribute && ns == XMLNS
            [:ns, ns, excepted(item, (except == :any) ? :any : :ns)]
          when "choice"
            item_error(1007, item, "Element choice is empty") if item.children.empty?
            [:choice, item.children.filter_map { |child| names(child, item, except) }]
          else item_error(1006, item, "expecting name, anyName, nsName or choice : got #{item.name}")
          end
        end

        def excepted(item, kind)
          child = item.children.first
          return if child.nil?
          return item_error(1028, child, "Expecting an except node") if child.name != "except"

          item_error(1029, child, "exceptNameClass allows only a single except node") if item.children.length > 1
          return item_error(1027, child, "except has no content") if child.children.empty?

          [:choice, child.children.filter_map { |other| names(other, child, kind) }]
        end

        #### datatypes

        # <div> elements are gone from the items, so this looks at the document
        def datatype_library(item)
          node = item&.node
          while node && node._type == T_ELEMENT
            attr = node._attrs&.find { |candidate| candidate._name == "datatypeLibrary" && candidate._ns.nil? }
            return attr._value if attr

            node = node._parent
          end
        end

        # [library, type name, simple type], where the type is nil if there is none by that name
        def datatype(item, kind, type)
          item_error(1112, item, "#{kind} type '#{type}' is not an NCName") unless ncname?(type)
          library = datatype_library(item)
          library = NAMESPACE if library.nil? || library.empty?
          case library
          when NAMESPACE then found = ["string", "token"].include?(type) && type
          when DATATYPES then found = XSD::BUILTINS[type]
          else
            item_error(1116, item, "Use of unregistered type library '#{library}'")
            return [library, nil]
          end
          item_error(1111, item, "Error type '#{type}' is not exported by type library '#{library}'") unless found
          [library, found || nil]
        end

        def data(item)
          return item_error(1110, item, "data has no type") if item["type"].nil?

          definition = define(:data, item)
          library, type = datatype(item, "data", item["type"].strip)
          definition.name = item["type"].strip
          rest = item.children.dup
          facets = []
          while rest.first&.name == "param"
            param = rest.shift
            if library == NAMESPACE
              item_error(1058, item, "Type library '#{library}' does not allow type parameters")
              rest.shift while rest.first&.name == "param"
            elsif param["name"].nil?
              item_error(1059, item, "param has no name")
            else
              facets << [param["name"].strip, param]
            end
          end
          type = restrict(type, facets) if type && facets.any?
          definition.data = type
          if rest.first&.name == "except"
            except = rest.shift
            item_error(1030, except, "except has no content") if except.children.empty?
            definition.content = [define(:except, except, patterns_in(except.children))]
          end
          item_error(1009, rest.first, "Element data has unexpected content #{rest.first.name}") if rest.any?
          definition
        end

        # A type with the facets, or :none if there is something wrong with them. (libxml2 does not
        # report that either; no value is valid.)
        def restrict(base, facets)
          type = XSD::SimpleType.new(nil, nil, nil)
          type.base = base
          type.variety = base.variety
          type.white_space = base.white_space
          type.facets = facets.map do |name, param|
            facet = XSD::Facet.new(name, param.text, param.node)
            case name
            when "pattern" then facet.regexp = XSD::Pattern.compile(param.text) or return :none
            when "minInclusive", "minExclusive", "maxInclusive", "maxExclusive", "enumeration"
              facet.value = value_of(base, param.text, param.node)
            when "length", "minLength", "maxLength", "totalDigits", "fractionDigits"
              facet.value = param.text.match?(/\A\s*\+?\d+\s*\z/) ? param.text.to_i : XSD::FAIL
            else return :none
            end
            return :none if XSD::FAIL.equal?(facet.value)

            facet
          end
          type.facet_set = type.facets.reject { |facet| ["pattern", "enumeration"].include?(facet.type) }
          type.has_facets = true
          type
        end

        def value(item)
          definition = define(:value, item)
          definition.name = "token"
          type = "token"
          if item["type"]
            definition.name = item["type"].strip
            _, type = datatype(item, "value", definition.name)
          end
          item_error(1108, item, "Expecting a single text value for <value>content") if item.children.any?
          definition.data = [type, item.text, item.ns || ""]
          if type.is_a?(XSD::SimpleType) && XSD::FAIL.equal?(value_of(type, item.text, item.node, item.ns))
            item_error(1051, item, "Value '#{item.text}' is not acceptable for type '#{definition.name}'")
          end
          definition
        end

        def value_of(type, text, node, ns = nil)
          Checker.new(nil, node, ns).value(type, text)
        end

        #### restrictions (section 7 of the specification)

        def check_start(start)
          cycle = find_cycle([start], 0)
          if cycle
            error(1099, cycle.node, "Detected a cycle in #{cycle.name} references")
            return
          end
          return if @failed

          @reduced = {}.compare_by_identity
          start = reduce(start)
          check([start], [:start], nil)
        end

        # Section 4.20 and 4.21: patterns that can never match go away before the restrictions apply.
        def reduce(definition)
          return @reduced[definition] if @reduced.key?(definition)

          @reduced[definition] = definition
          @reduced[definition] = case definition.kind
          when :element
            definition.attributes = definition.attributes&.map { |part| reduce(part) }
            definition.content = definition.content.map { |part| reduce(part) }
            definition
          when :reference, :parent_reference
            reduced = definition.data && reduce(definition.data)
            (reduced&.kind == :not_allowed) ? reduced : definition
          when :choice, :except then reduce_choice(definition)
          when :data
            definition.content = definition.content.map { |part| reduce(part) }.reject { |part| part.kind == :not_allowed }
            definition
          when :optional, :zero_or_more
            definition.content = definition.content.map { |part| reduce(part) }
            never?(definition) ? make(:empty, definition.node, []) : definition
          else reduce_all(definition)
          end
        end

        def reduce_choice(definition)
          definition.content = definition.content.map { |part| reduce(part) }
          return definition if definition.content.empty?

          definition.content = definition.content.reject { |part| part.kind == :not_allowed }
          case definition.content.length
          when 0 then make(:not_allowed, definition.node, [])
          when 1 then (definition.kind == :choice) ? definition.content.first : definition
          else definition
          end
        end

        def reduce_all(definition)
          return definition if definition.content.empty?

          definition.content = definition.content.map { |part| reduce(part) }
          return make(:not_allowed, definition.node, []) if never?(definition)

          if definition.kind == :group || definition.kind == :interleave
            rest = definition.content.reject { |part| part.kind == :empty }
            definition.content = rest.empty? ? definition.content.first(1) : rest
          end
          single = [:group, :interleave, :external].include?(definition.kind) && definition.content.length == 1
          single ? definition.content.first : definition
        end

        def never?(definition) = definition.content.any? { |part| part.kind == :not_allowed }

        def target(definition)
          case definition.kind
          when :reference, :parent_reference then definition.data ? [definition.data] : []
          else (definition.attributes || []) + definition.content
          end
        end

        def find_cycle(list, depth)
          stack = list.map { |definition| [definition, depth, false] }
          active = {}
          until stack.empty?
            definition, level, done = stack.pop
            if [:reference, :parent_reference].include?(definition.kind) && definition.data
              name = definition.data
              if done
                active[name] = :done
                next
              elsif active[name] == :done then next
              elsif active[name] == level then return definition
              elsif active[name] then next
              end
              active[name] = level
              stack << [definition, level, true]
            end
            level += 1 if definition.kind == :element
            target(definition).each { |child| stack << [child, level, false] }
          end
          nil
        end

        FORBIDDEN = {
          reference: [[:data_except, 1076, "data/except//ref"]],
          element: [
            [:data_except, 1070, "data/except//element(ref)"], [:list, 1079, "list//element(ref)"],
            [:attribute, 1068, "attribute//element(ref)"], [:attribute, 1068, "attribute//element(ref)"],
          ],
          attribute: [
            [:attribute, 1067, "attribute//attribute"], [:list, 1078, "list//attribute"],
            [:repeated_group, 1086, "oneOrMore//group//attribute"], [:repeated_interleave, 1087, "oneOrMore//interleave//attribute"],
            [:data_except, 1069, "data/except//attribute"], [:start, 1088, "start//attribute"],
          ],
          one_or_more: [[:data_except, 1075, "data/except//oneOrMore"], [:start, 1094, "start//oneOrMore"]],
          list: [[:list, 1081, "list//list"], [:data_except, 1074, "data/except//list"], [:start, 1093, "start//list"]],
          group: [[:data_except, 1072, "data/except//group"], [:start, 1091, "start//group"]],
          interleave: [
            [:list, 1080, "list//interleave"], [:data_except, 1073, "data/except//interleave"], [:start, 1073, "start//interleave"],
          ],
          data: [[:start, 1089, "start//data"]],
          value: [[:start, 1096, "start//value"]],
          text: [[:list, 1083, "list//text"], [:data_except, 1077, "data/except//text"], [:start, 1095, "start//text"]],
          empty: [[:data_except, 1071, "data/except//empty"], [:start, 1090, "start//empty"]],
        }.tap do |rules|
          rules[:zero_or_more] = rules[:one_or_more]
          rules[:parent_reference] = rules[:reference]
        end.freeze
        private_constant :FORBIDDEN

        # Checks the patterns in +list+ given what they are inside of. Returns the type of their content:
        # :empty, :complex, :simple or :error.
        def check(list, within, parent)
          list.reduce(:empty) do |sum, definition|
            type = check_one(definition, within)
            case parent
            when :interleave then sum
            when :choice then widest(sum, type)
            when :list then :simple
            when :except then (type == :error) ? :error : :simple
            else together(sum, type)
            end
          end
        end

        def together(one, other)
          return :error if one == :error || other == :error
          return other if one == :empty
          return one if other == :empty

          (one == :complex && other == :complex) ? :complex : :error
        end

        def widest(one, other)
          [:error, :simple, :complex, :empty].find { |type| one == type || other == type }
        end

        def check_one(definition, within)
          FORBIDDEN[definition.kind]&.each do |context, code, pattern|
            error(code, definition.node, "Found forbidden pattern #{pattern}") if within.include?(context)
          end

          case definition.kind
          when :reference, :parent_reference
            return :empty if definition.data.nil?

            seen = definition.data
            seen.depth ||= {}
            key = within.sort
            return (seen.depth[key] == :active) ? :complex : seen.depth[key] if seen.depth[key]

            seen.depth[key] = :active
            seen.depth[key] = check(seen.content, within, :group)
          when :element
            check_attributes(definition.attributes.to_a + definition.content, definition)
            unless check(definition.attributes || [], [], :element) == :empty
              error(1015, definition.node, "Element #{definition.name} attributes have a content type error")
            end
            if check(definition.content, [], :element) == :error
              error(1016, definition.node, "Element #{definition.name} has a content type error")
              return :error
            end
            :complex
          when :attribute
            if !within.include?(:repeat) && [:any, :ns].include?(definition.names&.first)
              code, kind = (definition.names.first == :any) ? [1000, "anyName"] : [1056, "nsName"]
              error(code, definition.node, "Found #{kind} attribute without oneOrMore ancestor")
            end
            check(definition.content, within | [:attribute], :attribute)
            :empty
          when :one_or_more, :zero_or_more
            type = check(definition.content, within | [:repeat], definition.kind)
            together(type, type)
          when :list then check(definition.content, within | [:list], :list)
          when :group, :interleave
            inside = within.include?(:repeat) ? within | [:"repeated_#{definition.kind}"] : within
            type = check(definition.content, inside, definition.kind)
            check_attributes(definition.content, definition) if definition.kind == :group
            type
          when :data
            check(definition.content.flat_map(&:content), within | [:data_except], :except)
            :simple
          when :value then :simple
          when :text then :complex
          when :choice then check(definition.content, within, :choice)
          else check(definition.content, within, definition.kind)
          end
        end

        # The definitions of the given kinds in a pattern, not looking inside of elements and attributes
        def collect(definition, kinds, found = [], seen = {}.compare_by_identity)
          return found if seen[definition]

          seen[definition] = true
          if kinds.include?(definition.kind)
            found << definition
          elsif ![:element, :attribute, :data, :list, :value, :text].include?(definition.kind)
            target(definition).each { |child| collect(child, kinds, found, seen) }
          end
          found
        end

        def check_attributes(parts, definition)
          return if @failed

          each_pair(parts.map { |part| collect(part, [:attribute]) }) do |one, other|
            next unless conflict?(one, other)

            error(1040, definition.node, "Attributes conflicts in group")
          end
        end

        def check_interleave(definition)
          contents = definition.content.map { |part| collect(part, [:data, :element, :list, :text, :value]) }
          each_pair(contents) do |one, other|
            error(1021, definition.node, "Element or text conflicts in interleave") if conflict?(one, other)
          end
          each_pair(definition.content.map { |part| collect(part, [:attribute]) }) do |one, other|
            error(1001, definition.node, "Attributes conflicts in interleave") if conflict?(one, other)
          end
        end

        def each_pair(lists)
          lists = lists.reject(&:empty?)
          lists.combination(2) { |one, other| yield one, other }
        end

        def conflict?(one, other)
          one.product(other).any? do |a, b|
            if a.names && b.names then NameClass.overlap?(a.names, b.names)
            else a.kind == :text && b.kind == :text
            end
          end
        end

        #### translation

        def pattern(definition)
          definition.pattern ||= translate(definition)
        end

        def group_pattern(list) = list.reduce(@patterns.empty) { |sum, part| @patterns.group(sum, pattern(part)) }

        def translate(definition)
          content = definition.content
          case definition.kind
          when :empty then @patterns.empty
          when :not_allowed then @patterns.not_allowed
          when :text then @patterns.text
          when :element then @patterns.element(definition.names) { group_pattern(definition.data) }
          when :attribute then @patterns.attribute(definition.names, content.empty? ? @patterns.text : group_pattern(content))
          when :choice, :except then content.reduce(@patterns.not_allowed) { |sum, part| @patterns.choice(sum, pattern(part)) }
          when :interleave then content.reduce(@patterns.empty) { |sum, part| @patterns.interleave(sum, pattern(part)) }
          when :one_or_more then @patterns.one_or_more(group_pattern(content))
          when :zero_or_more then @patterns.choice(@patterns.one_or_more(group_pattern(content)), @patterns.empty)
          when :optional then @patterns.choice(group_pattern(content), @patterns.empty)
          when :list then @patterns.list(group_pattern(content))
          when :reference, :parent_reference then pattern(definition.data)
          when :data then @patterns.data(data_test(definition.data), content.first && pattern(content.first))
          when :value then @patterns.value(value_test(*definition.data, definition.node))
          else group_pattern(content)
          end
        end

        def data_test(type)
          case type
          when "string", "token" then ->(_text, _checker) { true }
          when :none, nil then ->(_text, _checker) { false }
          else ->(text, checker) { !XSD::FAIL.equal?(checker.value(type, text)) }
          end
        end

        def value_test(type, expected, ns, node)
          case type
          when "string" then ->(text, _checker) { text == expected }
          when "token"
            expected = expected.split.join(" ")
            ->(text, _checker) { text == expected || text.split.join(" ") == expected }
          else
            wanted = value_of(type, expected, node, ns)
            lambda do |text, checker|
              actual = checker.value(type, text)
              !XSD::FAIL.equal?(actual) && XSD.equal?(actual, wanted)
            end
          end
        end
      end
    end
  end
end
