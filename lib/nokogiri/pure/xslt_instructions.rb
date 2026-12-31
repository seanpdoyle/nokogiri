# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # A document standing for the content of a variable. It is a node-set as far as XPath is
      # concerned, but instructions that need a real node-set do not accept it.
      class Fragment < Array
        def document
          self[0]
        end
      end

      # An attribute value template (section 7.6.2)
      class ValueTemplate
        class Unbalanced < StandardError; end

        attr_reader :segments

        # Alternates literal strings and XPath sources wrapped in an array
        def self.split(source)
          parts = []
          text = +""
          ss = StringScanner.new(source)
          until ss.eos?
            if ss.skip("{{") then text << "{"
            elsif ss.skip("}}") then text << "}"
            elsif ss.skip("{}") then nil
            elsif ss.skip("{")
              expression = ss.scan(/(?:[^}'"]|'[^']*(?:'|\z)|"[^"]*(?:"|\z))*/)
              ss.skip("}") or raise(Unbalanced, "{")

              parts << text unless text.empty?
              text = +""
              parts << [expression]
            elsif ss.skip("}") then raise(Unbalanced, "}")
            else text << ss.scan(/[^{}]+/)
            end
          end
          parts << text unless text.empty?
          parts
        end

        def initialize(segments, namespaces)
          @segments = segments
          @namespaces = namespaces
        end

        # nil if nothing could be evaluated
        def value(transformer)
          out = nil
          @segments.each do |segment|
            segment = transformer.string(segment, @namespaces) unless segment.is_a?(String)
            out = out ? out << segment : segment.dup if segment
          end
          out
        end
      end

      # An attribute of an instruction, evaluated while the stylesheet runs
      class DeferredTemplate
        def initialize(source, element, namespaces)
          @source = source
          @element = element
          @namespaces = namespaces
        end

        def value(transformer)
          @template ||= begin
            segments = ValueTemplate.split(@source).map { |s| s.is_a?(Array) ? XPath.compile(s[0]) : s }
            ValueTemplate.new(segments, @namespaces)
          end
          @template.value(transformer) || +""
        rescue ValueTemplate::Unbalanced => e
          transformer.error(@element, "xsltAttrTemplateValueProcessNode: unmatched '#{e.message}'\n")
          @source.dup
        rescue XPath::Failure => e
          transformer.message("#{e.message}\n")
          transformer.stop!
          nil
        end
      end

      module Instructions
        class Instruction
          attr_reader :element, :namespaces, :content

          def initialize(element, style, content)
            @element = element
            @namespaces = style.namespaces(element)
            @content = content
            compile(style)
          end

          private

          def compile(style)
          end

          def attribute(name)
            XSLT.attribute(@element, name)
          end

          # A template for the attribute, a plain string if it is constant, nil if it is missing
          def template(name)
            value = attribute(name)
            value&.include?("{") ? DeferredTemplate.new(value, @element, @namespaces) : value
          end

          def resolve(template, transformer)
            template.is_a?(DeferredTemplate) ? template.value(transformer) : template
          end
        end

        class Text
          attr_reader :element

          def initialize(node, raw)
            @element = node
            @content = node._content
            @raw = raw
          end

          def run(transformer)
            transformer.append_text(@content, @raw)
          end
        end

        class ApplyTemplates < Instruction
          def compile(style)
            @mode = style.qname_attribute(@element, "mode", false)
            if (source = attribute("select"))
              @select = style.expression(source) ||
                style.error(@element, "XSLT-apply-templates: could not compile select expression '#{source}'\n")
            end
            arguments = @content.take_while { |c| c.is_a?(Text) || c.is_a?(WithParam) || c.is_a?(Sort) }
            @parameters = arguments.grep(WithParam)
            @sorts = arguments.grep(Sort)
          end

          def run(transformer)
            nodes = if @select
              value = transformer.evaluate(@select, @namespaces)
              if value.nil?
                transformer.error(@element, "Failed to evaluate the 'select' expression.\n")
                return transformer.stop!
              elsif !value.is_a?(Array) || value.is_a?(Fragment)
                transformer.error(@element, "The 'select' expression did not evaluate to a node set.\n")
                return transformer.stop!
              end
              value
            else
              transformer.children(transformer.node)
            end
            return if nodes.empty?

            transformer.with_mode(@mode) do
              parameters = transformer.parameters(@parameters)
              nodes = transformer.sort(nodes, @sorts) unless @sorts.empty?
              transformer.apply_all(nodes, parameters) unless transformer.stopped?
            end
          end
        end

        class CallTemplate < Instruction
          def compile(style)
            @uri, @name = style.qname_attribute(@element, "name", true)
            @parameters = @content.grep(WithParam)
            @misplaced = @content.reject { |c| c.is_a?(WithParam) }
          end

          def run(transformer)
            @template ||= transformer.named_template(@uri, @name)
            if @template.nil?
              name = @uri ? "{#{@uri}}#{@name}" : @name
              return transformer.error(@element, "The called template '#{name}' was not found.\n")
            end
            parameters = transformer.parameters(@parameters)
            @misplaced.each do |c|
              node = c.element
              name = node._type == T_ELEMENT ? node._name : "text"
              transformer.message(
                XSLT.element?(node) ? "xsl:call-template: misplaced xsl:#{name}\n" : "xsl:call-template: misplaced #{name} element\n",
              )
            end
            transformer.apply(@template, transformer.node, parameters)
          end
        end

        class ApplyImports < Instruction
          def run(transformer)
            transformer.apply_imports(@element)
          end
        end

        class ForEach < Instruction
          def compile(style)
            source = attribute("select")
            return style.error(@element, "xsl:for-each : select is missing\n") if source.nil?

            @select = style.expression(source) ||
              style.error(@element, "xsl:for-each : could not compile select expression '#{source}'\n")
            @sorts = @content.take_while { |c| c.is_a?(Sort) }
            @body = @content.drop(@sorts.length)
          end

          def run(transformer)
            transformer.without_rule do
              nodes = transformer.evaluate(@select, @namespaces)
              if nodes.nil?
                transformer.error(@element, "Failed to evaluate the 'select' expression.\n")
                transformer.stop!
              elsif !nodes.is_a?(Array) || nodes.is_a?(Fragment)
                transformer.error(@element, "The 'select' expression does not evaluate to a node set.\n")
              elsif !nodes.empty?
                nodes = transformer.sort(nodes, @sorts) unless @sorts.empty?
                transformer.each(nodes) { transformer.sequence(@body) }
              end
            end
          end
        end

        class ValueOf < Instruction
          def compile(style)
            case attribute("disable-output-escaping")
            when nil, "no" then nil
            when "yes" then @raw = true
            else style.warning(@element, "xsl:value-of : disable-output-escaping allows only yes or no\n")
            end
            source = attribute("select")
            return style.error(@element, "xsl:value-of : select is missing\n") if source.nil?

            @select = style.expression(source) ||
              style.error(@element, "xsl:value-of : could not compile select expression '#{source}'\n")
          end

          def run(transformer)
            value = transformer.evaluate(@select, @namespaces)
            if value.nil?
              transformer.error(@element, "XPath evaluation returned no result.\n")
              return transformer.stop!
            end
            transformer.append_string(XPath::Values.string(value), @raw)
          end
        end

        class CopyOf < Instruction
          def compile(style)
            source = attribute("select")
            return style.error(@element, "xsl:copy-of : select is missing\n") if source.nil?

            @select = style.expression(source) ||
              style.error(@element, "xsl:copy-of : could not compile select expression '#{source}'\n")
          end

          def run(transformer)
            value = transformer.evaluate(@select, @namespaces)
            case value
            when nil then transformer.stop!
            when Array then value.each { |node| transformer.copy_of(node, @element) }
            else transformer.append_string(XPath::Values.string(value), false)
            end
          end
        end

        class Copy < Instruction
          def compile(_style)
            @sets = attribute("use-attribute-sets")
          end

          def run(transformer)
            transformer.shallow_copy(transformer.node, @element) do |element|
              transformer.attribute_sets(@sets, @element) if @sets && element
              transformer.sequence(@content)
            end
          end
        end

        class If < Instruction
          def compile(style)
            source = attribute("test")
            return style.error(@element, "xsl:#{@element._name} : test is not defined\n") if source.nil?

            @test = style.expression(source) || style.error(
              @element, "xsl:#{@element._name} : could not compile test expression '#{source}'\n"
            )
          end

          # nil if the evaluation failed
          def true?(transformer)
            transformer.boolean(@test, @namespaces)
          end

          def run(transformer)
            case true?(transformer)
            when true then transformer.sequence(@content)
            when nil then transformer.stop!
            end
          end
        end

        class When < If
          def run(transformer)
            transformer.error(@element, "Unexpected XSLT element 'when'.\n")
          end
        end

        class Choose < Instruction
          def run(transformer)
            if @content.empty?
              return transformer.error(@element, "xsl:choose: The instruction has no content.\n")
            end
            unless @content[0].is_a?(When)
              return transformer.error(@element, "xsl:choose: xsl:when expected first\n")
            end

            i = 0
            while (alternative = @content[i]).is_a?(When)
              i += 1
              case alternative.true?(transformer)
              when true then return transformer.sequence(alternative.content)
              when nil then return transformer.stop!
              end
            end
            transformer.sequence(alternative.content) if alternative.is_a?(Otherwise)
          end
        end

        # Elements that libxslt leaves without an implementation when they turn up in a template.
        class Uncompiled < Instruction
          def run(transformer)
            transformer.fallback(@content) or
              transformer.message("xsltApplySequenceConstructor: #{@element._name} was not compiled\n")
          end
        end

        class Otherwise < Uncompiled; end

        class Fallback < Uncompiled; end

        class Message < Instruction
          def run(transformer)
            terminate = case @element._attr_ns("terminate", nil)&._value
            when nil, "no" then false
            when "yes" then true
            else
              transformer.error(@element, "xsl:message : terminate expecting 'yes' or 'no'\n")
              false
            end
            text = transformer.content_string(@content) || ""
            transformer.message(text)
            transformer.message("\n") unless text.empty? || text.end_with?("\n")
            transformer.stop! if terminate
          end
        end

        class Constructor < Instruction
          private

          def compile_name(style, kind)
            @source = template("name")
            if @source.nil?
              label = kind == "attribute" ? "XSLT-attribute" : "xsl:#{kind}"
              return style.error(@element, "#{label}: The attribute 'name' is missing.\n")
            end
            @namespace = template("namespace")
            @explicit = !@namespace.nil?
            return unless @source.is_a?(String)

            unless XSLT.valid_qname?(@source)
              return style.error(
                @element, "xsl:#{kind}: The value '#{@source}' of the attribute 'name' is not a valid QName.\n"
              )
            end
            if kind == "attribute" && @source == "xmlns"
              return style.error(@element, "xsl:attribute: The attribute name 'xmlns' is not allowed.\n")
            end

            prefix, = Pure.split_qname(@source)
            return if @explicit || (prefix.nil? && kind == "attribute")

            ns = @element._find_ns(prefix)
            if ns
              @namespace = ns._href
              @explicit = true
            elsif prefix
              style.error(
                @element,
                "xsl:#{kind}: The prefixed QName '#{@source}' has no namespace binding in scope in the stylesheet; " \
                  "this is an error, since the namespace was not specified by the instruction itself.\n",
              )
            end
          end

          # Yields prefix, local name and namespace URI unless there is an error that prevents it.
          def expanded_name(transformer, kind)
            name = resolve(@source, transformer)
            if name.nil?
              transformer.error(@element, "xsl:#{kind}: The attribute 'name' is missing.\n")
              return
            end
            if @source.is_a?(DeferredTemplate)
              unless XSLT.valid_qname?(name)
                transformer.error(@element, "xsl:#{kind}: The effective name '#{name}' is not a valid QName.\n")
              end
              if kind == "attribute" && name == "xmlns"
                transformer.error(@element, "xsl:attribute: The effective name 'xmlns' is not allowed.\n")
                return
              end
            end
            prefix, local = Pure.split_qname(name)
            yield prefix, local
          end

          def namespace_for(prefix, local, transformer, kind)
            if @explicit
              uri = resolve(@namespace, transformer)
              uri = nil if uri && uri.empty?
              if uri == XMLNS_NAMESPACE
                transformer.error(@element, "xsl:attribute: Namespace #{XMLNS_NAMESPACE} forbidden.\n")
                return false
              end
              prefix = "xml" if uri == XML_NS
              prefix = nil if prefix == "xml" && uri != XML_NS
            elsif prefix == "xml"
              uri = XML_NS
            elsif prefix || kind == "element"
              uri = @element._find_ns(prefix)&._href
              if uri.nil? && prefix
                transformer.error(
                  @element,
                  "xsl:#{kind}: The QName '#{prefix}:#{local}' has no namespace binding in scope in the stylesheet; " \
                    "this is an error, since the namespace was not specified by the instruction itself.\n",
                )
              end
            end
            [prefix, uri]
          end
        end

        class Element < Constructor
          def compile(style)
            compile_name(style, "element")
            @sets = template("use-attribute-sets")
            @skipped = @source.is_a?(String) && @source.match?(/\Axml[^:]*:/i)
          end

          def run(transformer)
            return if @skipped

            expanded_name(transformer, "element") do |prefix, local|
              copy = transformer.append_element(local)
              prefix, uri = namespace_for(prefix, local, transformer, "element")
              next if prefix == false

              if uri
                copy._ns = transformer.result_namespace(uri, prefix == "xmlns" ? "ns_1" : prefix, copy, @element)
              else
                transformer.undeclare_default(copy, @element)
              end
              transformer.inside(copy) do
                sets = resolve(@sets, transformer)
                transformer.attribute_sets(sets, @element) if sets
                transformer.sequence(@content) unless @content.empty?
              end
            end
          end
        end

        class Attribute < Constructor
          def compile(style)
            compile_name(style, "attribute")
          end

          # Attribute sets are merged by the name and namespace known at compile time.
          def identity
            source = @source.is_a?(String) ? @source : nil
            [source, @namespace.is_a?(String) ? @namespace : nil]
          end

          def run(transformer)
            target = transformer.insert
            return unless target._type == T_ELEMENT

            if target._first
              return transformer.error(
                @element,
                "xsl:attribute: Cannot add attributes to an element if children have been already added to the element.\n",
              )
            end
            expanded_name(transformer, "attribute") do |prefix, local|
              prefix, uri = namespace_for(prefix, local, transformer, "attribute")
              next if prefix == false

              if uri
                prefix = "ns_1" if prefix.nil? || prefix == "xmlns"
                ns = transformer.result_namespace(uri, prefix, target, @element)
                if ns.nil?
                  next transformer.error(
                    @element,
                    "Namespace fixup error: Failed to acquire an in-scope namespace binding for the generated " \
                      "attribute '{#{uri}}#{local}'.\n",
                  )
                end
              end
              value = @content.empty? ? +"" : transformer.content_string(@content)
              target._set_attr(local.dup, ns, value)
            end
          end
        end

        class Comment < Instruction
          def run(transformer)
            value = transformer.content_string(@content)
            if value && (value.end_with?("-") || value.include?("--"))
              transformer.error(@element, "xsl:comment : '--' or ending '-' not allowed in comment\n")
            end
            transformer.append(Pure.new_char_data(XML::Comment, T_COMMENT, value, transformer.output))
          end
        end

        class ProcessingInstruction < Instruction
          def compile(_style)
            @name = template("name")
          end

          def run(transformer)
            return if @name.nil?

            name = resolve(@name, transformer)
            if name.nil?
              return transformer.error(@element, "xsl:processing-instruction : name is missing\n")
            end

            value = transformer.content_string(@content) || +""
            if value.include?("?>")
              return transformer.error(@element, "xsl:processing-instruction: '?>' not allowed within PI content\n")
            end

            node = Pure.new_char_data(XML::ProcessingInstruction, T_PI, value, transformer.output)
            node._name = name.dup
            transformer.append(node)
          end
        end

        class Number < Instruction
          def compile(style)
            @format = attribute("format") ? template("format") : ""
            if (source = attribute("value"))
              @value = style.expression("number(#{source})")
              @broken = @value.nil?
            end
            @count, @from = ["count", "from"].map do |name|
              pattern = attribute(name)
              pattern && Pattern.compile(pattern, @element, @namespaces, style.log)
            end
            @level = attribute("level")
            unless @level.nil? || ["single", "multiple", "any"].include?(@level)
              style.warning(@element, "xsl:number : invalid value #{@level} for level\n")
              @level = nil
            end
            @level ||= "single" unless source
            @separator = attribute("grouping-separator")&.slice(0)
            @group = attribute("grouping-size").to_i
            @separator = nil unless attribute("grouping-size")
          end

          def run(transformer)
            format = resolve(@format, transformer) or return
            numbers = if @value || @broken
              value = @broken ? nil : transformer.evaluate(@value, @namespaces)
              value.nil? ? [] : [value]
            else
              Numbers.count(transformer, transformer.node, @level, @count, @from)
            end
            text = numbers.empty? ? "" : Numbers.format(numbers, format, @separator, @group, transformer)
            transformer.append_text(text, false)
          end
        end

        class Sort < Instruction
          attr_reader :select

          def compile(style)
            @type = template("data-type")
            unless @type.nil? || @type.is_a?(DeferredTemplate) || @type == "text" || @type == "number"
              style.warning(@element, "xsltSortComp: no support for data-type = #{@type}\n")
              @type = nil
            end
            @order = template("order")
            unless @order.nil? || @order.is_a?(DeferredTemplate) || @order == "ascending" || @order == "descending"
              style.warning(@element, "xsltSortComp: invalid value #{@order} for order\n")
              @order = nil
            end
            case_order = template("case-order")
            if case_order.is_a?(String) && case_order != "upper-first" && case_order != "lower-first"
              style.warning(@element, "xsltSortComp: invalid value #{@order} for order\n")
            end
            @lower_first = case_order == "lower-first"
            @lang = template("lang")
            source = attribute("select") || "."
            @select = style.expression(source) ||
              style.error(@element, "xsltSortComp: could not compile select expression '#{source}'\n")
            style.error(@element, "xsl:sort : is not empty\n") unless @content.empty?
          end

          def number?(transformer)
            type = resolve(@type, transformer)
            unless type.nil? || type == "text" || type == "number"
              transformer.error(@element, "xsltDoSortFunction: no support for data-type = #{type}\n")
            end
            type == "number"
          end

          def descending?(transformer)
            order = resolve(@order, transformer)
            unless order.nil? || order == "ascending" || order == "descending"
              transformer.error(@element, "xsltDoSortFunction: invalid value #{order} for order\n")
            end
            order == "descending"
          end

          def collation(transformer)
            resolve(@lang, transformer) && (@lower_first ? :lower_first : :upper_first)
          end

          def run(transformer)
            transformer.error(@element, "xsl:sort : improper use this should not be reached\n")
          end
        end

        # Something with a name and a value: xsl:variable, xsl:param and xsl:with-param
        class Binding < Instruction
          attr_reader :name, :key, :select

          LABEL = "XSLT-variable"

          def compile(style)
            @name = style.qname_attribute(@element, "name", true)
            @key = Binding.key(*@name) if @name
            source = attribute("select") or return
            @select = style.expression(source) || style.error(@element, format(self.class::BAD_SELECT, source))
            check_empty(style) unless @content.empty?
          end

          def self.key(uri, name)
            uri ? "{#{uri}}#{name}" : name
          end

          private

          def check_empty(style)
            style.warning(@element, self.class::NOT_EMPTY)
          end
        end

        class Variable < Binding
          BAD_SELECT = "XSLT-variable: Failed to compile the XPath expression '%s'.\n"

          def run(transformer)
            transformer.declare(self, :variable)
          end

          private

          def check_empty(style)
            style.error(
              @element, "XSLT-variable: There must be no child nodes, since the attribute 'select' was specified.\n"
            )
          end
        end

        class Parameter < Binding
          BAD_SELECT = "XSLT-param: could not compile select expression '%s'.\n"
          NOT_EMPTY = "XSLT-param: The content should be empty since the attribute 'select' is present.\n"

          def run(transformer)
            transformer.error(@element, "Unexpected XSLT element 'param'.\n")
          end
        end

        class WithParam < Binding
          BAD_SELECT = "XSLT-with-param: Failed to compile select expression '%s'\n"
          NOT_EMPTY = "XSLT-with-param: The content should be empty since the attribute select is present.\n"

          def run(transformer)
            transformer.error(@element, "Unexpected XSLT element 'with-param'.\n")
          end
        end

        # An element in the template that is neither an instruction nor an extension
        class Literal
          attr_reader :element, :content

          Attribute = Struct.new(:name, :ns, :value)

          def initialize(element, style, declarations, content, top)
            @element = element
            @name = element._name
            @declarations = declarations
            @content = content
            @top = top
            @ns = element._ns || (style.default_alias && element._find_ns_by_href(style.default_alias))
            compile_attributes(style)
          end

          def run(transformer)
            copy = transformer.append_element(@name)
            transformer.literal_namespaces(copy, @element, @declarations, @ns, @top)
            if @sets || @attributes
              transformer.inside(copy) do
                transformer.attribute_sets(@sets, @element) if @sets
                @attributes&.each { |attribute| add_attribute(transformer, copy, attribute) or break }
              end
            end
            transformer.inside(copy) { transformer.nested(@content) } unless @content.empty?
          end

          private

          def compile_attributes(style)
            scope = nil
            @element._attrs&.each do |attr|
              if attr._ns&._href == NAMESPACE
                @sets = attr._value if attr._name == "use-attribute-sets"
                next
              end
              value = attr._value
              if value.include?("{") || value.include?("}")
                value = compile_value(style, attr._name, value, scope ||= style.namespaces(@element))
              end
              (@attributes ||= []) << Attribute.new(attr._name, attr._ns, value)
            end
          end

          # Mistakes in the braces are only partly fatal; what precedes them is still used.
          def compile_value(style, name, source, scope)
            segments = ValueTemplate.split(source).map do |segment|
              next segment if segment.is_a?(String)

              style.expression(segment[0]) || (return style.error(
                @element, "Attribute '#{name}': Failed to compile the expression '#{segment[0]}' in the AVT.\n"
              ))
            end
            return segments[0] || "" if segments.length < 2 && !segments[0].is_a?(XPath::Expression)

            ValueTemplate.new(segments, scope)
          rescue ValueTemplate::Unbalanced => e
            message = "Attribute '#{name}': The AVT has an unmatched '#{e.message}'.\n"
            return style.error(@element, message) if e.message == "{"

            style.warning(@element, message)
            ValueTemplate.new([], scope)
          end

          def add_attribute(transformer, copy, attribute)
            ns = attribute.ns && transformer.literal_namespace(attribute.ns, copy, @element)
            return false if attribute.ns && ns.nil?

            value = attribute.value
            unless value.is_a?(String)
              value = value.value(transformer)
              if value.nil?
                name = attribute.ns ? "{#{attribute.ns._href}}#{attribute.name}" : attribute.name
                transformer.error(@element, "Internal error: Failed to evaluate the AVT of attribute '#{name}'.\n")
                copy._set_attr(attribute.name, ns, +"")
                return false
              end
            end
            if @sets
              copy._set_attr(attribute.name, ns, value.dup)
            else
              copy._add_attr(Pure.new_attr(attribute.name, value.dup, transformer.output, ns))
            end
            true
          end
        end

        class Unsupported < Instruction
          def run(transformer)
            transformer.fallback(@content) or transformer.error(
              @element, "xsltApplySequenceConstructor: failed to find extension #{@element._name}\n"
            )
          end
        end

        # libxslt:debug lists the active templates and variables.
        class Debug < Instruction
          def run(transformer)
            transformer.trace
          end
        end

        # xsl:document (XSLT 1.1) and exsl:document: write a part of the result to a file
        class ResultDocument < Instruction
          def compile(_style)
            names = { "write" => ["file", "select"], "output" => ["file", "href"] }[@element._name] || ["href"]
            @href = names.filter_map { |name| template(name) }.first
            @settings = ["method", "version", "encoding", "doctype-system", "doctype-public", "standalone", "indent",
                         "omit-xml-declaration", "cdata-section-elements", "append",].to_h { |n| [n, template(n)] }
          end

          def run(transformer)
            href = resolve(@href, transformer)
            if href.nil?
              return transformer.error(@element, "xsltDocumentElem: href/URI-Reference not found\n")
            end

            settings = @settings.transform_values { |v| resolve(v, transformer) }
            Output.write_document(transformer, @element, href, settings, @content)
          end
        end
      end

      # Turns the nodes of a template into instructions.
      class Compiler
        include Instructions

        CLASSES = {
          "apply-templates" => ApplyTemplates, "with-param" => WithParam, "value-of" => ValueOf, "copy" => Copy,
          "copy-of" => CopyOf, "if" => If, "when" => When, "choose" => Choose, "for-each" => ForEach,
          "apply-imports" => ApplyImports, "attribute" => Attribute, "element" => Element, "sort" => Sort,
          "comment" => Comment, "number" => Number, "processing-instruction" => ProcessingInstruction,
          "call-template" => CallTemplate, "param" => Parameter, "variable" => Variable, "message" => Message,
          "otherwise" => Otherwise, "fallback" => Fallback, "document" => ResultDocument,
        }.freeze
        TOP_LEVEL = [
          "template", "output", "preserve-space", "strip-space", "key", "attribute-set", "namespace-alias", "include",
          "import", "decimal-format",
        ].freeze
        CONTAINERS = ["template", "param", "attribute", "variable"].freeze
        DOCUMENT_ELEMENTS = {
          "http://exslt.org/common" => "document", "http://icl.com/saxon" => "output",
          "http://www.jclark.com/xt" => "document", "org.apache.xalan.xslt.extensions.Redirect" => "write",
        }.freeze

        def initialize(style)
          @style = style
          @hidden = {}.compare_by_identity
        end

        def hide(element, declarations)
          @hidden[element] = declarations
        end

        # Compile the children of a node that is not itself an instruction.
        def content(parent, top = false)
          list = children(parent, top)
          first = list.index { |c| c.element._type == T_ELEMENT && XSLT.element?(c.element) && !c.is_a?(Parameter) }
          while first && (misplaced = list[first + 1]).is_a?(Parameter)
            @style.warning(misplaced.element, "xsltParseTemplateContent: ignoring misplaced param element\n")
            list.delete_at(first + 1)
          end
          list
        end

        # Returns [parameters, instructions]
        def template_content(element)
          list = content(element, true)
          last = nil
          list.each_with_index do |c, i|
            if c.is_a?(Parameter) then last = i
            elsif !c.is_a?(Text) then break
            end
          end
          return [[], list] if last.nil?

          [list[0..last].grep(Parameter), list.drop(last + 1)]
        end

        def instruction(node)
          name = node._name
          check_placement(node, name)
          klass = CLASSES[name]
          if klass.nil?
            klass = Uncompiled
            unless TOP_LEVEL.include?(name) || name == "stylesheet" || name == "transform" ||
                @style.forwards_compatible
              @style.warning(node, "xsltStylePreCompute: unknown xsl:#{name}\n")
            end
          end
          parent = node._parent
          nested = parent && parent.equal?(node._document._root) ? content(node) : children(node, false)
          klass.new(node, @style, nested)
        end

        private

        def children(parent, top)
          list = []
          parent._each_child do |node|
            case node._type
            when T_TEXT, T_CDATA then list << Text.new(node, false)
            when T_ELEMENT
              if XSLT.element?(node)
                node._name == "text" ? literal_text(node, list) : list << instruction(node)
              elsif extension?(node) then list << extension(node)
              else
                hidden = @hidden[node]
                declarations = node._nsdefs
                declarations -= hidden if hidden
                list << Literal.new(node, @style, declarations, children(node, false), top)
              end
            end
          end
          list
        end

        def literal_text(element, list)
          check_placement(element, "text")
          raw = false
          case element._attr_ns("disable-output-escaping", nil)&._value
          when nil, "no" then nil
          when "yes" then raw = true
          else @style.warning(element, "xsl:text: disable-output-escaping allows only yes or no\n")
          end
          element._each_child do |node|
            case node._type
            when T_TEXT then list << Text.new(node, raw)
            when T_CDATA then list << Text.new(node, false)
            when T_COMMENT then nil
            else
              @style.error(element, "xsltParseTemplateContent: xslt:text content problem\n")
              break
            end
          end
        end

        def extension?(node)
          node._ns && @style.extensions.key?(node._ns._prefix)
        end

        def extension(node)
          uri = node._ns._href
          klass = if DOCUMENT_ELEMENTS[uri] == node._name then ResultDocument
          elsif uri == EXSLT::FUNC && node._name == "result" then EXSLT::Result
          elsif uri == EXSLT::LIBXSLT && node._name == "debug" then Debug
          else Unsupported
          end
          klass.new(node, @style, children(node, false))
        end

        def check_placement(node, name)
          case name
          when "with-param" then within(node, "apply-templates", "call-template")
          when "sort" then within(node, "apply-templates", "for-each")
          when "when" then within(node, "choose")
          when "otherwise"
            within(node, "choose")
            instruction?(node)
          when "param", "variable" then stylesheet_child?(node) || instruction?(node)
          when "attribute" then XSLT.element?(node._parent, "attribute-set") || instruction?(node)
          when "stylesheet", "transform"
            unless node._parent._type == T_DOCUMENT
              @style.error(node, "element #{name} only allowed only as root element\n")
            end
          when *TOP_LEVEL
            unless stylesheet_child?(node)
              @style.error(node, "element #{name} only allowed as child of stylesheet\n")
            end
          else instruction?(node) if CLASSES.key?(name) || name == "text"
          end
        end

        def stylesheet_child?(node)
          parent = node._parent
          XSLT.element?(parent, "stylesheet") || XSLT.element?(parent, "transform")
        end

        def within(node, *names)
          return if @style.literal

          parent = node._parent
          return if XSLT.element?(parent) && names.include?(parent._name)
          return if inside_extension?(parent)

          @style.error(node, "element #{node._name} is not allowed within that context\n")
        end

        def inside_extension?(node)
          return false if @style.extensions.empty?

          while node && node._type == T_ELEMENT
            return true if node._ns && @style.extensions.value?(node._ns._href)

            node = node._parent
          end
          false
        end

        def instruction?(node)
          return if @style.literal

          parent = node._parent
          return if inside_extension?(parent)

          while parent && parent._type == T_ELEMENT
            return if XSLT.element?(parent) && CONTAINERS.include?(parent._name)

            parent = parent._parent
          end
          @style.error(node, "element #{node._name} only allowed within a template, variable or param\n")
        end
      end
    end
  end
end
