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

      def draw(view)
        return unless view.model == @session.model
        issues = @session.visible_issues
        selected = @session.selected
        issues.each { |id, issue| draw_issue(view, issue, id == selected) }
      rescue StandardError => e
        # a highlight that cannot be drawn must never get in the way of modelling
        puts "Solid Doctor: #{e.message}" unless @told
        @told = true
      end

      private

      def draw_issue(view, issue, selected)
        r, g, b = issue[:color]
        view.drawing_color = Sketchup::Color.new(r, g, b, selected ? 150 : 70)
        triangles = []
        issue[:polys].each do |poly|
          next unless poly.all? { |p| in_front?(view, p) }
          screen = poly.map { |p| view.screen_coords(p) }
          (1...screen.size - 1).each { |i| triangles.push(screen[0], screen[i], screen[i + 1]) }
        end
        view.draw2d(GL_TRIANGLES, triangles) unless triangles.empty?

        lines = []
        issue[:lines].each do |a, c|
          lines.push(view.screen_coords(a), view.screen_coords(c)) if in_front?(view, a) && in_front?(view, c)
        end
        return if lines.empty?
        # dashed = a line that would be drawn, not one that exists yet
        view.line_stipple = issue[:dashed] ? '_' : ''
        view.line_width = selected ? 7 : 3
        view.drawing_color = Sketchup::Color.new(r, g, b)
        view.draw2d(GL_LINES, lines)
        view.draw_points(issue[:points], selected ? 12 : 7, 2, Sketchup::Color.new(r, g, b)) unless issue[:points].empty?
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
