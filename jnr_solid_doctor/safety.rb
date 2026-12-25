require 'json'

module JNR
  module SolidDoctor
    # Keeps the user's work safe if SketchUp crashes in the middle of a repair:
    # a copy of unsaved work is made first, and a note is left while the repair is
    # running. A note whose SketchUp is gone means that it crashed.
    module Safety
      BACKUP_EVERY = 180 # seconds
      KEEP_DAYS = 7

      module_function

      def file(kind, extension, pid = Process.pid)
        File.join(Sketchup.temp_dir, "solid_doctor_#{kind}_#{pid}.#{extension}")
      end

      # Runs a repair with a way back if SketchUp does not survive it.
      def protect(model, name)
        note = file('running', 'json')
        copy = backup(model)
        write(note, JSON.generate(name: name, copy: copy, time: Time.now.to_i))
        yield
      ensure
        remove(note)
      end

      # Where to find the model as it is now: its own file when it is saved, or
      # else a copy. nil when no copy could be made.
      def backup(model)
        return model.path if !model.path.to_s.empty? && !model.modified?
        path = file('backup', 'skp')
        same = @backed_up == model.path.to_s && File.exist?(path)
        return path if same && Time.now - File.mtime(path) < BACKUP_EVERY
        done = model.save_copy(path)
        @backed_up = done ? model.path.to_s : nil
        Joiner.log("backup #{done ? 'made' : 'failed'}")
        done ? path : nil
      rescue StandardError => e
        Joiner.log("backup failed: #{e.message}")
        nil
      end

      # What to tell the user after a crash, or nil. Each crash is told once.
      def crash_message
        tidy
        found = Dir.glob(file('running', 'json', '*')).map do |note|
          next if running?(note[/_(\d+)\.json\z/, 1].to_i)
          data = JSON.parse(File.read(note))
          remove(note)
          data
        end.compact.max_by { |d| d['time'].to_i }
        return nil unless found
        text = "SketchUp closed unexpectedly during the last repair (#{found['name']})."
        copy = found['copy']
        return text unless copy && File.exist?(copy)
        "#{text}\n\nYour model as it was just before is here:\n#{copy}\n\n" \
          'Open it with File > Open, then save it under a new name.'
      rescue StandardError => e
        Joiner.log("crash check failed: #{e.message}")
        nil
      end

      def running?(pid)
        return true if pid == Process.pid
        Process.kill(0, pid)
        true
      rescue Errno::EPERM
        true
      rescue StandardError
        false
      end

      # Old copies and notes of this extension.
      def tidy
        Dir.glob(file('*', '*', '*')).each do |f|
          remove(f) if Time.now - File.mtime(f) > KEEP_DAYS * 86_400
        end
      end

      def write(path, text)
        File.open(path, 'w') { |f| f.write(text) }
      rescue SystemCallError
        nil
      end

      def remove(path)
        File.delete(path) if File.exist?(path)
      rescue SystemCallError
        nil
      end
    end

    # Tells the session whether the last change to the model was its own.
    class ChangeWatcher < Sketchup::ModelObserver
      def initialize(session)
        @session = session
      end

      def onTransactionCommit(_model)
        @session.model_changed(:commit)
      end

      def onTransactionUndo(_model)
        @session.model_changed(:undo)
      end

      def onTransactionRedo(_model)
        @session.model_changed(:redo)
      end
    end
  end
end
