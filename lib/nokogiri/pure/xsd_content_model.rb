# frozen_string_literal: true

module Nokogiri
  module Pure
    module XSD
      # Matches sequences of child elements against a particle.
      #
      # A position in the particle is a chain of frames, one for each model group that is open, each
      # with a count of its repetitions. A state is the set of positions where the next element could be.
      # States are only worked out when a document needs them, so that large values of maxOccurs cost
      # nothing.
      class ContentModel
        # +detail+ is the index of the current member of a sequence, or the set of members of an "all"
        # group that have been seen, as a bitmask
        Frame = Struct.new(:particle, :count, :detail, :parent) do
          def eql?(other) = equal?(other)
          def ==(other) = equal?(other)
          def hash = __id__
        end

        class State
          attr_reader :positions, :final, :exits, :transitions

          def initialize(positions, final, exits)
            @positions = positions # each with the number of counted particles that were left to get there
            @final = final
            @exits = exits
            @transitions = {}
          end
        end

        STATE_LIMIT = 10_000
        TRANSITION_LIMIT = 1_000
        POSITION_LIMIT = 2_000

        def initialize(particle)
          @particle = particle
          @exits = 0
          @deepest = 0
        end

        def start
          reset if @start.nil?
          @start
        end

        # Returns [the next state, the matching element declaration or wildcard], or nil
        def step(state, ns, name)
          key = [ns, name]
          transitions = state.transitions
          return transitions[key] if transitions.key?(key)

          matched = nil
          @deepest = 0
          positions = {}
          final = false
          state.positions.each_key do |frame|
            item = match(frame.particle.term, ns, name) or next
            matched ||= item
            final |= finish(frame.particle, frame.count, frame.parent, positions)
          end
          transitions.clear if transitions.length >= TRANSITION_LIMIT
          transitions[key] = matched && [state_for(positions, final), matched]
        end

        # The first ten names that could come next, as they appear in messages. libxml2 only names those
        # on the near side of a particle that it counts, or, once it has +tried+ an element, on the far
        # side if there have been enough repetitions.
        def expected(state, tried: false)
          names = []
          wanted = tried ? state.exits : 0
          state.positions.each do |frame, exits|
            next if exits != wanted

            case (term = frame.particle.term)
            when ElementDeclaration
              names << qname(term) unless term.abstract && term.substitutes.empty?
              term.substitutes.each { |decl| names << qname(decl) }
            else
              if term.any then names << "{*}*" << "*"
              elsif term.namespaces then term.namespaces.each { |ns| names << (ns ? "{#{ns}}*" : "*") }
              else names << "##other{#{term.except.first || "*"}}*"
              end
            end
          end
          names.uniq.first(10)
        end

        # Can every element be attributed to one particle without looking ahead?
        def deterministic?
          seen = {}
          queue = [reachable { |found| enter(@particle, 1, nil, found) }]
          until queue.empty?
            frames = queue.pop
            return false if ambiguous?(frames)

            frames.each do |frame|
              key = place(frame)
              next if seen[key]

              seen[key] = true
              return true if seen.length > POSITION_LIMIT

              queue << reachable { |found| finish(frame.particle, frame.count, frame.parent, found) }
            end
          end
          true
        end

        private

        def qname(decl) = decl.ns ? "{#{decl.ns}}#{decl.name}" : decl.name

        def reset
          @frames = {}
          @states = {}
          @deepest = 0
          positions = {}
          final = enter(@particle, 1, nil, positions)
          @start = state_for(positions, final)
        end

        def frame(particle, count, detail, parent)
          @frames ||= {}
          @frames[[particle.__id__, count, detail, parent.__id__]] ||= Frame.new(particle, count, detail, parent)
        end

        def state_for(positions, final)
          if @states && @states.length >= STATE_LIMIT
            @states = {}
            @frames = {}
          end
          @states[[positions.to_a, final, @deepest]] ||= State.new(positions, final, @deepest)
        end

        def match(term, ns, name)
          if term.is_a?(ElementDeclaration)
            return term if term.name == name && term.ns == ns && !(term.abstract && term.substitutes.empty?)

            term.substitutes.find { |decl| decl.name == name && decl.ns == ns }
          elsif term.allows?(ns)
            term
          end
        end

        # Collects the positions at the start of a particle.
        def begin_group(particle, count, parent, found)
          term = particle.term
          return if term.nil?

          unless term.is_a?(ModelGroup)
            open = frame(particle, count, nil, parent)
            found[open] = @exits unless found[open]&.<=(@exits)
            return
          end
          members = term.particles
          case term.kind
          when :sequence
            members.each_with_index do |member, index|
              begin_group(member, 1, frame(particle, count, index, parent), found)
              break unless member.emptiable?
            end
          when :choice
            open = frame(particle, count, nil, parent)
            members.each { |member| begin_group(member, 1, open, found) }
          else
            members.each_with_index { |member, index| begin_group(member, 1, frame(particle, count, 1 << index, parent), found) }
          end
        end

        # One repetition of a particle is complete.
        def finish(particle, count, parent, found)
          if count < particle.max
            following = count + 1
            following = [following, [particle.min, 1].max].min if particle.max == UNBOUNDED
            begin_group(particle, following, parent, found)
          end
          return false unless @relaxed || count >= particle.min || (particle.term.is_a?(ModelGroup) && particle.term.emptiable?)
          return follow(parent, found) unless counted?(particle)

          @exits += 1
          @deepest = @exits if @exits > @deepest
          final = follow(parent, found)
          @exits -= 1
          final
        end

        # Would libxml2 use a counter for this particle?
        def counted?(particle)
          min, max, term = particle.min, particle.max, particle.term
          return false if max == 1 && min <= 1
          return true if max != UNBOUNDED || min > 1

          case term
          when ElementDeclaration then !term.substitutes.empty?
          when ModelGroup then term.kind == :choice
          else true
          end
        end

        # A member of the group that +open+ is for is complete.
        def follow(open, found)
          return true if open.nil?

          particle = open.particle
          term = particle.term
          members = term.particles
          case term.kind
          when :sequence
            index = open.detail
            while (index += 1) < members.length
              begin_group(members[index], 1, frame(particle, open.count, index, open.parent), found)
              return false unless members[index].emptiable?
            end
          when :all
            complete = true
            members.each_with_index do |member, position|
              next if open.detail[position] == 1

              begin_group(member, 1, frame(particle, open.count, open.detail | (1 << position), open.parent), found)
              complete = false unless member.emptiable?
            end
            return false unless complete
          end
          finish(particle, open.count, open.parent, found)
        end

        # Returns whether everything from here on can match nothing.
        def enter(particle, count, parent, found)
          begin_group(particle, count, parent, found)
          particle.emptiable? && (parent.nil? || follow(parent, found))
        end

        #### determinism

        def reachable
          found = {}
          @relaxed = true
          yield found
          found.keys
        ensure
          @relaxed = false
        end

        # A position without regard to how often anything has been repeated
        def place(frame)
          key = []
          while frame
            detail = (frame.particle.term.is_a?(ModelGroup) && frame.particle.term.kind == :all) ? nil : frame.detail
            key << frame.particle.__id__ << detail
            frame = frame.parent
          end
          key
        end

        def ambiguous?(frames)
          return false if frames.length < 2

          places = {}
          frames.each { |frame| places[place(frame)] = frame }
          return false if places.length < 2

          owners = {}
          wildcards = {}
          places.each_value do |frame|
            term = frame.particle.term
            if term.is_a?(ElementDeclaration)
              [term, *term.substitutes].each do |decl|
                key = [decl.ns, decl.name]
                return true if owners.key?(key) && successors(owners[key]) != successors(frame)

                owners[key] = frame
              end
            else
              return true if wildcards.any? do |other, place|
                overlap?(term, other) && !(term.same_constraint?(other) && successors(place) == successors(frame))
              end

              wildcards[term] = frame
            end
          end
          wildcards.each_key.any? { |wildcard| owners.any? { |(ns, _), _| wildcard.allows?(ns) } }
        end

        # What can come after an element, to tell whether it matters which of two particles it matched
        def successors(frame)
          final = false
          frames = reachable { |found| final = finish(frame.particle, frame.count, frame.parent, found) }
          [final, frames.map { |other| place(other) }.sort_by(&:to_s)]
        end

        def overlap?(one, other)
          return one.namespaces.any? { |ns| other.allows?(ns) } if one.namespaces
          return other.namespaces.any? { |ns| one.allows?(ns) } if other.namespaces

          true
        end
      end
    end
  end
end
