require 'set'

module JNR
  module SolidDoctor
    # entities: what the fix touches. lines/polys: local coordinates, for highlighting.
    Issue = Struct.new(:type, :entities, :lines, :polys, :data)

    # Read-only. Looks at the faces and edges of one Entities collection and
    # returns a list of Issue objects. It never modifies the model.
    #
    # Inside/outside is decided with "face sides": around every edge the faces are
    # sorted by angle, and the sides that look into the same wedge of space are
    # merged. Each merged set bounds one region; the one with the largest signed
    # volume is the outside. Holes are closed with virtual faces first, so
    # internal and reversed faces are found even on a leaking model.
    class Analyzer
      MFace = Struct.new(:ref, :loops, :uses, :normal, :alive)
      MEdge = Struct.new(:ref, :a, :b, :uses) # uses: [[face_index, direction]]

      # Widest gap between two loose ends that is offered for closing.
      GAP_MAX = 5.0 / 25.4
      # Edges whose ends are this close are the same edge.
      SEAM_TOL = Vec::TOL * 2
      # Shorter crossings than this are ignored (inches).
      CROSS_MIN = 0.01

      def initialize(entities)
        @entities = entities
        @pos = {}
        @faces = []
        @edges = {}
        @issues = []
      end

      def run
        read
        find_foreign_objects
        weld_seams
        find_t_junctions
        @stray = @edges.keys.select { |k| @edges[k].uses.empty? }
        find_gaps
        find_flaps
        find_loose_sheets
        find_crossings
        holes = find_holes
        classify(holes)
        report_stray_edges
        @issues.sort_by { |i| TYPES[i.type][:order] }
      end

      # Only the faces that float loose or stick out. Much quicker than run.
      def stray_faces
        read
        weld_seams
        @stray = @edges.keys.select { |k| @edges[k].uses.empty? }
        find_flaps
        find_loose_sheets
        @issues.select { |i| i.type == :flap }.flat_map(&:entities).uniq
      end

      private

      # ---- reading ---------------------------------------------------------

      def point(vertex)
        @pos[vertex] ||= vertex.position.to_a.map(&:to_f)
      end

      def read
        @entities.grep(Sketchup::Edge).each do |e|
          point(e.start)
          point(e.end)
          @edges[e] = MEdge.new(e, e.start, e.end, [])
        end
        @entities.grep(Sketchup::Face).each do |f|
          index = @faces.size
          uses = []
          loops = f.loops.map do |loop|
            loop.edges.each do |e|
              direction = e.reversed_in?(f) ? -1 : 1
              uses << [e, direction]
              @edges[e].uses << [index, direction]
            end
            loop.vertices
          end
          @faces << MFace.new(f, loops, uses, f.normal.to_a.map(&:to_f), true)
        end
      end

      def find_foreign_objects
        @entities.each do |e|
          case e
          when Sketchup::Group, Sketchup::ComponentInstance
            @issues << Issue.new(:nested, [e], box_lines(e.bounds), [], nil)
          when Sketchup::Image
            @issues << Issue.new(:image, [e], box_lines(e.bounds), [], nil)
          end
        end
      end

      def box_lines(bb)
        c = (0..7).map { |i| bb.corner(i).to_a.map(&:to_f) }
        [[0, 1], [1, 3], [3, 2], [2, 0], [4, 5], [5, 7], [7, 6], [6, 4],
         [0, 4], [1, 5], [2, 6], [3, 7]].map { |i, j| [c[i], c[j]] }
      end

      def segment(edge)
        [@pos[edge.a], @pos[edge.b]]
      end

      def alive_uses(edge)
        edge.uses.select { |fi, _| @faces[fi].alive }
      end

      def polygons(face_index)
        ref = @faces[face_index].ref
        return [] unless ref
        mesh = ref.mesh(0)
        (1..mesh.count_polygons).map do |i|
          mesh.polygon_points_at(i).map { |p| p.to_a.map(&:to_f) }
        end
      end

      def face_issue(type, indices, data = nil)
        refs = indices.map { |i| @faces[i].ref }
        lines = refs.flat_map(&:edges).uniq.map { |e| @edges[e] && segment(@edges[e]) }.compact
        @issues << Issue.new(type, refs, lines, indices.flat_map { |i| polygons(i) }, data)
      end

      # ---- seams -----------------------------------------------------------

      # Finds edges lying on top of each other, reports them, and then treats
      # each pair as one edge so the rest of the inspection sees the real shape.
      def weld_seams
        open = @edges.keys.select { |k| @edges[k].uses.size <= 1 }
        middle = open.map { |k| [k, Vec.scale(Vec.add(*segment(@edges[k])), 0.5)] }
        middle.sort_by! { |_, p| p[0] }
        pairs = []
        taken = Set.new
        middle.each_with_index do |(k, p), i|
          next if taken.include?(k)
          j = i + 1
          while j < middle.size && middle[j][1][0] - p[0] <= SEAM_TOL
            other = middle[j][0]
            j += 1
            next if taken.include?(other)
            next if @edges[k].uses.empty? && @edges[other].uses.empty?
            match = ends_match(@edges[k], @edges[other])
            next unless match
            pairs << [k, other, match]
            taken << k << other
            break
          end
        end
        return if pairs.empty?

        report_seams(pairs)
        merge(pairs)
      end

      # {vertex of second => vertex of first}, or nil when they differ.
      def ends_match(one, two)
        near = ->(a, b) { Vec.length(Vec.sub(@pos[a], @pos[b])) <= SEAM_TOL }
        if near.call(one.a, two.a) && near.call(one.b, two.b)
          { two.a => one.a, two.b => one.b }
        elsif near.call(one.a, two.b) && near.call(one.b, two.a)
          { two.b => one.a, two.a => one.b }
        end
      end

      # One issue per continuous run of seam.
      def report_seams(pairs)
        runs = []
        pairs.each do |pair|
          ends = segment(@edges[pair[0]]).map { |p| p.map { |c| c.round(2) } }
          touching = runs.select { |r| ends.any? { |e| r[:ends].include?(e) } }
          run = { ends: Set.new(ends), pairs: [pair] }
          touching.each do |r|
            run[:ends].merge(r[:ends])
            run[:pairs].concat(r[:pairs])
            runs.delete(r)
          end
          runs << run
        end
        runs.each do |run|
          refs = run[:pairs].flat_map { |a, b, _| [@edges[a].ref, @edges[b].ref] }
          lines = run[:pairs].map { |a, _, _| segment(@edges[a]) }
          @issues << Issue.new(:seam, refs, lines, [], lines)
        end
      end

      def merge(pairs)
        canon = {}
        root = lambda do |v|
          v = canon[v] while canon[v]
          v
        end
        pairs.each do |_, _, match|
          match.each do |from, to|
            a = root.call(from)
            b = root.call(to)
            canon[a] = b unless a == b
          end
        end
        @edges.each_value do |e|
          e.a = root.call(e.a)
          e.b = root.call(e.b)
        end
        @faces.each { |f| f.loops = f.loops.map { |loop| loop.map { |v| root.call(v) } } }

        pairs.each do |keep, drop, _|
          kept = @edges[keep]
          gone = @edges.delete(drop)
          flip = gone.a == kept.a ? 1 : -1
          gone.uses.each do |fi, direction|
            kept.uses << [fi, direction * flip]
            @faces[fi].uses.map! { |k, d| k == drop ? [keep, d * flip] : [k, d] }
          end
        end
      end

      # ---- gaps ------------------------------------------------------------

      # Two line ends that stop just short of each other.
      def find_gaps
        at = Hash.new { |h, k| h[k] = [] }
        @edges.each do |k, e|
          next if e.uses.size > 1
          at[e.a] << k
          at[e.b] << k
        end
        ends = at.keys.select { |v| at[v].size == 1 }
        return if ends.size < 2 || ends.size > 4000

        candidates = []
        ends.sort_by! { |v| @pos[v][0] }
        ends.each_with_index do |v, i|
          j = i + 1
          while j < ends.size && @pos[ends[j]][0] - @pos[v][0] <= GAP_MAX
            w = ends[j]
            j += 1
            next if at[v][0] == at[w][0]
            d = Vec.length(Vec.sub(@pos[v], @pos[w]))
            candidates << [d, v, w] if d > SEAM_TOL && d <= GAP_MAX
          end
        end

        used = Set.new
        candidates.sort_by!(&:first)
        candidates.each do |_, v, w|
          next if used.include?(v) || used.include?(w)
          used << v << w
          line = [@pos[v], @pos[w]]
          refs = [@edges[at[v][0]].ref, @edges[at[w][0]].ref]
          @issues << Issue.new(:gap, refs, [line], [], line)
        end
      end

      # ---- T-junctions -----------------------------------------------------

      def find_t_junctions
        open = @edges.values.select { |e| e.uses.size <= 1 }
        vertices = open.flat_map { |e| [e.a, e.b] }.uniq
        # sorted along each axis, so an edge only looks at the points beside it
        sorted = (0..2).map { |a| vertices.each_with_index.map { |v, i| [@pos[v][a], i] }.sort }
        open.each do |edge|
          a, b = segment(edge)
          ab = Vec.sub(b, a)
          len = Vec.length(ab)
          next if len < Vec::TOL
          dir = Vec.scale(ab, 1.0 / len)
          hit = beside(sorted, a, b).select do |i|
            v = vertices[i]
            next false if v == edge.a || v == edge.b
            ap = Vec.sub(@pos[v], a)
            t = Vec.dot(ap, dir)
            next false if t <= Vec::TOL || t >= len - Vec::TOL
            Vec.length(Vec.sub(ap, Vec.scale(dir, t))) <= Vec::TOL
          end.min
          @issues << Issue.new(:split, [edge.ref], [segment(edge)], [], @pos[vertices[hit]]) if hit
        end
      end

      # Indices of the points level with the segment a-b, on the axis where there
      # are fewest of them.
      def beside(sorted, a, b)
        ranges = sorted.each_with_index.map do |list, axis|
          low, high = [a[axis], b[axis]].minmax
          from = (0...list.size).bsearch { |i| list[i][0] >= low - SEAM_TOL } || list.size
          to = (0...list.size).bsearch { |i| list[i][0] > high + SEAM_TOL } || list.size
          [to - from, list, from]
        end
        count, list, from = ranges.min_by(&:first)
        list[from, count].map(&:last)
      end

      # ---- flaps -----------------------------------------------------------

      # A flap has open edges that can never be part of a closed outline, and it
      # hangs off an edge that already has three or more faces.
      def find_flaps
        loop do
          border = @edges.keys.select { |k| alive_uses(@edges[k]).size == 1 }
          core = closed_part(border + @stray)
          dead = Set.new(border.reject { |k| core.include?(k) })
          break if dead.empty?
          removed = false
          patches.each do |patch|
            keys = patch.flat_map { |i| @faces[i].uses.map(&:first) }.uniq
            next unless keys.any? { |k| dead.include?(k) }
            next unless keys.any? { |k| alive_uses(@edges[k]).size > 2 }
            patch.each { |i| @faces[i].alive = false }
            face_issue(:flap, patch)
            removed = true
          end
          break unless removed
        end
      end

      # Drop edges with a free end until only edges that can form loops remain.
      def closed_part(keys)
        at = Hash.new { |h, k| h[k] = [] }
        keys.each do |k|
          at[@edges[k].a] << k
          at[@edges[k].b] << k
        end
        alive = Set.new(keys)
        queue = at.keys.select { |v| at[v].size == 1 }
        until queue.empty?
          v = queue.pop
          k = at[v].find { |x| alive.include?(x) }
          next unless k
          alive.delete(k)
          other = @edges[k].a == v ? @edges[k].b : @edges[k].a
          queue << other if at[other].count { |x| alive.include?(x) } == 1
        end
        alive
      end

      # Groups of living faces. join: which shared edges connect two faces.
      def connected(indices, join)
        pool = Set.new(indices)
        groups = []
        until pool.empty?
          first = pool.first
          pool.delete(first)
          group = [first]
          stack = [first]
          until stack.empty?
            @faces[stack.pop].uses.each do |key, _|
              uses = alive_uses(@edges[key])
              next unless join.call(uses)
              uses.each do |fi, _|
                next unless pool.delete?(fi)
                group << fi
                stack << fi
              end
            end
          end
          groups << group
        end
        groups
      end

      def alive_faces
        (0...@faces.size).select { |i| @faces[i].alive }
      end

      def patches
        connected(alive_faces, ->(uses) { uses.size == 2 })
      end

      def components
        connected(alive_faces, ->(_) { true })
      end

      # A flat piece with open edges and nothing branching off it.
      def find_loose_sheets
        components.each do |group|
          keys = group.flat_map { |i| @faces[i].uses.map(&:first) }.uniq
          next if keys.any? { |k| alive_uses(@edges[k]).size > 2 }
          # closed on every side: a very thin plate, not a loose sheet
          next if keys.none? { |k| alive_uses(@edges[k]).size == 1 }
          n = @faces[group[0]].normal
          origin = @pos[@faces[group[0]].loops[0][0]]
          flat = group.all? do |i|
            @faces[i].loops.flatten.all? { |v| Vec.dot(Vec.sub(@pos[v], origin), n).abs <= Vec::TOL * 2 }
          end
          next unless flat
          group.each { |i| @faces[i].alive = false }
          face_issue(:flap, group)
        end
      end

      # ---- crossings -------------------------------------------------------

      # Faces that pass through each other with no edge where they meet. One issue
      # for the whole object, because they are all joined at once.
      def find_crossings
        @crossing = Set.new
        @crossing_pairs = []
        checked = crossing_candidates
        return if checked.empty?
        corners = Hash.new { |h, fi| h[fi] = Set.new(@faces[fi].loops.flatten) }
        lines = []
        close_pairs(checked) do |s, t|
          a = s[:face]
          b = t[:face]
          next if clear_of?(s[:pts], t) || clear_of?(t[:pts], s)
          # faces that share a corner are already joined there
          next if corners[a].intersect?(corners[b])
          line = crossing_line(s, t)
          next unless line
          lines << line
          @crossing << a << b
          @crossing_pairs << [a, b]
        end
        return if lines.empty?
        refs = @crossing.map { |fi| @faces[fi].ref }
        @issues << Issue.new(:crossing, refs, lines, [], nil)
      end

      # Only faces inside the box of another shell can cross it, so an ordinary
      # one-piece object costs nothing here. A shell with branching edges may be a
      # half-finished cut, so it is also checked against itself.
      def crossing_candidates
        shells = components
        shell_of = {}
        shells.each_with_index { |g, i| g.each { |fi| shell_of[fi] = i } }
        @branching = Set.new
        @edges.each_value do |e|
          uses = alive_uses(e)
          @branching << shell_of[uses[0][0]] if uses.size > 2
        end
        return [] if shells.size < 2 && @branching.empty?
        box = {}
        shell_of.each_key { |fi| box[fi] = box_of(@faces[fi].loops[0].map { |v| @pos[v] }) }
        whole = shells.map { |g| box_of(g.flat_map { |fi| box[fi] }) }
        checked = shells.each_with_index.flat_map do |g, i|
          next g if @branching.include?(i)
          others = whole.each_index.select { |j| j != i && boxes_meet?(whole[i], whole[j]) }
          g.select { |fi| others.any? { |j| boxes_meet?(box[fi], whole[j]) } }
        end
        crossing_triangles(checked, shell_of)
      end

      def box_of(pts)
        [(0..2).map { |a| pts.map { |p| p[a] }.min }, (0..2).map { |a| pts.map { |p| p[a] }.max }]
      end

      def boxes_meet?(one, two)
        (0..2).all? { |a| one[0][a] <= two[1][a] + SEAM_TOL && two[0][a] <= one[1][a] + SEAM_TOL }
      end

      def crossing_triangles(indices, shell_of)
        items = []
        indices.each do |fi|
          triangles(fi).each do |t|
            n = Vec.unit(Vec.newell(t))
            next if Vec.length(n) < 0.5
            low, high = box_of(t)
            items << { id: items.size, face: fi, shell: shell_of[fi], pts: t, normal: n, low: low, high: high }
          end
        end
        items
      end

      # Yields every pair of triangles whose boxes overlap, once. Splits space in
      # halves so that detailed objects do not need every pair compared.
      # Runs very often, so it is written out instead of using small helpers.
      def close_pairs(items, depth = 0, seen = {}, &block)
        if items.size > 12 && depth < 30
          axis = (0..2).max_by { |a| items.map { |i| i[:high][a] }.max - items.map { |i| i[:low][a] }.min }
          middle = items.map { |i| i[:low][axis] + i[:high][axis] }.sort[items.size / 2] / 2.0
          one = items.select { |i| i[:low][axis] <= middle + SEAM_TOL }
          two = items.select { |i| i[:high][axis] >= middle - SEAM_TOL }
          if one.size + two.size < items.size * 1.8
            close_pairs(one, depth + 1, seen, &block)
            close_pairs(two, depth + 1, seen, &block)
            return
          end
        end
        items.each_with_index do |s, i|
          x0, y0, z0 = s[:low]
          x1, y1, z1 = s[:high]
          shell = s[:shell]
          j = i + 1
          while j < items.size
            t = items[j]
            j += 1
            next if shell == t[:shell] && (s[:face] == t[:face] || !@branching.include?(shell))
            low = t[:low]
            high = t[:high]
            next if x0 > high[0] + SEAM_TOL || low[0] > x1 + SEAM_TOL ||
                    y0 > high[1] + SEAM_TOL || low[1] > y1 + SEAM_TOL ||
                    z0 > high[2] + SEAM_TOL || low[2] > z1 + SEAM_TOL
            a = s[:id]
            b = t[:id]
            key = a < b ? (a << 32) | b : (b << 32) | a
            next if seen[key]
            seen[key] = true
            block.call(s, t)
          end
        end
      end

      # True when the whole triangle is on one side of the other's plane.
      def clear_of?(pts, other)
        n = other[:normal]
        o = other[:pts][0]
        above = below = false
        pts.each do |p|
          h = (p[0] - o[0]) * n[0] + (p[1] - o[1]) * n[1] + (p[2] - o[2]) * n[2]
          return false if h.abs <= SEAM_TOL
          h > 0 ? above = true : below = true
        end
        !(above && below)
      end

      # The stretch where two triangles meet, or nil if they do not cross there.
      def crossing_line(s, t)
        dir = Vec.cross(s[:normal], t[:normal])
        return nil if Vec.length(dir) < 1e-4
        dir = Vec.unit(dir)
        one = plane_cut(s[:pts], t[:pts][0], t[:normal])
        two = one && plane_cut(t[:pts], s[:pts][0], s[:normal])
        return nil unless two
        base = one[0]
        spans = [one, two].map { |pts| pts.map { |p| Vec.dot(Vec.sub(p, base), dir) }.minmax }
        from = spans.map(&:first).max
        to = spans.map(&:last).min
        return nil if to - from < CROSS_MIN
        middle = Vec.add(base, Vec.scale(dir, (from + to) / 2.0))
        # two outlines touching is a border, not a crossing
        return nil if on_outline?(s[:face], middle) && on_outline?(t[:face], middle)
        [from, to].map { |x| Vec.add(base, Vec.scale(dir, x)) }
      end

      # Where a triangle meets a plane: two or more points, or nil.
      def plane_cut(pts, origin, normal)
        heights = pts.map do |p|
          h = Vec.dot(Vec.sub(p, origin), normal)
          h.abs <= SEAM_TOL ? 0.0 : h
        end
        return nil if heights.all?(&:zero?)
        found = pts.each_index.select { |i| heights[i].zero? }.map { |i| pts[i] }
        pts.each_index do |i|
          a = heights[i - 1]
          b = heights[i]
          next unless a * b < 0
          found << Vec.add(pts[i - 1], Vec.scale(Vec.sub(pts[i], pts[i - 1]), a / (a - b)))
        end
        found.size < 2 ? nil : found
      end

      def on_outline?(face_index, point)
        @faces[face_index].loops.any? do |loop|
          loop.each_index.any? { |i| on_segment?(point, @pos[loop[i - 1]], @pos[loop[i]]) }
        end
      end

      # ---- holes -----------------------------------------------------------

      # Returns [{faces: [virtual face indices], issue: Issue}]
      def find_holes
        border = @edges.keys.select { |k| alive_uses(@edges[k]).size == 1 }
        return [] if border.empty?

        degree = Hash.new(0)
        border.each do |k|
          degree[@edges[k].a] += 1
          degree[@edges[k].b] += 1
        end
        border_vertices = Set.new(degree.keys)

        need = {}
        border.each do |k|
          # An open edge between two junctions needs a face on both sides.
          junction = degree[@edges[k].a] >= 3 && degree[@edges[k].b] >= 3
          need[k] = junction ? 2 : 1
        end
        @stray.each do |k|
          e = @edges[k]
          need[k] = 2 if border_vertices.include?(e.a) && border_vertices.include?(e.b)
        end

        adjacency = Hash.new { |h, k| h[k] = [] }
        need.each_key do |k|
          adjacency[@edges[k].a] << [k, @edges[k].b]
          adjacency[@edges[k].b] << [k, @edges[k].a]
        end

        cycles = []
        unfilled = []
        # Plain border edges first so shared ones are still available to both sides.
        border.sort_by { |k| need[k] }.each do |start|
          while need[start] > 0
            path = shortest_cycle(start, adjacency, need)
            break unless path
            vertices, keys = path
            pts = vertices.map { |v| @pos[v] }
            break if Vec.degenerate?(pts) || same_as_face?(vertices)
            # a large twisted outline cannot be closed without guessing
            break if vertices.size > 40 && !Vec.planar?(pts)
            keys.each { |k| need[k] -= 1 }
            cycles << vertices
          end
          unfilled << start if need[start] > 0 && cycles.none? { |c| uses_edge?(c, start) }
        end

        report_open_edges(unfilled)
        build_hole_faces(cycles)
      end

      def uses_edge?(cycle, key)
        a = cycle.index(@edges[key].a)
        b = cycle.index(@edges[key].b)
        return false unless a && b
        d = (a - b).abs
        d == 1 || d == cycle.size - 1
      end

      def shortest_cycle(start, adjacency, need)
        from = @edges[start].b
        goal = @edges[start].a
        came = { from => nil }
        queue = [from]
        head = 0
        while head < queue.size
          v = queue[head]
          head += 1
          break if v == goal
          adjacency[v].each do |key, other|
            next if key == start || need[key] <= 0 || came.key?(other)
            came[other] = [v, key]
            queue << other
          end
        end
        return nil unless came.key?(goal)
        vertices = [goal]
        keys = [start]
        v = goal
        while came[v]
          v, key = came[v]
          vertices << v
          keys << key
        end
        [vertices, keys]
      end

      def same_as_face?(vertices)
        # looked up once: no face comes or goes while holes are being traced
        @outlines ||= Set.new(alive_faces.select { |i| @faces[i].loops.size == 1 }.map { |i| Set.new(@faces[i].loops[0]) })
        @outlines.include?(Set.new(vertices))
      end

      def report_open_edges(keys)
        return if keys.empty?
        @unfilled = Set.new(keys)
        # borders that only exist because of a T-junction are reported as that
        splits = @issues.select { |i| i.type == :split }.map { |i| i.lines[0] }
        keys = keys.reject do |k|
          splits.any? { |a, b| segment(@edges[k]).all? { |p| on_segment?(p, a, b) } }
        end
        return if keys.empty?
        refs = keys.map { |k| @edges[k].ref }
        @issues << Issue.new(:open, refs, keys.map { |k| segment(@edges[k]) }, [], nil)
      end

      def on_segment?(p, a, b)
        ab = Vec.sub(b, a)
        dir = Vec.unit(ab)
        ap = Vec.sub(p, a)
        t = Vec.dot(ap, dir)
        t >= -Vec::TOL && t <= Vec.length(ab) + Vec::TOL &&
          Vec.length(Vec.sub(ap, Vec.scale(dir, t))) <= Vec::TOL * 2
      end

      # Cut a bent outline into flat pieces.
      def split_planar(vertices)
        pts = vertices.map { |v| @pos[v] }
        return [vertices] if Vec.planar?(pts)
        n = vertices.size
        best = nil
        (0...n).each do |i|
          (i + 2...n).each do |j|
            next if i == 0 && j == n - 1
            one = vertices[i..j]
            two = vertices[j..-1] + vertices[0..i]
            [[one, two], [two, one]].each do |flat, rest|
              fp = flat.map { |v| @pos[v] }
              next if !Vec.planar?(fp) || Vec.degenerate?(fp)
              rest_flat = Vec.planar?(rest.map { |v| @pos[v] })
              score = [rest_flat ? 1 : 0, flat.size]
              best = [score, flat, rest] if best.nil? || (score <=> best[0]) > 0
            end
          end
          break if n > 80 && best
        end
        return [vertices[0, 3]] + split_planar([vertices[0]] + vertices[2..-1]) unless best
        [best[1]] + split_planar(best[2])
      end

      # Pieces lying inside another piece on the same plane become its openings.
      def build_hole_faces(cycles)
        flat = []
        cycles.each do |c|
          pieces = split_planar(c)
          pieces.each { |p| flat << { loop: p, bent: pieces.size > 1, group: c.object_id } }
        end
        flat.reject! { |f| Vec.degenerate?(f[:loop].map { |v| @pos[v] }) }
        flat.each do |f|
          pts = f[:loop].map { |v| @pos[v] }
          f[:pts] = pts
          f[:area] = Vec.length(Vec.newell(pts))
          f[:normal] = Vec.unit(Vec.newell(pts))
        end
        flat.sort_by! { |f| -f[:area] }

        rings = []
        flat.each do |f|
          host = nil
          unless f[:bent]
            host = rings.find do |r|
              o = r[:outer]
              !o[:bent] &&
                (f[:loop] & o[:loop]).empty? &&
                f[:pts].all? { |p| Vec.dot(Vec.sub(p, o[:pts][0]), o[:normal]).abs <= Vec::TOL * 2 } &&
                Vec.inside_polygon?(f[:pts][0], o[:pts], o[:normal])
            end
          end
          if host
            host[:inner] << f
          else
            rings << { outer: f, inner: [] }
          end
        end

        grouped = rings.group_by { |r| r[:outer][:group] }.values
        grouped.map do |set|
          indices = set.map { |r| add_virtual_face(r) }
          lines = set.flat_map { |r| ([r[:outer]] + r[:inner]).flat_map { |f| loop_lines(f[:pts]) } }
          polys = set.flat_map { |r| fan(r[:outer][:pts]) }
          data = set.map do |r|
            { outer: r[:outer][:pts], inner: r[:inner].map { |f| f[:pts] }, bent: r[:outer][:bent] }
          end
          borders = set.flat_map { |r| ([r[:outer]] + r[:inner]).flat_map { |f| loop_keys(f[:loop]) } }
          refs = borders.uniq.map { |k| @edges[k] && @edges[k].ref }.compact
          issue = Issue.new(:hole, refs, lines, polys, data)
          @issues << issue
          { faces: indices, issue: issue }
        end
      end

      def loop_lines(pts)
        pts.each_index.map { |i| [pts[i - 1], pts[i]] }
      end

      def fan(pts)
        (1...pts.size - 1).map { |i| [pts[0], pts[i], pts[i + 1]] }
      end

      def key_between(a, b)
        @by_pair ||= @edges.each_with_object({}) do |(k, e), h|
          h[[e.a, e.b]] = k
          h[[e.b, e.a]] = k
        end
        @by_pair[[a, b]] ||= begin
          key = [:virtual, a, b]
          @edges[key] = MEdge.new(nil, a, b, [])
          @by_pair[[b, a]] = key
        end
      end

      def loop_keys(vertices)
        vertices.each_index.map { |i| key_between(vertices[i - 1], vertices[i]) }
      end

      def add_virtual_face(ring)
        index = @faces.size
        normal = ring[:outer][:normal]
        loops = [ring[:outer][:loop]]
        ring[:inner].each do |f|
          # openings run the opposite way round
          loops << (Vec.dot(f[:normal], normal) > 0 ? f[:loop].reverse : f[:loop])
        end
        uses = []
        loops.each do |loop|
          loop.each_index do |i|
            a = loop[i]
            b = loop[(i + 1) % loop.size]
            key = key_between(a, b)
            direction = @edges[key].a == a ? 1 : -1
            uses << [key, direction]
            @edges[key].uses << [index, direction]
          end
        end
        @faces << MFace.new(nil, loops, uses, normal, true)
        index
      end

      # ---- inside / outside ------------------------------------------------

      def classify(holes)
        @expected = {} # face index => true when the front should stay where it is
        groups = components
        shells = groups.map { |g| trace(g) }
        reversed = []
        internal = []
        buried = []
        shells.each_with_index do |shell, gi|
          next unless shell
          around = depth(gi, shells, crossing_partners(gi, groups))
          # Counting shells only works while they do not overlap. Once they do, a
          # shell inside can be a hollow or a buried solid. Only the way it faces
          # now tells which, so believe that.
          cavity = @crossing_pairs.empty? ? around.odd? : around > 0 && faces_inward?(groups[gi], shell)
          if cavity && @crossing_pairs.empty? && faces_outward?(groups[gi], shell)
            # not some reversed faces but a whole shape, so it is not for us to say
            groups[gi].each { |fi| @expected[fi] = true }
            buried << groups[gi].select { |fi| @faces[fi].ref }
            next
          end
          groups[gi].each do |fi|
            front = shell[:outside].include?(fi * 2)
            back = shell[:outside].include?(fi * 2 + 1)
            if !front && !back
              internal << fi if @faces[fi].ref
            elsif front && back
              # both sides open to the outside: the surface leaks, leave it be
              next
            else
              keep = cavity ? back : front
              @expected[fi] = keep
              reversed << fi if !keep && @faces[fi].ref
            end
          end
        end

        inner = Set.new(internal)
        connected_subsets(internal).each { |g| face_issue(:internal, g) }
        connected_subsets(reversed).each { |g| face_issue(:reversed, g) }
        buried.each { |g| face_issue(:buried, g) }
        find_corners
        find_pinches(inner)
        orient_holes(holes, inner)
      end

      def connected_subsets(indices)
        pool = Set.new(indices)
        result = []
        until pool.empty?
          first = pool.first
          pool.delete(first)
          group = [first]
          stack = [first]
          until stack.empty?
            @faces[stack.pop].uses.each do |key, _|
              @edges[key].uses.each do |fi, _|
                next unless pool.delete?(fi)
                group << fi
                stack << fi
              end
            end
          end
          result << group
        end
        result
      end

      # Returns {outside: Set of face sides, triangles: [...]} or nil when the
      # component still has unfillable borders.
      def trace(group)
        keys = group.flat_map { |i| @faces[i].uses.map(&:first) }.uniq
        return nil if @unfilled && keys.any? { |k| @unfilled.include?(k) }

        parent = {}
        group.each { |i| parent[i * 2] = i * 2; parent[i * 2 + 1] = i * 2 + 1 }
        find = lambda do |x|
          while parent[x] != x
            parent[x] = parent[parent[x]]
            x = parent[x]
          end
          x
        end

        keys.each do |k|
          edge = @edges[k]
          uses = alive_uses(edge)
          next if uses.empty?
          d = Vec.unit(Vec.sub(@pos[edge.b], @pos[edge.a]))
          helper = d[0].abs < 0.9 ? [1.0, 0.0, 0.0] : [0.0, 1.0, 0.0]
          u = Vec.unit(Vec.cross(d, helper))
          v = Vec.cross(d, u)
          around = uses.map do |fi, direction|
            # w points from the edge into the face
            w = Vec.cross(@faces[fi].normal, Vec.scale(d, direction))
            [Math.atan2(Vec.dot(w, v), Vec.dot(w, u)), fi, direction]
          end
          around.sort_by!(&:first)
          around.each_with_index do |(_, fi, s), i|
            _, fj, t = around[(i + 1) % around.size]
            increasing = fi * 2 + (s > 0 ? 0 : 1)
            decreasing = fj * 2 + (t > 0 ? 1 : 0)
            parent[find.call(increasing)] = find.call(decreasing)
          end
        end

        volume = Hash.new(0.0)
        origin = @pos[@faces[group[0]].loops[0][0]]
        group.each do |i|
          v = 0.0
          @faces[i].loops.each do |loop|
            pts = loop.map { |x| Vec.sub(@pos[x], origin) }
            (1...pts.size - 1).each do |n|
              v += Vec.dot(pts[0], Vec.cross(pts[n], pts[n + 1])) / 6.0
            end
          end
          volume[find.call(i * 2)] += v
          volume[find.call(i * 2 + 1)] -= v
        end
        exterior = volume.max_by { |_, v| v }[0]
        outside = Set.new
        parent.keys.each { |side| outside << side if find.call(side) == exterior }
        { outside: outside, faces: group }
      end

      # The shells that this one runs through.
      def crossing_partners(index, groups)
        return [] if @crossing_pairs.empty?
        @shell_of ||= groups.each_with_index.flat_map { |g, i| g.map { |fi| [fi, i] } }.to_h
        @crossing_pairs.map { |pair| pair.map { |fi| @shell_of[fi] } }
                       .select { |pair| pair.include?(index) }.flatten.uniq - [index]
      end

      def faces_inward?(group, shell)
        inward = group.count { |fi| !shell[:outside].include?(fi * 2) && shell[:outside].include?(fi * 2 + 1) }
        inward * 2 > group.size
      end

      def faces_outward?(group, shell)
        group.all? { |fi| shell[:outside].include?(fi * 2) && !shell[:outside].include?(fi * 2 + 1) }
      end

      # Points where parts meet without sharing an edge there. Around an ordinary
      # corner you can walk from face to face, over the edges, and reach them all.
      def find_corners
        at = Hash.new { |h, k| h[k] = [] }
        skip = Set.new # open or branching edges are reported as something else
        @edges.each do |k, e|
          uses = alive_uses(e)
          next if uses.empty?
          (skip << e.a << e.b) && next unless uses.size == 2
          at[e.a] << [k, uses[0][0], uses[1][0]]
          at[e.b] << [k, uses[0][0], uses[1][0]]
        end
        at.each do |vertex, edges|
          # two separate rounds of faces need at least six edges
          next if edges.size < 6 || skip.include?(vertex)
          next if one_round?(edges)
          refs = edges.map { |k, _, _| @edges[k].ref }.compact
          lines = edges.map { |k, _, _| segment(@edges[k]) }
          @issues << Issue.new(:corner, refs, lines, [], @pos[vertex])
        end
      end

      def one_round?(edges)
        next_to = Hash.new { |h, k| h[k] = [] }
        edges.each do |_, one, two|
          next_to[one] << two
          next_to[two] << one
        end
        seen = { edges[0][1] => true }
        stack = [edges[0][1]]
        until stack.empty?
          next_to[stack.pop].each do |f|
            next if seen[f]
            seen[f] = true
            stack << f
          end
        end
        seen.size == next_to.size
      end

      # How many other shells surround this one (odd = it is a hollow cavity).
      # Shells in skip cross it, so they do not surround it.
      def depth(index, shells, skip = [])
        return 0 if shells.size < 2
        p = @pos[@faces[shells[index][:faces][0]].loops[0][0]]
        dir = Vec.unit([0.5773, 0.5791, 0.5756])
        count = 0
        shells.each_with_index do |other, i|
          next if i == index || other.nil? || skip.include?(i)
          # a shape can only surround what is inside its box
          other[:box] ||= box_of(other[:faces].flat_map { |fi| @faces[fi].loops[0] }.uniq.map { |v| @pos[v] })
          next unless boxes_meet?(other[:box], [p, p])
          hits = 0
          other[:faces].each do |fi|
            next unless other[:outside].include?(fi * 2) ^ other[:outside].include?(fi * 2 + 1)
            triangles(fi).each { |t| hits += 1 if Vec.ray_hits?(p, dir, t) }
          end
          count += 1 if hits.odd?
        end
        count
      end

      def triangles(fi)
        @triangles ||= {}
        @triangles[fi] ||= @faces[fi].ref ? polygons(fi) : fan(@faces[fi].loops[0].map { |v| @pos[v] })
      end

      def find_pinches(internal)
        keys = @edges.keys.select do |k|
          shell = alive_uses(@edges[k]).reject { |fi, _| internal.include?(fi) }
          shell.size > 2 && @edges[k].ref
        end
        return if keys.empty?
        refs = keys.map { |k| @edges[k].ref }
        @issues << Issue.new(:pinch, refs, keys.map { |k| segment(@edges[k]) }, [], nil)
      end

      # Tell the repair step which way each new face must point.
      def orient_holes(holes, internal)
        holes.each do |h|
          h[:faces].each_with_index do |fi, i|
            next unless @expected.key?(fi)
            n = @faces[fi].normal
            h[:issue].data[i][:normal] = @expected[fi] ? n : Vec.scale(n, -1)
          end
        end
      end

      # ---- stray edges -----------------------------------------------------

      def unfinished_outlines
        queue = @issues.select { |i| i.type == :gap }.flat_map(&:entities)
        at = Hash.new { |h, k| h[k] = [] }
        @stray.each do |k|
          at[@edges[k].a] << k
          at[@edges[k].b] << k
        end
        found = Set.new
        until queue.empty?
          ref = queue.pop
          next unless found.add?(ref)
          edge = @edges[ref]
          next unless edge
          [edge.a, edge.b].each { |v| at[v].each { |k| queue << @edges[k].ref } }
        end
        found
      end

      def report_stray_edges
        # edges the hole repair will reuse are not reported
        used = Set.new
        @issues.each { |i| used.merge(i.entities) if i.type == :hole }
        # nor is any line joined to a gap: it is an unfinished outline
        used.merge(unfinished_outlines)
        @stray.each do |k|
          ref = @edges[k].ref
          next if used.include?(ref)
          @issues << Issue.new(:stray, [ref], [segment(@edges[k])], [], nil)
        end
      end
    end
  end
end
