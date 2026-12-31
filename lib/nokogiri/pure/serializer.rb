# frozen_string_literal: true

require_relative "html4_tables"

module Nokogiri
  module Pure
    # Replaces markup characters. Looking for each character in turn is several times faster than
    # String#gsub with a regular expression, because String#include? compares many bytes at a time.
    module Escape
      class << self
        def text(str)
          str = str.split("&", -1).join("&amp;") if str.include?("&")
          str = str.split("<", -1).join("&lt;") if str.include?("<")
          str = str.split(">", -1).join("&gt;") if str.include?(">")
          str
        end

        def xml_text(str)
          str = text(str)
          str = str.split("\r", -1).join("&#13;") if str.include?("\r")
          str
        end

        # Replaces references to the five characters every syntax has names for. nil if +str+ contains
        # any other kind of reference.
        def decode(str)
          parts = str.split("&amp;", -1)
          parts.map! do |part|
            if part.include?("&")
              part = part.split("&lt;", -1).join("<") if part.include?("&lt;")
              part = part.split("&gt;", -1).join(">") if part.include?("&gt;")
              part = part.gsub("&quot;", '"').gsub("&apos;", "'") if part.include?("&")
              return if part.include?("&")
            end
            part
          end
          (parts.length == 1) ? parts[0] : parts.join("&")
        end

        def html5_text(str)
          str = text(str)
          str = str.split("\u00A0", -1).join("&nbsp;") if str.include?("\u00A0")
          str
        end
      end
    end

    # Entry point for Node#native_write_to: choose a syntax, build UTF-8, transcode, write.
    module Output
      FORMAT = 1
      NO_DECLARATION = 2
      NO_EMPTY_TAGS = 4
      NO_XHTML = 8
      AS_XHTML = 16
      AS_XML = 32
      AS_HTML = 64

      class << self
        def write(node, io, encoding, indent, options)
          encoding &&= Pure.cstr(encoding)
          indent = Pure.cstr(indent)
          options = Integer(options)
          target = nil
          if encoding
            target = Encodings.find(encoding)
            return if target.nil?
          end

          write_all(io, transcode(to_utf8(node, encoding, indent, options), encoding, target))
        end

        def to_utf8(node, encoding, indent, options)
          type = node._type
          html_doc = ((type == T_HTML_DOCUMENT || type == T_DOCUMENT) ? node : node._document)._type == T_HTML_DOCUMENT
          format = options & FORMAT != 0
          if options & AS_HTML != 0 || (html_doc && options & (AS_XML | AS_XHTML) == 0)
            doc = node.is_a?(XML::Document) ? node : node._document
            encoding ||= doc._encoding
            MetaCharset.set(doc, encoding) if encoding
            HTML4Serializer.new(encoding, format, doc).run(node)
          elsif xhtml?(node, options)
            XHTMLSerializer.new(encoding, format, indent, options).run(node)
          else
            XMLSerializer.new(encoding, format, indent, options).run(node)
          end
        end

        XHTML_PUBLIC_IDS = [
          "-//W3C//DTD XHTML 1.0 Strict//EN",
          "-//W3C//DTD XHTML 1.0 Frameset//EN",
          "-//W3C//DTD XHTML 1.0 Transitional//EN",
        ].freeze
        XHTML_SYSTEM_IDS = [
          "http://www.w3.org/TR/xhtml1/DTD/xhtml1-strict.dtd",
          "http://www.w3.org/TR/xhtml1/DTD/xhtml1-transitional.dtd",
          "http://www.w3.org/TR/xhtml1/DTD/xhtml1-frameset.dtd",
        ].freeze

        def xhtml?(node, options)
          return options & AS_XHTML != 0 unless node.is_a?(XML::Document)

          if options & NO_XHTML == 0 && (dtd = node._int_subset)
            return XHTML_PUBLIC_IDS.include?(dtd._external_id) || XHTML_SYSTEM_IDS.include?(dtd._system_id)
          end
          options & AS_XHTML != 0
        end

        def transcode(str, label, target)
          return str if target.nil? || target == Encoding::UTF_8
          return str.force_encoding(target) if str.ascii_only? && target.ascii_compatible? && !target.dummy?

          str = str.scrub unless str.valid_encoding?
          if label.upcase == "UTF-16"
            return ("\uFEFF" + str).encode(Encoding::UTF_16LE)
          end

          # called once for each distinct character that the target lacks
          references = Hash.new { |cache, char| cache[char] = "&##{char.encode(Encoding::UTF_8).ord};" }
          str.encode(target, fallback: references)
        end

        def write_all(io, str)
          io_encoding = io.external_encoding if io.respond_to?(:external_encoding)
          str.force_encoding(io_encoding || Encoding::BINARY)
          io.write(str)
        rescue
          # The native writer callback reports failure to libxml2 instead of raising.
          nil
        end
      end
    end

    # The <meta http-equiv="Content-Type"> element of an HTML document. Serializing as HTML declares
    # the output encoding there, adding the element if necessary; this does modify the document.
    module MetaCharset
      class << self
        def get(doc)
          first, = start(doc) { |name, wanted| name == wanted }
          _, content = find(first)
          content && content._value[/(?:charset|Charset|CHARSET) ?=[ \t]*(.*)/m, 1]
        end

        def set(doc, encoding)
          return if encoding.casecmp?("html")

          first, head = start(doc) { |name, wanted| name.casecmp?(wanted) }
          return if first.nil? && head.nil?

          _, content = find(first)
          value = "text/html; charset=#{encoding}"
          if content
            content.value = value unless content._value.downcase.include?(encoding.downcase)
          elsif head
            meta = XML::Element.new("meta", doc)
            meta["http-equiv"] = "Content-Type"
            meta["content"] = value
            head._insert_before(meta, head._first)
            doc._touch
          end
        end

        private

        def element(node, *names)
          while node
            return node if node._type == T_ELEMENT && names.any? { |n| yield(node._name, n) }

            node = node._next
          end
        end

        # The node at which to start looking for <meta>, and the <head> that contains it.
        def start(doc, &test)
          node = element(doc._first, "html", "head", "meta", &test)
          if node && yield(node._name, "html")
            node = element(node._first, "head", "meta", &test)
            return [node, node._parent] if node && yield(node._name, "meta")
          end
          return if node.nil?
          return [node, nil] if yield(node._name, "meta")

          [node._first, node]
        end

        def find(node)
          while node
            if node._type == T_ELEMENT && node._name.casecmp?("meta")
              http = content = nil
              node._attrs&.each do |attr|
                if attr._name.casecmp?("http-equiv") && attr._value.casecmp?("Content-Type") then http = attr
                elsif attr._name.casecmp?("content") && !attr._value.empty? then content = attr
                end
              end
              return [node, content] if http && content
            end
            node = node._next
          end
        end
      end
    end

    class XMLSerializer
      attr_reader :out

      TEXT_ESCAPES = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", "\r" => "&#13;" }.freeze
      ATTR_ESCAPES = TEXT_ESCAPES.merge('"' => "&quot;", "\n" => "&#10;", "\t" => "&#9;").freeze
      TEXT_RE = /[&<>\r]/
      ATTR_RE = /[&<>"\r\n\t]/
      TEXT_ASCII_RE = /[&<>\r]|[^\x00-\x7F]/
      ATTR_ASCII_RE = /[&<>"\r\n\t]|[^\x00-\x7F]/

      class << self
        # One node, in UTF-8, without extra whitespace.
        def dump_node(node)
          new("UTF-8", false, "  ", 0).run(node)
        end
      end

      def initialize(encoding, format, indent, options)
        @out = +""
        @encoding = encoding
        @format = format
        @indent = indent
        @declaration = options & Output::NO_DECLARATION == 0
        @no_empty = options & Output::NO_EMPTY_TAGS != 0
        @indents = []
      end

      def run(node)
        case node._type
        when T_DOCUMENT, T_HTML_DOCUMENT then document(node)
        when T_FRAGMENT then node._each_child { |c| node(c, 0, @format) }
        else node(node, 0, @format)
        end
        @out
      end

      private

      def document(doc)
        declaration(doc) if @declaration
        doc._each_child do |child|
          next if child._type == XInclude::START || child._type == XInclude::FINISH

          node(child, 0, @format)
          @out << "\n"
        end
      end

      def declaration(doc)
        @out << '<?xml version="' << (doc._version || "1.0") << '"'
        encoding = @encoding || doc._encoding
        encoding = "UTF-16" if encoding && encoding.upcase == "UTF-16"
        @out << ' encoding="' << encoding << '"' if encoding
        case doc._standalone
        when true then @out << ' standalone="yes"'
        when false then @out << ' standalone="no"'
        end
        @out << "?>\n"
      end

      def node(node, level, format)
        case node._type
        when T_ELEMENT then element(node, level, format)
        when T_TEXT then node._raw? ? @out << node._content : text(node._content)
        when T_CDATA then cdata(node._content)
        when T_COMMENT then @out << "<!--" << node._content << "-->" if node._content
        when T_PI
          @out << "<?" << node._name
          @out << " " << node._content unless node._content.nil? || node._content.empty?
          @out << "?>"
        when T_ENTITY_REF then @out << "&" << node._name << ";"
        when T_ATTRIBUTE then attribute(node)
        when T_FRAGMENT then node._each_child { |c| node(c, level, format) }
        when T_DTD then DTDSerializer.new(@out).dtd(node)
        when T_ELEMENT_DECL, T_ATTRIBUTE_DECL, T_ENTITY_DECL then DTDSerializer.new(@out).declaration(node)
        end
      end

      def cdata(content)
        if content.nil? || content.empty?
          @out << "<![CDATA[]]>"
        elsif content.include?("]]>")
          @out << "<![CDATA[" << content.gsub("]]>", "]]]]><![CDATA[>") << "]]>"
        else
          @out << "<![CDATA[" << content << "]]>"
        end
      end

      def text(content)
        return if content.nil?

        @out << if @encoding && content.valid_encoding?
          Escape.xml_text(content)
        else
          escape(content, @encoding ? TEXT_RE : TEXT_ASCII_RE, TEXT_ESCAPES)
        end
      end

      def escape(str, regexp, table)
        str = str.scrub unless str.valid_encoding?
        return str unless str.match?(regexp)
        return str.gsub(regexp, table) if @encoding || str.ascii_only?

        str.gsub(regexp) { |c| table[c] || format_char_ref(c) }
      end

      def format_char_ref(char)
        "&#x#{char.ord.to_s(16).upcase};"
      end

      def open_tag(node)
        out = @out
        ns = node._ns
        out << "<"
        out << ns._prefix << ":" if ns && ns._prefix
        out << node._name
        node._nsdefs&.each { |defn| namespace(defn) }
      end

      def namespace(defn)
        return if defn._prefix == "xml"

        @out << (defn._prefix ? " xmlns:#{defn._prefix}=\"" : ' xmlns="')
        @out << escape(defn._href || "", @encoding ? ATTR_RE : ATTR_ASCII_RE, ATTR_ESCAPES) << '"'
      end

      def attribute(attr)
        out = @out
        ns = attr._ns
        out << " "
        out << ns._prefix << ":" if ns && ns._prefix
        out << attr._name << '="'
        attribute_value(attr)
        out << '"'
      end

      def attribute_value(attr)
        re = @encoding ? ATTR_RE : ATTR_ASCII_RE
        if attr._simple?
          @out << escape(attr._value, re, ATTR_ESCAPES)
        else
          attr._each_child do |c|
            if c._type == T_ENTITY_REF
              @out << "&" << c._name << ";"
            else
              @out << (c._raw? ? c._content : escape(c._content, re, ATTR_ESCAPES))
            end
          end
        end
      end

      def close_tag(node)
        out = @out
        out << "</"
        ns = node._ns
        out << ns._prefix << ":" if ns && ns._prefix
        out << node._name << ">"
      end

      # Mixed content is never reformatted: whitespace there could be significant.
      def formattable?(node)
        child = node._first
        while child
          type = child._type
          return false if type == T_TEXT || type == T_CDATA || type == T_ENTITY_REF

          child = child._next
        end
        true
      end

      def indentation(level)
        @indents[level] ||= @indent * level
      end

      def element(node, level, format)
        open_tag(node)
        node._attrs&.each { |a| attribute(a) }
        child = node._first
        if child.nil?
          return empty_element(node)
        end

        @out << ">"
        format &&= formattable?(node)
        children(child, level + 1, format)
        @out << indentation(level) if format
        close_tag(node)
      end

      def children(child, level, format)
        out = @out
        out << "\n" if format
        while child
          if child._type == XInclude::START || child._type == XInclude::FINISH
            child = child._next
            next
          end
          out << indentation(level) if format && indent?(child)
          if child._type == T_TEXT
            child._raw? ? out << child._content : text(child._content)
          else
            node(child, level, format)
          end
          out << "\n" if format
          child = child._next
        end
      end

      def indent?(_node)
        true
      end

      def empty_element(node)
        if @no_empty
          @out << ">"
          close_tag(node)
        else
          @out << "/>"
        end
      end
    end

    # XHTML 1.0 rendered so that it survives an HTML parser (appendix C of that specification).
    class XHTMLSerializer < XMLSerializer
      EMPTY = ["br", "hr", "img", "base", "link", "meta", "area", "col", "param", "input", "frame", "isindex", "basefont"]
        .to_h { |n| [n, true] }.freeze
      NAMED = ["a", "p", "div", "img", "map", "applet", "form", "frame", "iframe"].to_h { |n| [n, true] }.freeze

      private

      def element(node, level, format)
        open_tag(node)
        if node._name == "html" && node._ns.nil? && (node._nsdefs.nil? || node._nsdefs.empty?)
          @out << ' xmlns="http://www.w3.org/1999/xhtml"'
        end
        attributes(node)
        add_meta = needs_meta?(node)
        child = node._first
        prefixed = node._ns&._prefix
        if child.nil? && !add_meta
          if !prefixed && EMPTY.key?(node._name)
            @out << " />"
          else
            @out << ">"
            close_tag(node)
          end
          return
        end

        @out << ">"
        format &&= formattable?(node)
        if add_meta
          @out << "\n" << indentation(level + 1) if format
          @out << '<meta http-equiv="Content-Type" content="text/html; charset=' << (@encoding || "UTF-8") << '" />'
          @out << "\n" if format && child.nil?
        end
        children(child, level + 1, format) if child
        @out << indentation(level) if format
        close_tag(node)
      end

      def indent?(node)
        node._type == T_ELEMENT
      end

      def formattable?(node)
        child = node._first
        while child
          return false if child._type == T_TEXT || child._type == T_ENTITY_REF

          child = child._next
        end
        true
      end

      def needs_meta?(node)
        return false unless node._name == "head"

        parent = node._parent
        return false unless parent && parent._name == "html" && parent._parent.equal?(node._document)

        node._each_child do |child|
          next unless child._type == T_ELEMENT && child._name == "meta"
          return false if child._attr("http-equiv")&._value&.casecmp?("Content-Type")
        end
        true
      end

      def attributes(node)
        id = name = lang = xml_lang = nil
        node._attrs&.each do |attr|
          if attr._ns.nil?
            case attr._name
            when "id" then id = attr
            when "name" then name = attr
            when "lang" then lang = attr
            end
          elsif attr._name == "lang" && attr._ns._prefix == "xml"
            xml_lang = attr
          end

          if attr._ns.nil? && attr._value.empty? && HTML4Serializer::BOOLEAN.key?(attr._name.downcase)
            @out << " " << attr._name << '="' << attr._name << '"'
          else
            attribute(attr)
          end
        end
        extra("id", name) if name && !id && NAMED.key?(node._name)
        if lang && !xml_lang
          extra("xml:lang", lang)
        elsif xml_lang && !lang
          extra("lang", xml_lang)
        end
      end

      def extra(label, attr)
        @out << " " << label << '="'
        attribute_value(attr)
        @out << '"'
      end
    end

    class DTDSerializer
      ATTRIBUTE_TYPES = [
        nil, " CDATA", " ID", " IDREF", " IDREFS", " ENTITY", " ENTITIES", " NMTOKEN", " NMTOKENS", " (", " NOTATION (",
      ].freeze
      DEFAULT_KINDS = [nil, "", " #REQUIRED", " #IMPLIED", " #FIXED"].freeze
      OCCUR = [nil, "", "?", "*", "+"].freeze

      def initialize(out)
        @out = out
      end

      def dtd(dtd)
        doctype(dtd)
        if dtd._first.nil? && dtd._notations.nil?
          @out << ">"
          return
        end

        @out << " [\n"
        dtd._notations&.each_value { |n| notation(*n) }
        dtd._each_child { |child| declaration(child) }
        @out << "]>"
      end

      def doctype(dtd)
        @out << "<!DOCTYPE " << (dtd._name || "")
        external_id(dtd._external_id, dtd._system_id)
      end

      def external_id(public_id, system_id)
        if public_id
          @out << " PUBLIC " << quote(public_id)
          @out << " " << quote(system_id) if system_id
        elsif system_id
          @out << " SYSTEM " << quote(system_id)
        end
      end

      def quote(str)
        return %("#{str}") unless str.include?('"')
        return "'#{str}'" unless str.include?("'")

        %("#{str.gsub('"', "&quot;")}")
      end

      def notation(name, public_id, system_id)
        @out << "<!NOTATION " << name
        external_id(public_id, system_id)
        @out << " >\n"
      end

      def declaration(node)
        case node._type
        when T_ELEMENT_DECL then element(node)
        when T_ATTRIBUTE_DECL then attribute(node)
        when T_ENTITY_DECL then entity(node)
        when T_COMMENT then @out << "<!--" << node._content << "-->" if node._content
        when T_PI
          @out << "<?" << node._name
          @out << " " << node._content unless node._content.empty?
          @out << "?>"
        end
      end

      def element(decl)
        @out << "<!ELEMENT " << decl._qname << " "
        case decl.element_type
        when 1 then @out << "EMPTY"
        when 2 then @out << "ANY"
        else
          content = decl.content
          if content.type > 2
            particle(content)
          else
            @out << "("
            particle(content, false)
            @out << ")" << OCCUR[content.occur]
          end
        end
        @out << ">\n"
      end

      def self.content_model(content)
        out = +""
        serializer = new(out)
        if content.type > 2
          serializer.particle(content)
        else
          out << "("
          serializer.particle(content, false)
          out << ")" << OCCUR[content.occur]
        end
        out
      end

      def particle(content, with_occurrence = true)
        case content.type
        when 1 then @out << "#PCDATA"
        when 2 then @out << (content._prefix ? "#{content._prefix}:#{content._name}" : content._name)
        else
          separator = (content.type == 3) ? " , " : " | "
          @out << "("
          node = content
          loop do
            particle(node._c1)
            @out << separator
            node = node._c2
            break if node.type != content.type || node.occur != 1
          end
          particle(node)
          @out << ")"
        end
        @out << OCCUR[content.occur] if with_occurrence
      end

      def attribute(decl)
        @out << "<!ATTLIST " << decl._element_name << " " << decl._qname << ATTRIBUTE_TYPES[decl.attribute_type]
        @out << decl._enumeration.join(" | ") << ")" if decl.attribute_type >= 9
        @out << DEFAULT_KINDS[decl._default_kind]
        @out << " " << quote_default(decl._default) if decl._default
        @out << ">\n"
      end

      def quote_default(value)
        quote(value.gsub(/[<&]/, "<" => "&lt;", "&" => "&amp;"))
      end

      def entity(decl)
        @out << (decl._parameter? ? "<!ENTITY % " : "<!ENTITY ") << decl._name
        if decl._entity_type == 1 || decl._entity_type == 4 || decl._entity_type == 6
          @out << " "
          if decl._original
            @out << quote(decl._original)
          else
            @out << '"' << (decl._content || "").gsub(/["%&]/, '"' => "&quot;", "%" => "&#37;", "&" => "&amp;") << '"'
          end
        else
          external_id(decl._external_id, decl._system_id)
          @out << " NDATA " << (decl._notation || decl._original) if decl._entity_type == 3
        end
        @out << ">\n"
      end
    end

    # HTML 4 syntax, with line breaks only where they cannot affect rendering.
    class HTML4Serializer
      BOOLEAN = [
        "checked", "compact", "declare", "defer", "disabled", "ismap", "multiple", "nohref", "noresize", "noshade",
        "nowrap", "readonly", "selected",
      ].to_h { |n| [n, true] }.freeze
      URI_ATTRIBUTES = ["href", "action", "src"].to_h { |n| [n, true] }.freeze
      ENTITY_NAMES = Ractor.make_shareable(HTML4_ENTITIES.to_h { |name, (code, _)| [[code].pack("U"), "&#{name};"] })

      # In an HTML document "\r" is left alone. In an XML one it is escaped, and so is everything
      # outside ASCII if the document has no encoding.
      TEXT_RE = /[&<>]/
      TEXT_ASCII_RE = /[&<>]|[^\x00-\x7F]/
      XML_RE = /[&<>\r]/
      XML_ASCII_RE = /[&<>\r]|[^\x00-\x7F]/
      ESCAPES = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;", "\r" => "&#13;" }.freeze
      # block-level elements, as far as line breaking is concerned
      BLOCK = HTML4_ELEMENTS.reject { |_, d| d[5] }.transform_values { true }.freeze
      EMPTY = HTML4_ELEMENTS.select { |_, d| d[3] }.transform_values { true }.freeze
      RAW = ["script", "style"].to_h { |n| [n, true] }.freeze
      # end tags that are left out when the element has no content
      OMITTED_END = HTML4_ELEMENTS.select { |_, d| d[2] && !d[3] }.transform_values { true }.freeze

      class << self
        def dump(node)
          new(nil, true).run(node)
        end
      end

      def initialize(encoding, format, doc = nil)
        @out = +""
        @encoding = encoding
        @format = format
        html = doc.nil? || doc._type == T_HTML_DOCUMENT
        @kinds = {}
        @hex = !html && doc._encoding.nil?
        @regexp = if html then encoding ? TEXT_RE : TEXT_ASCII_RE
        else (encoding && !@hex) ? XML_RE : XML_ASCII_RE
        end
      end

      def run(node)
        case node._type
        when T_DOCUMENT, T_HTML_DOCUMENT
          dtd = node._int_subset
          if dtd
            serializer = DTDSerializer.new(@out)
            @out << "<!DOCTYPE " << (dtd._name || "")
            system_id = dtd._system_id unless dtd._external_id.nil? && dtd._system_id == "about:legacy-compat"
            serializer.external_id(dtd._external_id, system_id)
            @out << ">\n"
          end
          node._each_child { |c| node(c) unless c.equal?(dtd) }
          @out << "\n"
        else
          node(node)
        end
        @out
      end

      private

      def node(node)
        case node._type
        when T_ELEMENT then element(node)
        when T_TEXT then text(node)
        when T_CDATA then @out << node._content
        when T_COMMENT then @out << "<!--" << node._content << "-->" if node._content
        when T_PI
          @out << "<?" << node._name
          @out << " " << node._content unless node._content.empty?
          @out << ">"
        when T_ENTITY_REF then @out << "&" << node._name << ";"
        when T_ATTRIBUTE then attribute(node, node._parent)
        when T_FRAGMENT then node._each_child { |c| node(c) }
        end
      end

      def text(node)
        content = node._content
        parent = node._parent
        @out << if node._raw? || (parent && parent._type == T_ELEMENT && known?(RAW, parent._name))
          content
        else
          escape(content)
        end
      end

      def escape(str, regexp = @regexp)
        str = str.scrub unless str.valid_encoding?
        return Escape.text(str) if regexp.equal?(TEXT_RE)
        return str unless str.match?(regexp)
        return str.gsub(regexp, ESCAPES) if str.ascii_only?
        return str.gsub(regexp) { |c| ESCAPES[c] || "&#x#{c.ord.to_s(16).upcase};" } if @hex
        return str.gsub(regexp, ESCAPES) if @encoding

        str.gsub(regexp) { |c| ESCAPES[c] || ENTITY_NAMES[c] || "&##{c.ord};" }
      end

      # What a table says about a name, regardless of case. There are few distinct names.
      def known?(table, name)
        kinds = @kinds[name] ||= begin
          key = name.downcase
          [BLOCK, EMPTY, OMITTED_END, RAW, BOOLEAN].select { |t| t.key?(key) }.freeze
        end
        !kinds.empty? && kinds.any? { |kind| kind.equal?(table) }
      end

      def text_like?(node)
        type = node._type
        type == T_TEXT || type == T_ENTITY_REF
      end

      # Elements whose names start with "p" (p, pre, param) are left alone, historically because
      # adding whitespace inside <pre> is visible.
      def breakable?(node)
        !node._name.start_with?("p")
      end

      def break_after(node)
        nxt = node._next
        return if nxt.nil? || text_like?(nxt)

        parent = node._parent
        @out << "\n" if parent && parent._name && breakable?(parent)
      end

      # Walks the subtree without recursion, so depth is limited only by memory.
      def element(root)
        node = root
        loop do
          if node._type == T_ELEMENT && open_tag(node)
            node = node._first
            next
          end

          until node.equal?(root) || (nxt = node._next)
            node = node._parent
            close_tag(node)
          end
          return if node.equal?(root)

          node = nxt
          node(node) if node._type != T_ELEMENT
        end
      end

      # True if there are children to visit, the first of which is written here unless it is an element.
      def open_tag(node)
        out = @out
        name = node._name
        ns = node._ns
        prefix = ns&._prefix
        block = ns.nil? && known?(BLOCK, name)
        out << "<"
        out << prefix << ":" if prefix
        out << name
        node._nsdefs&.each { |defn| namespace(defn) }
        node._attrs&.each { |a| attribute(a, node) }
        out << ">"
        if ns.nil? && known?(EMPTY, name)
          break_after(node) if @format && block
          return false
        end

        first = node._first
        if first.nil?
          unless ns.nil? && known?(OMITTED_END, name)
            out << "</"
            out << prefix << ":" if prefix
            out << name << ">"
          end
          break_after(node) if @format && block
          return false
        end
        out << "\n" if @format && block && !text_like?(first) && !first.equal?(node._last) && breakable?(node)
        node(first) if first._type != T_ELEMENT
        true
      end

      def close_tag(node)
        out = @out
        name = node._name
        ns = node._ns
        prefix = ns&._prefix
        last = node._last
        block = @format && ns.nil? && known?(BLOCK, name)
        out << "\n" if block && !text_like?(last) && !last.equal?(node._first) && breakable?(node)
        out << "</"
        out << prefix << ":" if prefix
        out << name << ">"
        break_after(node) if block
      end

      def namespace(defn)
        return if defn._prefix == "xml"

        @out << (defn._prefix ? " xmlns:#{defn._prefix}=\"" : ' xmlns="')
        @out << escape(defn._href || "").gsub('"', "&quot;") << '"'
      end

      def attribute(attr, parent)
        out = @out
        name = attr._name
        prefix = attr._ns&._prefix
        out << " "
        out << prefix << ":" if prefix
        out << name
        return if known?(BOOLEAN, name) || attr._valueless?

        value = attr._value
        out << "="
        if attr._ns.nil? && parent && parent._ns.nil? && uri_attribute?(name, parent)
          quoted(value.match?(/[^\x21-\x7E]/) ? escape_uri(value.sub(/\A[ \t\r\n]+/, "")) : value)
        else
          quoted(value)
        end
      end

      def quoted(value)
        if value.include?('"') && !value.include?("'")
          @out << "'" << escape(value) << "'"
        else
          value = escape(value)
          value = value.gsub('"', "&quot;") if value.include?('"')
          @out << '"' << value << '"'
        end
      end

      def uri_attribute?(name, parent)
        name = name.downcase
        URI_ATTRIBUTES.key?(name) || (name == "name" && parent._name.casecmp?("a"))
      end

      def escape_uri(value)
        value.b.gsub(/[^\x21-\x7E]/n) { |c| format("%%%02X", c.ord) }.force_encoding(Encoding::UTF_8)
      end
    end

    # The serialization algorithm from the WHATWG HTML standard.
    # https://html.spec.whatwg.org/multipage/parsing.html#serialising-html-fragments
    class HTML5Serializer
      VOID = [
        "area", "base", "basefont", "bgsound", "br", "col", "embed", "frame", "hr", "img", "input", "keygen", "link",
        "meta", "param", "source", "track", "wbr",
      ].to_h { |n| [n, true] }.freeze
      RAW_TEXT = ["style", "script", "xmp", "iframe", "noembed", "noframes", "plaintext"].to_h { |n| [n, true] }.freeze
      UNPREFIXED = [XHTML_NS, "http://www.w3.org/1998/Math/MathML", "http://www.w3.org/2000/svg"].freeze
      ESCAPES = { "&" => "&amp;", "\u00A0" => "&nbsp;", '"' => "&quot;", "<" => "&lt;", ">" => "&gt;" }.freeze

      class << self
        def serialize(node, preserve_newline, scripting)
          new(preserve_newline, scripting).run(node)
        end

        def prepend_newline?(node)
          name = node._name
          return false unless name == "pre" || name == "textarea" || name == "listing"

          child = node._first
          !child.nil? && child._type == T_TEXT && child._content.start_with?("\n")
        end
      end

      def initialize(preserve_newline, scripting)
        @preserve_newline = preserve_newline
        @scripting = scripting
        @out = +""
      end

      # Iterative, because HTML5 documents may be nested as deeply as the caller allowed.
      def run(root)
        type = root._type
        if type != T_ELEMENT && type != T_FRAGMENT && type != T_DOCUMENT && type != T_HTML_DOCUMENT
          leaf(root)
          return @out
        end

        start(root) if type == T_ELEMENT
        node = root._first
        node = nil if type == T_ELEMENT && void?(root)
        while node
          if node._type == T_ELEMENT
            start(node)
            unless void?(node)
              if (child = node._first)
                node = child
                next
              end
              finish(node)
            end
          else
            leaf(node)
          end
          until (nxt = node._next)
            node = node._parent
            break if node.equal?(root)

            finish(node)
          end
          node = nxt
        end
        finish(root) if type == T_ELEMENT && !void?(root)
        @out
      end

      private

      def void?(node)
        node._ns.nil? && VOID.key?(node._name)
      end

      def tag_name(node)
        ns = node._ns
        name = node._name
        return name unless ns && ns._href && ns._prefix && !UNPREFIXED.include?(ns._href)

        "#{ns._prefix}:#{name.include?(":") ? name.split(":", 2).last : name}"
      end

      def start(node)
        @out << "<" << tag_name(node)
        node._attrs&.each do |attr|
          @out << " "
          attribute(attr)
        end
        @out << ">"
        @out << "\n" if @preserve_newline && HTML5Serializer.prepend_newline?(node)
      end

      def finish(node)
        @out << "</" << tag_name(node) << ">"
      end

      def attribute(attr)
        @out << attribute_name(attr) << '="'
        value = attr._value
        @out << (value.match?(/[&\u00A0"<>]/) ? value.gsub(/[&\u00A0"<>]/, ESCAPES) : value) << '"'
      end

      def attribute_name(attr)
        name = attr._name
        ns = attr._ns
        return name unless ns && ns._href

        local = name.include?(":") ? name.split(":", 2).last : name
        case ns._href
        when XML_NS then "xml:#{local}"
        when XMLNS_NS then (local == "xmlns") ? local : "xmlns:#{local}"
        when "http://www.w3.org/1999/xlink" then "xlink:#{local}"
        else ns._prefix ? "#{ns._prefix}:#{local}" : name
        end
      end

      def raw_parent?(parent)
        return false if parent.nil? || parent._type != T_ELEMENT || !parent._ns.nil?

        RAW_TEXT.key?(parent._name) || (@scripting && parent._name == "noscript")
      end

      def leaf(node)
        content = node._content
        case node._type
        when T_TEXT
          @out << (raw_parent?(node._parent) ? content : Escape.html5_text(content))
        when T_ATTRIBUTE then attribute(node)
        when T_CDATA then @out << "<![CDATA[" << content << "]]>"
        when T_COMMENT then @out << "<!--" << content << "-->"
        when T_PI then @out << "<?" << content << ">"
        when T_DTD then @out << "<!DOCTYPE " << (node._name || "") << ">"
        else raise "Unsupported document node (#{node._type}); this is a bug in Nokogiri"
        end
      end
    end
  end
end
