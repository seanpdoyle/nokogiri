# frozen_string_literal: true

module Nokogiri
  module Pure
    XML_NS = "http://www.w3.org/XML/1998/namespace"
    XMLNS_NS = "http://www.w3.org/2000/xmlns/"
    XHTML_NS = "http://www.w3.org/1999/xhtml"

    T_ELEMENT = 1
    T_ATTRIBUTE = 2
    T_TEXT = 3
    T_CDATA = 4
    T_ENTITY_REF = 5
    T_PI = 7
    T_COMMENT = 8
    T_DOCUMENT = 9
    T_DOCTYPE = 10
    T_FRAGMENT = 11
    T_HTML_DOCUMENT = 13
    T_DTD = 14
    T_ELEMENT_DECL = 15
    T_ATTRIBUTE_DECL = 16
    T_ENTITY_DECL = 17
    T_XINCLUDE_START = 19
    T_XINCLUDE_END = 20

    PREDEFINED_ENTITIES = { "lt" => "<", "gt" => ">", "amp" => "&", "quot" => '"', "apos" => "'" }.freeze

    class << self
      # Same contract as StringValueCStr: coerce with to_str, refuse NUL bytes, treat as UTF-8.
      def cstr(value)
        str = String.try_convert(value)
        raise TypeError, "no implicit conversion of #{describe(value)} into String" unless str
        raise ArgumentError, "string contains null byte" if str.include?("\0".encode(str.encoding))

        utf8(str)
      end

      def utf8(str)
        return str if str.encoding == Encoding::UTF_8

        str.dup.force_encoding(Encoding::UTF_8)
      end

      # Objects made with +allocate+ are not usable.
      def initialized!(node)
        raise "Uninitialized #{node.class} struct (null data pointer)" if node._type.nil?
      end

      def check_string(value)
        return if value.is_a?(String)

        raise TypeError, "wrong argument type #{describe(value)} (expected String)"
      end

      def describe(value)
        case value
        when nil, true, false then value.inspect
        else value.class.to_s
        end
      end

      def split_qname(name)
        idx = name.index(":")
        return [nil, name] if idx.nil? || idx == 0 || idx == name.length - 1

        [name[0, idx], name[(idx + 1)..]]
      end

      SPECIAL = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;", "\r" => "&#13;" }.freeze
      def encode_special_chars(str)
        str.gsub(/[&<>"\r]/, SPECIAL)
      end

      def construct(klass, type, doc)
        node = klass.allocate
        node._setup(type, doc)
        node
      end

      def decorated(node, doc)
        doc.decorate(node) if doc._decorated?
        node
      end

      def new_text(content, doc)
        node = XML::Text.allocate
        node._setup_text(T_TEXT, doc, content)
        doc._decorated? ? decorated(node, doc) : node
      end

      def new_char_data(klass, type, content, doc)
        node = klass.allocate
        node._setup_text(type, doc, content)
        decorated(node, doc)
      end

      def new_element(name, doc, klass = XML::Element)
        node = klass.allocate
        node._setup_named(T_ELEMENT, doc, name)
        doc._decorated? ? decorated(node, doc) : node
      end

      def new_attr(name, value, doc, ns = nil)
        node = XML::Attr.allocate
        node._setup_attr(doc, name, value, ns)
        doc._decorated? ? decorated(node, doc) : node
      end

      def new_entity_ref(name, doc)
        node = XML::EntityReference.allocate
        node._setup_named(T_ENTITY_REF, doc, name)
        decorated(node, doc)
      end

      # Expand the entity and character references in an already-escaped string into child nodes.
      def nodes_from_escaped(str, doc)
        return [] if str.empty?
        return [new_text(+str, doc)] unless str.include?("&")

        nodes = []
        buf = +""
        str.scan(/[^&]+|&#x\h+;|&#\d+;|&[^;&\s<]+;|&/) do |tok|
          if tok.start_with?("&#x") && tok.end_with?(";")
            buf << char_from_code(tok[3..-2].to_i(16))
          elsif tok.start_with?("&#") && tok.end_with?(";")
            buf << char_from_code(tok[2..-2].to_i)
          elsif tok.length > 2 && tok.start_with?("&")
            name = tok[1..-2]
            if (chr = PREDEFINED_ENTITIES[name])
              buf << chr
            else
              nodes << new_text(buf, doc) unless buf.empty?
              buf = +""
              nodes << new_entity_ref(name, doc)
            end
          elsif tok != "&"
            buf << tok
          end
        end
        nodes << new_text(buf, doc) unless buf.empty?
        nodes
      end

      def char_from_code(code)
        return "" if code == 0 || code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF)

        [code].pack("U")
      end
    end
  end

  module XML
    class Namespace
      class << self
        undef_method :new
        undef_method :allocate

        def _new(prefix, href, document)
          ns = Class.instance_method(:allocate).bind_call(self)
          ns._setup(prefix, href, document)
          ns
        end
      end

      attr_reader :_prefix, :_href

      def _setup(prefix, href, document)
        @_prefix = prefix
        @_href = href
        @document = document if document
      end

      def _reown(document)
        @document = document
      end

      def _expose
        self
      end

      def prefix
        @_prefix&.dup
      end

      def href
        @_href&.dup
      end
    end

    class Node
      class << self
        def new(*args, &block)
          raise ArgumentError, "wrong number of arguments (given #{args.length}, expected 2+)" if args.length < 2

          name, document_node = args
          unless document_node.is_a?(Node)
            raise ArgumentError, "document must be a Nokogiri::XML::Node"
          end

          unless document_node.is_a?(Document)
            warn(
              "Passing a Node as the second parameter to Node.new is deprecated. Please pass a Document instead, " \
                "or prefer an alternative constructor like Node#add_child. This will become an error in Nokogiri v1.17.0.",
              uplevel: 1, category: :deprecated,
            )
          end

          doc = document_node.document
          klass = equal?(Node) ? Element : self
          node = klass.allocate
          node._setup_named(Pure::T_ELEMENT, doc, Pure.cstr(name).dup)
          doc.decorate(node) if doc._decorated?
          node.send(:initialize, *args)
          yield node if block
          node
        end
      end

      # Raw structure. These readers and writers never copy and never maintain invariants, so they
      # are for the engine's own use.
      attr_accessor :_type, :_name, :_parent, :_next, :_prev, :_last, :_attrs, :_ns, :_nsdefs, :_content, :_line, :_ghost
      attr_writer :_first, :_document

      attr_reader :_first

      def _document
        @document
      end

      def _setup(type, doc)
        @document = doc
        @_type = type
        @_parent = @_next = @_prev = @_first = @_last = nil
      end

      def _setup_named(type, doc, name)
        @document = doc
        @_type = type
        @_parent = @_next = @_prev = @_first = @_last = nil
        @_name = name
        @_attrs = @_ns = @_nsdefs = nil
        @_line = 0
      end

      def _setup_text(type, doc, content)
        @document = doc
        @_type = type
        @_parent = @_next = @_prev = nil
        @_content = content
        @_line = 0
      end

      # --- tree plumbing -------------------------------------------------------------------------

      # Append +node+ without checks. +node+ must be unlinked and belong to the same document.
      def _append(node)
        node._parent = self
        if (last = @_last)
          last._next = node
          node._prev = last
        else
          @_first = node
        end
        @_last = node
      end

      def _insert_before(node, ref)
        return _append(node) if ref.nil?

        prev = ref._prev
        node._parent = self
        node._prev = prev
        node._next = ref
        ref._prev = node
        if prev
          prev._next = node
        else
          @_first = node
        end
        node
      end

      def _insert_after(node, ref)
        _insert_before(node, ref._next)
      end

      def _detach
        parent = @_parent
        if parent
          if @_prev
            @_prev._next = @_next
          elsif parent._first.equal?(self)
            parent._first = @_next
          end
          if @_next
            @_next._prev = @_prev
          elsif parent._last.equal?(self)
            parent._last = @_prev
          end
          parent._forget_child(self) if @_type == Pure::T_DTD
        else
          @_prev._next = @_next if @_prev
          @_next._prev = @_prev if @_next
        end
        @_parent = @_next = @_prev = nil
        @document._touch
        self
      end

      def _forget_child(_node)
      end

      def _each_child
        child = _first
        while child
          nxt = child._next
          yield child
          child = nxt
        end
      end

      # Pre-order traversal of descendants, without recursion.
      def _each_descendant
        node = _first
        while node
          yield node
          if (child = (node._type == Pure::T_ELEMENT) ? node._first : nil)
            node = child
          else
            until (nxt = node._next)
              node = node._parent
              return if node.nil? || node.equal?(self)
            end
            node = nxt
          end
        end
      end

      # Called when a node is handed to an application; only text nodes care.
      def _expose
        self
      end

      def _set_document_deep(doc)
        return if @document.equal?(doc)

        _set_document(doc)
        _each_descendant { |n| n._set_document(doc) }
      end

      def _set_document(doc)
        @document = doc
        # libxml2 moves nodes between documents by copying them, which only keeps the lines of elements
        @_line = 0 if @_line && @_type != Pure::T_ELEMENT
        @_attrs&.each { |a| a._set_document(doc) }
        @_nsdefs&.each { |ns| ns._reown(doc) }
      end

      # --- namespaces ----------------------------------------------------------------------------

      def _find_ns(prefix)
        return @document._xml_ns if prefix == "xml"

        node = self
        while node
          if node._type == Pure::T_ELEMENT
            node._nsdefs&.each { |ns| return ns if ns._prefix == prefix && ns._href }
            if !node.equal?(self) && (ns = node._ns) && ns._prefix == prefix
              return ns
            end
          end
          node = node._parent
        end
        nil
      end

      def _find_ns_by_href(href, attribute: false)
        return @document._xml_ns if href == Pure::XML_NS

        node = self
        while node
          if node._type == Pure::T_ELEMENT
            node._nsdefs&.each do |ns|
              next unless ns._href == href
              next if attribute && ns._prefix.nil?
              return ns if _find_ns(ns._prefix).equal?(ns)
            end
          end
          node = node._parent
        end
        nil
      end

      def _define_ns(prefix, href)
        return if prefix == "xml"
        return if @_nsdefs&.any? { |ns| ns._prefix == prefix }

        ns = Namespace._new(prefix, href, @document)
        (@_nsdefs ||= []) << ns
        ns
      end

      # --- attributes ----------------------------------------------------------------------------

      def _attr(name)
        @_attrs&.each { |a| return a if a._name == name }
        nil
      end

      def _attr_ns(name, href)
        @_attrs&.each do |a|
          next unless a._name == name

          ns = a._ns
          return a if href.nil? ? ns.nil? : (ns && ns._href == href)
        end
        nil
      end

      # Value of the attribute with this name and no namespace, or nil. Never copies.
      def _attr_value(name)
        @_attrs&.each { |a| return a._value if a._name == name && a._ns.nil? }
        nil
      end

      def _add_attr(attr)
        attr._parent = self
        if (list = @_attrs)
          prev = list.last
          if prev
            prev._next = attr
            attr._prev = prev
          end
          list << attr
        else
          @_attrs = [attr]
        end
        attr
      end

      def _set_attr(name, ns, value)
        existing = _attr_ns(name, ns&._href)
        if existing
          existing._ns = ns
          existing._value = value
          return existing
        end
        _add_attr(Pure.new_attr(name, value, @document, ns))
      end

      def _delete_attr(attr)
        @_attrs.delete_if { |a| a.equal?(attr) }
        attr._prev._next = attr._next if attr._prev
        attr._next._prev = attr._prev if attr._next
        attr._next = attr._prev = attr._parent = nil
        @_attrs = nil if @_attrs.empty?
      end

      # --- copying -------------------------------------------------------------------------------

      def _copy(doc, level, target_parent = nil)
        copy = self.class.allocate
        _copy_onto(copy, doc, level, target_parent)
        copy
      end

      # Fill in the freshly allocated +copy+ with this node's data.
      def _copy_onto(copy, doc, level, target_parent = nil)
        _shallow_onto(copy, doc, level, target_parent)
        return copy if level != 1 || (@_type != Pure::T_ELEMENT && @_type != Pure::T_FRAGMENT)

        src = @_first
        dst_parent = copy
        root = self
        while src
          dup = Pure.engine_class(src).allocate
          src._shallow_onto(dup, doc, 1, dst_parent)
          dst_parent._append(dup)
          if src._type == Pure::T_ELEMENT && src._first
            src = src._first
            dst_parent = dup
          else
            until (nxt = src._next)
              src = src._parent
              break if src.equal?(root)

              dst_parent = dst_parent._parent
            end
            src = nxt
          end
        end
        copy
      end

      def _shallow_onto(copy, doc, level, target_parent)
        copy._setup(@_type, doc)
        copy._name = @_name
        copy._content = @_content.is_a?(String) ? @_content.dup : @_content
        copy._line = (@_type == Pure::T_ELEMENT) ? @_line : 0
        return Pure.decorated(copy, doc) if level == 0 || @_type != Pure::T_ELEMENT

        copy._parent = target_parent # makes in-scope lookups work before the node is linked
        copy._nsdefs = @_nsdefs&.map { |ns| Namespace._new(ns._prefix, ns._href, doc) }
        copy._ns = Pure.translate_ns(@_ns, copy, self, attribute: false) if @_ns
        if @_attrs
          @_attrs.each do |a|
            dup = Pure.engine_class(a).allocate
            a._attr_onto(dup, doc)
            copy._add_attr(dup)
            dup._ns = Pure.translate_ns(a._ns, copy, self, attribute: true) if a._ns
            Pure.decorated(dup, doc)
          end
        end
        copy._parent = nil
        Pure.decorated(copy, doc)
      end

      # --- public native API ---------------------------------------------------------------------

      def add_namespace_definition(prefix, href)
        prefix = Pure.cstr(prefix) unless prefix.nil?
        ns = _find_ns(prefix)
        element = self
        unless ns
          element = @_parent if @_type != Pure::T_ELEMENT
          href = Pure.cstr(href)
          ns = element&._define_ns(prefix&.dup, href.dup)
        end
        return unless ns

        @_ns = ns if prefix.nil? || !equal?(element)
        ns
      end

      def attribute(name)
        _attr(Pure.cstr(name))
      end

      def attribute_nodes
        @_attrs ? @_attrs.dup : []
      end

      def attribute_with_ns(name, namespace)
        _attr_ns(Pure.cstr(name), namespace.nil? ? nil : Pure.cstr(namespace))
      end

      def blank?
        return false unless @_type == Pure::T_TEXT || @_type == Pure::T_CDATA

        @_content.nil? || !@_content.match?(/[^\x20\t\r\n]/)
      end

      def child
        _first&._expose
      end

      def children
        list = []
        child = _first
        while child
          list << child
          child = child._next
        end
        NodeSet._wrap(list, @document)
      end

      def content
        case @_type
        when Pure::T_TEXT, Pure::T_CDATA, Pure::T_COMMENT, Pure::T_PI
          (@_content || "").dup
        when Pure::T_ENTITY_REF
          _entity_text
        when Pure::T_DTD, Pure::T_ELEMENT_DECL, Pure::T_ATTRIBUTE_DECL, Pure::T_XINCLUDE_START, Pure::T_XINCLUDE_END
          nil
        else
          _text_content
        end
      end

      def _text_content
        first = @_first
        return +"" unless first
        # by far the most common shape: a single text child
        return first._content.dup if first._next.nil? && first._type == Pure::T_TEXT

        buf = +""
        _each_descendant do |node|
          case node._type
          when Pure::T_TEXT, Pure::T_CDATA then buf << node._content
          when Pure::T_ENTITY_REF then buf << node._entity_text
          end
        end
        buf
      end

      def _entity_text
        entity = @document._entity(@_name)
        return PREDEFINED_TEXT[@_name] || +"" unless entity

        Pure.entity_text(entity, @document)
      end
      PREDEFINED_TEXT = Pure::PREDEFINED_ENTITIES
      private_constant :PREDEFINED_TEXT

      def create_internal_subset(name, external_id, system_id)
        doc = document
        raise "Document already has an internal subset" if doc._int_subset

        doc._create_int_subset(
          name && Pure.cstr(name).dup,
          external_id && Pure.cstr(external_id).dup,
          system_id && Pure.cstr(system_id).dup,
        )
      end

      def create_external_subset(name, external_id, system_id)
        doc = document
        raise "Document already has an external subset" if doc._ext_subset

        doc._ext_subset = DTD._new(
          doc,
          name && Pure.cstr(name).dup,
          external_id && Pure.cstr(external_id).dup,
          system_id && Pure.cstr(system_id).dup,
        )
      end

      def data_ptr?
        !@_type.nil?
      end

      attr_reader :document

      def element_children
        list = []
        child = _first
        while child
          list << child if child._type == Pure::T_ELEMENT
          child = child._next
        end
        NodeSet._wrap(list, @document)
      end

      def encode_special_chars(string)
        Pure.encode_special_chars(Pure.cstr(string))
      end

      def external_subset
        document._ext_subset
      end

      def internal_subset
        document._int_subset
      end

      def first_element_child
        child = _first
        child = child._next while child && child._type != Pure::T_ELEMENT
        child
      end

      def last_element_child
        child = _last
        child = child._prev while child && child._type != Pure::T_ELEMENT
        child
      end

      def key?(attribute)
        !_attr(Pure.cstr(attribute)).nil?
      end

      def namespaced_key?(attribute, namespace)
        !attribute_with_ns(attribute, namespace).nil?
      end

      def lang
        node = self
        while node
          attr = node._attr_ns("lang", Pure::XML_NS)
          return attr._value.dup if attr

          node = node._parent
        end
        nil
      end

      def lang=(lang)
        _set_attr("lang", @document._xml_ns, Pure.cstr(lang).dup) if @_type == Pure::T_ELEMENT
      end

      # Kinds of nodes that do not record a line are placed by what surrounds them.
      def line
        node = self
        5.times do
          type = node._type
          return node._line || 0 if type == Pure::T_ELEMENT || type == Pure::T_TEXT || type == Pure::T_COMMENT || type == Pure::T_PI

          before = node._prev
          node = if before && [Pure::T_ELEMENT, Pure::T_TEXT, Pure::T_COMMENT, Pure::T_PI].include?(before._type) then before
          elsif node._parent && node._parent._type == Pure::T_ELEMENT then node._parent
          else return -1
          end
        end
        -1
      end

      def line=(number)
        @_line = Integer(number)
      end

      def namespace
        @_ns
      end

      def namespace_definitions
        @_nsdefs ? @_nsdefs.dup : []
      end

      def namespace_scopes
        scopes = []
        seen = {}
        node = self
        while node
          if node._type == Pure::T_ELEMENT
            node._nsdefs&.each do |ns|
              next if seen[ns._prefix]

              seen[ns._prefix] = true
              scopes << ns
            end
          end
          node = node._parent
        end
        scopes
      end

      def native_content=(content)
        if @_ghost
          @_ghost.native_content = content
          return
        end

        str = Pure.cstr(content)
        case @_type
        when Pure::T_TEXT, Pure::T_CDATA, Pure::T_COMMENT, Pure::T_PI
          @_content = str.dup
        when Pure::T_ELEMENT, Pure::T_FRAGMENT
          _each_child(&:_detach)
          Pure.nodes_from_escaped(str, @document).each { |n| _append(n) }
        end
        @document._touch
      end

      def next_sibling
        @_next&._expose
      end

      def previous_sibling
        @_prev&._expose
      end

      def next_element
        node = @_next
        node = node._next while node && node._type != Pure::T_ELEMENT
        node
      end

      def previous_element
        node = @_prev
        node = node._prev while node && node._type != Pure::T_ELEMENT
        node
      end

      def node_name
        case @_type
        when Pure::T_TEXT then +"text"
        when Pure::T_COMMENT then +"comment"
        when Pure::T_CDATA then +"#cdata-section"
        else @_name&.dup
        end
      end

      def node_name=(name)
        @_name = Pure.cstr(name).dup
        @document._touch
      end

      def node_type
        @_type
      end

      def parent
        @_parent
      end

      def path
        Pure.node_path(self) || "?"
      end

      def pointer_id
        (@_ghost || self).__id__
      end

      def unlink
        return tap { @_ghost.unlink } if @_ghost

        _detach
      end

      protected

      def initialize_copy_with_args(other, level, new_parent_doc)
        raise TypeError, "argument must be a kind of Nokogiri::XML::Node" unless other.is_a?(Node)

        @_attrs = @_ns = @_nsdefs = @_ghost = nil
        other._copy_onto(self, new_parent_doc, Integer(level))
        self
      end

      def safe_process_xinclude(flags)
        raise "cannot process XInclude on an unlinked <xi:include> node" if @_parent.nil?

        copy = _copy(@document, 1, @_parent)
        @_parent._insert_before(copy, self)
        _detach
        Pure::XInclude.process(copy, flags)
        nil
      end

      private

      def initialize_copy(_other)
        # everything is handled by initialize_copy_with_args
      end

      def add_child_node(node)
        Pure::Reparent.call(self, node, :child)
      end

      def add_next_sibling_node(node)
        Pure::Reparent.call(self, node, :next)
      end

      def add_previous_sibling_node(node)
        Pure::Reparent.call(self, node, :previous)
      end

      def replace_node(node)
        Pure::Reparent.call(self, node, :replace)
      end

      def compare(other)
        Pure.compare_nodes(self, other)
      end

      def get(name)
        return if name.nil?

        name = Pure.cstr(name)
        if (idx = name.index(":"))
          ns = _find_ns(name[0, idx])
          attr = ns ? _attr_ns(name[(idx + 1)..], ns._href) : _attr(name)
          attr&._value&.dup
        else
          _attr_value(name)&.dup
        end
      end

      def set(name, value)
        return if @_type != Pure::T_ELEMENT

        name = Pure.cstr(name)
        content = Pure.cstr(value)
        prefix, local = Pure.split_qname(name)
        ns = _find_ns(prefix) if prefix
        local = name unless ns
        _set_attr(local.dup, ns, content.dup)
        value
      end

      def set_namespace(namespace)
        @_ns = namespace
        if namespace && @_type == Pure::T_ELEMENT && !_find_ns(namespace._prefix)
          @_ns = _define_ns(namespace._prefix, namespace._href) || namespace
        end
        self
      end

      def in_context(string, options)
        Pure::InContext.parse(self, string, Integer(options))
      end

      def process_xincludes(flags)
        if @_parent.nil? && Pure::XInclude.include_element?(self)
          raise "cannot process XInclude on an unlinked <xi:include> node"
        end

        Pure::XInclude.process(self, flags)
        self
      end

      def dump_html
        Pure::HTML4Serializer.dump(self)
      end

      def native_write_to(io, encoding, indent, options)
        Pure::Output.write(self, io, encoding, indent, options)
        io
      end

      def html_standard_serialize(preserve_newline, scripting_enabled)
        Pure::HTML5Serializer.serialize(self, preserve_newline, scripting_enabled)
      end

      def prepend_newline?
        Pure::HTML5Serializer.prepend_newline?(self)
      end
    end

    class Element < Node; end

    class CharacterData < Node; end

    class Comment < CharacterData
      class << self
        def new(*args)
          document, content = Pure::Constructor.args(args, 2)
          Pure.check_string(content)
          raise ArgumentError, "first argument must be a XML::Document or XML::Node" unless document.is_a?(Node)

          node = allocate
          node._setup_text(Pure::T_COMMENT, document.document, Pure.cstr(content).dup)
          Pure::Constructor.finish(node, args)
          yield node if block_given?
          node
        end
      end
    end

    class Text < CharacterData
      class << self
        def new(*args)
          string, document = Pure::Constructor.args(args, 2)
          Pure.check_string(string)
          Pure::Constructor.check_document(document, "second", "Text.new")
          node = allocate
          node._setup_text(Pure::T_TEXT, document.document, Pure.cstr(string).dup)
          node._expose
          Pure::Constructor.finish(node, args)
          yield node if block_given?
          node
        end
      end

      RAW = "textnoenc"

      # Text that XSLT said is not to be escaped
      def _raw?
        @_name == RAW
      end

      # XSLT may strip blank text from a document it transforms, unless an application has seen it.
      def _expose
        @_exposed = true
        self
      end

      def _exposed?
        @_exposed ? true : false
      end
    end

    class CDATA < Text
      class << self
        def new(*args)
          document, string = Pure::Constructor.args(args, 2)
          Pure.check_string(string)
          Pure::Constructor.check_document(document, "first", "CDATA.new")
          node = allocate
          node._setup_text(Pure::T_CDATA, document.document, Pure.cstr(string).dup)
          Pure::Constructor.finish(node, args)
          yield node if block_given?
          node
        end
      end
    end

    class ProcessingInstruction < Node
      class << self
        def new(*args)
          document, name, content = Pure::Constructor.args(args, 3)
          node = allocate
          node._setup_text(Pure::T_PI, Pure::Constructor.document!(document), Pure.cstr(content).dup)
          node._name = Pure.cstr(name).dup
          Pure::Constructor.finish(node, args)
          yield node if block_given?
          node
        end
      end
    end

    class EntityReference < Node
      class << self
        def new(*args)
          document, name = Pure::Constructor.args(args, 2)
          node = allocate
          name = Pure.cstr(name)
          name = name.delete_prefix("&").delete_suffix(";") if name.start_with?("&")
          node._setup_named(Pure::T_ENTITY_REF, Pure::Constructor.document!(document), name.dup)
          Pure::Constructor.finish(node, args)
          yield node if block_given?
          node
        end
      end

      # The children of a reference are the children of the entity it names.
      def _first
        @document&._entity(@_name)
      end

      def _last
        _first
      end
    end

    class Attr < Node
      class << self
        def new(*args)
          document, name = Pure::Constructor.args(args, 2)
          raise ArgumentError, "parameter must be a Nokogiri::XML::Document" unless document.is_a?(Document)

          node = allocate
          node._setup_attr(document, Pure.cstr(name).dup, +"", nil)
          Pure::Constructor.finish(node, args)
          yield node if block_given?
          node
        end
      end

      def _setup_attr(doc, name, value, ns)
        @document = doc
        @_type = Pure::T_ATTRIBUTE
        @_parent = @_next = @_prev = nil
        @_name = name
        @_content = value
        @_ns = ns
      end

      def _attr_onto(copy, doc)
        copy._setup_attr(doc, @_name, @_content.dup, nil)
        copy._default = @_default if @_default
        if @_first
          copy._materialize { |target| _each_child { |c| target._append(c._copy(doc, 1)) } }
        end
        copy
      end

      # true when the attribute was supplied by a DTD default rather than by the document
      attr_accessor :_default

      # Attribute values are plain strings until somebody asks for the text nodes inside them.
      def _materialize
        @_first = @_last = nil
        yield self
        @_materialized = true
      end

      def _first
        unless @_materialized
          _materialize { |a| a._append(Pure.new_text(@_content, @document)) unless @_content.nil? }
        end
        @_first
      end

      def _last
        _first
        @_last
      end

      def _simple?
        !@_materialized
      end

      def _value
        return @_content || "" unless @_materialized

        node = @_first
        return "" unless node
        return node._content if node._next.nil? && node._type == Pure::T_TEXT

        buf = +""
        while node
          buf << ((node._type == Pure::T_ENTITY_REF) ? node._entity_text : node._content)
          node = node._next
        end
        buf
      end

      # <a b>, as opposed to <a b="">
      def _valueless?
        @_materialized ? @_first.nil? : @_content.nil?
      end

      def _value=(value)
        if @_materialized
          _each_child(&:_detach)
          @_first = @_last = nil
          @_materialized = false
        end
        @_content = value
      end

      def content
        _value.dup
      end

      def value=(content)
        Pure.initialized!(self)
        self._value = content && Pure.cstr(content).dup
      end

      def native_content=(content)
        nodes = Pure.nodes_from_escaped(Pure.cstr(content), @document)
        _each_child(&:_detach) if @_materialized
        _materialize { |a| nodes.each { |n| a._append(n) } }
      end

      def _detach
        if @_parent
          @_parent._delete_attr(self)
          @document._touch
        end
        self
      end

      def _set_document(doc)
        @document = doc
        @_first && _each_child { |c| c._set_document(doc) }
      end

      protected

      def initialize_copy_with_args(other, _level, new_parent_doc)
        @_materialized = false
        @_first = @_last = nil
        other._attr_onto(self, new_parent_doc)
        # a copied attribute has no element to resolve a prefix against, so it only keeps "xml:"
        @_ns = new_parent_doc._xml_ns if other._ns && other._ns._prefix == "xml"
        Pure.decorated(self, new_parent_doc)
      end
    end

    class DocumentFragment < Node
      class << self
        def native_new(document)
          node = allocate
          node._setup(Pure::T_FRAGMENT, Pure::Constructor.document!(document))
          Pure.decorated(node, document)
        end
      end
    end

    class Document < Node
      class << self
        def new(*args)
          version = args[0]
          doc = allocate
          doc._setup_document(Pure::T_DOCUMENT, version.nil? ? +"1.0" : Pure.cstr(version).dup)
          doc.send(:initialize, *args)
          doc
        end

        # Allocate a document for a parser to fill in.
        def _blank(type = Pure::T_DOCUMENT)
          doc = allocate
          doc._setup_document(type, nil)
          doc.send(:initialize)
          doc
        end

        def read_memory(string, url, encoding, options)
          source = String.try_convert(string)
          raise TypeError, "no implicit conversion of #{Pure.describe(string)} into String" unless source

          Pure::TreeBuilder.parse_document(self, source, url, encoding, Integer(options))
        end

        def read_io(io, url, encoding, options)
          Pure::TreeBuilder.parse_document(self, Pure::IOSource.read_all(io), url, encoding, Integer(options))
        end
      end

      attr_accessor :_encoding, :_version, :_url, :_standalone, :_int_subset, :_ext_subset, :_order_valid

      def _setup_document(type, version)
        @_type = type
        @_version = version
        @_parent = @_next = @_prev = @_first = @_last = nil
        @_int_subset = @_ext_subset = nil
        @document = self
        @decorators = nil
        @errors = nil
      end

      def _decorated?
        !@decorators.nil?
      end

      # Structure changed: cached document order is no longer trustworthy.
      def _touch
        @_order_valid = false
      end

      def _append(node)
        @_order_valid = false
        super
      end

      def _xml_ns
        @_xml_ns ||= Namespace._new("xml", Pure::XML_NS, self)
      end

      def _entity(name)
        @_int_subset&._entities&.[](name) || @_ext_subset&._entities&.[](name)
      end

      def _parameter_entity(name)
        @_int_subset&._parameter_entities&.[](name) || @_ext_subset&._parameter_entities&.[](name)
      end

      def _create_int_subset(name, external_id, system_id)
        dtd = DTD._new(self, name, external_id, system_id)
        @_int_subset = dtd
        if @_type == Pure::T_HTML_DOCUMENT
          _insert_before(dtd, @_first)
        else
          ref = @_first
          ref = ref._next while ref && ref._type != Pure::T_ELEMENT
          _insert_before(dtd, ref)
        end
        dtd
      end

      def _forget_child(node)
        @_int_subset = nil if @_int_subset.equal?(node)
        @_ext_subset = nil if @_ext_subset.equal?(node)
      end

      def _root
        node = @_first
        node = node._next while node && node._type != Pure::T_ELEMENT
        node
      end

      def root
        _root
      end

      def root=(new_root)
        if new_root
          unless new_root.is_a?(Node)
            raise ArgumentError, "expected Nokogiri::XML::Node but received #{new_root.class}"
          end
          raise TypeError, "root must be a Nokogiri::XML::Element" unless new_root._type == Pure::T_ELEMENT
        end

        current = _root
        following = current&._next
        current&._detach
        return unless new_root

        if new_root._document.equal?(self)
          new_root._detach
        else
          new_root = new_root._copy(self, 1)
        end
        following = nil if following && !following._parent.equal?(self)
        _insert_before(new_root, following)
        _touch
      end

      def encoding
        @_encoding&.dup
      end

      def encoding=(encoding)
        Pure.initialized!(self)
        @_encoding = Pure.cstr(encoding).dup
      end

      def version
        @_version&.dup
      end

      def url
        @_url&.dup
      end

      def content
        _text_content
      end

      def lang
        nil
      end

      def decorate!
        return unless @decorators

        decorate(self)
        _each_descendant do |node|
          decorate(node)
          node._attrs&.each { |a| decorate(a) }
        end
      end

      def create_entity(name, type = nil, external_id = nil, system_id = nil, content = nil)
        Pure.create_entity(self, name, type, external_id, system_id, content)
      end

      def remove_namespaces!
        _each_descendant do |node|
          node._ns = nil
          next unless node._type == Pure::T_ELEMENT

          node._nsdefs = nil
          node._attrs&.each { |a| a._ns = nil }
        end
        self
      end

      def canonicalize(mode = nil, inclusive_namespaces = nil, with_comments = nil, &block)
        Pure::C14N.canonicalize(self, mode, inclusive_namespaces, with_comments, block)
      end

      def _copy_document
        copy = Class.instance_method(:allocate).bind_call((@_type == Pure::T_HTML_DOCUMENT) ? HTML4::Document : XML::Document)
        copy.initialize_copy_with_args(self, 1)
        copy
      end

      protected

      def initialize_copy_with_args(other, level)
        level = Integer(level)
        _setup_document(other._type, other._version.dup)
        @_xml_ns = nil
        @_order_valid = false
        @_encoding = other._encoding.dup
        @_url = other._url.dup
        @_standalone = other._standalone
        @errors = other.errors
        @decorators = other.instance_variable_get(:@decorators)
        if level != 0
          other._each_child do |child|
            copy = child._copy(self, 1)
            @_int_subset = copy if child.equal?(other._int_subset)
            _append(copy)
          end
          # an entity's replacement content can refer to entities, so subsets go first
          @_ext_subset = other._ext_subset&._copy(self, 1)
        end
        self
      end
    end
  end

  module Pure
    module Constructor
      class << self
        def args(args, required)
          if args.length < required
            raise ArgumentError, "wrong number of arguments (given #{args.length}, expected #{required}+)"
          end

          args
        end

        def document!(document)
          return document if document.is_a?(XML::Document)

          raise TypeError, "wrong argument type #{Pure.describe(document)} (expected xmlDoc)"
        end

        def check_document(document, position, method)
          unless document.is_a?(XML::Node)
            raise TypeError,
              "expected #{position} parameter to be a Nokogiri::XML::Document, received #{document.class}"
          end
          return if document.is_a?(XML::Document)

          warn(
            "Passing a Node as the #{position} parameter to #{method} is deprecated. Please pass a Document " \
              "instead. This will become an error in Nokogiri v1.17.0.",
            uplevel: 2, category: :deprecated,
          )
        end

        def finish(node, args)
          Pure.decorated(node, node._document)
          node.send(:initialize, *args)
        end
      end
    end

    # Moving nodes around, with the namespace fix-ups and text merging that implies.
    module Reparent
      LEAF_AND_ELEMENT = [T_ELEMENT, T_PI, T_COMMENT, T_TEXT, T_CDATA, T_ENTITY_REF].freeze
      ALLOWED = Ractor.make_shareable({
        T_DOCUMENT => LEAF_AND_ELEMENT + [T_DOCTYPE],
        T_HTML_DOCUMENT => LEAF_AND_ELEMENT + [T_DOCTYPE],
        T_FRAGMENT => LEAF_AND_ELEMENT,
        T_ENTITY_REF => LEAF_AND_ELEMENT,
        T_ELEMENT => LEAF_AND_ELEMENT,
        T_ATTRIBUTE => [T_TEXT, T_ENTITY_REF],
      })

      class << self
        def call(pivot, node, position)
          unless node.is_a?(XML::Node) && !node.is_a?(XML::Document)
            raise ArgumentError, "node must be a Nokogiri::XML::Node"
          end

          pivot = pivot._ghost if pivot._ghost
          if position == :child
            parent = pivot
          else
            forbidden!(node) if pivot._type == T_ATTRIBUTE
            parent = pivot._parent
          end
          forbidden!(node) if parent && !ALLOWED[parent._type]&.include?(node._type)

          source = node._ghost || node
          node._ghost = nil
          return node if source.equal?(pivot) && position != :child

          check_cycle(source, parent) if parent
          doc = pivot._document
          if source._document.equal?(doc)
            source._detach
          else
            source = migrate(source, doc)
          end
          unless source.equal?(node)
            node._content = source._content
            source = node
          end

          raise "Could not reparent node" if parent.nil?

          result = insert(pivot, parent, source, position)
          doc._touch
          node.decorate! if doc._decorated?
          relink_namespace(result)
          result
        end

        # Splice a node into place. Text is merged with its neighbours when it is appended or replaces
        # another node, but not when it is inserted as a sibling.
        def insert(pivot, parent, node, position)
          text = node._type == T_TEXT
          case position
          when :child
            if text && (last = parent._last) && last._type == T_TEXT
              return absorb(node, last, last._content + node._content)
            end
            parent._append(node)
          when :next then parent._insert_after(node, pivot)
          when :previous then parent._insert_before(node, pivot)
          when :replace
            parent._insert_before(node, pivot)
            pivot._detach
            if text
              if (prev = node._prev) && prev._type == T_TEXT
                node._content = prev._content + node._content
                become(prev, node)
              end
              if (nxt = node._next) && nxt._type == T_TEXT
                node._content += nxt._content
                become(nxt, node)
              end
            end
          end
          node
        end

        private

        def forbidden!(node)
          raise ArgumentError, "cannot reparent #{node.class} there"
        end

        def check_cycle(node, parent)
          ancestor = parent
          while ancestor
            if ancestor.equal?(node)
              raise "cycle detected: node '#{node._name}' is an ancestor of itself"
            end

            ancestor = ancestor._parent
          end
        end

        # +node+'s text now lives in +survivor+; the Ruby object keeps working as an alias of it.
        def absorb(node, survivor, content)
          survivor._content = content
          node._content = content
          node._ghost = survivor
          survivor
        end

        def become(gone, survivor)
          gone._detach
          gone._ghost = survivor
        end

        # Bring a node over from another document, making it self-contained as we go.
        def migrate(node, doc)
          pending = {}.compare_by_identity
          collect_foreign_namespaces(node, node, pending)
          node._detach
          pending.each do |_ns, (users, prefix, href)|
            defn = node._define_ns(prefix, href) if node._type == T_ELEMENT
            defn ||= node._nsdefs&.find { |n| n._prefix == prefix && n._href == href } || XML::Namespace._new(prefix, href, doc)
            users.each { |u| u._ns = defn }
          end
          node._set_document_deep(doc)
          rebind_xml_ns(node, doc)
          node
        end

        def collect_foreign_namespaces(root, _scope, pending)
          visit = lambda do |n|
            ns = n._ns
            return if ns.nil? || ns._prefix == "xml"
            return if declared_within?(n, root, ns)

            (pending[ns] ||= [[], ns._prefix, ns._href])[0] << n
          end
          visit.call(root)
          root._attrs&.each(&visit)
          if root._type == T_ELEMENT
            root._each_descendant do |d|
              next unless d._type == T_ELEMENT

              visit.call(d)
              d._attrs&.each(&visit)
            end
          end
        end

        def declared_within?(node, root, ns)
          while node
            return true if node._nsdefs&.any? { |d| d.equal?(ns) }
            return false if node.equal?(root)

            node = node._parent
          end
          false
        end

        def rebind_xml_ns(root, doc)
          fix = ->(n) { n._ns = doc._xml_ns if n._ns && n._ns._prefix == "xml" }
          fix.call(root)
          root._attrs&.each(&fix)
          root._each_descendant { |d| d._attrs&.each(&fix) } if root._type == T_ELEMENT
        end

        public

        def relink_namespace(node)
          type = node._type
          return if type != T_ATTRIBUTE && type != T_ELEMENT

          ns = node._ns
          if ns.nil? || ns._prefix.nil?
            prefix, local = Pure.split_qname(node._name)
            return if type == T_ATTRIBUTE && (prefix.nil? || prefix == "xmlns")

            if (found = node._find_ns(prefix))
              node._name = local
              node._ns = found
            end
          end
          return if type != T_ELEMENT || node._parent.nil?

          doc = node._document
          if node._ns.nil? && !node._parent.equal?(doc) && doc.namespace_inheritance == true
            node._ns = node._parent._ns
          end

          drop_redundant_definitions(node) if node._nsdefs

          if (ns = node._ns)
            found = node._find_ns(ns._prefix)
            node._ns = found if found && !found.equal?(ns) && found._href == ns._href
          end
          return if node._ns.nil?

          node._each_child { |c| relink_namespace(c) }
          node._attrs&.each { |a| relink_attr(a) }
        end

        def relink_attr(attr)
          relink_namespace(attr)
          return unless (ns = attr._ns)

          found = attr._find_ns(ns._prefix)
          attr._ns = found if found && !found.equal?(ns) && found._href == ns._href
        end

        def drop_redundant_definitions(node)
          node._nsdefs = node._nsdefs.reject do |defn|
            outer = node._parent._find_ns(defn._prefix)
            outer && !outer.equal?(defn) && outer._href == defn._href
          end
          node._nsdefs = nil if node._nsdefs.empty?
        end
      end
    end

    ENGINE_CLASSES = {
      T_ELEMENT => XML::Element,
      T_ATTRIBUTE => XML::Attr,
      T_TEXT => XML::Text,
      T_CDATA => XML::CDATA,
      T_ENTITY_REF => XML::EntityReference,
      T_PI => XML::ProcessingInstruction,
      T_COMMENT => XML::Comment,
      T_FRAGMENT => XML::DocumentFragment,
      T_XINCLUDE_START => XML::Node,
      T_XINCLUDE_END => XML::Node,
    }.freeze

    class << self
      # Descendants are copied as the stock class for their type, not as a user's subclass.
      def engine_class(node)
        ENGINE_CLASSES[node._type] || node.class
      end

      # Find (or create) the namespace in the copy's scope that means the same as +ns+ did.
      def translate_ns(ns, copy, original, attribute:)
        return copy._document._xml_ns if ns._prefix == "xml"

        found = copy._find_ns(ns._prefix)
        return found if found && found._href == ns._href

        root = copy
        root = root._parent while root._parent && root._parent._type == T_ELEMENT
        if original._find_ns(ns._prefix)
          defined = root._define_ns(ns._prefix, ns._href)
          return defined if defined && copy._find_ns(ns._prefix).equal?(defined)
        end
        found = copy._find_ns_by_href(ns._href, attribute: attribute)
        return found if found

        # the prefix means something else here, so invent another one
        base = ns._prefix || "default"
        prefix = base
        counter = 0
        prefix = "#{base}#{counter += 1}" while copy._find_ns(prefix)
        root._define_ns(prefix, ns._href)
      end

      def entity_text(entity, doc, depth = 0)
        return "" if depth > 40 || entity._content.nil?
        return entity_nodes(entity, doc)._text_content if entity._content.include?("<")
        return entity._content.dup if entity._entity_type == 6 || !entity._content.include?("&")

        entity._content.gsub(/&(?:#x(\h+)|#(\d+)|([^;&\s]+));/) do
          if Regexp.last_match(1) then char_from_code(Regexp.last_match(1).to_i(16))
          elsif Regexp.last_match(2) then char_from_code(Regexp.last_match(2).to_i)
          else
            name = Regexp.last_match(3)
            PREDEFINED_ENTITIES[name] || ((inner = doc._entity(name)) ? entity_text(inner, doc, depth + 1) : "")
          end
        end
      end

      # Replacement text that contains markup has to be parsed to find the text in it.
      def entity_nodes(entity, doc)
        holder = XML::DocumentFragment.allocate
        holder._setup(T_FRAGMENT, doc)
        options = ParseFlags::RECOVER
        builder = TreeBuilder.new(doc, options, [], root: holder)
        parser = XMLParser.new(entity._content, builder, options, doc: doc)
        builder.parser = parser
        parser.begin_content({})
        parser.parse
        holder
      end

      def node_path(node)
        steps = []
        while node
          case node._type
          when T_DOCUMENT, T_HTML_DOCUMENT
            return "/" if steps.empty?

            break
          when T_ELEMENT
            steps << element_step(node)
          when T_COMMENT
            steps << "comment()#{position_among(node) { |n| n._type == T_COMMENT }}"
          when T_TEXT, T_CDATA
            steps << "text()#{position_among(node) { |n| n._type == T_TEXT || n._type == T_CDATA }}"
          when T_PI
            steps << "processing-instruction('#{node._name}')" \
              "#{position_among(node) { |n| n._type == T_PI && n._name == node._name }}"
          when T_ATTRIBUTE
            prefix = node._ns&._prefix
            steps << (prefix ? "@#{prefix}:#{node._name}" : "@#{node._name}")
          when T_FRAGMENT
            break
          else
            return
          end
          node = node._parent
        end
        return if steps.empty?

        "/" + steps.reverse.join("/")
      end

      private def element_step(node)
        ns = node._ns
        if ns && ns._prefix.nil?
          "*#{position_among(node) { |n| n._type == T_ELEMENT }}"
        else
          name = ns ? "#{ns._prefix}:#{node._name}" : node._name
          same = lambda do |n|
            n._type == T_ELEMENT && n._name == node._name && (n._ns.equal?(ns) || n._ns&._prefix == ns&._prefix)
          end
          "#{name}#{position_among(node, &same)}"
        end
      end

      private def position_among(node)
        index = 1
        sib = node._prev
        while sib
          index += 1 if yield(sib)
          sib = sib._prev
        end
        return "[#{index}]" if index > 1

        sib = node._next
        while sib
          return "[1]" if yield(sib)

          sib = sib._next
        end
        ""
      end

      # Document order: -1, 0 or 1.
      def compare_nodes(a, b)
        return 0 if a.equal?(b)

        path_a = ancestry(a)
        path_b = ancestry(b)
        return -1 unless path_a[0].equal?(path_b[0])

        depth = 1
        depth += 1 while path_a[depth] && path_a[depth].equal?(path_b[depth])
        x = path_a[depth]
        y = path_b[depth]
        return -1 if x.nil?
        return 1 if y.nil?

        x_attr = x._type == T_ATTRIBUTE
        y_attr = y._type == T_ATTRIBUTE
        return x_attr ? -1 : 1 if x_attr != y_attr

        while (x = x._next)
          return -1 if x.equal?(y)
        end
        1
      end

      def ancestry(node)
        path = []
        while node
          path << node
          node = node._parent
        end
        path.reverse!
      end

      # Number every node in document order, so that sorting is an integer comparison.
      def number_document(doc)
        n = 0
        doc._order = 0
        doc._each_descendant do |node|
          node._order = (n += 1)
          node._attrs&.each { |a| a._order = (n += 1) }
        end
        doc._order_valid = true
      end
    end
  end

  module XML
    class Node
      attr_accessor :_order
    end
  end
end
