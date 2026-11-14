# frozen_string_literal: true

require "fileutils"
require "json"
require "open3"

module ArcFactory
  class RexLayoutError < StandardError; end

  RexMove = Data.define(:block_id, :anchor_block_id, :direction, :ratio)

  class RexLayoutPlan
    MAX_WORKERS_PER_COLUMN = 3

    def self.build(anchor_block_id:, worker_block_ids:)
      columns = worker_block_ids.each_slice(MAX_WORKERS_PER_COLUMN).to_a
      moves = []

      columns.length.downto(1) do |column_number|
        column = columns.fetch(column_number - 1)
        moves << RexMove.new(
          block_id: column.fetch(0),
          anchor_block_id: anchor_block_id,
          direction: "horizontal",
          ratio: column_number.fdiv(column_number + 1)
        )
      end

      columns.each do |column|
        (column.length - 1).downto(1) do |row_index|
          moves << RexMove.new(
            block_id: column.fetch(row_index),
            anchor_block_id: column.fetch(0),
            direction: "vertical",
            ratio: row_index.fdiv(row_index + 1)
          )
        end
      end

      moves
    end
  end

  class RexSessionSnapshot
    attr_reader :session_id, :active_window_id, :focused_block_id, :block_windows

    def initialize(payload)
      @session_id = payload.fetch("session_id")
      @active_window_id = payload["active_window_id"]
      @block_windows = {}
      @window_labels = {}
      @focused_block_id = nil

      Array(payload["windows"]).each do |window|
        window_id = window.fetch("window_id")
        @window_labels[window_id] = window["label"]
        @focused_block_id = window["focused_block_id"] if window_id == @active_window_id
        Array(window["layers"]).each do |layer|
          Array(layer["blocks"]).each do |block|
            @block_windows[block.fetch("block_id")] = window_id
          end
        end
      end
    end

    def include_block?(block_id)
      @block_windows.key?(block_id)
    end

    def window_for(block_id)
      @block_windows[block_id]
    end

    def window_label(window_id)
      @window_labels[window_id]
    end
  end

  class RexLayoutClient
    def initialize(binary:, server:, session_id:)
      @binary = binary
      @server = server
      @session_id = session_id
    end

    def inspect_session
      payload = run_json("session inspect", "session", "inspect", @session_id, "--json")
      RexSessionSnapshot.new(payload)
    end

    def move(move)
      arguments = {
        session_id: @session_id,
        block_id: move.block_id,
        anchor_block_id: move.anchor_block_id,
        direction: move.direction,
        side: "after",
        ratio: move.ratio
      }
      run_json("move block", "api", "call", "-s", @session_id, "session.move_block", JSON.generate(arguments))
    end

    def rename_window(window_id, label)
      run("rename window", "window", "rename", "-s", @session_id, window_id, label)
    end

    def focus(block_id)
      run("focus Director", "focus", "-s", @session_id, block_id)
    end

    def close(block_id)
      run("close worker", "block", "close", "-s", @session_id, block_id, allow_gone: true)
    end

    private

    def command(*arguments)
      global = ["--autostart=false"]
      global.concat(["-S", @server]) if @server && !@server.empty?
      [@binary, *global, *arguments]
    end

    def run_json(description, *arguments)
      stdout = run(description, *arguments)
      JSON.parse(stdout)
    rescue JSON::ParserError => error
      raise RexLayoutError, "Rex #{description} returned invalid JSON: #{error.message}"
    end

    def run(description, *arguments, allow_gone: false)
      stdout, stderr, status = Open3.capture3(*command(*arguments))
      return stdout if status.success? || (allow_gone && status.exitstatus == 3)

      detail = stderr.strip.empty? ? stdout.strip : stderr.strip
      raise RexLayoutError, "Rex #{description} failed with exit #{status.exitstatus}: #{detail.slice(0, 512)}"
    rescue Errno::ENOENT => error
      raise RexLayoutError, "Rex #{description} could not start: #{error.message}"
    end
  end

  class RexLayoutState
    def initialize(state_path:, anchor_block_id:, session_id:, client:)
      @state_path = state_path
      @lock_path = "#{state_path}.lock"
      @anchor_block_id = anchor_block_id
      @session_id = session_id
      @client = client
    end

    def place(worker_block_id)
      FileUtils.mkdir_p(File.dirname(@state_path))
      File.open(@lock_path, File::RDWR | File::CREAT, 0o600) do |lock|
        lock.flock(File::LOCK_EX)
        place_locked(worker_block_id)
      ensure
        lock.flock(File::LOCK_UN)
      end
    end

    private

    def place_locked(worker_block_id)
      begin
        before = @client.inspect_session
        validate_session(before)
        raise RexLayoutError, "Director anchor #{@anchor_block_id} is not present in Rex session #{@session_id}." unless before.include_block?(@anchor_block_id)
        raise RexLayoutError, "New worker block #{worker_block_id} is not present in Rex session #{@session_id}." unless before.include_block?(worker_block_id)

        workers = reconciled_workers(before)
        workers.delete(worker_block_id)
        workers << worker_block_id

        RexLayoutPlan.build(anchor_block_id: @anchor_block_id, worker_block_ids: workers).each do |move|
          @client.move(move)
        end
        @client.focus(@anchor_block_id)
        verify_layout(workers)
        write_state(workers)
      rescue StandardError => error
        cleanup_errors = []
        begin
          @client.close(worker_block_id)
        rescue StandardError => cleanup_error
          cleanup_errors << cleanup_error
        end
        begin
          @client.focus(@anchor_block_id)
        rescue StandardError => focus_error
          cleanup_errors << focus_error
        end

        if cleanup_errors.empty?
          raise error
        end

        details = cleanup_errors.map(&:message).join("; ")
        raise RexLayoutError, "#{error.message} Cleanup was incomplete: #{details}"
      end
    end

    def validate_session(snapshot)
      return if snapshot.session_id == @session_id

      raise RexLayoutError, "Rex session identity changed from #{@session_id} to #{snapshot.session_id}."
    end

    def reconciled_workers(snapshot)
      read_state.fetch("workers", [])
                .select { |block_id| block_id != @anchor_block_id && snapshot.include_block?(block_id) }
                .uniq
    end

    def read_state
      return { "workers" => [] } unless File.exist?(@state_path)

      payload = JSON.parse(File.read(@state_path))
      return payload if payload["session"] == @session_id && payload["anchor"] == @anchor_block_id && payload["workers"].is_a?(Array)

      { "workers" => [] }
    rescue JSON::ParserError, Errno::ENOENT
      { "workers" => [] }
    end

    def verify_layout(workers)
      snapshot = @client.inspect_session
      validate_session(snapshot)
      anchor_window = snapshot.window_for(@anchor_block_id)
      raise RexLayoutError, "Director anchor #{@anchor_block_id} disappeared during placement." unless anchor_window
      unless snapshot.active_window_id == anchor_window && snapshot.focused_block_id == @anchor_block_id
        raise RexLayoutError, "Rex did not preserve focus on Director anchor #{@anchor_block_id}."
      end

      misplaced = workers.reject { |block_id| snapshot.window_for(block_id) == anchor_window }
      return if misplaced.empty?

      raise RexLayoutError, "Rex left worker blocks outside the Director window: #{misplaced.join(", ")}."
    end

    def write_state(workers)
      payload = JSON.generate({ version: 1, session: @session_id, anchor: @anchor_block_id, workers: workers })
      temporary = "#{@state_path}.#{Process.pid}.tmp"
      File.write(temporary, payload, mode: "w", perm: 0o600)
      File.rename(temporary, @state_path)
    ensure
      FileUtils.rm_f(temporary) if defined?(temporary)
    end
  end

  class RexLayoutEnvironment
    STANDARD_REX_BINARY = "Library/Application Support/com.superlogical.rex/RexServer/Versions/Current/Rex Server.app/Contents/MacOS/rex"

    attr_reader :overrides

    def initialize(root:, enabled:, env: ENV, pid: Process.pid)
      @root = root
      @env = env
      @pid = pid
      @overrides = enabled ? build_overrides : {}
    end

    def cleanup
      return unless @state_path

      FileUtils.rm_f(@state_path)
      FileUtils.rm_f("#{@state_path}.lock")
    end

    private

    def build_overrides
      session = required("REX_SESSION")
      anchor = required("REX_BLOCK")
      wrapper = File.join(@root, "scripts", "rex")
      binary = resolve_rex_binary(wrapper)
      @state_path = File.join(@root, ".git", "arc-factory-rex-layout-#{@pid}.json")

      {
        "REX_BIN_DIR" => File.dirname(wrapper),
        "ARC_FACTORY_REX_BINARY" => binary,
        "ARC_FACTORY_REX_SERVER" => @env.fetch("REX_SERVER", ""),
        "ARC_FACTORY_REX_SESSION" => session,
        "ARC_FACTORY_REX_ANCHOR_BLOCK" => anchor,
        "ARC_FACTORY_REX_LAYOUT_STATE" => @state_path
      }
    end

    def required(name)
      value = @env.fetch(name, "").strip
      return value unless value.empty?

      raise RexLayoutError, "REX=1 requires running the factory inside Rex (#{name} is not set)"
    end

    def resolve_rex_binary(wrapper)
      candidates = []
      bin_dir = @env.fetch("REX_BIN_DIR", "").strip
      candidates << File.join(bin_dir, "rex") unless bin_dir.empty?
      @env.fetch("PATH", "").split(File::PATH_SEPARATOR).each do |directory|
        candidates << File.join(directory, "rex") unless directory.empty?
      end
      candidates << File.join(Dir.home, STANDARD_REX_BINARY)

      wrapper_path = File.realpath(wrapper)
      binary = candidates.find do |candidate|
        File.file?(candidate) && File.executable?(candidate) && File.realpath(candidate) != wrapper_path
      rescue Errno::ENOENT
        false
      end
      return File.realpath(binary) if binary

      raise RexLayoutError, "REX=1 requires an executable Rex CLI outside the factory wrapper"
    end
  end
end
