# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSLT
      # Section 16: creating the result document and turning it into a string
      module Output
        # version => public and system identifier
        HTML_DOCTYPES = Ractor.make_shareable({
          "5" => [nil, "about:legacy-compat"],
          "4.01frame" => ["-//W3C//DTD HTML 4.01 Frameset//EN", "http://www.w3.org/TR/1999/REC-html401-19991224/frameset.dtd"],
          "4.01strict" => ["-//W3C//DTD HTML 4.01//EN", "http://www.w3.org/TR/1999/REC-html401-19991224/strict.dtd"],
          "4.01trans" => ["-//W3C//DTD HTML 4.01 Transitional//EN", "http://www.w3.org/TR/1999/REC-html401-19991224/loose.dtd"],
          "4.01" => ["-//W3C//DTD HTML 4.01 Transitional//EN", "http://www.w3.org/TR/1999/REC-html401-19991224/loose.dtd"],
          "4.0strict" => ["-//W3C//DTD HTML 4.01//EN", "http://www.w3.org/TR/html4/strict.dtd"],
          "4.0trans" => ["-//W3C//DTD HTML 4.01 Transitional//EN", "http://www.w3.org/TR/html4/loose.dtd"],
          "4.0frame" => ["-//W3C//DTD HTML 4.01 Frameset//EN", "http://www.w3.org/TR/html4/frameset.dtd"],
          "4.0" => ["-//W3C//DTD HTML 4.01 Transitional//EN", "http://www.w3.org/TR/html4/loose.dtd"],
          "3.2" => ["-//W3C//DTD HTML 3.2//EN", nil],
        })

        HTML_DEFAULT = ["-//W3C//DTD HTML 4.0 Transitional//EN", "http://www.w3.org/TR/REC-html40/loose.dtd"].freeze

        # What xsl:output says, for one document
        Settings = Struct.new(*Style::OUTPUT) do
          def self.of(style)
            new(*Style::OUTPUT.map { |name| style.output(name) })
          end
        end

        class << self
          # The document that receives the result, nil if the output method is not supported
          def document(transformer)
            create(transformer, Settings.of(transformer.style), "xsltApplyStylesheetInternal", nil)
          end

          def finish(transformer, doc)
            finish_document(transformer, doc, Settings.of(transformer.style))
          end

          def cdata?(transformer, insert)
            elements = transformer.style.cdata
            return false unless elements && insert._type == T_ELEMENT && transformer.output._type == T_DOCUMENT

            elements.key?([insert._ns&._href, insert._name])
          end

          def serialize(doc, settings)
            return +"" if doc._first.nil? || (doc._first._type == T_DTD && doc._first._next.nil?)

            method = settings.method
            if settings.method_uri && method != "xhtml"
              raise "xsltSaveResultTo : unknown output method\n"
            end

            method ||= "html" if doc._type == T_HTML_DOCUMENT
            text = case method
            when "html" then html(doc, settings)
            when "text" then text(doc)
            else xml(doc, settings)
            end
            encode(text, settings.encoding)
          end

          # A part of the result that goes to a file of its own
          def write_document(transformer, element, href, values, content)
            settings = Settings.new
            transformer.style.log.compiling = false
            settings.version = values["version"]
            settings.encoding = values["encoding"]
            settings.doctype_system = values["doctype-system"]
            settings.doctype_public = values["doctype-public"]
            { "standalone" => :standalone=, "indent" => :indent=, "omit-xml-declaration" => :omit_declaration= }
              .each do |name, setter|
                case (value = values[name])
                when nil then nil
                when "yes" then settings.public_send(setter, true)
                when "no" then settings.public_send(setter, false)
                else transformer.error(element, "invalid value for #{name}: #{value}\n")
                end
              end
            if (method = values["method"])
              if ["xml", "html", "text"].include?(method) then settings.method = method
              else transformer.error(element, "invalid value for method: #{method}\n")
              end
            end
            inherited = Settings.of(transformer.style)
            [:method, :doctype_public, :doctype_system, :version, :encoding].each { |name| settings[name] ||= inherited[name] }

            doc = create(transformer, settings, "xsltDocumentElem", element) or return
            transformer.into(doc) { transformer.sequence(content) }
            finish_document(transformer, doc, settings)
            File.open(href, (values["append"] == "yes") ? "ab" : "wb") { |f| f.write(serialize(doc, settings).b) }
          rescue SystemCallError
            transformer.error(element, "xsltDocumentElem: unable to save to #{href}\n")
          end

          private

          def create(transformer, settings, function, element)
            method = settings.method
            method = nil if method == "xml"
            if method == "xhtml"
              transformer.error(element, "#{function}: unsupported method xhtml, using html\n")
              method = "html"
            end
            case method
            when "html"
              doc = XML::Document._blank(T_HTML_DOCUMENT)
              ids = doctype(settings)
              ids ||= HTML_DEFAULT if settings.version
              doc._create_int_subset("html", *ids) if ids
            when nil, "text"
              doc = XML::Document._blank
              doc._version = settings.version || "1.0"
            else
              return transformer.error(element, "#{function}: unsupported method (#{method})\n")
            end
            doc._encoding = settings.encoding if settings.encoding
            doc
          end

          def doctype(settings, defaults = true)
            ids = [settings.doctype_public, settings.doctype_system]
            return ids if ids.any?

            HTML_DOCTYPES[settings.version&.downcase] if defaults
          end

          def finish_document(_transformer, doc, settings)
            root = doc._root
            return doc if root.nil? || doc._type == T_HTML_DOCUMENT || settings.method == "text"

            name = root._ns&._prefix ? "#{root._ns._prefix}:#{root._name}" : root._name
            if settings.method.nil? && root._ns.nil? && root._name.casecmp?("html") && leading?(root)
              doc = to_html(doc)
              ids = doctype(settings)
            else
              ids = doctype(settings, false)
            end
            if ids
              dtd = doc._create_int_subset(name, *ids)
              first = doc._first
              doc._insert_before(dtd._detach || dtd, first) && doc._int_subset = dtd unless first.equal?(dtd)
            end
            doc
          end

          # Nothing but whitespace, comments and processing instructions come before +root+.
          def leading?(root)
            node = root
            while (node = node._prev)
              return false if node._type == T_ELEMENT || (node._type == T_TEXT && !XSLT.blank?(node))
            end
            true
          end

          def to_html(doc)
            html = XML::Document._blank(T_HTML_DOCUMENT)
            html._encoding = doc._encoding
            while (node = doc._first)
              node._detach
              node._set_document_deep(html)
              html._append(node)
            end
            html
          end

          def html(doc, settings)
            encoding = settings.encoding
            MetaCharset.set(doc, encoding || "UTF-8")
            HTML4Serializer.new(encoding || "UTF-8", settings.indent != false, (doc._type == T_HTML_DOCUMENT) ? doc : nil).run(doc)
          end

          def text(doc)
            out = +""
            doc._each_descendant { |node| out << node._content if node._type == T_TEXT }
            out
          end

          def xml(doc, settings)
            serializer = (Pure::Output.xhtml?(doc, 0) ? XHTMLSerializer : XMLSerializer)
              .new(settings.encoding || "UTF-8", settings.indent == true, "  ", 0)
            out = serializer.out
            unless settings.omit_declaration
              encoding = settings.encoding || doc._encoding
              out << '<?xml version="' << (doc._version || "1.0") << '"'
              out << ' encoding="' << encoding << '"' if encoding
              out << ' standalone="' << (settings.standalone ? "yes" : "no") << '"' unless settings.standalone.nil?
              out << "?>\n"
            end
            breaks = settings.indent != false
            doc._each_child do |child|
              serializer.run(child)
              out << "\n" if breaks && (child._type == T_DTD || (child._type == T_COMMENT && child._next))
            end
            out << "\n" if breaks
            out
          end

          def encode(text, encoding)
            target = encoding && Encodings.find(encoding)
            Pure::Output.transcode(text, encoding, target).force_encoding(Encoding::UTF_8)
          end
        end
      end
    end
  end
end
