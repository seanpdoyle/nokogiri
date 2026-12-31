# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # Section 12: the functions that XSLT adds to XPath. Like all functions they are called with
      # the environment, the context node, position and size, and the arguments.
      module Functions
        INSTRUCTIONS = [
          "value-of", "apply-templates", "with-param", "copy", "copy-of", "if", "when", "choose", "for-each",
          "apply-imports", "attribute", "element", "text", "sort", "comment", "number", "processing-instruction",
          "call-template", "param", "variable", "otherwise", "message", "decimal-format", "fallback", "document",
        ].to_h { |name| [name, true] }.freeze

        V = XPath::Values

        class << self
          def install(transformer)
            functions = TABLE
            custom = EXSLT.declared(transformer).merge!(registered(transformer)) { |_, a, b| a.merge(b) }
            unless custom.empty?
              functions = functions.merge(custom) { |_, a, b| a.merge(b) }
            end
            transformer.env.functions = functions
          end

          # Functions of the classes given to Nokogiri::XSLT.register
          def registered(transformer)
            modules = Nokogiri::XSLT._modules
            return {} if modules.empty?

            uris = transformer.style.chain.flat_map { |style| style.extensions.values }.uniq
            uris.select { |uri| modules.key?(uri) }.to_h do |uri|
              klass = modules[uri]
              receiver = klass.new
              functions = klass.instance_methods(false).to_h do |name|
                [name.to_s, lambda { |env, _n, _p, _s, *args|
                  XPath.call_ruby(env, receiver, name, args)
                },]
              end
              [uri, functions]
            end
          end

          # Report a problem that has no XPath message of its own.
          def fail!(env, message)
            env.host.error(nil, message)
            raise Transformer::Reported
          end

          def document(env, *args)
            fail!(env, "document() : invalid number of args #{args.length}\n") unless args.length.between?(1, 2)

            object, context = args
            if args.length == 2 && !context.is_a?(Array)
              fail!(env, "document() : invalid arg expecting a nodeset\n")
            end
            if object.is_a?(Array)
              nodes = object.flat_map { |node| load(env, V.string_value(node), context ? context.first : node) }
              return nodes.uniq(&:__id__)
            end
            load(env, V.string(object), context&.first)
          end

          def key(env, node, *args)
            fail!(env, "key() : expects two arguments\n") if args.length != 2

            name, value = args
            prefix, local = Pure.split_qname(V.string(name))
            if prefix && (uri = env.namespaces[prefix]).nil?
              env.host.error(nil, "key() : prefix #{prefix} is not bound\n")
            end
            doc = node._document
            return env.host.key(uri, local, V.string(value), doc) unless value.is_a?(Array)
            return env.host.key(uri, local, V.string_value(value[0]), doc) if value.length == 1

            nodes = value.flat_map { |n| env.host.key(uri, local, V.string_value(n), doc) }
            XPath::Order.sort(nodes.uniq(&:__id__), env.mixed)
          end

          def format_number(env, *args)
            raise XPath::Failure, 1212 unless args.length.between?(2, 3)

            style = env.host.style
            if args.length == 3
              name = V.string(args[2])
              prefix, local = Pure.split_qname(name)
              if prefix && (uri = env.namespaces[prefix]).nil?
                env.host.error(nil, "format-number : No namespace found for QName '#{name}'\n")
              else
                symbols = style.decimal_format(uri, local)
              end
              if symbols.nil?
                env.host.error(nil, "format-number() : undeclared decimal format '#{name}'\n")
                raise XPath::Failure, 1223
              end
            end
            picture = V.string(args[1])
            if picture.empty?
              env.host.error(nil, "xsltFormatNumberConversion : Invalid format (0-length)\n")
            end
            NumberFormat.format(V.number(args[0]), picture, symbols || style.decimal_format(nil, nil)) do
              env.host.message(
                "error\nxsltFormatNumberConversion : error in format string '#{picture}', using default\n",
              )
            end
          end

          def generate_id(env, node, *args)
            case args.length
            when 0 then nil
            when 1
              fail!(env, "generate-id() : invalid arg expecting a node-set\n") unless args[0].is_a?(Array)
              node = args[0].first
              return "" if node.nil?
            else fail!(env, "generate-id() : invalid number of args #{args.length}\n")
            end
            return "id#{env.host.generate_id(node)}" unless node._type == 18

            "id#{env.host.generate_id(node._parent)}ns#{node._name.unpack1("H*").upcase}"
          end

          def system_property(env, *args)
            fail!(env, "system-property() : expects one string arg\n") if args.length != 1
            fail!(env, "system-property() : invalid arg expecting a string\n") unless args[0].is_a?(String)

            prefix, name = Pure.split_qname(args[0])
            return "" if prefix.nil?

            uri = env.namespaces[prefix]
            env.host.error(nil, "system-property() : prefix #{prefix} is not bound\n") if uri.nil?
            return "" unless uri == NAMESPACE

            case name
            when "version" then "1.0"
            when "vendor" then "libxslt"
            when "vendor-url" then "http://xmlsoft.org/XSLT/"
            else ""
            end
          end

          def element_available(env, *args)
            fail!(env, "element-available() : expects one string arg\n") if args.length != 1
            fail!(env, "element-available() : invalid arg expecting a string\n") unless args[0].is_a?(String)

            prefix, name = Pure.split_qname(args[0])
            uri = prefix ? env.namespaces[prefix] : env.host.instruction&._find_ns(nil)&._href
            if prefix && uri.nil?
              env.host.error(nil, "element-available() : prefix #{prefix} is not bound\n")
            end
            return INSTRUCTIONS.key?(name) if uri == NAMESPACE

            (uri == EXSLT::FUNC && name == "result") || (uri == EXSLT::LIBXSLT && name == "debug") ||
              (!uri.nil? && Compiler::DOCUMENT_ELEMENTS[uri] == name)
          end

          def function_available(env, *args)
            fail!(env, "function-available() : expects one string arg\n") if args.length != 1
            fail!(env, "function-available() : invalid arg expecting a string\n") unless args[0].is_a?(String)

            prefix, name = Pure.split_qname(args[0])
            return XPath::CORE.key?(name) || TABLE[nil].key?(name) if prefix.nil?

            uri = env.namespaces[prefix]
            env.host.error(nil, "function-available() : prefix #{prefix} is not bound\n") if uri.nil?
            !env.function(uri, name).nil?
          end

          private

          def load(env, reference, node)
            unless URIs.valid?(reference)
              env.host.error(nil, "document() : failed to parse URI '#{reference}'\n")
              return []
            end

            reference, fragment = reference.split("#", 2)
            reference ||= ""
            node = node._parent if node && [T_ATTRIBUTE, T_PI, 18].include?(node._type)
            base = XInclude.base_uri(node || env.host.instruction)
            uri = (base && !base.empty?) ? URIs.join(reference, base) : reference
            stylesheet = env.host.style.doc
            doc = env.host.load(uri)
            doc = stylesheet if doc.nil? && uri == stylesheet._url
            return [] if doc.nil?

            fragment ? pointer(env, doc, fragment) : [doc]
          end

          def pointer(env, doc, fragment)
            nodes = XInclude.pointer(fragment, doc)
            return nodes if nodes.is_a?(Array)

            env.host.error(nil, "document() : XPointer does not select a node set: ##{fragment}\n")
            []
          rescue XPath::Failure, XML::XPath::SyntaxError
            []
          end
        end

        TABLE = Ractor.make_shareable({
          nil => {
            "current" => lambda { |env, _n, _p, _s, *args|
              fail!(env, "current() : function uses no argument\n") unless args.empty?
              [env.host.node]
            },
            "document" => ->(env, _n, _p, _s, *args) { document(env, *args) },
            "key" => ->(env, node, _p, _s, *args) { key(env, node, *args) },
            "format-number" => ->(env, _n, _p, _s, *args) { format_number(env, *args) },
            "generate-id" => ->(env, node, _p, _s, *args) { generate_id(env, node, *args) },
            "system-property" => ->(env, _n, _p, _s, *args) { system_property(env, *args) },
            "element-available" => ->(env, _n, _p, _s, *args) { element_available(env, *args) },
            "function-available" => ->(env, _n, _p, _s, *args) { function_available(env, *args) },
            "unparsed-entity-uri" => lambda { |env, node, _p, _s, *args|
              if args.length != 1
                env.host.message("unparsed-entity-uri() : expects one string arg\n")
                raise Transformer::Reported
              end
              node._document._entity(V.string(args[0]))&._uri || ""
            },
          },
          **EXSLT::FUNCTIONS,
        })
      end
    end
  end
end
