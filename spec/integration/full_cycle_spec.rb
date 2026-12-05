# frozen_string_literal: true

require 'spec_helper'
require 'rspec/core'
require 'securerandom'
require 'tmpdir'
require 'fileutils'
require 'open3'

# Integration test that exercises the full push -> steal -> run cycle
# using a real Redis connection. Skip if Redis is not available.
RSpec.describe 'Full cycle integration', :integration do
  let(:redis_url) { ENV.fetch('SPECBANDIT_REDIS_URL', 'redis://localhost:6379') }
  let(:key) { "specbandit-test-#{SecureRandom.hex(8)}" }
  let(:output) { StringIO.new }

  before(:each) do
    @redis = Redis.new(url: redis_url)
    @redis.ping
  rescue Redis::BaseError => e
    skip "Redis not available: #{e.message}"
  end

  after(:each) do
    begin
      @redis&.del(key, "#{key}:published")
    rescue StandardError
      nil
    end
    begin
      @redis&.close
    rescue StandardError
      nil
    end
  end

  it 'pushes files and steals them back in batches' do
    files = (1..7).map { |i| "spec/fake_#{i}_spec.rb" }

    # Push phase
    queue = Specbandit::RedisQueue.new(redis_url: redis_url)
    queue.push(key, files)
    expect(queue.length(key)).to eq(7)

    # Steal phase - simulate two workers stealing batches of 3
    batch1 = queue.steal(key, 3)
    expect(batch1.size).to eq(3)
    expect(queue.length(key)).to eq(4)

    batch2 = queue.steal(key, 3)
    expect(batch2.size).to eq(3)
    expect(queue.length(key)).to eq(1)

    batch3 = queue.steal(key, 3)
    expect(batch3.size).to eq(1) # Last batch is smaller

    batch4 = queue.steal(key, 3)
    expect(batch4).to eq([]) # Queue exhausted

    # All files were distributed exactly once
    all_stolen = batch1 + batch2 + batch3
    expect(all_stolen.sort).to eq(files.sort)

    queue.close
  end

  # The bug this guards against: the queue key is scoped by run id, not run
  # attempt, so a producer that runs twice used to leave two copies of the work
  # list. Files then ran twice, and two copies reaching the same worker were
  # loaded twice in one process.
  it 'holds one copy of the work list when a push is repeated with reset' do
    files = (1..7).map { |i| "spec/fake_#{i}_spec.rb" }
    queue = Specbandit::RedisQueue.new(redis_url: redis_url)
    publisher = Specbandit::Publisher.new(key: key, queue: queue, output: output)

    publisher.publish(files: files)
    publisher.publish(files: files)
    expect(queue.length(key)).to eq(14)

    publisher.publish(files: files, reset: true)

    expect(queue.length(key)).to eq(7)
    expect(queue.read_all(key).sort).to eq(files.sort)
    # The marker has to come back, or every worker on this key crashes as
    # "never published".
    expect(queue.published?(key)).to be(true)

    queue.close
  end

  it 'leaves the key unpublished after a standalone reset' do
    queue = Specbandit::RedisQueue.new(redis_url: redis_url)
    Specbandit::Publisher.new(key: key, queue: queue, output: output)
                         .publish(files: ['spec/fake_1_spec.rb'])

    expect(queue.clear(key)).to eq(2)
    expect(queue.length(key)).to eq(0)
    expect(queue.published?(key)).to be(false)

    queue.close
  end

  it 'publisher and worker work end-to-end' do
    Specbandit.configure do |c|
      c.redis_url = redis_url
      c.key = key
      c.batch_size = 2
    end

    # Create temporary spec files that pass
    dir = Dir.mktmpdir('specbandit-test')
    3.times do |i|
      File.write(File.join(dir, "pass_#{i}_spec.rb"), <<~RUBY)
        RSpec.describe "pass_#{i}" do
          it "passes" do
            expect(true).to eq(true)
          end
        end
      RUBY
    end

    spec_files = Dir.glob(File.join(dir, '*_spec.rb')).sort

    # Push
    publisher = Specbandit::Publisher.new(
      key: key,
      queue: Specbandit::RedisQueue.new(redis_url: redis_url),
      output: output
    )
    count = publisher.publish(files: spec_files)
    expect(count).to eq(3)

    # Work — using explicit RspecAdapter
    adapter = Specbandit::RspecAdapter.new(
      rspec_opts: ['--format', 'progress', '--no-color'],
      verbose: false,
      output: output
    )
    worker = Specbandit::Worker.new(
      key: key,
      batch_size: 2,
      adapter: adapter,
      queue: Specbandit::RedisQueue.new(redis_url: redis_url),
      output: output
    )
    exit_code = worker.run

    expect(exit_code).to eq(0)
    expect(output.string).to include('[specbandit] Summary')
    expect(output.string).to include('Batches:  2')
    expect(output.string).to include('Examples: 3')
    expect(output.string).to include('Failures: 0')
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it 'pushes single examples and runs each of them once' do
    dir = Dir.mktmpdir('specbandit-test')
    File.write(File.join(dir, 'slow_spec.rb'), <<~RUBY)
      RSpec.describe 'slow' do
        3.times { |i| it("passes \#{i}") { expect(true).to eq(true) } }
      end
    RUBY
    File.write(File.join(dir, 'fast_spec.rb'), "RSpec.describe('fast') { it('passes') { expect(1).to eq(1) } }\n")

    # Listing loads the spec files with RSpec, so the push runs as a command,
    # in a process of its own, as it does in CI.
    root = File.expand_path('../..', __dir__)
    specbandit = [RbConfig.ruby, '-I', File.join(root, 'lib'), File.join(root, 'bin/specbandit')]
    pushed, status = Open3.capture2e(
      *specbandit, 'push', '--key', key, '--redis-url', redis_url, '--examples', '--pattern', '*_spec.rb',
      chdir: dir, stdin_data: ''
    )

    expect(pushed).to include('Enqueued 4 examples')
    expect(status.exitstatus).to eq(0)
    expect(@redis.lrange(key, 0, -1)).to contain_exactly(
      './fast_spec.rb[1:1]', './slow_spec.rb[1:1]', './slow_spec.rb[1:2]', './slow_spec.rb[1:3]'
    )

    worked, status = Open3.capture2e(
      *specbandit, 'work', '--key', key, '--redis-url', redis_url, '--adapter', 'rspec', '--batch-size', '1',
      chdir: dir
    )

    expect(worked).to include('Batches:  4')
    expect(worked).to include('Examples: 4')
    expect(worked).to include('Failures: 0')
    expect(status.exitstatus).to eq(0)
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  it 'records only the individually failed files, not the whole batch' do
    key_failed = "#{key}-failed"

    Specbandit.configure do |c|
      c.redis_url = redis_url
      c.key = key
      # Use a large batch size so passing and failing files land in the same batch
      c.batch_size = 10
    end

    # Create temporary spec files: 2 pass, 1 fails — all in one batch
    dir = Dir.mktmpdir('specbandit-test')
    2.times do |i|
      File.write(File.join(dir, "pass_#{i}_spec.rb"), <<~RUBY)
        RSpec.describe "pass_#{i}" do
          it "passes" do
            expect(true).to eq(true)
          end
        end
      RUBY
    end
    File.write(File.join(dir, 'fail_0_spec.rb'), <<~RUBY)
      RSpec.describe "fail_0" do
        it "fails" do
          expect(true).to eq(false)
        end
      end
    RUBY

    spec_files = Dir.glob(File.join(dir, '*_spec.rb')).sort

    # Push
    redis_queue = Specbandit::RedisQueue.new(redis_url: redis_url)
    publisher = Specbandit::Publisher.new(
      key: key,
      queue: redis_queue,
      output: output
    )
    count = publisher.publish(files: spec_files)
    expect(count).to eq(3)

    # Work with key_failed configured
    adapter = Specbandit::RspecAdapter.new(
      rspec_opts: ['--format', 'progress', '--no-color'],
      verbose: false,
      output: output
    )
    worker = Specbandit::Worker.new(
      key: key,
      batch_size: 10,
      adapter: adapter,
      key_failed: key_failed,
      queue: Specbandit::RedisQueue.new(redis_url: redis_url),
      output: output
    )
    exit_code = worker.run

    expect(exit_code).to eq(1)

    # Verify only the failing file was recorded, not the passing ones
    failed_files = redis_queue.read_all(key_failed)
    expect(failed_files.size).to eq(1)
    expect(failed_files.first).to end_with('fail_0_spec.rb')

    redis_queue.close
  ensure
    @redis&.del(key_failed, "#{key_failed}:published") if key_failed
    FileUtils.rm_rf(dir) if dir
  end
end
