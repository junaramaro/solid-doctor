require 'json'

module JNR
  module SolidDoctor
    # Connects the panel, the 3D overlay and the object being inspected.
    class Session
      # Faces above which the user is asked first.
      CHECK_LIMIT = 30_000
      JOIN_LIMIT = 5000

      attr_reader :selected, :model

      def initialize
        @instance = nil
        @issues = {}
        @drawables = {}
        @hidden = {}
        @selected = nil
        @message = ''
        @path = []
        @view = :object
        @scan = nil
        @scan_run = 0
        @checked = Cleaner::OPTIONS.select { |_, o| o[:default] }.keys
        @clean_scope = 'model'
        @preview = {}
        @busy = false
        @several = 0 # selected objects that could be joined
        @marks = [] # how the model looked after each of the latest changes made here
        @agreed = {} # big objects the user has said yes to
      end

      # start: :object (the selection), :model (every non-solid object) or :clean.
      def show(start = :object)
        @start = start
        if @dialog && @dialog.visible?
          @dialog.bring_to_front
          guarded do
            @message = ''
            open_start
          end
          return
        end
        @dialog = UI::HtmlDialog.new(
          dialog_title: 'Solid Doctor', preferences_key: 'JNR_SolidDoctor',
          width: 400, height: 640, min_width: 320, min_height: 360,
          style: UI::HtmlDialog::STYLE_DIALOG, resizable: true
        )
        @dialog.set_file(File.join(DIR, 'panel.html'))
        callbacks
        @dialog.set_on_closed { close }
        @dialog.show
        crashed = Safety.crash_message
        UI.messagebox(crashed) if crashed
      end

      # Closes the panel. Its own close handler clears the highlights.
      def hide
        @dialog.close if @dialog && @dialog.visible?
      end

      # Called by ChangeWatcher.
      def model_changed(kind)
        return if @operating
        kind == :undo ? @marks.pop : @marks.clear
      end

      def visible_issues
        return @drawables.select { |key, _| @checked.include?(key) } if @view == :clean
        @drawables.reject { |id, _| @hidden[@issues[id].type] }
      end

      def select(id)
        return if @view == :clean
        @selected = id
        js("select(#{id.to_i})")
        Sketchup.active_model.active_view.invalidate
      end

      # Pick up whatever is selected in the model now.
      def inspect_selection
        @view = :object
        @scan_run += 1 # stops a scan that is still running
        model = Sketchup.active_model
        open_path = model.active_path || []
        chosen = model.selection.to_a
        @several = 0
        picked = chosen.select { |e| instance?(e) }
        if picked.size == 1
          target(open_path + picked)
        elsif !open_path.empty?
          target(open_path)
        elsif picked.size > 1
          target([])
          @several = picked.size
          @message = "You selected #{picked.size} objects. Join them into one solid, or select only one to check it."
        elsif !chosen.empty?
          target([])
          @message = 'That is not a group or component yet. Right-click it, choose Make Group, then press Check selection.'
        elsif @instance && @instance.valid?
          @message = "Nothing is selected, so this still shows #{Scanner.name_of(@instance)}."
        else
          target([])
        end
        refresh
      end

      private

      def target(path)
        @path = path.to_a.dup
        @instance = @path.last
      end

      # Several models can be open in tabs. Nothing found in one may be used in
      # another, so everything is dropped when the user switches.
      # Returns false when there is no model to work on.
      def follow_model
        now = Sketchup.active_model
        return false unless now
        watch(now) unless @model == now
        if @model && @model != now
          @issues = {}
          @drawables = {}
          @preview = {}
          @selected = nil
          @scan = nil
          @scan_run += 1
          @view = :object
          target([])
          @message = 'You switched to another model. Select an object and press Check selection.'
          @message_shown = false
        end
        @model = now
        true
      end

      def watch(model)
        stop_watching
        @marks = []
        @operating = false
        @agreed = {}
        @watcher = ChangeWatcher.new(self)
        @watched = model
        model.add_observer(@watcher)
      end

      def stop_watching
        @watched.remove_observer(@watcher) if @watched && @watcher
      rescue StandardError
        nil # that model is closed already
      ensure
        @watched = @watcher = nil
      end

      def open_start
        return unless follow_model
        case @start
        when :model then scan_model
        when :clean then clean_view
        when :join then join_selection
        else inspect_selection
        end
      end

      def callbacks
        on('ready') { open_start }
        on('inspect') { inspect_selection }
        on('recheck') { refresh }
        on('scan') { scan_model }
        on('backToList') { back_to_list }
        on('showRow') { |id| show_row(id.to_i) }
        on('fixRow') { |id| fix_row(id.to_i) }
        on('focus') { |id| focus(id.to_i) }
        on('fix') { |id| fix_one(id.to_i) }
        on('fixType') { |type| fix_type(type.to_sym) }
        on('fixAll') { fix_all }
        on('combine') { combine }
        on('joinSelected') { join_selection }
        on('toggle') do |type|
          @hidden[type.to_sym] = !@hidden[type.to_sym]
          Sketchup.active_model.active_view.invalidate
          push
        end
        on('makeUnique') { make_unique }
        on('cleanMode') { clean_view }
        on('cleanScope') do |scope|
          @clean_scope = scope
          clean_view
        end
        on('cleanCheck') do |key|
          key = key.to_sym
          @checked.include?(key) ? @checked.delete(key) : @checked << key
          Sketchup.active_model.active_view.invalidate
          push
        end
        on('cleanRun') { clean_run }
        on('website') { UI.openURL(WEBSITE) }
        on('undo') { undo }
      end

      def undo
        unless last_change_ours?
          question = "The last change was not made by Solid Doctor, so this could undo your own work.\n\nUndo it anyway?"
          return push unless UI.messagebox(question, MB_YESNO) == IDYES
        end
        @marks.pop
        @operating = true # what SketchUp reports about this undo is not news
        Sketchup.undo
        later(0.1) do
          @operating = false
          case @view
          when :model then scan_model
          when :clean then clean_view
          else refresh
          end
        end
      end

      # SketchUp reports changes made by others, but not every version reports all of
      # them. So the model must also still look the way it was left.
      def last_change_ours?
        !@marks.empty? && @marks.last == fingerprint
      end

      def fingerprint
        m = Sketchup.active_model
        box = m.bounds
        [m.entities.length, m.definitions.length, m.materials.length, m.layers.length,
         box.empty? ? nil : [box.min.to_a, box.max.to_a].flatten.map { |c| c.to_f.round(3) }]
      end

      # ---- running things safely -------------------------------------------------

      # One thing at a time: a second click, or a timer that fires while a question
      # is open, must not start anything.
      def guarded
        return if @busy
        @busy = true
        begin
          yield if follow_model
        rescue StandardError => e
          puts "Solid Doctor: #{e.class}: #{e.message}", (e.backtrace || []).first(10)
          Joiner.log("error: #{e.class}: #{e.message}")
          @message = "Something went wrong, and nothing more was changed: #{e.message}"
          push
        ensure
          @busy = false
          js('idle()')
        end
      end

      # SketchUp can fire a timer again while a dialog is open, hence done.
      def later(seconds, &block)
        done = false
        UI.start_timer(seconds, false) do
          unless done
            done = true
            @busy ? later(0.3, &block) : guarded(&block)
          end
        end
      end

      def face_count(entities, seen = {})
        entities.grep(Sketchup::Face).size + Repair.nested(entities).map do |e|
          next 0 if seen[e.definition]
          seen[e.definition] = true
          face_count(e.definition.entities, seen)
        end.reduce(0, :+)
      end

      # Asks before anything that will make SketchUp hang for a while. Asks once.
      def patient?(entities, limit, what)
        faces = entities.is_a?(Integer) ? entities : face_count(entities)
        return true if faces <= limit
        key = [what, entities.is_a?(Integer) ? faces : entities.object_id]
        return true if @agreed[key]
        question = "This has #{faces} faces. #{what} it can take a minute or more, longer on a slow computer. " \
                   "SketchUp will not respond until it is done.\n\nContinue?"
        @agreed[key] = UI.messagebox(question, MB_YESNO) == IDYES
      end

      # ---- cleaning ------------------------------------------------------------

      def clean_selection
        return nil unless @clean_scope == 'selection'
        Sketchup.active_model.selection.to_a.select { |e| instance?(e) }
      end

      # Looks only: shows what each option would remove.
      def clean_view
        model = Sketchup.active_model
        selection = clean_selection
        # world positions are only reliable with no group open for editing
        model.active_path = nil if model.active_path && model.respond_to?(:active_path=)
        unless patient?(model.entities, CHECK_LIMIT * 2, 'Looking through')
          @message = 'Nothing was looked at. Choose Selection only to clean one part.'
          selection = @clean_scope == 'selection' ? selection : []
        end
        @view = :clean
        @scan_run += 1
        clear_highlights
        @preview = Cleaner.preview(model, selection)
        @preview.each do |key, found|
          @drawables[key] = {
            color: Cleaner::OPTIONS[key][:color], lines: found[:lines], polys: found[:polys],
            points: [], dashed: false
          }
        end
        if selection && selection.empty? && @message.empty?
          @message = 'Select one or more groups or components, then press Look again.'
        end
        @tool_used = true
        model.select_tool(HighlightTool.new(self))
        push
      end

      def clean_run
        model = Sketchup.active_model
        selection = clean_selection
        choices = @checked.select { |k| @preview[k] && @preview[k][:count] > 0 }
        if choices.empty? || (selection && selection.empty?)
          @message = 'Nothing ticked has anything to clean.'
          return push
        end
        list = choices.map { |k| "  #{Cleaner::OPTIONS[k][:title]}: #{@preview[k][:count]}" }.join("\n")
        where = selection ? 'the selected objects' : 'the whole model'
        return push unless UI.messagebox("Clean #{where}?\n\n#{list}\n\nOne Undo takes it all back.", MB_YESNO) == IDYES

        counts, skipped = Safety.protect(model, 'Clean model') do
          own_change { Cleaner.clean(model, choices, selection) }
        end
        done = counts.reject { |_, n| n.zero? }
                     .map { |k, n| "#{n} #{Cleaner::OPTIONS[k][:title].downcase}" }.join(', ')
        note = done.empty? ? 'Nothing needed changing.' : "Cleaned: #{done}. Undo takes it back."
        note += " #{skipped} line(s) or object(s) were left as they were to avoid damage." if skipped > 0
        clean_view
        @message = note
        push
      rescue Cleaner::Unsafe
        clean_view
        @message = 'Cleaning was cancelled and nothing changed: too many objects could not be cleaned safely.'
        push
      end

      def clean_state
        items = Cleaner::OPTIONS.map do |key, o|
          {
            key: key, title: o[:title], color: o[:color], what: o[:what],
            count: @preview[key] ? @preview[key][:count] : 0, checked: @checked.include?(key)
          }
        end
        { view: :clean, items: items, scope: @clean_scope, message: @message }
      end

      def on(name)
        @dialog.add_action_callback(name) do |_, *args|
          guarded do
            @message = '' if @message_shown || %w[ready inspect scan cleanMode].include?(name)
            yield(*args)
          end
          # SketchUp 2027 sends the result on to the panel, which needs none
          nil
        end
      end

      def close
        @issues = {}
        @drawables = {}
        @instance = nil
        @path = []
        @scan = nil
        @scan_run += 1
        Sketchup.active_model.select_tool(nil) if @tool_used && Sketchup.active_model
        stop_watching
        @model = nil
      end

      def instance?(entity)
        entity.is_a?(Sketchup::Group) || entity.is_a?(Sketchup::ComponentInstance)
      end

      def definition
        @instance.respond_to?(:definition) ? @instance.definition : @instance.entities.parent
      end

      def editing?
        path = Sketchup.active_model.active_path
        !path.nil? && path.include?(@instance)
      end

      # ---- inspecting --------------------------------------------------------

      def refresh
        @issues = {}
        @drawables = {}
        @selected = nil
        target([]) unless @path.all?(&:valid?)
        if @instance && !patient?(definition.entities, CHECK_LIMIT, 'Checking')
          target([])
          @message = 'Not checked.'
        end
        if @instance
          transform = world_transform
          Analyzer.new(definition.entities).run.each_with_index do |issue, i|
            @issues[i + 1] = issue
            @drawables[i + 1] = drawable(issue, transform)
          end
          @tool_used = true
          Sketchup.active_model.select_tool(HighlightTool.new(self))
        end
        Sketchup.active_model.active_view.invalidate
        push
      end

      # While a group is open for editing SketchUp already reports world
      # coordinates for it, so only the levels below it need transforming.
      def world_transform
        open_path = Sketchup.active_model.active_path || []
        below = @path[0, open_path.size] == open_path ? @path[open_path.size..-1] : @path
        below.reduce(Geom::Transformation.new) { |t, i| t * i.transformation }
      end

      # ---- whole model -------------------------------------------------------

      def scan_model
        @view = :model
        @scan_run += 1
        clear_highlights
        @scan = Scanner.scan(Sketchup.active_model)
        push
        examine_next(@scan_run, 0)
      end

      # Works through the list in short bursts so SketchUp stays responsive.
      def examine_next(run, index)
        return unless run == @scan_run && @scan && @model == Sketchup.active_model
        started = Time.now
        while index < @scan.rows.size && Time.now - started < 0.25
          Scanner.examine(@scan.rows[index])
          index += 1
        end
        # drawing the list takes time too, so do that about once a second
        if index >= @scan.rows.size || @pushed_at.nil? || Time.now - @pushed_at > 1
          push
          @pushed_at = Time.now
        end
        later(0.08) { examine_next(run, index) } if index < @scan.rows.size
      end

      def back_to_list
        return scan_model unless @scan
        @view = :model
        clear_highlights
        @scan.rows.each { |r| Scanner.examine(r) if r.path.last == @instance }
        push
        pending = @scan.rows.index { |r| r.status == :pending }
        examine_next(@scan_run += 1, pending) if pending
      end

      def clear_highlights
        @issues = {}
        @drawables = {}
        @selected = nil
        Sketchup.active_model.select_tool(nil) if @tool_used
        Sketchup.active_model.active_view.invalidate
      end

      def row(id)
        found = @scan && @scan.rows[id]
        return found if found && Scanner.valid?(found)
        @message = 'The model changed, so the list was rebuilt.'
        scan_model
        nil
      end

      def show_row(id)
        found = row(id)
        return unless found
        model = Sketchup.active_model
        model.active_path = nil if model.active_path && model.respond_to?(:active_path=)
        @view = :object
        @scan_run += 1
        target(found.path)
        refresh
        zoom_to_object
      end

      def zoom_to_object
        return unless @instance
        transform = world_transform
        local = definition.bounds
        box = Geom::BoundingBox.new
        8.times { |i| box.add(local.corner(i).transform(transform)) }
        zoom(box)
      end

      def fix_row(id)
        found = row(id)
        return unless found
        model = Sketchup.active_model
        if found.path.any?(&:locked?)
          @message = "#{found.name} is locked. Unlock it first."
          return push
        end
        target(found.path)
        begin
          overlap = found.counts.key?(:crossing)
          count = repair_all('Solid Doctor: Fix Object', join: overlap)
          found.path = @path
          Scanner.examine(found)
          copies = definition.instances.size
          @message =
            if found.status == :solid
              "#{found.name} is now solid#{copies > 1 ? " (all #{copies} copies)" : ''}. Ctrl+Z undoes it."
            elsif count > 0
              "#{found.name}: made #{count} repair(s), but it still needs work. Press Show to see what is left."
            elsif found.counts.key?(:nested)
              "#{found.name} has other objects inside. Press Show to combine them or move them out."
            else
              "#{found.name} could not be fixed automatically. Press Show for instructions."
            end
        rescue Repair::TooDestructive
          @message = "#{found.name} was not changed: fixing it would delete a large part of it. " \
                     'Press Show and fix one kind of problem at a time.'
        rescue Repair::BrokeSolid
          @message = "#{found.name} was not changed: the repair would have left it not solid."
        rescue Joiner::Failed => e
          @message = "#{found.name} was not changed: #{e.message}."
        end
        model.active_view.invalidate
        push
      end

      def drawable(issue, transform)
        world = ->(p) { Geom::Point3d.new(*p).transform(transform) }
        {
          color: TYPES[issue.type][:color],
          lines: issue.lines.map { |a, b| [world.call(a), world.call(b)] },
          polys: issue.polys.map { |poly| poly.map { |p| world.call(p) } },
          dashed: [:gap, :crossing].include?(issue.type),
          points: case issue.type
                  when :split, :corner then [world.call(issue.data)]
                  when :gap then issue.data.map { |p| world.call(p) }
                  else []
                  end
        }
      end

      def push
        return unless @dialog
        js("about(#{JSON.generate(version: VERSION, author: AUTHOR)})")
        js("render(#{safe_json(state)})")
        @message_shown = true
      end

      # Names can hold anything. Broken text would stop the JSON, and these two line
      # breaks would stop the script in the older browser of older SketchUps.
      def safe_json(data)
        JSON.generate(clean(data)).gsub("\u2028", '\\u2028').gsub("\u2029", '\\u2029')
      end

      def clean(data)
        case data
        when String then data.encode('UTF-8', invalid: :replace, undef: :replace).scrub('?')
        when Array then data.map { |x| clean(x) }
        when Hash then data.map { |k, v| [k, clean(v)] }.to_h
        else data
        end
      end

      def js(script)
        @dialog.execute_script(script) if @dialog && @dialog.visible?
      end

      def model_state
        rows = @scan.rows.each_with_index.map do |r, id|
          valid = Scanner.valid?(r)
          problems = r.counts.sort_by { |type, _| TYPES[type][:order] }.map do |type, n|
            { title: TYPES[type][:title], color: TYPES[type][:color], count: n }
          end
          {
            id: id, name: r.name, status: valid ? r.status : :gone, suspect: !!r.suspect, problems: problems,
            copies: valid ? r.path.last.definition.instances.size : 0
          }
        end
        {
          view: :model, rows: rows, checked: @scan.checked, lineOnly: @scan.line_only,
          message: @message
        }
      end

      def state
        return clean_state if @view == :clean
        return model_state if @view == :model && @scan
        unless @instance && @instance.valid?
          return { target: nil, message: @message, hasList: !@scan.nil?, several: @several }
        end
        d = definition
        solid = @instance.respond_to?(:manifold?) ? @instance.manifold? : @issues.empty?
        groups = @issues.group_by { |_, i| i.type }.map do |type, list|
          info = TYPES[type]
          {
            type: type, title: info[:title], color: info[:color], fixable: info[:fixable],
            preview: !!info[:preview],
            what: info[:what], why: info[:why], fix: info[:fix], manual: info[:manual],
            hidden: !!@hidden[type], ids: list.map(&:first)
          }
        end
        {
          target: Scanner.name_of(@instance),
          hasList: !@scan.nil?,
          kind: @instance.is_a?(Sketchup::Group) ? 'Group' : 'Component',
          copies: d.instances.size,
          solid: solid,
          volume: solid && @instance.respond_to?(:volume) ? format_volume(@instance.volume) : nil,
          groups: groups,
          message: @message
        }
      end

      def format_volume(cubic_inches)
        return nil unless cubic_inches > 0
        format('%.4f m³', cubic_inches * (0.0254**3))
      end

      def focus(id)
        shape = @drawables[id]
        return unless shape
        box = Geom::BoundingBox.new
        shape[:lines].each { |a, b| box.add(a, b) }
        return if box.empty?
        zoom(box)
        select(id)
      end

      def zoom(box)
        view = Sketchup.active_model.active_view
        camera = view.camera
        size = [box.diagonal, 4.0].max
        direction = camera.direction
        distance = size / Math.tan(camera.perspective? ? camera.fov.degrees / 2 : 0.3) * 1.2
        eye = box.center.offset(direction.reverse, distance)
        up = camera.up
        camera.set(eye, box.center, up)
        camera.height = size * 2 unless camera.perspective?
        view.invalidate
      end

      # ---- repairing ---------------------------------------------------------

      def fix_one(id)
        old = @issues[id]
        return unless old
        return fix_all if old.type == :crossing
        repair([signature(old)])
      end

      def fix_type(type)
        # joining needs the rest of the object in order first
        return fix_all if type == :crossing
        repair(@issues.values.select { |i| i.type == type }.map { |i| signature(i) })
      end

      def signature(issue)
        [issue.type, issue.entities.select(&:valid?).map(&:entityID).sort]
      end

      # Inspect again right before changing anything, so a repair never acts on
      # out-of-date information.
      def repair(wanted)
        return refresh unless ready_to_edit?
        entities = definition.entities
        current = Analyzer.new(entities).run.select { |i| wanted.include?(signature(i)) }
        if current.empty?
          @message = 'The model changed since the last check. The list has been refreshed.'
          return refresh
        end
        return refresh if blocked_nested?(current.map(&:type))
        share = Repair.delete_share(entities, current)
        if share > Repair::DELETE_LIMIT
          question = "This would delete #{(share * 100).round}% of the surface of this object.\n" \
                     "Check the highlighted faces first.\n\nDelete them?"
          return refresh unless UI.messagebox(question, MB_YESNO) == IDYES
        end
        count = operation('Solid Doctor: Fix') { Repair.apply(entities, current, definition.instances) }
        @message = count.to_i > 0 ? "Fixed #{count}. Ctrl+Z undoes it." : 'This one could not be fixed automatically.'
        refresh
      end

      def fix_all
        return refresh unless ready_to_edit?
        count = repair_all('Solid Doctor: Fix All', join: crossing?)
        @message = count.to_i > 0 ? "Made #{count} repair(s). Ctrl+Z undoes them all." : 'Nothing could be fixed automatically.'
        refresh
      rescue Repair::TooDestructive
        @message = 'Fix all was cancelled and nothing changed: it would have deleted a large part of ' \
                   'this object. Review the problems and fix them one kind at a time.'
        refresh
      rescue Repair::BrokeSolid
        @message = 'Nothing changed: the repair would have left this object not solid.'
        refresh
      rescue Joiner::Failed => e
        @message = "Nothing changed: #{e.message}."
        refresh
      end

      def crossing?
        @issues.values.any? { |i| i.type == :crossing }
      end

      # join: also merge overlapping shapes and nested objects into one solid. The
      # object is then replaced, so the panel moves on to the new one.
      def repair_all(name, join: false)
        model = Sketchup.active_model
        if join
          unless patient?(definition.entities, JOIN_LIMIT, 'Joining')
            raise Joiner::Failed, 'you chose not to join it now'
          end
          close_groups(model)
          # nothing may still point at the object while it is replaced
          clear_highlights
          model.selection.clear
        end
        Joiner.log("#{name} (SketchUp #{Sketchup.version})")
        joined = nil
        count = Safety.protect(model, name) do
          operation(name) do
            done = Repair.fix_all(definition.entities, definition.instances)
            Joiner.log("repairs made: #{done}")
            joined = Joiner.join(model, @instance) if join
            done + (join ? 1 : 0)
          end
        end
        Joiner.log('finished')
        target(@path[0..-2] + [joined]) if joined
        count
      end

      # The solid tools work in the open context, which has to be the model root.
      def close_groups(model)
        return unless model.active_path
        model.active_path = nil if model.respond_to?(:active_path=)
        raise Joiner::Failed, 'close the open group first (press Esc outside it)' if model.active_path
      end

      # From the toolbar or menu: joins the selected objects, or what is inside the
      # one that is selected.
      def join_selection
        model = Sketchup.active_model
        picked = model.selection.to_a.select { |e| instance?(e) }
        inspect_selection
        if picked.size > 1
          join_several(model, picked)
        elsif picked.size == 1 && @issues.values.any? { |i| [:nested, :crossing, :buried].include?(i.type) }
          combine
        elsif @instance && picked.size == 1
          @message = 'This is one shape already, so there is nothing to join. Select two or more solids.'
          push
        else
          target([])
          @message = 'Select two or more solids first, or one group that holds them.'
          refresh
        end
      end

      def join_several(model, picked)
        faces = picked.map { |i| face_count(i.definition.entities) }.reduce(0, :+)
        raise Joiner::Failed, 'you chose not to join them now' unless patient?(faces, JOIN_LIMIT, 'Joining')
        names = Components.names(picked)
        unless names.empty?
          name = Components.ask_name(names)
          raise Joiner::Failed, 'you cancelled the joining' unless name
        end
        outer = (model.active_path || []).to_a
        close_groups(model)
        clear_highlights
        model.selection.clear
        joined = nil
        Safety.protect(model, 'Join') do
          operation('Solid Doctor: Join') { joined = Joiner.join_several(model, picked, name) }
        end
        @several = 0
        target(outer + [joined])
        model.selection.add(joined) if outer.empty?
        @message = "Joined #{picked.size} objects into one solid" \
                   "#{", the component \"#{joined.definition.name}\"" if name}. Ctrl+Z undoes it."
        refresh
      rescue Joiner::Failed => e
        picked.each { |i| model.selection.add(i) if i.valid? } unless model.active_path || !outer.to_a.empty?
        @message = "Nothing changed: #{e.message}."
        refresh
      end

      # Merge every group and component inside this object into one solid.
      def combine
        return refresh unless ready_to_edit?
        repair_all('Solid Doctor: Combine', join: true)
        @message = 'Combined into one solid. Ctrl+Z undoes it.'
        refresh
      rescue Joiner::Failed => e
        @message = "Nothing changed: #{e.message}."
        refresh
      rescue Repair::BrokeSolid, Repair::TooDestructive
        @message = 'Nothing changed: the loose faces in this group need repair first. Fix them one kind at a time.'
        refresh
      end

      def ready_to_edit?
        return false unless @instance && @instance.valid?
        if @path.any? { |i| i.valid? && i.locked? }
          @message = 'This object is locked. Unlock it first.'
          return false
        end
        true
      end

      def blocked_nested?(types)
        return false unless types.include?(:nested) && editing?
        @message = 'Close the group first (press Esc outside it), then fix nested objects.'
        true
      end

      def operation(name)
        model = Sketchup.active_model
        own_change do
          begin
            model.start_operation(name, true)
            result = yield
            model.commit_operation
            result
          rescue StandardError
            model.abort_operation
            raise
          end
        end
      end

      # A repair that found nothing to do must not count, or Undo would go too far.
      def changed?(result)
        result = result.first.values.reduce(0, :+) if result.is_a?(Array) && result.first.is_a?(Hash)
        result != 0
      end

      # Counts a change as this extension's own, so Undo knows it may take it back.
      def own_change
        @operating = true
        result = yield
        @marks << fingerprint if changed?(result)
        result
      ensure
        @operating = false
      end

      def make_unique
        return refresh unless ready_to_edit?
        operation('Solid Doctor: Make Unique') { @instance.make_unique }
        @message = 'This copy is now independent. Fixes will only affect it.'
        refresh
      end
    end
  end
end
