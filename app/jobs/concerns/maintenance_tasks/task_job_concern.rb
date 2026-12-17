# frozen_string_literal: true

require "json"

module MaintenanceTasks
  # Concern that holds the behaviour of the job that runs the tasks. It is
  # included in {TaskJob} and if MaintenanceTasks.job is overridden, it must be
  # included in the job.
  module TaskJobConcern
    extend ActiveSupport::Concern
    include JobIteration::Iteration

    included do
      before_perform(:before_perform)

      on_start(:on_start)
      on_shutdown(:on_shutdown)
      on_complete(:on_complete)

      after_perform(:after_perform)

      rescue_from StandardError, with: :on_error
    end

    class_methods do
      # Overrides ActiveJob::Exceptions.retry_on to declare it unsupported.
      # The use of rescue_from prevents retry_on from being usable.
      def retry_on(*, **)
        raise NotImplementedError, "retry_on is not supported"
      end
    end

    if ActiveJob.gem_version < Gem::Version.new("8.1")
      # Active Job 7.2 and 8.0 retry by enqueuing a duplicate, so
      # +successfully_enqueued?+ is set on the copy rather than this job.
      # Enqueue self instead, keeping the +enqueue_retry+ instrumentation.
      def retry_job(options = {})
        return if defined?(@retried) && @retried

        result = instrument(:enqueue_retry, options.slice(:error, :wait)) do
          enqueue(options)
        end
        @retried = true
        result
      end
    end

    private

    def serialized_cursor_position
      cursor_position && @run.cursor_is_json? ? cursor_position.to_json : cursor_position
    end

    def deserialized_run_cursor
      return JSON.parse(@run.cursor) if @run.cursor && @run.cursor_is_json?

      @run.cursor
    end

    def serialized_errored_element(errored_element)
      return errored_element unless errored_element.is_a?(ActiveRecord::Base)

      {
        class_name: errored_element.class.name,
        id: errored_element.id,
      }
    end

    def collection_around_query
      options = @task.collection_connection_options
      return unless options

      ->(&query) { ActiveRecord::Base.connected_to(**options, &query) }
    end

    def build_enumerator(_run, cursor:)
      cursor ||= deserialized_run_cursor
      self.cursor_position = cursor
      enumerator_builder = self.enumerator_builder
      @collection_enum = @task.enumerator_builder(cursor: cursor)

      around_query = collection_around_query

      @collection_enum ||= case (collection = @task.collection)
      when :no_collection
        enumerator_builder.build_once_enumerator(cursor: nil)
      when ActiveRecord::Relation
        options = { cursor: cursor, columns: @task.cursor_columns }
        options[:batch_size] = @task.active_record_enumerator_batch_size if @task.active_record_enumerator_batch_size
        options[:around_query] = around_query if around_query
        enumerator_builder.active_record_on_records(collection, **options)
      when ActiveRecord::Batches::BatchEnumerator
        if collection.start || collection.finish
          raise ArgumentError, <<~MSG.squish
            #{@task.class.name}#collection cannot support
            a batch enumerator with the "start" or "finish" options.
          MSG
        end

        # For now, only support automatic count based on the enumerator for
        # batches
        options = { cursor: cursor, batch_size: collection.batch_size, columns: @task.cursor_columns }
        options[:around_query] = around_query if around_query
        enumerator_builder.active_record_on_batch_relations(collection.relation, **options)
      when Array
        enumerator_builder.build_array_enumerator(collection, cursor: cursor&.to_i)
      when BatchCsvCollectionBuilder::BatchCsv
        JobIteration::CsvEnumerator.new(collection.csv).batches(
          batch_size: collection.batch_size,
          cursor: cursor&.to_i,
        )
      when CSV
        JobIteration::CsvEnumerator.new(collection).rows(cursor: cursor&.to_i)
      else
        raise ArgumentError, <<~MSG.squish
          #{@task.class.name}#collection must be either an
          Active Record Relation, ActiveRecord::Batches::BatchEnumerator,
          Array, or CSV.
        MSG
      end

      unless @collection_enum.is_a?(JobIteration.enumerator_builder::Wrapper)
        @collection_enum = enumerator_builder.wrap(enumerator_builder, @collection_enum)
      end
      throttle_enumerator(@collection_enum)
    end

    def throttle_enumerator(collection_enum)
      @task.throttle_conditions.reduce(collection_enum) do |enum, condition|
        throttle_on = condition[:throttle_on]
        enumerator_builder.build_throttle_enumerator(
          enum,
          throttle_on: -> { !@run.throttling_disabled? && throttle_on.call },
          backoff: condition[:backoff].call,
        )
      end
    end

    # Performs task iteration logic for the current input returned by the
    # enumerator.
    #
    # @param input [Object] the current element from the enumerator.
    # @param _run [Run] the current Run, passed as an argument by Job Iteration.
    def each_iteration(input, _run)
      throw(:abort, :skip_complete_callbacks) if @run.stopping?
      task_iteration(input)
      @ticker.tick

      reload_run_status
    end

    def task_iteration(input)
      if @task.no_collection?
        @task.process
      else
        @task.process(input)
      end
    rescue => error
      @errored_element = input
      raise error unless @task.rescue_with_handler(error)
    end

    def before_perform
      @run = arguments.first
      @run.running

      if @run.running?
        @task = @run.task
        if @task.has_csv_content?
          @task.csv_content = @run.csv_file.download
        end
        @run.reload_status
      end

      abort_perform unless @run.running?
      @last_status_reload = Time.now

      @ticker = Ticker.new(MaintenanceTasks.ticker_delay) do |ticks, duration|
        @run.persist_progress(ticks, duration)
      end
    end

    def abort_perform
      if @run.cancelling? || @run.pausing?
        @run.job_shutdown
        @run.persist_transition
      end

      throw(:abort)
    end

    def on_start
      count = @task.count
      count = @collection_enum.size if count == NO_COUNT_DEFINED
      @run.start(count)
    end

    def on_shutdown
      @run.job_shutdown
      @run.cursor = serialized_cursor_position
      @ticker.persist
    end

    def on_complete
      @run.complete
    end

    # We are reopening a private part of Job Iteration's API here, so we should
    # ensure the method is still defined upstream. This way, in the case where
    # the method changes upstream, we catch it at load time instead of at
    # runtime while calling `super`.
    unless JobIteration::Iteration
        .private_method_defined?(:reenqueue_iteration_job)
      error_message = <<~HEREDOC
        JobIteration::Iteration#reenqueue_iteration_job is expected to be
        defined. Upgrading the maintenance_tasks gem should solve this problem.
      HEREDOC
      raise error_message
    end
    def reenqueue_iteration_job(should_ignore: true)
      super() unless should_ignore
      @reenqueue_iteration_job = true
    end

    def after_perform
      @run.persist_transition
      if defined?(@reenqueue_iteration_job) && @reenqueue_iteration_job && !@run.stopped?
        reenqueue_iteration_job(should_ignore: false)
        unless successfully_enqueued?
          error = enqueue_error || ActiveJob::EnqueueError.new(
            "The job to perform #{@run.task_name} could not be re-enqueued. " \
              "Enqueuing has been prevented by a callback.",
          )
          raise error
        end
      end
    end

    def on_error(error)
      task_context = {}
      @ticker.persist if defined?(@ticker)

      if defined?(@run)
        @run.cursor = serialized_cursor_position
        @run.persist_error(error)

        task_context = {
          task_name: @run.task_name,
          started_at: @run.started_at,
          ended_at: @run.ended_at,
          run_id: @run.id,
          tick_count: @run.tick_count,
        }
      end
      task_context[:errored_element] = @errored_element if defined?(@errored_element)
    ensure
      if MaintenanceTasks.instance_variable_get(:@error_handler)
        errored_element = task_context.delete(:errored_element)
        MaintenanceTasks.error_handler.call(error, task_context.except(:run_id, :tick_count), errored_element)
      else
        report_context = task_context.dup
        if report_context.key?(:errored_element)
          report_context[:errored_element] = serialized_errored_element(report_context[:errored_element])
        end

        Rails.error.report(
          error,
          handled: MaintenanceTasks.report_errors_as_handled,
          context: report_context,
          source: "maintenance-tasks",
        )
      end
    end

    def reload_run_status
      return unless should_reload_status?

      @run.reload_status
      @last_status_reload = Time.now
    end

    def should_reload_status?
      return true if @last_status_reload.nil?

      time_since_last_reload = Time.now - @last_status_reload
      time_since_last_reload >= @task.status_reload_frequency
    end
  end
end
