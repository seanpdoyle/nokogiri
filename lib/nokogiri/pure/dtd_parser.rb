# frozen_string_literal: true

module Nokogiri
  module Pure
    # Document type declarations: the internal subset, the external subset and parameter entities.
    #
    # It drives the scanner of the XMLParser it belongs to. Parameter entity references between
    # declarations are parsed as nested input; references inside a declaration (allowed only outside
    # the internal subset proper) are spliced into the source with the padding the spec asks for.
    class DTDParser
      include ParseFlags

      ATTRIBUTE_TYPES = {
        "CDATA" => 1, "ID" => 2, "IDREF" => 3, "IDREFS" => 4, "ENTITY" => 5, "ENTITIES" => 6,
        "NMTOKEN" => 7, "NMTOKENS" => 8, "NOTATION" => 10,
      }.freeze
      MAX_CONTENT_DEPTH = 128
      PUBLIC_ID = /\A[ \r\na-zA-Z0-9\-'()+,.\/:=?;!*#@$_%]*\z/

      Sink = Struct.new(:handler, :dtd) do
        def comment(str)
          handler.dtd_comment(dtd, str)
        end

        def processing_instruction(target, data)
          handler.dtd_processing_instruction(dtd, target, data)
        end
      end

      def initialize(parser)
        @p = parser
        @doc = parser.doc
        @external = false
        @base = parser.url
      end

      def doctype
        s.pos += 9
        fatal(65, "Space required after 'DOCTYPE'") unless ws
        name = s.scan(Chars::NAME)
        fatal(68, "xmlParseDocTypeDecl : no DOCTYPE name !") if name.nil?
        ws
        public_id, system_id = external_id(strict: true)
        ws
        unless @p.muted?
          @doc._create_int_subset(name, public_id, system_id)
        end
        @dtd = @doc._int_subset || XML::DTD._new(@doc, name, public_id, system_id)
        @p.handler.doctype(@dtd) unless @p.muted?
        if s.skip(/\[/)
          return unless subset(until_bracket: true)

          ws
        end
        unless s.skip(/>/)
          fatal(61, "DOCTYPE improperly terminated")
          return @p.halt if s.eos?
        end
        load_external_subset(public_id, system_id)
      end

      # A DTD in its own file, for DTD-only callers.
      def external_document(text, dtd)
        @dtd = dtd
        @external = true
        nested(text) { subset }
      end

      private

      def s
        @p.ss
      end

      def ws
        s.skip(Chars::WS)
      end

      # White space inside a declaration, where a parameter entity reference may also appear.
      def dws
        found = false
        loop do
          found = true if ws
          break unless s.peek_byte == 0x25 && @external && s.match?(/%[^ \t\r\n%&;]+;/)

          splice_parameter_entity
          return found if @p.done?
        end
        found
      end

      def fatal(...)
        @p.fatal(...)
      end

      def load_external_subset(public_id, system_id)
        return if public_id.nil? && system_id.nil?
        return if @p.muted? && !@p.well_formed
        return unless @p.options & (DTDLOAD | DTDATTR | DTDVALID) != 0
        return if system_id.nil?

        base = @p.url
        input = ExternalLoader.load(@p, system_id, base)
        return if input.nil?

        ext = XML::DTD._new(@doc, @dtd._name, public_id, system_id)
        @doc._ext_subset = ext
        @dtd = ext
        @external = true
        @base = URIs.join(system_id, base)
        nested(input.text) { subset }
      end

      # Parse +text+ in place of the current input, then come back.
      def nested(text)
        text = text.sub(/\A<\?xml[ \t\r\n][^>]*\?>/, "")
        ss = @p.ss
        src = @p.src
        @depth = (@depth || 0) + 1
        if @depth > 40
          fatal(114, "Excessive parameter entity nesting")
          return @p.halt
        end
        @p.enter(text)
        yield
      ensure
        @depth -= 1
        @p.leave(ss, src)
      end

      # Declarations up to "]" (true if found), or to the end of the input.
      def subset(until_bracket: false)
        loop do
          ws
          return false if @p.done?

          byte = s.peek_byte
          case byte
          when nil
            return true unless until_bracket

            fatal(118, "Content error in the internal subset")
            @p.halt
            return false
          when 0x5D # ]
            if until_bracket
              s.pos += 1
              return true
            end
            return content_error
          when 0x25 # %
            parameter_entity_reference
          when 0x3C # <
            return false unless markup_declaration(until_bracket)
          else
            return content_error
          end
        end
      end

      def content_error
        fatal(118, "Content error in the #{@external ? "external" : "internal"} subset")
        @p.halt
        false
      end

      def markup_declaration(internal)
        if s.skip(/<!ENTITY/) then entity_declaration
        elsif s.skip(/<!ELEMENT/) then element_declaration
        elsif s.skip(/<!ATTLIST/) then attlist_declaration
        elsif s.skip(/<!NOTATION/) then notation_declaration
        elsif s.match?(/<!--/) then @p.comment(sink)
        elsif s.match?(/<\?/) then @p.processing_instruction(sink)
        elsif !internal && s.match?(/<!\[/) then conditional_section
        else
          content_error
          return false
        end
        !@p.done?
      end

      def sink
        Sink.new(@p.handler, @dtd)
      end

      def conditional_section
        s.pos += 3
        dws
        if s.skip(/INCLUDE/)
          dws
          return fatal(95, "conditional section INCLUDE or IGNORE keyword expected") unless s.skip(/\[/)

          start = s.pos
          depth = 1
          depth += (s.matched == "<![" ? 1 : -1) while depth > 0 && s.scan_until(/<!\[|\]\]>/)
          return fatal(59, "xmlParseConditionalSections: section not closed") if depth > 0

          stop = s.pos - 3
          text = @p.src.byteslice(start, stop - start)
          nested(text) { subset }
        elsif s.skip(/IGNORE/)
          dws
          return fatal(95, "conditional section INCLUDE or IGNORE keyword expected") unless s.skip(/\[/)

          depth = 1
          depth += (s.matched == "<![" ? 1 : -1) while depth > 0 && s.scan_until(/<!\[|\]\]>/)
          fatal(59, "xmlParseConditionalSections: section not closed") if depth > 0
        else
          fatal(95, "conditional section INCLUDE or IGNORE keyword expected")
          @p.halt
        end
      end

      # --- parameter entities --------------------------------------------------------------------

      def scan_parameter_reference
        s.pos += 1
        name = s.scan(Chars::NAME)
        return fatal(68, "PEReference: no name") if name.nil?
        return fatal(23, "PEReference: expecting ';'") unless s.skip(/;/)

        name
      end

      def lookup_parameter_entity(name)
        @p.has_pe_refs = true
        entity = @doc._parameter_entity(name)
        if entity.nil?
          if @p.standalone
            fatal(26, "PEReference: %#{name}; not found", str1: name)
          elsif @p.options & (NOENT | DTDLOAD | DTDATTR | DTDVALID) != 0
            @p.report(ERROR, 27, "Entity '#{name}' not defined", str1: name)
          else
            @p.report(WARNING, 27, "Entity '#{name}' not defined", str1: name)
          end
          return
        end
        if entity._external? && entity._content.nil?
          return if @p.options & (NOENT | DTDLOAD | DTDATTR | DTDVALID) == 0

          input = ExternalLoader.load(@p, entity._uri || entity._system_id, nil)
          return if input.nil?

          entity._content = input.text.sub(/\A<\?xml[ \t\r\n][^>]*\?>/, "")
          @p.external_size += entity._content.bytesize
        end
        entity._expanded_size = (entity._content || "").bytesize
        return unless @p.account_for(entity)

        entity
      end

      def parameter_entity_reference
        name = scan_parameter_reference
        return @p.halt if name.nil?

        entity = lookup_parameter_entity(name)
        return if entity.nil? || entity._content.nil?

        if (@open ||= []).any? { |e| e.equal?(entity) }
          fatal(89, "Detected an entity reference loop")
          return @p.halt
        end
        @open << entity
        external = @external
        base = @base
        @external = true
        @base = entity._uri if entity._external?
        nested(entity._content) { subset }
        @external = external
        @base = base
        @open.pop
      end

      def splice_parameter_entity
        start = s.pos
        name = scan_parameter_reference
        entity = name && lookup_parameter_entity(name)
        text = entity&._content ? " #{entity._content} " : " "
        @p.splice(start, s.pos, text)
      end

      # --- shared pieces -------------------------------------------------------------------------

      # Returns [public, system]
      def external_id(strict: false)
        if s.skip(/SYSTEM/)
          fatal(65, "Space required after 'SYSTEM'") unless dws
          uri = literal
          fatal(70, "SystemLiteral \" or ' expected") if uri.nil?
          [nil, uri]
        elsif s.skip(/PUBLIC/)
          fatal(65, "Space required after 'PUBLIC'") unless dws
          public_id = literal
          if public_id.nil? || !public_id.match?(PUBLIC_ID)
            fatal(71, "PubidLiteral \" or ' expected")
            public_id = nil
          end
          spaced = dws
          uri = if strict || s.match?(/["']/)
            fatal(65, "Space required after the Public Identifier") unless spaced
            literal
          end
          fatal(70, "SystemLiteral \" or ' expected") if uri.nil? && strict
          [public_id&.squeeze(" \n")&.tr("\n", " ")&.strip, uri]
        else
          [nil, nil]
        end
      end

      def literal
        str = s.scan(/"[^"]*"|'[^']*'/)
        str && str[1..-2]
      end

      def finish_declaration(kind, code)
        dws
        return if s.skip(/>/)

        fatal(code, "#{kind}: expected '>' at the end")
        s.skip_until(/>/) || s.terminate
      end

      def syntax_error(code, message, str1: nil)
        fatal(code, message, str1: str1)
        s.skip(/[^<>\[\]]*>?/)
        nil
      end

      # --- <!ENTITY --------------------------------------------------------------------------------

      def entity_declaration
        fatal(65, "Space required after '<!ENTITY'") unless dws
        parameter = false
        if s.match?(/%[ \t\r\n]/) || s.match?(/%\z/)
          s.pos += 1
          dws
          parameter = true
        end
        name = s.scan(Chars::NAME)
        return syntax_error(68, "xmlParseEntityDecl: no name") if name.nil?

        if name.include?(":")
          @p.report(ERROR, 202, "colons are forbidden from entities names '#{name}'", domain: Domain::NAMESPACE, str1: name)
        end
        fatal(65, "Space required after the entity name") unless dws

        if s.match?(/["']/)
          value, original = entity_value(parameter)
          if value
            declare_entity(name, parameter ? 4 : 1, nil, nil, value, original)
          end
        else
          public_id, system_id = external_id(strict: true)
          return syntax_error(37, "EntityValue: \" or ' expected") if system_id.nil?

          if !URIs.valid?(system_id)
            @p.report(ERROR, 91, "Invalid URI: #{system_id}", str1: system_id)
          elsif system_id.include?("#")
            fatal(92, "Fragment not allowed")
          end
          spaced = dws
          if !parameter && s.skip(/NDATA/)
            fatal(65, "Space required before 'NDATA'") unless spaced
            fatal(65, "Space required after 'NDATA'") unless dws
            notation = s.scan(Chars::NAME)
            declare_entity(name, 3, public_id, system_id, nil, nil, notation: notation)
          else
            declare_entity(name, parameter ? 5 : 2, public_id, system_id, nil, nil)
          end
        end
        dws
        return if s.skip(/>/)

        fatal(73, "xmlParseEntityDecl: entity #{name} not terminated", str1: name)
      end

      def declare_entity(name, type, public_id, system_id, content, original, notation: nil)
        return if @p.muted?

        if (chr = PREDEFINED_ENTITIES[name]) && type != 4 && type != 5
          valid = type == 1 && (content == chr || content.match?(/\A&#(?:x0*#{chr.ord.to_s(16)}|0*#{chr.ord});\z/i))
          @p.report(ERROR, 527, "xmlAddEntity: invalid redeclaration of predefined entity '#{name}'", domain: Domain::VALID) unless valid
        end
        entity = XML::EntityDecl._new(@doc, name, type, public_id, system_id, content, original)
        entity._notation = notation
        entity._uri = URIs.join(system_id, @base) if system_id
        @dtd._add_entity(entity)
      end

      # Character and parameter entity references are expanded now; general ones are left alone.
      def entity_value(_parameter)
        start = s.pos
        original = literal
        if original.nil?
          s.terminate
          return fatal(36, "EntityValue: #{@p.src.byteslice(start, 1)} expected")
        end
        unless original.match?(/[&%]/)
          return [original, original.dup]
        end

        value = expand_value(original, 0)
        value && [value, original]
      end

      def expand_value(text, depth)
        if depth > 40
          fatal(89, "Detected an entity reference loop")
          @p.halt
          return
        end
        failed = false
        value = text.gsub(/&#x(\h+);|&#(\d+);|&([^;&%]*;?)|%([^%;]*)(;?)/) do
          match = Regexp.last_match
          if match[1] || match[2]
            code = match[1] ? match[1].to_i(16) : match[2].to_i
            if Chars.valid?(code)
              [code].pack("U")
            else
              fatal(9, "xmlParseCharRef: invalid xmlChar value #{code}")
              failed = true
              ""
            end
          elsif match[3]
            unless match[3].end_with?(";") && match[3].chop.match?(Chars::NAME_ONLY)
              fatal(36, "EntityValue: '&' forbidden except for entities references")
              failed = true
            end
            match[0]
          elsif match[5].empty? || !match[4].match?(Chars::NAME_ONLY)
            fatal(36, "EntityValue: '%' forbidden except for entities references")
            failed = true
            ""
          elsif !@external
            fatal(88, "PEReference forbidden in internal subset")
            failed = true
            ""
          else
            name = match[4]
            entity = lookup_parameter_entity(name)
            inner = entity&._content ? expand_value(entity._content, depth + 1) : ""
            failed = true if inner.nil?
            inner || ""
          end
        end
        failed ? nil : value
      end

      # --- <!NOTATION --------------------------------------------------------------------------------

      def notation_declaration
        fatal(65, "Space required after '<!NOTATION'") unless dws
        name = s.scan(Chars::NAME)
        return syntax_error(49, "NOTATION: Name expected here") if name.nil?

        fatal(65, "Space required after the NOTATION name'") unless dws
        public_id, system_id = external_id
        unless @p.muted?
          if @dtd._notations&.key?(name)
            @p.report(ERROR, 526, "xmlAddNotationDecl: #{name} already defined", domain: Domain::VALID, str1: name)
          else
            @dtd._add_notation(name, public_id, system_id)
          end
        end
        finish_declaration("'>' required to close NOTATION declaration", 49)
      end

      # --- <!ELEMENT --------------------------------------------------------------------------------

      def element_declaration
        fatal(65, "Space required after 'ELEMENT'") unless dws
        name = s.scan(Chars::NAME)
        return syntax_error(68, "xmlParseElementDecl: no name for Element") if name.nil?

        fatal(65, "Space required after the element name") unless dws
        type = 0
        content = nil
        if s.skip(/EMPTY/)
          type = 1
        elsif s.skip(/ANY/)
          type = 2
        elsif s.skip(/\(/)
          dws
          if s.skip(/#PCDATA/)
            type = 3
            content = mixed_content
          else
            type = 4
            content = children_content(1)
          end
        else
          return syntax_error(54, "xmlParseElementContentDecl : #{name} '(' expected", str1: name)
        end

        dws
        unless s.skip(/>/)
          fatal(73, "expected '>'")
          s.skip_until(/>/) || s.terminate
        end
        return if @p.muted?

        if type >= 3 && content.nil?
          @p.report(ERROR, 503, "xmlAddElementDecl: content == NULL for #{type == 3 ? "MIXED" : "ELEMENT"}", domain: Domain::VALID)
          return
        end
        prefix, local = Pure.split_qname(name)
        if @dtd._elements&.key?(name) || (!@dtd.equal?(@doc._int_subset) && @doc._int_subset&._elements&.key?(name))
          @p.report(ERROR, 509, "Redefinition of element #{name}", domain: Domain::VALID, str1: name, path: "/")
          return
        end
        decl = XML::ElementDecl._new(@doc, local, prefix, type, content)
        @dtd._add_element(decl)
        @p.handler.declaration(decl, @dtd)
      end

      ONCE = 1
      OPT = 2
      MULT = 3
      PLUS = 4
      E_PCDATA = 1
      E_ELEMENT = 2
      E_SEQ = 3
      E_OR = 4

      def content_name(name, occur = ONCE)
        prefix, local = Pure.split_qname(name)
        XML::ElementContent._new(E_ELEMENT, occur, local, prefix)
      end

      def mixed_content
        dws
        pcdata = XML::ElementContent._new(E_PCDATA, ONCE)
        if s.skip(/\)/)
          pcdata.occur = MULT if s.skip(/\*/)
          return pcdata
        end

        names = []
        while s.skip(/\|/)
          dws
          name = s.scan(Chars::NAME)
          return fatal(68, "xmlParseElementMixedContentDecl : Name expected") if name.nil?

          names << name
          dws
        end
        return fatal(52, "MixedContentDecl : '|' or ')*' expected") unless !names.empty? && s.skip(/\)\*/)

        tail = content_name(names.pop)
        tail = XML::ElementContent._new(E_OR, ONCE, nil, nil, content_name(names.pop), tail) until names.empty?
        XML::ElementContent._new(E_OR, MULT, nil, nil, pcdata, tail)
      end

      def children_content(depth)
        if depth > MAX_CONTENT_DEPTH
          return fatal(55, "xmlParseElementChildrenContentDecl : depth #{depth} too deep, use XML_PARSE_HUGE")
        end

        particles = []
        separator = nil
        loop do
          dws
          return if @p.done?

          if s.skip(/\(/)
            particle = children_content(depth + 1)
            return if particle.nil?
          else
            name = s.scan(Chars::NAME)
            return fatal(54, "xmlParseElementChildrenContentDecl : Name or '(' expected") if name.nil?

            particle = content_name(name, occurrence)
          end
          particles << particle
          dws
          return if @p.done?
          break if s.skip(/\)/)

          sep = s.scan(/[,|]/)
          return fatal(55, "ContentDecl : ',' '|' or ')' expected") if sep.nil?

          separator ||= sep
          return fatal(56, "ContentDecl : '#{separator}' expected") if sep != separator
        end

        kind = separator == "|" ? E_OR : E_SEQ
        result = particles.pop
        result = XML::ElementContent._new(kind, ONCE, nil, nil, particles.pop, result) until particles.empty?
        case occurrence
        when OPT
          result.occur = [PLUS, MULT].include?(result.occur) ? MULT : OPT
        when MULT
          result.occur = MULT
          relax_alternatives(result)
        when PLUS
          result.occur = [OPT, MULT].include?(result.occur) ? MULT : PLUS
          relax_alternatives(result) { result.occur = MULT }
        end
        result
      end

      def occurrence
        case s.scan(/[?*+]/)
        when "?" then OPT
        when "*" then MULT
        when "+" then PLUS
        else ONCE
        end
      end

      # (a | b* | c?)* means the same as (a | b | c)*
      def relax_alternatives(node)
        while node&.type == E_OR
          [node._c1, node._c2].each do |c|
            next unless c && [OPT, MULT].include?(c.occur)

            c.occur = ONCE
            yield if block_given?
          end
          node = node._c2
        end
      end

      # --- <!ATTLIST --------------------------------------------------------------------------------

      def attlist_declaration
        fatal(65, "Space required after '<!ATTLIST'") unless dws
        element = s.scan(Chars::NAME)
        return syntax_error(68, "ATTLIST: no name for Element") if element.nil?

        dws
        until s.skip(/>/) || @p.done?
          return syntax_error(73, "ATTLIST: expected '>' at the end") if s.eos?

          name = s.scan(Chars::NAME)
          return syntax_error(68, "ATTLIST: no name for Attribute") if name.nil?

          fatal(65, "Space required after the attribute name") unless dws
          type, enumeration = attribute_type
          return if type.nil?

          fatal(65, "Space required after the attribute type") unless dws
          kind, default = default_declaration
          return if kind.nil?

          default = default.squeeze(" ").strip if default && type != 1
          dws
          declare_attribute(element, name, type, kind, default, enumeration)
        end
      end

      def attribute_type
        if (keyword = s.scan(/CDATA|IDREFS|IDREF|ID|ENTITY|ENTITIES|NMTOKENS|NMTOKEN|NOTATION/))
          type = ATTRIBUTE_TYPES[keyword]
          return [type, nil] if type != 10

          fatal(65, "Space required after 'NOTATION'") unless dws
          return syntax_error(50, "'(' required to start 'NOTATION'") unless s.skip(/\(/)

          names = token_list(Chars::NAME)
          names && [10, names]
        elsif s.skip(/\(/)
          names = token_list(Chars::NMTOKEN)
          names && [9, names]
        else
          syntax_error(35, "'(' required to start ATTLIST enumeration")
        end
      end

      def token_list(regexp)
        names = []
        loop do
          dws
          token = s.scan(regexp)
          return syntax_error(67, "NmToken expected in ATTLIST enumeration") if token.nil?

          if names.include?(token)
            @p.report(ERROR, 503, "standalone: attribute enumeration value token #{token} duplicated", domain: Domain::DTD)
          else
            names << token
          end
          dws
          return names if s.skip(/\)/)
          return syntax_error(35, "')' required to finish ATTLIST enumeration") unless s.skip(/\|/)
        end
      end

      def default_declaration
        return [2, nil] if s.skip(/#REQUIRED/)
        return [3, nil] if s.skip(/#IMPLIED/)

        kind = 1
        if s.skip(/#FIXED/)
          kind = 4
          fatal(65, "Space required after '#FIXED'") unless dws
        end
        value = @p.attribute_value
        return syntax_error(39, "Attribute default value declaration error") if value.nil?

        [kind, value.to_s]
      end

      def declare_attribute(element, name, type, kind, default, enumeration)
        return if @p.muted?

        prefix, local = name.start_with?("xmlns:") ? ["xmlns", name[6..]] : Pure.split_qname(name)
        existing = @dtd._attlists&.dig(element, name)
        if existing
          @p.report(
            WARNING, 501, "Attribute #{name} of element #{element}: already defined",
            domain: Domain::VALID, str1: name, str2: element, path: "/"
          )
          return
        end
        return if !@dtd.equal?(@doc._int_subset) && @doc._int_subset&._attlists&.dig(element, name)

        invalid = default && !DTDValidator.syntax?(type, default)
        if invalid
          @p.report(
            ERROR, 500, "Attribute #{element} of #{name}: invalid default value",
            domain: Domain::VALID, str1: element, str2: name, str3: default, path: "/"
          )
        end
        if type == 2 && @dtd._attlists&.[](element)&.any? { |_, decl| decl.attribute_type == 2 }
          @p.report(
            ERROR, 520, "Element #{element} has too may ID attributes defined : #{name}",
            domain: Domain::VALID, str1: element, str2: name, path: "/"
          )
        end
        decl = XML::AttributeDecl._new(@doc, element, local, prefix, type, kind, invalid ? nil : default, enumeration)
        @dtd._add_attribute(decl)
        @p.handler.declaration(decl, @dtd)
      end
    end
  end
end
