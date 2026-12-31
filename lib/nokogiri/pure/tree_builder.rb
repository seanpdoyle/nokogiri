# frozen_string_literal: true

module Nokogiri
  module Pure
    # Receives parser events and builds the tree.
    class TreeBuilder
      include ParseFlags

      class << self
        include ParseFlags

        def parse_document(klass, source, url, encoding, options)
          url = cstr_or_nil(url)
          encoding = cstr_or_nil(encoding)
          input = DecodedInput.new(source, encoding)
          doc = klass._blank
          doc._url = url
          errors = []
          builder = ((options & DTDVALID == 0) ? self : ValidatingTreeBuilder).new(doc, options, errors)
          parser = XMLParser.new(
            input.text, builder, options,
            doc: doc, url: url, label: input.label, problem: input.problem, invalid_offset: input.invalid_offset
          )
          builder.parser = parser
          well_formed = parser.parse
          if !well_formed && options & RECOVER == 0
            Pure.raise_aggregate(errors, "Could not parse document")
          end

          doc.errors = errors
          doc
        end

        private

        def cstr_or_nil(value)
          value.nil? ? nil : Pure.cstr(value).dup
        end
      end

      attr_accessor :parser, :errors, :current

      def initialize(doc, options, errors, root: doc)
        @doc = doc
        @errors = errors
        @current = root
        @nocdata = options & NOCDATA != 0
        @quiet = options & NOERROR != 0
        # only elements know their line when parsing a fragment
        @in_context = !root.equal?(doc)
        @max_line = (options & BIG_LINES != 0) ? Float::INFINITY : 65_535
      end

      def error(error)
        @errors << error unless @quiet && error.level >= ERROR
      end

      def start_document(_parser)
      end

      def end_document
      end

      def doctype(_dtd)
      end

      def declaration(_decl, _dtd)
      end

      def start_element(entry, namespace, decls, attrs, line, empty)
        node = XML::Element.allocate
        node._setup_parsed(@doc, (namespace || entry[1].nil?) ? entry[2] : entry[0], namespace, decls, (line < @max_line) ? line : @max_line)
        if attrs
          list = node._attrs = []
          prev = nil
          i = 0
          count = attrs.length
          while i < count
            attr_entry = attrs[i]
            attr = XML::Attr.allocate
            ns = attrs[i + 1]
            value = attrs[i + 2]
            plain = value.instance_of?(String)
            attr._setup_attr(@doc, (ns || attr_entry[1].nil?) ? attr_entry[2] : attr_entry[0], plain ? value : value.to_s, ns)
            attr._parent = node
            if prev
              prev._next = attr
              attr._prev = prev
            end
            special_value(attr, value) unless plain
            list << (prev = attr)
            i += 3
          end
        end
        @current._append(node)
        @current = node
      end

      def end_element(_entry, _namespace)
        @current = @current._parent
      end

      # Whether adjacent text may arrive in one event, rather than one for every piece between references
      def joins_text?
        true
      end

      def characters(str)
        last = @current._last
        if last && last._type == T_TEXT
          last._content << str
        else
          node = XML::Text.allocate
          node._setup_text(T_TEXT, @doc, str)
          node._line = text_line
          @current._append(node)
        end
      end

      def cdata(str)
        return characters(str) if @nocdata

        append(Pure.new_char_data(XML::CDATA, T_CDATA, str, @doc))
      end

      def comment(str)
        append(Pure.new_char_data(XML::Comment, T_COMMENT, str, @doc))
      end

      def processing_instruction(target, data)
        node = Pure.new_char_data(XML::ProcessingInstruction, T_PI, data, @doc)
        node._name = target
        append(node)
      end

      def dtd_comment(dtd, str)
        dtd._append(Pure.new_char_data(XML::Comment, T_COMMENT, str, @doc))
      end

      def dtd_processing_instruction(dtd, target, data)
        node = Pure.new_char_data(XML::ProcessingInstruction, T_PI, data, @doc)
        node._name = target
        dtd._append(node)
      end

      def reference(name, entity)
        entity._referenced = true if entity && entity._last.nil?
        append(Pure.new_entity_ref(name, @doc))
      end

      def wants_entity_events?
        false
      end

      def default_attributes?
        false
      end

      def replace_entities?(noent)
        noent
      end

      # +closing+ is true when the whitespace is followed by an end tag.
      def ignorable_whitespace?(closing)
        node = @current
        return false if node._type != T_ELEMENT

        if (dtd = @doc._int_subset)
          decl = dtd._elements&.[](node._name) || @doc._ext_subset&._elements&.[](node._name)
          case decl&.element_type
          when 4 then return true
          when 2, 3 then return false
          end
        end
        return !closing if node._first.nil?

        !text?(node._last) && !text?(node._first)
      end

      private

      def text_line
        return 0 if @in_context

        line = @parser.current_line
        (line < @max_line) ? line : @max_line
      end

      def text?(node)
        node._type == T_TEXT || node._type == T_CDATA
      end

      def append(node)
        node._line = @in_context ? 0 : [@parser.current_line, @max_line].min
        @current._append(node)
      end

      def special_value(attr, value)
        case value
        when DefaultValue
          attr._content = String.new(value)
          attr._default = true
        when ReferenceValue
          attr._materialize do |a|
            value.parts.each do |part|
              a._append(part.is_a?(Symbol) ? Pure.new_entity_ref(part.name, @doc) : Pure.new_text(part, @doc))
            end
          end
        end
      end
    end

    # Parsing a string as though it appeared inside an existing node.
    module InContext
      class << self
        def parse(node, string, options)
          source = String.try_convert(string)
          raise TypeError, "no implicit conversion of #{Pure.describe(string)} into String" unless source

          doc = node._document
          context = node
          context = context._parent while context && ![T_ELEMENT, T_DOCUMENT, T_HTML_DOCUMENT, T_FRAGMENT].include?(context._type)
          context ||= doc
          return HTML4Parser.parse_in_context(context, source, options) if doc._type == T_HTML_DOCUMENT

          holder = XML::DocumentFragment.allocate
          holder._setup(T_FRAGMENT, doc)
          errors = doc.errors
          builder = TreeBuilder.new(doc, options, errors, root: holder)
          input = DecodedInput.new(source, (source.encoding == Encoding::UTF_8 || source.ascii_only?) ? "UTF-8" : nil)
          parser = XMLParser.new(input.text, builder, options, doc: doc, url: doc._url, invalid_offset: input.invalid_offset)
          builder.parser = parser
          parser.begin_content(scope(context))
          well_formed = parser.parse
          nodes = []
          if well_formed || options & ParseFlags::RECOVER != 0
            holder._each_child do |child|
              child._detach
              nodes << child
            end
          end
          XML::NodeSet._wrap(nodes, doc)
        end

        # Prefix bindings visible from +node+.
        def scope(node)
          map = {}
          while node
            if node._type == T_ELEMENT
              node._nsdefs&.each { |ns| map[ns._prefix] = ns unless map.key?(ns._prefix) }
            end
            node = node._parent
          end
          map
        end
      end
    end
  end

  module XML
    class Node
      def _setup_parsed(doc, name, namespace, nsdefs, line)
        @document = doc
        @_type = 1
        @_parent = @_next = @_prev = @_first = @_last = nil
        @_name = name
        @_attrs = nil
        @_ns = namespace
        @_nsdefs = nsdefs
        @_line = line
      end
    end
  end
end
