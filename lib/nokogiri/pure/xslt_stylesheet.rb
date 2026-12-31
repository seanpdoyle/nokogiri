# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      class << self
        def element?(node, name = nil)
          node._type == T_ELEMENT && node._ns&._href == NAMESPACE && (name.nil? || node._name == name)
        end

        def blank?(node)
          node._type == T_TEXT && !node._content.match?(/[^ \t\r\n]/)
        end

        # A plain attribute of an instruction; the XSLT-prefixed spelling is tolerated.
        def attribute(element, name)
          attr = element._attr_ns(name, nil) || element._attr_ns(name, NAMESPACE)
          attr&._value
        end

        def valid_qname?(name)
          name.match?(QNAME)
        end
      end

      QNAME = /\A#{Chars::NCNAME}(?::#{Chars::NCNAME})?\z/

      # What went wrong, in the words of libxslt: applications have come to match on them.
      class Log
        attr_reader :text
        attr_accessor :errors, :compiling

        def initialize
          @text = +""
          @errors = 0
          @compiling = true
        end

        def report(kind, node, message)
          @text << context(kind, node) << message
        end

        # A problem that makes the stylesheet unusable
        def compile_error(node, message)
          warning(node, message)
          @errors += 1
        end

        def warning(node, message)
          report("compilation error", node, message)
        end

        def compile_message(message)
          @text << message
        end

        private

        def context(kind, node)
          out = +kind
          if node
            document = node._type == T_DOCUMENT || node._type == T_HTML_DOCUMENT
            url = node._document&._url
            line = document ? 0 : node._line.to_i
            name = case node._type
            when T_TEXT then "text"
            when T_DOCUMENT, T_HTML_DOCUMENT then nil
            else node._name
            end
            out << ":" if url || name
            out << " file " << url if url
            out << " line " << line.to_s if url && line != 0
            out << " element " << name if name
          end
          out << "\n"
        end
      end

      class Template
        attr_accessor :name, :uri, :match, :mode, :priority, :position, :style, :element, :params, :content, :inherited

        def label
          @name ? "name #{@uri ? "{#{@uri}}" : ""}#{@name}" : "name #{@match}"
        end
      end

      class DecimalFormat
        DEFAULTS = {
          "decimal-separator" => ".", "grouping-separator" => ",", "infinity" => "Infinity", "minus-sign" => "-",
          "NaN" => "NaN", "percent" => "%", "per-mille" => "\u2030", "zero-digit" => "0", "digit" => "#",
          "pattern-separator" => ";",
        }.freeze

        def initialize
          @symbols = DEFAULTS.dup
        end

        def [](name)
          @symbols[name]
        end

        def []=(name, value)
          @symbols[name] = value
        end
      end

      KeyDefinition = Struct.new(:name, :uri, :match, :use, :element, :namespaces)
      AttributeSet = Struct.new(:attributes, :uses, :state)

      # One stylesheet module together with everything it includes. Imported modules are separate
      # objects, linked through +imports+.
      class Style
        UNDEFINED = :undefined

        OUTPUT = [:method, :method_uri, :version, :encoding, :doctype_system, :doctype_public, :standalone, :indent,
                  :omit_declaration,].freeze

        attr_reader :log, :doc, :parent, :imports, :templates, :named, :variables, :keys, :attribute_sets, :space, :aliases,
          :default_alias, :cdata, :extensions, :literal, :forwards_compatible, :formats, :functions
        attr_accessor :strip_all
        attr_accessor(*OUTPUT)

        def initialize(doc, parent = nil, log = Log.new)
          @doc = doc
          @parent = parent
          @log = log
          @imports = []
          @templates = []
          @rules = Hash.new { |h, mode| h[mode] = Rules.new }
          @named = {}
          @variables = []
          @keys = []
          @attribute_sets = {}
          @space = {}
          @strip_all = nil
          @aliases = {}
          @default_alias = nil
          @cdata = nil
          @extensions = {}
          @excluded = []
          @formats = { nil => DecimalFormat.new }
          @functions = {}
          @literal = false
          @forwards_compatible = false
          @includes = []
          @processed = {}.compare_by_identity
          @scopes = {}.compare_by_identity
        end

        # Compile the document. False if it is not a usable stylesheet.
        def compile
          errors = @log.errors
          ok = process(@doc)
          resolve_attribute_sets if ok && @parent.nil?
          ok && @log.errors == errors
        end

        # This module and the ones it imports, in decreasing order of precedence.
        def chain
          @chain ||= [self, *@imports.flat_map(&:chain)]
        end

        def output(name)
          chain.each do |style|
            value = style.public_send(name)
            return value unless value.nil?
          end
          nil
        end

        def decimal_format(uri, name)
          return @formats[nil] if name.nil?

          chain.each { |style| (format = style.formats[[uri, name]]) && (return format) }
          nil
        end

        def rules(mode)
          @rules.key?(mode) ? @rules[mode] : nil
        end

        def keyed_rules?
          @rules.each_value.any?(&:keyed?)
        end

        # prefix => URI for the namespaces in scope, as XPath expressions see them
        def namespaces(element)
          @scopes[element] ||= begin
            parent = element._parent
            scope = parent && parent._type == T_ELEMENT ? namespaces(parent) : { "xml" => XML_NS }
            defs = element._nsdefs
            if defs&.any?(&:_prefix)
              scope = scope.dup
              defs.each { |ns| scope[ns._prefix] = ns._href if ns._prefix }
            end
            scope
          end
        end

        def expression(source)
          XPath.compile(source)
        rescue XPath::Failure
          nil # callers say what they were compiling
        end

        def error(element, message)
          @log.compile_error(element, message)
          nil
        end

        def warning(element, message)
          @log.warning(element, message)
          nil
        end

        # Resolve a prefixed name. Returns [uri, local name] or nil after reporting the problem.
        def qname(element, name, silent: false)
          prefix, local = Pure.split_qname(name)
          return [nil, name] if prefix.nil?
          return [XML_NS, local] if prefix == "xml"

          ns = element._find_ns(prefix)
          return [ns._href, local] if ns

          @log.compile_message("#{name} : no namespace bound to prefix #{prefix}\n") unless silent
          nil
        end

        # The value of an attribute that must be a QName, as [uri, local name]
        def qname_attribute(element, attribute, mandatory)
          value = XSLT.attribute(element, attribute)
          if value.nil?
            error(element, "The attribute '#{attribute}' is missing.\n") if mandatory
            return
          end
          unless XSLT.valid_qname?(value)
            return error(element, "The value '#{value}' of the attribute '#{attribute}' is not a valid QName.\n")
          end

          prefix, local = Pure.split_qname(value)
          return [nil, value] if prefix.nil?
          return [XML_NS, local] if prefix == "xml"

          ns = element._find_ns(prefix)
          return [ns._href, local] if ns

          error(element, "No namespace bound to prefix '#{prefix}'.\n")
          @log.errors += 1
          nil
        end

        def excluded?(uri)
          @excluded.include?(uri)
        end

        private

        def process(doc)
          root = doc._root
          if root.nil?
            @log.warning(doc, "xsltParseStylesheetProcess : empty stylesheet\n")
            return false
          end

          stylesheet = XSLT.element?(root, "stylesheet") || XSLT.element?(root, "transform")
          @literal = !stylesheet
          exclude(root, stylesheet)
          extension_prefixes(root, stylesheet)
          @compiler = Compiler.new(self)
          unless @processed[doc]
            @processed[doc] = true
            preprocess(root, root._name == "stylesheet" && stylesheet ? root : nil)
          end
          return top_level(root) if stylesheet

          version = root._attr_ns("version", NAMESPACE)&._value
          if version.nil?
            @log.warning(root, "xsltParseStylesheetProcess : document is not a stylesheet\n")
            return false
          end
          check_version(root, version)
          template = Template.new
          template.match = "/"
          template.style = self
          template.element = doc
          template.params = []
          template.content = @compiler.content(doc)
          add_template(template, nil)
          true
        end

        def check_version(root, version)
          return if version == "1.0" || version == "1.1"

          @log.warning(root, "xsl:version: only 1.1 features are supported\n")
          @forwards_compatible = true
        end

        def exclude(element, xslt)
          list = element._attr_ns("exclude-result-prefixes", xslt ? nil : NAMESPACE)&._value or return 0
          list.split(/[ \t\r\n]+/).reject(&:empty?).count do |prefix|
            ns = element._find_ns(prefix == "#default" ? nil : prefix)
            if ns.nil?
              @log.warning(element, "xsl:exclude-result-prefixes : undefined namespace #{prefix}\n")
              next
            end
            next if @excluded.include?(ns._href)

            @excluded << ns._href
          end
        end

        def extension_prefixes(element, xslt)
          list = element._attr_ns("extension-element-prefixes", xslt ? nil : NAMESPACE)&._value or return
          list.split(/[ \t\r\n]+/).reject(&:empty?).each do |prefix|
            ns = element._find_ns(prefix == "#default" ? nil : prefix)
            if ns.nil?
              @log.warning(element, "xsl:extension-element-prefix : undefined namespace #{prefix}\n")
              next
            end
            @extensions[prefix == "#default" ? nil : prefix] = ns._href
          end
        end

        # Drop what cannot matter: comments, processing instructions and insignificant whitespace.
        # Namespaces that must not reach the result are dropped from the elements declaring them.
        def preprocess(node, root)
          case node._type
          when T_ELEMENT
            return if XSLT.element?(node, "text")

            pushed = XSLT.element?(node) ? 0 : exclude(node, false)
            if node._nsdefs && !@excluded.empty? && !node.equal?(node._document._root)
              hidden = node._nsdefs.select { |ns| ns._prefix && @excluded.include?(ns._href) }
              @compiler.hide(node, hidden) unless hidden.empty?
            end
            if root && node._parent.equal?(root) && node._ns && node._ns._href != NAMESPACE &&
                !@extensions.value?(node._ns._href)
              @excluded.pop(pushed)
              return
            end

            node._each_child { |c| preprocess(c, root) }
            @excluded.pop(pushed)
          when T_TEXT
            node._detach if XSLT.blank?(node) && !space_preserved?(node._parent)
          when T_CDATA then nil
          else node._detach
          end
        end

        def space_preserved?(node)
          while node && node._type == T_ELEMENT
            case node._attr_ns("space", XML_NS)&._value
            when "preserve" then return true
            when "default" then return false
            end
            node = node._parent
          end
          false
        end

        def top_level(root)
          version = root._attr_ns("version", nil)&._value
          if version
            check_version(root, version)
          else
            @log.warning(root, "xsl:version is missing: document may not be a stylesheet\n")
          end

          importing = true
          root._each_child do |node|
            next if XSLT.blank?(node)

            if importing && XSLT.element?(node, "import")
              import(node) or @log.errors += 1
              next
            end
            importing = false
            top_level_node(node)
          end
          true
        end

        def top_level_node(node)
          if node._type != T_ELEMENT
            error(node, "misplaced text node: '#{node._content}'\n")
          elsif node._ns.nil?
            @log.compile_message("Found a top-level element #{node._name} with null namespace URI\n")
            @log.errors += 1
          elsif node._ns._href != NAMESPACE
            EXSLT.define_function(self, @compiler, node) if node._ns._href == EXSLT::FUNC && node._name == "function"
          else
            declaration(node)
          end
        end

        def declaration(node)
          case node._name
          when "import" then error(node, "xsltParseStylesheetTop: ignoring misplaced import element\n")
          when "include" then include_module(node) or @log.errors += 1
          when "strip-space" then space_declaration(node, true)
          when "preserve-space" then space_declaration(node, false)
          when "output" then output_declaration(node)
          when "key" then key_declaration(node)
          when "decimal-format" then decimal_format_declaration(node)
          when "attribute-set" then attribute_set(node)
          when "variable", "param" then global(node)
          when "template" then template(node)
          when "namespace-alias" then namespace_alias(node)
          else
            unless @forwards_compatible
              error(node, "xsltParseStylesheetTop: unknown #{node._name} element\n")
            end
          end
        end

        # --- modules ------------------------------------------------------------------------------

        def import(node)
          uri = module_uri(node, "import") or return
          doc = load(uri)
          if doc.nil?
            @log.warning(node, "xsl:import : unable to load #{uri}\n")
            return
          end
          style = Style.new(doc, self, @log)
          return unless style.compile

          @imports.unshift(style)
          true
        end

        def include_module(node)
          uri = module_uri(node, "include") or return
          doc = (@loaded ||= {})[uri] ||= load(uri)
          if doc.nil?
            @log.warning(node, "xsl:include : unable to load #{uri}\n")
            return
          end
          compiler = @compiler
          literal = @literal
          @includes.push(uri)
          process(doc)
        ensure
          if compiler
            @includes.pop
            @compiler = compiler
            @literal = literal
          end
        end

        MAX_NESTING = 40

        def module_uri(node, kind)
          href = node._attr_ns("href", nil)&._value
          if href.nil?
            @log.warning(node, "xsl:#{kind} : missing href attribute\n")
            return
          end
          unless URIs.valid?(href)
            @log.warning(node, "xsl:#{kind} : invalid URI reference #{href}\n")
            return
          end
          uri = URIs.join(href, XInclude.base_uri(node))
          uri if acyclic?(node, uri)
        end

        def acyclic?(node, uri)
          depth = 0
          style = self
          while style
            if (depth += 1) >= MAX_NESTING
              @log.warning(node, "maximum nesting depth exceeded: #{uri}\n")
              return false
            end
            if style.doc._url == uri
              @log.warning(node, "recursion detected on imported URL #{uri}\n")
              return false
            end
            if style.includes?(uri)
              @log.warning(node, "recursion detected on included URL #{uri}\n")
              return false
            end
            style = style.parent
          end
          true
        end

        def load(uri)
          Documents.parse(uri)
        end

        public

        def includes?(uri)
          @includes.include?(uri)
        end

        private

        # --- declarations -------------------------------------------------------------------------

        def no_content(node)
          child = node._first or return
          if XSLT.element?(child)
            error(child, "The XSLT-element '#{child._name}' is not allowed at this position.\n")
          elsif child._type == T_ELEMENT
            error(child, "The element '#{child._name}' is not allowed at this position.\n")
          else
            error(child, "The #{child._type == T_TEXT || child._type == T_CDATA ? "text" : ""} node is not allowed at this position.\n")
          end
        end

        def space_declaration(node, strip)
          elements = node._attr_ns("elements", nil)&._value
          if elements.nil?
            kind = strip ? "Strip" : "Preserve"
            return @log.warning(node, "xsltParseStylesheet#{kind}Space: missing elements attribute\n")
          end
          elements.split(/[ \t\r\n]+/).reject(&:empty?).each do |name|
            if name == "*"
              @strip_all = strip
            else
              resolved = qname(node, name)
              @space[resolved] = strip if resolved && !@space.key?(resolved)
            end
          end
          no_content(node)
        end

        def output_declaration(node)
          value = ->(name) { node._attr_ns(name, nil)&._value }
          @version = value.call("version") || @version
          @encoding = value.call("encoding") || @encoding
          if (method = value.call("method"))
            @method = @method_uri = nil
            uri, local = qname(node, method)
            if local.nil? then @log.errors += 1
            elsif uri
              @method = local
              @method_uri = uri
            elsif ["xml", "html", "text"].include?(method) then @method = method
            else @log.warning(node, "invalid value for method: #{method}\n")
            end
          end
          @doctype_system = value.call("doctype-system") || @doctype_system
          @doctype_public = value.call("doctype-public") || @doctype_public
          yes_or_no(node, "standalone") { |v| @standalone = v }
          yes_or_no(node, "indent") { |v| @indent = v }
          yes_or_no(node, "omit-xml-declaration") { |v| @omit_declaration = v }
          value.call("cdata-section-elements")&.split(/[ \t\r\n]+/)&.each do |name|
            next if name.empty?

            unless XSLT.valid_qname?(name)
              error(node, "Attribute 'cdata-section-elements': The value '#{name}' is not a valid QName.\n")
              next
            end
            uri, local = qname(node, name)
            if local.nil?
              error(node, "Attribute 'cdata-section-elements': Not a valid QName.\n")
            else
              uri ||= node._find_ns(nil)&._href
              (@cdata ||= {})[[uri, local]] = true
            end
          end
          no_content(node)
        end

        def yes_or_no(node, name)
          case (value = node._attr_ns(name, nil)&._value)
          when nil then nil
          when "yes" then yield true
          when "no" then yield false
          else error(node, "invalid value for #{name}: #{value}\n")
          end
        end

        def key_declaration(node)
          name = node._attr_ns("name", nil)&._value
          if name.nil?
            error(node, "xsl:key : error missing name\n")
          elsif (resolved = qname(node, name)).nil?
            @log.errors += 1
          elsif (match = node._attr_ns("match", nil)&._value).nil?
            error(node, "xsl:key : error missing match\n")
          elsif (use = node._attr_ns("use", nil)&._value).nil?
            error(node, "xsl:key : error missing use\n")
          else
            add_key(node, resolved, match, use)
          end
          no_content(node)
        end

        def add_key(node, name, match, use)
          pattern = key_pattern(node, match) or return
          match_expression = expression(pattern)
          if match_expression.nil?
            error(node, "xsl:key : 'match' pattern compilation failed '#{pattern}'\n")
          end
          use_expression = expression(use)
          error(node, "xsl:key : 'use' expression compilation failed '#{use}'\n") if use_expression.nil?
          @keys << KeyDefinition.new(name[1], name[0], match_expression, use_expression, node, namespaces(node))
        end

        # A pattern matches the nodes that the same expression selects anywhere in the document.
        def key_pattern(node, match)
          pieces = []
          rest = StringScanner.new(match)
          text = +""
          depth = 0
          until rest.eos?
            piece = rest.scan(/"[^"]*"|'[^']*'|[^"'|\[\]]+|./m)
            depth += 1 if piece == "["
            depth -= 1 if piece == "]"
            if piece == "|" && depth == 0
              pieces << text
              text = +""
            else
              text << piece
            end
          end
          if depth != 0
            error(node, "xsl:key : 'match' pattern is malformed: #{match}")
            return
          end
          pieces << text unless text.empty? && !pieces.empty?
          pieces.map! do |piece|
            piece = piece.sub(/\A[ \t\r\n]+/, "")
            return error(node, "xsl:key : 'match' pattern is empty\n") if piece.empty?

            piece.start_with?("/") ? piece : "//#{piece}"
          end
          pieces.join("|")
        end

        def decimal_format_declaration(node)
          format = @formats[nil]
          if (name = node._attr_ns("name", nil)&._value)
            unless XSLT.valid_qname?(name)
              return @log.warning(node, "xsl:decimal-format: Invalid QName '#{name}'.\n")
            end

            key = qname(node, name) or return
            if @formats.key?(key)
              return @log.warning(node, "xsltParseStylestyleDecimalFormat: #{key[1]} already exists\n")
            end

            format = @formats[key] = DecimalFormat.new
          end
          DecimalFormat::DEFAULTS.each_key do |symbol|
            value = node._attr_ns(symbol, nil)&._value
            format[symbol] = value if value
          end
          no_content(node)
        end

        def namespace_alias(node)
          uris = ["stylesheet-prefix", "result-prefix"].map do |name|
            prefix = node._attr_ns(name, nil)&._value
            return @log.warning(node, "namespace-alias: #{name} attribute missing\n") if prefix.nil?
            next node._find_ns(nil)&._href if prefix == "#default"

            ns = node._find_ns(prefix)
            return @log.warning(node, "namespace-alias: prefix #{prefix} not bound to any namespace\n") if ns.nil?

            ns._href
          end
          if uris[0].nil?
            @default_alias = uris[1] if uris[1]
          else
            @aliases[uris[0]] ||= uris[1] || UNDEFINED
          end
        end

        def global(node)
          variable = @compiler.instruction(node) or return
          return if variable.name.nil?

          if variable.is_a?(Instructions::Variable) &&
              @variables.any? { |v| v.is_a?(Instructions::Variable) && v.name == variable.name }
            error(node, "redefinition of global variable #{variable.name[1]}\n")
          end
          @variables.unshift(variable)
        end

        def template(node)
          template = Template.new
          template.style = self
          template.element = node
          template.inherited = inherited_namespaces(node)
          if (mode = node._attr_ns("mode", nil)&._value)
            template.mode = qname(node, mode) or return @log.errors += 1
          end
          template.match = node._attr_ns("match", nil)&._value
          priority = node._attr_ns("priority", nil)&._value
          template.priority = XPath::Values.parse_number(priority) if priority
          if (name = node._attr_ns("name", nil)&._value)
            uri, local = qname(node, name) || (return @log.errors += 1)
            unless local.match?(Chars::NCNAME_ONLY)
              return error(node, "xsl:template : error invalid name '#{local}'\n")
            end

            template.name = local
            template.uri = uri
          end
          template.params, template.content = @compiler.template_content(node)
          add_template(template, template.mode)
        end

        # Namespaces that literal result elements at the top of a template bring along
        def inherited_namespaces(node)
          found = {}
          while node && node._type == T_ELEMENT
            node._nsdefs&.each do |ns|
              next if ns._href == NAMESPACE || @excluded.include?(ns._href)
              next if ns._prefix && @extensions.key?(ns._prefix)

              found[ns._prefix] ||= ns._href
            end
            node = node._parent
          end
          found.empty? ? nil : found
        end

        def add_template(template, mode)
          template.position = @templates.length
          @templates << template
          if template.name
            key = [template.uri, template.name]
            if @named.key?(key)
              return error(template.element, "xsl:template: error duplicate name '#{template.name}'\n")
            end

            @named[key] = template
          end
          if template.match.nil?
            return if template.name

            return error(template.element, "xsl:template: need to specify match or name attribute\n")
          end

          element = template.element
          scope = element._type == T_ELEMENT ? namespaces(element) : { "xml" => XML_NS }
          element = element._type == T_ELEMENT ? element : element._root
          Pattern.compile(template.match, element, scope, @log)&.each do |alternative|
            alternative.priority = template.priority if template.priority
            alternative.template = template
            @rules[mode].add(alternative)
          end
        end

        # --- attribute sets -----------------------------------------------------------------------

        def attribute_set(node)
          name = node._attr_ns("name", nil)&._value
          return @log.compile_message("xsl:attribute-set : name is missing\n") if name.nil? || name.empty?
          unless XSLT.valid_qname?(name)
            return error(node, "xsl:attribute-set : The name '#{name}' is not a valid QName.\n")
          end

          key = qname(node, name, silent: true)
          return error(node, "xsl:attribute-set : No namespace found for QName '#{name}'\n") if key.nil?

          set = @attribute_sets[key] ||= AttributeSet.new([], [], nil)
          node._each_child do |child|
            if child._type != T_ELEMENT
              @log.warning(child, "xsl:attribute-set : child of unexpected type\n")
            elsif !XSLT.element?(child)
              @log.warning(child, "xsl:attribute-set : unexpected child #{child._name}\n")
            elsif child._name != "attribute"
              @log.warning(child, "xsl:attribute-set : unexpected child xsl:#{child._name}\n")
            elsif (instruction = @compiler.instruction(child))
              set.attributes << instruction
            end
          end
          node._attr_ns("use-attribute-sets", nil)&._value&.split(/[ \t\r\n]+/)&.each do |used|
            next if used.empty?
            unless XSLT.valid_qname?(used)
              return error(node, "xsl:attribute-set : The name '#{used}' in use-attribute-sets is not a valid QName.\n")
            end

            resolved = qname(node, used, silent: true)
            if resolved.nil?
              return error(node, "xsl:attribute-set : No namespace found for QName '#{used}' in use-attribute-sets\n")
            end

            set.uses << resolved unless set.uses.include?(resolved)
          end
        end

        def resolve_attribute_sets
          resolved = {}
          chain.each_with_index do |style, i|
            style.attribute_sets.each do |key, set|
              next if resolved.key?(key)

              resolve_attribute_set(set, key, i, 1)
              resolved[key] = set
            end
          end
          @attribute_sets = resolved
        end

        def resolve_attribute_set(set, key, index, depth)
          return if set.state == :resolved
          if set.state == :resolving
            error(nil, "xsl:attribute-set : use-attribute-sets recursion detected on #{key[1]}\n")
            set.state = :resolved
            return
          end
          if depth > 100
            error(nil, "xsl:attribute-set : use-attribute-sets maximum recursion depth exceeded on #{key[1]}\n")
            return
          end

          set.state = :resolving
          merge_used_sets(set, depth)
          chain[(index + 1)..].each do |style|
            other = style.attribute_sets[key] or next
            merge_used_sets(other, depth)
            merge_attributes(set, other)
          end
          set.state = :resolved
        end

        def merge_used_sets(set, depth)
          uses = set.uses
          set.uses = []
          uses.each do |use|
            index = chain.index { |style| style.attribute_sets.key?(use) } or next
            other = chain[index].attribute_sets[use]
            resolve_attribute_set(other, use, index, depth + 1)
            merge_attributes(set, other)
          end
        end

        def merge_attributes(set, other)
          other.attributes.each do |attribute|
            set.attributes << attribute unless set.attributes.any? { |a| a.identity == attribute.identity }
          end
        end
      end

      # The match patterns of one mode, arranged so that few of them have to be tried.
      class Rules
        def initialize
          @named = {}
          @lists = Hash.new { |h, k| h[k] = [] }
        end

        def keyed?
          @lists.key?(:key)
        end

        def add(alternative)
          step = alternative.steps[0]
          list = case step.kind
          when :element, :attribute, :pi
            if step.name then @named[step.name] ||= []
            else @lists[step.kind]
            end
          when :id, :namespace, :any_element, :node then @lists[:element]
          else @lists[step.kind]
          end
          index = list.index { |a| a.priority <= alternative.priority } || list.length
          list.insert(index, alternative)
        end

        # The best alternative for +node+, or nil
        def find(node, transformer)
          best = nil
          case node._type
          when T_ELEMENT
            best = first(@named[node._name], node, transformer, nil)
            best = first(@lists[:element], node, transformer, best) if @lists.key?(:element)
          when T_ATTRIBUTE
            best = first(@named[node._name], node, transformer, nil)
            best = first(@lists[:attribute], node, transformer, best)
          when T_PI
            best = first(@named[node._name], node, transformer, nil)
            best = first(@lists[:pi], node, transformer, best)
            best = first(@lists[:element], node, transformer, best)
          when T_TEXT, T_CDATA
            best = first(@lists[:text], node, transformer, nil)
            best = first(@lists[:element], node, transformer, best) if @lists.key?(:element)
          when T_COMMENT
            best = first(@lists[:comment], node, transformer, nil)
            best = first(@lists[:element], node, transformer, best)
          when T_DOCUMENT, T_HTML_DOCUMENT
            best = first(@lists[:root], node, transformer, nil)
            best = first(@lists[:element], node, transformer, best)
          end
          @lists.key?(:key) ? first(@lists[:key], node, transformer, best) : best
        end

        private

        def first(list, node, transformer, best)
          return best if list.nil?

          i = 0
          while (alternative = list[i])
            i += 1
            if best && (alternative.priority < best.priority || (alternative.priority == best.priority &&
                alternative.template.position <= best.template.position))
              return best
            end
            return alternative if alternative.match?(node, transformer)
          end
          best
        end
      end

      # Documents named by a stylesheet
      module Documents
        class << self
          def options
            ParseFlags::RECOVER | ParseFlags::NOENT | ParseFlags::DTDLOAD | ParseFlags::DTDATTR | ParseFlags::NOCDATA |
              ParseFlags::BIG_LINES | ParseFlags::NONET
          end

          def parse(uri, log = nil)
            bytes, _, message = ExternalLoader.fetch(uri, options)
            if bytes.nil?
              log&.compile_message("I/O warning : #{message}\n")
              return
            end
            doc = TreeBuilder.parse_document(XML::Document, bytes, uri, nil, options)
            doc if doc._root
          rescue XML::SyntaxError
            nil
          end
        end
      end
    end
  end
end
