# frozen_string_literal: true

module Nokogiri
  module Pure
    # Turns parser events into calls on a user's SAX document.
    class SAXHandler
      attr_accessor :parser
      attr_reader :last_error

      def initialize(sax_parser, replace_entities: false, html: false)
        @document = sax_parser.document
        @replace = replace_entities
        @html = html
        @unread = 0
      end

      attr_writer :replace

      def column
        @parser.current_column(@parser.ss.pos - @unread)
      end

      def start_document(parser)
        unless @html || parser.standalone.nil? && !parser.declaration?
          standalone = { true => "yes", false => "no" }[parser.standalone]
          @document.xmldecl(parser.version&.dup, parser.encoding&.dup, standalone)
        end
        @document.start_document
      end

      def end_document
        @document.end_document
      end

      def doctype(_dtd)
      end

      def declaration(_decl, _dtd)
      end

      def error(error)
        @last_error = error if error.level >= ERROR
        message = "#{Pure.raw_message(error)}\n"
        (error.level == WARNING) ? @document.warning(message) : @document.error(message)
      end

      # Attributes from the DTD are always reported.
      def default_attributes?
        true
      end

      def start_element(entry, namespace, decls, attrs, _line, empty)
        # The position reported during this event is the one before the tag's final ">" or "/>".
        @unread = empty ? 2 : 1
        list = []
        if attrs
          i = 0
          while i < attrs.length
            attr = attrs[i]
            ns = attrs[i + 1]
            value = attrs[i + 2]
            value = case value
            when ReferenceValue then @replace ? value.to_s : value.escaped
            when DefaultValue then String.new(value)
            else (!@replace && value.include?("&")) ? value.gsub("&", "&#38;") : value
            end
            list << XML::SAX::Parser::Attribute.new(attr[2].dup, attr[1]&.dup, ns&._href&.dup, value)
            i += 3
          end
        end
        @document.start_element_namespace(
          entry[2].dup,
          list,
          entry[1]&.dup,
          namespace&._href&.dup,
          decls ? decls.map { |ns| [ns._prefix&.dup, ns._href.dup] } : [],
        )
        @unread = 0
      end

      def end_element(entry, namespace)
        @document.end_element_namespace(entry[2].dup, entry[1]&.dup, namespace&._href&.dup)
      end

      def html_start_element(name, attrs, _line)
        @document.start_element(name.dup, attrs ? attrs.map { |n, v| [n.dup, v] } : [])
      end

      def html_end_element(name)
        @document.end_element(name.dup)
      end

      def joins_text?
        false
      end

      def characters(str)
        @document.characters(str)
      end

      def cdata(str)
        @document.cdata_block(str)
      end

      def comment(str)
        @document.comment(str)
      end

      def processing_instruction(target, data)
        @document.processing_instruction(target, data)
      end

      def dtd_comment(_dtd, str)
        @document.comment(str)
      end

      def dtd_processing_instruction(_dtd, target, data)
        @document.processing_instruction(target, data)
      end

      def reference(name, entity)
        @document.reference(name, entity&._content&.dup)
      end

      def wants_entity_events?
        !@replace
      end

      def replace_entities?(_noent)
        @replace
      end

      def ignorable_whitespace?(_closing)
        false
      end
    end

    # Decodes a byte stream that arrives in arbitrary pieces.
    class StreamDecoder
      # +invalid_offset+ is where in the text returned last a malformed sequence was replaced
      attr_reader :label, :problem, :invalid_offset

      def initialize(encoding = nil)
        @pending = String.new(encoding: Encoding::BINARY)
        @forced = encoding
      end

      # Returns the text decoded so far (possibly empty), or nil if the encoding is still unknown.
      def decode(chunk, last)
        @pending << chunk.b if chunk
        @replaced = false
        unless @encoding
          return if !last && undecided?

          choose_encoding
        end
        text = (@encoding == Encoding::UTF_8) ? take_utf8(last) : take_converted(last)
        if @held_cr
          text = "\r#{text}"
          @held_cr = false
        end
        if !last && text.end_with?("\r")
          text = text.byteslice(0, text.bytesize - 1)
          @held_cr = true
        end
        text = text.gsub(/\r\n?/, "\n") if text.include?("\r")
        @invalid_offset = @replaced ? text.byteindex("\uFFFD") : nil
        text
      end

      private

      def undecided?
        return true if @pending.bytesize < 4
        return false if @forced

        @pending.start_with?("<?xm") && !@pending.include?(">") && @pending.bytesize < 1024
      end

      def choose_encoding
        input = DecodedInput.new(@pending.byteslice(0, 1024), @forced)
        @label = input.label
        @problem = input.problem
        bom = Encodings.sniff(@pending)
        @encoding = @forced ? Encodings.resolve_utf16(Encodings.find(@forced) || Encoding::UTF_8, @pending) : nil
        if bom && (@encoding.nil? || @encoding == bom[1])
          @encoding = bom[1]
          @pending = @pending.byteslice(bom[2]..)
        end
        if @encoding.nil? && (match = DecodedInput::DECLARATION.match(@pending.byteslice(0, 1024)))
          @encoding = Encodings.find(match[2])
          @encoding = nil if @encoding && !@encoding.ascii_compatible?
        end
        @encoding ||= Encoding::UTF_8
        @converter = Encoding::Converter.new(@encoding, Encoding::UTF_8) if @encoding != Encoding::UTF_8
      end

      def take_utf8(last)
        text = @pending.force_encoding(Encoding::UTF_8)
        tail = 0
        unless last || text.valid_encoding?
          # an incomplete character at the very end is at most three bytes
          (1..3).each do |n|
            byte = text.getbyte(-n) or break
            next if byte & 0xC0 == 0x80

            needed = if byte >= 0xF0
              4
            elsif byte >= 0xE0
              3
            else
              (byte >= 0xC0) ? 2 : 1
            end
            tail = n if needed > n
            break
          end
        end
        @pending = text.byteslice(text.bytesize - tail, tail).b
        text = text.byteslice(0, text.bytesize - tail)
        return text if text.valid_encoding?

        @replaced = true
        text.scrub("\uFFFD")
      end

      def take_converted(last)
        out = +""
        source = @pending
        loop do
          result = @converter.primitive_convert(source, out, out.bytesize, nil, partial_input: !last)
          break unless result == :invalid_byte_sequence || result == :undefined_conversion || result == :incomplete_input

          @replaced = true
          out << "\uFFFD"
          break if result == :incomplete_input
        end
        out
      end
    end
  end

  module XML
    module SAX
      class Parser
        private

        def initialize_native
          self
        end
      end

      class ParserContext
        class << self
          undef_method :allocate

          def _new(source, encoding, filename = nil)
            ctx = Class.instance_method(:allocate).bind_call(self)
            ctx._setup(source, encoding, filename)
            ctx
          end

          def native_io(io, encoding)
            raise TypeError, "argument expected to respond to :read" unless io.respond_to?(:read)

            check_encoding(encoding)
            _new(io, encoding)
          end

          def native_memory(input, encoding)
            Pure.check_string(input)
            raise "input string cannot be empty" if input.empty?

            check_encoding(encoding)
            _new(input, encoding)
          end

          def native_file(filename, encoding)
            check_encoding(encoding)
            path = Pure.cstr(filename)
            raise "failed to create xml sax parser context" unless File.file?(path)

            _new(File.binread(path), encoding, path)
          end

          private

          def check_encoding(encoding)
            return if encoding.nil? || encoding.is_a?(Encoding)

            raise TypeError, "argument must be an Encoding object"
          end
        end

        def _setup(source, encoding, filename)
          @source = source
          @encoding_label = encoding&.name
          @filename = filename
          @options = Pure::ParseFlags::DTDLOAD & 0
          @parser = nil
        end

        def parse_with(sax_parser)
          raise ArgumentError, "argument must be a Nokogiri::XML::SAX::Parser" unless sax_parser.is_a?(Parser)

          bytes = @source.is_a?(String) ? @source : Pure::IOSource.read_all(@source)
          input = Pure::DecodedInput.new(bytes, @encoding_label)
          handler = @handler = Pure::SAXHandler.new(sax_parser, replace_entities: replace_entities)
          @parser = Pure::XMLParser.new(
            input.text, handler, @options,
            doc: XML::Document._blank, url: @filename, label: input.label, problem: input.problem,
            invalid_offset: input.invalid_offset
          )
          handler.parser = @parser
          @parser.parse
          nil
        end

        def replace_entities=(value)
          _flag(Pure::ParseFlags::NOENT, value)
        end

        def replace_entities
          @options & Pure::ParseFlags::NOENT != 0
        end

        def recovery=(value)
          _flag(Pure::ParseFlags::RECOVER, value)
        end

        def recovery
          @options & Pure::ParseFlags::RECOVER != 0
        end

        def line
          @parser&.current_line
        end

        def column
          @handler&.column
        end

        private

        def _flag(flag, value)
          @options = value ? @options | flag : @options & ~flag
          @parser&.options = @options
        end
      end

      class PushParser
        def options
          _state
          @_options
        end

        def options=(options)
          _state
          @_options = Integer(options)
          @_parser&.options = @_options
          nil
        end

        def replace_entities
          options & Pure::ParseFlags::NOENT != 0
        end

        def replace_entities=(value)
          _state
          self.options = value ? @_options | Pure::ParseFlags::NOENT : @_options & ~Pure::ParseFlags::NOENT
        end

        private

        def _state
          return if @_options

          raise "Uninitialized #{self.class} struct (null data pointer)"
        end

        def initialize_native(sax_parser, filename)
          @_sax_parser = sax_parser
          @_filename = filename && Pure.cstr(filename)
          @_options = 0
          @_decoder = Pure::StreamDecoder.new
          @_finished = false
          self
        end

        def native_write(chunk, last)
          _state
          chunk = String.try_convert(chunk) || raise(TypeError, "no implicit conversion of #{Pure.describe(chunk)} into String") unless chunk.nil?
          last = last == true
          return _finish_write if @_finished

          text = @_decoder.decode(chunk, last)
          if text && @_parser.nil?
            return self if text.empty? && !last

            handler = Pure::SAXHandler.new(@_sax_parser)
            @_handler = handler
            @_parser = Pure::XMLParser.new(
              text, handler, @_options,
              doc: XML::Document._blank, url: @_filename, label: @_decoder.label, problem: @_decoder.problem,
              invalid_offset: @_decoder.invalid_offset
            )
            handler.parser = @_parser
          elsif text
            @_parser.feed(text, invalid: @_decoder.invalid_offset)
          end
          if @_parser
            @_handler.replace = replace_entities
            last ? @_parser.parse : Pure::PushDriver.run(@_parser)
          end
          @_finished = last
          _finish_write
        end

        def _finish_write
          if @_handler&.last_error && @_options & Pure::ParseFlags::RECOVER == 0
            raise @_handler.last_error
          end

          self
        end
      end
    end
  end

  module Pure
    # Lets the parser take a step only when the construct it is looking at is completely buffered.
    module PushDriver
      TEXT_THRESHOLD = 300

      class << self
        def run(parser)
          parser.step while !parser.done? && ready?(parser)
        end

        def ready?(parser)
          src = parser.src
          pos = parser.ss.pos
          size = src.bytesize
          if parser.phase != :content
            return false if pos >= size

            if parser.phase == :start
              return true unless src.start_with?("<?xml")

              return src.include?("?>")
            end
            pos += 1 while (byte = src.getbyte(pos)) && (byte == 0x20 || (byte >= 9 && byte <= 13))
            return false if pos >= size
            return true if src.getbyte(pos) != 0x3C
          end
          case src.getbyte(pos)
          when nil then false
          when 0x26 then !src.byteindex(/[^&\p{Word}#:.-]/, pos).nil?
          when 0x3C then markup_ready?(parser, src, pos, size)
          else
            !src.byteindex(/[<&]/, pos).nil? || (size - pos > TEXT_THRESHOLD && !src.end_with?("]"))
          end
        end

        private

        def markup_ready?(_parser, src, pos, size)
          case src.getbyte(pos + 1)
          when nil then false
          when 0x3F then !src.byteindex("?>", pos + 2).nil?
          when 0x21
            rest = src.byteslice(pos, 9)
            if rest.start_with?("<!--") then !src.byteindex("-->", pos + 4).nil?
            elsif rest.start_with?("<![CDATA[") then !src.byteindex("]]>", pos + 9).nil?
            elsif rest.start_with?("<!DOCTYPE") then doctype_ready?(src, pos + 9)
            elsif size - pos < 9 then false
            else !src.byteindex(">", pos).nil?
            end
          else tag_ready?(src, pos)
          end
        end

        def tag_ready?(src, pos)
          !src.byteslice(pos..).match(/\A(?:[^"'>]|"[^"]*"|'[^']*')*>/).nil?
        end

        def doctype_ready?(src, pos)
          rest = src.byteslice(pos..)
          literal = /"[^"]*"|'[^']*'/
          rest.match?(/\A(?:[^"'>\[]|#{literal})*>/) ||
            rest.match?(/\A(?:[^"'>\[]|#{literal})*\[(?:[^"'\]<]|#{literal}|<!--.*?-->|<\?.*?\?>|<(?!!--|\?)(?:[^"'>]|#{literal})*>)*\][ \t\r\n]*>/m)
        end
      end
    end
  end
end
