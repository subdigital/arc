# frozen_string_literal: true

require "fileutils"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require "timeout"

class FactoryProcessTest < Minitest::Test
  MINIMUM_RETRY_GAP = 0.9

  def setup
    @root = Dir.mktmpdir("arc-factory-test")
    @scripts = File.join(@root, "scripts")
    @bin = File.join(@root, "bin")
    @git = File.join(@root, ".git")
    FileUtils.mkdir_p([@scripts, @bin, @git])
    %w[factory factory_rex_layout.rb rex].each do |script|
      FileUtils.cp(File.expand_path("../../scripts/#{script}", __dir__), File.join(@scripts, script))
    end

    @outage = File.join(@root, "arc-outage")
    @arc_failures = File.join(@root, "arc-failures")
    @pi_invocations = File.join(@root, "pi-invocations")
    @initial_director = File.join(@root, "initial-director")
    install_fake_arc
    install_fake_pi
  end

  def teardown
    stop_factory if @wait_thread&.alive?
    FileUtils.remove_entry(@root) if @root && File.exist?(@root)
  end

  def test_overdue_reconciliation_preserves_minimum_sleep_after_arc_failure
    start_factory
    wait_for_file(@initial_director)
    sleep 0.75
    File.write(@outage, "down")

    wait_for_lines(@arc_failures, 2)
    failures = timestamps(@arc_failures)

    assert_operator failures[1] - failures[0], :>=, MINIMUM_RETRY_GAP,
                    -> { "expected Arc failure retries at least 1s apart, got #{factory_diagnostics(failures)}" }
  end

  def test_overdue_reconciliation_preserves_minimum_sleep_after_director_failure
    start_factory("PI_FAIL_AFTER_INITIAL" => "1")

    wait_for_lines(@pi_invocations, 3)
    invocations = timestamps(@pi_invocations)

    assert_operator invocations[2] - invocations[1], :>=, MINIMUM_RETRY_GAP,
                    -> { "expected Director failure retries at least 1s apart, got #{factory_diagnostics(invocations)}" }
  end

  private

  def install_fake_arc
    write_executable("arc", <<~RUBY)
      #!#{RbConfig.ruby}
      if ARGV[0] == "list"
        if File.exist?(ENV.fetch("ARC_OUTAGE"))
          File.open(ENV.fetch("ARC_FAILURES"), "a") do |file|
            file.puts(Process.clock_gettime(Process::CLOCK_MONOTONIC))
          end
          warn "simulated Arc outage"
          exit 1
        end
        puts '[{"identifier":"ARC-1"}]'
      else
        puts '{"identifier":"ARC-1","updatedAt":"stable"}'
      end
    RUBY
  end

  def install_fake_pi
    write_executable("pi", <<~RUBY)
      #!#{RbConfig.ruby}
      invocation_file = ENV.fetch("PI_INVOCATIONS")
      invocation = File.exist?(invocation_file) ? File.readlines(invocation_file).length + 1 : 1
      File.open(invocation_file, "a") do |file|
        file.puts(Process.clock_gettime(Process::CLOCK_MONOTONIC))
      end
      STDIN.gets
      if invocation > 1 && ENV["PI_FAIL_AFTER_INITIAL"] == "1"
        warn "simulated Director failure"
        exit 1
      end
      File.write(ENV.fetch("INITIAL_DIRECTOR"), "done")
      puts '{"type":"message_end","message":{"role":"assistant","content":[{"type":"text","text":"FACTORY_IDLE"}]}}'
      puts '{"type":"agent_settled"}'
    RUBY
  end

  def write_executable(name, content)
    path = File.join(@bin, name)
    File.write(path, content)
    FileUtils.chmod(0o755, path)
  end

  def start_factory(extra_env = {})
    env = {
      "PATH" => "#{@bin}:#{ENV.fetch("PATH")}",
      "NO_COLOR" => "1",
      "ARC_OUTAGE" => @outage,
      "ARC_FAILURES" => @arc_failures,
      "PI_INVOCATIONS" => @pi_invocations,
      "INITIAL_DIRECTOR" => @initial_director,
      "ARC_FACTORY_MIN_SLEEP" => "1",
      "ARC_FACTORY_MAX_SLEEP" => "8",
      "ARC_FACTORY_RECONCILE_INTERVAL" => "1"
    }.merge(extra_env)

    @factory_stdin, @factory_output, @wait_thread = Open3.popen2e(
      env,
      RbConfig.ruby,
      File.join(@scripts, "factory"),
      chdir: @root
    )
    @factory_stdin.close
    @output = +""
    @output_reader = Thread.new { @output << @factory_output.read }
  end

  def stop_factory
    Process.kill("INT", @wait_thread.pid)
    Timeout.timeout(5) { @wait_thread.value }
  rescue Errno::ESRCH
    nil
  ensure
    @output_reader&.join(1)
  end

  def wait_for_file(path)
    wait_until { File.exist?(path) }
  end

  def wait_for_lines(path, count)
    wait_until { File.exist?(path) && File.readlines(path).length >= count }
  end

  def wait_until
    Timeout.timeout(5) do
      loop do
        return if yield
        raise "factory exited early:\n#{@output}" unless @wait_thread.alive?

        sleep 0.01
      end
    end
  end

  def timestamps(path)
    File.readlines(path, chomp: true).map(&:to_f)
  end

  def factory_diagnostics(timestamps)
    gaps = timestamps.each_cons(2).map { |first, second| second - first }
    "gaps=#{gaps.inspect}\n#{@output}"
  end
end
