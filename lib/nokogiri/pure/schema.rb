# frozen_string_literal: true

module Nokogiri
  module Pure
    # What XML::Schema and XML::RelaxNG have in common
    module SchemaLoader
      private

      def load_schema(document, parse_options)
        unless document.is_a?(XML::Node)
          raise TypeError, "expected parameter to be a Nokogiri::XML::Document, received #{document.class}"
        end

        parse_options ||= XML::ParseOptions::DEFAULT_SCHEMA
        definitions, errors = yield(document.document, parse_options.to_i)
        raise(XML::SyntaxError.aggregate(errors) || "Could not parse document") if definitions.nil?

        schema = allocate_schema
        schema.instance_variable_set(:@definitions, definitions)
        schema.instance_variable_set(:@errors, errors)
        schema.instance_variable_set(:@parse_options, parse_options)
        schema
      end

      def allocate_schema = Class.instance_method(:allocate).bind_call(self)
    end
  end

  module XML
    class Schema
      extend Pure::SchemaLoader

      class << self
        def from_document(document, parse_options = nil)
          if document.is_a?(XML::Node) && !document.is_a?(XML::Document)
            warn(
              "Passing a Node as the first parameter to Schema.from_document is deprecated. Please pass a Document instead. " \
                "This will become an error in Nokogiri v1.17.0.",
              uplevel: 1, category: :deprecated,
            )
          end
          load_schema(document, parse_options) do |doc, options|
            compiler = Pure::XSD::Compiler.new(options)
            [compiler.compile(doc), compiler.errors]
          end
        end

        undef_method :allocate
      end

      private

      def validate_document(document)
        Pure::XSD::Validator.new(@definitions).validate(document)
      end

      def validate_file(filename)
        filename = Pure.cstr(filename)
        bytes, code, message = Pure::ExternalLoader.fetch(filename, 0)
        return [Pure.error(message, domain: Pure::Domain::IO, code: code, level: Pure::WARNING)] if bytes.nil?

        document = Pure::TreeBuilder.parse_document(XML::Document, bytes, filename, nil, Pure::ParseFlags::NOENT | Pure::ParseFlags::RECOVER)
        fatal = document.errors.select { |error| error.level == Pure::FATAL }
        return fatal unless fatal.empty?

        Pure::XSD::Validator.new(@definitions, located: false).validate(document)
      end
    end
  end
end
