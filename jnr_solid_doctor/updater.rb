require 'zlib'

module JNR
  module SolidDoctor
    # Extensions > Solid Doctor > Update from File. SketchUp installs any archive it
    # is given, so the file is looked through first: it has to be Solid Doctor, whole
    # and with nothing else in it. Nothing in the file is run to find that out.
    module Updater
      # The message says why, in words meant for the user.
      class BadFile < StandardError; end

      LOADER = 'jnr_solid_doctor.rb'.freeze
      FOLDER = 'jnr_solid_doctor/'.freeze
      NEEDED = [LOADER, "#{FOLDER}main.rb", "#{FOLDER}session.rb", "#{FOLDER}panel.html"].freeze
      MAX_SIZE = 20 * 1024 * 1024

      module_function

      # The version that was put in place but is not running yet, or nil.
      def waiting
        @waiting
      end

      def run
        path = UI.openpanel('Choose a Solid Doctor file', nil, 'Solid Doctor (*.rbz)|*.rbz;*.zip||')
        return unless path
        version = check(path)
        return unless UI.messagebox(question(version), MB_YESNO) == IDYES
        install(path, version)
      rescue BadFile => e
        UI.messagebox("Nothing was changed.\n\n#{e.message}")
      end

      def install(path, version)
        SolidDoctor.close
        Joiner.log("update: #{VERSION} to #{version}")
        # SketchUp asks once more, as it does for every file that a person picks
        Sketchup.install_from_archive(path)
        @waiting = version
        Joiner.log('update: installed')
        UI.messagebox("Solid Doctor #{version} is installed.\n\nRestart SketchUp to start using it.")
      rescue Interrupt
        UI.messagebox('The update was cancelled. Nothing was changed.')
      rescue Exception => e # rubocop:disable Lint/RescueException
        # SketchUp raises a plain Exception when it cannot install a file
        raise if e.is_a?(SystemExit) || e.is_a?(NoMemoryError)
        Joiner.log("update: failed: #{e.class}: #{e.message}")
        UI.messagebox("SketchUp could not install the file.\n\n#{e.message}\n\n" \
                      'Try Extension Manager > Install Extension instead. If SketchUp runs from a protected ' \
                      'folder or another SketchUp is open, close it first.')
      end

      def question(version)
        now = @waiting || VERSION
        change =
          case newer(version, now)
          when 1 then "Update Solid Doctor from #{now} to #{version}?"
          when 0 then "This is version #{version}, which you already have. Install it again?"
          else "This file is OLDER. Go back from #{now} to #{version}?"
          end
        "#{change}\n\nOnly install files from someone you trust. The official ones are at\n#{WEBSITE}"
      end

      # 1, 0 or -1
      def newer(one, two)
        a, b = [one, two].map { |v| v.split('.').map(&:to_i) }
        size = [a.size, b.size].max
        (a + [0] * (size - a.size)) <=> (b + [0] * (size - b.size))
      end

      # ---- looking inside the file ---------------------------------------------

      # Returns the version in the file, or raises BadFile.
      def check(path)
        raise BadFile, 'The file could not be found.' unless File.file?(path)
        raise BadFile, 'This file is far too big to be Solid Doctor.' if File.size(path) > MAX_SIZE
        data = File.open(path, 'rb') { |f| f.read } || ''.b
        files = entries(data)
        names = files.map { |f| f[:name] }
        unless (NEEDED - names).empty?
          raise BadFile, 'This is not a Solid Doctor file. Choose the .rbz from the release page, ' \
                         'not the source code zip.'
        end
        unless names.all? { |n| ours?(n) } && names.map(&:downcase).uniq.size == names.size
          raise BadFile, 'This file holds things that do not belong to Solid Doctor, so it was not installed.'
        end
        # reading every file shows whether the download is complete
        texts = files.map { |f| [f[:name], contents(data, f)] }.to_h
        version = texts[LOADER][/VERSION = '(\d+(?:\.\d+)+)'/, 1] || texts[LOADER][/extension\.version = '(\d+(?:\.\d+)+)'/, 1]
        raise BadFile, 'The version could not be read from this file.' unless version
        version
      rescue SystemCallError => e
        raise BadFile, "The file could not be read: #{e.message}"
      end

      # Only our own loader and plain files in our own folder.
      def ours?(name)
        name == LOADER || name == FOLDER || name =~ %r{\Ajnr_solid_doctor/[A-Za-z0-9_\-]+\.(rb|html|svg|png)\z}
      end

      DAMAGED = 'This file is damaged or was not downloaded completely. Download it again.'.freeze

      # The list at the end of a zip file.
      def entries(data)
        tail = data.rindex("PK\x05\x06".b)
        raise BadFile, DAMAGED unless tail && data.bytesize >= tail + 22
        count, _, start = data[tail + 10, 10].unpack('vVV')
        at = start
        Array.new(count) do
          raise BadFile, DAMAGED unless data[at, 4] == "PK\x01\x02".b && data.bytesize >= at + 46
          method = data[at + 10, 2].unpack('v')[0]
          crc, packed, size = data[at + 16, 12].unpack('VVV')
          name, extra, comment = data[at + 28, 6].unpack('vvv')
          offset = data[at + 42, 4].unpack('V')[0]
          entry = { name: data[at + 46, name].to_s.dup.force_encoding('UTF-8').scrub('?'),
                    method: method, crc: crc, packed: packed, size: size, offset: offset }
          at += 46 + name + extra + comment
          entry
        end
      end

      def contents(data, entry)
        return '' if entry[:name].end_with?('/')
        at = entry[:offset]
        raise BadFile, DAMAGED unless data[at, 4] == "PK\x03\x04".b && entry[:size] <= MAX_SIZE
        name, extra = data[at + 26, 4].unpack('vv')
        raise BadFile, DAMAGED unless data[at + 30, name].to_s.b == entry[:name].b
        packed = data[at + 30 + name + extra, entry[:packed]].to_s
        text = entry[:method].zero? ? packed : inflate(packed)
        raise BadFile, DAMAGED unless text.bytesize == entry[:size] && Zlib.crc32(text) == entry[:crc]
        text
      end

      def inflate(packed)
        zip = Zlib::Inflate.new(-Zlib::MAX_WBITS)
        text = ''.b
        # in pieces, so that a tampered file cannot swell up and fill the memory
        (0...packed.bytesize).step(16_384) do |i|
          text << zip.inflate(packed.byteslice(i, 16_384))
          raise BadFile, DAMAGED if text.bytesize > MAX_SIZE
        end
        text
      rescue Zlib::Error
        raise BadFile, DAMAGED
      ensure
        zip.close if zip
      end
    end
  end
end
