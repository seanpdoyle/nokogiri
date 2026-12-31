# frozen_string_literal: true

# A pure-Ruby implementation of the native half of Nokogiri.
#
# This file is loaded by "nokogiri/extension" instead of the compiled extension when
# NOKOGIRI_ENGINE=ruby is set. It defines the same classes and methods that the C extension defines
# (and only those), so everything under lib/nokogiri that is shared between CRuby and JRuby works
# without modification.
#
# The engine deliberately declares the libxml2 and libxslt versions whose *behavior* it aims to
# match. Applications (and Nokogiri's own test suite) use `Nokogiri.uses_libxml?` to branch on
# behavior, so claiming anything else would silently select the wrong expectations. The engine
# actually in use is available as `Nokogiri::VERSION_INFO["nokogiri"]["engine"]`.

require "stringio"

module Nokogiri
  ENGINE = "ruby"

  LIBXML_COMPILED_VERSION = "2.14.6"
  LIBXML_LOADED_VERSION = "21406"
  LIBXSLT_COMPILED_VERSION = "1.1.43"
  LIBXSLT_LOADED_VERSION = "10143"
  LIBXML_MEMORY_MANAGEMENT = "ruby"
  PACKAGED_LIBRARIES = true
  PRECOMPILED_LIBRARIES = false
  LIBXML2_PATCHES = [
    "0001-Remove-script-macro-support.patch",
    "0002-Update-entities-to-remove-handling-of-ssi.patch",
    "0009-allow-wildcard-namespaces.patch",
  ].freeze
  LIBXSLT_PATCHES = [].freeze
  LIBXML_ICONV_ENABLED = true
  LIBXML_ZLIB_ENABLED = false
  LIBXML_HTTP_ENABLED = false
  LIBXSLT_DATETIME_ENABLED = true
  OTHER_LIBRARY_VERSIONS = "libgumbo:1.0.0-nokogiri"

  class SyntaxError < StandardError; end

  module Gumbo; end

  module HTML4
    module SAX; end
  end

  module HTML5; end

  module XML
    class SyntaxError < Nokogiri::SyntaxError; end

    module SAX; end

    module XPath
      class SyntaxError < Nokogiri::XML::SyntaxError; end
    end
  end

  module XSLT; end

  module Pure; end

  module Test
    # The C extension uses this to prove that it restores libxml2's process-global error handler.
    # This engine has no global error state, so the handler is kept only for API compatibility.
    def self.__foreign_error_handler(&block)
      Ractor.current[:nokogiri_foreign_error_handler] = block
      nil
    end
  end
end

require_relative "pure/encoding"
require_relative "pure/dom"
require_relative "pure/decls"
require_relative "pure/node_set"
require_relative "pure/errors"
require_relative "pure/serializer"
require_relative "pure/xml_parser"
require_relative "pure/tree_builder"
require_relative "pure/sax"
require_relative "pure/reader"
require_relative "pure/html4"
require_relative "pure/html5"
require_relative "pure/xpath"
require_relative "pure/c14n"
require_relative "pure/xinclude"
require_relative "pure/dtd_validator"
require_relative "pure/xsd_types"
require_relative "pure/xsd_compiler"
require_relative "pure/xsd_content_model"
require_relative "pure/xsd_validator"
require_relative "pure/schema"
require_relative "pure/relax_ng_patterns"
require_relative "pure/relax_ng_compiler"
require_relative "pure/relax_ng"
require_relative "pure/xslt_patterns"
require_relative "pure/xslt_stylesheet"
require_relative "pure/xslt_instructions"
require_relative "pure/xslt_numbers"
require_relative "pure/xslt_output"
require_relative "pure/xslt_transformer"
require_relative "pure/exslt_dates"
require_relative "pure/exslt"
require_relative "pure/xslt_functions"
require_relative "pure/xslt"
