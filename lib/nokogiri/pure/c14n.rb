# frozen_string_literal: true

module Nokogiri
  module Pure
    # Canonical XML 1.0 and 1.1 (https://www.w3.org/TR/xml-c14n, https://www.w3.org/TR/xml-c14n11) and
    # Exclusive XML Canonicalization (https://www.w3.org/TR/xml-exc-c14n/).
    class C14N
      INCLUSIVE = 0
      EXCLUSIVE = 1
      INCLUSIVE_1_1 = 2

      ATTRIBUTE_ESCAPES = {
        "&" => "&amp;", "<" => "&lt;", '"' => "&quot;", "\t" => "&#x9;", "\n" => "&#xA;", "\r" => "&#xD;",
      }.freeze

      class << self
        def canonicalize(doc, mode, prefixes, comments, block)
          unless mode.nil? || mode.is_a?(Integer)
            raise TypeError, "wrong argument type #{Pure.describe(mode)} (expected Integer)"
          end

          mode ||= INCLUSIVE
          unless prefixes.nil?
            unless prefixes.is_a?(Array)
              raise TypeError, "wrong argument type #{Pure.describe(prefixes)} (expected Array)"
            end
            raise "This canonicalizer does not support this operation" if mode == INCLUSIVE || mode == INCLUSIVE_1_1

            prefixes = prefixes.map { |p| Pure.cstr(p).dup }
          end
          raise "canonicalization failed" unless mode.between?(INCLUSIVE, INCLUSIVE_1_1)

          new(doc, mode, prefixes, comments, block).run
        end
      end

      def initialize(doc, mode, prefixes, comments, block)
        @doc = doc
        @mode = mode
        @prefixes = prefixes
        @comments = comments
        @block = block
        @out = +""
        # the namespace declarations in the output so far, with the elements they were rendered for
        @rendered = []
        @parent_start = @parent_end = 0
        @position = :before
      end

      def run
        @doc._each_child { |child| node(child) }
        @out
      end

      private

      def visible?(node, parent)
        @block.nil? || (@block.call(node, parent) ? true : false)
      end

      def node(node)
        visible = visible?(node, node._parent)
        case node._type
        when T_ELEMENT then element(node, visible)
        when T_TEXT, T_CDATA
          @out << escape_text(node._content) if visible && node._content
        when T_PI
          return unless visible

          content = node._content
          separated do
            @out << "<?" << node._name
            @out << " " << content.gsub("\r", "&#xD;") unless content.nil? || content.empty?
            @out << "?>"
          end
        when T_COMMENT
          separated { @out << "<!--" << (node._content || "").gsub("\r", "&#xD;") << "-->" } if visible && @comments
        when T_ENTITY_REF then raise "canonicalization failed"
        end
      end

      def escape_text(str)
        str = Escape.text(str)
        str.include?("\r") ? str.gsub("\r", "&#xD;") : str
      end

      # Nodes outside the document element are on lines of their own.
      def separated
        @out << "\n" if @position == :after
        yield
        @out << "\n" if @position == :before
      end

      def element(node, visible)
        check_namespaces(node)
        rendered = @rendered.length
        parent_start = @parent_start
        parent_end = @parent_end
        outermost = false
        name = node._ns&._prefix ? "#{node._ns._prefix}:#{node._name}" : node._name
        if visible
          if @position != :inside
            outermost = true
            @position = :inside
          end
          @out << "<" << name
        end
        # without a filter, an element that declares nothing has exactly what its parent has
        same = @block.nil? && !outermost && @mode != EXCLUSIVE && (node._nsdefs.nil? || node._nsdefs.empty?)
        unless same
          (@mode == EXCLUSIVE) ? exclusive_namespaces(node, visible) : namespaces(node, visible)
        end
        if visible && !same
          @parent_start = @parent_end
          @parent_end = @rendered.length
        end
        attributes(node, visible)
        @out << ">" if visible
        node._each_child { |child| node(child) }
        if visible
          @out << "</" << name << ">"
          @position = :after if outermost
        end
        @rendered.pop while @rendered.length > rendered
        @parent_start = parent_start
        @parent_end = parent_end
      end

      # Canonicalization is not defined for documents with relative namespace URIs.
      def check_namespaces(node)
        node._nsdefs&.each do |ns|
          href = ns._href
          next if href.nil? || href.empty?

          raise "canonicalization failed" unless href.match?(/\A[A-Za-z][A-Za-z0-9+.-]*:/) && URIs.valid?(href)
        end
      end

      # --- namespaces -----------------------------------------------------------------------------

      def xml?(ns)
        ns._prefix == "xml" && ns._href == XML_NS
      end

      def search(node, prefix)
        while node
          node._nsdefs&.each { |ns| return ns if ns._prefix == prefix } if node._type == T_ELEMENT
          node = node._parent
        end
        nil
      end

      # Whether the nearest output ancestor already has this declaration
      def rendered?(prefix, href)
        empty = prefix.nil? && (href.nil? || href.empty?)
        first = empty ? 0 : @parent_start
        i = @rendered.length - 1
        while i >= first
          ns, = @rendered[i]
          return (ns._href || "") == (href || "") if ns._prefix == prefix

          i -= 1
        end
        empty
      end

      def exclusively_rendered?(prefix, href)
        i = @rendered.length - 1
        while i >= 0
          ns, node = @rendered[i]
          return (ns._href || "") == (href || "") && visible?(ns, node) if ns._prefix == prefix

          i -= 1
        end
        prefix.nil? && (href.nil? || href.empty?)
      end

      def namespaces(node, visible)
        list = []
        default = false
        ancestor = node
        while ancestor
          if ancestor._type == T_ELEMENT
            ancestor._nsdefs&.each do |ns|
              next if xml?(ns) || !search(node, ns._prefix).equal?(ns) || !visible?(ns, node)

              already = rendered?(ns._prefix, ns._href)
              @rendered << [ns, node] if visible
              list << ns unless already
              default = true if ns._prefix.nil?
            end
          end
          ancestor = ancestor._parent
        end
        write_namespaces(list, visible && !default && !rendered?(nil, nil))
      end

      def exclusive_namespaces(node, visible)
        list = []
        default = utilized_empty = default_listed = false
        @prefixes&.each do |prefix|
          if prefix.empty? || prefix == "#default"
            prefix = nil
            default_listed = true
          end
          ns = search(node, prefix)
          next if ns.nil? || xml?(ns) || !visible?(ns, node)

          already = rendered?(ns._prefix, ns._href)
          @rendered << [ns, node] if visible
          list << ns unless already
          default = true if ns._prefix.nil?
        end

        ns = node._ns
        if ns.nil?
          ns = search(node, nil)
          utilized_empty = true
        end
        if ns && !xml?(ns)
          list << ns if visible && visible?(ns, node) && !exclusively_rendered?(ns._prefix, ns._href)
          @rendered << [ns, node] if visible
          default = true if ns._prefix.nil?
        end

        node._attrs&.each do |attr|
          ns = attr._ns
          next if ns.nil? || xml?(ns) || !visible?(attr, node)

          already = exclusively_rendered?(ns._prefix, ns._href)
          @rendered << [ns, node]
          list << ns if !already && visible
          default = true if ns._prefix.nil?
        end

        undeclare = if !visible || default then false
        elsif default_listed then !rendered?(nil, nil)
        else utilized_empty && !exclusively_rendered?(nil, nil)
        end
        write_namespaces(list, undeclare)
      end

      def write_namespaces(list, undeclare_default)
        @out << ' xmlns=""' if undeclare_default
        list = list.uniq { |ns| ns._prefix }.sort_by { |ns| (ns._prefix || "").b } if list.length > 1
        list.each do |ns|
          @out << (ns._prefix ? " xmlns:#{ns._prefix}=" : " xmlns=")
          href = ns._href || ""
          @out << if !href.include?('"') then "\"#{href}\""
          elsif !href.include?("'") then "'#{href}'"
          else "\"#{href.gsub('"', "&quot;")}\""
          end
        end
      end

      # --- attributes -----------------------------------------------------------------------------

      def attributes(node, visible)
        list = []
        if @mode == INCLUSIVE_1_1 && visible
          inheritable = {}
          node._attrs&.each do |attr|
            if attr._ns && xml?(attr._ns) && ["lang", "space", "base"].include?(attr._name)
              inheritable[attr._name] = attr
            elsif visible?(attr, node)
              list << attr
            end
          end
          ["lang", "space"].each do |name|
            attr = inheritable[name] || hidden_attribute(node._parent, name)
            list << attr if attr
          end
          base = inheritable["base"] || hidden_attribute(node._parent, "base")
          base &&= fix_base(base)
          list << base if base
        else
          node._attrs&.each { |attr| list << attr if visible?(attr, node) }
          parent = node._parent
          if @mode == INCLUSIVE && visible && parent && !visible?(parent, parent._parent)
            # attributes in the XML namespace are inherited from ancestors that were left out
            while parent
              if parent._type == T_ELEMENT
                parent._attrs&.each do |attr|
                  next unless attr._ns && xml?(attr._ns)

                  list << attr unless list.any? { |a| a._ns && xml?(a._ns) && a._name == attr._name }
                end
              end
              parent = parent._parent
            end
          end
        end
        list = list.sort_by { |a| a._ns&._prefix ? [a._ns._href.b, a._name.b] : ["", a._name.b] } if list.length > 1
        list.each do |attr|
          @out << " "
          @out << attr._ns._prefix << ":" if attr._ns&._prefix
          @out << attr._name << '="' << attr._value.gsub(/[&<"\t\n\r]/, ATTRIBUTE_ESCAPES) << '"'
        end
      end

      def hidden_attribute(node, name)
        while node && !visible?(node, node._parent)
          if node._type == T_ELEMENT
            attr = node._attrs&.find { |a| a._name == name && a._ns && xml?(a._ns) }
            return attr if attr
          end
          node = node._parent
        end
        nil
      end

      # A base URI is relative to those of the ancestors that were left out.
      def fix_base(attr)
        value = attr._value
        node = attr._parent._parent
        while node && !visible?(node, node._parent)
          if node._type == T_ELEMENT
            base = node._attrs&.find { |a| a._name == "base" && a._ns && xml?(a._ns) }&._value
            if base
              base += "/" if base.length > 1 && base[-2] == "."
              value = URIs.join(value, base)
            end
          end
          node = node._parent
        end
        return if value.nil? || value.empty?

        Pure.new_attr("base", value, @doc, attr._ns)
      end
    end
  end
end
