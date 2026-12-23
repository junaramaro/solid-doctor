require 'sketchup.rb'
require 'extensions.rb'

module JNR
  module SolidDoctor
    MIN_SKETCHUP = 2017

    if Sketchup.version.to_i + 2000 < MIN_SKETCHUP
      UI.messagebox("Solid Doctor needs SketchUp #{MIN_SKETCHUP} or newer, so it was not loaded.")
    elsif !file_loaded?(__FILE__)
      extension = SketchupExtension.new('Solid Doctor', 'jnr_solid_doctor/main')
      extension.description = 'Lists, color codes and repairs the problems that stop a group or component being solid.'
      extension.version = '1.4.1'
      extension.creator = 'JNR'
      Sketchup.register_extension(extension, true)
      file_loaded(__FILE__)
    end
  end
end
