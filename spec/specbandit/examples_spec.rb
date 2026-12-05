# frozen_string_literal: true

require 'spec_helper'
require 'open3'
require 'tmpdir'
require 'fileutils'

RSpec.describe Specbandit::Examples do
  # Listing loads spec files with RSpec, which cannot happen inside this run
  # without disturbing it, so each call runs in a Ruby process of its own.
  def list(*files)
    script = <<~RUBY
      require 'specbandit'
      begin
        puts Specbandit::Examples.list(ARGV)
      rescue Specbandit::Error => e
        warn e.message
        exit 2
      end
    RUBY
    Open3.capture3(RbConfig.ruby, '-I', File.expand_path('../../lib', __dir__), '-e', script, *files, chdir: @dir)
  end

  before do
    @dir = Dir.mktmpdir('specbandit-examples')
    FileUtils.mkdir_p(File.join(@dir, 'spec'))
    File.write(File.join(@dir, 'spec/a_spec.rb'), <<~RUBY)
      RSpec.describe 'a' do
        it('runs') { raise 'listing must not run examples' }

        context 'nested' do
          it('one') {}
          it('two') {}
        end
      end
    RUBY
    File.write(File.join(@dir, 'spec/b_spec.rb'), "RSpec.describe('b') { it('runs') {} }\n")
    File.write(File.join(@dir, 'spec/broken_spec.rb'), "RSpec.describe('c') { nope!( }\n")
  end

  after { FileUtils.rm_rf(@dir) }

  it 'lists the id of every example of the files, without running them' do
    stdout, stderr, status = list('spec/a_spec.rb', 'spec/b_spec.rb')

    expect(stderr).to eq('')
    expect(status.exitstatus).to eq(0)
    expect(stdout.split("\n")).to eq(
      ['./spec/a_spec.rb[1:1]', './spec/a_spec.rb[1:2:1]', './spec/a_spec.rb[1:2:2]', './spec/b_spec.rb[1:1]']
    )
  end

  it 'fails with what RSpec reported when a file does not load' do
    stdout, stderr, status = list('spec/a_spec.rb', 'spec/broken_spec.rb')

    expect(status.exitstatus).to eq(2)
    expect(stdout).to eq('')
    expect(stderr).to include('Could not list the examples to enqueue.')
    expect(stderr).to include('spec/broken_spec.rb')
  end
end
