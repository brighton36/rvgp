# frozen_string_literal: true

# NOTE: This is the new implementation
require_relative '../reconciliation'
require_relative '../utilities'

module RVGP
  module Base
    # @attr_reader [String] label The contents of the yaml :label parameter (see above)
    # @attr_reader [String] file The full path to the reconciler yaml file this class was parsed from
    # @attr_reader [String] input_file The contents of the yaml :input parameter (see above)
    # @attr_reader [String] output_file The contents of the yaml :output parameter (see above)
    # @attr_reader [String] taskname The taskname to use by rake, for this reconciler. Defaults to
    # @attr_reader [Hash] input_options These are (usually shared) formatting directives to use in the
    # transformation of the input file, into the intermediate format used to construct a posting
    # @attr_reader [Hash<String, String>] balances A hash of dates (in 'YYYY-MM-DD') to commodities (as string)
    # corresponding to the balance that are expected on those dates. See
    # {RVGP::Validations::BalanceValidation} for details on this feature.
    # @attr_reader [Array<String>] disable_checks The JournalValidations that are disabled on this reconciler (see
    # above)
    class Reconciler
      include RVGP::Utilities

      REQUIRED_ATTRS = %i[taskname label file output_file input_file]
      attr_reader(*REQUIRED_ATTRS, :disable_checks, :input_options, :balances)

      # @!visibility private
      HEADER = ";;; %s --- Description -*- mode: ledger; -*-\n; vim: syntax=ledger"

      # Create a Reconciler
      def initialize(file:, label: nil, disable_checks: nil, dependencies: nil, taskname: nil,
                     input_file: nil, input_options: nil, output_file: nil, balances: nil)
        @file = file
        @disable_checks = disable_checks || []
        @dependencies = dependencies || []
        @input_options = input_options

        @taskname = if taskname
                      taskname
                    elsif input_file
                      File.basename(input_file, File.extname(input_file))
                    else
                      File.basename(file, File.extname(file)).tr('^a-z0-9', '-')
                    end

        @label = label || @taskname
        @input_file ||= input_file || RVGP.app.config.project_path(format('feeds/%s.csv', @taskname))
        @output_file ||= output_file || RVGP.app.config.build_path(format('journals/%s.journal', @taskname))
        missing_attrs = REQUIRED_ATTRS.select { |attr| send(attr).nil? }

        unless missing_attrs.empty?
          raise StandardError, format('Missing required attributes %s', missing_attrs.join(', '))
        end

        @balances = balances
      end

      # @!visibility private
      # This is kinda weird I guess, but, we use it to identify whether the
      # provided str matches one of the unique fields that identifying this object
      # this is mostly (only?) used by the command objects, to resolve parameters
      def matches_argument?(str)
        str_as_file = File.expand_path str

        taskname == str || label == str || file == str_as_file || input_file == str_as_file ||
          output_file == str_as_file
      end

      # Returns the file paths that were referenced by this reconciler in one form or another.
      # Useful for determining build freshness.
      # @return [Array<String>] dependent files, in this reconciler.
      def dependencies
        [file, input_file] + @dependencies
      end

      # @!visibility private
      def uptodate?
        FileUtils.uptodate? output_file, dependencies
      end

      # @!visibility private
      # This file is used to mtime the last success
      def validated_touch_file_path
        format('%s.valid', output_file)
      end

      # @!visibility private
      def mark_validated!
        FileUtils.touch validated_touch_file_path
      end

      # @!visibility private
      def validated?
        FileUtils.uptodate? validated_touch_file_path, [output_file]
      end

      # @!visibility private
      def transform_commodity(from)
        # NOTE: We could be dealing with a ComplexCommodity, hence the check
        # for a .code
        if from.respond_to?(:code) && @transform_commodities.key?(from.code.to_sym)
          # NOTE: Maybe we need to Create a new Journal::Commodity, so that the
          # alphacode reloads?
          from.code = @transform_commodities[from.code.to_sym]
        end

        from
      end

      def postings
        # Shorthand rule_state is attached to the class's rule list; clear it so every
        # build starts from the same place.
        self.class.reconciliations&.each { |reconciliation| reconciliation.delete :rule_state }

        RVGP::Utilities::CsvObject.from_file(input_file, **input_options)
                                  .map { |row| to_posting(row) }.compact.flatten
      end

      # Not sure if this one belongs in the rvgp base class...
      def to_posting(row)
        reconciler = self.class.against(row) || {}
        RVGP::Reconciliation.new(row, self.class.defaults, **reconciler).to_posting unless reconciler[:drop]
      end

      # Builds the contents of this reconcilere's output file, and returns it. This is the finished
      # product of this class
      # @return [String] a PTA journal, composed of the input_file's transactions, after all rules are applied.
      def to_ledger
        [HEADER % label, postings.map(&:to_ledger), ''].flatten.join("\n\n")
      end

      # Writes the contents of #to_ledger, to the :output_file 
      # @return [void]
      def to_ledger!
        File.write output_file, to_ledger
        RVGP::CachedPta.invalidate! output_file
      end

      class << self
        include RVGP::Utilities

        MATCH_USING_NAME = /^(?<type>match|drop)(?:_(?<using>.+)|)$/

        attr_accessor :reconciliations, :defaults

        # Instantiates this reconciler once per input file matched by the
        # :input_files option, as provided to {#options}. Subclasses that
        # produce a single reconciler from one file (such as
        # {RVGP::Reconcilers::YamlReconciler}) override this.
        # @param [Hash] kwargs Additional arguments for {#initialize} (e.g. file:)
        # @return [Array<RVGP::Base::Reconciler>] The instantiated reconcilers.
        def all(**)
          glob = options[:input_files] || '*.csv'
          base = RVGP.app.config.project_path('feeds')
          Dir.glob("**/#{glob}", base:).map do |filename|
            new input_file: [base, filename].join('/'), **options.except(:input_files), **
          end
        end

        # Returns an array of all of the reconcilers found in the specified path.
        # @param [String] directory_path The path containing your yml reconciler files
        # @return [Array<RVGP::Base::Reconciler]
        #   An array of parsed reconcilers.
        def all_in(directory_path)
          # NOTE: I'm not crazy about this method. Probably we should have
          # implemented a single Reconciler class, with CSV/Journal drivers.
          # Nonetheless, this code works for now. Maybe if we add another
          # driver, we can renovate it, and add some kind of registry for drivers.

          base = format('%s/app/reconcilers', directory_path)
          Dir.glob(['*.yml', '*.rb'], base:).map do |filename|
            fullpath = [base, filename].join('/')

            # We could probably make this a registry, though, I'd like to support
            # web addresses eventually. So, probably this design pattern would
            # have to just be reconsidered entirely around that time.
            klass = if File.extname(filename).downcase == '.yml'
              RVGP::Reconcilers::YamlReconciler
            else # .rb
              require fullpath
              begin
                klass_name = string_to_classname(File.basename(filename, '.rb'))
                const_get klass_name
              rescue NameError
                raise StandardError, "Missing #{klass_name} class in #{fullpath}"
              end
            end

            klass.all(file: fullpath)
          end.flatten
        end

        def map_feeds(glob = '*.csv', &block)
          base = RVGP.app.config.project_path('feeds')
          Dir.glob("**/#{glob}", base:).map { |f| block.call([base, f].join('/')) }
        end

        # @!visibility private
        def string_to_classname(str)
          str.split(/[^a-zA-Z0-9]/).map(&:capitalize).join.to_sym
        end

        def options(**opts)
          unless opts.empty?
            @defaults = {
              amount: :amount,
              description: :description,
              date: :date,
              to: 'To:Unknown',
              from: 'From:Unknown'
            }.merge opts.delete(:defaults) || {}

            @options = opts
          end
          @options
        end

        def against(row)
          return unless @reconciliations

          @reconciliations.lazy.map do |reconciliation|
            # Rule-local, so a rule that matches one regex and then fails another
            # of its matchers leaves no captures behind for the rule that wins.
            captures = {}

            using_module = nil
            if reconciliation.key? :using
              using_module = reconciliation[:using].new(row,
                                                        defaults: @defaults,
                                                        rule_state: (reconciliation[:rule_state] ||= {}),
                                                        **reconciliation[:using_options])
              # Kinda goofy, but it works
              using_module = nil unless using_module.matches?
            end

            is_matching = reconciliation[:matchers].all? do |attr, filter|
              value = if using_module&.values&.key?(attr)
                        using_module.values[attr]
                      else
                        RVGP::Reconciliation.row_attribute(row, attr, @defaults)
                      end

              filter_matches?(filter, value, attr, captures)
            end

            next unless is_matching

            ready = reconciliation.merge(captures:)
            ready[:action] = using_module.to_action(&reconciliation[:action]) if using_module.respond_to?(:to_action)
            %i[using using_options rule_state matchers].each { |attr| ready.delete attr }
            ready
          end.find(&:itself)
        end

        private

        # Evaluates one rule filter against a row value, returning true or false.
        # Regexp and Proc filters record their match under the attribute, for
        # `captures` in the rule block. Arrays match when any element does, so
        # they can mix plain values, Regexps and Procs.
        def filter_matches?(filter, value, attr, captures)
          case filter
          when String, Date, RVGP::Journal::Commodity
            filter.to_s == value.to_s
          when Regexp
            if (match = filter.match(value.to_s))
              captures[attr] = match
              true
            else
              false
            end
          when Array
            filter.any? { |element| filter_matches?(element, value, attr, captures) }
          when Proc
            result = filter.call(value)
            captures[attr] = result if result.is_a? MatchData
            result ? true : false
          else
            raise "Unimplemented filter on #{attr}: #{filter.inspect}"
          end
        end

        def to(prepend = nil, append: nil, &)
          @state_stack ||= {}
          @state_stack[:to] ||= []
          @state_stack[:to].push({ prepend:, append: }.compact)
          instance_eval(&)
          @state_stack[:to].pop
        end

        def tag(**tags, &)
          @state_stack ||= {}
          @state_stack[:tags] ||= []
          @state_stack[:tags].push(tags)
          instance_eval(&)
          @state_stack[:tags].pop
        end

        alias tags tag

        def method_missing(sym, *, **opts, &block)
          return super unless MATCH_USING_NAME.match sym

          using_name = Regexp.last_match.named_captures['using']
          type = Regexp.last_match.named_captures['type']

          # NOTE: This Marshal is very inefficient...
          state_stack = @state_stack&.reject { |_, v| v.empty? }
          reconciliation = { matchers: opts }
          if type == 'match'
            reconciliation.merge!({ action: block,
                                    state_stack: state_stack&.empty? ? nil : Marshal.load(Marshal.dump(state_stack)) })

            if using_name
              using = const_get(['RVGP::Reconciliation::Shorthand::', camel_case(using_name)].join)
              reconciliation[:using_options] = if using.respond_to? :accept_options
                                                using.accept_options.to_h do |name|
                                                  [name, reconciliation[:matchers].delete(name)]
                                                end.compact
                                              end
              reconciliation[:using] = using
            end
          elsif type == 'drop'
            reconciliation[:drop] = true
          end

          @reconciliations ||= []
          @reconciliations.push(reconciliation)
        end

        def respond_to_missing?(sym, include_priv)
          MATCH_USING_NAME.match(sym) ? true : super
        end
      end
    end
  end
end
