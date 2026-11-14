# frozen_string_literal: true

require "minitest/autorun"
require_relative "../../scripts/factory_status"

class VerdictTest < Minitest::Test
  def test_parses_state_and_detail_from_last_status_line
    text = "Summary\nFACTORY_STATUS: picked: old\nFACTORY_STATUS: waiting_on_you: ARC-101 needs review\nFACTORY_IDLE\n"
    verdict = ArcFactory::Verdict.parse(text)

    assert_equal "waiting_on_you", verdict.state
    assert_equal "waiting on you: ARC-101 needs review", verdict.summary
  end

  def test_accepts_dash_separator_and_missing_detail
    assert_equal "ARC-2 done", ArcFactory::Verdict.parse("FACTORY_STATUS: picked - ARC-2 done").detail
    assert_equal "nothing to do", ArcFactory::Verdict.parse("FACTORY_STATUS: nothing_to_do").summary
  end

  def test_missing_or_invalid_status_is_unreported
    ["no status here", "FACTORY_STATUS: sleeping: zzz"].each do |text|
      verdict = ArcFactory::Verdict.parse(text)
      assert_equal "unreported", verdict.state
      assert_equal "status not reported", verdict.summary
    end
  end
end

class TicketTriageTest < Minitest::Test
  TICKETS = [
    { "identifier" => "ARC-1", "status" => "in_progress", "blocked" => false, "waitingOn" => nil },
    { "identifier" => "ARC-2", "status" => "in_review", "blocked" => false, "waitingOn" => "user" },
    { "identifier" => "ARC-3", "status" => "todo", "blocked" => false, "waitingOn" => nil },
    { "identifier" => "ARC-4", "status" => "todo", "blocked" => false, "waitingOn" => "user" },
    { "identifier" => "ARC-5", "status" => "backlog", "blocked" => true, "waitingOn" => nil },
    { "identifier" => "ARC-6", "status" => "backlog", "blocked" => false, "waitingOn" => nil },
    { "identifier" => "ARC-7", "status" => "done", "blocked" => false, "waitingOn" => nil },
    { "identifier" => "ARC-8", "status" => "canceled", "blocked" => false, "waitingOn" => nil },
    { "identifier" => "ARC-9", "status" => "in_review", "blocked" => false, "waitingOn" => nil }
  ].freeze

  def test_waiting_tickets_are_parked_whatever_their_status
    triage = ArcFactory::TicketTriage.new(TICKETS)

    assert_equal %w[ARC-2 ARC-4], triage.waiting
    assert_equal %w[ARC-1], triage.in_progress
    assert_equal %w[ARC-9], triage.in_review
    assert_equal %w[ARC-3], triage.todo
    assert_equal %w[ARC-6], triage.backlog
    assert_equal %w[ARC-5], triage.blocked
  end

  def test_actionable_excludes_parked_blocked_backlog_and_closed_tickets
    triage = ArcFactory::TicketTriage.new(TICKETS)

    assert_equal %w[ARC-1 ARC-9 ARC-3], triage.actionable
    assert_predicate triage, :actionable?
  end

  def test_nothing_actionable_when_everything_is_waiting_blocked_or_deferred
    triage = ArcFactory::TicketTriage.new(
      [
        { "identifier" => "ARC-1", "status" => "in_review", "waitingOn" => "user" },
        { "identifier" => "ARC-2", "status" => "todo", "blocked" => true },
        { "identifier" => "ARC-3", "status" => "backlog", "blocked" => false },
        { "identifier" => "ARC-4", "status" => "done" }
      ]
    )

    refute_predicate triage, :actionable?
  end

  def test_missing_waiting_on_is_treated_as_not_waiting
    triage = ArcFactory::TicketTriage.new([{ "identifier" => "ARC-1", "status" => "todo" }])

    assert_equal %w[ARC-1], triage.todo
    assert_empty triage.waiting
  end

  def test_summaries
    triage = ArcFactory::TicketTriage.new(TICKETS)

    assert_equal "2 waiting on you, 1 in progress, 1 in review (not marked as waiting on you), 1 todo, 1 backlog, 1 blocked",
                 triage.summary
    assert_equal "2 for you · 1 active · 1 in review · 1 todo", triage.compact
    assert_equal "active ARC-1; review ARC-9; ready ARC-3; waiting on you ARC-2, ARC-4; blocked ARC-5; backlog ARC-6",
                 triage.queue_summary
    assert_equal "no open tickets", ArcFactory::TicketTriage.new([]).summary
    assert_equal "no open tickets", ArcFactory::TicketTriage.new([]).queue_summary
  end
end

class FactoryStatusTest < Minitest::Test
  class RecordingTitle
    attr_reader :titles, :restored

    def initialize
      @titles = []
      @restored = false
    end

    def set(text)
      @titles << text
    end

    def restore
      @restored = true
    end
  end

  def test_title_tracks_phase_triage_and_next_poll
    title = RecordingTitle.new
    status = ArcFactory::FactoryStatus.new(title: title)
    status.tickets = [{ "identifier" => "ARC-2", "status" => "in_review", "waitingOn" => "user" }]

    status.running
    status.verdict = ArcFactory::Verdict.new("waiting_on_you", "ARC-2")
    status.sleeping(Time.new(2026, 11, 14, 14, 32))
    status.tickets = [{ "identifier" => "ARC-2", "status" => "in_review", "waitingOn" => "user" },
                      { "identifier" => "ARC-3", "status" => "todo" }]
    status.sleeping(Time.new(2026, 11, 14, 14, 40))
    status.failed
    status.finish

    assert_equal [
      "factory · Director running · 1 for you",
      "factory · idle · 1 for you · next 14:32",
      "factory · sleeping · 1 for you · 1 todo · next 14:40",
      "factory · last cycle failed · 1 for you · 1 todo"
    ], title.titles
    assert title.restored
  end

  def test_summary_line_combines_verdict_and_counts
    status = ArcFactory::FactoryStatus.new
    status.tickets = [{ "identifier" => "ARC-3", "status" => "todo" }]
    status.verdict = ArcFactory::Verdict.new("nothing_to_do", "")

    assert_equal "last cycle: nothing to do | Arc: 1 todo", status.summary_line
  end
end

class RexTitleTest < Minitest::Test
  class FakeClient
    attr_reader :renames

    def initialize(blocks: { "director" => "window-1" }, fail_rename: false)
      @blocks = blocks
      @fail_rename = fail_rename
      @renames = []
    end

    def inspect_session
      windows = @blocks.group_by { |_block, window| window }.map do |window, entries|
        { "window_id" => window, "label" => "Original", "layers" => [{ "blocks" => entries.map { |block, _| { "block_id" => block } } }] }
      end
      ArcFactory::RexSessionSnapshot.new("session_id" => "session", "windows" => windows)
    end

    def rename_window(window_id, label)
      raise ArcFactory::RexLayoutError, "boom" if @fail_rename

      @renames << [window_id, label]
    end
  end

  class Log
    attr_reader :messages

    def initialize
      @messages = []
    end

    def factory(message)
      @messages << message
    end
  end

  def test_disabled_without_rex_environment
    title = ArcFactory::RexTitle.build(env: {})

    refute_predicate title, :enabled?
    title.set("anything")
    title.restore
  end

  def test_sets_title_once_per_change_and_restores_original_label
    client = FakeClient.new
    title = ArcFactory::RexTitle.new(client, "director")

    title.set("one")
    title.set("one")
    title.set("two")
    title.restore

    assert_equal [%w[window-1 one], %w[window-1 two], %w[window-1 Original]], client.renames
  end

  def test_rename_failure_disables_title_and_logs_once
    log = Log.new
    title = ArcFactory::RexTitle.new(FakeClient.new(fail_rename: true), "director", log: log)

    title.set("one")
    title.set("two")

    refute_predicate title, :enabled?
    assert_equal ["Rex tab title disabled: boom"], log.messages
  end

  def test_missing_block_disables_title
    log = Log.new
    title = ArcFactory::RexTitle.new(FakeClient.new(blocks: {}), "director", log: log)

    title.set("one")

    refute_predicate title, :enabled?
    assert_match(/block director is not in Rex session/, log.messages.first)
  end
end
