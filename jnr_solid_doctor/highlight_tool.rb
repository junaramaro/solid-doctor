module JNR
  module SolidDoctor
    # Draws the problems on top of the model, so hidden and internal ones show
    # too. It is only an overlay: nothing in the model is painted or changed.
    class HighlightTool
      def initialize(session)
        @session = session
      end

      def activate
        Sketchup.active_model.active_view.invalidate
      end

      def resume(view)
        view.invalidate
      end

      def deactivate(view)
        view.invalidate
      end

      def onCancel(_reason, view)
        view.model.select_tool(nil)
      end

      def onLButtonDown(_flags, x, y, view)
        return unless view.model == @session.model
        best = nil
        @session.visible_issues.each do |id, issue|
          issue[:lines].each do |a, b|
            next unless in_front?(view, a) && in_front?(view, b)
            d = distance_to_segment(x, y, view.screen_coords(a), view.screen_coords(b))
            best = [d, id] if d < 10 && (best.nil? || d < best[0])
          end
        end
        @session.select(best[1]) if best
      end

      # The most that is drawn at once, so that orbiting stays smooth on a slow
      # computer. The selected problem always comes first.
      MAX_SHAPES = 4000

      def draw(view)
        return unless view.model == @session.model
        issues = @session.visible_issues
        selected = @session.selected
        key = view_key(view, issues, selected)
        unless key == @key
          @screen = project(view, issues, selected)
          @key = key
        end
        @screen.each { |look, layer| draw_layer(view, look, layer) }
      rescue StandardError => e
        # a highlight that cannot be drawn must never get in the way of modelling
        puts "Solid Doctor: #{e.message}" unless @told
        @told = true
      end

      private

      # Changes whenever something would end up elsewhere on the screen.
      def view_key(view, issues, selected)
        c = view.camera
        [c.eye.to_a, c.target.to_a, c.up.to_a, c.perspective?, c.perspective? ? c.fov : c.height,
         view.vpwidth, view.vpheight, selected, issues.values.map(&:object_id)]
      end

      # Works out the screen positions once, not on every redraw. Everything that
      # looks the same is put together, because a thousand small drawing calls are
      # far slower than one big one.
      def project(view, issues, selected)
        left = MAX_SHAPES
        layers = {}
        first, rest = issues.partition { |id, _| id == selected }
        (first + rest).each do |id, issue|
          break if left <= 0
          chosen = id == selected
          layer = layers[[chosen, issue[:color], issue[:dashed]]] ||= { triangles: [], lines: [], points: [] }
          polys = issue[:polys].first(left)
          left -= polys.size
          edges = issue[:lines].first(left)
          left -= edges.size
          polys.each do |poly|
            next unless poly.all? { |p| in_front?(view, p) }
            screen = poly.map { |p| view.screen_coords(p) }
            (1...screen.size - 1).each { |i| layer[:triangles].push(screen[0], screen[i], screen[i + 1]) }
          end
          edges.each do |a, b|
            next unless in_front?(view, a) && in_front?(view, b)
            layer[:lines].push(view.screen_coords(a), view.screen_coords(b))
          end
          layer[:points].concat(issue[:points])
        end
        layers.to_a.reverse
      end

      def draw_layer(view, look, layer)
        chosen, (r, g, b), dashed = look
        view.drawing_color = Sketchup::Color.new(r, g, b, chosen ? 150 : 70)
        view.draw2d(GL_TRIANGLES, layer[:triangles]) unless layer[:triangles].empty?
        solid = Sketchup::Color.new(r, g, b)
        # dashed = a line that would be drawn, not one that exists yet
        view.line_stipple = dashed ? '_' : ''
        view.line_width = chosen ? 7 : 3
        view.drawing_color = solid
        view.draw2d(GL_LINES, layer[:lines]) unless layer[:lines].empty?
        view.draw_points(layer[:points], chosen ? 12 : 7, 2, solid) unless layer[:points].empty?
      end

      def in_front?(view, point)
        camera = view.camera
        !camera.perspective? || (point - camera.eye) % camera.direction > 0
      end

      def distance_to_segment(x, y, a, b)
        dx = b.x - a.x
        dy = b.y - a.y
        len = dx * dx + dy * dy
        t = len.zero? ? 0.0 : ((x - a.x) * dx + (y - a.y) * dy) / len
        t = [[t, 0.0].max, 1.0].min
        Math.hypot(x - a.x - t * dx, y - a.y - t * dy)
      end
    end
  end
end
