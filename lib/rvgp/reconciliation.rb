# lib/reconciliation.rb

module RVGP
  class Reconciliation
    attr_reader :row, :defaults, :captures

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
        to_prepend = @state_stack[:to]&.map { |state| state[:prepend] }
        to_append = @state_stack[:to]&.map { |state| state[:append] }

        # TODO: I think we can refactor this a little better into a single compact
        full_to = if (to_prepend.nil? || to_prepend.empty?) &&
                    (to_append.nil? || to_append.empty?)
                    to
                  else
                    [to_prepend, @to, to_append].flatten.compact.join
                  end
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

      # TODO Dry this up with ReconcilerHelpers#row
      def row(attr)
        @defaults.key?(attr) ? @row.send(@defaults[attr]) : @row.send(attr)
      end
    end
  end
end
