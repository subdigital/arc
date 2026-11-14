# frozen_string_literal: true

require_relative "factory_rex_layout"

module ArcFactory
  # The Director's own account of why a cycle ended, taken from a line like
  #   FACTORY_STATUS: waiting_on_you: ARC-101 passed QA and needs review
  # that precedes the FACTORY_IDLE marker.
  class Verdict
    STATES = {
      "picked" => "picked up work",
      "waiting_on_you" => "waiting on you",
      "blocked" => "blocked",
      "nothing_to_do" => "nothing to do"
    }.freeze
    LINE = /\AFACTORY_STATUS:\s*(#{STATES.keys.join("|")})\b\s*[:\-–—]?\s*(.*?)\s*\z/

    attr_reader :state, :detail

    def self.parse(text)
      match = text.lines.reverse_each.lazy.filter_map { |line| LINE.match(line.strip) }.first
      match ? new(match[1], match[2]) : unreported
    end

    def self.unreported
      new("unreported", "")
    end

    def initialize(state, detail)
      @state = state
      @detail = detail
    end

    def label
      STATES.fetch(state, "status not reported")
    end

    def summary
      detail.empty? ? label : "#{label}: #{detail}"
    end
  end

  # Deterministic counts from `arc list --json`, with no model involved. A ticket waiting on the user is parked
  # whatever its status; everything else is bucketed by status. Backlog is deliberately deferred work, and a ticket
  # blocked by an open relation cannot move, so neither counts as actionable.
  class TicketTriage
    def initialize(tickets)
      open = tickets.reject { |ticket| %w[done canceled].include?(ticket["status"]) }
      @waiting = identifiers(open.select { |ticket| ticket["waitingOn"] == "user" })
      free = open.reject { |ticket| ticket["waitingOn"] == "user" }
      @in_progress = identifiers(free, "in_progress")
      @in_review = identifiers(free, "in_review")
      queued = free.select { |ticket| %w[todo backlog].include?(ticket["status"]) }
      @blocked = identifiers(queued.select { |ticket| ticket["blocked"] })
      unblocked = queued.reject { |ticket| ticket["blocked"] }
      @todo = identifiers(unblocked, "todo")
      @backlog = identifiers(unblocked, "backlog")
    end

    attr_reader :waiting, :in_progress, :in_review, :todo, :backlog, :blocked

    # What the Director could act on right now. An `in_review` ticket that is not marked as waiting on the user is
    # included: the Director is expected to mark it, so waking it is how that gets fixed.
    def actionable
      in_progress + in_review + todo
    end

    def actionable?
      !actionable.empty?
    end

    def summary
      parts = []
      parts << "#{waiting.size} waiting on you" unless waiting.empty?
      parts << "#{in_progress.size} in progress" unless in_progress.empty?
      parts << "#{in_review.size} in review (not marked as waiting on you)" unless in_review.empty?
      parts << "#{todo.size} todo" unless todo.empty?
      parts << "#{backlog.size} backlog" unless backlog.empty?
      parts << "#{blocked.size} blocked" unless blocked.empty?
      parts.empty? ? "no open tickets" : parts.join(", ")
    end

    def compact
      parts = []
      parts << "#{waiting.size} for you" unless waiting.empty?
      parts << "#{in_progress.size} active" unless in_progress.empty?
      parts << "#{in_review.size} in review" unless in_review.empty?
      parts << "#{todo.size} todo" unless todo.empty?
      parts.join(" · ")
    end

    def queue_summary
      parts = []
      parts << "active #{in_progress.join(", ")}" unless in_progress.empty?
      parts << "review #{in_review.join(", ")}" unless in_review.empty?
      parts << "ready #{todo.join(", ")}" unless todo.empty?
      parts << "waiting on you #{waiting.join(", ")}" unless waiting.empty?
      parts << "blocked #{blocked.join(", ")}" unless blocked.empty?
      parts << "backlog #{backlog.join(", ")}" unless backlog.empty?
      parts.empty? ? "no open tickets" : parts.join("; ")
    end

    private

    def identifiers(tickets, status = nil)
      tickets = tickets.select { |ticket| ticket["status"] == status } if status
      tickets.filter_map { |ticket| ticket["identifier"] }
    end
  end

  # Best-effort tab title: any Rex failure disables it rather than the factory.
  class RexTitle
    def self.build(env: ENV, log: nil)
      session = env.fetch("REX_SESSION", "").strip
      block = env.fetch("REX_BLOCK", "").strip
      return new(nil, nil) if session.empty? || block.empty?

      client = RexLayoutClient.new(
        binary: env.fetch("ARC_FACTORY_REX_BINARY", "rex"),
        server: env.fetch("REX_SERVER", ""),
        session_id: session
      )
      new(client, block, log: log)
    end

    def initialize(client, block_id, log: nil)
      @client = client
      @block_id = block_id
      @log = log
      @window_id = nil
      @original = nil
      @current = nil
    end

    def enabled?
      !@client.nil?
    end

    def set(text)
      return unless @client
      return if text == @current

      locate unless @window_id
      @client.rename_window(@window_id, text)
      @current = text
    rescue RexLayoutError => error
      disable("Rex tab title disabled: #{error.message}")
    end

    def restore
      return unless @client && @window_id && @original && @original != @current

      @client.rename_window(@window_id, @original)
    rescue RexLayoutError
      nil
    end

    private

    def locate
      snapshot = @client.inspect_session
      @window_id = snapshot.window_for(@block_id)
      raise RexLayoutError, "block #{@block_id} is not in Rex session #{snapshot.session_id}" unless @window_id

      @original = snapshot.window_label(@window_id)
    end

    def disable(message)
      @log&.factory(message)
      @client = nil
    end
  end

  class FactoryStatus
    attr_accessor :verdict
    attr_reader :triage

    def initialize(title: nil)
      @title = title
      @verdict = nil
      @triage = nil
      @phase = :starting
      @next_poll = nil
    end

    def tickets=(tickets)
      @triage = TicketTriage.new(tickets)
    end

    def running(note = "Director running")
      @phase = note
      @next_poll = nil
      publish
    end

    def failed
      @phase = :failed
      @next_poll = nil
      publish
    end

    def sleeping(next_poll)
      @phase = :sleeping
      @next_poll = next_poll
      publish
    end

    def summary_line
      parts = []
      parts << "last cycle: #{verdict.summary}" if verdict
      parts << "Arc: #{triage.summary}" if triage
      parts.join(" | ")
    end

    def title_text
      parts = ["factory", phase_label]
      parts << triage.compact if triage && !triage.compact.empty?
      parts << "next #{@next_poll.strftime("%H:%M")}" if @next_poll
      parts.join(" · ")
    end

    def finish
      @title&.restore
    end

    private

    def phase_label
      case @phase
      when :starting then "starting"
      when :failed then "last cycle failed"
      when :sleeping then triage&.actionable? == false ? "idle" : "sleeping"
      else @phase
      end
    end

    def publish
      @title&.set(title_text)
    end
  end
end
