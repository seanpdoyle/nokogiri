# frozen_string_literal: true

require "strscan"
require_relative "html5_entities"

module Nokogiri
  module Pure
    # The WHATWG parsing algorithm (https://html.spec.whatwg.org/multipage/parsing.html).
    #
    # The standard describes a tokenizer that consumes one code point at a time. This one consumes the
    # longest run that a single state would, so text, names and values are each a single regexp match.
    module HTML5Errors
      TOKENIZER = {
        "abrupt-closing-of-empty-comment" => "Empty comment abruptly closed by '%s', use '-->'.",
        "abrupt-doctype-public-identifier" => "DOCTYPE public identifier missing closing %s.",
        "abrupt-doctype-system-identifier" => "DOCTYPE system identifier missing closing %s.",
        "absence-of-digits-in-numeric-character-reference" =>
          "Numeric character reference '%s' does not contain any %sdigits.",
        "cdata-in-html-content" => "CDATA section outside foreign (SVG or MathML) content.",
        "character-reference-outside-unicode-range" =>
          "Numeric character reference '%s' references a code point that is outside the valid Unicode range.",
        "control-character-in-input-stream" => "Input contains prohibited control code point U+%04X.",
        "control-character-reference" =>
          "Numeric character reference '%s' references prohibited control code point U+%04X.",
        "end-tag-with-attributes" => "End tag contains attributes.",
        "duplicate-attribute" => "Tag contains multiple attributes with the same name.",
        "end-tag-with-trailing-solidus" => "End tag ends with '/>', use '>'.",
        "eof-before-tag-name" => "End of input where a tag name is expected.",
        "eof-in-cdata" => "End of input in CDATA section.",
        "eof-in-comment" => "End of input in comment.",
        "eof-in-doctype" => "End of input in DOCTYPE.",
        "eof-in-script-html-comment-like-text" =>
          "End of input in text that resembles an HTML comment inside script element content.",
        "eof-in-tag" => "End of input in tag.",
        "incorrectly-closed-comment" => "Comment closed incorrectly by '--!>', use '-->'.",
        "incorrectly-opened-comment" =>
          "Comment, DOCTYPE, or CDATA opened incorrectly, use '<!--', '<!DOCTYPE', or '<![CDATA['.",
        "invalid-character-sequence-after-doctype-name" =>
          "Invalid character sequence after DOCTYPE name, expected 'PUBLIC', 'SYSTEM', or '>'.",
        "invalid-first-character-of-tag-name" => "Invalid first %s.",
        "missing-attribute-value" => "Missing attribute value.",
        "missing-doctype-name" => "Missing DOCTYPE name.",
        "missing-doctype-public-identifier" => "Missing DOCTYPE public identifier.",
        "missing-doctype-system-identifier" => "Missing DOCTYPE system identifier.",
        "missing-end-tag-name" => "Missing end tag name.",
        "missing-quote-before-doctype-public-identifier" => "Missing quote before DOCTYPE public identifier.",
        "missing-quote-before-doctype-system-identifier" => "Missing quote before DOCTYPE system identifier.",
        "missing-semicolon-after-character-reference" => "Missing semicolon after character reference '%s'.",
        "missing-whitespace-after-doctype-public-keyword" => "Missing whitespace after 'PUBLIC' keyword.",
        "missing-whitespace-after-doctype-system-keyword" => "Missing whitespace after 'SYSTEM' keyword.",
        "missing-whitespace-before-doctype-name" =>
          "Missing whitespace between 'DOCTYPE' keyword and DOCTYPE name.",
        "missing-whitespace-between-attributes" => "Missing whitespace between attributes.",
        "missing-whitespace-between-doctype-public-and-system-identifiers" =>
          "Missing whitespace between DOCTYPE public and system identifiers.",
        "nested-comment" => "Nested comment.",
        "noncharacter-character-reference" => "Numeric character reference '%s' references noncharacter U+%04X.",
        "noncharacter-in-input-stream" => "Input contains noncharacter U+%04X.",
        "non-void-html-element-start-tag-with-trailing-solidus" =>
          "Start tag of nonvoid HTML element ends with '/>', use '>'.",
        "null-character-reference" => "Numeric character reference '%s' references U+0000.",
        "surrogate-character-reference" => "Numeric character reference '%s' references surrogate U+%4X.",
        "unexpected-character-after-doctype-system-identifier" =>
          "Unexpected character after DOCTYPE system identifier.",
        "unexpected-character-in-attribute-name" => "Unexpected character (%s) in attribute name.",
        "unexpected-character-in-unquoted-attribute-value" =>
          "Unexpected character (%s) in unquoted attribute value.",
        "unexpected-equals-sign-before-attribute-name" => "Unexpected '=' before an attribute name.",
        "unexpected-null-character" => "Input contains unexpected U+0000.",
        "unexpected-question-mark-instead-of-tag-name" => "Unexpected '?' where start tag name is expected.",
        "unexpected-solidus-in-tag" => "Unexpected '/' in tag.",
        "unknown-named-character-reference" => "Unknown named character reference '%s'.",
        "utf8-invalid" => "Invalid UTF8 encoding.",
        "utf8-truncated" => "UTF8 character truncated.",
      }.freeze
      TAB_STOP = 8
    end

    module HTML5Tables
      SVG = :svg
      MATHML = :math

      SPECIAL = 1
      SCOPE = 2            # ends "in scope"
      LIST_SCOPE = 4       # also ends "in list item scope"
      BUTTON_SCOPE = 8     # also ends "in button scope"
      TABLE_SCOPE = 16     # ends "in table scope"
      SELECT_SCOPE = 32    # does not end "in select scope"
      IMPLIED_END = 64
      THOROUGH_END = 128
      CLOSABLE = 256       # may be left open at the end of the body
      HEADING = 512
      TABLE_TEXT = 1024    # characters here are "in table text"
      FOSTER = 2048        # content that does not belong here is foster parented
      LIST_STOP = 4096     # special, except address, div and p
      FOREIGN = 8192
      MATHML_TEXT = 16384  # MathML text integration point
      HTML_POINT = 32768   # HTML integration point
      ANNOTATION = 65536   # MathML annotation-xml

      groups = {
        SPECIAL => %w[
          address applet area article aside base basefont bgsound blockquote body br button caption center col colgroup
          dd details dir div dl dt embed fieldset figcaption figure footer form frame frameset h1 h2 h3 h4 h5 h6 head
          header hgroup hr html iframe img input li link listing marquee menu meta nav noembed noframes noscript object
          ol p param plaintext pre script section select style summary table tbody td template textarea tfoot th thead
          title tr ul wbr xmp
        ],
        SCOPE => %w[applet caption html table td th marquee object template],
        LIST_SCOPE => %w[ol ul],
        BUTTON_SCOPE => %w[button],
        TABLE_SCOPE => %w[html table template],
        SELECT_SCOPE => %w[optgroup option],
        IMPLIED_END => %w[dd dt li optgroup option p rb rp rt rtc],
        THOROUGH_END => %w[caption colgroup dd dt li optgroup option p rb rp rt rtc tbody td tfoot th thead tr],
        CLOSABLE => %w[dd dt li optgroup option p rb rp rt rtc tbody td tfoot th thead tr body html],
        HEADING => %w[h1 h2 h3 h4 h5 h6],
        TABLE_TEXT => %w[table tbody template tfoot thead tr],
        FOSTER => %w[table tbody tfoot thead tr],
      }
      flags = Hash.new(0)
      groups.each { |bit, names| names.each { |n| flags[n] |= bit } }
      flags.each_key do |n|
        flags[n] |= LIST_STOP if flags[n] & SPECIAL != 0 && !["address", "div", "p"].include?(n)
      end
      FLAGS = flags.dup.tap { |f| f.default = 0 }.freeze

      point = FOREIGN | SPECIAL | SCOPE | LIST_STOP
      SVG_FLAGS = Hash.new(FOREIGN).merge(
        "foreignObject" => point | HTML_POINT, "desc" => point | HTML_POINT, "title" => point | HTML_POINT,
      ).tap { |f| f.default = FOREIGN }.freeze
      MATHML_FLAGS = Hash.new(FOREIGN).merge(
        "mi" => point | MATHML_TEXT, "mo" => point | MATHML_TEXT, "mn" => point | MATHML_TEXT,
        "ms" => point | MATHML_TEXT, "mtext" => point | MATHML_TEXT, "annotation-xml" => point | ANNOTATION
      ).tap { |f| f.default = FOREIGN }.freeze

      SVG_TAGS = %w[
        altGlyph altGlyphDef altGlyphItem animateColor animateMotion animateTransform clipPath feBlend feColorMatrix
        feComponentTransfer feComposite feConvolveMatrix feDiffuseLighting feDisplacementMap feDistantLight feFlood
        feFuncA feFuncB feFuncG feFuncR feGaussianBlur feImage feMerge feMergeNode feMorphology feOffset fePointLight
        feSpecularLighting feSpotLight feTile feTurbulence foreignObject glyphRef linearGradient radialGradient textPath
      ].to_h { |n| [n.downcase, n] }.freeze

      SVG_ATTRIBUTES = %w[
        attributeName attributeType baseFrequency baseProfile calcMode clipPathUnits diffuseConstant edgeMode filterUnits
        glyphRef gradientTransform gradientUnits kernelMatrix kernelUnitLength keyPoints keySplines keyTimes lengthAdjust
        limitingConeAngle markerHeight markerUnits markerWidth maskContentUnits maskUnits numOctaves pathLength
        patternContentUnits patternTransform patternUnits pointsAtX pointsAtY pointsAtZ preserveAlpha preserveAspectRatio
        primitiveUnits refX refY repeatCount repeatDur requiredExtensions requiredFeatures specularConstant
        specularExponent spreadMethod startOffset stdDeviation stitchTiles surfaceScale systemLanguage tableValues targetX
        targetY textLength viewBox viewTarget xChannelSelector yChannelSelector zoomAndPan
      ].to_h { |n| [n.downcase, n] }.freeze

      # name => [local name, prefix]
      FOREIGN_ATTRIBUTES = {
        "xlink:actuate" => ["actuate", "xlink"], "xlink:arcrole" => ["arcrole", "xlink"],
        "xlink:href" => ["href", "xlink"], "xlink:role" => ["role", "xlink"], "xlink:show" => ["show", "xlink"],
        "xlink:title" => ["title", "xlink"], "xlink:type" => ["type", "xlink"], "xml:lang" => ["lang", "xml"],
        "xml:space" => ["space", "xml"], "xmlns" => ["xmlns", "xmlns"], "xmlns:xlink" => ["xlink", "xmlns"],
      }.each_value(&:freeze).freeze

      NAMESPACE_URIS = {
        "svg" => "http://www.w3.org/2000/svg", "math" => "http://www.w3.org/1998/Math/MathML",
        "xlink" => "http://www.w3.org/1999/xlink", "xml" => XML_NS, "xmlns" => "http://www.w3.org/2000/xmlns/",
      }.freeze

      # Start tags that end foreign content.
      BREAKOUT = %w[
        b big blockquote body br center code dd div dl dt em embed h1 h2 h3 h4 h5 h6 head hr i img li listing menu meta
        nobr ol p pre ruby s small span strong strike sub sup table tt u ul var
      ].to_h { |n| [n, true] }.freeze

      QUIRKS_PREFIXES = [
        "+//silmaril//dtd html pro v0r11 19970101//", "-//advasoft ltd//dtd html 3.0 aswedit + extensions//",
        "-//as//dtd html 3.0 aswedit + extensions//", "-//ietf//dtd html 2.0 level 1//",
        "-//ietf//dtd html 2.0 level 2//", "-//ietf//dtd html 2.0 strict level 1//",
        "-//ietf//dtd html 2.0 strict level 2//", "-//ietf//dtd html 2.0 strict//", "-//ietf//dtd html 2.0//",
        "-//ietf//dtd html 2.1e//", "-//ietf//dtd html 3.0//", "-//ietf//dtd html 3.2 final//",
        "-//ietf//dtd html 3.2//", "-//ietf//dtd html 3//", "-//ietf//dtd html level 0//",
        "-//ietf//dtd html level 1//", "-//ietf//dtd html level 2//", "-//ietf//dtd html level 3//",
        "-//ietf//dtd html strict level 0//", "-//ietf//dtd html strict level 1//",
        "-//ietf//dtd html strict level 2//", "-//ietf//dtd html strict level 3//", "-//ietf//dtd html strict//",
        "-//ietf//dtd html//", "-//metrius//dtd metrius presentational//",
        "-//microsoft//dtd internet explorer 2.0 html strict//", "-//microsoft//dtd internet explorer 2.0 html//",
        "-//microsoft//dtd internet explorer 2.0 tables//", "-//microsoft//dtd internet explorer 3.0 html strict//",
        "-//microsoft//dtd internet explorer 3.0 html//", "-//microsoft//dtd internet explorer 3.0 tables//",
        "-//netscape comm. corp.//dtd html//", "-//netscape comm. corp.//dtd strict html//",
        "-//o'reilly and associates//dtd html 2.0//", "-//o'reilly and associates//dtd html extended 1.0//",
        "-//o'reilly and associates//dtd html extended relaxed 1.0//",
        "-//softquad software//dtd hotmetal pro 6.0::19990601::extensions to html 4.0//",
        "-//softquad//dtd hotmetal pro 4.0::19971010::extensions to html 4.0//",
        "-//spyglass//dtd html 2.0 extended//", "-//sq//dtd html 2.0 hotmetal + extensions//",
        "-//sun microsystems corp.//dtd hotjava html//", "-//sun microsystems corp.//dtd hotjava strict html//",
        "-//w3c//dtd html 3 1995-03-24//", "-//w3c//dtd html 3.2 draft//", "-//w3c//dtd html 3.2 final//",
        "-//w3c//dtd html 3.2//", "-//w3c//dtd html 3.2s draft//", "-//w3c//dtd html 4.0 frameset//",
        "-//w3c//dtd html 4.0 transitional//", "-//w3c//dtd html experimental 19960712//",
        "-//w3c//dtd html experimental 970421//", "-//w3c//dtd w3 html//", "-//w3o//dtd w3 html 3.0//",
        "-//webtechs//dtd mozilla html 2.0//", "-//webtechs//dtd mozilla html//",
      ].freeze
      QUIRKS_PUBLIC_IDS = [
        "-//w3o//dtd w3 html strict 3.0//en//", "-/w3c/dtd html 4.0 transitional/en", "html",
      ].freeze
      QUIRKS_SYSTEM_ID = "http://www.ibm.com/data/dtd/v11/ibmxhtml1-transitional.dtd"
      LIMITED_QUIRKS_PREFIXES = ["-//w3c//dtd xhtml 1.0 frameset//", "-//w3c//dtd xhtml 1.0 transitional//"].freeze
      HTML401_PREFIXES = ["-//w3c//dtd html 4.01 frameset//", "-//w3c//dtd html 4.01 transitional//"].freeze

      CHAR_REF_REPLACEMENTS = {
        0x80 => 0x20AC, 0x82 => 0x201A, 0x83 => 0x0192, 0x84 => 0x201E, 0x85 => 0x2026, 0x86 => 0x2020, 0x87 => 0x2021,
        0x88 => 0x02C6, 0x89 => 0x2030, 0x8A => 0x0160, 0x8B => 0x2039, 0x8C => 0x0152, 0x8E => 0x017D, 0x91 => 0x2018,
        0x92 => 0x2019, 0x93 => 0x201C, 0x94 => 0x201D, 0x95 => 0x2022, 0x96 => 0x2013, 0x97 => 0x2014, 0x98 => 0x02DC,
        0x99 => 0x2122, 0x9A => 0x0161, 0x9B => 0x203A, 0x9C => 0x0153, 0x9E => 0x017E, 0x9F => 0x0178,
      }.freeze
    end

    class HTML5Parser
      include HTML5Tables

      REPLACEMENT = "\uFFFD"
      NO_QUIRKS = 0
      QUIRKS = 1
      LIMITED_QUIRKS = 2

      # How much memory cloned formatting elements may use, as gumbo-parser would count it.
      CLONED_BYTES = 32 * 1024 * 1024
      CLONED_BYTES_PER_INPUT_BYTE = 128
      CLONED_NODE = 168
      CLONED_ATTRIBUTE = 160

      class << self
        include HTML5Tables

        def quirks_mode(name, public_id, system_id)
          pub = public_id ? public_id.downcase(:ascii) : ""
          return QUIRKS if name != "html" || QUIRKS_PUBLIC_IDS.include?(pub) ||
            system_id&.casecmp?(QUIRKS_SYSTEM_ID) || pub.start_with?(*QUIRKS_PREFIXES) ||
            (system_id.nil? && pub.start_with?(*HTML401_PREFIXES))
          return LIMITED_QUIRKS if pub.start_with?(*LIMITED_QUIRKS_PREFIXES) || pub.start_with?(*HTML401_PREFIXES)

          NO_QUIRKS
        end
      end

      attr_reader :quirks_mode

      # +doc+ is the document that owns the new nodes and +root+ the node to put them in, which is
      # either the document or a fragment.
      def initialize(input, doc, root, max_attributes:, max_errors:, max_tree_depth:, parse_noscript_content_as_text: false)
        @original = input
        @source = decode(input)
        @s = StringScanner.new(@source)
        @s.pos = 3 if @source.byteslice(0, 3) == "\uFEFF"
        @doc = doc
        @root = root
        @max_attributes = (max_attributes < 0) ? Float::INFINITY : max_attributes
        @max_errors = (max_errors < 0) ? Float::INFINITY : max_errors
        @max_depth = (max_tree_depth < 0) ? Float::INFINITY : max_tree_depth
        @scripting = parse_noscript_content_as_text ? true : false

        @errors = []
        @line = 1
        @next_newline = @source.byteindex("\n") || Float::INFINITY
        @names_cache = {}

        @state = :data
        @raw_name = nil
        @mode = :initial
        @original_mode = nil
        @template_modes = []
        # the stack of open elements, as parallel arrays; @names has nil for foreign elements
        @open = []
        @names = []
        @flags = []
        @formatting = []
        @html = @head = @form = nil
        @frameset_ok = true
        @foster = false
        @ignore_newline = false
        @text = nil
        @text_type = :space
        @text_line = 0
        @table_text = []
        @quirks_mode = NO_QUIRKS
        @context = nil
        @context_flags = 0
        @foreign_seen = @moved = false
        @cloned = 0
        @clone_limit = @max_depth.is_a?(Float) ? @max_depth : CLONED_BYTES + (CLONED_BYTES_PER_INPUT_BYTE * input.bytesize)
      end

      # The document fragment algorithm.
      def fragment(name, namespace, encoding: nil, quirks_mode: NO_QUIRKS, form: false)
        @quirks_mode = quirks_mode
        name = -name.downcase(:ascii)
        @context = [name, namespace]
        case namespace
        when nil
          @context_flags = FLAGS[name]
          case name
          when "title", "textarea" then @state = :rcdata
          when "style", "xmp", "iframe", "noembed", "noframes" then @state = :rawtext
          when "script" then @state = :script
          when "noscript" then @state = :rawtext if @scripting
          when "plaintext" then @state = :plaintext
          end
        when SVG
          @context_flags = SVG_FLAGS[SVG_TAGS.fetch(name, name)]
        when MATHML
          @context_flags = MATHML_FLAGS[name]
          if encoding && ["text/html", "application/xhtml+xml"].include?(encoding.downcase(:ascii))
            @context_flags |= HTML_POINT
          end
        end

        @token_pos = @s.pos
        @html = create_element("html", nil, 0)
        push(@html, "html", FLAGS["html"])
        @template_modes << :in_template if name == "template" && namespace.nil?
        reset_insertion_mode
        @form = :ancestor if form
        run
        children = []
        @html._each_child { |c| children << c }
        children.each do |child|
          child._detach
          @root._append(child)
        end
        finish(children)
      end

      def document
        @token_pos = @s.pos
        run
        finish([@html])
      end

      def errors(url)
        return [] if @max_errors == 0

        merged = []
        input = input_errors
        parser = @errors
        i = j = 0
        while merged.length < @max_errors
          a = input[i]
          b = parser[j]
          break if a.nil? && b.nil?

          if b.nil? || (a && a[0] <= b[0])
            merged << a
            i += 1
          else
            merged << b
            j += 1
          end
        end
        merged.map { |_, code, pos, message| syntax_error(code, pos, message, url) }
      end

      private

      # --- input ----------------------------------------------------------------------------------

      def decode(input)
        str = input
        unless str.valid_encoding?
          str = str.scrub(REPLACEMENT)
          @invalid = true
        end
        str = str.gsub(/\r\n?/, "\n") if str.include?("\r")
        str
      end

      # (gumbo-parser does not report U+001F, although the standard counts it as a control)
      BAD_INPUT = /[\u0001-\u0008\u000B\u000E-\u001E\u007F-\u009F\uFDD0-\uFDEF\uFFFE\uFFFF\u{1FFFE}\u{1FFFF}\u{2FFFE}\u{2FFFF}\u{3FFFE}\u{3FFFF}\u{4FFFE}\u{4FFFF}\u{5FFFE}\u{5FFFF}\u{6FFFE}\u{6FFFF}\u{7FFFE}\u{7FFFF}\u{8FFFE}\u{8FFFF}\u{9FFFE}\u{9FFFF}\u{AFFFE}\u{AFFFF}\u{BFFFE}\u{BFFFF}\u{CFFFE}\u{CFFFF}\u{DFFFE}\u{DFFFF}\u{EFFFE}\u{EFFFF}\u{FFFFE}\u{FFFFF}\u{10FFFE}\u{10FFFF}]/
      private_constant :BAD_INPUT

      # Errors about the input stream itself: [read position, code, position, message]
      def input_errors
        found = []
        pos = 0
        while found.length < @max_errors && (at = @source.byteindex(BAD_INPUT, pos))
          char = Regexp.last_match(0)
          code = char.ord
          name = (code < 0xA0) ? "control-character-in-input-stream" : "noncharacter-in-input-stream"
          found << [at, name, at, format(HTML5Errors::TOKENIZER[name], code)]
          pos = at + char.bytesize
        end
        return found unless @invalid

        shifts
        (found + @invalid_errors).sort_by.with_index { |e, i| [e[0], i] }
      end

      def line_at(pos)
        while @next_newline < pos
          @line += 1
          @next_newline = @source.byteindex("\n", @next_newline + 1) || Float::INFINITY
        end
        @line
      end

      def position(pos)
        @newlines ||= newlines(@source)
        line = @newlines.bsearch_index { |at| at >= pos } || @newlines.length
        first = (line == 0) ? 0 : @newlines[line - 1] + 1
        column = 1
        before = @source.byteslice(first, pos - first)
        before = before.delete_prefix("\uFEFF") if first == 0
        return [line + 1, before.length + 1] unless before.include?("\t")

        before.each_char do |c|
          column = (c == "\t") ? ((column / HTML5Errors::TAB_STOP) + 1) * HTML5Errors::TAB_STOP : column + 1
        end
        [line + 1, column]
      end

      def newlines(str)
        found = []
        at = -1
        found << at while (at = str.byteindex("\n", at + 1))
        found
      end

      def syntax_error(code, pos, message, url)
        line, column = position(pos)
        text = source_line(pos)
        Pure.error(
          "#{message}\n#{text}\n#{" " * (column - 1)}^\n",
          domain: Domain::PARSER, code: 1, level: ERROR, file: url, line: line, str1: code, column: column,
        )
      end

      # The line of the original input, with its original line ending, that contains +pos+.
      def source_line(pos)
        if @invalid || @original.include?("\r")
          i = shifts.bsearch_index { |at, _| at > pos } || shifts.length
          pos += shifts[i - 1][1] if i > 0
        end
        @binary ||= @original.b
        first = pos
        first -= 1 if first > 0 && (first == @binary.bytesize || @binary.getbyte(first) == 10)
        first = (first <= 0) ? 0 : (@binary.byterindex("\n", first) || -1) + 1
        last = @binary.byteindex("\n", pos) || @binary.bytesize
        (last > first) ? @original.byteslice(first, last - first) : ""
      end

      # [position in the decoded text, how much further along the same place is in the input], wherever
      # the difference changes. This also notes the errors for ill-formed UTF-8.
      def shifts
        return @shifts if @shifts

        input = @original.dup.force_encoding(Encoding::UTF_8)
        invalid = []
        if @invalid
          input = input.scrub { |bad|
            invalid << bad
            REPLACEMENT
          }
        end
        binary = @original.b
        found = []
        @invalid_errors = []
        shift = at = removed = 0
        while (at = input.byteindex(/\r\n|\uFFFD/, at))
          pos = at - removed
          if input.getbyte(at) == 13
            found << [pos + 1, shift += 1]
            removed += 1
            at += 2
          else
            at += REPLACEMENT.bytesize
            next if binary.byteslice(pos + shift, REPLACEMENT.bytesize) == REPLACEMENT.b

            bad = invalid.shift
            truncated = pos + shift + bad.bytesize == binary.bytesize && bad.getbyte(0).between?(0xC2, 0xF4)
            name = truncated ? "utf8-truncated" : "utf8-invalid"
            @invalid_errors << [pos, name, pos, HTML5Errors::TOKENIZER[name]]
            found << [pos + REPLACEMENT.bytesize, shift += bad.bytesize - REPLACEMENT.bytesize]
          end
        end
        @shifts = found
      end

      # --- errors ---------------------------------------------------------------------------------

      def tokenizer_error(code, pos, *args, read: pos)
        return if @errors.length >= @max_errors

        message = HTML5Errors::TOKENIZER[code]
        message = format(message, *args) unless args.empty?
        @errors << [read, code, pos, message]
      end

      # A tree construction error about the current token. +type+ is :start, :end, :char, :null, :eof
      # or :doctype.
      def parse_error(type, name = nil, pos = @token_pos)
        return if @errors.length >= @max_errors

        message = if @mode == :initial && type != :doctype then "Expected a doctype token"
        else
          case type
          when :doctype then "This is not a legal doctype"
          when :char then "Character tokens aren't legal here"
          when :null then "Null bytes are not allowed in HTML5"
          when :eof then "Premature end of file.#{open_tags}"
          else "#{(type == :start) ? "Start" : "End"} tag '#{name}' isn't allowed here.#{open_tags}"
          end
        end
        @errors << [(type == :char) ? pos + 1 : @s.pos, "generic-parser", pos, message]
      end

      def open_tags
        " Currently open tags: #{@open.map { |n| (n._name == "foreignObject") ? "foreignobject" : n._name }.join(", ")}."
      end

      def character_errors(str, pos)
        return if @max_errors == 0

        str.each_char do |c|
          parse_error(:char, nil, pos)
          pos = @from_reference ? @s.pos : pos + c.bytesize
        end
      end

      # --- tokenizer ------------------------------------------------------------------------------

      def run
        s = @s
        until @done
          if @open.length > @max_depth
            raise ArgumentError, "Document tree depth limit exceeded"
          elsif @cloned > @clone_limit
            raise ArgumentError, "Cloned formatting elements limit exceeded"
          end

          @token_pos = @pending_pos || s.pos
          @pending_pos = nil if @pending_pos && !s.eos?
          case @state
          when :data
            if (str = plain_text || s.scan(/[^<&\0]+/)) then text(str, @token_pos)
            elsif s.eos? then eof
            else
              case s.peek_byte
              when 60 then markup
              when 38 then reference_token
              else
                tokenizer_error("unexpected-null-character", @token_pos)
                s.pos += 1
                null_character
              end
            end
          when :rcdata then rcdata
          when :rawtext then rawtext
          when :script then script_data
          when :plaintext
            str = s.rest
            s.terminate
            raw_text(str, @token_pos)
            eof
          end
        end
      end

      # Text up to the next tag, if there is nothing in it that needs a closer look
      def plain_text
        pos = @s.pos
        stop = @source.byteindex("<", pos) or return
        return if stop == pos

        str = @source.byteslice(pos, stop - pos)
        return if str.include?("\0")

        if str.include?("&")
          # errors need the position of every token
          return if @max_errors != 0

          str = Escape.decode(str) or return
        end
        @s.pos = stop
        str
      end

      SIMPLE_ATTRIBUTE = /[\t\n\f ]+([a-zA-Z][a-zA-Z0-9_:.-]*)=(?:"([^"&\0]*)"|'([^'&\0]*)')(?=[\t\n\f >])/
      private_constant :SIMPLE_ATTRIBUTE

      def markup
        s = @s
        if (raw = s.scan(/<[a-zA-Z][^\t\n\f \/>\0]*/))
          tag(raw, 1, true)
        elsif (raw = s.scan(%r{</[a-zA-Z][^\t\n\f />\0]*}))
          tag(raw, 2, false)
        elsif s.skip(/<!/) then declaration
        elsif s.skip(%r{</})
          if s.skip(/>/)
            # nothing is emitted, so the next token starts here too
            tokenizer_error("missing-end-tag-name", s.pos - 1)
            @pending_pos = @token_pos
          elsif s.eos?
            tokenizer_error("eof-before-tag-name", s.pos)
            text("</", @token_pos)
          else
            invalid_tag_name
            bogus_comment
          end
        else
          s.pos += 1
          if s.match?(/\?/)
            tokenizer_error("unexpected-question-mark-instead-of-tag-name", s.pos)
            bogus_comment
          elsif s.eos?
            tokenizer_error("eof-before-tag-name", s.pos)
            text("<", @token_pos)
          else
            invalid_tag_name
            text("<", @token_pos)
          end
        end
      end

      def invalid_tag_name
        return if @max_errors == 0

        char = @s.check(/./m)
        code = char.ord
        what = code.between?(32, 126) ? "character of tag name '#{char}'" : format("code point of tag name U+%04X", code)
        tokenizer_error("invalid-first-character-of-tag-name", @s.pos, what)
      end

      # +raw+ is "<name" or "</name"; the rest of the tag is still to be read.
      def tag(raw, offset, start)
        s = @s
        name = @names_cache[raw] ||= -raw.byteslice(offset..).downcase(:ascii)
        if s.peek_byte == 62
          s.pos += 1
          return start ? start_tag_token(name, nil, false) : end_tag_token(name)
        end

        name = null_in_name(name) while s.peek_byte == 0
        attributes(name, start)
      end

      # A NUL in a tag name becomes U+FFFD.
      def null_in_name(name)
        tokenizer_error("unexpected-null-character", @s.pos)
        @s.pos += 1
        rest = @s.scan(/[^\t\n\f \/>\0]+/)
        -"#{name}#{REPLACEMENT}#{rest&.downcase(:ascii)}"
      end

      def attributes(tag_name, start)
        s = @s
        attrs = nil
        seen = nil
        loop do
          if @max_attributes > 32 && (attrs.nil? || attrs.length < 32) && s.match?(SIMPLE_ATTRIBUTE)
            raw = s[1]
            name = @names_cache[raw] ||= -raw.downcase(:ascii)
            if attrs.nil? || !attrs.include?(name)
              value = s[2] || s[3]
              s.pos += s.matched_size
              attrs ? attrs << name << value : attrs = [name, value]
              next
            end
          end

          s.skip(/[\t\n\f ]+/)
          name_pos = s.pos
          case s.peek_byte
          when 62
            s.pos += 1
            return finish_tag(tag_name, attrs, false, start)
          when 47
            s.pos += 1
            if s.skip(/>/) then return finish_tag(tag_name, attrs, true, start)
            elsif s.eos? then return eof_in_tag
            end

            tokenizer_error("unexpected-solidus-in-tag", s.pos)
            next
          when nil then return eof_in_tag
          when 61 then tokenizer_error("unexpected-equals-sign-before-attribute-name", name_pos)
          end

          raw = s.scan(%r{=?[^\t\n\f />=]*})
          name = @names_cache[raw] ||= -raw.downcase(:ascii)
          name = attribute_name(name, name_pos) if name.match?(/["'<\0]/)
          return eof_in_tag if s.eos?

          if attrs.nil?
            attrs = [name, ""]
          elsif attrs.length >= @max_attributes * 2
            raise ArgumentError, "Attributes per element limit exceeded"
          else
            duplicate = if attrs.length < 32
              i = 0
              i += 2 while (known = attrs[i]) && known != name
              !known.nil?
            else
              seen ||= attrs.each_slice(2).to_h { |n, _| [n, true] }
              seen.key?(name) || (seen[name] = true) && false
            end
            if duplicate then tokenizer_error("duplicate-attribute", name_pos, read: s.pos)
            else attrs << name << ""
            end
          end
          raise ArgumentError, "Attributes per element limit exceeded" if @max_attributes == 0

          s.skip(/[\t\n\f ]+/)
          return eof_in_tag if s.eos?
          next unless s.skip(/=/)

          value = attribute_value
          return eof_in_tag if value.nil?

          attrs[-1] = value unless duplicate
        end
      end

      def attribute_name(name, pos)
        if @max_errors != 0
          name.each_char do |c|
            case c
            when '"', "'", "<" then tokenizer_error("unexpected-character-in-attribute-name", pos, c)
            when "\0" then tokenizer_error("unexpected-null-character", pos)
            end
            pos += c.bytesize
          end
        end
        name.include?("\0") ? -name.gsub("\0", REPLACEMENT) : name
      end

      def attribute_value
        s = @s
        s.skip(/[\t\n\f ]+/)
        case s.peek_byte
        when 34
          s.pos += 1
          value = s.scan(/[^"&\0]*/)
          value = quoted_value(value, 34, /[^"&\0]+/) if s.peek_byte != 34
        when 39
          s.pos += 1
          value = s.scan(/[^'&\0]*/)
          value = quoted_value(value, 39, /[^'&\0]+/) if s.peek_byte != 39
        when 62
          tokenizer_error("missing-attribute-value", s.pos)
          return ""
        when nil then return
        else return unquoted_value
        end
        return if value.nil?

        s.pos += 1
        case s.peek_byte
        when 62, 32, 10, 47, 9, 12, nil then nil
        else tokenizer_error("missing-whitespace-between-attributes", s.pos)
        end
        value
      end

      def quoted_value(value, quote, run)
        s = @s
        value = +value
        until (byte = s.peek_byte) == quote
          case byte
          when nil then return
          when 38 then value << character_reference(true)
          when 0
            tokenizer_error("unexpected-null-character", s.pos)
            s.pos += 1
            value << REPLACEMENT
          else value << s.scan(run)
          end
        end
        value
      end

      def unquoted_value
        s = @s
        value = +""
        loop do
          if (str = s.scan(/[^\t\n\f &>\0"'<=`]+/)) then value << str
          else
            case (byte = s.peek_byte)
            when nil then return
            when 38 then value << character_reference(true)
            when 0
              tokenizer_error("unexpected-null-character", s.pos)
              s.pos += 1
              value << REPLACEMENT
            when 34, 39, 60, 61, 96
              tokenizer_error("unexpected-character-in-unquoted-attribute-value", s.pos, byte.chr)
              s.pos += 1
              value << byte.chr
            else return value
            end
          end
        end
      end

      def eof_in_tag
        tokenizer_error("eof-in-tag", @s.pos)
        @pending_pos = @token_pos
        nil
      end

      def finish_tag(name, attrs, self_closing, start)
        return start_tag_token(name, attrs, self_closing) if start

        tokenizer_error("end-tag-with-trailing-solidus", @token_pos, read: @s.pos - 1) if self_closing
        tokenizer_error("end-tag-with-attributes", @token_pos, read: @s.pos - 1) if attrs
        end_tag_token(name)
      end

      # --- character references -------------------------------------------------------------------

      def reference_token
        str = character_reference(false)
        # an "&" that is not part of a reference stands for itself
        @from_reference = str.bytesize != @s.pos - @token_pos
        # this is found at the ";", after the letters have been emitted
        unknown = @errors.pop if @errors.last&.at(1) == "unknown-named-character-reference"
        text(str, @token_pos)
        @errors << unknown if unknown
        @from_reference = false
      end

      LONGEST_BARE_ENTITY = HTML5_ENTITIES.each_key.reject { |n| n.end_with?(";") }.map(&:length).max

      # The text that the reference at the scan pointer (an "&") stands for.
      def character_reference(attribute)
        s = @s
        start = s.pos
        s.pos += 1
        return numeric_reference(start) if s.skip(/#/)

        name = s.scan(/[0-9A-Za-z]+/) or return "&"
        if s.peek_byte == 59 && (found = HTML5_ENTITIES["#{name};"])
          s.pos += 1
          return found
        end

        length = [name.length, LONGEST_BARE_ENTITY].min
        while length > 1
          if (found = HTML5_ENTITIES[name[0, length]])
            after = start + 1 + length
            following = (length < name.length) ? name.getbyte(length) : s.peek_byte
            if attribute && (length < name.length || following == 61)
              s.pos = after
              return "&#{name[0, length]}"
            end
            s.pos = after
            tokenizer_error("missing-semicolon-after-character-reference", start, "&#{name[0, length]}", read: after)
            return found
          end
          length -= 1
        end
        if s.peek_byte == 59
          tokenizer_error("unknown-named-character-reference", start, "&#{name}", read: s.pos)
        end
        "&#{name}"
      end

      def numeric_reference(start)
        s = @s
        hex = s.skip(/[xX]/)
        digits = s.scan(hex ? /\h+/ : /[0-9]+/)
        if digits.nil?
          text = @source.byteslice(start, s.pos - start)
          tokenizer_error("absence-of-digits-in-numeric-character-reference", start, text, hex ? "hexadecimal " : "", read: s.pos)
          return text
        end
        code = (digits.length > 9 && digits.delete_prefix("0").length > 9) ? digits.sub(/\A0+/, "")[0, 9] : digits
        code = code.to_i(hex ? 16 : 10)
        unless s.skip(/;/)
          text = @source.byteslice(start, s.pos - start)
          tokenizer_error("missing-semicolon-after-character-reference", start, text, read: s.pos)
        end
        text = (@max_errors == 0) ? "" : @source.byteslice(start, s.pos - start)

        if code == 0
          tokenizer_error("null-character-reference", start, text, read: s.pos)
          REPLACEMENT
        elsif code > 0x10FFFF
          tokenizer_error("character-reference-outside-unicode-range", start, text, read: s.pos)
          REPLACEMENT
        elsif code.between?(0xD800, 0xDFFF)
          tokenizer_error("surrogate-character-reference", start, text, code, read: s.pos)
          REPLACEMENT
        else
          if code & 0xFFFE == 0xFFFE || code.between?(0xFDD0, 0xFDEF)
            tokenizer_error("noncharacter-character-reference", start, text, code, read: s.pos)
          elsif code == 13 || (code < 31 && code != 9 && code != 10 && code != 12) || code.between?(0x7F, 0x9F)
            tokenizer_error("control-character-reference", start, text, code, read: s.pos)
            code = CHAR_REF_REPLACEMENTS.fetch(code, code)
          end
          [code].pack("U")
        end
      end

      # --- raw text -------------------------------------------------------------------------------

      def replace_nulls(str, pos)
        return str unless str.include?("\0")

        if @max_errors != 0
          at = -1
          while (at = str.byteindex("\0", at + 1))
            tokenizer_error("unexpected-null-character", pos + at)
          end
        end
        str.gsub("\0", REPLACEMENT)
      end

      def raw_text(str, pos)
        text(replace_nulls(str, pos), pos) unless str.empty?
      end

      def raw_end_tag?
        return false if @raw_name.nil? || !@s.check(%r{</([a-zA-Z]+)[\t\n\f />]})

        @s[1].casecmp?(@raw_name)
      end

      def raw_end_tag
        @token_pos = @s.pos
        @state = :data
        tag(@s.scan(%r{</[a-zA-Z]+}), 2, false)
      end

      def rcdata
        s = @s
        if (str = s.scan(/[^<&]+/)) then raw_text(str, @token_pos)
        elsif s.eos? then eof
        elsif s.peek_byte == 38 then reference_token
        elsif raw_end_tag? then raw_end_tag
        else
          s.pos += 1
          text("<", @token_pos)
        end
      end

      def rawtext
        s = @s
        start = s.pos
        until s.eos?
          s.skip(/[^<]+/)
          break if s.eos? || raw_end_tag?

          s.pos += 1
        end
        raw_text(@source.byteslice(start, s.pos - start), start)
        s.eos? ? eof : raw_end_tag
      end

      def script_data
        s = @s
        start = s.pos
        escape = 0
        loop do
          if escape == 0
            unless s.skip_until(/(?=<)/)
              s.terminate
              break
            end
            break if raw_end_tag?

            if s.skip(/<!--/)
              escape = 1
              s.pos -= 2 # these dashes may also begin the "-->"
            else
              s.pos += 1
            end
          else
            unless s.skip_until(%r{(?=-->|</?script[\t\n\f />])}i)
              s.terminate
              tokenizer_error("eof-in-script-html-comment-like-text", s.pos)
              break
            end
            if s.skip(/-->/) then escape = 0
            elsif s.skip(/<s/i) then escape = 2
            elsif escape == 1
              break if raw_end_tag?

              s.pos += 1
            else
              escape = 1
              s.pos += 2
            end
          end
        end
        raw_text(@source.byteslice(start, s.pos - start), start)
        s.eos? ? eof : raw_end_tag
      end

      # --- comments, CDATA and doctypes -----------------------------------------------------------

      def declaration
        s = @s
        if s.skip(/--/) then comment_token
        elsif s.skip(/doctype/i) then doctype_token
        elsif s.match?(/\[CDATA\[/)
          if (@open.length == 1 && @context) ? @context_flags & FOREIGN != 0 : (@flags.last || 0) & FOREIGN != 0
            s.pos += 7
            cdata_section
          else
            tokenizer_error("cdata-in-html-content", @token_pos, read: s.pos + 7)
            bogus_comment
          end
        else
          tokenizer_error("incorrectly-opened-comment", s.pos)
          bogus_comment
        end
      end

      def bogus_comment
        pos = @s.pos
        content = @s.scan(/[^>]*/)
        @s.skip(/>/)
        comment(replace_nulls(content, pos))
      end

      def comment_token
        s = @s
        start = s.pos
        if s.match?(/-?>/)
          tokenizer_error("abrupt-closing-of-empty-comment", s.pos + s.matched_size - 1, (s.matched_size == 1) ? ">" : "->")
          s.pos += s.matched_size
          return comment(+"")
        end

        if s.skip_until(/--!?>/)
          content = @source.byteslice(start, s.pos - start - s.matched_size)
          bang = s.matched_size == 4
          last = s.pos - 1
        else
          content = s.rest
          s.terminate
        end
        if @max_errors != 0
          ending = bang ? "--!>" : "-->" if last
          comment_errors(content, start, ending || "")
        end
        if bang then tokenizer_error("incorrectly-closed-comment", last)
        elsif last.nil?
          tokenizer_error("eof-in-comment", s.pos)
          content = content.sub(/--?!?\z/) { |m| (m == "-!") ? m : "" }
        end
        content = content.gsub("\0", REPLACEMENT) if content.include?("\0")
        comment(content)
      end

      def comment_errors(content, start, ending)
        full = content + ending
        at = 0
        while (at = content.byteindex(/<!--|\0/, at))
          if content.getbyte(at) == 0
            tokenizer_error("unexpected-null-character", start + at)
            at += 1
          else
            tokenizer_error("nested-comment", start + at + 4) unless ["", ">"].include?(full.byteslice(at + 4, 1))
            at += 2
          end
        end
      end

      def cdata_section
        s = @s
        pos = s.pos
        if s.skip_until(/\]\]>/)
          str = @source.byteslice(pos, s.pos - pos - 3)
        else
          str = s.rest
          s.terminate
          tokenizer_error("eof-in-cdata", s.pos)
        end
        return if str.empty?

        @token_pos = pos
        str.split(/(\0)/).each do |piece|
          if piece == "\0" then null_character
          elsif !piece.empty? then cdata_text(piece)
          end
        end
      end

      def doctype_token
        s = @s
        name = public_id = system_id = nil
        quirks = false
        catch(:done) do
          unless s.skip(/[\t\n\f ]+/) || s.eos? || s.match?(/>/)
            tokenizer_error("missing-whitespace-before-doctype-name", s.pos)
          end
          if s.eos?
            quirks = doctype_eof
          elsif s.skip(/>/)
            tokenizer_error("missing-doctype-name", s.pos - 1)
            quirks = true
            throw(:done)
          end

          name = replace_nulls(s.scan(/[^\t\n\f >]+/), s.pos - (s.matched_size || 0)).downcase(:ascii)
          s.skip(/[\t\n\f ]+/)
          throw(:done) if s.skip(/>/)
          (quirks = doctype_eof) if s.eos?

          keyword = s.scan(/public|system/i)
          if keyword.nil?
            tokenizer_error("invalid-character-sequence-after-doctype-name", s.pos)
            quirks = true
            bogus_doctype
          end
          kind = keyword.downcase
          spaced = s.skip(/[\t\n\f ]+/)
          quote = s.peek_byte
          if quote == 34 || quote == 39
            tokenizer_error("missing-whitespace-after-doctype-#{kind}-keyword", s.pos) unless spaced
          elsif quote == 62
            tokenizer_error("missing-doctype-#{kind}-identifier", s.pos)
            s.pos += 1
            quirks = true
            throw(:done)
          elsif quote.nil? then quirks = doctype_eof
          else
            tokenizer_error("missing-quote-before-doctype-#{kind}-identifier", s.pos)
            quirks = true
            bogus_doctype
          end

          if kind == "public"
            public_id = doctype_identifier(quote, "public") { |id|
              public_id = id
              quirks = true
            }
            spaced = s.skip(/[\t\n\f ]+/)
            throw(:done) if s.skip(/>/)
            quote = s.peek_byte
            if quote.nil? then quirks = doctype_eof
            elsif quote == 34 || quote == 39
              unless spaced
                tokenizer_error("missing-whitespace-between-doctype-public-and-system-identifiers", s.pos)
              end
            else
              tokenizer_error("missing-quote-before-doctype-system-identifier", s.pos)
              quirks = true
              bogus_doctype
            end
          end
          system_id = doctype_identifier(quote, "system") { |id|
            system_id = id
            quirks = true
          }
          s.skip(/[\t\n\f ]+/)
          throw(:done) if s.skip(/>/)
          (quirks = doctype_eof) if s.eos?

          tokenizer_error("unexpected-character-after-doctype-system-identifier", s.pos)
          bogus_doctype
        end
        quirks = true if @doctype_eof
        doctype(name || "", public_id, system_id, quirks)
      end

      def doctype_eof
        tokenizer_error("eof-in-doctype", @s.pos)
        @doctype_eof = true
        throw(:done)
      end

      def bogus_doctype
        pos = @s.pos
        replace_nulls(@s.scan(/[^>]*/), pos)
        @s.skip(/>/)
        throw(:done)
      end

      def doctype_identifier(quote, kind)
        s = @s
        s.pos += 1
        pos = s.pos
        id = replace_nulls(s.scan((quote == 34) ? /[^">]*/ : /[^'>]*/), pos)
        case s.peek_byte
        when quote then s.pos += 1
        when 62
          yield id
          tokenizer_error("abrupt-doctype-#{kind}-identifier", s.pos, (quote == 34) ? 'quotation mark (")' : "apostrophe (')")
          s.pos += 1
          throw(:done)
        else
          yield id
          doctype_eof
        end
        id
      end

      # --- nodes ----------------------------------------------------------------------------------

      # +attrs+ is a flat list of names and values. +kind+ is nil, :svg or :math.
      def create_element(name, attrs, pos, kind = nil)
        node = XML::Element.allocate
        node._setup_named(T_ELEMENT, @doc, name)
        line = line_at(pos)
        node._line = line if line < 65_535
        node._ns = kind if kind
        add_attributes(node, attrs) if attrs
        node
      end

      def add_attributes(node, attrs)
        list = node._attrs || (node._attrs = [])
        prev = list.last
        i = 0
        while (name = attrs[i])
          attr = XML::Attr.allocate
          prefix = nil
          name, prefix = name if name.is_a?(Array)
          attr._setup_attr(@doc, name, attrs[i + 1], prefix)
          attr._parent = node
          if prev
            prev._next = attr
            attr._prev = prev
          end
          list << (prev = attr)
          i += 2
        end
      end

      def push(node, name, flags)
        @open << node
        @names << name
        @flags << flags
      end

      # Take the current node off the stack of open elements; returns its (HTML) name.
      def pop
        flush_text if @text
        @open.pop
        @flags.pop
        @names.pop
      end

      def pop_until(name)
        nil until pop == name
      end

      def remove_open(index)
        @open.delete_at(index)
        @names.delete_at(index)
        @flags.delete_at(index)
      end

      def open_index(node)
        i = @open.length - 1
        i -= 1 while i >= 0 && !@open[i].equal?(node)
        i if i >= 0
      end

      # Insert an HTML element for a start tag, and make it the current node.
      def insert(name, attrs = nil)
        flush_text if @text
        node = create_element(name, attrs, @token_pos)
        place(node)
        push(node, name, FLAGS[name])
        node
      end

      def insert_void(name, attrs)
        insert(name, attrs)
        pop
        @acknowledged = true
      end

      # The "appropriate place for inserting a node".
      def place(node, target = @open.last || @root, flags = @flags.last || 0)
        if @foster && flags & FOSTER != 0
          target, before = foster_location
          target._insert_before(node, before)
        else
          target._append(node)
        end
      end

      def foster_location
        @moved = true
        template = @names.rindex("template")
        table = @names.rindex("table")
        return [@open[template], nil] if template && (table.nil? || template > table)
        return [@open[0], nil] if table.nil?

        parent = @open[table]._parent
        parent ? [parent, @open[table]] : [@open[table - 1], nil]
      end

      def append_text(str, type, pos = @token_pos)
        if @text then @text << str
        else
          @text = +str
          @text_line = line_at(pos)
          @text_type = :space
        end
        @text_type = type unless type == :space
      end

      def flush_text
        str = @text
        @text = nil
        type = @text_type
        @text_type = :space
        target = @open.last or return
        before = nil
        target, before = foster_location if @foster && @flags.last & FOSTER != 0
        prev = before ? before._prev : target._last
        if type != :cdata && prev && prev._type == T_TEXT
          prev._content << str
          return
        end
        node = if type == :cdata
          XML::CDATA.allocate.tap { |n| n._setup_text(T_CDATA, @doc, str) }
        else
          text = XML::Text.allocate
          text._setup_text(T_TEXT, @doc, str)
          text
        end
        node._line = @text_line if @text_line < 65_535
        before ? target._insert_before(node, before) : target._append(node)
      end

      def comment_in(parent, content)
        flush_text if @text
        node = XML::Comment.allocate
        node._setup_text(T_COMMENT, @doc, +content)
        line = line_at(@token_pos)
        node._line = line if line < 65_535
        parent._append(node)
      end

      # --- scopes ---------------------------------------------------------------------------------

      def in_scope?(name, stop = SCOPE)
        i = @names.length - 1
        while i >= 0
          return true if @names[i] == name
          return false if @flags[i] & stop != 0

          i -= 1
        end
        false
      end

      def heading_in_scope?
        i = @flags.length - 1
        while i >= 0
          return true if @flags[i] & HEADING != 0
          return false if @flags[i] & SCOPE != 0

          i -= 1
        end
        false
      end

      def select_in_scope?
        i = @names.length - 1
        i -= 1 while i >= 0 && @flags[i] & SELECT_SCOPE != 0
        i >= 0 && @names[i] == "select"
      end

      def imply_end_tags(except = nil)
        pop while @flags.last & IMPLIED_END != 0 && @names.last != except
      end

      # Close everything up to and including +name+, which is known to be in scope.
      def close(name, type, token)
        imply_end_tags(name)
        parse_error(type, token) if @names.last != name
        pop_until(name)
      end

      def close_p(token)
        close("p", :start, token) if in_scope?("p", SCOPE | BUTTON_SCOPE)
      end

      def unclosed_elements?
        @flags.any? { |f| f & CLOSABLE == 0 }
      end

      def clear_to(*names)
        pop until names.include?(@names.last)
      end

      # --- active formatting elements -------------------------------------------------------------

      def add_formatting(node)
        same = 0
        i = @formatting.length - 1
        while i >= 0
          other = @formatting[i]
          break if other == :marker

          if other._name == node._name && same_attributes?(other, node)
            same += 1
            earliest = i
          end
          i -= 1
        end
        @formatting.delete_at(earliest) if same >= 3
        @formatting << node
      end

      def same_attributes?(a, b)
        x = a._attrs
        y = b._attrs
        return (x.nil? || x.empty?) && (y.nil? || y.empty?) if x.nil? || y.nil?

        x.length == y.length && x.all? { |attr| y.any? { |o| o._name == attr._name && o._value == attr._value } }
      end

      def clear_formatting
        nil until [:marker, nil].include?(@formatting.pop)
      end

      def reconstruct_formatting
        last = @formatting.last
        return if last.nil? || last == :marker || open_index(last)

        flush_text if @text
        i = @formatting.length - 1
        i -= 1 while i > 0 && @formatting[i - 1] != :marker && open_index(@formatting[i - 1]).nil?
        while i < @formatting.length
          node = clone(@formatting[i])
          place(node)
          push(node, node._name, FLAGS[node._name])
          @formatting[i] = node
          i += 1
        end
      end

      def clone(node)
        copy = XML::Element.allocate
        copy._setup_named(T_ELEMENT, @doc, node._name)
        copy._line = node._line
        @cloned += CLONED_NODE
        if node._attrs
          add_attributes(copy, node._attrs.flat_map do |a|
            @cloned += CLONED_ATTRIBUTE + a._name.bytesize + a._value.bytesize + 2
            [a._name, a._value.dup]
          end)
        end
        copy
      end

      def adoption_agency(name, type)
        if @names.last == name && @formatting.none? { |n| n.equal?(@open.last) }
          pop
          return
        end

        flush_text if @text
        8.times do
          i = @formatting.length - 1
          i -= 1 while i >= 0 && @formatting[i] != :marker && @formatting[i]._name != name
          return other_end_tag(name, type) if i < 0 || @formatting[i] == :marker

          formatting = @formatting[i]
          index = open_index(formatting)
          if index.nil?
            parse_error(type, name)
            @formatting.delete_at(i)
            return
          end
          unless in_scope?(name)
            parse_error(type, name)
            return
          end
          parse_error(type, name) unless formatting.equal?(@open.last)

          at = index
          at += 1 while at < @open.length && @flags[at] & SPECIAL == 0
          if at == @open.length
            pop while @open.length > index
            @formatting.delete_at(i)
            return
          end

          adopt(formatting, index, at, i)
        end
      end

      def adopt(formatting, index, block_index, bookmark)
        @moved = true
        block = @open[block_index]
        bookmark += 1
        last = block
        node_index = block_index
        count = 0
        loop do
          count += 1
          node_index -= 1
          node = @open[node_index]
          break if node.equal?(formatting)

          active = @formatting.index { |n| n.equal?(node) }
          if active && count > 3
            # The standard also removes the node from the stack of open elements; gumbo-parser does not.
            @formatting.delete_at(active)
            bookmark -= 1 if active < bookmark
            next
          end
          if active.nil?
            remove_open(node_index)
            next
          end

          node = clone(node)
          @formatting[active] = node
          @open[node_index] = node
          bookmark = active + 1 if last.equal?(block)
          last._detach
          node._append(last)
          last = node
        end

        last._detach
        foster = @foster
        place(last, @open[index - 1], @flags[index - 1])
        @foster = foster

        copy = clone(formatting)
        move_children(block, copy)
        block._append(copy)

        position = @formatting.index { |n| n.equal?(formatting) }
        bookmark -= 1 if position < bookmark
        @formatting.delete_at(position)
        @formatting.insert(bookmark, copy)
        remove_open(index)
        at = open_index(block) + 1
        @open.insert(at, copy)
        @names.insert(at, copy._name)
        @flags.insert(at, FLAGS[copy._name])
      end

      def move_children(from, to)
        child = from._first
        to._first = child
        to._last = from._last
        while child
          child._parent = to
          child = child._next
        end
        from._first = from._last = nil
      end

      # --- insertion modes ------------------------------------------------------------------------

      def reset_insertion_mode
        @mode = appropriate_mode
      end

      def appropriate_mode
        i = @open.length - 1
        while i >= 0
          last = i == 0
          name = if last && @context
            @context[1].nil? ? @context[0] : nil
          else
            @names[i]
          end
          case name
          when "select"
            unless last
              i.downto(1) do |j|
                return :in_select if @names[j] == "template"
                return :in_select_in_table if @names[j] == "table"
              end
            end
            return :in_select
          when "td", "th" then return :in_cell unless last
          when "tr" then return :in_row
          when "tbody", "thead", "tfoot" then return :in_table_body
          when "caption" then return :in_caption
          when "colgroup" then return :in_column_group
          when "table" then return :in_table
          when "template" then return @template_modes.last
          when "head" then return :in_head unless last
          when "body" then return :in_body
          when "frameset" then return :in_frameset
          when "html" then return @head ? :after_head : :before_head
          end
          i -= 1
        end
        :in_body
      end

      # The namespace of the current node, or of the context element if only the root is open.
      def current_flags
        (@context && @open.length == 1) ? @context_flags : @flags.last || 0
      end

      # --- tokens: text ---------------------------------------------------------------------------

      SPACE_ONLY = /\A[\t\n\f\r ]*\z/
      private_constant :SPACE_ONLY

      def text(str, pos)
        if @ignore_newline
          @ignore_newline = false
          if str.getbyte(0) == 10
            str = str.byteslice(1..)
            pos += 1
            return if str.empty?
          end
        end

        flags = current_flags
        if flags & FOREIGN != 0 && flags & (MATHML_TEXT | HTML_POINT) == 0
          space = str.match?(SPACE_ONLY)
          append_text(str, space ? :space : :text, pos)
          @frameset_ok = false unless space
          return
        end

        until str.nil? || str.empty?
          case @mode
          when :in_body, :in_cell, :in_caption, :in_template then return body_text(str, pos)
          when :text, :in_select, :in_select_in_table
            append_text(str, :text, pos)
            return
          when :in_table, :in_table_body, :in_row
            if @flags.last & TABLE_TEXT != 0
              flush_text if @text
              @original_mode = @mode
              @mode = :in_table_text
              next
            end
            character_errors(str, pos)
            @foster = true
            body_text(str, pos)
            @foster = false
            return
          when :in_table_text
            append_text(str, str.match?(SPACE_ONLY) ? :space : :text, pos)
            @table_text << [str.dup, pos, @from_reference]
            return
          else
            piece = str[/\A[\t\n\f\r ]+/]
            space = !piece.nil?
            piece ||= str[/\A[^\t\n\f\r ]+/]
            next if structural_text(piece, space, pos)

            str = str.byteslice(piece.bytesize..)
            pos += piece.bytesize
          end
        end
      end

      def body_text(str, pos)
        reconstruct_formatting
        if str.match?(SPACE_ONLY)
          append_text(str, :space, pos)
        else
          append_text(str, :text, pos)
          @frameset_ok = false
        end
        nil
      end

      # Text outside the body. Returns true if the mode has changed and the text must be looked at again.
      def structural_text(piece, space, pos)
        case @mode
        when :initial, :before_html, :before_head
          return false if space

          @token_pos = pos
          parse_error(:char) if @mode == :initial
          leave_mode
        when :in_head, :after_head
          return append_text(piece, :space, pos) && false if space

          @token_pos = pos
          leave_mode
        when :in_head_noscript
          return append_text(piece, :space, pos) && false if space

          @token_pos = pos
          parse_error(:char)
          leave_mode
        when :in_column_group
          return append_text(piece, :space, pos) && false if space

          return leave_mode if @names.last == "colgroup"

          character_errors(piece, pos)
          false
        when :in_frameset, :after_frameset
          if space then append_text(piece, :space, pos)
          else character_errors(piece, pos)
          end
          false
        when :after_after_frameset
          space ? body_text(piece, pos) : character_errors(piece, pos)
          false
        when :after_body, :after_after_body
          return body_text(piece, pos) || false if space

          @token_pos = pos
          parse_error(:char)
          leave_mode
        end
      end

      # The "anything else" entry of the early insertion modes: supply the element that was left out.
      def leave_mode
        case @mode
        when :initial
          @quirks_mode = QUIRKS
          @mode = :before_html
        when :before_html
          @html = insert("html")
          @mode = :before_head
        when :before_head
          @head = insert("head")
          @mode = :in_head
        when :in_head
          pop
          @mode = :after_head
        when :in_head_noscript
          pop
          @mode = :in_head
        when :after_head
          insert("body")
          @mode = :in_body
        when :in_column_group
          pop
          @mode = :in_table
        when :after_body, :after_after_body then @mode = :in_body
        end
        true
      end

      def leave_table_text
        if @text_type != :space
          if @max_errors != 0
            @table_text.each do |str, pos, reference|
              @from_reference = reference
              character_errors(str, pos)
            end
            @from_reference = false
          end
          @foster = true
          @frameset_ok = false
          pending = @text
          line = @text_line
          @text = nil
          reconstruct_formatting
          @text = pending
          @text_line = line
          @text_type = :text
        end
        flush_text if @text
        @table_text.clear
        @foster = false
        @mode = @original_mode
      end

      def cdata_text(str)
        @ignore_newline = false
        flags = current_flags
        if flags & FOREIGN != 0
        else
          reconstruct_formatting
        end
        append_text(str, :cdata, @token_pos)
        @frameset_ok = false
      end

      def null_character
        @ignore_newline = false
        flags = current_flags
        if flags & FOREIGN != 0 && flags & (MATHML_TEXT | HTML_POINT) == 0
          parse_error(:null)
          append_text(REPLACEMENT, :space)
          return
        end

        loop do
          case @mode
          when :in_table, :in_table_body, :in_row
            if @flags.last & TABLE_TEXT != 0
              flush_text if @text
              @original_mode = @mode
              @mode = :in_table_text
              next
            end
            parse_error(:null)
            return parse_error(:null)
          when :initial, :before_html, :before_head, :in_head, :in_head_noscript, :after_head, :after_body, :after_after_body
            parse_error(:null) unless [:before_html, :before_head, :in_head, :after_head].include?(@mode)
            leave_mode
          when :in_column_group
            return parse_error(:null) unless @names.last == "colgroup"

            leave_mode
          else return parse_error(:null)
          end
        end
      end

      # --- tokens: comments and doctypes ----------------------------------------------------------

      def comment(content)
        @ignore_newline = false
        leave_table_text if @mode == :in_table_text
        parent = case @mode
        when :initial, :before_html, :after_after_body, :after_after_frameset then @root
        when :after_body then @html
        else @open.last
        end
        parent = @open.last if current_flags & FOREIGN != 0
        comment_in(parent, content)
      end

      def doctype(name, public_id, system_id, force_quirks)
        @ignore_newline = false
        leave_table_text if @mode == :in_table_text
        return parse_error(:doctype) unless @mode == :initial

        @doc._create_int_subset(name, public_id.to_s.empty? ? nil : public_id, system_id.to_s.empty? ? nil : system_id)
        @quirks_mode = force_quirks ? QUIRKS : self.class.quirks_mode(name, public_id, system_id)
        @mode = :before_html
        parse_error(:doctype) if name != "html" || public_id || (system_id && system_id != "about:legacy-compat")
      end

      # --- tokens: end of file --------------------------------------------------------------------

      def eof
        @ignore_newline = false
        @token_pos = @pending_pos || @s.pos
        loop do
          case @mode
          when :initial, :in_head_noscript
            parse_error(:eof)
            leave_mode
          when :before_html, :before_head, :in_head, :after_head then leave_mode
          when :text
            parse_error(:eof)
            pop
            @mode = @original_mode
          when :in_table_text then leave_table_text
          when :after_body, :after_after_body, :after_frameset, :after_after_frameset then break
          when :in_frameset
            parse_error(:eof) if @names.last != "html"
            break
          else
            if @template_modes.empty?
              parse_error(:eof) if unclosed_elements?
              break
            end
            break unless @names.include?("template")

            parse_error(:eof)
            pop_until("template")
            clear_formatting
            @template_modes.pop
            reset_insertion_mode
          end
        end
        flush_text if @text
        @done = true
      end

      # --- tokens: start tags ---------------------------------------------------------------------

      def start_tag_token(name, attrs, self_closing)
        @ignore_newline = false
        @raw_name = name
        @acknowledged = false
        dispatch_start_tag(name, attrs, self_closing)
        if self_closing && !@acknowledged
          tokenizer_error("non-void-html-element-start-tag-with-trailing-solidus", @token_pos, read: @s.pos)
        end
      end

      def dispatch_start_tag(name, attrs, self_closing)
        flags = current_flags
        if flags & FOREIGN == 0 || flags & HTML_POINT != 0 ||
            (flags & MATHML_TEXT != 0 && name != "mglyph" && name != "malignmark") ||
            (flags & ANNOTATION != 0 && name == "svg")
          start_tag(name, attrs, self_closing)
        else
          foreign_start_tag(name, attrs, self_closing)
        end
      end

      def foreign_start_tag(name, attrs, self_closing)
        if BREAKOUT.key?(name) ||
            (name == "font" && ["color", "face", "size"].any? { |n| attribute(attrs, n) })
          parse_error(:start, name)
          leave_foreign_content
          return start_tag(name, attrs, self_closing)
        end

        kind = (@context && @open.length == 1) ? @context[1] : @open.last._ns
        name = SVG_TAGS.fetch(name, name) if kind == SVG
        insert_foreign(name, attrs, kind, self_closing)
      end

      def leave_foreign_content
        pop until @flags.last & FOREIGN == 0 || @flags.last & (MATHML_TEXT | HTML_POINT) != 0
      end

      def insert_foreign(name, attrs, kind, self_closing)
        flush_text if @text
        @foreign_seen = true
        token_name = name
        flags = ((kind == SVG) ? SVG_FLAGS : MATHML_FLAGS)[name]
        if attrs
          if flags & ANNOTATION != 0 &&
              ["text/html", "application/xhtml+xml"].include?(attribute(attrs, "encoding")&.downcase(:ascii))
            flags |= HTML_POINT
          end
          (0...attrs.length).step(2) do |j|
            attr = attrs[j]
            if kind == SVG then attr = SVG_ATTRIBUTES.fetch(attr, attr)
            elsif attr == "definitionurl" then attr = "definitionURL"
            end
            attrs[j] = FOREIGN_ATTRIBUTES.fetch(attr, attr)
          end
        end
        node = create_element(name, attrs, @token_pos, kind)
        place(node)
        push(node, nil, flags)
        if self_closing
          pop
          @acknowledged = true
        end
        token_name
      end

      def raw_text_element(name, attrs, state)
        insert(name, attrs)
        @state = state
        @original_mode = @mode
        @mode = :text
      end

      def hidden?(attrs)
        attribute(attrs, "type")&.casecmp?("hidden")
      end

      def attribute(attrs, name)
        i = 0
        while attrs && (known = attrs[i])
          return attrs[i + 1] if known == name

          i += 2
        end
      end

      # Process a start tag according to the rules for HTML content. A token that is processed again,
      # in another mode, is dispatched anew.
      def start_tag(name, attrs, self_closing)
        again = false
        loop do
          return dispatch_start_tag(name, attrs, self_closing) if again && current_flags & FOREIGN != 0

          again = true
          case @mode
          when :in_body then return body_start_tag(name, attrs, self_closing)
          when :initial
            parse_error(:start, name)
            leave_mode
          when :before_html
            if name == "html"
              @html = insert(name, attrs)
              @mode = :before_head
              return
            end
            leave_mode
          when :before_head
            return body_start_tag(name, attrs, self_closing) if name == "html"

            if name == "head"
              @head = insert(name, attrs)
              @mode = :in_head
              return
            end
            leave_mode
          when :in_head
            return unless head_start_tag(name, attrs, self_closing)
          when :in_head_noscript
            case name
            when "html" then return body_start_tag(name, attrs, self_closing)
            when "basefont", "bgsound", "link", "meta", "noframes", "style"
              head_start_tag(name, attrs, self_closing)
              return
            when "head", "noscript" then return parse_error(:start, name)
            end
            parse_error(:start, name)
            leave_mode
          when :after_head
            case name
            when "html" then return body_start_tag(name, attrs, self_closing)
            when "body"
              insert(name, attrs)
              @frameset_ok = false
              @mode = :in_body
              return
            when "frameset"
              insert(name, attrs)
              @mode = :in_frameset
              return
            when "base", "basefont", "bgsound", "link", "meta", "noframes", "script", "style", "template", "title"
              parse_error(:start, name)
              flush_text if @text
              push(@head, "head", FLAGS["head"])
              head_start_tag(name, attrs, self_closing)
              remove_open(open_index(@head))
              return
            when "head" then return parse_error(:start, name)
            end
            leave_mode
          when :text then raise "start tag in raw text"
          when :in_table_text then leave_table_text
          when :in_table
            return unless table_start_tag(name, attrs, self_closing)
          when :in_table_body
            case name
            when "tr"
              clear_to("tbody", "tfoot", "thead", "template", "html")
              insert(name, attrs)
              @mode = :in_row
              return
            when "td", "th"
              parse_error(:start, name)
              clear_to("tbody", "tfoot", "thead", "template", "html")
              insert("tr")
              @mode = :in_row
            when "caption", "col", "colgroup", "tbody", "tfoot", "thead"
              return parse_error(:start, name) unless table_body_in_scope?

              leave_table_body
            else
              return unless table_start_tag(name, attrs, self_closing)
            end
          when :in_row
            case name
            when "td", "th"
              clear_to("tr", "template", "html")
              insert(name, attrs)
              @mode = :in_cell
              @formatting << :marker
              return
            when "caption", "col", "colgroup", "tbody", "tfoot", "thead", "tr"
              return parse_error(:start, name) unless in_scope?("tr", TABLE_SCOPE)

              leave_row
            else
              return unless table_start_tag(name, attrs, self_closing)
            end
          when :in_cell
            case name
            when "caption", "col", "colgroup", "tbody", "td", "tfoot", "th", "thead", "tr"
              cell = if in_scope?("td", TABLE_SCOPE) then "td"
              elsif in_scope?("th", TABLE_SCOPE) then "th"
              else return parse_error(:start, name)
              end
              close_cell(cell, :start, name)
            else return body_start_tag(name, attrs, self_closing)
            end
          when :in_caption
            case name
            when "caption", "col", "colgroup", "tbody", "td", "tfoot", "th", "thead", "tr"
              return unless close_caption(:start, name)
            else return body_start_tag(name, attrs, self_closing)
            end
          when :in_column_group
            case name
            when "html" then return body_start_tag(name, attrs, self_closing)
            when "col" then return insert_void(name, attrs)
            when "template"
              head_start_tag(name, attrs, self_closing)
              return
            end
            return parse_error(:start, name) if @names.last != "colgroup"

            leave_mode
          when :in_select, :in_select_in_table
            return unless select_start_tag(name, attrs, self_closing)
          when :in_template
            case name
            when "base", "basefont", "bgsound", "link", "meta", "noframes", "script", "style", "template", "title"
              head_start_tag(name, attrs, self_closing)
              return
            when "caption", "colgroup", "tbody", "tfoot", "thead" then @mode = :in_table
            when "col" then @mode = :in_column_group
            when "tr" then @mode = :in_table_body
            when "td", "th" then @mode = :in_row
            else @mode = :in_body
            end
            @template_modes[-1] = @mode
          when :after_body, :after_after_body
            return body_start_tag(name, attrs, self_closing) if name == "html"

            parse_error(:start, name)
            leave_mode
          when :in_frameset
            case name
            when "html" then body_start_tag(name, attrs, self_closing)
            when "frameset" then insert(name, attrs)
            when "frame" then insert_void(name, attrs)
            when "noframes" then head_start_tag(name, attrs, self_closing)
            else parse_error(:start, name)
            end
            return
          else # after frameset, after after frameset
            case name
            when "html" then body_start_tag(name, attrs, self_closing)
            when "noframes" then head_start_tag(name, attrs, self_closing)
            else parse_error(:start, name)
            end
            return
          end
        end
      end

      # The next three return true if the token has to be reprocessed in the new mode.

      def head_start_tag(name, attrs, self_closing)
        case name
        when "html" then body_start_tag(name, attrs, self_closing)
        when "base", "basefont", "bgsound", "link", "meta" then insert_void(name, attrs)
        when "title" then raw_text_element(name, attrs, :rcdata)
        when "noframes", "style" then raw_text_element(name, attrs, :rawtext)
        when "noscript"
          return raw_text_element(name, attrs, :rawtext) && false if @scripting

          insert(name, attrs)
          @mode = :in_head_noscript
        when "script" then raw_text_element(name, attrs, :script)
        when "template"
          insert(name, attrs)
          @formatting << :marker
          @frameset_ok = false
          @mode = :in_template
          @template_modes << :in_template
        when "head" then parse_error(:start, name)
        else return leave_mode
        end
        false
      end

      def table_start_tag(name, attrs, self_closing)
        case name
        when "caption"
          clear_to("table", "template", "html")
          @formatting << :marker
          insert(name, attrs)
          @mode = :in_caption
        when "colgroup"
          clear_to("table", "template", "html")
          insert(name, attrs)
          @mode = :in_column_group
        when "col"
          clear_to("table", "template", "html")
          insert("colgroup")
          @mode = :in_column_group
          return true
        when "tbody", "tfoot", "thead"
          clear_to("table", "template", "html")
          insert(name, attrs)
          @mode = :in_table_body
        when "td", "th", "tr"
          clear_to("table", "template", "html")
          insert("tbody")
          @mode = :in_table_body
          return true
        when "table"
          parse_error(:start, name)
          return close_table
        when "style", "script", "template" then head_start_tag(name, attrs, self_closing)
        when "form"
          parse_error(:start, name)
          return false if @form || @names.include?("template")

          @form = insert(name, attrs)
          pop
        else
          parse_error(:start, name)
          return insert_void(name, attrs) && false if name == "input" && hidden?(attrs)

          @foster = true
          body_start_tag(name, attrs, self_closing)
          @foster = false
        end
        false
      end

      def select_start_tag(name, attrs, self_closing)
        if @mode == :in_select_in_table
          case name
          when "caption", "table", "tbody", "tfoot", "thead", "tr", "td", "th"
            parse_error(:start, name)
            close_select
            return true
          end
        end

        case name
        when "html" then body_start_tag(name, attrs, self_closing)
        when "option"
          pop if @names.last == "option"
          insert(name, attrs)
        when "optgroup"
          pop if @names.last == "option"
          pop if @names.last == "optgroup"
          insert(name, attrs)
        when "hr"
          pop if @names.last == "option"
          pop if @names.last == "optgroup"
          insert_void(name, attrs)
        when "select"
          parse_error(:start, name)
          close_select if select_in_scope?
        when "input", "keygen", "textarea"
          parse_error(:start, name)
          return false unless select_in_scope?

          close_select
          return true
        when "script", "template" then head_start_tag(name, attrs, self_closing)
        else parse_error(:start, name)
        end
        false
      end

      def body_start_tag(name, attrs, self_closing)
        case name
        when "address", "article", "aside", "blockquote", "center", "details", "dialog", "dir", "div", "dl", "fieldset",
            "figcaption", "figure", "footer", "header", "hgroup", "main", "menu", "nav", "ol", "p", "section", "summary",
            "ul", "search"
          close_p(name)
          insert(name, attrs)
        when "a"
          i = @formatting.length - 1
          i -= 1 while i >= 0 && @formatting[i] != :marker && @formatting[i]._name != "a"
          if i >= 0 && @formatting[i] != :marker
            anchor = @formatting[i]
            parse_error(:start, name)
            adoption_agency("a", :start)
            @formatting.delete_if { |n| n.equal?(anchor) }
            (index = open_index(anchor)) && remove_open(index)
          end
          reconstruct_formatting
          add_formatting(insert(name, attrs))
        when "b", "big", "code", "em", "font", "i", "s", "small", "strike", "strong", "tt", "u"
          reconstruct_formatting
          add_formatting(insert(name, attrs))
        when "li"
          close_list_item(name, "li", nil)
          close_p(name)
          insert(name, attrs)
        when "dd", "dt"
          close_list_item(name, "dd", "dt")
          close_p(name)
          insert(name, attrs)
        when "area", "br", "embed", "img", "keygen", "wbr"
          reconstruct_formatting
          insert_void(name, attrs)
          @frameset_ok = false
        when "h1", "h2", "h3", "h4", "h5", "h6"
          close_p(name)
          if @flags.last & HEADING != 0
            parse_error(:start, name)
            pop
          end
          insert(name, attrs)
        when "base", "basefont", "bgsound", "link", "meta", "noframes", "script", "style", "template", "title"
          head_start_tag(name, attrs, self_closing)
        when "input"
          reconstruct_formatting
          insert_void(name, attrs)
          @frameset_ok = false unless hidden?(attrs)
        when "table"
          close_p(name) if @quirks_mode != QUIRKS
          insert(name, attrs)
          @frameset_ok = false
          @mode = :in_table
        when "hr"
          close_p(name)
          insert_void(name, attrs)
          @frameset_ok = false
        when "button"
          if in_scope?("button")
            parse_error(:start, name)
            imply_end_tags
            pop_until("button")
          end
          reconstruct_formatting
          insert(name, attrs)
          @frameset_ok = false
        when "form"
          template = @names.include?("template")
          return parse_error(:start, name) if @form && !template

          close_p(name)
          form = insert(name, attrs)
          @form = form unless template
        when "select"
          reconstruct_formatting
          insert(name, attrs)
          @frameset_ok = false
          @mode = case @mode
          when :in_table, :in_caption, :in_table_body, :in_row, :in_cell then :in_select_in_table
          else :in_select
          end
        when "optgroup", "option"
          pop if @names.last == "option"
          reconstruct_formatting
          insert(name, attrs)
        when "textarea"
          raw_text_element(name, attrs, :rcdata)
          @ignore_newline = true
          @frameset_ok = false
        when "pre", "listing"
          close_p(name)
          insert(name, attrs)
          @ignore_newline = true
          @frameset_ok = false
        when "svg"
          reconstruct_formatting
          insert_foreign(name, attrs, SVG, self_closing)
        when "math"
          reconstruct_formatting
          insert_foreign(name, attrs, MATHML, self_closing)
        when "nobr"
          reconstruct_formatting
          if in_scope?("nobr")
            parse_error(:start, name)
            adoption_agency("nobr", :start)
            reconstruct_formatting
          end
          add_formatting(insert(name, attrs))
        when "applet", "marquee", "object"
          reconstruct_formatting
          insert(name, attrs)
          @formatting << :marker
          @frameset_ok = false
        when "param", "source", "track" then insert_void(name, attrs)
        when "image"
          parse_error(:start, name)
          body_start_tag("img", attrs, self_closing)
        when "iframe"
          @frameset_ok = false
          raw_text_element(name, attrs, :rawtext)
        when "xmp"
          close_p(name)
          reconstruct_formatting
          @frameset_ok = false
          raw_text_element(name, attrs, :rawtext)
        when "plaintext"
          close_p(name)
          insert(name, attrs)
          @state = :plaintext
        when "rb", "rtc"
          if in_scope?("ruby")
            imply_end_tags
            parse_error(:start, name) if @names.last != "ruby"
          end
          insert(name, attrs)
        when "rp", "rt"
          if in_scope?("ruby")
            imply_end_tags("rtc")
            parse_error(:start, name) if @names.last != "ruby" && @names.last != "rtc"
          end
          insert(name, attrs)
        when "html"
          parse_error(:start, name)
          merge_attributes(@html, attrs) unless @names.include?("template")
        when "body"
          parse_error(:start, name)
          return if @names[1] != "body" || @names.include?("template")

          @frameset_ok = false
          merge_attributes(@open[1], attrs)
        when "frameset"
          parse_error(:start, name)
          return if @names[1] != "body" || !@frameset_ok

          body = @open[1]
          pop while @open.length > 1
          clear_formatting
          body._detach
          insert(name, attrs)
          @mode = :in_frameset
        when "caption", "col", "colgroup", "frame", "head", "tbody", "td", "tfoot", "th", "thead", "tr"
          parse_error(:start, name)
        else
          return raw_text_element(name, attrs, :rawtext) if name == "noembed" || (name == "noscript" && @scripting)

          reconstruct_formatting
          insert(name, attrs)
        end
        nil
      end

      def merge_attributes(node, attrs)
        return if attrs.nil?

        known = (node._attrs || []).map(&:_name)
        missing = attrs.each_slice(2).reject { |pair| known.include?(pair[0]) }.flatten(1)
        add_attributes(node, missing) unless missing.empty?
      end

      def close_list_item(token, name, other)
        @frameset_ok = false
        i = @names.length - 1
        while i >= 0
          item = @names[i]
          return close(item, :start, token) if item && (item == name || item == other)
          return if @flags[i] & LIST_STOP != 0

          i -= 1
        end
      end

      # --- tokens: end tags -----------------------------------------------------------------------

      def end_tag_token(name)
        @ignore_newline = false
        if current_flags & FOREIGN == 0 then end_tag(name)
        else foreign_end_tag(name)
        end
      end

      def foreign_end_tag(name)
        if name == "br" || name == "p"
          parse_error(:end, name)
          leave_foreign_content
          return end_tag(name)
        end

        i = @open.length - 1
        parse_error(:end, name) unless @open[i]._name.casecmp?(name)
        while i > 0
          if @open[i]._name.casecmp?(name)
            pop while @open.length > i
            return
          end
          i -= 1
          break if @flags[i] & FOREIGN == 0
        end
        end_tag(name) unless i == 0
      end

      def end_tag(name)
        again = false
        loop do
          return foreign_end_tag(name) if again && current_flags & FOREIGN != 0

          again = true
          case @mode
          when :in_body then return body_end_tag(name)
          when :text
            pop
            @mode = @original_mode
            return
          when :initial
            parse_error(:end, name)
            leave_mode
          when :before_html, :before_head
            return parse_error(:end, name) unless ["head", "body", "html", "br"].include?(name)

            leave_mode
          when :in_head
            case name
            when "head"
              pop
              @mode = :after_head
              return
            when "template" then return close_template
            when "body", "html", "br" then leave_mode
            else return parse_error(:end, name)
            end
          when :in_head_noscript
            return leave_mode if name == "noscript"

            parse_error(:end, name)
            return if name != "br"

            leave_mode
          when :after_head
            case name
            when "template" then return close_template
            when "body", "html", "br" then leave_mode
            else return parse_error(:end, name)
            end
          when :in_table_text then leave_table_text
          when :in_table then return table_end_tag(name)
          when :in_table_body
            case name
            when "tbody", "tfoot", "thead"
              return parse_error(:end, name) unless in_scope?(name, TABLE_SCOPE)

              return leave_table_body
            when "table"
              return parse_error(:end, name) unless table_body_in_scope?

              leave_table_body
            when "body", "caption", "col", "colgroup", "html", "td", "th", "tr" then return parse_error(:end, name)
            else return table_end_tag(name)
            end
          when :in_row
            case name
            when "tr"
              return parse_error(:end, name) unless in_scope?("tr", TABLE_SCOPE)

              return leave_row
            when "table"
              return parse_error(:end, name) unless in_scope?("tr", TABLE_SCOPE)

              leave_row
            when "tbody", "tfoot", "thead"
              return parse_error(:end, name) unless in_scope?(name, TABLE_SCOPE)
              return unless in_scope?("tr", TABLE_SCOPE)

              leave_row
            when "body", "caption", "col", "colgroup", "html", "td", "th" then return parse_error(:end, name)
            else return table_end_tag(name)
            end
          when :in_cell
            case name
            when "td", "th"
              return parse_error(:end, name) unless in_scope?(name, TABLE_SCOPE)

              return close_cell(name, :end, name)
            when "body", "caption", "col", "colgroup", "html" then return parse_error(:end, name)
            when "table", "tbody", "tfoot", "thead", "tr"
              return parse_error(:end, name) unless in_scope?(name, TABLE_SCOPE)

              close_cell(in_scope?("td", TABLE_SCOPE) ? "td" : "th", :end, name)
            else return body_end_tag(name)
            end
          when :in_caption
            case name
            when "caption"
              close_caption(:end, name)
              return
            when "table"
              return unless close_caption(:end, name)
            when "body", "col", "colgroup", "html", "tbody", "td", "tfoot", "th", "thead", "tr"
              return parse_error(:end, name)
            else return body_end_tag(name)
            end
          when :in_column_group
            case name
            when "colgroup"
              return parse_error(:end, name) if @names.last != "colgroup"

              return leave_mode
            when "col" then return parse_error(:end, name)
            when "template" then return close_template
            end
            return parse_error(:end, name) if @names.last != "colgroup"

            leave_mode
          when :in_select, :in_select_in_table
            return unless select_end_tag(name)
          when :in_template then return (name == "template") ? close_template : parse_error(:end, name)
          when :after_body
            if name == "html"
              return parse_error(:end, name) if @context

              @mode = :after_after_body
              return
            end
            parse_error(:end, name)
            leave_mode
          when :after_after_body
            parse_error(:end, name)
            leave_mode
          when :in_frameset
            return parse_error(:end, name) if name != "frameset" || @names.last == "html"

            pop
            @mode = :after_frameset if !@context && @names.last != "frameset"
            return
          when :after_frameset
            return parse_error(:end, name) if name != "html"

            @mode = :after_after_frameset
            return
          else return parse_error(:end, name)
          end
        end
      end

      def close_template
        return parse_error(:end, "template") unless @names.include?("template")

        pop while @flags.last & THOROUGH_END != 0
        parse_error(:end, "template") if @names.last != "template"
        pop_until("template")
        clear_formatting
        @template_modes.pop
        reset_insertion_mode
      end

      def close_table
        return false unless in_scope?("table", TABLE_SCOPE)

        pop_until("table")
        reset_insertion_mode
        true
      end

      def table_end_tag(name)
        case name
        when "table" then parse_error(:end, name) unless close_table
        when "body", "caption", "col", "colgroup", "html", "tbody", "td", "tfoot", "th", "thead", "tr"
          parse_error(:end, name)
        when "template" then close_template
        else
          parse_error(:end, name)
          @foster = true
          body_end_tag(name)
          @foster = false
        end
      end

      def table_body_in_scope?
        ["tbody", "thead", "tfoot"].any? { |n| in_scope?(n, TABLE_SCOPE) }
      end

      def leave_table_body
        clear_to("tbody", "tfoot", "thead", "template", "html")
        pop
        @mode = :in_table
      end

      def leave_row
        clear_to("tr", "template", "html")
        pop
        @mode = :in_table_body
      end

      def close_cell(cell, type, token)
        imply_end_tags
        parse_error(type, token) if @names.last != cell
        pop_until(cell)
        clear_formatting
        @mode = :in_row
      end

      def close_caption(type, token)
        unless in_scope?("caption", TABLE_SCOPE)
          parse_error(type, token)
          return false
        end

        imply_end_tags
        parse_error(type, token) if @names.last != "caption"
        pop_until("caption")
        clear_formatting
        @mode = :in_table
        true
      end

      def close_select
        pop_until("select")
        reset_insertion_mode
      end

      def select_end_tag(name)
        if @mode == :in_select_in_table
          case name
          when "caption", "table", "tbody", "tfoot", "thead", "tr", "td", "th"
            parse_error(:end, name)
            return false unless in_scope?(name, TABLE_SCOPE)

            close_select
            return true
          end
        end

        case name
        when "optgroup"
          pop if @names.last == "option" && @names[-2] == "optgroup"
          (@names.last == "optgroup") ? pop : parse_error(:end, name)
        when "option" then (@names.last == "option") ? pop : parse_error(:end, name)
        when "select" then select_in_scope? ? close_select : parse_error(:end, name)
        when "template" then close_template
        else parse_error(:end, name)
        end
        false
      end

      def body_end_tag(name)
        case name
        when "address", "article", "aside", "blockquote", "button", "center", "details", "dialog", "dir", "div", "dl",
            "fieldset", "figcaption", "figure", "footer", "header", "hgroup", "listing", "main", "menu", "nav", "ol", "pre",
            "section", "summary", "ul", "search", "dd", "dt"
          in_scope?(name) ? close(name, :end, name) : parse_error(:end, name)
        when "a", "b", "big", "code", "em", "font", "i", "nobr", "s", "small", "strike", "strong", "tt", "u"
          adoption_agency(name, :end)
        when "p"
          unless in_scope?("p", SCOPE | BUTTON_SCOPE)
            parse_error(:end, name)
            insert("p")
          end
          close("p", :end, name)
        when "li" then in_scope?("li", SCOPE | LIST_SCOPE) ? close("li", :end, name) : parse_error(:end, name)
        when "h1", "h2", "h3", "h4", "h5", "h6"
          return parse_error(:end, name) unless heading_in_scope?

          imply_end_tags
          parse_error(:end, name) if @names.last != name
          pop while @flags.last & HEADING == 0
          pop
        when "body"
          return parse_error(:end, name) unless in_scope?("body")

          parse_error(:end, name) if unclosed_elements?
          @mode = :after_body
        when "html"
          return parse_error(:end, name) unless in_scope?("body")

          parse_error(:end, name) if unclosed_elements?
          @mode = :after_body
          (current_flags & FOREIGN == 0) ? end_tag(name) : foreign_end_tag(name)
        when "form" then close_form
        when "applet", "marquee", "object"
          return parse_error(:end, name) unless in_scope?(name)

          close(name, :end, name)
          clear_formatting
        when "br"
          parse_error(:end, name)
          reconstruct_formatting
          insert("br")
          pop
          @frameset_ok = false
        when "template" then close_template
        else other_end_tag(name, :end)
        end
      end

      def close_form
        if @names.include?("template")
          return parse_error(:end, "form") unless in_scope?("form")

          imply_end_tags
          parse_error(:end, "form") if @names.last != "form"
          return pop_until("form")
        end

        form = @form
        @form = nil
        index = open_index(form) if form
        i = @open.length - 1
        i -= 1 while index && i > index && @flags[i] & SCOPE == 0
        return parse_error(:end, "form") if index.nil? || i > index

        flush_text if @text
        imply_end_tags
        parse_error(:end, "form") unless @open.last.equal?(form)
        remove_open(index)
      end

      def other_end_tag(name, type)
        i = @names.length - 1
        while i >= 0
          if @names[i] == name
            imply_end_tags(name)
            parse_error(type, name) if i != @open.length - 1
            pop while @open.length > i
            return
          elsif @flags[i] & SPECIAL != 0
            parse_error(type, name)
            return
          end
          i -= 1
        end
      end

      # --- finishing ------------------------------------------------------------------------------

      # Elements in foreign namespaces were only marked during parsing, because where a namespace is
      # declared depends on where the elements ended up. Moving nodes can leave adjacent text nodes.
      def finish(roots)
        return unless @foreign_seen || @moved

        roots.each do |root|
          next if root.nil? || root._type != T_ELEMENT

          namespaces = {}
          resolve(root, root, namespaces)
          root._each_descendant { |node| resolve(node, root, namespaces) }
        end
      end

      def resolve(node, root, namespaces)
        case node._type
        when T_TEXT
          while (following = node._next) && following._type == T_TEXT
            node._content << following._content
            following._detach
          end
        when T_ELEMENT
          node._ns = namespace(node._ns.name, root, namespaces) if node._ns
          node._attrs&.each { |a| a._ns = namespace(a._ns, root, namespaces) if a._ns }
        end
      end

      def namespace(prefix, root, namespaces)
        namespaces[prefix] ||= (prefix == "xml") ? @doc._xml_ns : root._define_ns(prefix, NAMESPACE_URIS.fetch(prefix))
      end
    end
  end

  module HTML5
    class Document < HTML4::Document
    end
  end

  module Gumbo
    class << self
      # The native half of HTML5::Document.parse
      def parse(input, url, klass, max_attributes:, max_errors:, max_tree_depth:, parse_noscript_content_as_text: false)
        Pure.check_string(input)
        doc = klass.allocate
        doc._setup_document(Pure::T_HTML_DOCUMENT, nil)
        doc._standalone = true
        parser = Pure::HTML5Parser.new(
          input,
          doc,
          doc,
          max_attributes: Integer(max_attributes),
          max_errors: Integer(max_errors),
          max_tree_depth: Integer(max_tree_depth),
          parse_noscript_content_as_text: parse_noscript_content_as_text,
        )
        parser.document
        doc.send(:initialize)
        doc.instance_variable_set(:@url, url)
        doc.instance_variable_set(:@quirks_mode, parser.quirks_mode)
        errors = parser.errors(url)
        doc.instance_variable_set(:@errors, errors) unless errors.empty?
        doc
      end

      # The native half of HTML5::DocumentFragment#initialize
      def fragment(fragment, input, context, max_attributes:, max_errors:, max_tree_depth:, parse_noscript_content_as_text: false)
        name, namespace, encoding, form = fragment_context(context)
        doc = fragment.document
        quirks = quirks_mode(doc, context)
        Pure.check_string(input)
        depth = Integer(max_tree_depth)
        parser = Pure::HTML5Parser.new(
          input,
          doc,
          fragment,
          max_attributes: Integer(max_attributes),
          max_errors: Integer(max_errors),
          max_tree_depth: (depth < 0) ? depth : depth + 1,
          parse_noscript_content_as_text: parse_noscript_content_as_text,
        )
        parser.fragment(name, namespace, encoding: encoding, quirks_mode: quirks, form: form)
        doc._touch
        fragment.instance_variable_set(:@quirks_mode, parser.quirks_mode)
        errors = parser.errors("#fragment")
        fragment.instance_variable_set(:@errors, errors) unless errors.empty?
        nil
      end

      private

      NAMESPACES = { "svg" => :svg, "math" => :math, "html" => nil }.freeze
      private_constant :NAMESPACES

      # [name, namespace, encoding attribute, whether a form is an inclusive ancestor]
      def fragment_context(context)
        case context
        when nil then ["body", nil, nil, false]
        when String
          name = Pure.cstr(context)
          prefix, local = name.split(":", 2)
          if local
            unless NAMESPACES.key?(prefix.downcase)
              raise ArgumentError, "Invalid context namespace '#{prefix}'"
            end

            namespace = NAMESPACES[prefix.downcase]
            name = local
          else
            namespace = NAMESPACES[name.downcase]
          end
          [name, namespace, nil, namespace.nil? && name.casecmp?("form")]
        else
          name = context.name
          Pure.check_string(name)
          namespace = namespace_of(context, true)
          encoding = context["encoding"] if namespace == :math && name.casecmp?("annotation-xml")
          Pure.check_string(encoding) if encoding
          [name, namespace, encoding, form_ancestor?(context)]
        end
      end

      def form_ancestor?(node)
        while node
          if node.element?
            name = node.name
            Pure.check_string(name)
            return true if name.casecmp?("form") && namespace_of(node, false).nil?
          end
          node = node.respond_to?(:parent) ? node.parent : nil
        end
        false
      end

      def namespace_of(node, strict)
        ns = node.namespace or return
        href = ns.href
        Pure.check_string(href)
        case href
        when "http://www.w3.org/1999/xhtml" then nil
        when "http://www.w3.org/1998/Math/MathML" then :math
        when "http://www.w3.org/2000/svg" then :svg
        else
          raise ArgumentError, "Unexpected namespace URI \"#{href}\"" if strict

          :unknown
        end
      end

      def quirks_mode(doc, context)
        return 0 if context.nil? || context.is_a?(String) || doc.instance_variable_get(:@quirks_mode).nil?

        dtd = doc.internal_subset or return 1
        Pure::HTML5Parser.quirks_mode(dtd.name, dtd.external_id, dtd.system_id)
      end
    end
  end
end
