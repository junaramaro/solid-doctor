require 'set'

module JNR
  module SolidDoctor
    # Targeted repairs. Each method touches only the entities named in the issue.
    # No operation handling here: callers wrap these in one undo step.
    module Repair
      # Repairs may delete at most this share of an object's surface without the
      # user explicitly agreeing.
      DELETE_LIMIT = 0.3

      class TooDestructive < StandardError; end
      # Raised when a repair would leave a solid object no longer solid.
      class BrokeSolid < StandardError; end

      module_function

      # Share of the total face area that erasing these issues would remove.
      def delete_share(entities, issues)
        total = entities.grep(Sketchup::Face).map(&:area).reduce(0.0, :+)
        doomed = issues.select { |i| [:flap, :internal].include?(i.type) }
                       .flat_map(&:entities).select(&:valid?).uniq
        total.zero? ? 0.0 : doomed.map(&:area).reduce(0.0, :+) / total
      end

      # definition_entities: the Entities the issues were found in.
      # instances: instances of that definition (needed to move nested objects out).
      # Returns the number of issues repaired.
      def apply(entities, issues, instances = [])
        done = 0
        issues.each do |issue|
          next unless TYPES[issue.type][:fixable]
          next if issue.type != :hole && issue.entities.none?(&:valid?)
          ok =
            case issue.type
            when :flap, :internal then erase_faces(entities, issue)
            when :stray then erase_stray(entities, issue)
            when :hole then fill_hole(entities, issue)
            when :reversed, :buried then reverse(issue)
            when :split then split_edge(issue)
            when :seam then weld(entities, issue)
            when :gap then bridge(entities, issue)
            when :nested then move_out(entities, issue, instances)
            end
          done += 1 if ok
        end
        done
      end

      # Repair everything that can be repaired, re-inspecting after each kind
      # because one repair changes what the next one sees. Nested objects and
      # overlaps are left for Joiner.
      # Raises (the caller aborts the operation) TooDestructive rather than delete
      # a large part of the object, and BrokeSolid rather than spoil a solid one.
      def fix_all(entities, instances = [])
        was_solid = solid?(instances)
        original = entities.grep(Sketchup::Face).map { |f| [f, f.area] }
        surface = original.map(&:last).reduce(0.0, :+)
        total = 0
        stuck = [:nested, :crossing]
        20.times do
          issues = Analyzer.new(entities).run.select do |i|
            # kinds marked :preview are only done when the user picks them
            TYPES[i.type][:fixable] && !TYPES[i.type][:preview] && !stuck.include?(i.type)
          end
          break if issues.empty?
          kind = issues.first.type
          done = apply(entities, issues.select { |i| i.type == kind }, instances)
          # a kind that cannot be repaired must not block the others
          stuck << kind if done.zero?
          total += done
          lost = original.reject { |f, _| f.valid? }.map(&:last).reduce(0.0, :+)
          raise TooDestructive if lost > surface * DELETE_LIMIT
        end
        raise BrokeSolid if was_solid && !solid?(instances)
        total
      end

      def nested(entities)
        entities.to_a.select { |e| e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance) }
      end

      def solid?(instances)
        first = instances.first
        !first.nil? && first.valid? && first.manifold?
      end

      def erase_faces(entities, issue)
        faces = issue.entities.select(&:valid?)
        # Never wipe out the whole object: a lone surface is not a "stray" one.
        return false if faces.size >= entities.grep(Sketchup::Face).size
        edges = faces.flat_map(&:edges).uniq
        entities.erase_entities(faces)
        loose = edges.select { |e| e.valid? && e.faces.empty? }
        entities.erase_entities(loose) unless loose.empty?
        true
      end

      def erase_stray(entities, issue)
        loose = issue.entities.select { |e| e.valid? && e.faces.empty? }
        entities.erase_entities(loose) unless loose.empty?
        !loose.empty?
      end

      def fill_hole(entities, issue)
        neighbours = issue.entities.select(&:valid?).flat_map(&:faces).uniq
        material = most_common(neighbours.map(&:material))
        back = most_common(neighbours.map(&:back_material))
        layer = most_common(neighbours.map(&:layer))
        made = 0
        issue.data.each do |piece|
          before = piece[:bent] ? entities.grep(Sketchup::Edge) : nil
          existing = Set.new(entities.grep(Sketchup::Face))
          face = add_face(entities, piece[:outer])
          # never re-orient or repaint a face that was already there
          next unless face && !existing.include?(face)
          piece[:inner].each do |loop|
            opening = add_face(entities, loop)
            opening.erase! if opening && opening.valid? && opening != face && !existing.include?(opening)
          end
          next unless face.valid?
          face.reverse! if piece[:normal] && face.normal.to_a.zip(piece[:normal]).map { |a, b| a * b }.reduce(:+) < 0
          face.material = material
          face.back_material = back
          face.layer = layer if layer
          if before
            # hide the seams that were needed to close a bent hole
            new_edges = face.edges - before
            new_edges.each { |e| e.soft = e.smooth = true }
          end
          made += 1
        end
        made > 0
      end

      # Returns the face whose outline is exactly these points.
      def add_face(entities, points)
        pts = points.map { |p| Geom::Point3d.new(*p) }
        face = entities.add_face(pts)
        return face if face && outline?(face, pts)
        # An opening inside an existing face: SketchUp hands back the surrounding
        # face instead, so ask the edges to find the missing one.
        edges = pts.each_index.map { |i| entities.add_line(pts[i - 1], pts[i]) }.compact
        edges.each do |edge|
          edge.find_faces
          found = edge.faces.find { |f| outline?(f, pts) }
          return found if found
        end
        nil
      rescue ArgumentError
        nil
      end

      def outline?(face, pts)
        vertices = face.outer_loop.vertices
        vertices.size == pts.size &&
          vertices.all? { |v| pts.any? { |p| p.distance(v.position) < Vec::TOL } }
      end

      def most_common(list)
        return nil if list.empty?
        list.group_by { |x| x }.max_by { |_, v| v.size }[0]
      end

      def reverse(issue)
        turn(issue.entities.select(&:valid?))
        true
      end

      # Reverses faces but keeps what can be seen on the outside.
      def turn(faces)
        faces.each do |face|
          front = face.material
          back = face.back_material
          front_uv = uv_samples(face, front, true)
          back_uv = uv_samples(face, back, false)
          face.reverse!
          # The side that was visible stays visible.
          new_front = back || front
          new_back = back ? front : nil
          face.material = new_front
          face.back_material = new_back
          place(face, new_front, back ? back_uv : front_uv, true)
          place(face, new_back, front_uv, false) if new_back
        end
        true
      end

      # Remember how a texture sits on a face.
      def uv_samples(face, material, front)
        return nil unless material && material.texture
        helper = face.get_UVHelper(true, true)
        face.outer_loop.vertices.first(3).flat_map do |v|
          p = v.position
          q = front ? helper.get_front_UVQ(p) : helper.get_back_UVQ(p)
          [p, Geom::Point3d.new(q.x / q.z, q.y / q.z, 1)]
        end
      end

      def place(face, material, samples, front)
        return unless material && samples
        face.position_material(material, samples, front)
      rescue ArgumentError
        # a distorted mapping cannot be rebuilt; the material itself is kept
        nil
      end

      # SketchUp merges coincident edges when a group is exploded onto them, so
      # trace the seam inside a temporary group and explode it.
      def weld(entities, issue)
        before = issue.entities.count(&:valid?)
        helper = entities.add_group
        issue.data.each do |a, b|
          helper.entities.add_line(Geom::Point3d.new(*a), Geom::Point3d.new(*b))
        end
        helper.explode
        issue.entities.count(&:valid?) < before
      end

      # Join two line ends, and let SketchUp make the face if that closes it.
      def bridge(entities, issue)
        a, b = issue.data.map { |p| Geom::Point3d.new(*p) }
        line = entities.add_line(a, b)
        return false unless line
        line.find_faces
        true
      end

      def split_edge(issue)
        edge = issue.entities.first
        return false unless edge.valid? && edge.respond_to?(:split)
        !edge.split(Geom::Point3d.new(*issue.data)).nil?
      end

      # Re-create the nested object next to every instance of its parent, at the
      # same place in the model, then remove it from inside.
      def move_out(entities, issue, instances)
        child = issue.entities.first
        return false unless child.valid? && !instances.empty?
        instances.each do |parent|
          target = parent.parent.entities
          copy = target.add_instance(child.definition, parent.transformation * child.transformation)
          copy.name = child.name
          copy.material = child.material || parent.material
          copy.layer = child.layer
          copy.hidden = child.hidden?
          copy_attributes(child, copy)
        end
        entities.erase_entities(child)
        true
      end

      def copy_attributes(from, to)
        dictionaries = from.attribute_dictionaries
        return unless dictionaries
        dictionaries.each do |d|
          d.each_pair { |k, v| to.set_attribute(d.name, k, v) }
        end
      end
    end
  end
end
