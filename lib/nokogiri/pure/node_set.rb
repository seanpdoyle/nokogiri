# frozen_string_literal: true

module Nokogiri
  module XML
    class NodeSet
      # Below this size a linear identity scan beats maintaining a hash.
      INDEX_THRESHOLD = 12
      private_constant :INDEX_THRESHOLD

      class << self
        # Wrap an array of already-unique nodes. Takes ownership of the array.
        def _wrap(nodes, document)
          set = allocate
          set._setup(nodes, document)
          document.decorate(set) if document&._decorated?
          set
        end
      end

      def _setup(nodes, document)
        @_nodes = nodes
        @document = document
      end

      def _nodes
        @_nodes ||= []
      end

      def _include?(node)
        nodes = _nodes
        return nodes.any? { |n| n.equal?(node) } if nodes.length < INDEX_THRESHOLD

        (@_index ||= nodes.each_with_object({}.compare_by_identity) { |n, h| h[n] = true }).key?(node)
      end

      def _add(node)
        return if _include?(node)

        _nodes << node
        @_index[node] = true if @_index
      end

      def &(other)
        _check_set(other)
        NodeSet._wrap(_nodes.select { |n| other._include?(n) }, @document)
      end

      def -(other)
        _check_set(other)
        NodeSet._wrap(_nodes.reject { |n| other._include?(n) }, @document)
      end

      def |(other)
        _check_set(other)
        result = NodeSet._wrap(_nodes.dup, @document)
        other._nodes.each { |n| result._add(n) }
        result
      end

      def [](index, length = (single = true))
        if single
          return _nodes[index]&._expose if index.is_a?(Integer)

          result = _nodes[index]
          return result unless index.is_a?(Range) || result.is_a?(Array)
        else
          start = index.to_int
          count = length.to_int
          return if start > _nodes.length || count < 0

          result = _nodes[start, count]
        end
        result && NodeSet._wrap(result, @document)
      end
      alias_method :slice, :[]

      def delete(node)
        node = _check_node(node)
        return unless _include?(node)

        _nodes.delete_if { |n| n.equal?(node) }
        @_index&.delete(node)
        node
      end

      def include?(node)
        _include?(_check_node(node))
      end

      def length
        _nodes.length
      end

      def push(node)
        _add(_check_node(node))
        self
      end

      def to_a
        _nodes.map(&:_expose)
      end

      def unlink
        _nodes.each { |n| n.unlink unless n.is_a?(Namespace) }
        self
      end

      private

      def initialize_copy(other)
        @_nodes = other._nodes.dup
        @_index = nil
        @document = other.document
        @document&.decorate(self)
        self
      end

      def _check_set(other)
        raise ArgumentError, "node_set must be a Nokogiri::XML::NodeSet" unless other.is_a?(NodeSet)
      end

      def _check_node(node)
        return node._ghost || node if node.is_a?(Node)
        return node if node.is_a?(Namespace)

        raise ArgumentError, "node must be a Nokogiri::XML::Node or Nokogiri::XML::Namespace"
      end
    end
  end
end
