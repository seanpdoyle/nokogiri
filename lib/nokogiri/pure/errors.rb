# frozen_string_literal: true

module Nokogiri
  module Pure
    WARNING = 1
    ERROR = 2
    FATAL = 3

    # Error domains, as reported by XML::SyntaxError#domain
    module Domain
      PARSER = 1
      NAMESPACE = 3
      DTD = 4
      HTML = 5
      IO = 8
      XINCLUDE = 11
      XPATH = 12
      SCHEMASP = 16
      SCHEMASV = 17
      RELAXNGP = 18
      RELAXNGV = 19
      VALID = 23
      XSLT = 22
    end

    # XML::SyntaxError#to_s adds the position to the message.
    class << self
      # The message alone, without the location that SyntaxError#to_s adds
      def raw_message(error)
        Exception.instance_method(:to_s).bind_call(error)
      end
    end

    class << self
      def error(message, domain:, code:, level: ERROR, line: 0, column: 0, file: nil, path: nil,
        str1: nil, str2: nil, str3: nil, int1: 0, klass: XML::SyntaxError)
        err = klass.new(message)
        err._setup(domain, code, level, file, line, path, str1, str2, str3, int1, column)
        err
      end

      # Raise what the native bindings raise when a parse yields nothing at all.
      def raise_aggregate(errors, fallback)
        raise XML::SyntaxError.aggregate(errors) || RuntimeError.new(fallback)
      end
    end
  end

  module XML
    class SyntaxError
      def _setup(domain, code, level, file, line, path, str1, str2, str3, int1, column)
        @domain = domain
        @code = code
        @level = level
        @file = file
        @line = line
        @path = path
        @str1 = str1
        @str2 = str2
        @str3 = str3
        @int1 = int1
        @column = column
      end
    end
  end
end
