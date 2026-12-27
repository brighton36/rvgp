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

  private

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
