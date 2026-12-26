require 'sketchup.rb'
require 'extensions.rb'

module JNR
  module SolidDoctor
    # The only place the version is written. About and the panel read it from here.
    # Right after an update SketchUp runs this file again while the old version is
    # still at work, so what is there already must stay until the restart.
    unless const_defined?(:VERSION, false)
      VERSION = '1.4.7'.freeze
      AUTHOR = 'JNR'.freeze
      WEBSITE = 'https://github.com/junaramaro/solid-doctor'.freeze
      MIN_SKETCHUP = 2017
    end

    if Sketchup.version.to_i + 2000 < MIN_SKETCHUP
      UI.messagebox("Solid Doctor needs SketchUp #{MIN_SKETCHUP} or newer, so it was not loaded.")
    elsif !file_loaded?(__FILE__)
      extension = SketchupExtension.new('Solid Doctor', 'jnr_solid_doctor/main')
      extension.description = 'Lists, color codes and repairs the problems that stop a group or component being solid.'
      extension.version = VERSION
      extension.creator = AUTHOR
      Sketchup.register_extension(extension, true)
      file_loaded(__FILE__)
    end
  end
end
