# lib/reconciliation.rb

module RVGP
  class Reconciliation
    attr_reader :row, :defaults, :captures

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

    def initialize(row, defaults, captures: nil, action: nil, state_stack: nil)
      @row = row
      @defaults = defaults
      @captures = captures || {}
      @state_stack = state_stack || {}

      instance_eval(&action) if action
    end

    %i[amount comments date description from to tags].each do |attr|
      define_method(attr) { |*args| setter_getter attr, args }
    end

    def tag(**tags)
      return @tags if tags.empty?

      if @tags
        @tags.merge!(tags)
      else
        @tags = tags
      end
    end

    alias tags tag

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

    def to_posting
      RVGP::Journal::Posting.new(date, description, comments:, transfers: transfers + [[from]])
    end

    private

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

    class ShorthandBase
      attr_reader :options, :defaults, :values

      def initialize(row, defaults:, **options)
        @row = row
        @defaults = defaults
        @options = options
        @values = nil
      end

      def matches?
        !values.nil?
      end

      def row(attr)
        Reconciliation.row_attribute(@row, attr, @defaults)
      end
    end
  end
end
