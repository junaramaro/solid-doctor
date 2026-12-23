require 'set'

module JNR
  module SolidDoctor
    # Tidies leftover lines and faces. It never changes the shape of an object,
    # and it refuses to turn a solid into a non-solid.
    # Ideas for the checks follow ThomThom's CleanUp (MIT).
    module Cleaner
      # In the order they are run. :default => ticked when the view opens.
      OPTIONS = {
        faces: {
          title: 'Stray faces', color: [235, 40, 160], default: false,
          what: 'Faces that float loose or stick out and enclose nothing. Flat objects are left alone. Check the highlight first.'
        },
        coplanar: {
          title: 'Extra lines on flat surfaces', color: [35, 100, 235], default: true,
          what: 'Lines that cut one flat surface into pieces. Lines between different materials are kept.'
        },
        stray: {
          title: 'Stray lines', color: [245, 140, 0], default: true,
          what: 'Lines that belong to no face, loose in the model or inside an object.'
        },
        split: {
          title: 'Lines broken into pieces', color: [150, 100, 40], default: true,
          what: 'One straight line stored as two or more pieces. They are joined back together.'
        },
        linework: {
          title: 'Objects made only of lines', color: [140, 60, 220], default: false,
          what: 'Groups or components with no faces at all. These may be drawings you want to keep.'
        },
        purge: {
          title: 'Unused components, materials and tags', color: [120, 120, 120], default: false,
          what: 'Removes library items that nothing in the model uses.'
        }
      }.freeze

      # entities of one definition (or the model root), with where to draw it.
      Target = Struct.new(:key, :entities, :instance, :transform)

      class Unsafe < StandardError; end

      module_function

      # Every definition once. selection: clean only these objects and their contents.
      def targets(model, selection = nil)
        found = []
        seen = Set.new
        identity = Geom::Transformation.new
        queue = []
        if selection
          selection.each { |e| queue << [e, identity] if container?(e) }
        else
          found << Target.new(:root, model.entities, nil, identity)
          model.entities.each { |e| queue << [e, identity] if container?(e) }
        end
        until queue.empty?
          instance, parent = queue.shift
          next if instance.locked?
          definition = instance.definition
          next unless seen.add?(definition)
          transform = parent * instance.transformation
          found << Target.new(definition, definition.entities, instance, transform)
          definition.entities.each { |e| queue << [e, transform] if container?(e) }
        end
        found
      end

      def container?(entity)
        entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
      end

      # ---- finding (read-only) ----------------------------------------------

      def find(target)
        entities = target.entities
        edges = entities.grep(Sketchup::Edge)
        faces = entities.grep(Sketchup::Face)
        found = { faces: [], coplanar: [], stray: [], split: [], linework: [] }
        return found if edges.empty?

        if faces.empty? && target.key != :root
          only_lines = entities.to_a.all? { |e| e.is_a?(Sketchup::Edge) }
          found[:linework] = edges if only_lines
          return found
        end

        found[:faces] = stray_faces(target, faces)
        found[:coplanar] = edges.select { |e| mergeable?(e) }
        found[:stray] = edges.select { |e| e.faces.empty? && !protected_edge?(target, e) }
        found[:split] = split_vertices(edges)
        found
      end

      def stray_faces(target, faces)
        return [] if faces.empty?
        flagged = Analyzer.new(target.entities).run
                          .select { |i| i.type == :flap }.flat_map(&:entities).uniq
        # an object that is nothing but flat faces is a deliberate flat object
        return [] if target.key != :root && flagged.size >= faces.size
        flagged
      end

      # Lines that cut the hole for a window or door must stay.
      def protected_edge?(target, edge)
        definition = target.key
        return false if definition == :root || !definition.behavior.cuts_opening?
        edge.vertices.all? { |v| v.position.z.abs < Vec::TOL }
      end

      def mergeable?(edge)
        return false unless edge.valid? && edge.faces.size == 2
        one, two = edge.faces
        return false unless one.normal.samedirection?(two.normal)
        return false unless one.material == two.material && one.back_material == two.back_material
        return false unless one.layer == two.layer && one.hidden? == two.hidden?
        plane = one.plane
        return false unless two.vertices.all? { |v| v.position.distance_to_plane(plane) <= Vec::TOL }
        return false if Set.new(one.vertices) == Set.new(two.vertices)
        same_texture_placement?(one, two, edge)
      end

      def same_texture_placement?(one, two, edge)
        [true, false].all? do |front|
          material = front ? one.material : one.back_material
          next true unless material && material.texture
          edge.vertices.all? do |v|
            a = uv(one, v.position, front)
            b = uv(two, v.position, front)
            a.zip(b).all? { |x, y| ((x - y) - (x - y).round).abs < 0.001 }
          end
        end
      end

      def uv(face, point, front)
        helper = face.get_UVHelper(true, true)
        q = front ? helper.get_front_UVQ(point) : helper.get_back_UVQ(point)
        [q.x / q.z, q.y / q.z]
      end

      def split_vertices(edges)
        edges.flat_map(&:vertices).uniq.select { |v| split_at?(v) }
      end

      def split_at?(vertex)
        return false unless vertex.valid? && vertex.edges.size == 2
        a, b = vertex.edges
        return false if a.curve || b.curve
        return false unless a.line[1].parallel?(b.line[1])
        return false unless a.layer == b.layer && a.soft? == b.soft? &&
                            a.smooth? == b.smooth? && a.hidden? == b.hidden?
        return false unless Set.new(a.faces) == Set.new(b.faces)
        # the two pieces must run away from each other, not double back
        (a.other_vertex(vertex).position - vertex.position) %
          (b.other_vertex(vertex).position - vertex.position) < 0
      end

      # ---- cleaning ----------------------------------------------------------

      # choices: array of option keys. Returns [counts, things left alone].
      # Runs as one undo step. SketchUp can lose faces on some merges; when that
      # happens everything is rolled back and redone without those lines.
      def clean(model, choices, selection = nil)
        skip = Set.new # objects that would stop being solid
        keep = Set.new # lines that cannot be erased without losing a face
        8.times do
          model.start_operation('Solid Doctor: Clean Model', true)
          begin
            counts = Hash.new(0)
            damaged = false
            targets(model, selection).each do |target|
              next if skip.include?(target.key)
              next unless target.entities.length > 0
              before = keep.size
              clean_target(target, choices, counts, keep)
              if keep.size > before
                damaged = true
              elsif broke_solid?(target)
                skip << target.key
                damaged = true
              end
            end
            if damaged
              model.abort_operation
              next
            end
            purge(model, counts) if choices.include?(:purge)
            model.commit_operation
            return [counts, skip.size + keep.size]
          rescue StandardError
            model.abort_operation
            raise
          end
        end
        raise Unsafe, 'the model could not be cleaned without damage'
      end

      def broke_solid?(target)
        return false unless target.instance && target.instance.valid?
        @solid && @solid[target.key] && !target.instance.manifold?
      end

      def clean_target(target, choices, counts, keep = Set.new)
        return unless target.instance.nil? || target.instance.valid?
        found = find(target)
        return if found.values.all?(&:empty?)
        entities = target.entities
        (@solid ||= {})[target.key] = !target.instance.nil? && target.instance.manifold?

        # a lines-only object is only ever touched by its own option
        unless found[:linework].empty?
          return unless choices.include?(:linework)
          counts[:linework] += 1
          entities.erase_entities(found[:linework])
          return
        end
        erase_faces(entities, found[:faces], counts) if choices.include?(:faces)
        merge_faces(target, counts, keep) if choices.include?(:coplanar)
        if choices.include?(:stray)
          loose = entities.grep(Sketchup::Edge)
                          .select { |e| e.faces.empty? && !protected_edge?(target, e) }
          counts[:stray] += loose.size
          entities.erase_entities(loose) unless loose.empty?
        end
        join_lines(entities, counts) if choices.include?(:split)
      end

      def erase_faces(entities, faces, counts)
        faces = faces.select(&:valid?)
        return if faces.empty?
        edges = faces.flat_map(&:edges).uniq
        counts[:faces] += faces.size
        entities.erase_entities(faces)
        loose = edges.select { |e| e.valid? && e.faces.empty? }
        entities.erase_entities(loose) unless loose.empty?
      end

      def merge_faces(target, counts, keep)
        entities = target.entities
        entities.grep(Sketchup::Edge).each do |edge|
          next unless mergeable?(edge) && !keep.include?(edge.persistent_id)
          one, two = edge.faces
          # all the lines the two faces share go together
          shared = (one.edges & two.edges).select { |e| e.faces.size == 2 }
          next if shared.any? { |e| keep.include?(e.persistent_id) }
          area = one.area + two.area
          ids = shared.map(&:persistent_id)
          counts[:coplanar] += shared.size
          entities.erase_entities(shared)
          left = [one, two].select(&:valid?)
          kept = left.map(&:area).reduce(0.0, :+)
          # remember the lines; the caller rolls back and leaves them alone
          keep.merge(ids) if left.empty? || (kept - area).abs > area * 0.0001 + 0.001
        end
      end

      # Drawing a short line off the joint and erasing it makes SketchUp heal the
      # two pieces into one.
      def join_lines(entities, counts)
        entities.grep(Sketchup::Edge).flat_map { |e| e.valid? ? e.vertices : [] }.uniq.each do |vertex|
          next unless split_at?(vertex)
          edge = vertex.edges.first
          direction = edge.line[1]
          face = edge.faces.first
          away = face ? face.normal : direction.axes[0]
          helper = entities.add_line(vertex.position, vertex.position.offset(away, 1.0))
          next unless helper
          helper.erase!
          counts[:split] += 1 unless vertex.valid?
        end
      end

      def purge(model, counts)
        before = [model.definitions.length, model.materials.length, model.layers.length]
        model.definitions.purge_unused
        model.materials.purge_unused
        model.layers.purge_unused
        after = [model.definitions.length, model.materials.length, model.layers.length]
        counts[:purge] += before.zip(after).map { |a, b| a - b }.reduce(0, :+)
      end

      # ---- preview -----------------------------------------------------------

      # {option => {count:, lines: [[a, b]], polys: [[p, ...]]}} in world space.
      def preview(model, selection = nil, limit = 4000)
        result = OPTIONS.keys.map { |k| [k, { count: 0, lines: [], polys: [] }] }.to_h
        targets(model, selection).each do |target|
          found = find(target)
          world = ->(p) { p.transform(target.transform) }
          found.each do |key, list|
            next if list.empty?
            out = result[key]
            out[:count] += key == :linework ? 1 : list.size
            list.each do |item|
              break if out[:lines].size >= limit
              case item
              when Sketchup::Edge
                out[:lines] << [world.call(item.start.position), world.call(item.end.position)]
              when Sketchup::Face
                mesh = item.mesh(0)
                (1..mesh.count_polygons).each { |i| out[:polys] << mesh.polygon_points_at(i).map(&world) }
                item.edges.each { |e| out[:lines] << [world.call(e.start.position), world.call(e.end.position)] }
              when Sketchup::Vertex
                a = world.call(item.position)
                out[:lines] << [a, a]
              end
            end
          end
        end
        unused = model.definitions.count { |d| !d.group? && !d.image? && d.instances.empty? }
        result[:purge][:count] = unused
        result
      end
    end
  end
end
