module JNR
  module SolidDoctor
    # Keeps components components when they are joined. SketchUp's solid tools always
    # give back a group.
    module Components
      module_function

      def component?(instance)
        !instance.definition.group?
      end

      # The names to choose from, the biggest object first.
      def names(instances)
        by_size(instances).map { |i| i.definition.name }.uniq
      end

      def by_size(instances)
        list = instances.select { |i| component?(i) }
        list.each_with_index.sort_by { |i, n| [-i.volume.abs.round(3), n] }.map(&:first)
      end

      # The object whose place, tag and instance name the joined one takes over.
      def namesake(instances, name)
        list = by_size(instances)
        list.find { |i| i.definition.name == name } || list.first || instances.first
      end

      # Gives every copy of source the joined shape. The copies themselves stay, with
      # their names, tags and attributes. Returns the working copy, still to be erased.
      def renew(model, source, result)
        result, place = make(model, result, Geom::Transformation.new)
        fresh = result.definition
        copy_settings(source, fresh)
        source.instances.to_a.dup.each do |i|
          i.definition = fresh
          raise Joiner::Failed, 'one of the copies could not be replaced' unless i.definition == fresh
          i.transformation = i.transformation * place unless place.identity?
        end
        result
      end

      # Turns the joined group into a component with its axes at the wanted place.
      # Returns it and where a copy of it has to go.
      def make(model, result, axes)
        result = result.to_component if result.respond_to?(:to_component)
        change = axes.inverse * result.transformation
        return [result, axes] if change.identity?
        return [result, result.transformation] unless rigid?(change)
        volume = result.volume
        spare = model.entities.add_instance(result.definition, result.transformation)
        spare.make_unique
        entities = result.definition.entities
        entities.transform_entities(change, entities.to_a)
        result.transformation = axes
        if result.manifold? && (result.volume - volume).abs <= volume.abs * 0.001
          spare.erase!
          [result, axes]
        else
          # moving it cost it an edge, so its axes stay where SketchUp put them
          result.erase!
          [spare, spare.transformation]
        end
      end

      # The same axes, without any scaling.
      def axes(transform)
        rigid?(transform) ? transform : Geom::Transformation.new(transform.origin)
      end

      def rigid?(transform)
        m = transform.to_a
        rows = [m[0, 3], m[4, 3], m[8, 3]].map { |r| r.map { |c| c / m[15] } }
        rows.all? { |r| (Vec.length(r) - 1).abs < 1e-6 } &&
          [[0, 1], [1, 2], [0, 2]].all? { |a, b| Vec.dot(rows[a], rows[b]).abs < 1e-6 } &&
          Vec.dot(Vec.cross(rows[0], rows[1]), rows[2]) > 0
      end

      # A joined component takes over the name of the one it was made from. Where that
      # one is still used elsewhere it keeps its name, and this gets a number.
      def christen(model, definition, name, used)
        old = used.find { |d| d.valid? && !d.group? && d.name == name }
        if old && old.instances.empty?
          if model.definitions.respond_to?(:remove) # SketchUp 2018
            model.definitions.remove(old)
          else
            old.name = model.definitions.unique_name("#{name} before joining")
          end
        end
        definition.name = model.definitions.unique_name(name)
      end

      # Working copies of components stay in the Components list. Takes out those made
      # since before, and never anything that was there already.
      def tidy(model, before)
        return unless model.definitions.respond_to?(:remove)
        (model.definitions.to_a - before).each do |d|
          model.definitions.remove(d) if d.valid? && !d.group? && !d.image? && d.instances.empty?
        end
      end

      def copy_settings(from, to)
        to.description = from.description
        # is2d has to come first, the next two depend on it
        [:is2d, :snapto, :cuts_opening, :always_face_camera, :shadows_face_sun, :no_scale_mask].each do |what|
          ask = [what, "#{what}?".to_sym].find { |m| from.behavior.respond_to?(m) }
          next unless ask && to.behavior.respond_to?("#{what}=")
          value = from.behavior.public_send(ask)
          to.behavior.public_send("#{what}=", value) unless to.behavior.public_send(ask) == value
        end
        Repair.copy_attributes(from, to)
      end

      # ---- asking for a name ---------------------------------------------------

      # Returns the name, or nil if the user cancelled.
      def ask_name(names)
        title = 'Name of the joined component'
        if names.size == 1
          typed = UI.inputbox(['Component name  '], [names[0]], title)
          return unless typed
          typed = typed[0].to_s.strip
          return typed.empty? ? names[0] : typed
        end
        # a list is written with | between the choices
        shown = names.each_with_index.map { |n, i| n.include?('|') ? "#{i + 1}. #{n.tr('|', '/')}" : n }
        picked = UI.inputbox(['Keep the name  ', 'or type a new one  '], [shown[0], ''], [shown.join('|'), ''], title)
        return unless picked
        typed = picked[1].to_s.strip
        typed.empty? ? names[shown.index(picked[0]) || 0] : typed
      end
    end
  end
end
