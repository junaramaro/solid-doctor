require 'set'

module JNR
  module SolidDoctor
    # Joins overlapping shapes, or everything nested inside an object, into one
    # solid with SketchUp's own solid tools.
    #
    # It works on temporary copies in the model root and swaps the result in only
    # once it has been checked. It never explodes a nested group and never
    # intersects a group with itself: both are known to crash SketchUp.
    module Joiner
      # The message says why, in words meant for the user.
      class Failed < StandardError; end

      Piece = Struct.new(:definition, :transform, :material, :name, :shells)

      module_function

      # Replaces every copy of the object. Returns the one that replaces instance.
      # The model root must be the open context.
      def join(model, instance)
        source = instance.definition
        pieces = pieces_of(source, Geom::Transformation.new, nil, Scanner.name_of(instance))
        raise Failed, 'there are no faces to join' if pieces.empty?
        Joiner.log("join: #{pieces.size} piece(s)")
        solids = pieces.map { |piece| copy_piece(model, piece) }
        volumes = solids.map { |s| s.volume.abs }
        result = merge_all(solids)
        Joiner.log('join: checking the result')
        check(result, volumes)
        swap(source, instance, result)
      end

      # ---- taking the object apart ------------------------------------------

      def pieces_of(definition, transform, material, name)
        entities = definition.entities
        list = split_shells(entities).map { |keys| Piece.new(definition, transform, material, name, keys) }
        Repair.nested(entities).each do |e|
          raise Failed, "#{Scanner.name_of(e)} is locked. Unlock it first" if e.locked?
          list.concat(pieces_of(e.definition, transform * e.transformation, e.material || material, Scanner.name_of(e)))
        end
        list
      end

      # Connected sets of faces.
      def shells(entities)
        left = Set.new(entities.grep(Sketchup::Face))
        found = []
        until left.empty?
          first = left.first
          shell = (first.all_connected.grep(Sketchup::Face) << first).uniq
          shell.each { |f| left.delete(f) }
          found << shell
        end
        found
      end

      # Shells that may overlap go in different pieces, the rest stay together.
      # Returns lists of shell keys, one list per piece.
      def split_shells(entities)
        all = shells(entities).map { |s| { key: key(s), box: box(s), volume: signed_volume(s) } }
        return [] if all.empty?
        hollows, solid = all.partition { |s| s[:volume] < 0 && all.any? { |o| !o.equal?(s) && inside?(s[:box], o[:box]) } }
        pieces = []
        solid.each do |s|
          piece = pieces.find { |p| p.none? { |o| meet?(o[:box], s[:box]) } }
          piece ? piece << s : pieces << [s]
        end
        # a hollow belongs to the smallest shape around it
        hollows.each do |h|
          owner = solid.select { |s| inside?(h[:box], s[:box]) }.min_by { |s| s[:volume].abs }
          piece = pieces.find { |p| p.any? { |s| s.equal?(owner) } }
          piece << h if piece
        end
        pieces.map { |p| p.map { |s| s[:key] } }
      end

      def box(faces)
        pts = faces.flat_map(&:vertices).uniq.map { |v| v.position.to_a.map(&:to_f) }
        [(0..2).map { |a| pts.map { |p| p[a] }.min }, (0..2).map { |a| pts.map { |p| p[a] }.max }]
      end

      # Tells a shell apart from the others in a copy of the same definition.
      def key(faces)
        [faces.size, box(faces).flatten.map { |c| c.round(2) }]
      end

      def meet?(one, two)
        (0..2).all? { |a| one[0][a] <= two[1][a] + Vec::TOL && two[0][a] <= one[1][a] + Vec::TOL }
      end

      def inside?(small, big)
        (0..2).all? { |a| small[0][a] > big[0][a] && small[1][a] < big[1][a] }
      end

      def signed_volume(faces)
        origin = faces[0].vertices[0].position.to_a
        faces.map do |f|
          f.area * Vec.dot(Vec.sub(f.vertices[0].position.to_a, origin), f.normal.to_a) / 3.0
        end.reduce(0.0, :+)
      end

      # ---- working on copies --------------------------------------------------

      def copy_piece(model, piece)
        Joiner.log("join: copying #{piece.name}")
        copy = model.entities.add_instance(piece.definition, piece.transform)
        copy.make_unique
        raise Failed, 'SketchUp could not make a working copy' if copy.definition == piece.definition
        entities = copy.definition.entities
        extra = entities.to_a.reject { |e| e.is_a?(Sketchup::Face) || e.is_a?(Sketchup::Edge) }
        entities.erase_entities(extra) unless extra.empty?
        other = shells(entities).reject { |s| piece.shells.include?(key(s)) }.flatten
        entities.erase_entities(other) unless other.empty?
        loose = entities.grep(Sketchup::Edge).select { |e| e.faces.empty? }
        entities.erase_entities(loose) unless loose.empty?
        if piece.material
          entities.grep(Sketchup::Face).each { |f| f.material = piece.material if f.material.nil? }
        end
        raise Failed, "\"#{piece.name}\" is not solid itself. Fix it first" unless copy.manifold?
        copy
      end

      # Always goes on with a solid that reaches what has been joined so far.
      def merge_all(solids)
        result = solids.shift
        until solids.empty?
          near = solids.find { |s| !result.bounds.intersect(s.bounds).empty? } || solids.first
          solids.delete(near)
          result = merge(result, near)
        end
        result
      end

      # union keeps hollows but needs SketchUp Pro. outer_shell fills them.
      def merge(one, two)
        way = Sketchup.is_pro? ? :union : :outer_shell
        Joiner.log("join: #{way}")
        result = one.public_send(way, two)
        unless result
          raise Failed, 'SketchUp could not join two of the shapes. Make sure they overlap, or move one slightly. ' \
                        'If they are very small, scale everything up first'
        end
        [one, two].each { |e| e.erase! if e.valid? && e != result }
        result
      end

      # Joined shapes are never bigger than their sum or smaller than the biggest.
      def check(result, volumes)
        raise Failed, 'the joined shape did not come out solid' unless result.valid? && result.manifold?
        volume = result.volume.abs
        return if volume <= volumes.reduce(0.0, :+) * 1.001 && volume >= volumes.max * 0.999
        raise Failed, 'the joined shape came out with the wrong volume'
      end

      def swap(source, instance, result)
        Joiner.log('join: putting the result in place')
        replacement = nil
        olds = source.instances.to_a.dup
        olds.each do |old|
          new = old.parent.entities.add_instance(result.definition, old.transformation * result.transformation)
          new.name = old.name
          new.material = old.material
          new.layer = old.layer
          new.hidden = old.hidden?
          Repair.copy_attributes(old, new)
          replacement = new if old == instance
        end
        raise Failed, 'the original could not be found' unless replacement
        olds.each { |old| old.erase! if old.valid? }
        result.erase!
        Joiner.log('join: done')
        replacement
      end

      # ---- crash trail ----------------------------------------------------------

      # Written to disk at once, so that it survives if SketchUp itself crashes.
      LOG = File.join(Sketchup.temp_dir, 'solid_doctor_log.txt')

      def log(text)
        File.delete(LOG) if File.exist?(LOG) && File.size(LOG) > 200_000
        File.open(LOG, 'a') { |f| f.puts("#{Time.now.strftime('%Y-%m-%d %H:%M:%S')} #{text}") }
      rescue SystemCallError
        nil
      end
    end
  end
end
