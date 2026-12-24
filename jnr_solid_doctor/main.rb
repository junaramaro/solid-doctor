require 'sketchup.rb'

module JNR
  module SolidDoctor
    %w[vec issue_types analyzer repair scanner joiner cleaner highlight_tool session].each do |name|
      require File.join(__dir__, name)
    end

    # start: :object, :model or :clean
    def self.open(start = :object)
      return unless Sketchup.active_model
      @session ||= Session.new
      @session.show(start)
    end

    def self.about
      UI.messagebox("Solid Doctor\n\nVersion: #{VERSION}\nAuthor: #{AUTHOR}\nWebsite: #{WEBSITE}\n\n" \
                    "Running in SketchUp #{Sketchup.version}")
    end

    # For developers: type JNR::SolidDoctor.run_tests in the Ruby Console.
    def self.run_tests
      require File.join(__dir__, 'tests')
      Tests.run
    end

    # After a crash, JNR::SolidDoctor.last_steps in the Ruby Console shows how far
    # Solid Doctor got.
    def self.last_steps
      puts File.exist?(Joiner::LOG) ? File.readlines(Joiner::LOG).last(25).join : 'Nothing recorded yet.'
    end

    unless @ui_loaded
      command = UI::Command.new('Solid Doctor') { SolidDoctor.open }
      command.tooltip = 'Solid Doctor'
      command.status_bar_text = 'Find out why a group or component is not solid, and fix it.'
      icon = File.join(__dir__, 'icon.svg')
      command.small_icon = icon
      command.large_icon = icon

      menu = UI.menu('Extensions').add_submenu('Solid Doctor')
      menu.add_item('Check Selection') { SolidDoctor.open }
      menu.add_item('Check Whole Model') { SolidDoctor.open(:model) }
      menu.add_item('Clean Model') { SolidDoctor.open(:clean) }
      menu.add_separator
      menu.add_item('About Solid Doctor') { SolidDoctor.about }

      toolbar = UI::Toolbar.new('Solid Doctor')
      toolbar.add_item(command)
      toolbar.restore

      UI.add_context_menu_handler do |menu|
        # there can be no model at all since tabs came in (SketchUp 2027)
        model = Sketchup.active_model
        next unless model
        selection = model.selection
        only = selection.length == 1 ? selection.first : nil
        if only.is_a?(Sketchup::Group) || only.is_a?(Sketchup::ComponentInstance)
          menu.add_item('Solid Doctor: Check Solid') { SolidDoctor.open }
        end
      end
      @ui_loaded = true
    end
  end
end
