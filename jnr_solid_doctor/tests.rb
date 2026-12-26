module JNR
  module SolidDoctor
    # Builds known shapes, checks what Solid Doctor says about them, repairs them,
    # and then erases them again. Best run in an empty model.
    # Run it in the Ruby Console: JNR::SolidDoctor.run_tests
    module Tests
      module_function

      # name => [shape, expected problems, volume after Fix All (nil = no repair test)]
      def cases
        box = box_faces([0, 0, 0], [10, 10, 10])
        cavity = box_faces([3, 3, 3], [7, 7, 7]).map(&:reverse)
        left = box_faces([0, 0, 0], [10, 10, 10])
        right = box_faces([10, 0, 0], [20, 10, 10])
        flap = [[0, 0, 10], [10, 0, 10], [10, -5, 15], [0, -5, 15]]
        outline = [[[0, 0, 0], [10, 0, 0]], [[10, 0, 0], [10, 10, 0]],
                   [[10, 10, 0], [0, 10, 0]], [[0, 10, 0], [0, 0.1, 0]]]
        {
          'clean box' => [{ faces: box }, {}, 1000.0],
          'box with a hollow inside' => [{ faces: box + cavity }, {}, 936.0],
          'very thin plate' => [{ faces: box_faces([0, 0, 0], [10, 10, 0.002]) }, {}, 0.2],
          'two boxes touching at a corner' =>
            [{ faces: box + box_faces([10, 10, 10], [20, 20, 20]) }, { corner: 1 }, nil],
          'box buried in a box' => [{ faces: box + box_faces([3, 3, 3], [7, 7, 7]) }, { buried: 1 }, nil],
          'missing face' => [{ faces: box[0..-2] }, { hole: 1 }, 1000.0],
          'flap' => [{ faces: box + [flap] }, { flap: 1 }, 1000.0],
          # right[4] is the x = 10 side, the partition both halves share
          'internal face' => [{ faces: left + right - [right[4]] }, { internal: 1 }, 2000.0],
          'stray edge' => [{ faces: box, lines: [[[3, 3, 3], [6, 6, 6]]] }, { stray: 1 }, 1000.0],
          'reversed face' => [{ faces: [box[0].reverse] + box[1..-1] }, { reversed: 1 }, 1000.0],
          'small gap' => [{ faces: [], lines: outline }, { gap: 1 }, nil],
          'two boxes overlapping' =>
            [{ faces: box + box_faces([5, 5, 5], [15, 15, 15]) }, { crossing: 1 }, 1875.0],
          'overlap beside a hollow' =>
            [{ faces: box + box_faces([1, 1, 1], [3, 3, 3]).map(&:reverse) + box_faces([5, 5, 5], [15, 15, 15]) },
             { crossing: 1 }, 1867.0],
          'overlap reaching into a hollow' =>
            [{ faces: box + box_faces([3, 3, 3], [8, 8, 8]).map(&:reverse) + box_faces([5, 5, 5], [15, 15, 15]) },
             { crossing: 1 }, 1777.0],
          'two boxes sharing an edge' =>
            [{ faces: box + box_faces([10, 10, 0], [20, 20, 10]) }, { pinch: 1 }, nil]
        }
      end

      # Outward-facing sides: bottom, top, front, back, left, right.
      def box_faces(low, high)
        a, b, c = low
        x, y, z = high
        [
          [[a, b, c], [a, y, c], [x, y, c], [x, b, c]],
          [[a, b, z], [x, b, z], [x, y, z], [a, y, z]],
          [[a, b, c], [x, b, c], [x, b, z], [a, b, z]],
          [[a, y, c], [a, y, z], [x, y, z], [x, y, c]],
          [[a, b, c], [a, b, z], [a, y, z], [a, y, c]],
          [[x, b, c], [x, y, c], [x, y, z], [x, b, z]]
        ]
      end

      def run
        model = Sketchup.active_model
        results = []
        before = model.entities.to_a
        definitions = model.definitions.to_a
        begin
          cases.each do |name, (shape, expected, volume)|
            results << check(name) { try_shape(model, shape, expected, volume) }
          end
          results << check('two spheres overlapping') { try_spheres(model) }
          results << check('three spheres, deep overlap') { try_deep(model) }
          results << check('combine groups into one solid') { try_combine(model) }
          results << check('join separate objects') { try_several(model) }
          results << check('a component stays a component') { try_component(model) }
          results << check('join separate components') { try_components(model) }
          results << check('one shape wholly inside another') { try_buried(model) }
          results << check('join one that is inside out') { try_inside_out(model) }
          results << check('nested group') { try_nested(model) }
          results << check('a failed check does not stop a scan') { try_failure }
        ensure
          # erased rather than rolled back, which is easier on SketchUp
          added = model.entities.to_a - before
          act(model) { model.entities.erase_entities(added) } unless added.empty?
          act(model) { Components.tidy(model, definitions) }
        end
        failed = results.count { |ok| !ok }
        puts "#{results.size - failed} passed, #{failed} failed (SketchUp #{Sketchup.version})"
        failed.zero?
      end

      # Each change is a step of its own, as in real use. SketchUp can get stuck
      # when saving after something was built and joined in one step.
      def act(model)
        model.start_operation('Solid Doctor: Tests', true)
        result = yield
        model.commit_operation
        result
      rescue StandardError
        model.abort_operation
        raise
      end

      # The block returns nil when all is well, or a description of what is wrong.
      def check(name)
        problem = begin
          yield
        rescue StandardError => e
          "#{e.class}: #{e.message} (#{(e.backtrace || []).first})"
        end
        puts problem ? "FAIL  #{name}: #{problem}" : "ok    #{name}"
        problem.nil?
      end

      def build(model, shape)
        act(model) { build_shape(model, shape) }
      end

      def build_shape(model, shape)
        group = model.entities.add_group
        entities = group.definition.entities
        made = shape[:faces].map do |pts|
          [entities.add_face(pts.map { |p| Geom::Point3d.new(*p) }), pts]
        end
        # SketchUp picks a direction itself, so set it once everything is there
        made.each do |face, pts|
          wanted = Vec.newell(pts.map { |p| p.map(&:to_f) })
          face.reverse! if Vec.dot(face.normal.to_a, wanted) < 0
        end
        (shape[:lines] || []).each do |a, b|
          entities.add_line(Geom::Point3d.new(*a), Geom::Point3d.new(*b))
        end
        group
      end

      def problems(group)
        Analyzer.new(group.definition.entities).run.group_by(&:type)
                .map { |type, list| [type, list.size] }.to_h
      end

      def try_shape(model, shape, expected, volume)
        group = build(model, shape)
        found = problems(group)
        return "expected #{expected}, found #{found}" unless found == expected
        return nil unless volume
        act(model) { Repair.fix_all(group.definition.entities, [group]) }
        group = act(model) { Joiner.join(model, group) } if found.key?(:crossing)
        left = problems(group)
        return "still has #{left} after repair" unless left.empty?
        return 'not solid after repair' unless group.manifold?
        return "volume is #{group.volume}, expected #{volume}" if (group.volume - volume).abs > 0.01
        nil
      end

      def sphere_faces(centre, radius, around = 24, up = 12)
        at = lambda do |i, j|
          a = 2 * Math::PI * (i % around) / around
          b = Math::PI * j / up
          [centre[0] + radius * Math.sin(b) * Math.cos(a), centre[1] + radius * Math.sin(b) * Math.sin(a),
           centre[2] + radius * Math.cos(b)]
        end
        (0...around).flat_map do |i|
          (0...up).map do |j|
            quad = [at.call(i, j), at.call(i, j + 1), at.call(i + 1, j + 1), at.call(i + 1, j)]
            next quad[0, 3] if j.zero?
            j == up - 1 ? [quad[0], quad[1], quad[3]] : quad
          end
        end
      end

      # The second sphere is off the grid of the first, as in a real model.
      def try_spheres(model)
        group = build(model, faces: sphere_faces([0, 0, 0], 20) + sphere_faces([21.3, 4.7, 3.1], 17))
        separate = group.volume
        return 'the quick scan test missed it' unless Scanner.shells_may_overlap?(group.definition.entities)
        found = problems(group)
        return "expected one crossing, found #{found}" unless found == { crossing: 1 }
        group = act(model) { Joiner.join(model, group) }
        left = problems(group)
        return "still has #{left} after repair" unless left.empty?
        return 'not solid after repair' unless group.manifold?
        return "volume #{group.volume} did not drop from #{separate}" unless group.volume < separate * 0.98
        nil
      end

      # Far more than DELETE_LIMIT is buried here, and that has to be fine.
      def try_deep(model)
        faces = [[0, 0, 0], [9.3, 2.1, 1.7], [4.1, 7.9, -5.3]].flat_map { |c| sphere_faces(c, 12) }
        group = build(model, faces: faces)
        joined?(act(model) { Joiner.join(model, group) })
      end

      def try_combine(model)
        outer = act(model) { boxes_in_a_group(model) }
        outer = act(model) { Joiner.join(model, outer) }
        return 'there are still groups inside' unless Repair.nested(outer.definition.entities).empty?
        # 3000 - 125 - 343 - 8 for the overlaps, + 8 for the part all three share
        joined?(outer) || ((outer.volume - 2532).abs > 0.01 ? "volume is #{outer.volume}, expected 2532" : nil)
      end

      def boxes_in_a_group(model)
        outer = model.entities.add_group
        [[0, 0, 0], [5, 5, 5], [8, 8, 8]].each do |a|
          low = a.map(&:to_f)
          inner = outer.definition.entities.add_group
          box_faces(low, low.map { |c| c + 10 }).each do |pts|
            face = inner.definition.entities.add_face(pts.map { |p| Geom::Point3d.new(*p) })
            face.reverse! if Vec.dot(face.normal.to_a, Vec.newell(pts)) < 0
          end
        end
        outer
      end

      # The same three boxes, side by side in the model.
      def try_several(model)
        solids = [[0, 0, 0], [5, 5, 5], [8, 8, 8]].map do |a|
          build(model, faces: box_faces(a.map(&:to_f), a.map { |c| c + 10.0 }))
        end
        joined = act(model) { Joiner.join_several(model, solids) }
        return 'the originals are still there' if solids.any?(&:valid?)
        joined?(joined) || ((joined.volume - 2532).abs > 0.01 ? "volume is #{joined.volume}, expected 2532" : nil)
      end

      def build_component(model, name, *shapes)
        group = build(model, faces: shapes.flatten(1))
        act(model) do
          made = group.to_component
          made.definition.name = name
          made
        end
      end

      def try_component(model)
        one = build_component(model, 'SD test A', box_faces([0, 0, 0], [10, 10, 10]), box_faces([5, 5, 5], [15, 15, 15]))
        name = one.definition.name
        far = Geom::Transformation.new([100, 0, 0])
        two = act(model) { model.entities.add_instance(one.definition, far) }
        act(model) { two.name = 'copy' }
        joined = act(model) { Joiner.join(model, one) }
        return 'it became a group' if joined.definition.group?
        return 'the copies are not linked any more' unless two.valid? && two.definition == joined.definition
        return "the name is #{joined.definition.name}" unless joined.definition.name == name
        return 'the copy lost its name' unless two.name == 'copy'
        return 'the copy has moved' unless (two.bounds.min.x - 100).abs < 0.01
        joined?(joined) || ((joined.volume - 1875).abs > 0.01 ? "volume is #{joined.volume}, expected 1875" : nil)
      end

      # B is used elsewhere as well, so the joined one may not take its name.
      def try_components(model)
        one = build_component(model, 'SD test B', box_faces([0, 0, 0], [10, 10, 10]))
        two = build_component(model, 'SD test C', box_faces([5, 5, 5], [15, 15, 15]))
        first = one.definition
        names = [one, two].map { |i| i.definition.name }
        away = act(model) { model.entities.add_instance(first, Geom::Transformation.new([200, 0, 0])) }
        joined = act(model) { Joiner.join_several(model, [one, two], names[0]) }
        return 'it became a group' if joined.definition.group?
        return 'the other copy was changed' unless away.valid? && away.definition == first && first.name == names[0]
        return 'two components have the same name' if joined.definition.name == names[0]
        return "the volume is #{joined.volume}, expected 1875" if (joined.volume - 1875).abs > 0.01
        three = build_component(model, 'SD test D', box_faces([-5, -5, -5], [2, 2, 2]))
        name = three.definition.name
        joined = act(model) { Joiner.join_several(model, [joined, three], name) }
        return "the name is #{joined.definition.name}, not #{name}" unless joined.definition.name == name
        joined?(joined) || ((joined.volume - 2210).abs > 0.01 ? "volume is #{joined.volume}, expected 2210" : nil)
      end

      # The second box is inside the first, and the third runs through both.
      def try_buried(model)
        group = build(model, faces: box_faces([0, 0, 0], [20, 20, 20]) + box_faces([3, 3, 3], [12, 12, 12]) +
                                    box_faces([8, 8, 8], [15, 15, 30]))
        joined = act(model) { Joiner.join(model, group) }
        joined?(joined) || ((joined.volume - 8490).abs > 0.01 ? "volume is #{joined.volume}, expected 8490" : nil)
      end

      # One box inside out, one with a single face the wrong way round.
      def try_inside_out(model)
        one = build(model, faces: box_faces([0, 0, 0], [10, 10, 10]).map(&:reverse))
        faces = box_faces([5, 5, 5], [15, 15, 15])
        two = build(model, faces: [faces[0].reverse] + faces[1..-1])
        joined = act(model) { Joiner.join_several(model, [one, two]) }
        joined?(joined) || ((joined.volume - 1875).abs > 0.01 ? "volume is #{joined.volume}, expected 1875" : nil)
      end

      def joined?(group)
        left = problems(group)
        return "still has #{left} after joining" unless left.empty?
        group.manifold? ? nil : 'not solid after joining'
      end

      def try_nested(model)
        group = build(model, faces: box_faces([0, 0, 0], [10, 10, 10]))
        inside = act(model) do
          g = group.definition.entities.add_group
          g.definition.entities.add_face([[2, 2, 2], [4, 2, 2], [4, 4, 2]].map { |p| Geom::Point3d.new(*p) })
          g
        end
        return 'group was lost' unless inside.valid?
        found = problems(group)
        found == { nested: 1 } ? nil : "expected one nested object, found #{found}"
      end

      # Stands in for an object SketchUp cannot read.
      class Broken
        def valid?
          true
        end

        def definition
          raise RuntimeError, 'deliberate test error', []
        end
      end

      def try_failure
        row = Scanner.examine(Scanner::Row.new([Broken.new], 'deliberately broken object', {}, :pending))
        row.status == :failed ? nil : "status is #{row.status}"
      end
    end
  end
end
