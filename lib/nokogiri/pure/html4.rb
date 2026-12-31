# frozen_string_literal: true

require_relative "html5_entities"
require_relative "html4_tables"

module Nokogiri
  module Pure
    # Character references as defined by the HTML standard. Shared by both HTML parsers.
    module HTMLEntities
      # what numeric references to C1 control characters really mean
      C1 = {
        0x80 => 0x20AC, 0x82 => 0x201A, 0x83 => 0x0192, 0x84 => 0x201E, 0x85 => 0x2026, 0x86 => 0x2020, 0x87 => 0x2021,
        0x88 => 0x02C6, 0x89 => 0x2030, 0x8A => 0x0160, 0x8B => 0x2039, 0x8C => 0x0152, 0x8E => 0x017D, 0x91 => 0x2018,
        0x92 => 0x2019, 0x93 => 0x201C, 0x94 => 0x201D, 0x95 => 0x2022, 0x96 => 0x2013, 0x97 => 0x2014, 0x98 => 0x02DC,
        0x99 => 0x2122, 0x9A => 0x0161, 0x9B => 0x203A, 0x9C => 0x0153, 0x9E => 0x017E, 0x9F => 0x0178,
      }.freeze
      NAME = /[A-Za-z][A-Za-z0-9]*;?/
      LONGEST_LEGACY = 6
      REFERENCE = /&(?:#[xX](\h+);?|#([0-9]+);?|([A-Za-z][A-Za-z0-9]*;?)(=?))/

      class << self
        def code_point(code)
          code = C1[code] || code
          code = 0xFFFD if code == 0 || code > 0x10FFFF || (code >= 0xD800 && code <= 0xDFFF)
          [code].pack("U")
        end

        # Replacement text and the length of the matched name, or nil.
        # +name+ is everything alphanumeric after the ampersand, with a semicolon if there was one.
        def named(name, attribute, before_equals)
          if (text = HTML5_ENTITIES[name])
            return if attribute && !name.end_with?(";") && before_equals

            return [text, name.length]
          end
          length = [name.length - 1, LONGEST_LEGACY].min
          while length >= 2
            if (text = HTML5_ENTITIES[name.byteslice(0, length)])
              # inside an attribute, "&notit" is not a reference
              return if attribute && name.getbyte(length) != 0x3B

              return [text, length]
            end
            length -= 1
          end
          nil
        end

        def decode(str, attribute: false)
          return str unless str.include?("&")
          if (decoded = Escape.decode(str))
            return decoded
          end

          str.gsub(REFERENCE) do
            match = Regexp.last_match
            if match[1] then code_point((match[1].length > 8) ? 0x110000 : match[1].to_i(16))
            elsif match[2] then code_point((match[2].length > 10) ? 0x110000 : match[2].to_i)
            else
              name = match[3]
              text, length = named(name, attribute, match[4] == "=")
              text ? "#{text}#{name.byteslice(length..)}#{match[4]}" : match[0]
            end
          end
        end
      end
    end

    # The HTML parser that libxml2 users know: a standard tokenizer feeding a much older idea of
    # tree construction, which closes and implies elements according to the HTML 4 content model.
    class HTML4Parser
      include ParseFlags

      NODEFDTD = 1 << 2
      NOIMPLIED = 1 << 13
      IGNORE_ENC = 1 << 21

      WS = /[ \t\n\f\r]+/
      NAME = %r{[^\x00][^/> \t\n\f\r]*}m
      ATTR_NAME = %r{.[^/>= \t\n\f\r]*}m
      PRIORITY = {
        "div" => 150, "td" => 160, "th" => 160, "tr" => 170, "thead" => 180, "tbody" => 180, "tfoot" => 180,
        "table" => 190, "head" => 200, "body" => 200, "html" => 220,
      }.freeze
      HEAD_CONTENT = ["script", "style", "meta", "link", "title", "base"].freeze
      DATA_MODES = {
        "title" => :rcdata, "textarea" => :rcdata, "script" => :script, "plaintext" => :plaintext,
        "iframe" => :rawtext, "noembed" => :rawtext, "noframes" => :rawtext, "style" => :rawtext, "xmp" => :rawtext,
      }.freeze
      VOID = HTML4_ELEMENTS.select { |_, info| info[3] }.keys.to_h { |n| [n, true] }.freeze
      AUTO_CLOSE = HTML4_AUTO_CLOSE.transform_values { |list| list.to_h { |n| [n, true] }.freeze }.freeze
      END_REQUIRED = HTML4_END_REQUIRED.to_h { |n| [n, true] }.freeze
      MAX_NAME = 100
      MAX_TEXT = 10_000_000

      # Bytes to text. Until something other than ASCII turns up the encoding does not matter, so
      # the question is only what has been declared by then.
      class Input
        META = /<meta\b[^>]*?charset\s*=\s*["']?\s*([A-Za-z0-9_\-:.]+)/in

        attr_reader :text, :label, :declared, :fixed, :invalid

        def initialize(bytes, forced = nil)
          bytes = bytes.b
          bom = Encodings.sniff(bytes)
          bom = nil if bom && bom[0] == "UCS-4"
          if forced
            encoding = Encodings.find(forced)
            encoding = Encodings.resolve_utf16(encoding, bytes) if encoding
            @label = forced
            @fixed = true
            bytes = bytes.byteslice(bom[2]..) if bom && encoding == bom[1]
            encoding ||= Encoding::UTF_8
          elsif bom
            @label = bom[0]
            encoding = bom[1]
            bytes = bytes.byteslice(bom[2]..)
          elsif bytes.start_with?("<?xm")
            encoding = Encoding::UTF_8
            @label = "UTF-8"
          elsif !bytes.ascii_only?
            encoding = declared_before(bytes, bytes.index(/[\x80-\xFF]/n))
          else
            encoding = Encoding::UTF_8
          end
          @text = decode(bytes, encoding)
          @text = @text.gsub(/\r\n?/, "\n") if @text.include?("\r")
        end

        private

        def declared_before(bytes, position)
          if (match = META.match(bytes.byteslice(0, position))) && (encoding = Encodings.find(match[1]))
            return encoding
          end
          if (match = /http-equiv.*?content.*?charset=([A-Za-z0-9\-_:\/]+)/inm.match(bytes, position))
            encoding = Encodings.find(match[1])
            @label = match[1].dup.force_encoding(Encoding::UTF_8) if encoding
            return encoding if encoding
          end
          @label = "ISO-8859-1"
          Encoding::ISO_8859_1
        end

        def decode(bytes, encoding)
          if encoding == Encoding::UTF_8
            text = bytes.force_encoding(encoding)
            return text if text.valid_encoding?

            @invalid = first_invalid(text)
            return text.scrub { |bad| "\uFFFD" * bad.bytesize }
          end
          text, replaced = Encodings.to_utf8(bytes, encoding)
          @invalid = text.byteindex("\uFFFD") if replaced
          text
        end

        def first_invalid(text)
          offset = 0
          text.each_char do |c|
            return offset unless c.valid_encoding?

            offset += c.bytesize
          end
          nil
        end
      end

      attr_reader :ss, :src, :phase, :options, :mode, :error_count
      attr_accessor :encoding, :names

      def initialize(text, handler, options, url: nil, encoding: nil, fixed: false, invalid: nil, doc: nil)
        @src = text
        @ss = StringScanner.new(text)
        @handler = handler
        @options = options
        @url = url
        @encoding = encoding
        @fixed = fixed
        @invalid = invalid
        @doc = doc
        @names = []
        @phase = :start
        @mode = nil
        @depth = 0
        @insert = 0 # 1 once there has been a head, 2 once there has been a body
        @no_implied = options & NOIMPLIED != 0
        @keep_blanks = options & NOBLANKS == 0
        @interned = {}
        @line = 1
        @line_start = 0
        @next_newline = text.byteindex("\n") || text.bytesize + 1
        @error_count = 0
      end

      def options=(options)
        @options = options
        @no_implied = options & NOIMPLIED != 0
        @keep_blanks = options & NOBLANKS == 0
      end

      def parse
        step until @phase == :done
      end

      def done?
        @phase == :done
      end

      def begin_content(root)
        @names << root
        @no_implied = true
        @phase = :content
        self
      end

      def step
        case @phase
        when :start
          @ss.skip(WS)
          @handler.start_document(self)
          @phase = :misc
        when :misc, :prolog then step_misc
        when :content then step_content
        end
      end

      def duplicate_id(value, path)
        report(513, "ID #{value} already defined", str1: value, domain: Domain::VALID, path: path)
      end

      # the line where the latest text started
      attr_reader :text_line

      def current_line
        line_at(@ss.pos)
      end

      def current_column
        line_at(@ss.pos)
        @src.byteslice(@line_start, @ss.pos - @line_start).length + 1
      end

      def line_at(pos)
        while pos > @next_newline
          @line += 1
          @line_start = @next_newline + 1
          @next_newline = @src.byteindex("\n", @line_start) || @src.bytesize + 1
        end
        @line
      end

      def feed(more)
        pos = @ss.pos
        line_at(pos)
        column_base = [@line_start, pos].min
        @src = @src.byteslice(column_base..) + more
        @ss.string = @src
        @ss.pos = pos - column_base
        @line_start = 0
        @next_newline = @src.byteindex("\n", @ss.pos) || @src.bytesize + 1
      end

      private

      def report(code, message, str1: nil, str2: nil, domain: Domain::HTML, path: nil)
        @error_count += 1
        column = current_column
        @handler.error(Pure.error(
          message,
          domain: domain, code: code, level: ERROR, line: @line, column: column, file: @url, str1: str1, str2: str2,
          path: path
        ))
      end

      def check_invalid
        return if @invalid.nil? || @ss.pos < @invalid

        @invalid = nil
        report(81, "Invalid bytes in character encoding")
      end

      # --- prolog --------------------------------------------------------------------------------

      def step_misc
        @ss.skip(WS)
        if @ss.match?(/<!--|<\?/)
          markup
        elsif @phase == :misc && @ss.match?(/<!DOCTYPE/i)
          @phase = :prolog
          doctype(true)
        else
          @phase = :content
        end
      end

      def doctype(effective)
        @ss.pos += 9
        @ss.skip(WS)
        name = @ss.scan(/[^> \t\n\f\r]+/)
        @ss.skip(WS)
        public_id = system_id = nil
        if @ss.skip(/PUBLIC/i)
          @ss.skip(WS)
          public_id = doctype_literal
          if public_id
            @ss.skip(WS)
            system_id = doctype_literal
          end
        elsif @ss.skip(/SYSTEM/i)
          @ss.skip(WS)
          system_id = doctype_literal
        end
        @ss.skip(/[^>]*>?/m)
        @handler.html_doctype(name, public_id, system_id) if effective
      end

      def doctype_literal
        if @ss.skip(/"/)
          value = @ss.scan(/[^">]*/m)
          @ss.skip(/"/)
        elsif @ss.skip(/'/)
          value = @ss.scan(/[^'>]*/m)
          @ss.skip(/'/)
        end
        value&.tr("\0", "\uFFFD")
      end

      # --- content -------------------------------------------------------------------------------

      def step_content
        if @ss.eos?
          finish_elements
          @phase = :done
          @handler.end_document
          return
        end

        return raw_data if @mode
        return text unless @ss.peek_byte == 0x3C

        case @src.getbyte(@ss.pos + 1)
        when 0x2F then end_tag
        when 0x21, 0x3F then markup
        when 65..90, 97..122 then start_tag
        else
          @text_line = line_at(@ss.pos)
          start_char_data
          @ss.pos += 1
          @handler.characters(+"<")
        end
      end

      def markup
        if @ss.skip(/<!--/)
          comment
        elsif @ss.match?(/<!DOCTYPE/i)
          doctype(false)
        else
          @ss.pos += (@src.getbyte(@ss.pos + 1) == 0x21) ? 2 : 1
          bogus_comment
        end
      end

      def comment
        if @ss.skip(/-?>/)
          @handler.comment(+"")
          return
        end
        if (str = @ss.scan_until(/--!?>/m))
          str = str.byteslice(0, str.bytesize - @ss.matched_size)
        else
          str = @ss.rest.sub(/--?!?\z/, "")
          @ss.terminate
        end
        check_invalid if @invalid
        @handler.comment(str.tr("\0", "\uFFFD"))
      end

      def bogus_comment
        str = @ss.scan(/[^>]*/m)
        @ss.skip(/>/)
        check_invalid if @invalid
        @handler.comment(str.tr("\0", "\uFFFD"))
      end

      def text
        @text_line = line_at(@ss.pos)
        start = @ss.pos
        stop = @src.byteindex("<", start) || @src.bytesize
        str = @src.byteslice(start, stop - start)
        @ss.pos = stop
        check_invalid if @invalid
        if str.include?("&") || str.include?("\0")
          if @handler.coalesce?
            str = str.tr("\0", "\uFFFD") if str.include?("\0")
            return character_data(HTMLEntities.decode(str))
          end

          str.scan(/[^&\0]+|\0|#{HTMLEntities::REFERENCE}|&/om) do
            token = Regexp.last_match(0)
            if token.start_with?("&") && (match = HTMLEntities::REFERENCE.match(token)) && match[3]
              text, length = HTMLEntities.named(match[3], false, false)
              if text
                character_data(+text)
                rest = "#{match[3].byteslice(length..)}#{match[4]}"
                character_data(rest) unless rest.empty?
              else
                character_data(token)
              end
            else
              character_data(HTMLEntities.decode(token.tr("\0", "\uFFFD")))
            end
          end
        else
          character_data(str)
        end
      end

      def character_data(str, blanks: true)
        name = @names.last
        if name.nil? || name == "html" || name == "head"
          if (space = str[/\A[ \t\n\f\r]+/])
            @handler.characters(space) if @keep_blanks
            str = str.byteslice(space.bytesize..)
            return if str.empty?
          end
          start_char_data
        end
        return if blanks && !@keep_blanks && str.match?(/\A[ \t\n\f\r]*\z/) && ignorable?

        @handler.characters(str)
      end

      ALLOW_PCDATA = %w[
        a abbr acronym address applet b bdo big blockquote body button caption center cite code dd del dfn div dt em
        font form h1 h2 h3 h4 h5 h6 i iframe ins kbd label legend li noframes noscript object p pre q s samp small
        span strike strong td th tt u var
      ].to_h { |n| [n, true] }.freeze
      private_constant :ALLOW_PCDATA

      def ignorable?
        byte = @ss.peek_byte
        return true if byte.nil?
        return false if byte != 0x3C

        name = @names.last
        return true if name.nil? || name == "html" || name == "head"
        return true if name == "body" && @doc&._int_subset&._external_id&.match?(%r{\A-//W3C//DTD HTML 4(?:\.01)?//EN\z}i)

        @handler.ignorable_html_whitespace?(name, ALLOW_PCDATA)
      end

      # The content of script, style, title and friends.
      def raw_data
        name = @names.last
        start = @ss.pos
        @text_line = line_at(start)
        stop = case @mode
        when :plaintext then nil
        when :script then script_end(name)
        else @src.byteindex(%r{</#{Regexp.escape(name)}(?=[ \t\n\f\r/>])}i, start)
        end
        mode = @mode
        @mode = nil if stop
        stop ||= @src.bytesize
        @ss.pos = stop
        return if stop == start

        str = @src.byteslice(start, stop - start)
        check_invalid if @invalid
        str = str.tr("\0", "\uFFFD") if str.include?("\0")
        if mode == :rcdata
          character_data(HTMLEntities.decode(str), blanks: false)
        else
          @handler.cdata(str)
        end
      end

      # A "</script>" does not count inside "<!-- <script> -->".
      def script_end(name)
        scanner = StringScanner.new(@src)
        scanner.pos = @ss.pos
        escaped = 0
        tag = %r{<!--|-->|<(/?)#{Regexp.escape(name)}(?=[ \t\n\f\r/>])}i
        while scanner.scan_until(tag)
          case scanner.matched
          when "<!--"
            escaped = 1 if escaped == 0
            scanner.pos -= 2 # "<!-->" both opens and closes
          when "-->" then escaped = 0
          else
            if scanner[1].empty?
              escaped = 2 if escaped == 1
            elsif escaped == 2
              escaped = 1
            else
              return scanner.pos - scanner.matched_size
            end
          end
        end
        nil
      end

      # --- tags ------------------------------------------------------------------------------------

      def scan_name(regexp)
        raw = @ss.scan(regexp)
        @interned[raw] ||= begin
          name = raw.tr("A-Z", "a-z").tr("\0", "\uFFFD")
          if name.bytesize > MAX_NAME
            name = name.byteslice(0, MAX_NAME)
            name = name.byteslice(0, name.bytesize - 1) until name.valid_encoding?
          end
          -name
        end
      end

      TAG_ATTRIBUTE = /[ \t\n\f\r]*([A-Za-z][A-Za-z0-9_\-:]*)=(?:"([^"&\0]*)"|'([^'&\0]*)'|([A-Za-z0-9_\-.#%:]+)(?=[ \t\n\f\r>]))/m
      private_constant :TAG_ATTRIBUTE

      def parse_attributes
        ss = @ss
        attrs = nil
        seen = nil
        loop do
          if ss.skip(TAG_ATTRIBUTE)
            raw = ss[1]
            value = ss[2] || ss[3] || ss[4]
            name = @interned[raw] ||= -raw.tr("A-Z", "a-z")
          else
            ss.skip(WS)
            byte = ss.peek_byte
            return attrs if byte.nil? || byte == 0x3E

            if byte == 0x2F
              return attrs if @src.getbyte(ss.pos + 1) == 0x3E

              ss.pos += 1
              next
            end
            name = scan_name(ATTR_NAME)
            ss.skip(WS)
            value = nil
            if ss.skip(/=/)
              ss.skip(WS)
              value = attribute_value
            end
          end
          if attrs.nil?
            attrs = [[name, value]]
          elsif attrs.length < 8
            attrs << [name, value] unless attrs.any? { |a| a[0].equal?(name) }
          else
            seen ||= attrs.to_h { |a| [a[0], true] }
            attrs << [name, value] unless seen.key?(name)
            seen[name] = true
          end
        end
      end

      def attribute_value
        value = if @ss.skip(/"/)
          v = @ss.scan(/[^"]*/m)
          @ss.skip(/"/)
          v
        elsif @ss.skip(/'/)
          v = @ss.scan(/[^']*/m)
          @ss.skip(/'/)
          v
        else
          @ss.scan(/[^> \t\n\f\r]*/m)
        end
        value = value.tr("\0", "\uFFFD") if value.include?("\0")
        HTMLEntities.decode(value, attribute: true)
      end

      def start_tag
        @ss.pos += 1
        name = scan_name(NAME)
        auto_close(name)
        check_implied(name)
        discard = false
        if name == "html" && !@names.empty?
          report(800, "htmlParseStartTag: misplaced <html> tag", str1: name)
          discard = true
          @depth += 1
        elsif name == "head" && @names.length != 1
          report(800, "htmlParseStartTag: misplaced <head> tag", str1: name)
          discard = true
          @depth += 1
        elsif name == "body"
          @names.count("body").times do
            report(800, "htmlParseStartTag: misplaced <body> tag", str1: name)
            discard = true
            @depth += 1
          end
        end

        attrs = parse_attributes
        check_invalid if @invalid
        if @ss.eos?
          discard = true
        elsif name == "meta" && attrs
          check_meta(attrs)
        end
        unless discard
          push(name)
          @handler.html_start_element(name, attrs, current_line)
        end
        return if (name = @names.last).nil?

        if @ss.skip(%r{/>})
          pop
        elsif @ss.skip(/>/)
          if VOID.key?(name)
            pop
          else
            @mode = DATA_MODES[name]
          end
        end
      end

      def check_meta(attrs)
        content = nil
        http = false
        attrs.each do |name, value|
          next if value.nil?

          case name
          when "http-equiv" then http = true if value.casecmp?("content-type")
          when "charset" then declare_encoding(value)
          when "content" then content = value
          end
        end
        return unless http && content && (match = /charset(?:=|[ \t\n\f\r].*?=)(.*)\z/im.match(content))

        declare_encoding(match[1])
      end

      def declare_encoding(label)
        return if @options & IGNORE_ENC != 0

        if @encoding.nil?
          if Encodings.find(label).nil?
            report(32, "Unsupported encoding: #{label}", str1: label, domain: Domain::PARSER)
          else
            @encoding = label.dup
          end
        end
      end

      def end_tag
        @ss.pos += 2
        byte = @ss.peek_byte
        if byte.nil?
          @text_line = current_line
          start_char_data
          return @handler.characters(+"</")
        elsif byte == 0x3E
          @ss.pos += 1
          return
        elsif !((byte >= 65 && byte <= 90) || (byte >= 97 && byte <= 122))
          return bogus_comment
        end

        name = scan_name(NAME)
        unless @ss.skip(/>/)
          parse_attributes
          check_invalid if @invalid
          return unless @ss.skip(%r{/?>})
        end

        if @depth > 0 && (name == "html" || name == "body" || name == "head")
          @depth -= 1
          return
        end
        unless @names.include?(name)
          return report(76, "Unexpected end tag : #{name}", str1: name)
        end

        auto_close_on_close(name)
        if @names.last == name
          pop
        else
          report(76, "Opening and ending tag mismatch: #{name} and #{@names.last}", str1: name, str2: @names.last)
        end
      end

      # --- the HTML 4 content model ----------------------------------------------------------------

      def push(name)
        @insert = 1 if @insert < 1 && name == "head"
        @insert = 2 if @insert < 2 && name == "body"
        @names << name
      end

      def pop
        @handler.html_end_element(@names.last)
        @names.pop
      end

      def finish_elements
        pop until @names.empty? || @names.last == ROOT
      end
      ROOT = "#root"

      def auto_close(new_tag)
        while (old = @names.last) && (closers = AUTO_CLOSE[old]) && closers.key?(new_tag)
          pop
        end
      end

      def auto_close_on_close(name)
        priority = PRIORITY[name] || 100
        @names.reverse_each do |open|
          break if open == name
          return if (PRIORITY[open] || 100) > priority
        end
        until (open = @names.last) == name
          if END_REQUIRED.key?(open)
            report(76, "Opening and ending tag mismatch: #{name} and #{open}", str1: name, str2: open)
          end
          pop
        end
      end

      def imply(name)
        push(name)
        @handler.html_start_element(name, nil, @implied_by_text ? @text_line : current_line)
      end

      def check_implied(name)
        return if @no_implied || name == "html"

        imply("html") if @names.empty?
        return if name == "body" || name == "head"

        if @names.length <= 1 && HEAD_CONTENT.include?(name)
          imply("head") if @insert < 1
        elsif name != "noframes" && name != "frame" && name != "frameset"
          imply("body") if @insert < 2 && !@names.include?("body") && !@names.include?("head")
        end
      end

      def start_char_data
        return if @no_implied

        @implied_by_text = true
        auto_close("p") if @names.last == "head"
        check_implied("p")
        @implied_by_text = false
      end

      public

      class << self
        include ParseFlags

        def parse_document(klass, source, url, encoding, options)
          url = url.nil? ? nil : Pure.cstr(url).dup
          encoding = encoding.nil? ? nil : Pure.cstr(encoding).dup
          errors = []
          doc = klass._blank(T_HTML_DOCUMENT)
          doc._url = url
          doc._standalone = true
          input = Input.new(source, encoding)
          builder = HTMLTreeBuilder.new(doc, options, errors)
          parser = new(
            input.text, builder, options,
            url: url, encoding: input.label, fixed: input.fixed, invalid: input.invalid, doc: doc
          )
          builder.parser = parser
          if encoding && Encodings.find(encoding).nil?
            errors << Pure.error("Unsupported encoding: #{encoding}", domain: Domain::IO, code: 32, str1: encoding)
          end
          parser.parse
          doc._encoding = parser.encoding&.dup
          if options & NODEFDTD == 0 && doc._int_subset.nil?
            doc._create_int_subset(
              "html", "-//W3C//DTD HTML 4.0 Transitional//EN", "http://www.w3.org/TR/REC-html40/loose.dtd"
            )
          end
          [doc, errors]
        end

        def parse_in_context(node, source, options)
          doc = node._document
          raise "error parsing fragment (1)" if node._type == T_FRAGMENT

          input = Input.new(source, doc._encoding || ((source.encoding == Encoding::UTF_8) ? "UTF-8" : nil))
          root = Pure.new_element(ROOT, doc)
          builder = HTMLTreeBuilder.new(doc, options, doc.errors, root: root)
          parser = new(input.text, builder, options, fixed: true, encoding: "UTF-8", invalid: input.invalid, doc: doc)
          builder.parser = parser
          parser.begin_content(ROOT)
          parser.parse
          nodes = []
          root._each_child do |child|
            child._detach
            nodes << child
          end
          XML::NodeSet._wrap(nodes, doc)
        end
      end
    end

    class HTMLTreeBuilder < TreeBuilder
      BOOLEAN = %w[
        checked compact declare defer disabled ismap multiple nohref noresize noshade nowrap readonly selected
      ].to_h { |n| [n, true] }.freeze

      def initialize(doc, options, errors, root: nil)
        super(doc, options, errors, root: root || doc)
        @root = root
        @ids = {}
        @quiet_warnings = options & ParseFlags::NOWARNING != 0
      end

      # Unlike the XML parser, this reports errors even if the options say not to.
      def error(error)
        @errors << error
      end

      def coalesce?
        true
      end

      def html_doctype(name, public_id, system_id)
        @doc._int_subset&._detach
        @doc._create_int_subset(name, public_id, system_id)
      end

      def html_start_element(name, attrs, line)
        node = XML::Element.allocate
        node._setup_parsed(@doc, name, nil, nil, line)
        duplicates = nil
        if attrs
          list = node._attrs = []
          prev = nil
          attrs.each do |attr_name, value|
            attr = XML::Attr.allocate
            value = +attr_name if value.nil? && BOOLEAN.key?(attr_name)
            attr._setup_attr(@doc, attr_name, value, nil)
            if value && !@in_context && (attr_name == "id" || (attr_name == "name" && name == "a"))
              if @ids.key?(value)
                (duplicates ||= []) << value
              else
                @ids[value.dup.freeze] = true
              end
            end
            attr._parent = node
            if prev
              prev._next = attr
              attr._prev = prev
            end
            list << (prev = attr)
          end
        end
        @current._append(node)
        @current = node
        duplicates&.each { |value| @parser.duplicate_id(value, Pure.node_path(node)) }
      end

      def html_end_element(_name)
        @current = @current._parent
      end

      def characters(str)
        super unless @current.equal?(@doc)
      end

      # HTML text is on the line where it starts, XML text on the one where it ends.
      def text_line
        @in_context ? 0 : @parser.text_line
      end

      def cdata(str)
        return if @current.equal?(@doc)

        last = @current._last
        if last && last._type == T_CDATA
          last._content << str
        else
          append(Pure.new_char_data(XML::CDATA, T_CDATA, str, @doc))
        end
      end

      def ignorable_html_whitespace?(name, allow)
        last = @current._last
        last = last._prev while last && last._type == T_COMMENT
        if last.nil? then !allow.key?(name)
        elsif last._type == T_TEXT || last._type == T_CDATA then false
        else !allow.key?(last._name)
        end
      end
    end

    class SAXHandler
      def coalesce?
        false
      end

      def html_doctype(_name, _public_id, _system_id)
      end

      def ignorable_html_whitespace?(_name, _allow)
        false
      end
    end

    module HTMLPushDriver
      class << self
        def run(parser)
          parser.step while !parser.done? && ready?(parser)
        end

        def ready?(parser)
          src = parser.src
          pos = parser.ss.pos
          size = src.bytesize
          return size - pos >= 4 if parser.phase == :start
          return false if pos >= size

          if parser.phase != :content
            pos += 1 while (byte = src.getbyte(pos)) && (byte == 0x20 || (byte >= 9 && byte <= 13))
            return false if pos >= size
          end
          if (name = parser.mode && parser.names.last)
            return src.match?(%r{</#{Regexp.escape(name)}[ \t\n\f\r/>]}i, src.byteslice(0, pos).length)
          end
          return size - pos > 1000 || !src.byteindex("<", pos).nil? if src.getbyte(pos) != 0x3C

          rest = src.byteslice(pos, 9)
          if rest.bytesize < 2 then false
          elsif rest.start_with?("<!") && rest.bytesize < 4 then false
          elsif rest.start_with?("<!--") then src.match?(/--!?>/, src.byteslice(0, pos + 4).length)
          elsif rest.start_with?("<!") && rest.bytesize < 9 then false
          elsif rest.match?(%r{\A<[!?]}) then !src.byteindex(">", pos).nil?
          else src.byteslice(pos..).match?(/\A<(?:[^"'>=]|=[ \t\n\f\r]*(?:"[^"]*"|'[^']*'|)|["'])*>/m)
          end
        end
      end
    end
  end

  module HTML4
    class Document < XML::Document
      class << self
        def new(*args)
          uri, external_id = args
          doc = allocate
          doc._setup_document(Pure::T_HTML_DOCUMENT, nil)
          doc._standalone = true
          if uri || external_id
            doc._create_int_subset("html", external_id && Pure.cstr(external_id).dup, uri && Pure.cstr(uri).dup)
          else
            doc._create_int_subset(
              "html", "-//W3C//DTD HTML 4.0 Transitional//EN", "http://www.w3.org/TR/REC-html40/loose.dtd"
            )
          end
          doc.send(:initialize, *args)
          doc
        end

        def read_memory(string, url, encoding, options)
          source = String.try_convert(string)
          raise TypeError, "no implicit conversion of #{Pure.describe(string)} into String" unless source

          _finish(*Pure::HTML4Parser.parse_document(self, source, url, encoding, Integer(options)), Integer(options))
        end

        def read_io(io, url, encoding, options)
          bytes = Pure::IOSource.read_all(io)
          if io.respond_to?(:encoding_found) && (found = io.encoding_found)
            raise found
          end

          _finish(*Pure::HTML4Parser.parse_document(self, bytes, url, encoding, Integer(options)), Integer(options))
        end

        private

        def _finish(doc, errors, options)
          if options & Pure::ParseFlags::RECOVER == 0 && !errors.empty?
            raise XML::SyntaxError, "Parser without recover option encountered error or warning: #{errors.first}"
          end

          doc.errors = errors
          doc
        end
      end

      def type
        @_type
      end
    end

    class ElementDescription
      class << self
        undef_method :new
        undef_method :allocate

        def [](name)
          name = Pure.cstr(name).downcase
          info = Pure::HTML4_ELEMENTS[name] or return
          description = Class.instance_method(:allocate).bind_call(self)
          description._setup(name, info)
          description
        end
      end

      def _setup(name, info)
        @name = name
        @info = info
      end

      def name = @name.dup
      def implied_start_tag? = @info[0]
      def implied_end_tag? = @info[1]
      def save_end_tag? = @info[2]
      def empty? = @info[3]
      def deprecated? = @info[4]
      def inline? = @info[5]
      def description = @info[6].dup
      def sub_elements = @info[7].map(&:dup)
      def default_sub_element = @info[8]&.dup
      def optional_attributes = @info[9].map(&:dup)
      def deprecated_attributes = @info[10].map(&:dup)
      def required_attributes = @info[11].map(&:dup)
    end

    class EntityLookup
      def get(name)
        name = Pure.cstr(name)
        value, description = Pure::HTML4_ENTITIES[name]
        value && EntityDescription.new(value, name.dup, description.dup)
      end
    end

    module SAX
      class Parser < XML::SAX::Parser
        private

        def initialize_native
          super
        end
      end

      class ParserContext < XML::SAX::ParserContext
        def parse_with(sax_parser)
          unless sax_parser.is_a?(XML::SAX::Parser)
            raise ArgumentError, "argument must be a Nokogiri::XML::SAX::Parser"
          end

          bytes = @source.is_a?(String) ? @source : Pure::IOSource.read_all(@source)
          input = Pure::HTML4Parser::Input.new(bytes, @encoding_label)
          handler = @handler = Pure::SAXHandler.new(sax_parser, html: true)
          @parser = Pure::HTML4Parser.new(
            input.text, handler, 0,
            url: @filename, encoding: input.label, fixed: input.fixed, invalid: input.invalid
          )
          handler.parser = @parser
          @parser.parse
          nil
        end
      end

      class PushParser < XML::SAX::PushParser
        private

        def initialize_native(sax_parser, filename, encoding)
          label = encoding && Pure.cstr(encoding)
          raise ArgumentError, "Unsupported Encoding" if label && Pure::Encodings.find(label).nil?

          super(sax_parser, filename)
          @_encoding = label
          @_bytes = String.new(encoding: Encoding::BINARY)
          self
        end

        def native_write(chunk, last)
          _state
          last = last == true
          @_bytes << String(chunk).b unless chunk.nil?
          return _finish_write if @_finished

          _start_or_feed(last)
          if @_parser
            last ? @_parser.parse : Pure::HTMLPushDriver.run(@_parser)
          end
          @_finished = last
          _finish_write
        end

        def _start_or_feed(last)
          if @_decoder.nil? || !@_decoder.is_a?(Pure::StreamDecoder) || @_parser.nil?
            return if !last && @_bytes.bytesize < 4

            input = Pure::HTML4Parser::Input.new(@_bytes, @_encoding)
            label = input.label
            @_decoder = Pure::StreamDecoder.new(@_encoding || (label if @_bytes.ascii_only? == false) || "UTF-8")
            text = @_decoder.decode(@_bytes, last)
            @_handler = Pure::SAXHandler.new(@_sax_parser, html: true)
            @_parser = Pure::HTML4Parser.new(text, @_handler, @_options, url: @_filename, encoding: label, invalid: input.invalid)
            @_handler.parser = @_parser
          else
            @_parser.feed(@_decoder.decode(@_bytes, last) || "")
          end
          @_bytes = String.new(encoding: Encoding::BINARY)
        end
      end
    end
  end
end
