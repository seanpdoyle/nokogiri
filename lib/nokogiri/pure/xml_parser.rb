# frozen_string_literal: true

require "strscan"

module Nokogiri
  module Pure
    module Chars
      name_start = "A-Z_a-z\\u00C0-\\u00D6\\u00D8-\\u00F6\\u00F8-\\u02FF\\u0370-\\u037D\\u037F-\\u1FFF" \
        "\\u200C-\\u200D\\u2070-\\u218F\\u2C00-\\u2FEF\\u3001-\\uD7FF\\uF900-\\uFDCF\\uFDF0-\\uFFFD" \
        "\\u{10000}-\\u{EFFFF}"
      name_char = "#{name_start}\\-.0-9\\u00B7\\u0300-\\u036F\\u203F-\\u2040"
      # Production [4] and [4a] of XML 1.0 (fifth edition), split around the colon
      NCNAME = /[#{name_start}][#{name_char}]*/
      # nearly every real-world name is ASCII, which the regexp engine matches much faster
      NAME = /[A-Za-z_:][A-Za-z0-9_:\-.]*+(?![^\x00-\x7F])|[:#{name_start}][:#{name_char}]*/
      NMTOKEN = /[:#{name_char}]+/
      NCNAME_ONLY = /\A#{NCNAME}\z/
      NAME_ONLY = /\A[:#{name_start}][:#{name_char}]*\z/
      NMTOKEN_ONLY = /\A#{NMTOKEN}\z/
      INVALID = /[\x00-\x08\x0B\x0C\x0E-\x1F\uFFFE\uFFFF]/
      WS = /[ \t\r\n]+/

      # Whether all characters are allowed in XML. Counting is far faster than matching INVALID.
      def self.all_valid?(str)
        str.count("\x00-\x08\x0B\x0C\x0E-\x1F") == 0 && !str.include?("\uFFFE") && !str.include?("\uFFFF")
      end

      def self.valid?(code)
        return code == 0x9 || code == 0xA || code == 0xD if code < 0x20

        code <= 0xD7FF || (code >= 0xE000 && code <= 0xFFFD) || (code >= 0x10000 && code <= 0x10FFFF)
      end
    end

    module ParseFlags
      RECOVER = 1 << 0
      NOENT = 1 << 1
      DTDLOAD = 1 << 2
      DTDATTR = 1 << 3
      DTDVALID = 1 << 4
      NOERROR = 1 << 5
      NOWARNING = 1 << 6
      PEDANTIC = 1 << 7
      NOBLANKS = 1 << 8
      XINCLUDE = 1 << 10
      NONET = 1 << 11
      NSCLEAN = 1 << 13
      NOCDATA = 1 << 14
      HUGE = 1 << 19
      BIG_LINES = 1 << 22
    end

    # Bytes in, text out: decide on an encoding and normalize line endings.
    class DecodedInput
      attr_reader :text, :label, :problem, :invalid_offset

      DECLARATION = /\A<\?xml[ \t\r\n][^>]*?encoding[ \t\r\n]*=[ \t\r\n]*(["'])([^"'>]*)\1/n

      def initialize(bytes, forced = nil)
        bytes = bytes.b
        bom = Encodings.sniff(bytes)
        encoding = nil
        if forced
          encoding = Encodings.find(forced)
          @label = forced
          if encoding.nil?
            @problem = forced
            encoding = Encoding::UTF_8
          end
          encoding = Encodings.resolve_utf16(encoding, bytes)
        elsif bom
          @label = bom[0]
          encoding = bom[1]
        end
        if bom && bom[2] > 0 && (encoding == bom[1])
          bytes = bytes.byteslice(bom[2]..)
        end
        if encoding.nil?
          if (match = DECLARATION.match(bytes.byteslice(0, 1024)))
            declared = match[2].force_encoding(Encoding::UTF_8).scrub
            encoding = Encodings.find(declared)
            if encoding.nil?
              @problem = declared
            elsif !encoding.ascii_compatible? || encoding.dummy? && encoding != Encoding::CP50221
              encoding = nil # it was readable as ASCII, so this cannot be true
            end
          end
          encoding ||= Encoding::UTF_8
        end
        text, damaged = Encodings.to_utf8(bytes, encoding)
        if damaged && encoding == Encoding::UTF_8
          @invalid_offset = first_invalid_offset(text)
          text = text.scrub("\uFFFD")
        elsif damaged
          @invalid_offset = text.byteindex("\uFFFD")
        end
        if text.include?("\r")
          @invalid_offset -= text.byteslice(0, @invalid_offset).scan("\r\n").length if @invalid_offset
          text = text.gsub(/\r\n?/, "\n")
        end
        @text = text
      end

      private

      def first_invalid_offset(text)
        offset = 0
        text.each_char do |c|
          return offset unless c.valid_encoding?

          offset += c.bytesize
        end
        nil
      end
    end

    # An attribute value that still contains references to general entities.
    # +parts+ alternates between text (String) and entity names (Symbol).
    class ReferenceValue
      attr_reader :parts, :text

      def initialize(parts, text)
        @parts = parts
        @text = text
      end

      def escaped
        parts.map { |p| p.is_a?(Symbol) ? "&#{p};" : p.gsub("&", "&#38;") }.join
      end
    end

    # A non-validating XML 1.0 processor with namespaces.
    #
    # The parser is a flat state machine: #step consumes exactly one construct (a tag, a run of text,
    # a comment, ...) and reports it to a handler. Nesting lives in explicit stacks, so the same code
    # serves whole-document parsing (step until done), the push parser (step while a complete
    # construct is buffered) and the Reader (step until a node turns up), and document depth never
    # consumes Ruby stack.
    class XMLParser
      include ParseFlags

      MAX_NAME = 50_000
      MAX_TEXT = 10_000_000
      MAX_HUGE = 1_000_000_000
      MAX_DEPTH = 256
      MAX_DEPTH_HUGE = 2048
      ENTITY_OVERHEAD = 20
      ALLOWED_EXPANSION = 1_000_000
      MAX_AMPLIFICATION = 5
      MAX_ENTITY_DEPTH = 40

      attr_reader :doc, :handler, :options, :version, :encoding, :standalone, :phase, :names, :well_formed, :ss
      attr_accessor :url, :ns_map

      # An entity being parsed in place of the reference to it.
      InputFrame = Struct.new(:ss, :src, :entity, :depth, :next_newline, :line, :line_start, :invalid_offset, :url)

      def initialize(text, handler, options, doc:, url: nil, label: nil, problem: nil, invalid_offset: nil)
        @src = text
        @ss = StringScanner.new(text)
        @handler = handler
        @options = options
        @doc = doc
        @url = url
        @recover = options & RECOVER != 0
        @noent = options & NOENT != 0
        @noblanks = options & NOBLANKS != 0
        @huge = options & HUGE != 0
        @encoding = label
        @encoding_problem = problem
        @invalid_offset = invalid_offset
        @phase = :start
        @well_formed = true
        @muted = false # libxml2 calls this "disableSAX"
        @halted = false
        @frames = nil
        @names = [] # qname entries of the open elements
        @bindings = []
        @saved_maps = []
        @lines = []
        @ns_map = {}
        @entries = {}
        @line = 1
        @line_start = 0
        @next_newline = text.byteindex("\n") || text.bytesize + 1
        @joins_text = handler.joins_text?
        @clean = Chars.all_valid?(text)
        # whether "]]>" occurs anywhere: text without it needs no further checks
        @terminators = text.include?("]]>")
        @expanded = 0
        @external_size = 0
        @standalone = nil
        @partial = false
        @fragment = false
      end

      def options=(options)
        @options = options
        @recover = options & RECOVER != 0
        @noent = options & NOENT != 0
        @noblanks = options & NOBLANKS != 0
        @huge = options & HUGE != 0
      end

      def parse
        step until @phase == :done
        @well_formed
      end

      def declaration?
        @declaration == true
      end

      def done?
        @phase == :done
      end

      def muted?
        @muted
      end

      def depth
        @names.length
      end

      # Parse external parsed entities and fragments: content only, in a given context.
      def begin_content(ns_map, phase_options = {})
        @phase = :content
        @fragment = true
        @ns_map = ns_map
        phase_options.each { |k, v| instance_variable_set(k, v) }
        self
      end

      def step
        case @phase
        when :content then step_content
        when :start then step_start
        when :prolog then step_misc
        when :epilog then step_misc
        end
      end

      # --- positions and errors ------------------------------------------------------------------

      def line_at(pos)
        while pos > @next_newline
          @line += 1
          @line_start = @next_newline + 1
          @next_newline = @src.byteindex("\n", @line_start) || @src.bytesize + 1
        end
        @line
      end

      def current_line
        return @frames.first.line if @frames && !@frames.empty?

        line_at(@ss.pos)
      end

      def current_column(pos = @ss.pos)
        if @frames && !@frames.empty?
          outer = @frames.first
          return outer.src.byteslice(outer.line_start, outer.ss.pos - outer.line_start).length + 1
        end
        line_at(pos)
        # an error may be about something before the line that the parser has got to
        start = (pos < @line_start) ? line_start_before(pos) : @line_start
        @src.byteslice(start, pos - start).length + 1
      end

      def line_start_before(pos)
        (@src.byteslice(0, pos).byterindex("\n") || -1) + 1
      end

      def line_number(pos)
        return @frames.first.line if @frames && !@frames.empty?
        return @line if pos >= @line_start

        @line - @src.byteslice(pos, @line_start - pos).count("\n")
      end

      def report(level, code, message, domain: Domain::PARSER, str1: nil, str2: nil, str3: nil, int1: 0, pos: @ss.pos, path: nil)
        return if level == WARNING && @options & NOWARNING != 0

        column = current_column(pos)
        @handler.error(Pure.error(
          message,
          domain: domain,
          code: code,
          level: level,
          line: line_number(pos),
          column: column,
          file: @url,
          path: path,
          str1: str1&.dup,
          str2: str2&.dup,
          str3: str3&.dup,
          int1: int1,
        ))
      end

      def fatal(code, message, str1: nil, str2: nil, int1: 0, pos: @ss.pos, domain: Domain::PARSER)
        report(FATAL, code, message, str1: str1, str2: str2, int1: int1, pos: pos, domain: domain) unless @halted
        @well_formed = false
        @muted = true unless @recover
        nil
      end

      # Give up on the rest of the input.
      def halt
        @halted = true
        finish
      end

      # Stop reporting without telling the handler (used when a handler wants out).
      def stop
        @halted = true
        @phase = :done
      end

      private

      def finish
        return if @phase == :done

        @phase = :done
        @handler.end_document
      end

      def skip_ws
        @ss.skip(Chars::WS)
      end

      # --- prolog and epilog ---------------------------------------------------------------------

      def step_start
        if @src.empty?
          fatal(4, "Document is empty")
          return finish
        end

        if @ss.match?(/<\?xml[ \t\r\n]/)
          xml_declaration
        elsif @encoding_problem
          encoding_problem
        end
        @doc._version ||= +(@version || "1.0")
        @doc._encoding = @encoding&.dup if @encoding
        @doc._standalone = @standalone
        @phase = :prolog
        @handler.start_document(self) unless @muted
      end

      def encoding_problem
        fatal(32, "Unsupported encoding: #{@encoding_problem}", str1: @encoding_problem)
        @encoding_problem = nil
      end

      def xml_declaration
        @declaration = true
        @ss.pos += 5
        skip_ws
        if @ss.skip(/version/)
          skip_ws
          fatal(75, "expected '='") unless @ss.skip(/=/)
          skip_ws
          if (value = quoted_literal(/[0-9]\.[0-9A-Za-z_.:-]*|[^"']*/))
            @version = value
            if value != "1.0"
              if value.match?(/\A1\.[0-9]+\z/)
                report(WARNING, 97, "Unsupported version '#{value}'", str1: value)
              else
                fatal(108, "Unsupported version '#{value}'", str1: value)
              end
            end
          end
        else
          fatal(96, "Malformed declaration expecting version")
        end

        spaced = skip_ws
        if @ss.match?(/encoding/)
          fatal(65, "Blank needed here") unless spaced
          @ss.pos += 8
          skip_ws
          fatal(75, "expected '='") unless @ss.skip(/=/)
          skip_ws
          if (value = quoted_literal(/[A-Za-z][A-Za-z0-9._-]*/))
            @encoding ||= value
            encoding_problem if @encoding_problem
          else
            fatal(79, "Invalid XML encoding name")
          end
          spaced = skip_ws
        end

        if @ss.match?(/standalone/)
          fatal(65, "Blank needed here") unless spaced
          @ss.pos += 10
          skip_ws
          fatal(75, "expected '='") unless @ss.skip(/=/)
          skip_ws
          if (quote = @ss.scan(/["']/))
            case @ss.scan(/yes|no/)
            when "yes" then @standalone = true
            when "no" then @standalone = false
            else fatal(78, "standalone accepts only 'yes' or 'no'")
            end
            fatal(34, "String not closed expecting \" or '") unless @ss.skip((quote == '"') ? /"/ : /'/)
          else
            fatal(33, "String not started expecting ' or \"")
          end
          skip_ws
        end

        return if @ss.skip(/\?>/)

        if @ss.skip(/>/)
          fatal(57, "parsing XML declaration: '?>' expected")
        else
          fatal(57, "parsing XML declaration: '?>' expected")
          @ss.skip_until(/>/) || @ss.terminate
        end
      end

      def quoted_literal(regexp)
        quote = @ss.scan(/["']/)
        return fatal(33, "String not started expecting ' or \"") unless quote

        value = @ss.scan(regexp)
        fatal(34, "String not closed expecting \" or '") unless @ss.skip((quote == '"') ? /"/ : /'/)
        value
      end

      def step_misc
        skip_ws
        check_invalid
        byte = @ss.peek_byte
        if byte.nil?
          fatal(4, "Start tag expected, '<' not found") if @phase == :prolog
          return finish
        end

        if byte == 0x3C # <
          case @src.getbyte(@ss.pos + 1)
          when 0x3F then return processing_instruction # ?
          when 0x21 # !
            return comment if @ss.match?(/<!--/)

            if @phase == :prolog && @ss.match?(/<!DOCTYPE/) && !@seen_doctype
              @seen_doctype = true
              return DTDParser.new(self).doctype
            end
          end
        end

        if @phase == :epilog
          fatal(5, "Extra content at the end of the document") if @well_formed
          return finish
        end

        if byte != 0x3C
          fatal(4, "Start tag expected, '<' not found")
          return finish
        end

        @phase = :content
        root = start_tag
        return finish if @phase == :done || root.nil?

        # an empty root element has already been closed again
        @phase = :epilog if @names.empty?
      end

      # --- content -------------------------------------------------------------------------------

      def step_content
        pos = @ss.pos
        case @src.getbyte(pos)
        when 0x3C # <
          case @src.getbyte(pos + 1)
          when 0x2F then end_tag(pos) # /
          when 0x21 # !
            if @ss.match?(/<!--/) then comment
            elsif @ss.match?(/<!\[CDATA\[/) then cdata_section
            else start_tag
            end
          when 0x3F then processing_instruction # ?
          else start_tag
          end
        when 0x26 then reference # &
        when nil then end_of_input
        else text(pos)
        end
        @phase = :epilog if @names.empty? && !@fragment && @phase == :content
      end

      def end_of_input
        return pop_entity if @frames && !@frames.empty?

        if @names.length > (@base_depth || 0)
          entry = @names.last
          if @well_formed
            fatal(77, "Premature end of data in tag #{entry[0]} line #{@lines.last}", str1: entry[0], int1: @lines.last)
          end
          close_all
        end
        finish
      end

      # The builder already has every element in place, so there is nothing to report here.
      def close_all
        @names.clear
      end

      def check_invalid
        return if @invalid_offset.nil? || @ss.pos < @invalid_offset

        offset = @invalid_offset
        @invalid_offset = nil
        fatal(81, "Invalid bytes in character encoding", pos: offset, domain: Domain::IO)
      end

      def text(pos)
        stop = @src.byteindex("<", pos) || @src.bytesize
        str = @src.byteslice(pos, stop - pos)
        if str.include?("&")
          return if @clean && @joins_text && !@muted && @well_formed && whole_text(pos, stop, str)

          stop = @src.byteindex("&", pos)
          str = @src.byteslice(pos, stop - pos)
        end
        if !@clean && (bad = str.byteindex(Chars::INVALID))
          return invalid_text(pos, str, bad)
        end
        if @terminators && str.include?("]]>")
          bad = str.byteindex("]]>")
          @handler.characters(str.byteslice(0, bad)) if bad > 0 && !@muted
          @ss.pos = pos + bad
          fatal(62, "Sequence ']]>' not allowed in content")
          @ss.pos += 1
          rest = @src.byteslice(pos + bad + 1, stop - pos - bad - 1)
          @handler.characters(rest) unless @muted
          @ss.pos = stop
          return
        end
        if stop - pos > MAX_TEXT && !@huge
          @ss.pos = stop
          fatal(114, "Resource limit exceeded: Text node too long, try XML_PARSE_HUGE")
          return halt
        end
        @ss.pos = stop
        check_invalid if @invalid_offset
        return if @muted
        return if @noblanks && ignorable?(str, stop)

        @handler.characters(str)
      end

      # Text whose only references are to the predefined entities can go to the handler in one piece.
      def whole_text(pos, stop, str)
        return false if (@terminators && str.include?("]]>")) || stop - pos > MAX_TEXT || @invalid_offset

        first = str.byteindex("&")
        decoded = Escape.decode(str) or return false
        # the line number is that of the first event, as if there had been several
        @ss.pos = pos + first
        @handler.characters(decoded)
        @ss.pos = stop
        true
      end

      def invalid_text(pos, str, bad)
        @handler.characters(str.byteslice(0, bad)) if bad > 0 && !@muted
        @ss.pos = pos + bad
        char = @ss.match?(/./m) && @ss.matched
        fatal(9, "PCDATA invalid Char value #{char.ord}", int1: char.ord)
        @ss.pos += char.bytesize
      end

      # Whitespace between tags, as opposed to the whole content of an element.
      def ignorable?(str, stop)
        return false if str.match?(/[^ \t\r\n]/)
        return false unless @src.getbyte(stop) == 0x3C
        return false if @names.empty? || @preserve_space&.last

        @handler.ignorable_whitespace?(@src.getbyte(stop + 1) == 0x2F)
      end

      def cdata_section
        start = @ss.pos + 9
        stop = @src.byteindex("]]>", start)
        if stop.nil?
          rest = @src.byteslice(start..)
          @ss.terminate
          shown = rest[0...-2] || ""
          fatal(63, "CData section not finished\n#{shown[0, 50]}", str1: shown)
          return halt
        end
        if stop - start > (@huge ? MAX_HUGE : MAX_TEXT)
          fatal(114, "CData section too big found")
          return halt
        end
        str = @src.byteslice(start, stop - start)
        if !@clean && (bad = str.byteindex(Chars::INVALID))
          @ss.pos = start + bad
          fatal(63, "CData section not finished\n#{str.byteslice(0, bad)[0, 50]}", str1: str.byteslice(0, bad))
          @ss.pos = start
          return
        end
        @ss.pos = stop + 3
        check_invalid if @invalid_offset
        @handler.cdata(str) unless @muted
      end

      def reference
        start = @ss.pos
        if @src.getbyte(start + 1) == 0x23 # &#
          code = character_reference
          @handler.characters([code].pack("U")) if code && !@muted
          return
        end

        name = entity_reference_name
        return if name.nil?

        if (chr = PREDEFINED_ENTITIES[name])
          @handler.characters(chr.dup) if @well_formed
          return
        end

        entity = lookup_entity(name)
        if entity.nil?
          @handler.reference(name, nil) unless @muted || @noent
          return
        end
        # Like libxml2, stop trusting references once the document has turned out to be malformed.
        return unless @well_formed

        return fatal(28, "Entity reference to unparsed entity #{name}", str1: name) if entity._entity_type == 3

        expand_entity(name, entity)
      end

      # Consumes "&name;" and returns the name.
      def entity_reference_name
        @ss.pos += 1
        name = @ss.scan(Chars::NAME)
        return fatal(68, "xmlParseEntityRef: no name") if name.nil?
        return fatal(23, "EntityRef: expecting ';'") unless @ss.skip(/;/)

        name
      end

      def lookup_entity(name)
        entity = @doc._entity(name)
        return entity if entity

        # Without the complete DTD this may be somebody else's fault: section 4.1, "Entity Declared"
        if @standalone || (!@has_pe_refs && !external_subset?)
          fatal(26, "Entity '#{name}' not defined", str1: name)
        elsif @noent || @options & DTDLOAD != 0
          report(ERROR, 27, "Entity '#{name}' not defined", str1: name)
        else
          report(WARNING, 27, "Entity '#{name}' not defined", str1: name)
        end
        nil
      end

      def external_subset?
        dtd = @doc._int_subset
        dtd && (dtd._external_id || dtd._system_id)
      end

      def character_reference
        if @ss.skip(/&#x/)
          digits = @ss.scan(/\h*/)
          bad = @ss.peek_byte != 0x3B
          code = (digits.length > 8) ? 0x110000 : digits.to_i(16)
          fatal(6, "CharRef: invalid hexadecimal value") if bad
        else
          @ss.pos += 2
          digits = @ss.scan(/[0-9]*/)
          bad = @ss.peek_byte != 0x3B
          code = (digits.length > 10) ? 0x110000 : digits.to_i
          fatal(7, "CharRef: invalid decimal value") if bad
        end
        code = 0 if bad
        @ss.pos += 1 unless bad
        return code if Chars.valid?(code)

        if code >= 0x110000
          fatal(9, "xmlParseCharRef: character reference cannot exceed 0x10FFFF")
        else
          fatal(9, "xmlParseCharRef: invalid xmlChar value #{code}", int1: code)
        end
      end

      # --- entities ------------------------------------------------------------------------------

      def expand_entity(name, entity)
        replace = @handler.replace_entities?(@noent)
        first_use = !entity._checked
        if first_use
          return unless load_external(entity, replace)

          size = measure(entity)
          return if size.nil?
        end
        if entity._external? && entity._content.nil?
          @handler.reference(name, entity) unless @muted || replace
          return
        end
        return unless account_for(entity)

        if replace
          push_entity(entity) unless @muted
        else
          if @handler.wants_entity_events?
            parse_entity_events(entity) unless entity._external?
          elsif first_use && !entity._external?
            check_entity(entity)
          end
          @handler.reference(name, entity) unless @muted
        end
      end

      def load_external(entity, replace)
        return true unless entity._external? && entity._content.nil?
        return true if !replace && @options & DTDVALID == 0

        entity._checked = true
        input = ExternalLoader.load(self, entity._uri || entity._system_id, nil)
        return replace ? nil : true if input.nil?

        text = input.text
        text = text.sub(/\A<\?xml[ \t\r\n][^>]*\?>/, "")
        entity._content = text
        @external_size += text.bytesize
        true
      end

      # Total size after full expansion. nil (with an error) when the entity refers to itself.
      def measure(entity, trail = [])
        return entity._expanded_size if entity._expanded_size

        if trail.any? { |e| e.equal?(entity) }
          fatal(89, "Detected an entity reference loop", pos: @ss.pos)
          halt
          return
        end
        trail += [entity]
        content = entity._content || ""
        size = content.bytesize
        if content.include?("&") && entity._entity_type != 6
          content.scan(/&([^#;&][^;&]*);/) do |(name)|
            inner = @doc._entity(name)
            next if inner.nil?

            inner_size = measure(inner, trail)
            return nil if inner_size.nil?

            size += inner_size + ENTITY_OVERHEAD
            size = 1 << 40 if size > 1 << 40
          end
        end
        entity._checked = true
        entity._expanded_size = size
      end

      public

      # External entities count as input the first time they are read.
      attr_accessor :external_size

      # Guard against exponential ("billion laughs") and quadratic blowup.
      def account_for(entity)
        account_for_copy(entity._expanded_size || 0)
      end

      def account_for_copy(size)
        @expanded += size + ENTITY_OVERHEAD
        return true if @expanded <= ALLOWED_EXPANSION

        consumed = outer_position
        return true if @expanded / MAX_AMPLIFICATION <= consumed

        fatal(114, "Maximum entity amplification factor exceeded, see xmlCtxtSetMaxAmplification.")
        halt
        false
      end

      private

      def outer_position
        @external_size + (@consumed_before || 0) + ((@frames && !@frames.empty?) ? @frames.first.ss.pos : @ss.pos)
      end

      def push_entity(entity)
        content = entity._content
        return if content.nil? || content.empty?

        unless content.match?(/[&<\]]/) || !(@clean || !content.match?(Chars::INVALID))
          return @handler.characters(content.dup)
        end

        if @frames && @frames.length >= MAX_ENTITY_DEPTH
          fatal(114, "Excessive entity nesting")
          return halt
        end
        line_at(@ss.pos)
        frame = InputFrame.new(@ss, @src, entity, @names.length, @next_newline, @line, @line_start, @invalid_offset, @url)
        (@frames ||= []) << frame
        @src = content
        @ss = StringScanner.new(content)
        @next_newline = content.bytesize + 1
        @invalid_offset = nil
        @clean &&= Chars.all_valid?(content)
        @terminators ||= content.include?("]]>")
      end

      def pop_entity
        frame = @frames.last
        while @names.length > frame.depth
          entry = @names.last
          pop_frame
          fatal(77, "Premature end of data in tag #{entry[0]} line #{@lines.last}", str1: entry[0], int1: @lines.last)
          close_element
          @frames << frame
        end
        pop_frame
      end

      def pop_frame
        frame = @frames.pop
        @ss = frame.ss
        @src = frame.src
        @next_newline = frame.next_newline
        @line = frame.line
        @line_start = frame.line_start
        @invalid_offset = frame.invalid_offset
      end

      # SAX without entity replacement still sees the entity's content, once.
      def parse_entity_events(entity)
        content = entity._content
        return if content.nil? || content.empty?
        return @handler.characters(content.dup) unless content.match?(/[&<]/)

        sub = XMLParser.new(content, NestedHandler.new(@handler), @options, doc: @doc, url: @url)
        sub.begin_content(@ns_map.dup)
        sub.parse
      end

      def check_entity(entity)
        content = entity._content
        return unless content && content.include?("<")

        errors = []
        sub = XMLParser.new(content, NullHandler.new(errors), @options, doc: @doc, url: @url)
        sub.begin_content(@ns_map.dup)
        sub.parse
        errors.each do |e|
          next if e.level != FATAL

          fatal(e.code, e.message.sub(/\A\d+:\d+: \w+: /, ""), str1: e.str1)
        end
      end

      # --- tags ----------------------------------------------------------------------------------

      # [qname, prefix, local name, malformed?]
      def entry_for(name)
        @entries[name] ||= begin
          name = -name
          first = name.index(":")
          if first.nil?
            [name, nil, name, false].freeze
          elsif first == 0 || first == name.length - 1 || name.index(":", first + 1) ||
              !name[(first + 1)..].match?(Chars::NCNAME_ONLY)
            [name, nil, name, true].freeze
          else
            [name, -name[0, first], -name[(first + 1)..], false].freeze
          end
        end
      end

      ATTRIBUTE = /[ \t\r\n]+([A-Za-z_][A-Za-z0-9_:\-.]*)[ \t\r\n]*=[ \t\r\n]*(?:"([^"<&\x00-\x1F\u{FFFE}\u{FFFF}]*)"|'([^'<&\x00-\x1F\u{FFFE}\u{FFFF}]*)')/
      TAG_END = %r{[ \t\r\n]*(/?)>}
      private_constant :ATTRIBUTE, :TAG_END

      def start_tag
        ss = @ss
        ss.pos += 1
        name = ss.scan(Chars::NAME)
        if name.nil?
          return fatal(68, "StartTag: invalid element name")
        elsif name.length > MAX_NAME && !@huge
          fatal(110, "Name too long: NCName")
          fatal(68, "StartTag: invalid element name")
          return halt
        end
        if @names.length >= (@huge ? MAX_DEPTH_HUGE : MAX_DEPTH)
          limit = @huge ? MAX_DEPTH_HUGE : MAX_DEPTH
          fatal(114, "Excessive depth in document: #{limit}, use XML_PARSE_HUGE option", pos: ss.pos)
          return halt
        end

        entry = @entries[name] || entry_for(name)
        pos = ss.pos
        line = (pos <= @next_newline) ? @line : line_at(pos)
        line = @frames.first.line if @frames && !@frames.empty?
        saved_map = nil
        attrs = nil
        decls = nil

        # fast path: no attributes at all
        if @src.getbyte(pos) == 0x3E && @doc._int_subset.nil? # >
          ss.pos = pos + 1
          empty = false
          closed = true
        else
          seen = false
          while (byte = @src.getbyte(ss.pos)) && byte != 0x3E
            if ss.skip(ATTRIBUTE)
              attr_name = ss[1]
              value = ss[2] || ss[3]
            else
              spaced = skip_ws
              byte = @src.getbyte(ss.pos)
              break if byte == 0x3E || byte.nil? || (byte == 0x2F && @src.getbyte(ss.pos + 1) == 0x3E)

              if !spaced && seen
                fatal(65, "attributes construct error")
                failed = true
                break
              end
              attr_name, value = slow_attribute(entry)
              if value.nil?
                fatal(65, "attributes construct error") if attr_name
                failed = true
                break
              end
            end

            seen = true
            if value.bytesize > MAX_TEXT && !@huge
              ss.pos = [ss.pos, @src.bytesize].min
              fatal(114, "Resource limit exceeded: Buffer size limit exceeded, try XML_PARSE_HUGE")
              return halt
            end

            if attr_name.start_with?("xmlns") && (attr_name.length == 5 || attr_name.getbyte(5) == 0x3A)
              decls = namespace_declaration(attr_name, value.to_s, decls)
              if decls && saved_map.nil?
                saved_map = @ns_map
                @ns_map = @ns_map.dup
              end
              if decls
                ns = decls.last
                @ns_map[ns._prefix] = ns
              end
            else
              attr = @entries[attr_name] || entry_for(attr_name)
              (attrs ||= []).push(attr, nil, value)
              xml_attribute(attr, value) if attr[1] == "xml"
            end
          end
          check_invalid if @invalid_offset
          if @doc._int_subset || @doc._ext_subset
            attrs, decls, saved_map = apply_declarations(entry, attrs, decls, saved_map)
          end
          resolve_attributes(entry, attrs) if attrs
        end

        binding = resolve_element(entry)

        unless closed
          if ss.skip(TAG_END)
            empty = ss[1] == "/"
          else
            fatal(73, "Couldn't find end of Start Tag #{name} line #{line}", str1: name, int1: line)
            empty = true
            failed = true
          end
        end

        @names << entry
        @bindings << binding
        @saved_maps << saved_map
        @lines << line
        line = (ss.pos <= @next_newline) ? @line : line_at(ss.pos)
        line = @frames.first.line if @frames && !@frames.empty?
        @preserve_space&.push(@next_preserve.nil? ? @preserve_space.last : @next_preserve)
        @next_preserve = nil
        @handler.start_element(entry, binding, decls, attrs, line, empty) unless @muted
        close_element if empty
        if failed && @names.empty? && !@fragment
          @phase = :epilog
        end
        entry
      end

      def close_element
        entry = @names.pop
        binding = @bindings.pop
        @lines.pop
        if (map = @saved_maps.pop)
          @ns_map = map
        end
        @preserve_space&.pop
        @handler.end_element(entry, binding) unless @muted
      end

      def end_tag(pos)
        if @names.length <= ((@frames && !@frames.empty?) ? @frames.last.depth : 0)
          fatal(85, "chunk is not well balanced")
          return (@frames && !@frames.empty?) ? pop_frame : halt
        end

        expected = @names.last[0]
        finish = pos + 2 + expected.bytesize
        if @src.getbyte(finish) == 0x3E && @src.byteindex(expected, pos + 2) == pos + 2
          @ss.pos = finish + 1
          return close_element
        end

        @ss.pos = pos + 2
        name = @ss.scan(Chars::NAME)
        skip_ws
        truncated = !@ss.skip(/>/)
        fatal(73, "expected '>'") if truncated
        if name != expected && !(name.nil? && truncated && @ss.eos?)
          line = @lines.last
          fatal(
            76,
            "Opening and ending tag mismatch: #{expected} line #{line} and #{name || "unparsable"}",
            str1: expected, str2: name || "unparsable", int1: line,
          )
        end
        close_element
      end

      def resolve_element(entry)
        prefix = entry[1]
        if entry[3]
          report(ERROR, 202, "Failed to parse QName '#{entry[0]}'", domain: Domain::NAMESPACE, str1: entry[0])
          return
        end
        if prefix
          ns = (prefix == "xml") ? @doc._xml_ns : @ns_map[prefix]
          return ns if ns

          report(
            ERROR, 201, "Namespace prefix #{prefix} on #{entry[2]} is not defined",
            domain: Domain::NAMESPACE, str1: prefix, str2: entry[2]
          )
          nil
        else
          ns = @ns_map[nil]
          ns unless ns.nil? || ns._href.empty?
        end
      end

      def resolve_attributes(element, attrs)
        i = 0
        count = attrs.length
        while i < count
          entry = attrs[i]
          if entry[3]
            report(ERROR, 202, "Failed to parse QName '#{entry[0]}'", domain: Domain::NAMESPACE, str1: entry[0])
          elsif (prefix = entry[1])
            ns = (prefix == "xml") ? @doc._xml_ns : @ns_map[prefix]
            if ns
              attrs[i + 1] = ns
            else
              report(
                ERROR, 201, "Namespace prefix #{prefix} for #{entry[2]} on #{element[2]} is not defined",
                domain: Domain::NAMESPACE, str1: prefix, str2: entry[2], str3: element[2]
              )
            end
          end
          i += 3
        end
        return if count == 3

        (count > 30) ? check_many_duplicates(attrs) : check_duplicates(attrs)
      end

      def check_duplicates(attrs)
        i = 3
        while i < attrs.length
          j = 0
          while j < i
            duplicate_attribute(attrs, i) if same_attribute?(attrs, i, j)
            j += 3
          end
          i += 3
        end
      end

      def same_attribute?(attrs, i, j)
        a = attrs[i]
        b = attrs[j]
        return true if a.equal?(b)
        return false if a[2] != b[2]

        x = attrs[i + 1]
        y = attrs[j + 1]
        !x.nil? && !y.nil? && x._href == y._href
      end

      def check_many_duplicates(attrs)
        seen = {}
        0.step(attrs.length - 1, 3) do |i|
          ns = attrs[i + 1]
          key = ns ? [attrs[i][2], ns._href] : attrs[i][0]
          duplicate_attribute(attrs, i) if seen.key?(key)
          seen[key] = true
        end
      end

      def duplicate_attribute(attrs, i)
        entry = attrs[i]
        ns = attrs[i + 1]
        j = 0
        j += 3 until j == i || attrs[j].equal?(entry)
        if j == i && ns
          report(
            ERROR, 203, "Namespaced Attribute #{entry[2]} in '#{ns._href}' redefined",
            domain: Domain::NAMESPACE, str1: entry[2], str2: ns._href
          )
        else
          fatal(42, "Attribute #{entry[0]} redefined", str1: entry[2])
        end
      end

      def xml_attribute(entry, value)
        value = value.to_s
        case entry[2]
        when "space"
          case value
          when "preserve"
            @preserve_space ||= Array.new(@names.length, false)
            @next_preserve = true
          when "default"
            @next_preserve = false
          else
            report(
              WARNING, 102, "Invalid value \"#{value}\" for xml:space : \"default\" or \"preserve\" expected",
              str1: value
            )
          end
        when "id"
          unless value.match?(Chars::NCNAME_ONLY)
            report(
              ERROR, 539, "xml:id : attribute value #{value} is not an NCName", domain: Domain::DTD, str1: value
            )
          end
        end
      end

      def namespace_declaration(name, value, decls)
        prefix = (name.length == 5) ? nil : -name[6..]
        problem = lambda do |code, message, str1 = nil|
          report(ERROR, code, message, domain: Domain::NAMESPACE, str1: str1)
          decls
        end
        if prefix == "xml"
          return decls if value == XML_NS

          return problem.call(200, "xml namespace prefix mapped to wrong URI")
        elsif value == XML_NS
          return problem.call(200, "xml namespace URI #{prefix ? "mapped to wrong prefix" : "cannot be the default namespace"}")
        elsif prefix == "xmlns"
          return problem.call(200, "redefinition of the xmlns prefix is forbidden")
        elsif value == XMLNS_NS
          return problem.call(200, "reuse of the xmlns namespace name is forbidden")
        elsif prefix && value.empty?
          return problem.call(200, "xmlns:#{prefix}: Empty XML namespace is not allowed", prefix)
        end
        unless value.empty?
          if !URIs.valid?(value)
            if prefix
              report(
                ERROR, 99, "xmlns:#{prefix}: '#{value}' is not a valid URI", domain: Domain::NAMESPACE, str1: prefix
              )
            else
              report(WARNING, 99, "xmlns: '#{value}' is not a valid URI", domain: Domain::NAMESPACE, str1: value)
            end
          elsif prefix.nil? && !value.match?(/\A[A-Za-z][A-Za-z0-9+.-]*:/)
            report(WARNING, 100, "xmlns: URI #{value} is not absolute", domain: Domain::NAMESPACE, str1: value)
          end
        end
        if decls&.any? { |d| d._prefix == prefix }
          fatal(42, "Attribute #{name} redefined", str1: "xmlns")
          return decls
        end
        return decls if @options & NSCLEAN != 0 && @ns_map[prefix]&._href == value

        (decls || []) << XML::Namespace._new(prefix, value.dup, @doc)
      end

      # Attributes the fast path could not handle: references, whitespace to normalize, bad syntax.
      # Returns [name, value]; value is nil after a syntax error, and so is name if that was missing.
      def slow_attribute(_entry)
        name = @ss.scan(Chars::NAME)
        if name.nil?
          fatal(68, "error parsing attribute name")
          return
        end
        skip_ws
        unless @ss.skip(/=/)
          fatal(41, "Specification mandates value for attribute #{name}", str1: name)
          return [name, nil]
        end
        skip_ws
        [name, attribute_value]
      end

      public

      def attribute_value
        quote = @ss.scan(/["']/)
        return fatal(39, "AttValue: \" or ' expected") if quote.nil?

        ender = (quote == '"') ? 0x22 : 0x27
        plain = (quote == '"') ? /[^"<&]+/ : /[^'<&]+/
        buf = +""
        parts = nil
        until (byte = @ss.peek_byte) == ender
          case byte
          when nil
            return fatal(40, "AttValue: #{quote} expected")
          when 0x3C
            fatal(38, "Unescaped '<' not allowed in attributes values", pos: @ss.pos)
            @ss.pos += 1
            buf << "<"
          when 0x26
            if @src.getbyte(@ss.pos + 1) == 0x23
              code = character_reference
              buf << [code].pack("U") if code
            else
              name = entity_reference_name
              next if name.nil?

              if (chr = PREDEFINED_ENTITIES[name])
                buf << chr
              else
                parts = attribute_entity(name, buf, parts)
                return buf if @phase == :done
              end
            end
          else
            chunk = @ss.scan(plain)
            if !@clean && (bad = chunk.byteindex(Chars::INVALID))
              @ss.pos += bad - chunk.bytesize
              char = @ss.scan(/./m)
              return fatal(9, "invalid character in attribute value", int1: char.ord, pos: @ss.pos - char.bytesize)
            end
            buf << chunk.tr("\t\n\r", " ")
          end
        end
        @ss.pos += 1
        return buf if parts.nil?

        tail = buf.byteslice((@part_start || 0)..)
        parts << tail unless tail.empty?
        @part_start = nil
        ReferenceValue.new(parts, buf)
      end

      private

      # Append the entity's text to the value, remembering the reference if it should be kept.
      def attribute_entity(name, buf, parts)
        entity = lookup_entity(name)
        if entity.nil?
          return parts
        elsif entity._entity_type == 3
          fatal(28, "Entity reference to unparsed entity #{name}", str1: name)
          return parts
        elsif entity._external?
          fatal(30, "Attribute references external entity '#{name}'", str1: name)
          return parts
        end
        return parts if measure(entity).nil? || !account_for(entity)

        before = buf.bytesize
        text = attribute_text(entity._content || "")
        buf << text
        return parts if @noent

        start = @part_start || 0
        parts ||= []
        literal = buf.byteslice(start, before - start)
        parts << literal unless literal.empty?
        parts << name.to_sym
        @part_start = buf.bytesize
        parts
      end

      def attribute_text(content)
        fatal(38, "'<' in entity '' is not allowed in attributes values") if content.include?("<")
        return content.tr("\t\n\r", " ") unless content.include?("&")

        content.gsub(/&(?:#x(\h+)|#(\d+)|([^;&#]+));|[\t\n\r]/) do
          match = Regexp.last_match
          if match[1] then [match[1].to_i(16)].pack("U")
          elsif match[2] then [match[2].to_i].pack("U")
          elsif match[3]
            PREDEFINED_ENTITIES[match[3]] ||
              ((inner = @doc._entity(match[3])) ? attribute_text(inner._content || "") : "")
          else " "
          end
        end
      end

      # Attribute-list declarations: defaults and tokenized-type normalization.
      def apply_declarations(entry, attrs, decls, saved_map)
        tables = [@doc._int_subset&._attlists&.[](entry[0]), @doc._ext_subset&._attlists&.[](entry[0])].compact
        return [attrs, decls, saved_map] if tables.empty?

        tables.each do |table|
          table.each do |name, decl|
            existing = attrs && (0...attrs.length).step(3).find { |i| attrs[i][0] == name }
            if existing
              if decl.attribute_type != 1 && (value = attrs[existing + 2]).is_a?(String)
                attrs[existing + 2] = value.squeeze(" ").strip
              end
              next
            end
            next if decl._default.nil?

            account_for_copy(decl._default.bytesize)
            if name.start_with?("xmlns") && (name.length == 5 || name[5] == ":")
              prefix = (name.length == 5) ? nil : name[6..]
              next if decls&.any? { |d| d._prefix == prefix }
              next if @ns_map[prefix]&._href == decl._default

              saved_map ||= @ns_map
              @ns_map = @ns_map.dup if @ns_map.equal?(saved_map)
              ns = XML::Namespace._new(prefix, decl._default.dup, @doc)
              (decls ||= []) << ns
              @ns_map[prefix] = ns
            elsif @options & DTDATTR != 0 || @handler.default_attributes?
              (attrs ||= []).push(entry_for(name), nil, DefaultValue.new(decl._default))
            end
          end
        end
        [attrs, decls, saved_map]
      end

      public

      # --- comments and processing instructions --------------------------------------------------

      def comment(target = @handler)
        start = @ss.pos + 4
        stop = @src.byteindex("-->", start)
        if stop.nil?
          @ss.terminate
          fatal(45, "Comment not terminated")
          return halt
        end
        if stop - start > MAX_TEXT && !@huge
          @ss.pos = start + MAX_TEXT
          @ss.pos += 1 until @src.byteslice(@ss.pos, 4).valid_encoding? || @ss.eos?
          return fatal(45, "Comment too big found")
        end
        str = @src.byteslice(start, stop - start)
        if (double = str.byteindex("--")) || str.end_with?("-")
          double ||= str.bytesize - 1
          shown = str.byteslice(0, double)
          @ss.pos = start + double
          fatal(80, "Double hyphen within comment: <!--#{shown[0, 50]}", str1: shown)
        end
        if !@clean && (bad = str.byteindex(Chars::INVALID))
          @ss.pos = start + bad
          fatal(9, "xmlParseComment: invalid xmlChar value #{str.byteslice(bad..).ord}")
          @ss.pos = stop + 3
          return
        end
        @ss.pos = stop + 3
        check_invalid if @invalid_offset
        target.comment(str) unless @muted
      end

      def processing_instruction(handler = @handler)
        @ss.pos += 2
        target = @ss.scan(Chars::NAME)
        if target.nil?
          fatal(46, "xmlParsePI : no target name")
          @ss.skip_until(/>/) || @ss.terminate
          return
        end
        if target == "xml"
          fatal(64, "XML declaration allowed only at the start of the document")
        elsif target.casecmp?("xml")
          fatal(64, "Invalid PI name")
        elsif target.include?(":")
          report(ERROR, 202, "colons are forbidden from PI names '#{target}'", domain: Domain::NAMESPACE, str1: target)
        end
        if @ss.skip(/\?>/)
          handler.processing_instruction(target, nil) unless @muted
          return
        end
        fatal(65, "ParsePI: PI #{target} space expected", str1: target) unless skip_ws
        start = @ss.pos
        stop = @src.byteindex("?>", start)
        if stop.nil?
          @ss.terminate
          fatal(47, "ParsePI: PI #{target} never end ...", str1: target)
          return halt
        end
        if stop - start > MAX_TEXT && !@huge
          fatal(114, "PI #{target} too big found", str1: target)
          return halt
        end
        data = @src.byteslice(start, stop - start)
        if !@clean && (bad = data.byteindex(Chars::INVALID))
          @ss.pos = start + bad
          fatal(47, "ParsePI: PI #{target} never end ...", str1: target)
          @ss.pos = stop + 2
          return
        end
        @ss.pos = stop + 2
        check_invalid if @invalid_offset
        handler.processing_instruction(target, data) unless @muted
      end

      # --- hooks for DTDParser and the push parser -------------------------------------------------

      attr_writer :has_pe_refs, :ss, :src, :standalone
      attr_reader :src, :clean, :seen_doctype
      attr_accessor :partial

      # Nested DTD input. Positions keep referring to the outermost entity.
      def enter(text)
        line_at(@ss.pos)
        (@frames ||= []) << InputFrame.new(
          @ss, @src, nil, @names.length, @next_newline, @line, @line_start, @invalid_offset, @url
        )
        @was_clean = @clean
        @clean &&= Chars.all_valid?(text)
        @terminators ||= text.include?("]]>")
        @invalid_offset = nil
        @src = text
        @ss = StringScanner.new(text)
        @next_newline = text.bytesize + 1
      end

      def leave(_ss, _src)
        pop_frame
      end

      def splice(start, stop, text)
        @src = @src.byteslice(0, start) + text + @src.byteslice(stop..)
        @ss.string = @src
        @ss.pos = start
        @next_newline = @src.bytesize + 1
        @terminators ||= @src.include?("]]>")
      end

      def noent?
        @noent
      end

      def halted?
        @halted
      end

      # Replace the unread part of the buffer. Consumed text is dropped, but positions carry on.
      def feed(more, invalid: nil)
        pos = @ss.pos
        line_at(pos)
        keep = [@line_start, pos].min
        if keep > 0 && pos - @line_start > 4096
          # a very long line: give up on exact columns rather than holding on to all of it
          keep = pos
        end
        rest = @src.byteslice(keep..)
        @consumed_before = (@consumed_before || 0) + keep
        @invalid_offset -= keep if @invalid_offset
        @invalid_offset ||= rest.bytesize + invalid if invalid
        @src = rest + more
        @ss.string = @src
        @ss.pos = pos - keep
        @line_start = (keep == @line_start) ? 0 : @line_start - keep
        @line_start = 0 if @line_start < 0
        @next_newline = @src.byteindex("\n", @ss.pos) || @src.bytesize + 1
        @clean &&= Chars.all_valid?(more)
        @terminators ||= @src.include?("]]>")
      end
    end

    # A value supplied by an attribute-list declaration.
    class DefaultValue < String
    end

    class ReferenceValue
      def to_s
        @text
      end

      def bytesize
        @text.bytesize
      end
    end

    # Forwards the events of an entity's content to a SAX handler, minus the document boundaries.
    class NestedHandler
      def initialize(handler)
        @handler = handler
      end

      [:characters, :cdata, :comment, :processing_instruction, :start_element, :end_element, :reference, :error,
        :wants_entity_events?, :replace_entities?, :default_attributes?, :ignorable_whitespace?,].each do |name|
        class_eval("def #{name}(*args) = @handler.#{name}(*args)", __FILE__, __LINE__)
      end

      def joins_text?
        false
      end

      def start_document(_parser)
      end

      def end_document
      end
    end

    class NullHandler
      attr_reader :errors

      def initialize(errors = [])
        @errors = errors
      end

      def error(error)
        @errors << error
      end

      def start_document(_parser)
      end

      def end_document
      end

      def joins_text?
        false
      end

      def characters(_str)
      end

      def cdata(_str)
      end

      def comment(_str)
      end

      def processing_instruction(_target, _data)
      end

      def start_element(_entry, _ns, _decls, _attrs, _line, _empty)
      end

      def end_element(_entry, _ns)
      end

      def reference(_name, _entity)
      end

      def wants_entity_events?
        false
      end

      def replace_entities?(noent)
        noent
      end

      def default_attributes?
        false
      end

      def ignorable_whitespace?(_closing)
        false
      end
    end
  end
end

require_relative "uri"
require_relative "dtd_parser"
