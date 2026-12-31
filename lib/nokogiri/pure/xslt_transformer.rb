# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # Applies a compiled stylesheet to one document.
      class Transformer
        RAW = "textnoenc" # the name of text nodes that are not to be escaped (section 16.4)
        MAX_DEPTH = 3000
        MAX_VARIABLES = 15_000
        MAX_SORTS = 15
        # Templates can nest deeper than Ruby's own stack; from here on, use one fiber per this many.
        FIRST_FIBER = 80
        FIBER_INTERVAL = 25

        Global = Struct.new(:binding, :value, :state)

        attr_reader :style, :node, :position, :size, :insert, :output, :env, :instruction, :template, :log
        attr_accessor :result_slot

        def initialize(style, source)
          @style = style
          @source = source
          @log = Log.new
          @env = XPath::Env.new(source)
          @env.host = self
          @env.mixed = :documents
          @node = source
          @position = @size = 1
          @stopped = @failed = false
          @depth = 0
          @names = []
          @values = []
          @kinds = []
          @base = 0
          @globals = {}
          @mode = nil
          @rule = nil
          @template = nil
          @templates = []
          @keys = {}.compare_by_identity
          @key_depth = 0
          @ids = {}.compare_by_identity
          @positions = {}.compare_by_identity
          @node_ids = {}.compare_by_identity
          @documents = {}
          @documents[source._url] = source if source._url
          @keyed = style.chain.any?(&:keyed_rules?)
          Functions.install(self)
        end

        # The result document, or nil if there was an error. Messages are left in #log.
        def run(parameters)
          strip_space(@source)
          result = Output.document(self) or return
          @output = @insert = result
          user_parameters(parameters)
          evaluate_globals
          process(@source, nil)
          result = Output.finish(self, result)
          result unless @failed || @stopped
        end

        # --- errors -------------------------------------------------------------------------------

        def stopped?
          @stopped
        end

        def stop!
          @stopped = true
          nil
        end

        def message(text)
          @log.compile_message(text)
          nil
        end

        def error(element, text)
          @failed = true
          @log.report("runtime error", element || @instruction, text)
          nil
        end

        # --- expressions --------------------------------------------------------------------------

        # The value, or nil after an error
        def evaluate(expression, namespaces, node = @node, position = @position, size = @size)
          return if expression.nil?

          env = @env
          saved = env.namespaces
          doc = env.doc
          env.namespaces = namespaces
          env.doc = node._document
          expression.value(env, node, position, size)
        rescue XPath::Failure => e
          message("#{e.message}\n") unless e.is_a?(Reported)
          nil
        rescue SystemStackError
          message("#{XPath::MESSAGES[1226]}\n")
          nil
        ensure
          if env
            env.namespaces = saved
            env.doc = doc
          end
        end

        # An error that has been described already
        class Reported < XPath::Failure
          def initialize(code = 1212)
            super
          end
        end

        def boolean(expression, namespaces)
          value = evaluate(expression, namespaces)
          value.nil? ? nil : XPath::Values.boolean(value)
        end

        def string(expression, namespaces)
          value = evaluate(expression, namespaces)
          value.nil? ? stop! : XPath::Values.string(value)
        end

        def predicate(expression, namespaces, node, position, size, element = nil)
          saved = @node
          instruction = @instruction
          @instruction = element if element
          @node = node
          value = evaluate(expression, namespaces, node, position, size)
          case value
          when nil
            stop!
            false
          when Float then value == position
          else XPath::Values.boolean(value)
          end
        ensure
          @node = saved
          @instruction = instruction
        end

        def xpath_variable(uri, name)
          key = uri ? "{#{uri}}#{name}" : name
          i = @names.length
          while (i -= 1) >= @base
            return @values[i] if @names[i] == key
          end
          value = global(key)
          return value unless value.nil?

          error(nil, "Variable '#{key}' has not been declared.\n")
          raise XPath::Failure, 1205
        end

        def id?(node, id)
          (@ids[node._document] ||= XPath.id_index(node._document))[id].equal?(node)
        end

        # Position among the siblings that satisfy the same test, for all of them at once
        def sibling_positions(node, step)
          cache = @positions[step] ||= {}.compare_by_identity
          parent = node._parent
          (parent && cache[parent]) || begin
            n = 0
            positions = {}.compare_by_identity
            Pattern.siblings(node).each { |s| positions[s] = (n += 1) if step.test?(s, self) }
            entry = [positions, n]
            cache[parent] = entry if parent
            entry
          end
        end

        def generate_id(node)
          @node_ids[node] ||= @node_ids.length + 1
        end

        # --- variables ----------------------------------------------------------------------------

        # Name and value pairs supplied by the caller: values are expressions.
        def user_parameters(parameters)
          parameters.each_slice(2) do |name, source|
            break if source.nil?

            key = parameter_key(name)
            next if @style.variables.any? { |v| v.is_a?(Instructions::Variable) && v.key == key }

            if @globals.key?(key)
              error(nil, "Global parameter #{key[/[^}]*\z/]} already defined\n")
              next
            end
            expression = begin
              XPath.compile(source)
            rescue XPath::Failure => e
              message("#{e.message}\n")
            end
            value = evaluate(expression, { "xml" => XML_NS }.freeze, @source, 1, 1)
            if value.nil?
              @failed = true
              @log.report("runtime error", nil, "Evaluating user parameter #{key[/[^}]*\z/]} failed\n")
              stop!
              break
            end
            @globals[key] = Global.new(nil, value, :done)
          end
        end

        def parameter_key(name)
          return name if name.start_with?("{")

          prefix, local = Pure.split_qname(name)
          return name if prefix.nil?

          ns = @style.doc._root._find_ns(prefix)
          return "{#{ns._href}}#{local}" if ns

          error(nil, "user param : no namespace bound to prefix #{prefix}\n")
          local
        end

        def evaluate_globals
          @style.chain.each do |style|
            style.variables.reverse_each do |variable|
              if !@globals.key?(variable.key)
                @globals[variable.key] = Global.new(variable, nil, nil)
              elsif variable.is_a?(Instructions::Variable)
                other = @globals[variable.key].binding&.element
                if other && other._document.equal?(variable.element._document)
                  error(variable.element, "Global variable #{variable.name[1]} already defined\n")
                end
              end
            end
          end
          @globals.each_key.to_a.each { |key| global(key) }
        end

        def global(key)
          entry = @globals[key] or return
          return entry.value if entry.state == :done

          binding = entry.binding
          name = binding.name[1]
          return error(binding.element, "Recursive definition of #{name}\n") if entry.state == :computing

          entry.state = :computing
          saved = @instruction
          @instruction = binding.element
          value = if binding.select
            evaluate(binding.select, binding.namespaces, @source, 1, 1)
          elsif binding.content.empty? then ""
          else
            base = @base
            @base = @names.length
            begin
              fragment(binding.content)
            ensure
              @base = base
            end
          end
          if value.nil?
            error(binding.element, "Evaluating global variable #{name} failed\n")
            stop!
          end
          @instruction = saved
          entry.value = value
          entry.state = value.nil? ? nil : :done
          value
        end

        def declare(binding, kind)
          i = @names.length
          while (i -= 1) >= @base
            next unless @names[i] == binding.key
            return if kind == :parameter && @kinds[i] == :passed
            break if @kinds[i] == :passed

            label = (kind == :variable) ? "XSLT-variable: Redefinition of variable" : "XSLT-param: Redefinition of parameter"
            return error(binding.element, "#{label} '#{binding.name[1]}'.\n")
          end
          push(binding.key, binding_value(binding), kind)
        end

        def push(key, value, kind)
          @names << key
          @values << value
          @kinds << kind
        end

        # The value of a variable, or nil after an error
        def binding_value(binding)
          if binding.select
            value = evaluate(binding.select, binding.namespaces)
            if value.nil?
              error(binding.element, "Failed to evaluate the expression of variable '#{binding.name[1]}'.\n")
              stop!
            end
            value
          elsif binding.content.empty? then ""
          else
            fragment(binding.content)
          end
        end

        # key => value for the xsl:with-param elements of an instruction
        def parameters(list)
          return if list.empty?

          values = {}
          list.each do |parameter|
            break if @stopped

            @instruction = parameter.element
            values[parameter.key] = binding_value(parameter)
          end
          values
        end

        # Run instructions to build a tree of their own.
        def fragment(content)
          doc = XML::Document._blank
          fragment = Fragment.new
          fragment << doc
          output = @output
          insert = @insert
          @output = @insert = doc
          sequence(content)
          fragment
        ensure
          @output = output
          @insert = insert
        end

        # The text that the instructions produce, nil if there are none
        def content_string(content)
          return if content.empty?
          # by far the most common: a single value-of or text

          insert = @insert
          @insert = Pure.new_element("fake", @output)
          sequence(content)
          @insert._text_content
        ensure
          @insert = insert if insert
        end

        # --- control ------------------------------------------------------------------------------

        def sequence(content)
          return if @stopped || content.empty?
          if @depth >= MAX_DEPTH
            error(content[0].element, <<~MESSAGE)
              xsltApplySequenceConstructor: A potential infinite template recursion was detected.
              You can adjust xsltMaxDepth (--maxdepth) in order to raise the maximum number of nested template calls and variables/params (currently set to #{MAX_DEPTH}).
            MESSAGE
            trace
            return stop!
          end

          insert = @insert
          instruction = @instruction
          node = @node
          @depth += 1
          if @depth >= FIRST_FIBER && (@depth - FIRST_FIBER) % FIBER_INTERVAL == 0
            Fiber.new(blocking: Fiber.current.blocking?) { nested(content) }.resume
          else
            nested(content)
          end
        ensure
          if insert
            @depth -= 1
            @insert = insert
            @instruction = instruction
            @node = node
          end
        end

        # Like #sequence, for content that belongs to the same sequence as its parent
        def nested(content)
          variables = @names.length
          i = 0
          while (instruction = content[i])
            i += 1
            @instruction = instruction.element
            instruction.run(self)
            break if @stopped
          end
          forget(variables) if @names.length > variables
        end

        def forget(count)
          @names.slice!(count..)
          @values.slice!(count..)
          @kinds.slice!(count..)
        end

        def inside(element)
          insert = @insert
          @insert = element
          yield
        ensure
          @insert = insert
        end

        def with_mode(mode)
          saved = @mode
          @mode = mode
          yield
        ensure
          @mode = saved
        end

        def without_rule
          saved = @rule
          @rule = nil
          yield
        ensure
          @rule = saved
        end

        # Make each node the current node in turn.
        def each(nodes)
          node = @node
          position = @position
          size = @size
          @size = nodes.length
          i = 0
          while i < nodes.length
            @node = nodes[i]
            i += 1
            @position = i
            yield @node
          end
        ensure
          @node = node
          @position = position
          @size = size
        end

        def children(node)
          list = []
          return list if node._type == T_ATTRIBUTE || node._type == 18

          node._each_child { |c| list << c if real?(c) }
          list
        end

        def real?(node)
          case node._type
          when T_ELEMENT, T_TEXT, T_CDATA, T_PI, T_COMMENT, T_ATTRIBUTE, T_DOCUMENT, T_HTML_DOCUMENT, 18 then true
          else false
          end
        end

        # --- templates ----------------------------------------------------------------------------

        def named_template(uri, name)
          @style.chain.each { |style| (template = style.named[[uri, name]]) && (return template) }
          nil
        end

        def rule_for(node, imported_by = nil)
          chain = @style.chain
          chain = chain.drop(chain.index { |s| s.equal?(imported_by) } + 1) if imported_by
          chain.each do |style|
            rule = style.rules(@mode)&.find(node, self)
            return rule.template if rule
          end
          nil
        end

        def apply_all(nodes, parameters)
          each(nodes) { |node| process(node, parameters) }
        end

        # Apply the best matching rule to a node, which becomes the current one.
        def process(node, parameters)
          return if @stopped

          template = rule_for(node)
          saved = @node
          if template
            rule = @rule
            @rule = template
            begin
              @node = node
              apply(template, node, parameters)
            ensure
              @rule = rule
              @node = saved
            end
          else
            begin
              @node = node
              built_in(node, parameters)
            ensure
              @node = saved
            end
          end
        end

        def apply(template, node, parameters)
          return if @stopped || (template.content.empty? && template.params.empty?)
          if @names.length >= MAX_VARIABLES
            error(template.element, <<~MESSAGE)
              xsltApplyXSLTTemplate: A potential infinite template recursion was detected.
              You can adjust maxTemplateVars (--maxvars) in order to raise the maximum number of variables/params (currently set to #{MAX_VARIABLES}).
            MESSAGE
            trace
            return stop!
          end

          base = @base
          @base = @names.length
          saved = @node
          @node = node
          previous = @template
          @template = template
          @templates.push(template)
          template.params.each do |parameter|
            if parameters&.key?(parameter.key)
              push(parameter.key, parameters[parameter.key], :passed)
            else
              @instruction = parameter.element
              declare(parameter, :parameter)
            end
          end
          sequence(template.content)
        ensure
          if base
            @templates.pop
            @template = previous
            @node = saved
            forget(@base) if @names.length > @base
            @base = base
          end
        end

        def apply_imports(element)
          if @rule.nil?
            return error(element, "It is an error to call 'apply-imports' when there's no current template rule.\n")
          end

          template = rule_for(@node, @rule.style)
          return built_in(@node, nil) unless template

          saved = @rule
          @rule = template
          begin
            apply(template, @node, nil)
          ensure
            @rule = saved
          end
        end

        # Section 5.8
        def built_in(node, parameters)
          return if @stopped

          case node._type
          when T_TEXT, T_CDATA then append_text(node._content, node._name == RAW, node._type == T_CDATA)
          when T_ATTRIBUTE then append_text(node._value, false)
          when T_ELEMENT, T_DOCUMENT, T_HTML_DOCUMENT
            if @depth >= MAX_DEPTH
              error(node, "xsltDefaultProcessOneNode: Maximum template depth exceeded.\nYou can adjust xsltMaxDepth " \
                "(--maxdepth) in order to raise the maximum number of nested template calls and variables/params " \
                "(currently set to #{MAX_DEPTH}).\n")
              return stop!
            end
            nodes = children(node)
            return if nodes.empty?

            @depth += 1
            begin
              if @depth >= FIRST_FIBER && (@depth - FIRST_FIBER) % FIBER_INTERVAL == 0
                Fiber.new(blocking: Fiber.current.blocking?) { apply_all(nodes, parameters) }.resume
              else
                apply_all(nodes, parameters)
              end
            ensure
              @depth -= 1
            end
          end
        end

        def fallback(content)
          found = content.grep(Instructions::Fallback)
          found.each { |f| sequence(f.content) }
          !found.empty?
        end

        def trace
          message("Templates:\n")
          @templates.last(15).reverse.each_with_index { |template, i| message("##{i} #{template.label} \n") }
          message("Variables:\n")
          @names.last(15).reverse.each_with_index { |name, i| message("##{i} #{name} \n") }
        end

        # --- sorting ------------------------------------------------------------------------------

        def sort(nodes, sorts)
          return nodes if nodes.length < 2
          if sorts.length > MAX_SORTS
            error(sorts[MAX_SORTS].element, "The number (#{MAX_SORTS}) of xsl:sort instructions exceeds the maximum " \
              "allowed by this processor's settings.\n")
            stop!
            return nodes
          end

          without_rule do
            keys = sorts.map { |sort| sort_keys(nodes, sort) }
            order = (0...nodes.length).to_a
            order.sort! do |a, b|
              result = 0
              keys.each do |values, descending|
                result = compare(values[a], values[b])
                result = -result if descending
                break if result != 0
              end
              (result == 0) ? a <=> b : result
            end
            order.map { |i| nodes[i] }
          end
        end

        def sort_keys(nodes, sort)
          number = sort.number?(self)
          descending = sort.descending?(self)
          collation = sort.collation(self)
          instruction = @instruction
          @instruction = sort.element
          values = []
          each(nodes) do
            value = evaluate(sort.select, sort.namespaces)
            stop! if value.nil?
            values << if value.nil? then nil
            elsif number then XPath::Values.number(value)
            else
              string = XPath::Values.string(value)
              collation ? Collation.key(string, collation) : string.b
            end
          end
          @instruction = instruction
          [values, descending]
        end

        def compare(a, b)
          return 0 if a.nil? && b.nil?
          return 1 if a.nil?
          return -1 if b.nil?

          if a.is_a?(Float)
            return b.nan? ? 0 : -1 if a.nan?
            return 1 if b.nan?
          end
          a <=> b
        end

        # --- keys ---------------------------------------------------------------------------------

        def key(uri, name, value, doc)
          tables = @keys[doc] ||= {}
          table = tables[[uri, name]] || build_key(doc, uri, name, tables)
          table[value] || []
        end

        def build_key(doc, uri, name, tables)
          definitions = @style.chain.flat_map(&:keys).select { |k| k.name == name && k.uri == uri }
          return tables[[uri, name]] = {} if definitions.empty?
          if @key_depth > @style.chain.sum { |s| s.keys.length }
            error(definitions[0].element, "Key definition for #{name} is recursive\n")
            stop!
            return {}
          end

          @key_depth += 1
          saved = [@node, @instruction]
          table = {}
          definitions.each do |definition|
            @node = doc
            @instruction = definition.element
            nodes = evaluate(definition.match, definition.namespaces, doc, 1, 1)
            unless nodes.is_a?(Array)
              problem = nodes.nil? ? "Failed to evaluate the 'match' expression." : "The 'match' expression did not evaluate to a node set."
              error(definition.element, "#{problem}\n")
              stop!
              break
            end
            nodes.each do |node|
              next unless real?(node)

              @node = node
              value = evaluate(definition.use, definition.namespaces, node, 1, 1)
              if value.nil?
                error(definition.element, "Failed to evaluate the 'use' expression.\n")
                stop!
                break
              end
              values = value.is_a?(Array) ? value.map { |n| XPath::Values.string_value(n) } : [XPath::Values.string(value)]
              values.uniq.each { |v| (table[v] ||= []) << node }
            end
          end
          if definitions.length > 1
            table.transform_values! { |list| XPath::Order.sort(list.uniq(&:__id__), @env.mixed) }
          end
          tables[[uri, name]] = table
        ensure
          if saved
            @key_depth -= 1
            @node, @instruction = saved
          end
        end

        # --- documents ----------------------------------------------------------------------------

        # The document at +uri+, nil if it cannot be loaded
        def load(uri)
          return @documents[uri] if @documents.key?(uri)

          doc = Documents.parse(uri, @log)
          strip_space(doc) if doc
          @documents[uri] = doc if doc
          doc
        end

        def strip_space(doc)
          return unless @style.chain.any? { |s| !s.strip_all.nil? || !s.space.empty? }

          Whitespace.strip(doc, @style.chain)
        end

        # --- building the result ------------------------------------------------------------------

        def append(node)
          @insert._append(node)
        end

        def append_element(name)
          element = Pure.new_element(name.dup, @output)
          @insert._append(element)
          element
        end

        def append_string(string, raw)
          append_text(string, raw) unless string.empty?
        end

        def append_text(string, raw, _cdata = false)
          insert = @insert
          last = insert._last
          if Output.cdata?(self, insert)
            return last._content << string if last && last._type == T_CDATA

            return insert._append(Pure.new_char_data(XML::CDATA, T_CDATA, string.dup, @output))
          end
          if last && last._type == T_TEXT && (last._name == RAW) == (raw ? true : false)
            last._content << string
            return
          end
          node = Pure.new_text(string.dup, @output)
          node._name = RAW if raw
          insert._append(node)
        end

        # Section 7.5. Yields the new element if there is content to be added.
        def shallow_copy(node, element)
          case node._type
          when T_TEXT, T_CDATA then append_text(node._content, node._name == RAW)
          when T_DOCUMENT, T_HTML_DOCUMENT then yield nil
          when T_ELEMENT
            copy = append_element(node._name)
            copy_declarations(copy, node)
            if (ns = node._ns)
              copy._ns = result_namespace(ns._href, ns._prefix, copy, node)
            else
              undeclare_default(copy, node)
            end
            inside(copy) { yield copy }
          when T_ATTRIBUTE then copy_attribute(node, element)
          when T_PI, T_COMMENT then append(node._copy(@output, 0))
          when 18 then copy_namespace(node, element)
          end
        end

        # Section 11.3
        def copy_of(node, element)
          case node._type
          when T_DOCUMENT, T_HTML_DOCUMENT then node._each_child { |c| copy_tree(c, element, false) }
          when T_ATTRIBUTE then copy_attribute(node, element)
          when 18 then copy_namespace(node, element)
          else copy_tree(node, element, false)
          end
        end

        def copy_tree(root, element, visited)
          node = root
          insert = @insert
          loop do
            copy = copy_node(node, element, visited || !node.equal?(root))
            if node._type == T_ELEMENT && node._first
              @insert = copy
              node = node._first
              next
            end
            until node.equal?(root) || node._next
              node = node._parent
              @insert = @insert._parent
            end
            break if node.equal?(root)

            node = node._next
          end
        ensure
          @insert = insert
        end

        def copy_node(node, element, visited)
          case node._type
          when T_TEXT then append_string(node._content, node._name == RAW)
          when T_CDATA then append_string(node._content, false)
          when T_PI, T_COMMENT, T_ENTITY_REF then append(node._copy(@output, 0))
          when T_ELEMENT
            copy = append_element(node._name)
            parent = node._parent
            if !visited && parent && parent._type == T_ELEMENT
              copy_scope(copy, node)
            elsif node._nsdefs
              copy_declarations(copy, node)
            end
            if (ns = node._ns)
              copy._ns ||= result_namespace(ns._href, ns._prefix, copy, element)
            else
              undeclare_default(copy, element)
            end
            copy_attributes(copy, node, element) if node._attrs
            copy
          end
        end

        def copy_scope(copy, node)
          insert = (@insert._type == T_ELEMENT) ? @insert : nil
          seen = {}
          current = node
          while current && current._type == T_ELEMENT
            current._nsdefs&.each do |ns|
              next if seen.key?(ns._prefix)

              seen[ns._prefix] = true
              existing = insert&._find_ns(ns._prefix)
              next if existing && existing._href == ns._href

              declared = copy._define_ns(ns._prefix, ns._href)
              copy._ns = declared if ns.equal?(node._ns)
            end
            current = current._parent
          end
        end

        def copy_declarations(copy, node)
          node._nsdefs&.each do |ns|
            existing = copy._find_ns(ns._prefix)
            copy._define_ns(ns._prefix, ns._href) unless existing && existing._href == ns._href
          end
        end

        def copy_attributes(copy, node, element)
          source = target = nil
          node._attrs.each do |attr|
            ns = attr._ns
            unless ns.equal?(source)
              source = ns
              target = ns && result_namespace(ns._href, ns._prefix, copy, element)
              return if ns && target.nil?
            end
            copy._add_attr(Pure.new_attr(attr._name.dup, attr._value.dup, @output, target))
          end
        end

        def copy_attribute(attr, element)
          target = @insert
          if target._type != T_ELEMENT
            return error(element, "Cannot add an attribute node to a non-element node.\n")
          end
          if target._first
            return error(element, "Attribute nodes must be added before any child nodes to an element.\n")
          end

          if (ns = attr._ns)
            copy_ns = result_namespace(ns._href, ns._prefix, target, element)
            if copy_ns.nil?
              error(element, "Namespace fixup error: Failed to acquire an in-scope namespace binding of the copied " \
                "attribute '{#{ns._href}}#{attr._name}'.\n")
            end
          end
          target._set_attr(attr._name.dup, copy_ns, attr._value.dup)
        end

        def copy_namespace(ns, element)
          target = @insert
          return if target._type != T_ELEMENT
          if target._first
            return error(element, "Namespace nodes must be added before any child nodes are added to an element.\n")
          end
          return if ns._prefix.nil? && target._ns.nil?
          return if ns._prefix == "xml"
          return if target._nsdefs&.any? { |d| d._prefix == ns._prefix }

          existing = target._find_ns(ns._prefix)
          target._define_ns(ns._prefix, ns._href) unless existing && existing._href == ns._href
        end

        # --- namespace fixup ----------------------------------------------------------------------

        # A declaration of +uri+ usable on +target+, preferably with the given prefix
        def result_namespace(uri, prefix, target, element)
          return undeclare_default(target, element, true) if prefix.nil? && (uri.nil? || uri.empty?)
          return @output._xml_ns if prefix == "xml"

          if (declared = target._nsdefs&.find { |ns| ns._prefix == prefix })
            return declared if declared._href == uri

            existing = target._find_ns_by_href(uri)
            return existing if existing
          elsif (parent = target._parent) && parent._type == T_ELEMENT
            ns = parent._ns
            return ns if ns && ns._prefix == prefix && ns._href == uri

            ns = parent._find_ns(prefix)
            return ns if ns && ns._href == uri
            if ns.nil? || target._attrs.nil? || target._attrs.none? { |a| a._ns && a._ns._prefix == prefix }
              return target._define_ns(prefix, uri)
            end

            existing = target._find_ns_by_href(uri)
            return existing if existing
          else
            return target._define_ns(prefix, uri)
          end

          counter = 1
          counter += 1 while target._find_ns("#{prefix || "ns"}_#{counter}")
          target._define_ns("#{prefix || "ns"}_#{counter}", uri)
        end

        # Make sure that an element without a namespace does not inherit a default one.
        def undeclare_default(target, element, always = false)
          parent = target._parent
          parent = nil unless parent && parent._type == T_ELEMENT
          return unless always || parent&._ns

          if (declared = target._nsdefs&.find { |ns| ns._prefix.nil? })
            return if declared._href.nil? || declared._href.empty?

            return error(element, "Namespace normalization error: Cannot undeclare the default namespace, since the " \
              "default namespace '#{declared._href}' is already declared on the result element '#{target._name}'.\n")
          end
          return unless parent && parent._ns

          ns = parent._find_ns(nil)
          target._define_ns(nil, "") if ns && ns._href && !ns._href.empty?
          nil
        end

        def alias_for(uri)
          @style.chain.each { |style| (target = style.aliases[uri]) && (return target) }
          nil
        end

        # Namespace for a name in the stylesheet, taking xsl:namespace-alias into account
        def literal_namespace(ns, target, element)
          uri = alias_for(ns._href)
          return result_namespace(nil, nil, target, element) if uri == Style::UNDEFINED

          result_namespace(uri || ns._href, ns._prefix, target, element)
        end

        def literal_namespaces(copy, element, declarations, ns, top)
          declarations&.each do |declaration|
            href = declaration._href
            existing = copy._find_ns(declaration._prefix)
            next if (existing && existing._href == href) || href == NAMESPACE

            uri = @style.aliases[href]
            copy._define_ns(declaration._prefix, uri || href) unless uri == Style::UNDEFINED
          end
          if ns then copy._ns = literal_namespace(ns, copy, element)
          else undeclare_default(copy, element)
          end
          return unless top && (inherited = @template&.inherited)

          inherited.each do |prefix, href|
            uri = alias_for(href)
            next if uri == Style::UNDEFINED

            uri ||= href
            existing = copy._find_ns(prefix)
            copy._define_ns(prefix, uri) unless existing && existing._href == uri
          end
          copy._ns = literal_namespace(ns, copy, element) if copy._ns
        end

        # --- attribute sets -----------------------------------------------------------------------

        def attribute_sets(names, element)
          names.split(/[ \t\r\n]+/).each do |name|
            next if name.empty?
            unless XSLT.valid_qname?(name)
              return error(element, "The name '#{name}' in use-attribute-sets is not a valid QName.\n")
            end

            prefix, local = Pure.split_qname(name)
            if prefix
              uri = element._find_ns(prefix)&._href or
                return error(element, "use-attribute-set : No namespace found for QName '#{name}'\n")
            end
            @style.attribute_sets[[uri, local]]&.attributes&.each { |attribute| attribute.run(self) }
          end
        end

        # Call a function declared with func:function.
        def call_function(function, name, args)
          if args.length > function.params.length
            message("#{name}: called with too many arguments\n")
            raise Reported
          end
          if @depth >= MAX_DEPTH
            error(nil, "exsltFuncFunctionFunction: Potentially infinite recursion detected in function #{name}.\n")
            stop!
            raise Reported
          end

          saved = [@base, @insert, @result_slot, @instruction]
          @depth += 1
          @base = @names.length
          @insert = Pure.new_element("fake", @output)
          slot = @result_slot = [nil, false]
          function.params.each_with_index do |parameter, i|
            push(parameter.key, (i < args.length) ? args[i] : binding_value(parameter), :parameter)
          end
          sequence(function.content)
          raise Reported if slot[1]

          if @insert._first
            message("#{name}: cannot write to result tree while executing a function\n")
            raise XPath::Failure, 1223
          end
          slot[0].nil? ? "" : slot[0]
        ensure
          if saved
            forget(@base) if @names.length > @base
            @base, @insert, @result_slot, @instruction = saved
            @depth -= 1
          end
        end

        def into(doc)
          output = @output
          insert = @insert
          @output = @insert = doc
          yield
        ensure
          @output = output
          @insert = insert
        end
      end

      # xsl:sort with a language: an approximation of the Unicode collation order, comparing letters
      # first, then accents, then case.
      module Collation
        class << self
          def key(string, order)
            decomposed = string.unicode_normalize(:nfd)
            letters = decomposed.gsub(/\p{M}/, "")
            text = letters.downcase
            primary = text.gsub(/[^\p{L}\p{N}]/, "")
            shape = letters.each_char.map { |c| ((c == c.downcase) == (order == :lower_first)) ? "0" : "1" }.join
            [class_key(primary), decomposed.downcase.scan(/\p{M}/).join, shape, text].join("\0")
          end

          private

          def class_key(text)
            text
          end
        end
      end

      # Section 3.4
      module Whitespace
        class << self
          def strip(doc, chain)
            root = doc._root or return
            decisions = {}
            strip_element(root, chain, decisions)
            root._each_descendant { |node| strip_element(node, chain, decisions) if node._type == T_ELEMENT }
          end

          private

          def strip_element(element, chain, decisions)
            return unless element._first

            key = [element._ns&._href, element._name]
            strip = decisions.fetch(key) { decisions[key] = decide(key, chain) }
            element._each_child { |c| c._detach if XSLT.blank?(c) } if strip
          end

          def decide(key, chain)
            uri, = key
            chain.each do |style|
              value = style.space[key]
              value = style.space[[uri, "*"]] if value.nil? && uri
              return value unless value.nil?
              return style.strip_all unless style.strip_all.nil?
            end
            false
          end
        end
      end
    end
  end
end
