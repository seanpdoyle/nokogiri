# frozen_string_literal: true

module Nokogiri
  module XSLT
    @modules = {}.freeze

    class << self
      def register(uri, custom_handler_class)
        @modules = @modules.merge(uri => custom_handler_class).freeze
        self
      end

      def _modules
        @modules
      end
    end

    class Stylesheet
      class << self
        undef_method :allocate

        def parse_stylesheet_doc(document)
          raise TypeError, "wrong argument type #{Pure.describe(document)} (expected Document)" unless document.is_a?(XML::Document)

          style = Pure::XSLT::Style.new(document._copy_document)
          raise style.log.text unless style.compile

          stylesheet = Class.instance_method(:allocate).bind_call(self)
          stylesheet._style = style
          stylesheet
        end
      end

      attr_writer :_style

      def serialize(document)
        raise TypeError, "wrong argument type #{Pure.describe(document)} (expected Document)" unless document.is_a?(XML::Document)

        Pure::XSLT::Output.serialize(document, Pure::XSLT::Output::Settings.of(@_style))
      end

      def transform(document, params = [])
        unless document.is_a?(XML::Document)
          raise ArgumentError, "argument must be a Nokogiri::XML::Document"
        end

        params = params.to_a.flatten if params.is_a?(Hash)
        raise TypeError, "wrong argument type #{Pure.describe(params)} (expected Array)" unless params.is_a?(Array)

        params = params.map { |param| Pure.cstr(param) }
        document = document._copy_document if copy?(document)
        transformer = Pure::XSLT::Transformer.new(@_style, document)
        result = transformer.run(params)
        raise transformer.log.text unless transformer.log.text.empty?
        raise "could not perform xslt transform on document" if result.nil?

        result
      end

      private

      # xsl:strip-space removes nodes from the source document, but not if somebody has seen them.
      def copy?(document)
        return false if @_style.chain.all? { |s| s.strip_all.nil? && s.space.empty? }

        document._each_descendant { |node| return true if node._type == Pure::T_TEXT && node._exposed? && node.blank? }
        false
      end
    end
  end
end
