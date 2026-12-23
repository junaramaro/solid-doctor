module JNR
  module SolidDoctor
    # Small 3D helpers on plain [x, y, z] arrays (inches).
    module Vec
      TOL = 0.001 # SketchUp's own merge tolerance

      module_function

      def sub(a, b)
        [a[0] - b[0], a[1] - b[1], a[2] - b[2]]
      end

      def add(a, b)
        [a[0] + b[0], a[1] + b[1], a[2] + b[2]]
      end

      def scale(a, s)
        [a[0] * s, a[1] * s, a[2] * s]
      end

      def dot(a, b)
        a[0] * b[0] + a[1] * b[1] + a[2] * b[2]
      end

      def cross(a, b)
        [a[1] * b[2] - a[2] * b[1], a[2] * b[0] - a[0] * b[2], a[0] * b[1] - a[1] * b[0]]
      end

      def length(a)
        Math.sqrt(dot(a, a))
      end

      def unit(a)
        l = length(a)
        l < 1e-12 ? [0.0, 0.0, 0.0] : scale(a, 1.0 / l)
      end

      # Newell normal. Its length is twice the polygon area.
      def newell(pts)
        n = [0.0, 0.0, 0.0]
        origin = pts[0]
        (1...pts.size - 1).each do |i|
          n = add(n, cross(sub(pts[i], origin), sub(pts[i + 1], origin)))
        end
        n
      end

      def planar?(pts)
        return true if pts.size <= 3
        n = unit(newell(pts))
        return false if length(n) < 0.5
        pts.all? { |p| dot(sub(p, pts[0]), n).abs <= TOL * 2 }
      end

      def degenerate?(pts)
        pts.size < 3 || length(newell(pts)) < 1e-6
      end

      # Is point p (on the plane of the polygon) inside it?
      def inside_polygon?(p, pts, normal)
        drop = (0..2).max_by { |i| normal[i].abs }
        u, v = [0, 1, 2] - [drop]
        inside = false
        j = pts.size - 1
        pts.each_with_index do |a, i|
          b = pts[j]
          if (a[v] > p[v]) != (b[v] > p[v])
            x = (b[u] - a[u]) * (p[v] - a[v]) / (b[v] - a[v]) + a[u]
            inside = !inside if p[u] < x
          end
          j = i
        end
        inside
      end

      # Ray / triangle intersection (Moller-Trumbore).
      def ray_hits?(origin, dir, tri)
        e1 = sub(tri[1], tri[0])
        e2 = sub(tri[2], tri[0])
        h = cross(dir, e2)
        det = dot(e1, h)
        return false if det.abs < 1e-12
        f = 1.0 / det
        s = sub(origin, tri[0])
        u = f * dot(s, h)
        return false if u < 0.0 || u > 1.0
        q = cross(s, e1)
        v = f * dot(dir, q)
        return false if v < 0.0 || u + v > 1.0
        f * dot(e2, q) > TOL
      end
    end
  end
end
