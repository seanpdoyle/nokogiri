# frozen_string_literal: true

module Nokogiri
  module Pure
    # XML Inclusions 1.0 (https://www.w3.org/TR/xinclude/).
    class XInclude
      NAMESPACES = ["http://www.w3.org/2001/XInclude", "http://www.w3.org/2003/XInclude"].freeze
      LEGACY_NAMESPACE = "http://www.w3.org/2001/XInclude"
      NOXINCNODE = 1 << 15
      NOBASEFIX = 1 << 18
      MAX_DEPTH = 40
      MAX_URI = 2000

      # Node types of the markers left in place of an <xi:include>
      START = 19
      FINISH = 20

      Reference = Struct.new(:element, :xml, :uri, :fragment, :base, :nodes, :fallback, :expanding, :replace)
      Included = Struct.new(:doc, :expanding)

      class Failed < StandardError; end

      class << self
        def process(node, flags)
          processor = new(node._document, flags)
          return if processor.run(node)

          raise XML::SyntaxError.aggregate(processor.errors) ||
            RuntimeError.new("Could not perform xinclude substitution")
        end

        def element?(node, name)
          node._type == T_ELEMENT && node._name == name && !node._ns.nil? && NAMESPACES.include?(node._ns._href)
        end

        def include_element?(node)
          element?(node, "include")
        end

        # The nodes that an XPointer selects, or another kind of value
        def pointer(fragment, doc)
          allocate.__send__(:pointer, fragment, doc, XPath::Env.new(doc))
        end

        # The base URI according to XML Base. A reference that is not a URI cannot be resolved, while
        # a base that is not one is ignored.
        def base_uri(node)
          result = nil
          current = node
          while current
            document = current._type == T_DOCUMENT || current._type == T_HTML_DOCUMENT
            base = if document then current._url
            elsif current._type == T_ELEMENT && current._attrs
              current._attrs.find { |a| a._name == "base" && a._ns&._href == XML_NS }&._value
            end
            if result && base
              return unless URIs.valid?(result)

              result = URIs.join(result, base) if URIs.valid?(base)
            else
              result ||= base
            end
            break if result && URIs.absolute?(result)

            current = document ? nil : current._parent || node._document
          end
          result.dup
        end
      end

      attr_reader :errors

      def initialize(doc, flags)
        @doc = doc
        @flags = flags
        @errors = []
        @count = 0
        @references = []
        @documents = {}
        @texts = {}
        @depth = 0
        @legacy = false
        @fatal = false
      end

      def run(node)
        node = node.root if node._type == T_DOCUMENT || node._type == T_HTML_DOCUMENT
        return false if node.nil?

        expand_tree(node)
        @count == 0
      end

      private

      def error(node, code, message, str1 = nil)
        return if @fatal

        @count += 1
        line = node&.line
        @errors << Pure.error(
          message, domain: Domain::XINCLUDE, code: code, level: ERROR,
          file: node && node._document._url, line: line, str1: str1
        )
        nil
      end

      def expand_tree(tree)
        first = @references.length
        node = tree
        loop do
          if include_node?(node)
            reference = expand(node)
            reference.replace = true if reference
          elsif node._type == T_ELEMENT && node._first
            node = node._first
            next
          end
          node = node._parent until node.nil? || node.equal?(tree) || node._next
          break if node.nil? || node.equal?(tree)

          node = node._next
        end
        @references[first..].each do |reference|
          substitute(reference) if reference.replace
          reference.replace = false
        end
      end

      # Whether this is a well-formed <xi:include>. Reports misuse of the XInclude namespace.
      def include_node?(node)
        return false unless node._type == T_ELEMENT && node._ns && NAMESPACES.include?(node._ns._href)

        @legacy = true if node._ns._href == LEGACY_NAMESPACE
        if node._name == "include"
          fallbacks = 0
          node._each_child do |child|
            if XInclude.include_element?(child)
              error(node, 1614, "include has an 'include' child", "include")
              return false
            end
            fallbacks += 1 if XInclude.element?(child, "fallback")
          end
          return true if fallbacks < 2

          error(node, 1615, "include has multiple fallback children", "include")
        elsif node._name == "fallback" && !(node._parent && XInclude.include_element?(node._parent))
          error(node, 1616, "fallback is not the child of an 'include'", "fallback")
        end
        false
      end

      def expand(node)
        return if @fatal

        if @depth >= MAX_DEPTH
          error(node, 1600, "maximum recursion depth exceeded")
          @fatal = true
          return
        end
        known = @references.find { |r| r.element.equal?(node) }
        if known
          return known unless known.expanding

          return error(node, 1600, "inclusion loop detected")
        end

        reference = reference_for(node) or return
        @references << reference
        reference.expanding = true
        @depth += 1
        load(reference)
        @depth -= 1
        reference.expanding = false
        reference
      end

      def attribute(node, name)
        node._attrs&.each { |a| return a._value if a._name == name && (a._ns.nil? || NAMESPACES.include?(a._ns._href)) }
        nil
      end

      def reference_for(node)
        fragment = attribute(node, "xpointer")
        href = attribute(node, "href")
        if href.nil?
          return error(node, 1604, "href or xpointer must be present") if fragment.nil?

          href = ""
        elsif href.length > MAX_URI
          return error(node, 1605, "URI too long")
        end
        parse = attribute(node, "parse")
        return error(node, 1601, "invalid value #{parse} for 'parse'", parse) unless [nil, "xml", "text"].include?(parse)
        return error(node, 1605, "invalid value href #{href}", href) unless URIs.valid?(href)

        href, in_href = href.split("#", 2) if href.include?("#")
        if in_href
          unless @legacy
            return error(
              node, 1618, "Invalid fragment identifier in URI #{node["href"]} use the xpointer attribute", node["href"]
            )
          end
          fragment ||= in_href
        end

        xml = parse != "text"
        base = XInclude.base_uri(node)
        uri = href.empty? ? "" : URIs.join(href, base)
        if xml && (uri.empty? || uri == @doc._url) && (fragment.nil? || fragment.empty?)
          return error(node, 1600, "detected a local recursion with no xpointer in #{uri}", uri)
        end

        Reference.new(node, xml, uri, fragment, (@flags & NOBASEFIX == 0) ? base || "" : nil, [], false, false, false)
      end

      def load(reference)
        reference.xml ? load_document(reference) : load_text(reference)
      rescue Failed
        fallback = nil
        reference.element._each_child { |c| fallback ||= (c if XInclude.element?(c, "fallback")) }
        if fallback
          reference.fallback = true
          count = @count
          reference.nodes = copy_children(fallback, reference.base)
          return if @count == count
        end
        error(
          reference.element, 1604, "could not load #{reference.uri}, and no fallback was found", reference.uri
        )
      end

      def fetch(uri)
        bytes, code, message = ExternalLoader.fetch(uri, @flags)
        return bytes if bytes

        level = (code == 1543) ? ERROR : WARNING
        @errors << Pure.error(message, domain: Domain::IO, code: code, level: level, str1: uri)
        raise Failed
      end

      def load_document(reference)
        doc = document(reference)
        if reference.fragment.nil?
          root = doc.root
          if root.nil?
            error(reference.element, 1, "document without root")
            raise Failed
          end
          copy = root._copy(@doc, 1)
          fix_base(root, copy, reference.base)
          reference.nodes = [copy]
        else
          reference.nodes = select(doc, reference).flat_map do |node|
            node = node.root if node._type == T_DOCUMENT || node._type == T_HTML_DOCUMENT
            node ? copy(node, reference.base) : []
          end
        end
      end

      def document(reference)
        uri = reference.uri
        return @doc if uri.empty? || uri == @doc._url

        if (known = @documents[uri])
          if known.expanding
            error(reference.element, 1600, "inclusion loop detected")
            raise Failed
          end
          raise Failed if known.doc.nil?

          return known.doc
        end

        flags = @flags | ParseFlags::DTDLOAD | ParseFlags::RECOVER
        flags |= ParseFlags::NOENT if reference.fragment
        known = @documents[uri] = Included.new(nil, false)
        doc = TreeBuilder.parse_document(
          XML::Document, fetch(uri), uri, nil, flags & ~(ParseFlags::NOERROR | ParseFlags::NOWARNING)
        )
        errors = doc.errors
        well_formed = errors.none? { |e| e.level == FATAL }
        errors = errors.reject { |e| e.level == WARNING } if @flags & ParseFlags::NOWARNING != 0
        errors = errors.select { |e| e.level == WARNING } if @flags & ParseFlags::NOERROR != 0
        @errors.concat(errors)
        raise Failed unless well_formed

        known.doc = doc
        merge_entities(doc)
        known.expanding = true
        expand_document(doc)
        known.expanding = false
        doc
      end

      def expand_document(doc)
        outer_doc = @doc
        outer_references = @references
        @doc = doc
        @references = []
        root = doc.root
        expand_tree(root) if root
      ensure
        @doc = outer_doc
        @references = outer_references
      end

      # Entities that the included nodes may refer to have to be known in the including document.
      def merge_entities(from)
        entities = [from._int_subset, from._ext_subset].compact.flat_map do |dtd|
          dtd._entities&.values || []
        end
        return if entities.empty?

        root = @doc.root or return
        @doc._create_int_subset(root._name, nil, nil) if @doc._int_subset.nil?
        entities.each do |entity|
          known = @doc._entity(entity._name)
          if known.nil?
            @doc.create_entity(entity._name, entity._entity_type, entity._external_id, entity._system_id, entity._content)
          elsif entity._entity_type == 3 && (known._entity_type != 3 || known._system_id != entity._system_id)
            error(entity, 1602, "mismatch in redefinition of entity #{entity._name}", entity._name)
          end
        end
      end

      # The nodes an XPointer (https://www.w3.org/TR/xptr-framework/) identifies
      def select(doc, reference)
        fragment = reference.fragment
        env = XPath::Env.new(doc)
        result = pointer(fragment, doc, env)
        return [] unless result.is_a?(Array)

        result.reject do |node|
          kind = case node._type
          when T_ATTRIBUTE then "an attribute"
          when 18 then "a namespace"
          when T_ELEMENT, T_TEXT, T_CDATA, T_ENTITY_REF, T_PI, T_COMMENT, T_DOCUMENT, T_HTML_DOCUMENT then nil
          else "unexpected nodes"
          end
          error(reference.element, 1613, "XPointer selects #{kind}: ##{fragment}", fragment) if kind
          kind
        end
      rescue XML::XPath::SyntaxError => e
        @errors << e
        error(reference.element, 1612, "XPointer evaluation failed: ##{fragment}", fragment)
        raise Failed
      end

      def pointer(fragment, doc, env)
        return elements_by_id(doc, fragment) unless fragment.match?(/[(\/]/)
        return child_sequence(fragment, doc) unless fragment.include?("(")

        rest = fragment
        until rest.empty?
          scheme = rest[/\A\s*[\w:.-]+(?=\()/] or raise XPath::Failure, 1216
          rest = rest[scheme.length..]
          depth = 0
          finish = rest.each_char.with_index do |c, i|
            depth += 1 if c == "("
            depth -= 1 if c == ")"
            break i if depth == 0
          end
          raise XPath::Failure, 1216 unless finish.is_a?(Integer)

          data = rest[1...finish]
          rest = rest[(finish + 1)..].lstrip
          case scheme.strip
          when "xmlns"
            prefix, uri = data.split("=", 2)
            env.namespaces[prefix.strip] = uri.to_s.strip
          when "xpointer"
            result = XPath.evaluate(data, env, doc)
            return result unless result.is_a?(Array) && result.empty?
          when "element"
            result = child_sequence(data, doc)
            return result unless result.empty?
          end
        end
        []
      end

      def elements_by_id(doc, id)
        XPath.elements_by_id(XPath::Env.new(doc), doc, id)
      end

      # "/1/2" is the second child element of the document element
      def child_sequence(data, doc)
        id, *steps = data.split("/")
        node = (id.nil? || id.empty?) ? doc : elements_by_id(doc, id).first
        steps.each do |step|
          break if node.nil?

          position = Integer(step, 10, exception: false) or raise XPath::Failure, 1216
          child = node._first
          while child
            position -= 1 if child._type == T_ELEMENT
            break if position == 0

            child = child._next
          end
          node = child
        end
        node ? [node] : []
      end

      def load_text(reference)
        uri = reference.uri
        if uri.empty?
          error(reference.element, 1607, "text serialization of document not available")
          raise Failed
        end
        text = @texts[uri] ||= begin
          label = attribute(reference.element, "encoding")
          encoding = Encoding::UTF_8
          if label
            encoding = Encodings.find(label)
            if encoding.nil?
              error(reference.element, 1610, "encoding #{label} not supported", label)
              raise Failed
            end
          end
          bytes = fetch(uri)
          bytes = bytes.byteslice(3..) if encoding == Encoding::UTF_8 && bytes.byteslice(0, 3) == "\xEF\xBB\xBF".b
          str, replaced = Encodings.to_utf8(bytes, Encodings.resolve_utf16(encoding, bytes))
          if replaced || str.match?(Chars::INVALID)
            error(reference.element, 1608, "#{uri} contains invalid char", uri)
            raise Failed
          end
          str
        end
        reference.nodes = [Pure.new_text(text.dup, @doc)]
      end

      # A copy of the node for the including document, with includes in it expanded. Returns a list
      # because an include can expand to any number of nodes.
      def copy(node, base, parent = nil)
        if XInclude.include_element?(node)
          nested = expand(node) or return []
          return nested.nodes.map do |n|
            n._copy(@doc, 1, parent).tap { |c| fix_base(n, c, base) }
          end
        end
        return [] if node._type == T_DTD

        result = node._copy(@doc, (node._type == T_ELEMENT) ? 2 : 1, parent)
        fix_base(node, result, base)
        if node._type == T_ELEMENT
          copy_children(node, nil, result).each { |child| result._append(child) }
        end
        [result]
      end

      def copy_children(node, base, parent = nil)
        nodes = []
        node._each_child { |child| nodes.concat(copy(child, base, parent)) }
        nodes
      end

      # An element that moves to a place with another base URI needs an xml:base attribute.
      def fix_base(node, copy, target)
        return if target.nil? || node._type != T_ELEMENT

        base = XInclude.base_uri(node)
        relative = (base && base != target) ? relative_uri(base, target) : nil
        existing = copy._attrs&.find { |a| a._name == "base" && a._ns&._href == XML_NS }
        if relative&.include?("/")
          if existing then existing._value = relative
          else copy._add_attr(Pure.new_attr("base", relative, @doc, @doc._xml_ns))
          end
        else
          existing&._detach
        end
      end

      def relative_uri(uri, base)
        from = URIs::PARTS.match(base)
        to = URIs::PARTS.match(uri)
        return uri if from[1] != to[1] || from[2] != to[2]

        source = from[3].split("/", -1)[0...-1]
        target = to[3].split("/", -1)
        common = 0
        common += 1 while common < source.length && common < target.length - 1 && source[common] == target[common]
        (([".."] * (source.length - common)) + target[common..]).join("/") + uri[(to.end(3))..]
      end

      def substitute(reference)
        element = reference.element
        parent = element._parent or return
        nodes = reference.nodes
        reference.nodes = []
        if parent._type != T_ELEMENT && nodes.count { |n| n._type == T_ELEMENT } != 1
          many = nodes.any? { |n| n._type == T_ELEMENT }
          return error(
            element, 1611, "XInclude error: would result in #{many ? "multiple root nodes" : "no root node"}"
          )
        end

        nodes.each { |node| parent._insert_before(node, element) }
        if @flags & NOXINCNODE != 0
          element._detach
        else
          mark(element, nodes, parent)
        end
        @doc._touch
      end

      # The <xi:include> stays in the tree, followed by its replacement and an end marker, but it is
      # neither serialized nor visible to XPath.
      def mark(element, nodes, parent)
        element._each_child(&:_detach)
        marker = XML::Node.allocate
        marker._setup(FINISH, @doc)
        marker._name = element._name
        marker._ns = element._ns
        parent._insert_after(marker, element)
        nodes.each do |node|
          node._detach
          parent._insert_before(node, marker)
        end
        element._type = START
      end
    end
  end
end
