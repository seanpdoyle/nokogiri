# frozen_string_literal: true

module Nokogiri
  module Pure
    # Builds the tree a little at a time and walks it in document order.
    #
    # Nodes are unlinked from the tree once the cursor has moved past them, so memory use depends on
    # the depth of the document and the size of its largest text node, not on its length.
    class PullCursor
      INITIAL = 0
      INTERACTIVE = 1
      ERRORED = 2
      EOF = 3

      LOOKAHEAD = 512
      EMPTY = 1
      CLOSED = 2

      # Remembers which elements were written as empty-element tags, and which are finished.
      module Progress
        OPEN = 0
        EMPTY = 1
        CLOSED = 2

        def start_element(entry, namespace, decls, attrs, line, empty)
          super
          @current._progress = empty ? EMPTY : OPEN
        end

        def end_element(entry, namespace)
          @current._progress |= CLOSED
          super
        end
      end

      class Builder < TreeBuilder
        include Progress
      end

      class ValidatingBuilder < ValidatingTreeBuilder
        include Progress
      end

      attr_reader :node, :mode, :depth, :doc, :ending
      attr_writer :errors

      def initialize(source, url, encoding, options)
        @io = source unless source.is_a?(String)
        @options = options
        @url = url
        @doc = XML::Document._blank
        @doc._url = url
        @decoder = StreamDecoder.new(encoding)
        @pending_errors = []
        @builder = ((options & ParseFlags::DTDVALID == 0) ? Builder : ValidatingBuilder).new(@doc, options, @pending_errors)
        @mode = INITIAL
        @depth = 0
        @ending = false
        @node = nil
        @exhausted = false
        @fed = 0
        if @io
          @first_chunk = IOSource.read_chunk(@io)
          @exhausted = @first_chunk.nil?
        else
          @first_chunk = source.dup
          @exhausted = true
          @whole = true
        end
      end

      # Advance one node. True if there is one, false at the end, nil after an error.
      def read(errors)
        return if @mode == ERRORED
        return false if @mode == EOF

        @mode = INTERACTIVE
        advance
      ensure
        errors.concat(@pending_errors)
        @pending_errors.clear
      end

      # Parse until the current element is complete.
      def expand(errors)
        node = @node
        return node unless node && node._type == T_ELEMENT

        until closed?(node) || @mode == ERRORED
          break unless parse_more
        end
        (@mode == ERRORED) ? nil : node
      ensure
        errors.concat(@pending_errors)
        @pending_errors.clear
      end

      private

      def closed?(node)
        node._progress >= CLOSED
      end

      def advance
        node = @node
        if node.nil?
          first = wait_for { @doc._first }
          return finish(first) unless first.is_a?(XML::Node)

          return settle(first)
        end

        if node._type == T_ELEMENT && !@ending
          child = wait_for { node._first || (closed?(node) && :closed) }
          return finish(child) if child.nil? || child == false

          if child != :closed
            @depth += 1
            return settle(child)
          end
          if node._progress & EMPTY == 0
            @ending = true
            return true
          end
        end

        parent = node._parent
        following = wait_for { node._next || (parent.equal?(@doc) ? nil : (closed?(parent) && :closed)) }
        return finish(following) if following.nil? || following == false

        if following == :closed
          @depth -= 1
          @node = parent
          @ending = true
          return true
        end
        # nothing refers to the node we are leaving any more, except the validator
        if @builder.instance_of?(Builder)
          parent._first = following
          following._prev = nil
        end
        settle(following)
      end

      # Text is complete only when something follows it.
      def settle(node)
        if node._type == T_TEXT
          parent = node._parent
          wait_for { node._next || (parent.equal?(@doc) ? nil : closed?(parent)) }
          return if @mode == ERRORED
        end
        @node = node
        @ending = false
        true
      end

      def finish(result)
        return if @mode == ERRORED || result.nil?

        @node = nil
        @mode = EOF
        false
      end

      # The block's value once it is truthy. false at the end of the document, nil after an error.
      def wait_for
        loop do
          result = yield
          return result if result
          return (@mode == ERRORED) ? nil : false unless parse_more
        end
      end

      # Parse roughly one block's worth of input.
      def parse_more
        return false if @parser&.done? || @mode == ERRORED

        if @parser.nil?
          return false unless create_parser
        end
        target = @parser.ss.pos + LOOKAHEAD
        progress = false
        loop do
          return failed if !@parser.well_formed && @options & ParseFlags::RECOVER == 0
          break if @parser.done?

          # Whatever is complete in a string comes before the error that its end may cause.
          if (@exhausted && !@whole) || (@whole && @parser.ss.pos < @last_tag) || PushDriver.ready?(@parser)
            @parser.step
            progress = true
            break if @parser.ss.pos >= target
          elsif progress && @parser.well_formed
            break # what there is may be enough, so do not wait for more input
          elsif @whole
            @whole = false
          else
            chunk = IOSource.read_chunk(@io)
            @exhausted = chunk.nil?
            @parser.feed(@decoder.decode(chunk, @exhausted) || "", invalid: @decoder.invalid_offset)
            target = @parser.ss.pos + LOOKAHEAD
          end
        end
        # Recovering only means that the rest of this block has been looked at.
        return failed unless @parser.well_formed

        true
      end

      def failed
        @mode = ERRORED
        false
      end

      def create_parser
        text = @decoder.decode(@first_chunk, @exhausted)
        @first_chunk = nil
        @last_tag = text&.byterindex(">") || 0
        while text.nil?
          chunk = IOSource.read_chunk(@io)
          @exhausted = chunk.nil?
          text = @decoder.decode(chunk, @exhausted)
        end
        @parser = XMLParser.new(
          text, @builder, @options,
          doc: @doc, url: @url, label: @decoder.label, problem: @decoder.problem,
          invalid_offset: @decoder.invalid_offset
        )
        @builder.parser = @parser
      end
    end
  end

  module XML
    class Element
      # how much of the element PullCursor has seen
      attr_accessor :_progress
    end

    class Reader
      class << self
        undef_method :allocate

        def from_memory(string, url = nil, encoding = nil, options = nil)
          raise ArgumentError, "string cannot be nil" unless string

          source = String.try_convert(string) ||
            raise(TypeError, "no implicit conversion of #{Pure.describe(string)} into String")
          _open(string, source, url, encoding, options)
        end

        def from_io(io, url = nil, encoding = nil, options = nil)
          raise ArgumentError, "io cannot be nil" unless io

          _open(io, io, url, encoding, options)
        end

        private

        def _open(original, source, url, encoding, options)
          reader = Class.instance_method(:allocate).bind_call(self)
          reader.instance_variable_set(
            :@_cursor,
            Pure::PullCursor.new(
              source, url && Pure.cstr(url).dup, encoding && Pure.cstr(encoding).dup, options ? Integer(options) : 0
            ),
          )
          reader.send(:initialize, original, url, encoding)
          reader
        end
      end

      def read
        list = errors
        raise TypeError, "wrong argument type #{Pure.describe(list)} (expected Array)" unless list.is_a?(Array)

        status = @_cursor.read(list)
        doc = @_cursor.doc
        if doc._encoding.nil?
          @encoding ||= +"UTF-8"
          doc._encoding = @encoding.dup
        end
        return self if status
        return if status == false

        raise SyntaxError.aggregate(list) || RuntimeError.new("Error pulling: -1")
      end

      def attribute(name)
        return if name.nil?

        name = Pure.cstr(name)
        node = _element or return
        if name == "xmlns"
          return node._nsdefs&.find { |ns| ns._prefix.nil? }&.href
        end

        prefix, local = Pure.split_qname(name)
        return node._attr_value(name)&.dup if prefix.nil?
        return node._nsdefs&.find { |ns| ns._prefix == local }&.href if prefix == "xmlns"

        ns = node._find_ns(prefix)
        (ns ? node._attr_ns(local, ns._href)&._value : node._attr_value(name))&.dup
      end

      def attribute_at(index)
        return if index.nil?

        index = Integer(index)
        node = _element or return
        return if index < 0

        defs = node._nsdefs || []
        return defs[index].href if index < defs.length

        node._attrs&.[](index - defs.length)&.content
      end

      def attribute_count
        node = _element
        return 0 if node.nil? || @_cursor.ending

        (node._nsdefs&.length || 0) + (node._attrs&.length || 0)
      end

      def attribute_hash
        return {} unless attributes?

        node = _expand or return
        (node._attrs || []).to_h { |a| [a._name.dup, a.content] }
      end

      def namespaces
        return {} unless attributes?

        node = _expand or return
        (node._nsdefs || []).to_h { |ns| [ns._prefix ? "xmlns:#{ns._prefix}" : "xmlns", ns.href] }
      end

      def attributes?
        node = @_cursor.node
        !node.nil? && node._type == Pure::T_ELEMENT && !(node._attrs.nil? && node._nsdefs.nil?)
      end

      def base_uri
        node = @_cursor.node
        node && Pure::XInclude.base_uri(node)
      end

      def default?
        false
      end

      def depth
        @_cursor.node ? @_cursor.depth : 0
      end

      def empty_element?
        node = @_cursor.node
        return false unless node && node._type == Pure::T_ELEMENT && !@_cursor.ending

        node._first.nil? && node._progress & Pure::PullCursor::EMPTY != 0
      end

      def encoding
        @_cursor.node && @_cursor.doc._encoding&.dup || @encoding
      end

      def lang
        node = @_cursor.node
        node = node._parent if node && node._type != Pure::T_ELEMENT
        node&.lang
      end

      def local_name
        _node_name { |node| node._name.dup }
      end

      def name
        _node_name { |node| (prefix = node._ns&._prefix) ? "#{prefix}:#{node._name}" : node._name.dup }
      end

      def prefix
        node = @_cursor.node
        node._ns&._prefix&.dup if node && node._type == Pure::T_ELEMENT
      end

      def namespace_uri
        node = @_cursor.node
        node._ns&._href&.dup if node && node._type == Pure::T_ELEMENT
      end

      def node_type
        node = @_cursor.node
        return 0 if node.nil?

        case node._type
        when Pure::T_ELEMENT then @_cursor.ending ? 15 : 1
        when Pure::T_TEXT
          node.blank? ? 14 : 3
        when Pure::T_DTD then 10
        else node._type
        end
      end

      def state
        @_cursor.mode
      end

      def value
        node = @_cursor.node
        return if node.nil?

        case node._type
        when Pure::T_TEXT, Pure::T_CDATA, Pure::T_COMMENT, Pure::T_PI then node._content&.dup
        end
      end

      def value?
        node = @_cursor.node
        !node.nil? && [Pure::T_TEXT, Pure::T_CDATA, Pure::T_COMMENT, Pure::T_PI].include?(node._type)
      end

      def xml_version
        @_cursor.node && @_cursor.doc._version&.dup
      end

      def inner_xml
        node = _expand_for_output or return
        buffer = +""
        if node._type == Pure::T_ELEMENT
          node._each_child { |child| buffer << _dump(child) }
        end
        buffer
      end

      def outer_xml
        node = _expand_for_output
        if node.nil?
          exception = SyntaxError.aggregate(errors)
          raise exception if exception

          return
        end
        _dump(node)
      end

      private

      def _element
        node = @_cursor.node
        node if node && node._type == Pure::T_ELEMENT
      end

      def _node_name
        node = @_cursor.node
        return if node.nil?

        case node._type
        when Pure::T_TEXT then +"#text"
        when Pure::T_CDATA then +"#cdata-section"
        when Pure::T_COMMENT then +"#comment"
        when Pure::T_ELEMENT then yield node
        else node._name&.dup
        end
      end

      def _expand
        node = @_cursor.expand(errors)
        return node if node

        first = errors.first
        raise SyntaxError, first.to_s if first
      end

      def _expand_for_output
        @_cursor.node && @_cursor.expand(errors)
      end

      # Serialize a detached copy, so that inherited namespaces are declared on it.
      def _dump(node)
        if node._type == Pure::T_ELEMENT
          # An element's content is gone once its end tag has been reached.
          closed = @_cursor.ending && node.equal?(@_cursor.node)
          node = node._copy(@_cursor.doc, closed ? 2 : 1)
        end
        Pure::XMLSerializer.dump_node(node)
      end
    end
  end
end
