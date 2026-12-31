# frozen_string_literal: true

module Nokogiri
  module Pure
    # RFC 3986, as far as an XML processor needs it.
    module URIs
      PCHAR = /[A-Za-z0-9\-._~!$&'()*+,;=:@]|%\h\h/
      VALID = %r{
        \A
        (?:[A-Za-z][A-Za-z0-9+.\-]*:)?
        (?://(?:(?:[A-Za-z0-9\-._~!$&'()*+,;=:]|%\h\h)*@)?(?:\[[\h:.]+\]|(?:[A-Za-z0-9\-._~!$&'()*+,;=]|%\h\h)*)(?::\d*)?(?=[/?\#]|\z))?
        (?:#{PCHAR}|/)*
        (?:\?(?:#{PCHAR}|[/?])*)?
        (?:\#(?:#{PCHAR}|[/?\[\]\#])*)?
        \z
      }x
      PARTS = %r{\A(?:([A-Za-z][A-Za-z0-9+.\-]*):)?(?://([^/?#]*))?([^?#]*)(?:\?([^#]*))?(?:#(.*))?\z}m

      class << self
        def valid?(str)
          return true if str.match?(/\A[A-Za-z][A-Za-z0-9+.\-]*:[A-Za-z0-9\-._~\/:]*\z/) && !str.include?("[")

          str.match?(VALID)
        end

        def absolute?(str)
          str.match?(/\A[A-Za-z][A-Za-z0-9+.\-]*:/)
        end

        # Section 5.2.2, reference resolution. A base without a scheme is treated as a file path.
        def join(reference, base)
          return reference if base.nil? || base.empty?

          r_scheme, r_auth, r_path, r_query, r_frag = PARTS.match(reference).captures
          return reference if r_scheme

          scheme, auth, path, query, = PARTS.match(base).captures
          if r_auth
            auth = r_auth
            path = remove_dots(r_path)
            query = r_query
          elsif r_path.empty?
            query = r_query if r_query
          else
            path = if r_path.start_with?("/")
              remove_dots(r_path)
            elsif auth && path.empty?
              remove_dots("/#{r_path}")
            else
              remove_dots(path[0..(path.rindex("/") || -path.length - 1)].to_s + r_path)
            end
            query = r_query
          end
          result = +""
          result << scheme << ":" if scheme
          result << "//" << auth if auth
          result << path
          result << "?" << query if query
          result << "#" << r_frag if r_frag
          result
        end

        def remove_dots(path)
          return path unless path.include?(".")

          absolute = path.start_with?("/")
          out = []
          segments = path.split("/", -1)
          segments.shift if absolute
          segments.each_with_index do |seg, i|
            last = i == segments.length - 1
            case seg
            when "." then out << "" if last
            when ".."
              if out.empty? || out.last == ".."
                out << ".." unless absolute
              else
                out.pop
              end
              out << "" if last && !out.empty?
            else out << seg
            end
          end
          (absolute ? "/" : "") + out.join("/")
        end

        def to_path(uri)
          return unless (match = uri.match(%r{\A(?:file:(?://(?:localhost)?(?=/))?)?([^:]*(?:/.*)?)\z}m))

          path = match[1].sub(/[?#].*\z/m, "")
          path.include?("%") ? path.gsub(/%(\h\h)/) { Regexp.last_match(1).hex.chr }.force_encoding(Encoding::UTF_8) : path
        end
      end
    end

    # Fetches external DTDs, entities, stylesheets and schemas from the local file system.
    # Like the packaged libxml2, this engine has no HTTP client.
    module ExternalLoader
      class << self
        # The text of the resource, or nil after reporting a problem to +parser+.
        def load(parser, reference, base)
          uri = URIs.join(reference, base)
          bytes, code, message = fetch(uri, parser.options)
          if bytes.nil?
            parser.report(code == 1543 ? ERROR : WARNING, code, message, domain: Domain::IO, str1: uri)
            return
          end
          DecodedInput.new(bytes)
        end

        # Returns [bytes] or [nil, code, message]
        def fetch(uri, options)
          if uri.match?(/\A(?:https?|ftp):/i)
            if options & ParseFlags::NONET != 0
              return [nil, 1543, "failed to load \"#{uri}\": Attempt to load network entity"]
            end

            return [nil, 1524, "failed to load \"#{uri}\": No such file or directory"]
          end
          path = URIs.to_path(uri) || uri
          path = uri if !File.file?(path) && File.file?(uri)
          return [nil, 1524, "failed to load \"#{uri}\": No such file or directory"] unless File.file?(path)

          [File.binread(path)]
        rescue SystemCallError => e
          [nil, 1524, "failed to load \"#{uri}\": #{e.message[/\A[^@]+/].strip}"]
        end
      end
    end
  end
end
