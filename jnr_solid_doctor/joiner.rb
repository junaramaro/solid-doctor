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

      NOT_JOINED = 'SketchUp could not join two of the shapes. Make sure they overlap, or move one slightly. ' \
                   'If they are very small, scale everything up first'.freeze

      # SketchUp gets hollows wrong in both tools. union fills any hollow the other
      # shape does not touch. outer_shell keeps every hollow, even where the other
      # shape covers it, and fills those made by the joining itself. So this uses
      # union, and then puts back the hollows it should not have filled.
      def merge(one, two)
        hollows = hollows_to_keep(one, two)
        way = Sketchup.is_pro? ? :union : :outer_shell
        Joiner.log("join: #{way}#{", keeping #{hollows.size} hollow(s)" unless hollows.empty?}")
        result = one.public_send(way, two)
        unless result
          raise Failed, 'SketchUp could not join two of the shapes. Make sure they overlap, or move one slightly. ' \
                        'If they are very small, scale everything up first'
        end
        [one, two].each { |e| e.erase! if e.valid? && e != result }
        there = hollows_of(result).map { |h| h[:box] }
        hollows.each { |h| add_hollow(result, h[:faces]) unless there.any? { |b| same_box?(b, h[:box]) } }
        result
      end

      # Hollows that no part of the other shape reaches into.
      def hollows_to_keep(one, two)
        [[one, two], [two, one]].flat_map do |owner, other|
          hollows = hollows_of(owner)
          next [] if hollows.empty?
          around = triangles(shells(other.definition.entities).flatten, other.transformation)
          hollows.select do |h|
            # where the surfaces cross, SketchUp cuts the hollow correctly itself
            crossed = crossing?(h[:triangles], around)
            if !crossed && inside_solid?(around[0][:pts][0], h[:triangles])
              raise Failed, 'one shape sits loose in the hollow of another, so there is nothing to join'
            end
            covered = !crossed && inside_solid?(h[:triangles][0][:pts][0], around)
            if (crossed || covered) && !Sketchup.is_pro?
              raise Failed, 'a hollow is partly covered by another shape, and joining those needs SketchUp Pro'
            end
            !crossed && !covered
          end
        end
      end

      # The hollows of a solid, in model coordinates. Each face is
      # [outline, openings, material, back material].
      def hollows_of(solid)
        all = shells(solid.definition.entities)
        return [] if all.size < 2
        place = solid.transformation
        all.select { |s| signed_volume(s) < 0 }.map do |shell|
          faces = shell.map do |f|
            openings = f.loops.reject(&:outer?).map { |l| l.vertices.map { |v| v.position.transform(place) } }
            [f.outer_loop.vertices.map { |v| v.position.transform(place) }, openings, f.material, f.back_material]
          end
          { faces: faces, triangles: triangles(shell, place), box: point_box(faces.flat_map(&:first).map(&:to_a)) }
        end
      end

      def point_box(pts)
        [(0..2).map { |a| pts.map { |p| p[a].to_f }.min }, (0..2).map { |a| pts.map { |p| p[a].to_f }.max }]
      end

      def same_box?(one, two)
        one.flatten.zip(two.flatten).all? { |a, b| (a - b).abs < 0.01 }
      end

      def triangles(faces, place)
        faces.flat_map do |f|
          mesh = f.mesh(0)
          (1..mesh.count_polygons).map do |i|
            pts = mesh.polygon_points_at(i).map { |p| p.transform(place).to_a.map(&:to_f) }
            { pts: pts, box: point_box(pts), normal: Vec.unit(Vec.newell(pts)) }
          end
        end
      end

      def crossing?(some, others)
        whole = point_box(some.flat_map { |t| t[:pts] })
        near = others.select { |t| meet?(t[:box], whole) }
        some.any? { |s| near.any? { |t| meet?(s[:box], t[:box]) && triangles_cross?(s, t) } }
      end

      def triangles_cross?(s, t)
        along = Vec.cross(s[:normal], t[:normal])
        return false if Vec.length(along) < 1e-6
        spans = [[s, t], [t, s]].map do |a, b|
          cut = cut_points(a[:pts], b[:pts][0], b[:normal])
          return false if cut.size < 2
          cut.map { |p| Vec.dot(p, along) }.minmax
        end
        spans.map(&:first).max < spans.map(&:last).min
      end

      # Where the outline of a triangle passes through a plane.
      def cut_points(pts, origin, normal)
        heights = pts.map { |p| Vec.dot(Vec.sub(p, origin), normal) }
        (0..2).select { |i| heights[i - 1] * heights[i] <= 0 && heights[i - 1] != heights[i] }.map do |i|
          a = heights[i - 1]
          Vec.add(pts[i - 1], Vec.scale(Vec.sub(pts[i], pts[i - 1]), a / (a - heights[i])))
        end
      end

      def inside_solid?(point, faces)
        dir = Vec.unit([0.5773, 0.5791, 0.5756])
        faces.count { |t| Vec.ray_hits?(point, dir, t[:pts]) }.odd?
      end

      # Adds the faces of a hollow to a solid, facing into the hollow.
      def add_hollow(solid, faces)
        entities = solid.definition.entities
        back = solid.transformation.inverse
        made = faces.map do |outer, openings, material, back_material|
          face = entities.add_face(outer.map { |p| p.transform(back) })
          openings.each do |points|
            opening = entities.add_face(points.map { |p| p.transform(back) })
            opening.erase! if opening && opening != face
          end
          face.material = material
          face.back_material = back_material
          face
        end
        # all faces must agree on a side before the volume says which side that is
        orient(made)
        made.each(&:reverse!) if signed_volume(made) > 0
      end

      # Turns connected faces so that neighbours agree.
      def orient(faces)
        left = Set.new(faces)
        until left.empty?
          queue = [left.first]
          left.delete(queue.first)
          until queue.empty?
            face = queue.pop
            face.edges.each do |e|
              e.faces.each do |other|
                next unless left.include?(other)
                left.delete(other)
                other.reverse! if e.reversed_in?(face) == e.reversed_in?(other)
                queue << other
              end
            end
          end
        end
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
