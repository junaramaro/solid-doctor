require 'sketchup.rb'

module JNR
  module SolidDoctor
    # Ruby on Windows can mislabel a path with accents in it, such as a user name.
    DIR = __dir__.dup.force_encoding('UTF-8').freeze

    %w[vec issue_types analyzer repair scanner components joiner safety cleaner highlight_tool session updater].each do |name|
      require File.join(DIR, name)
    end

    # start: :object, :model, :join or :clean
    def self.open(start = :object)
      return unless Sketchup.active_model
      if Updater.waiting
        # the files on disk are newer than what is running, and the two do not mix
        UI.messagebox("Solid Doctor #{Updater.waiting} is installed.\n\nRestart SketchUp to start using it.")
        return
      end
      @session ||= Session.new
      @session.show(start)
    end

    def self.close
      @session.hide if @session
    end

    def self.about
      waiting = Updater.waiting ? " (#{Updater.waiting} after a restart)" : ''
      UI.messagebox("Solid Doctor\n\nVersion: #{VERSION}#{waiting}\nAuthor: #{AUTHOR}\nWebsite: #{WEBSITE}\n\n" \
                    "Running in SketchUp #{Sketchup.version}")
    end

    # For developers: type JNR::SolidDoctor.run_tests in the Ruby Console.
    def self.run_tests
      require File.join(DIR, 'tests')
      Tests.run
    end

    # After a crash, JNR::SolidDoctor.last_steps in the Ruby Console shows how far
    # Solid Doctor got.
    def self.last_steps
      puts File.exist?(Joiner::LOG) ? File.readlines(Joiner::LOG).last(25).join : 'Nothing recorded yet.'
    end

    # Every command appears in the menu and, with an icon, on the toolbar. Being
    # commands, they can all be given a keyboard shortcut.
    def self.command(title, tip, icon, &block)
      command = UI::Command.new(title, &block)
      command.menu_text = title
      command.tooltip = title
      command.status_bar_text = tip
      command.small_icon = command.large_icon = File.join(DIR, icon)
      command
    end

    unless @ui_loaded
      commands = [
        command('Check Selection', 'Find out why the selected group or component is not solid, and fix it.',
                'icon.svg') { SolidDoctor.open },
        command('Check Whole Model', 'List every object in the model that is not a proper solid.',
                'icon_model.svg') { SolidDoctor.open(:model) },
        command('Join into One Solid', 'Select two or more solids, or one group that holds them, to make one solid.',
                'icon_join.svg') { SolidDoctor.open(:join) },
        command('Clean Model', 'Find leftover lines and faces. Nothing changes until you say so.',
                'icon_clean.svg') { SolidDoctor.open(:clean) }
      ]
      menu = UI.menu('Extensions').add_submenu('Solid Doctor')
      toolbar = UI::Toolbar.new('Solid Doctor')
      commands.each do |c|
        menu.add_item(c)
        toolbar.add_item(c)
      end
      menu.add_separator
      menu.add_item('Update from File...') { Updater.run }
      menu.add_item('About Solid Doctor') { SolidDoctor.about }
      toolbar.restore

      UI.add_context_menu_handler do |menu|
        # there can be no model at all since tabs came in (SketchUp 2027)
        model = Sketchup.active_model
        next unless model && model.selection.length.between?(1, 200)
        solids = model.selection.grep(Sketchup::Group) + model.selection.grep(Sketchup::ComponentInstance)
        next if solids.empty? || solids.size < model.selection.length
        if solids.size == 1
          menu.add_item('Solid Doctor: Check Solid') { SolidDoctor.open }
        else
          menu.add_item("Solid Doctor: Join #{solids.size} into One Solid") { SolidDoctor.open(:join) }
        end
      end
      @ui_loaded = true
    end
  end
end
