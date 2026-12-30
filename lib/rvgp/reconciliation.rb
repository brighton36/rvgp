# lib/reconciliation.rb

module RVGP
  # The per-row half of the Ruby reconciler DSL. One instance is built for each CSV
  # row that a rule matches (see {RVGP::Base::Reconciler.against}), and it expands
  # that row into one or more journal postings (see {#to_posting}).
  #
  # A rule's block is evaluated in the instance's context, so the calls in the block
  # are the setters defined below (`to`, `from`, `amount`, `comments`, `tag`, ...).
  # Reading an attribute the block never set falls back to the reconciler's
  # `defaults`, and then to the row's own column of that name (see {#setter_getter}).
  #
  # @example A rule block, evaluated inside a Reconciliation
  #   match(description: /WHOLE FOODS/) do
  #     comments ['Saturday shop']
  #     to 'Household:Groceries:Food'
  #   end
  class Reconciliation
    # The CSV row being reconciled, usually a RVGP::Utilities::CsvObject.
    # @return [#respond_to?, #send] the row.
    attr_reader :row

    # The reconciler's defaults, as stored by RVGP::Base::Reconciler.options. A Symbol
    # value names the row column to read for that attribute; any other value is a
    # literal that is used as-is.
    # @return [Hash] the default value for each attribute.
    attr_reader :defaults

    # The named captures recorded by the rule's Regexp and Proc filters when it
    # matched, keyed by attribute (e.g. `captures[:description][:symbol]`).
    # @return [Hash{Symbol => MatchData}] the filter captures for this rule.
    attr_reader :captures

    # Reads a reconciler attribute from a CSV row, resolving the reconciler's defaults
    # first. A Symbol default names the column to read instead of the attribute
    # (e.g. `date: :posted_on`); any other default is a literal value that lives on the
    # rule (e.g. `to: 'Assets:Checking'`), not on the row, so there is nothing to read.
    # Returns nil when the row does not define the column.
    # @param row [#respond_to?, #send] the row to read from (usually a CsvObject)
    # @param attr [Symbol] the attribute being matched (e.g. :date)
    # @param defaults [Hash] a reconciler's defaults, as set by Reconciler.options
    # @return [Object, nil] the column's value on the row
    def self.row_attribute(row, attr, defaults = {})
      column = defaults[attr] || attr
      return unless column.is_a?(Symbol)

      row.send(column) if row.respond_to? column
    end

    # Builds the reconciliation for one matched row, and evaluates the rule's block
    # (if any) against it.
    # @param row [#respond_to?, #send] the CSV row being reconciled
    # @param defaults [Hash] the reconciler's defaults (see {.row_attribute})
    # @param captures [Hash{Symbol => MatchData}, nil] the rule's regexp captures
    # @param action [Proc, nil] the rule's block, evaluated with instance_eval
    # @param state_stack [Hash, nil] the prefix, suffix and tags of the enclosing
    #   `to`/`tag` blocks the rule was defined in (see {#transfers})
    def initialize(row, defaults, captures: nil, action: nil, state_stack: nil)
      @row = row
      @defaults = defaults
      @captures = captures || {}
      @state_stack = state_stack || {}
      @postings = []

      instance_eval(&action) if action
    end

    # The posting attributes, exposed as rule-block methods. Each is a getter when
    # called without arguments, a setter when called with a value, and accepts an
    # `append:` hash to concatenate onto the stored value. A value that was never set
    # is resolved from {#defaults} and then the row (see {#setter_getter}).
    #
    # @!method amount(value = nil, append: nil)
    #   @return [RVGP::Journal::Commodity, nil] the transaction amount.
    # @!method comments(value = nil, append: nil)
    #   @return [Array<String>, nil] the posting's comment lines.
    # @!method date(value = nil, append: nil)
    #   @return [Date, String, nil] the transaction date.
    # @!method description(value = nil, append: nil)
    #   @return [String, nil] the transaction description.
    # @!method from(value = nil, append: nil)
    #   @return [String, nil] the account the posting transfers from.
    # @!method to(value = nil, append: nil)
    #   @return [String, nil] the account the posting transfers to.
    # @!method tags(value = nil, append: nil)
    #   @return [Hash{Symbol => String}, nil] the posting's tags (see {#tag}).
    %i[amount comments date description from to tags].each do |attr|
      define_method(attr) { |*args| setter_getter attr, args }
    end

    # Tags this posting, or reads the tags set on it so far.
    # @param tags [Hash{Symbol => String}] the tags to merge in; with no arguments,
    #   the stored tags (or nil) are returned instead
    # @return [Hash{Symbol => String}, nil] the posting's tags
    def tag(**tags)
      return @tags if tags.empty?

      if @tags
        @tags.merge!(tags)
      else
        @tags = tags
      end
    end

    alias tags tag

    # This posting's targets, as `[account, options]` pairs for
    # RVGP::Journal::Posting ({#to_posting} appends the {#from} account). The
    # account is the resolved {#to}, wrapped in the prefixes and suffixes of any
    # enclosing `to` blocks; `options` carries the {#amount} as its `:commodity`, and
    # the tags of enclosing `tag` blocks merged with this reconciliation's {#tag}.
    #
    # Inside an enclosing `to` block the account is built from the raw value the rule
    # block set, not from the resolved {#to}, so that the default target is not
    # spliced between the enclosing prefix and suffix.
    #
    # @param args [Array] when given, the value to store as this posting's transfers,
    #   instead of calculating them from the attributes
    # @return [Array] the target accounts and their options, or the stored transfers
    def transfers(*args)
      setter_getter(:transfers, args) || begin
        to_states = @state_stack[:to] || []

        # With no enclosing `to` blocks, the target is whatever `to` resolved (including its
        # default). Inside them, the stack supplies the prefix/suffix around the rule's own
        # target, which is the raw @to — not `to`, which would splice the default in.
        full_to = [to_states.map { |state| state[:prepend] },
                   to_states.empty? ? to : @to,
                   to_states.map { |state| state[:append] }].flatten.compact.join
        options = { commodity: amount }

        full_tags = @state_stack[:tags]&.reduce(:+) || {}
        full_tags.merge!(tag) if tag

        unless full_tags.empty?
          options[:tags] = full_tags.map { |pair| RVGP::Journal::Posting::Tag.new(*pair).to_s }
        end

        [[full_to, options]]
      end
    end

    # This reconciliation's postings: its own, followed by those of every
    # reconciliation added with {#posting}.
    # @return [Array<RVGP::Journal::Posting>]
    def to_posting
      own = RVGP::Journal::Posting.new(date, description, comments:, transfers: transfers + [[from]])
      [own, *@postings.flat_map(&:to_posting)]
    end

    # Adds another posting to this reconciliation's {#to_posting} list, for a shorthand
    # that expands one row into several transactions. The attributes go through the
    # same setters the rule block uses, and the new reconciliation shares this one's
    # row, defaults, {#captures} and enclosing `to`/`tag` blocks, so defaults, flow
    # tags (ReconcilerFlowTags wraps {#transfers}) and rendering match an ordinary
    # posting.
    # @param attrs [Hash] posting attributes, e.g. +description:+, +from:+, +to:+, +amount:+
    # @yield optional block, evaluated in the new reconciliation's context
    # @return [RVGP::Reconciliation] the new reconciliation
    def posting(**attrs, &block)
      reconciliation = RVGP::Reconciliation.new(
        @row, @defaults, captures: @captures, state_stack: @state_stack,
        action: proc do
          attrs.each { |attr, value| send(attr, value) }
          instance_eval(&block) if block
        end
      )
      @postings << reconciliation
      reconciliation
    end

    private

    # Reads or writes one posting attribute. With arguments, stores the first as the
    # value (and concatenates an `append:` option onto it, when given); with none,
    # returns the stored value, else `defaults[attr]` (dereferencing a Symbol default
    # through the row), else the row's own column of that name, else nil.
    # @param attr [Symbol] the attribute name, e.g. :amount
    # @param args [Array] the arguments from the attribute's method call
    # @return [Object, nil] the resolved attribute value
    def setter_getter(attr, args)
      if !args.empty?
        opts = args.pop if args.last.is_a? Hash

        instance_variable_set("@#{attr}", args.first) unless args.empty?

        if opts&.key? :append
          instance_variable_set("@#{attr}",
                                [instance_variable_get("@#{attr}"), opts[:append]].reduce(:+))
        end
      elsif instance_variable_defined?("@#{attr}")
        instance_variable_get("@#{attr}")
      elsif defaults.key? attr
        defaults[attr].is_a?(Symbol) ? @row.send(defaults[attr]) : defaults[attr]
      elsif row.respond_to? attr
        row.send(attr)
      end
    end

    # Base class for the Ruby-DSL shorthands. A shorthand is selected by the rule's
    # matcher name — `match_<name>(...)` resolves to
    # `RVGP::Reconciliation::Shorthand::<Name>`, a subclass of this class — and
    # RVGP::Base::Reconciler.against builds one instance per row, before the rule's
    # matchers run, so the shorthand can parse the row and take part in the match.
    #
    # A subclass implements three hooks:
    # - {#values} - parses the row into the attributes the rule can match on, as a
    #   Hash of Symbols (usually named captures). A nil result rejects the row:
    #   {#matches?} is then false and the rule does not fire. Keys returned here take
    #   precedence over the row's own columns when the rule's matchers are evaluated.
    # - {.accept_options} - the matcher keywords that are consumed as the shorthand's
    #   {#options} instead of being matched against the row, e.g. `author:` in
    #   `match_memo(description: /x/, author: 'Chris')`.
    # - `to_action` - optionally, returns a Proc that is evaluated in place of the
    #   rule's block (it receives that block, to call when it wants to). Without it,
    #   the rule's block runs unchanged.
    #
    # Anything that must survive from one matched row to the next, such as an
    # installment counter, belongs in {#rule_state}: the shorthand instance itself is
    # rebuilt for every row.
    #
    # @example Shorthand class behind `match_memo`
    #   module RVGP::Reconciliation::Shorthand
    #     class Memo < RVGP::Reconciliation::ShorthandBase
    #       def values
    #         return unless /MEMO #(?<memo>\d+)/.match row(:description)
    #
    #         @values ||= Regexp.last_match.named_captures.transform_keys(&:to_sym)
    #       end
    #
    #       def self.accept_options
    #         %i[author]
    #       end
    #
    #       def to_action(&)
    #         using = self
    #         lambda do |_|
    #           comments ["Memo #{using.values[:memo]}, from #{using.options[:author]}"]
    #           instance_eval(&) if block_given?
    #         end
    #       end
    #     end
    #   end
    class ShorthandBase
      # The shorthand's own options: the matcher keywords named by {.accept_options},
      # as passed to the `match_<name>` call. Row matchers do not appear here.
      # @return [Hash] the shorthand's options.
      attr_reader :options

      # The reconciler's defaults, as used by {#row}.
      # @return [Hash] the reconciler's defaults.
      attr_reader :defaults

      # The attributes parsed from the row, or nil when the shorthand rejects the
      # row. Subclasses normally define their own {#values} that memoises into this
      # one.
      # @return [Hash{Symbol => Object}, nil] the parsed attributes.
      attr_reader :values

      # Per-rule scratch space: one hash per rule (not per row), shared by every row
      # the rule matches during a build, and cleared by
      # RVGP::Base::Reconciler#postings when a new build starts.
      # @return [Hash] scratch space that survives across the rule's rows.
      attr_reader :rule_state

      # @param row [#respond_to?, #send] the CSV row being parsed
      # @param defaults [Hash] the reconciler's defaults
      # @param rule_state [Hash, nil] per-rule scratch space, shared by every row this
      #   shorthand is asked to parse (a shorthand instance is built per row, so
      #   anything that must survive across rows, such as an installment counter,
      #   belongs here)
      # @param options [Hash] the values of the {.accept_options} keywords passed to
      #   `match_<name>`
      def initialize(row, defaults:, rule_state: nil, **options)
        @row = row
        @defaults = defaults
        @options = options
        @rule_state = rule_state || {}
        @values = nil
      end

      # @return [Boolean] true when {#values} returned a result (the shorthand
      #   accepts the row)
      def matches?
        !values.nil?
      end

      # Reads a default-resolved attribute from the row, the same way the rule's
      # matchers do. A Symbol default names the column to read; a literal default does
      # not live on the row, so nil is returned. See {Reconciliation.row_attribute}.
      # @param attr [Symbol] the attribute to read, e.g. :description
      # @return [Object, nil] the column's value on the row
      def row(attr)
        Reconciliation.row_attribute(@row, attr, @defaults)
      end
    end
  end
end
