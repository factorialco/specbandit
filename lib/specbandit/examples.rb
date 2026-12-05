# frozen_string_literal: true

require 'json'
require 'stringio'
require 'tempfile'
require 'rspec/core'

module Specbandit
  # Lists the RSpec examples of spec files by id, for `push --examples`.
  #
  # A queue of files cannot split a slow file: the worker that steals it runs
  # all of it while the others go idle. A queue of example ids, such as
  # `spec/models/user_spec.rb[1:2]`, lets workers share the examples of one
  # file. RSpec takes an id wherever it takes a file, so workers need no change.
  module Examples
    # Returns the id of every example in the given files, in RSpec's order.
    #
    # Loads the files with `rspec --dry-run`, which runs no example and no
    # `before(:suite)` hook, but does load the project's spec helpers.
    def self.list(files)
      dry_run = RSpec.configuration.dry_run?
      Tempfile.create(['specbandit-examples', '.json']) do |json|
        out = StringIO.new
        code = RSpec::Core::Runner.run(files + ['--dry-run', '--format', 'json', '--out', json.path], out, out)
        data = JSON.parse(File.read(json.path))
        # A file that does not load would otherwise drop out of the queue
        # without a trace, and its examples would never run.
        unless code.zero?
          details = (data.fetch('messages', []) + [out.string]).join("\n").strip
          raise Error, "Could not list the examples to enqueue.\n#{details}"
        end

        data.fetch('examples').map { |example| example.fetch('id') }
      end
    ensure
      # The option outlives the run, and would stop a worker in this process
      # from running anything.
      RSpec.configuration.dry_run = dry_run
    end
  end
end
