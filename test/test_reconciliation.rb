#!/usr/bin/env ruby
# frozen_string_literal: true

require 'minitest/autorun'
require 'date'
require 'tmpdir'

require_relative '../lib/rvgp'

# Exercises the Ruby reconciler DSL (RVGP::Reconciliation, plus the class-level
# rules in Base::Reconciler) against a real CSV file and asserts the exact
# journal text that #to_ledger produces. No stubs, no doubles.
#
# The rules below mirror the shapes in ~/ledger/app/reconcilers: options() with
# defaults/input_options, nested `to` blocks, `to append:`, String/Date/Regexp/
# Commodity/Array matchers, named captures, comments, tags, `drop`, and a
# `match_<using>` shorthand.

module RVGP
  class Reconciliation
    module Shorthand
      # Same shape as ledger's Ebay/Amazon shorthands: `values` parses the row into
      # extra attributes, the matchers see them, and `to_action` wraps the rule block.
      class Memo < ShorthandBase
        def values
          return unless /\AMEMO #(?<memo>\d+) (?<who>\S+)/.match row(:description)

          @values ||= Regexp.last_match.named_captures.transform_keys(&:to_sym)
        end

        def self.accept_options
          %i[author]
        end

        def to_action(&)
          using = self
          lambda do |_|
            comments ["Memo #{using.values[:memo]}, from #{using.options[:author]}"]
            instance_eval(&) if block_given?
          end
        end
      end

      # `rule_state` survives across the rows of one rule; `posting` registers
      # additional transactions after the rule's own.
      class Counter < ShorthandBase
        def self.accept_options
          %i[label]
        end

        def values
          @values ||= {}
        end

        def to_action(&)
          using = self
          lambda do |_|
            count = using.rule_state[:count] = using.rule_state.fetch(:count, 0) + 1
            instance_eval(&) if block_given?
            posting(description: format('%s #%d', using.options[:label], count),
                    from: from, to: 'Extras:Counter', amount: amount)
          end
        end
      end
    end
  end
end

class TestChecking < RVGP::Base::Reconciler
  options defaults: { date: :posted_on,
                      from: 'Assets:Checking',
                      to: 'Expenses:Unknown' },
          input_options: { headers: true,
                           converters: %i[date numeric],
                           decorator: proc do
                             @amount = RVGP::Journal::Commodity.from_symbol_and_amount('$', @amount)
                           end }

  to 'Household:' do
    to 'Groceries:' do
      match(description: /WHOLE FOODS/, amount: '$ -42.10') do
        comments ['Saturday shop']
        to 'Food'
      end

      # Same description, later date: only reached if the rule above misses.
      match(description: /WHOLE FOODS/, date: '2026-03-08') do
        tag store: 'corner'
        to 'Corner'
      end

      # Sets no `to` of its own, so the enclosing block's prefix is the whole target:
      # the defaults[:to] is not spliced in (see Reconciliation#transfers).
      match(description: /NESTED NO TARGET/) { comments ['inherits enclosing to'] }
    end

    to 'Utilities:' do
      match description: /FPL DIRECT DEBIT/i do
        comments ['Account 1234']
        to 'Electric'
      end
    end

    to append: ':301Hibiscus' do
      match(description: /LOWE'?S/) { to 'Home:Improvement' }
      match(kind: %w[FEE]) { to 'Home:Fees' }
    end

    to 'Mail:' do
      match_memo(description: /MEMO #/, who: 'alice', author: 'Chris') do
        to 'Memo'
      end
    end
  end

  to 'Investments:' do
    match(description: /(?<symbol>[A-Z]+) Sell/) do
      to captures[:description][:symbol]
    end
  end

  tag intention: 'Test' do
    match(description: /DENTIST/) { to 'Personal:Health' }
  end

  # Array filters accept Regexps (and Procs) alongside plain values
  match(kind: ['FEE', /^ARR/]) { to 'Expenses:ArrayRegex' }

  # The regex matches this row, but the sibling `kind` matcher rejects it.
  # Its capture must not be visible to whichever rule does win.
  match(description: /(?<leaker>[A-Z]+) LEAK/, kind: 'WRONG') { to 'Expenses:Leaker' }
  match(kind: 'LEAKCHECK') do
    comments ["leaker=#{captures[:description]&.named_captures&.fetch('leaker', nil)}"]
    to 'Expenses:LeakCheck'
  end

  # A Proc filter is truthy on match; a MatchData it returns becomes the capture
  match(description: ->(d) { /\APROC #(?<ticket>\d+)\z/.match(d.to_s) }) do
    comments ["ticket #{captures[:description][:ticket]}"]
    to 'Expenses:Proc'
  end

  # One array, three kinds of element: a plain value, a Regexp and a lambda
  match(kind: ['MIXED', /^MIX_/, ->(v) { v.to_s == 'LAMBDA' }]) { to 'Expenses:MixedArray' }

  match_counter(description: /COUNT/, label: 'Row') { to 'Expenses:Count' }

  to 'Tagged:' do
    tag property: 'Counted' do
      match_counter(description: /TAGMARK/, label: 'Tagged') { to 'Expenses:TagCount' }
    end
  end

  drop(description: /TRANSFER TO SAVINGS/)
end

# Tests for the Ruby reconciler DSL
class TestReconciliation < Minitest::Test
  HEADER = ";;; Test Checking --- Description -*- mode: ledger; -*-\n; vim: syntax=ledger"

  def test_regexp_and_commodity_amount_match_with_comments
    assert_equal <<~JOURNAL, reconcile('2026-03-07,WHOLE FOODS #123,-42.10,POS')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-03-07 WHOLE FOODS #123
        ; Saturday shop
        Household:Groceries:Food    $ -42.10
        Assets:Checking

    JOURNAL
  end

  def test_first_match_wins_and_date_filter_with_tag
    # Row 1 matches rule 1 by amount; row 2 matches BOTH rules, and rule 1
    # wins; row 3 misses rule 1 on amount and lands on the date rule (tag).
    csv = <<~CSV
      2026-03-07,WHOLE FOODS #123,-42.10,POS
      2026-03-08,WHOLE FOODS #124,-42.10,POS
      2026-03-08,WHOLE FOODS #125,-11.00,POS
    CSV

    assert_equal <<~JOURNAL, reconcile(csv)
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-03-07 WHOLE FOODS #123
        ; Saturday shop
        Household:Groceries:Food    $ -42.10
        Assets:Checking

      2026-03-08 WHOLE FOODS #124
        ; Saturday shop
        Household:Groceries:Food    $ -42.10
        Assets:Checking

      2026-03-08 WHOLE FOODS #125
        Household:Groceries:Corner    $ -11.00
        ; store: corner
        Assets:Checking

    JOURNAL
  end

  def test_string_and_regexp_filters
    assert_equal <<~JOURNAL, reconcile('2026-04-01,FPL DIRECT DEBIT 800-531-5000,-193.36,DEBIT_CARD')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-01 FPL DIRECT DEBIT 800-531-5000
        ; Account 1234
        Household:Utilities:Electric    $ -193.36
        Assets:Checking

    JOURNAL
  end

  def test_nested_to_append_and_array_filter
    csv = <<~CSV
      2026-04-02,LOWE'S #0421,-58.13,DEBIT_CARD
      2026-04-03,MONTHLY SERVICE FEE,-12.00,FEE
    CSV

    assert_equal <<~JOURNAL, reconcile(csv)
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-02 LOWE'S #0421
        Household:Home:Improvement:301Hibiscus    $ -58.13
        Assets:Checking

      2026-04-03 MONTHLY SERVICE FEE
        Household:Home:Fees:301Hibiscus    $ -12.00
        Assets:Checking

    JOURNAL
  end

  def test_row_attribute_resolves_defaults_before_reading_the_row
    row = RVGP::Utilities::CsvObject.new({ 'posted_on' => '2026-03-07', 'description' => 'X',
                                           'to' => 'Somewhere' })
    defaults = { date: :posted_on, description: :description, to: 'Assets:Checking' }

    # A Symbol default names the column to read, instead of the attribute itself
    assert_equal '2026-03-07', RVGP::Reconciliation.row_attribute(row, :date, defaults)
    # No redirecting default: the attribute names its own column
    assert_equal 'X', RVGP::Reconciliation.row_attribute(row, :description, defaults)
    # A literal String default lives on the rule, not on the row — even if the row
    # happens to have a column by that name
    assert_nil RVGP::Reconciliation.row_attribute(row, :to, defaults)
    # A column the row does not define
    assert_nil RVGP::Reconciliation.row_attribute(row, :missing, defaults)
  end

  def test_nested_to_block_without_a_rule_target_keeps_the_bare_prefix
    assert_equal <<~JOURNAL, reconcile('2026-04-10,NESTED NO TARGET,-4.00,POS')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-10 NESTED NO TARGET
        ; inherits enclosing to
        Household:Groceries:    $ -4.00
        Assets:Checking

    JOURNAL
  end

  def test_named_capture_reaches_the_to_setter
    assert_equal <<~JOURNAL, reconcile('2026-04-05,VTIAX Sell,-1000.00,TRADE')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-05 VTIAX Sell
        Investments:VTIAX    $ -1000.00
        Assets:Checking

    JOURNAL
  end

  def test_match_using_shorthand_parses_row_and_runs_its_action
    assert_equal <<~JOURNAL, reconcile('2026-04-06,MEMO #42 alice,-0.01,NOP')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-06 MEMO #42 alice
        ; Memo 42, from Chris
        Household:Mail:Memo    $ -0.01
        Assets:Checking

    JOURNAL
  end

  def test_shorthand_state_carries_across_rows_and_resets_between_builds
    csv = "2026-04-15,COUNT ONE,-5.00,NOP\n2026-04-15,COUNT TWO,-6.00,NOP\n"

    expected = <<~JOURNAL
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-15 COUNT ONE
        Expenses:Count    $ -5.00
        Assets:Checking

      2026-04-15 Row #1
        Extras:Counter    $ -5.00
        Assets:Checking

      2026-04-15 COUNT TWO
        Expenses:Count    $ -6.00
        Assets:Checking

      2026-04-15 Row #2
        Extras:Counter    $ -6.00
        Assets:Checking

    JOURNAL

    assert_equal expected, reconcile(csv)
    # A second build starts the counter over, not at #3
    assert_equal expected, reconcile(csv)
  end

  def test_class_level_tag_block_applies_to_its_rules
    assert_equal <<~JOURNAL, reconcile('2026-04-07,DENTIST OFFICE,-250.00,CHECK')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-07 DENTIST OFFICE
        Personal:Health    $ -250.00
        ; intention: Test
        Assets:Checking

    JOURNAL
  end

  # Extra postings registered by a shorthand (via #posting) inherit the rule's
  # enclosing `to` and `tag` blocks, like the rule's own posting does.
  def test_extra_postings_inherit_enclosing_to_and_tag_blocks
    assert_equal <<~JOURNAL, reconcile('2026-04-16,TAGMARK ROW,-8.00,NOP')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-16 TAGMARK ROW
        Tagged:Expenses:TagCount    $ -8.00
        ; property: Counted
        Assets:Checking

      2026-04-16 Tagged #1
        Tagged:Extras:Counter    $ -8.00
        ; property: Counted
        Assets:Checking

    JOURNAL
  end

  def test_drop_rule_removes_the_posting
    assert_equal "#{HEADER}\n\n", reconcile('2026-04-08,TRANSFER TO SAVINGS -0.01,POS')
  end

  def test_unmatched_row_falls_back_to_defaults
    assert_equal <<~JOURNAL, reconcile('2026-04-09,MYSTERY MERCHANT,-3.33,OTHER')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-09 MYSTERY MERCHANT
        Expenses:Unknown    $ -3.33
        Assets:Checking

    JOURNAL
  end

  def test_array_filter_accepts_regexps
    assert_equal <<~JOURNAL, reconcile('2026-04-11,ARRAY ROW,-7.77,ARR2026')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-11 ARRAY ROW
        Expenses:ArrayRegex    $ -7.77
        Assets:Checking

    JOURNAL
  end

  def test_proc_filter_matches_and_records_a_returned_match_data
    assert_equal <<~JOURNAL, reconcile('2026-04-12,PROC #99,-2.22,POS')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-12 PROC #99
        ; ticket 99
        Expenses:Proc    $ -2.22
        Assets:Checking

    JOURNAL
  end

  def test_captures_from_a_rejected_rule_do_not_leak_into_the_winner
    assert_equal <<~JOURNAL, reconcile('2026-04-13,SOMETHING LEAK,-5.55,LEAKCHECK')
      ;;; Test Checking --- Description -*- mode: ledger; -*-
      ; vim: syntax=ledger

      2026-04-13 SOMETHING LEAK
        ; leaker=
        Expenses:LeakCheck    $ -5.55
        Assets:Checking

    JOURNAL
  end

  # An array filter can mix all three element kinds, each matching on its own
  def test_array_filter_mixes_strings_regexps_and_lambdas
    %w[MIXED MIX_1 LAMBDA].each do |kind|
      journal = reconcile("2026-04-14,MIXED ROW,-1.01,#{kind}")
      assert_includes journal, 'Expenses:MixedArray    $ -1.01', "kind #{kind} should match"
    end
    assert_includes reconcile('2026-04-14,MIXED ROW,-1.01,OTHER'), 'Expenses:Unknown'
  end

  # --- filter_matches? directly: the single place a filter is evaluated ---

  def test_filter_matches_string_compares_as_text
    assert_equal true, filter_matches('FEE', 'FEE').first
    assert_equal false, filter_matches('FEE', 'FEES').first
    # a missing column is nil, which compares as "" and equals no string
    assert_equal false, filter_matches('FEE', nil).first
  end

  def test_filter_matches_regexp_records_its_match_for_captures
    matched, captures = filter_matches(/(?<vendor>FPL) DIRECT/, 'FPL DIRECT DEBIT')
    assert_equal true, matched
    assert_equal 'FPL', captures[:description][:vendor]

    matched, captures = filter_matches(/NOPE/, 'FPL DIRECT DEBIT')
    refute matched
    assert_empty captures
  end

  def test_filter_matches_array_of_strings_is_any
    filter = %w[FEE INTEREST]
    assert_equal true, filter_matches(filter, 'FEE').first
    assert_equal true, filter_matches(filter, 'INTEREST').first
    assert_equal false, filter_matches(filter, 'OTHER').first
  end

  def test_filter_matches_array_mixing_string_regexp_and_lambda
    filter = ['EXACT', /^FPL/, ->(v) { v.to_s.start_with?('AT&T') }]

    assert_equal true, filter_matches(filter, 'EXACT').first
    assert_equal true, filter_matches(filter, 'FPL DIRECT DEBIT').first
    assert_equal true, filter_matches(filter, 'AT&T WIRELESS').first
    assert_equal false, filter_matches(filter, 'SOMETHING ELSE').first
  end

  def test_filter_matches_array_records_a_regexp_capture
    matched, captures = filter_matches(['EXACT', /(?<vendor>[A-Z]+) BILL/], 'FPL BILL')
    assert_equal true, matched
    assert_equal 'FPL', captures[:description][:vendor]
  end

  def test_filter_matches_proc_and_lambda_use_ruby_truthiness
    assert_equal true, filter_matches(->(v) { v == 'YES' }, 'YES').first
    assert_equal false, filter_matches(->(v) { v == 'YES' }, 'NO').first

    # Only nil and false are non-matches; 0 is truthy in Ruby
    assert_equal true, filter_matches(proc { |_v| 0 }, 'anything').first
    assert_equal false, filter_matches(proc {}, 'anything').first
  end

  def test_filter_matches_proc_returning_match_data_records_a_capture
    matched, captures = filter_matches(proc { |v| /(?<ticket>\d+)/.match(v) }, 'PROC #42')
    assert_equal true, matched
    assert_equal '42', captures[:description][:ticket]
  end

  def test_filter_matches_raises_on_an_unimplemented_filter
    error = assert_raises(RuntimeError) { filter_matches(42, 42) }
    assert_equal 'Unimplemented filter on description: 42', error.message
  end

  private

  # Calls Base::Reconciler.filter_matches? the way `against` does, returning
  # [matched?, captures] so a test can read either.
  def filter_matches(filter, value)
    captures = {}
    matched = TestChecking.send(:filter_matches?, filter, value, :description, captures)
    [matched, captures]
  end

  def reconcile(csv_body)
    Dir.mktmpdir do |dir|
      input = File.join(dir, 'feed.csv')
      File.write(input, "posted_on,description,amount,kind\n#{csv_body}")

      # Construct it the way ReconcilerHelpers#all does: input_options and
      # friends come from the class's own options() call.
      TestChecking.new(file: 'test/test_reconciliation.rb',
                       input_file: input,
                       output_file: File.join(dir, 'out.journal'),
                       label: 'Test Checking',
                       **TestChecking.options.except(:input_files)).to_ledger
    end
  end
end
