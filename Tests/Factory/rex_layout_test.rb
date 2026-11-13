# frozen_string_literal: true

require "json"
require "minitest/autorun"
require "open3"
require "rbconfig"
require "tmpdir"
require_relative "../../scripts/factory_rex_layout"

class RexLayoutPlanTest < Minitest::Test
  def test_plans_one_through_seven_workers_in_columns_of_three
    (1..7).each do |count|
      workers = (1..count).map { |index| "worker-#{index}" }
      moves = ArcFactory::RexLayoutPlan.build(anchor_block_id: "director", worker_block_ids: workers)
      columns = workers.each_slice(3).to_a

      assert_equal workers.sort, moves.map(&:block_id).sort, "worker identity drift for #{count} workers"
      refute_includes moves.map(&:block_id), "director"

      horizontal = moves.select { |move| move.direction == "horizontal" }
      assert_equal columns.map(&:first).reverse, horizontal.map(&:block_id), "column order for #{count} workers"
      assert_equal columns.length.downto(1).map { |column| column.fdiv(column + 1) }, horizontal.map(&:ratio)
      assert horizontal.all? { |move| move.anchor_block_id == "director" }

      vertical = moves.select { |move| move.direction == "vertical" }
      expected_vertical = columns.flat_map do |column|
        (column.length - 1).downto(1).map do |row|
          [column.fetch(row), column.fetch(0), row.fdiv(row + 1)]
        end
      end
      assert_equal expected_vertical, vertical.map { |move| [move.block_id, move.anchor_block_id, move.ratio] }
    end
  end

  def test_seven_workers_form_three_three_one
    workers = (1..7).map { |index| "worker-#{index}" }
    moves = ArcFactory::RexLayoutPlan.build(anchor_block_id: "director", worker_block_ids: workers)

    assert_equal [
      ["worker-7", "director", "horizontal", 0.75],
      ["worker-4", "director", "horizontal", 2.0 / 3.0],
      ["worker-1", "director", "horizontal", 0.5],
      ["worker-3", "worker-1", "vertical", 2.0 / 3.0],
      ["worker-2", "worker-1", "vertical", 0.5],
      ["worker-6", "worker-4", "vertical", 2.0 / 3.0],
      ["worker-5", "worker-4", "vertical", 0.5]
    ], moves.map { |move| [move.block_id, move.anchor_block_id, move.direction, move.ratio] }
  end
end

class RexLayoutStateTest < Minitest::Test
  class FakeClient
    attr_reader :moves, :focuses, :closed

    def initialize(block_windows:, active_window_id: "director-window", focused_block_id: "director", fail_move_at: nil)
      @block_windows = block_windows.dup
      @active_window_id = active_window_id
      @focused_block_id = focused_block_id
      @moves = []
      @focuses = []
      @closed = []
      @fail_move_at = fail_move_at
    end

    def inspect_session
      windows = @block_windows.group_by { |_block, window| window }.map do |window, entries|
        {
          "window_id" => window,
          "focused_block_id" => window == @active_window_id ? @focused_block_id : entries.first.first,
          "layers" => [{ "blocks" => entries.map { |block, _| { "block_id" => block } } }]
        }
      end
      ArcFactory::RexSessionSnapshot.new(
        "session_id" => "session",
        "active_window_id" => @active_window_id,
        "windows" => windows
      )
    end

    def move(move)
      @moves << move
      raise ArcFactory::RexLayoutError, "simulated move failure" if @fail_move_at == @moves.length

      @block_windows[move.block_id] = @block_windows.fetch(move.anchor_block_id)
    end

    def focus(block_id)
      @focuses << block_id
      @active_window_id = @block_windows.fetch(block_id)
      @focused_block_id = block_id
    end

    def close(block_id)
      @closed << block_id
      @block_windows.delete(block_id)
    end
  end

  def setup
    @directory = Dir.mktmpdir("rex-layout-test")
    @state_path = File.join(@directory, "state.json")
  end

  def teardown
    FileUtils.remove_entry(@directory) if File.exist?(@directory)
  end

  def test_places_exact_worker_blocks_and_restores_director_focus
    client = FakeClient.new(
      block_windows: {
        "director" => "director-window",
        "worker-1" => "worker-window-1",
        "worker-2" => "worker-window-2",
        "worker-3" => "worker-window-3",
        "worker-4" => "worker-window-4"
      },
      active_window_id: "worker-window-4",
      focused_block_id: "worker-4"
    )
    File.write(@state_path, JSON.generate(version: 1, session: "session", anchor: "director", workers: %w[worker-1 worker-2 worker-3]))

    layout_state(client).place("worker-4")

    assert_equal %w[worker-4 worker-1 worker-3 worker-2], client.moves.map(&:block_id)
    assert_equal ["director"], client.focuses
    assert_empty client.closed
    assert_equal %w[worker-1 worker-2 worker-3 worker-4], JSON.parse(File.read(@state_path)).fetch("workers")
    assert client.moves.all? { |move| move.block_id.start_with?("worker-") }
  end

  def test_reconciles_finished_workers_without_closing_live_panes
    client = FakeClient.new(
      block_windows: {
        "director" => "director-window",
        "worker-1" => "director-window",
        "worker-3" => "director-window",
        "worker-4" => "worker-window-4"
      }
    )
    File.write(@state_path, JSON.generate(version: 1, session: "session", anchor: "director", workers: %w[worker-1 worker-2 worker-3]))

    layout_state(client).place("worker-4")

    assert_equal %w[worker-1 worker-3 worker-4], JSON.parse(File.read(@state_path)).fetch("workers")
    assert_empty client.closed
  end

  def test_placement_failure_closes_only_new_worker_and_restores_director_focus
    client = FakeClient.new(
      block_windows: {
        "director" => "director-window",
        "worker-1" => "director-window",
        "worker-2" => "worker-window-2"
      },
      active_window_id: "worker-window-2",
      focused_block_id: "worker-2",
      fail_move_at: 2
    )
    File.write(@state_path, JSON.generate(version: 1, session: "session", anchor: "director", workers: ["worker-1"]))

    error = assert_raises(ArcFactory::RexLayoutError) { layout_state(client).place("worker-2") }

    assert_match(/simulated move failure/, error.message)
    assert_equal ["worker-2"], client.closed
    assert_equal "director", client.focuses.last
    assert_equal ["worker-1"], JSON.parse(File.read(@state_path)).fetch("workers")
  end

  private

  def layout_state(client)
    ArcFactory::RexLayoutState.new(
      state_path: @state_path,
      anchor_block_id: "director",
      session_id: "session",
      client: client
    )
  end
end

class RexWrapperProcessTest < Minitest::Test
  def test_surfaces_move_failure_and_closes_the_exact_new_block
    Dir.mktmpdir("rex-wrapper-test") do |directory|
      log_path = File.join(directory, "rex.log")
      fake_rex = File.join(directory, "rex")
      File.write(fake_rex, <<~RUBY)
        #!#{RbConfig.ruby}
        require "json"
        File.open(ENV.fetch("FAKE_REX_LOG"), "a") { |file| file.puts(JSON.generate(ARGV)) }
        if ARGV.each_cons(2).any? { |pair| pair == ["window", "new"] }
          puts JSON.generate(window_id: "worker-window", block_ids: ["worker-new"])
        elsif ARGV.each_cons(2).any? { |pair| pair == ["session", "inspect"] }
          puts JSON.generate(
            session_id: "session",
            active_window_id: "worker-window",
            windows: [
              { window_id: "director-window", focused_block_id: "director", layers: [{ blocks: [{ block_id: "director" }] }] },
              { window_id: "worker-window", focused_block_id: "worker-new", layers: [{ blocks: [{ block_id: "worker-new" }] }] }
            ]
          )
        elsif ARGV.include?("session.move_block")
          warn "simulated placement failure"
          exit 1
        end
      RUBY
      FileUtils.chmod(0o755, fake_rex)

      env = {
        "ARC_FACTORY_REX_BINARY" => fake_rex,
        "ARC_FACTORY_REX_SERVER" => "",
        "ARC_FACTORY_REX_SESSION" => "session",
        "ARC_FACTORY_REX_ANCHOR_BLOCK" => "director",
        "ARC_FACTORY_REX_LAYOUT_STATE" => File.join(directory, "layout.json"),
        "FAKE_REX_LOG" => log_path
      }
      wrapper = File.expand_path("../../scripts/rex", __dir__)
      stdout, stderr, status = Open3.capture3(
        env,
        wrapper,
        "window", "new", "-s", "session", "subagent-deadbeef", "--focus=false", "--json", "--", "sleep", "60"
      )

      refute status.success?
      assert_empty stdout
      assert_match(/ARC factory Rex placement failed: Rex move block failed/, stderr)
      calls = File.readlines(log_path, chomp: true).map { |line| JSON.parse(line) }
      assert calls.any? { |arguments| arguments.each_cons(3).any? { |items| items == ["block", "close", "-s"] } && arguments.include?("worker-new") }
      assert calls.any? { |arguments| arguments.include?("focus") && arguments.last == "director" }
    end
  end
end

class RexLayoutEnvironmentTest < Minitest::Test
  def test_non_rex_factory_does_not_change_pi_environment
    environment = ArcFactory::RexLayoutEnvironment.new(root: Dir.pwd, enabled: false, env: {})

    assert_empty environment.overrides
  end

  def test_rex_factory_requires_a_stable_director_block
    error = assert_raises(ArcFactory::RexLayoutError) do
      ArcFactory::RexLayoutEnvironment.new(
        root: Dir.pwd,
        enabled: true,
        env: { "REX_SESSION" => "session", "PATH" => ENV.fetch("PATH") }
      )
    end

    assert_match(/REX_BLOCK is not set/, error.message)
  end
end
