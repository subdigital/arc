# frozen_string_literal: true

require "fileutils"
require "json"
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
    %w[factory factory_rex_layout.rb factory_status.rb rex].each do |script|
      FileUtils.cp(File.expand_path("../../scripts/#{script}", __dir__), File.join(@scripts, script))
    end

    @outage = File.join(@root, "arc-outage")
    @arc_failures = File.join(@root, "arc-failures")
    @pi_invocations = File.join(@root, "pi-invocations")
    @pi_steers = File.join(@root, "pi-steers")
    @git_version = File.join(@root, "git-version")
    @initial_director = File.join(@root, "initial-director")
    @tickets = File.join(@root, "arc-tickets")
    @version = File.join(@root, "arc-version")
    install_fake_arc
    install_fake_git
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

  def test_idle_cycle_reports_director_verdict_and_arc_counts
    start_factory
    wait_for_file(@initial_director)
    wait_until { @output.include?("Arc: 1 in review (not marked as waiting on you)") }

    assert_includes @output, "Arc queue: review ARC-1"
    assert_includes @output, "Director and agents are idle (waiting on you: ARC-1 needs review)"
  end

  def test_director_activity_describes_work_instead_of_only_naming_tools
    start_factory("PI_EMIT_ACTIVITY" => "1")
    wait_until { @output.include?("worker abcdef12") }

    assert_includes @output, "Director reading roles/DIRECTOR.md"
    assert_includes @output, "Director running shell: git status --short"
    assert_includes @output, "Director launching QA agent for ARC-42 (async, test-model)"
    assert_includes @output, "Director launched QA agent for ARC-42 (async, test-model) as worker abcdef12"
    refute_includes @output, "Director tool started"
    refute_includes @output, "Director launched checking worker"
  end

  def test_long_cycle_reports_what_the_director_is_waiting_for
    start_factory("PI_EMIT_ACTIVITY" => "1", "PI_DELAY_RESULT" => "0.2", "ARC_FACTORY_PROGRESS_INTERVAL" => "0.05")
    wait_until { @output.include?("waiting for QA agent for ARC-42") }

    assert_match(/Director still working after \d+s: waiting for QA agent for ARC-42 .*\[abcdef12\]/, @output)
  end

  def test_question_can_steer_an_active_director_cycle
    start_factory("ARC_FACTORY_FORCE_INTERACTIVE" => "1", "PI_WAIT_FOR_STEER" => "1")
    wait_for_file(@initial_director)
    @factory_stdin.puts("What is happening now?")
    @factory_stdin.flush
    wait_for_file(@pi_steers)
    wait_until { @output.include?("steering Director: What is happening now?") }

    steer = JSON.parse(File.read(@pi_steers))
    assert_equal "steer", steer["type"]
    assert_equal "What is happening now?", steer["message"]
    assert_includes @output, "steering Director: What is happening now?"
  end

  def test_enter_requests_progress_while_director_is_active
    start_factory("ARC_FACTORY_FORCE_INTERACTIVE" => "1", "PI_WAIT_FOR_STEER" => "1")
    wait_for_file(@initial_director)
    @factory_stdin.puts
    @factory_stdin.flush
    wait_for_file(@pi_steers)
    wait_until { @output.include?("requesting an immediate Director progress update") }

    steer = JSON.parse(File.read(@pi_steers))
    assert_equal "steer", steer["type"]
    assert_match(/concise progress update/, steer["message"])
  end

  def test_rex_tab_title_tracks_state_and_is_restored_on_exit
    rename_log = File.join(@root, "rex-renames")
    install_fake_rex(rename_log)
    start_factory(
      "REX_SESSION" => "session:test",
      "REX_BLOCK" => "block:director",
      "ARC_FACTORY_REX_BINARY" => File.join(@bin, "fake-rex"),
      "ARC_FACTORY_RECONCILE_INTERVAL" => "30"
    )

    begin
      wait_until { File.exist?(rename_log) && File.read(rename_log).include?("sleeping") }
    rescue Timeout::Error
      flunk "no title: #{File.exist?(rename_log) ? File.read(rename_log) : "(no log)"}\n#{@output}"
    end
    stop_factory

    renames = File.readlines(rename_log, chomp: true)
    assert renames.all? { |line| line.include?("window:one") && line.include?("session:test") }
    assert_match(/factory · Director running/, renames.join("\n"))
    assert_match(/factory · sleeping · 1 in review · next \d\d:\d\d/, renames.join("\n"))
    assert_match(/Window original\z/, renames.last)
  end

  def test_repository_change_wakes_the_director_even_when_arc_has_nothing_actionable
    write_tickets([{ "identifier" => "ARC-1", "status" => "in_review", "waitingOn" => "user" }])
    start_factory("ARC_FACTORY_RECONCILE_INTERVAL" => "30")
    wait_until { @output.include?("Director and agents are idle") }

    File.write(@git_version, "commit-2")
    wait_for_lines(@pi_invocations, 2)

    assert_includes @output, "repository changes detected"
  end

  def test_enter_forces_a_director_cycle_when_nothing_changed
    start_factory("ARC_FACTORY_FORCE_INTERACTIVE" => "1", "ARC_FACTORY_RECONCILE_INTERVAL" => "30")
    wait_until { @output.match?(/sleeping \d+s;/) }
    @factory_stdin.puts
    @factory_stdin.flush
    wait_for_lines(@pi_invocations, 2)

    assert_includes @output, "immediate Director cycle requested"
  end

  def test_tickets_waiting_on_the_user_do_not_wake_the_director_until_the_user_answers
    write_tickets([{ "identifier" => "ARC-1", "status" => "in_review", "waitingOn" => "user" }])
    start_factory("ARC_FACTORY_RECONCILE_INTERVAL" => "1")
    # The baseline is taken after the first cycle ends, so edit only once that has happened.
    wait_until { @output.include?("Arc: 1 waiting on you") }

    # Edits to a parked ticket, and the reconcile timer, find nothing for the Director to do.
    write_version("edited")
    wait_until { @output.include?("Arc changed but nothing is actionable") }
    sleep 2.5
    assert_equal 1, File.readlines(@pi_invocations).length, @output
    assert_includes @output, "Arc: 1 waiting on you"

    # The user replies: the field clears, the ticket becomes actionable, and the Director wakes.
    write_tickets([{ "identifier" => "ARC-1", "status" => "in_review", "waitingOn" => nil }])
    write_version("answered")
    wait_for_lines(@pi_invocations, 2)
    assert_includes @output, "Arc changes detected"
  end

  def test_rex_tab_title_failure_does_not_stop_factory
    install_fake_rex(File.join(@root, "rex-renames"), fail_rename: true)
    start_factory(
      "REX_SESSION" => "session:test",
      "REX_BLOCK" => "block:director",
      "ARC_FACTORY_REX_BINARY" => File.join(@bin, "fake-rex")
    )

    wait_for_file(@initial_director)
    wait_until { @output.include?("Rex tab title disabled") && @output.include?("Director and agents are idle") }
  end

  private

  def install_fake_rex(rename_log, fail_rename: false)
    write_executable("fake-rex", <<~RUBY)
      #!#{RbConfig.ruby}
      args = ARGV.reject { |argument| argument.start_with?("--autostart") }
      if args[0, 2] == %w[session inspect]
        puts '{"session_id":"session:test","active_window_id":"window:one","windows":[{"window_id":"window:one","label":"Window original","layers":[{"blocks":[{"block_id":"block:director"}]}]}]}'
      elsif args[0, 2] == %w[window rename]
        #{fail_rename ? 'warn "rename refused"; exit 1' : %(File.open(#{rename_log.inspect}, "a") { |file| file.puts(args.join(" ")) })}
      end
    RUBY
  end

  def write_tickets(tickets)
    File.write(@tickets, JSON.generate(tickets))
  end

  def write_version(version)
    File.write(@version, version)
  end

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
        tickets = ENV.fetch("ARC_TICKETS")
        puts File.exist?(tickets) ? File.read(tickets) : '[{"identifier":"ARC-1","status":"in_review"}]'
      else
        version = ENV.fetch("ARC_VERSION")
        puts '{"identifier":"ARC-1","updatedAt":"' + (File.exist?(version) ? File.read(version) : "stable") + '"}'
      end
    RUBY
  end

  def install_fake_git
    write_executable("git", <<~RUBY)
      #!#{RbConfig.ruby}
      version = ENV.fetch("GIT_VERSION")
      if ARGV[0, 3] == %w[rev-parse --verify HEAD]
        puts File.exist?(version) ? File.read(version) : "commit-1"
      elsif ARGV[0] == "status"
        puts ENV.fetch("GIT_STATUS", "")
      else
        warn "unexpected fake git command: \#{ARGV.join(" ")}"
        exit 1
      end
    RUBY
  end

  def install_fake_pi
    write_executable("pi", <<~RUBY)
      #!#{RbConfig.ruby}
      $stdout.sync = true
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
      require "json"
      if ENV["PI_WAIT_FOR_STEER"] == "1"
        File.write(ENV.fetch("PI_STEERS"), STDIN.gets)
      end
      if ENV["PI_EMIT_ACTIVITY"] == "1"
        puts JSON.generate(type: "tool_execution_start", toolCallId: "read-1", toolName: "read", args: { path: File.join(Dir.pwd, "roles/DIRECTOR.md") })
        puts JSON.generate(type: "tool_execution_end", toolCallId: "read-1", toolName: "read", result: {}, isError: false, durationMs: 12)
        puts JSON.generate(type: "tool_execution_start", toolCallId: "bash-1", toolName: "bash", args: { command: "git status --short" })
        puts JSON.generate(type: "tool_execution_end", toolCallId: "bash-1", toolName: "bash", result: {}, isError: false, durationMs: 25)
        puts JSON.generate(type: "tool_execution_start", toolCallId: "agent-1", toolName: "subagent", args: { agent: "worker", model: "local/test-model", async: true, task: "Act only as a fresh QA Agent for ARC-42. Verify the change." })
        puts JSON.generate(type: "tool_execution_end", toolCallId: "agent-1", toolName: "subagent", result: { details: { asyncId: "abcdef12-3456" } }, isError: false, durationMs: 30)
      end
      sleep ENV.fetch("PI_DELAY_RESULT", "0").to_f
      text = "Cycle summary.\\nFACTORY_STATUS: waiting_on_you: ARC-1 needs review\\nFACTORY_IDLE"
      puts JSON.generate(type: "message_end", message: { role: "assistant", content: [{ type: "text", text: text }] })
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
      "REX_SESSION" => "",
      "REX_BLOCK" => "",
      "REX_SERVER" => "",
      "ARC_OUTAGE" => @outage,
      "ARC_FAILURES" => @arc_failures,
      "ARC_TICKETS" => @tickets,
      "ARC_VERSION" => @version,
      "PI_INVOCATIONS" => @pi_invocations,
      "PI_STEERS" => @pi_steers,
      "GIT_VERSION" => @git_version,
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
    @factory_stdin.close unless extra_env["ARC_FACTORY_FORCE_INTERACTIVE"] == "1"
    @output = +""
    @output_reader = Thread.new { @factory_output.each_line { |line| @output << line } }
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
