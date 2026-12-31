# frozen_string_literal: true

module Nokogiri
  class EncodingHandler
    class << self
      undef_method :new
      undef_method :allocate

      def [](name)
        name = Pure.cstr(name)
        return unless Pure::Encodings.known?(name)

        canonical = Pure::Encodings::CANONICAL_NAMES[name.upcase] ||
          Pure::Encodings.aliases[name.upcase] || name
        handler = Class.instance_method(:allocate).bind_call(self)
        handler.instance_variable_set(:@name, canonical)
        handler
      end

      def delete(name)
        Pure::Encodings.update_aliases { |h| h.delete(Pure.cstr(name).upcase) } ? true : nil
      end

      def alias(from, to)
        from = Pure.cstr(from)
        to = Pure.cstr(to)
        Pure::Encodings.update_aliases { |h| h[to.upcase] = from.dup.freeze }
        to
      end

      def clear_aliases!
        Pure::Encodings.update_aliases(&:clear)
        self
      end
    end

    def name
      @name.dup
    end
  end

  module Pure
    # Maps XML/HTML encoding labels to Ruby encodings.
    module Encodings
      CANONICAL_NAMES = {
        "UTF-8" => "UTF-8",
        "UTF8" => "UTF-8",
        "ASCII" => "US-ASCII",
        "US-ASCII" => "US-ASCII",
      }.freeze

      LABELS = {
        "UTF-8" => Encoding::UTF_8,
        "UTF8" => Encoding::UTF_8,
        "UTF-16" => Encoding::UTF_16,
        "UTF16" => Encoding::UTF_16,
        "UTF-16LE" => Encoding::UTF_16LE,
        "UTF-16BE" => Encoding::UTF_16BE,
        "UTF-32" => Encoding::UTF_32,
        "UCS-4" => Encoding::UTF_32BE,
        "UCS4" => Encoding::UTF_32BE,
        "ISO-10646-UCS-4" => Encoding::UTF_32BE,
        "UCS-2" => Encoding::UTF_16BE,
        "UCS2" => Encoding::UTF_16BE,
        "ISO-10646-UCS-2" => Encoding::UTF_16BE,
        "ASCII" => Encoding::US_ASCII,
        "US-ASCII" => Encoding::US_ASCII,
        "LATIN1" => Encoding::ISO_8859_1,
        "LATIN-1" => Encoding::ISO_8859_1,
        "ISO-LATIN-1" => Encoding::ISO_8859_1,
        "ISO_8859-1" => Encoding::ISO_8859_1,
        "ISO-2022-JP" => Encoding::CP50221,
        "SHIFT_JIS" => Encoding::Windows_31J,
        "SHIFT-JIS" => Encoding::Windows_31J,
        "SJIS" => Encoding::Windows_31J,
        "X-SJIS" => Encoding::Windows_31J,
        "MS_KANJI" => Encoding::Windows_31J,
        "EUC-JP" => Encoding::EUC_JP,
        "X-EUC-JP" => Encoding::CP51932,
        "GB2312" => Encoding::GBK,
        "EUC-CN" => Encoding::GBK,
      }.freeze

      ALIASES_MUTEX = Mutex.new
      private_constant :ALIASES_MUTEX

      class << self
        # The alias table is process-wide. It is replaced rather than mutated so that readers in any
        # Ractor always see a frozen, shareable table.
        def aliases
          Pure.encoding_aliases
        end

        def update_aliases
          copy = aliases.dup
          result = yield(copy)
          Pure.replace_encoding_aliases(Ractor.make_shareable(copy))
          result
        end

        def known?(label)
          !find(label).nil?
        end

        # Ruby encoding for a label, or nil
        def find(label, depth = 0)
          key = label.upcase
          if depth < 8 && (target = aliases[key]) && target.upcase != key
            return find(target, depth + 1)
          end

          LABELS[key] || begin
            enc = Encoding.find(label)
            enc unless ["LOCALE", "EXTERNAL", "FILESYSTEM", "INTERNAL", "BINARY", "ASCII-8BIT", "HTML"].include?(key)
          rescue ArgumentError
            nil
          end
        end

        # Look at the first bytes the way appendix F of the XML specification describes.
        # Returns [label, encoding, bom_length].
        def sniff(bytes)
          b0 = bytes.getbyte(0)
          b1 = bytes.getbyte(1)
          b2 = bytes.getbyte(2)
          b3 = bytes.getbyte(3)
          if b0 == 0xEF && b1 == 0xBB && b2 == 0xBF then ["UTF-8", Encoding::UTF_8, 3]
          elsif b0 == 0xFF && b1 == 0xFE && !(b2 == 0 && b3 == 0) then ["UTF-16", Encoding::UTF_16LE, 2]
          elsif b0 == 0xFE && b1 == 0xFF then ["UTF-16", Encoding::UTF_16BE, 2]
          elsif b0 == 0x3C && b1 == 0 && b2 == 0x3F && b3 == 0 then ["UTF-16LE", Encoding::UTF_16LE, 0]
          elsif b0 == 0 && b1 == 0x3C && b2 == 0 && b3 == 0x3F then ["UTF-16BE", Encoding::UTF_16BE, 0]
          elsif b0 == 0 && b1 == 0 && b2 == 0 && b3 == 0x3C then ["UCS-4", Encoding::UTF_32BE, 0]
          elsif b0 == 0x3C && b1 == 0 && b2 == 0 && b3 == 0 then ["UCS-4", Encoding::UTF_32LE, 0]
          end
        end

        def resolve_utf16(encoding, bytes)
          case encoding
          when Encoding::UTF_16
            bytes.getbyte(0) == 0xFE && bytes.getbyte(1) == 0xFF ? Encoding::UTF_16BE : Encoding::UTF_16LE
          when Encoding::UTF_32
            bytes.getbyte(0) == 0xFF ? Encoding::UTF_32LE : Encoding::UTF_32BE
          else encoding
          end
        end

        # Transcode +bytes+ to UTF-8. Returns the text and whether anything had to be replaced.
        def to_utf8(bytes, encoding)
          str = bytes.dup.force_encoding(encoding)
          return [str, !str.valid_encoding?] if encoding == Encoding::UTF_8
          return [str.force_encoding(Encoding::UTF_8), false] if bytes.ascii_only? && encoding.ascii_compatible?

          begin
            [str.encode(Encoding::UTF_8), false]
          rescue EncodingError
            [str.encode(Encoding::UTF_8, invalid: :replace, undef: :replace, replace: "\uFFFD"), true]
          end
        end
      end
    end

    # Reads from any object that responds to #read, the way the native reader callback does.
    module IOSource
      CHUNK = 4000

      class << self
        def read_all(io)
          buffer = String.new(encoding: Encoding::BINARY)
          while (chunk = read_chunk(io))
            buffer << chunk.b
          end
          buffer
        end

        def read_chunk(io)
          chunk = io.read(CHUNK)
          return if !chunk.is_a?(String) || chunk.empty?

          chunk.bytesize > CHUNK ? chunk.byteslice(0, CHUNK) : chunk
        rescue StandardError
          # The native callback reports a failed read as an I/O error, not as an exception.
          nil
        end
      end
    end
  end

  module Pure
    @encoding_aliases = {}.freeze

    class << self
      attr_reader :encoding_aliases

      def replace_encoding_aliases(aliases)
        @encoding_aliases = aliases
      end
    end
  end
end
