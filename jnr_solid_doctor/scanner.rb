require 'set'

module JNR
  module SolidDoctor
    # Read-only walk of the whole model, nested objects included.
    module Scanner
      # path: instances from the model root down to the object.
      # status: :pending :bad :solid :large :failed, or :fine for a suspect that
      # turned out to have nothing wrong with it.
      # suspect: SketchUp calls it solid, but it has shells that may overlap.
      Row = Struct.new(:path, :name, :counts, :status, :suspect)

      # Above this many faces the problem count is only worked out on "Show".
      LARGE = 5000

      Result = Struct.new(:rows, :checked, :line_only)

      module_function

      # Every group / component definition is checked once, however many copies
      # it has. An object that only holds other objects is a folder, not a solid,
      # so it is walked into but not listed.
      def scan(model)
        seen = Set.new
        rows = []
        checked = 0
        line_only = 0
        queue = children(model.entities, [])
        until queue.empty?
          path = queue.shift
          instance = path.last
          definition = instance.definition
          next unless seen.add?(definition)
          queue.concat(children(definition.entities, path))
          if definition.entities.grep(Sketchup::Face).empty?
            line_only += 1 unless definition.entities.grep(Sketchup::Edge).empty?
            next
          end
          checked += 1
          suspect = instance.manifold?
          next if suspect && !shells_may_overlap?(definition.entities)
          rows << Row.new(path, label(path), {}, :pending, suspect)
        end
        Result.new(rows, checked, line_only)
      end

      # SketchUp calls an object solid even when two closed shapes in it run
      # through each other. This is a quick test for objects worth a real look.
      def shells_may_overlap?(entities)
        left = Set.new(entities.grep(Sketchup::Face))
        boxes = []
        until left.empty?
          first = left.first
          shell = (first.all_connected.grep(Sketchup::Face) << first).uniq
          shell.each { |f| left.delete(f) }
          return false if boxes.empty? && left.empty?
          box = Geom::BoundingBox.new
          shell.each { |f| box.add(f.bounds) }
          return true if boxes.any? { |b| !b.intersect(box).empty? }
          boxes << box
        end
        false
      end

      def children(entities, path)
        entities.to_a
                .select { |e| e.is_a?(Sketchup::Group) || e.is_a?(Sketchup::ComponentInstance) }
                .map { |e| path + [e] }
      end

      def label(path)
        path.map { |i| name_of(i) }.join(' › ')
      end

      def name_of(instance)
        return instance.name unless instance.name.to_s.empty?
        return 'Group' if instance.is_a?(Sketchup::Group)
        instance.definition.name
      end

      def valid?(row)
        row.path.all?(&:valid?)
      end

      # Fill in what is wrong with one object. An object that cannot be checked is
      # marked :failed, so it never stops the rest of the scan.
      def examine(row)
        return row unless valid?(row)
        instance = row.path.last
        entities = instance.definition.entities
        if entities.grep(Sketchup::Face).size > LARGE
          row.counts = {}
          row.status = instance.manifold? && !row.suspect ? :solid : :large
          return row
        end
        issues = Analyzer.new(entities).run
        row.counts = issues.group_by(&:type).map { |type, list| [type, list.size] }.to_h
        # SketchUp calls these solid, but other software may not
        doubtful = [:crossing, :buried, :corner].any? { |t| row.counts.key?(t) }
        row.status =
          if row.suspect && !doubtful
            :fine
          elsif instance.manifold? && !doubtful
            :solid
          else
            :bad
          end
        # from here on it is listed like any other object that needed repair
        row.suspect = false if row.status == :bad
        row
      rescue StandardError => e
        puts "Solid Doctor: could not check #{row.name}: #{e.class}: #{e.message}", (e.backtrace || []).first(10)
        row.counts = {}
        row.status = :failed
        row
      end
    end
  end
end
