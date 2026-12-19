# frozen_string_literal: true

require "test_helper"
require "job-iteration"

module MaintenanceTasks
  class TaskJobTest < ActiveJob::TestCase
    setup do
      @run = Run.create!(task_name: "Maintenance::TestTask")
    end

    test ".perform_now exits job when Run is paused, and updates Run status from pausing to paused" do
      Maintenance::TestTask.any_instance.expects(:process).once.with do
        @run.pausing!
      end

      TaskJob.perform_now(@run)

      assert_predicate @run.reload, :paused?
      assert_no_enqueued_jobs
    end

    test ".perform_now exits job when Run is cancelled, and updates Run status from cancelling to cancelled" do
      Maintenance::TestTask.any_instance.expects(:process).once.with do
        @run.cancelling!
      end

      TaskJob.perform_now(@run)

      assert_predicate @run.reload, :cancelled?
      assert_no_enqueued_jobs
    end

    test ".perform doesn't run a cancelled job" do
      freeze_time
      run = Run.create!(task_name: "Maintenance::CallbackTestTask")
      TaskJob.perform_later(run)

      Maintenance::CallbackTestTask.any_instance
        .expects(:after_cancel_callback).once
      run.cancel
      travel MaintenanceTasks.stuck_task_duration
      run.cancel # force cancel the Run

      assert_predicate run, :cancelled?

      Maintenance::CallbackTestTask.any_instance.expects(:collection).never
      Maintenance::CallbackTestTask.any_instance.expects(:process).never
      Maintenance::CallbackTestTask.any_instance
        .expects(:after_start_callback).never

      assert_nothing_raised do
        perform_enqueued_jobs
      end

      assert_nil run.reload.started_at
    end

    test ".perform doesn't download CSV for a cancelled job" do
      freeze_time
      run = Run.new(task_name: "Maintenance::ImportPostsTask")
      run.csv_file.attach(
        io: file_fixture("sample.csv").open,
        filename: "sample.csv",
      )
      run.save!
      TaskJob.perform_later(run)
      run.cancel
      travel MaintenanceTasks.stuck_task_duration
      run.cancel
      ActiveStorage::Blob.service.expects(:download).never

      perform_enqueued_jobs
    end

    test ".perform_now stops when a Run is cancelled while downloading CSV without optimistic locking" do
      Run.stubs(:locking_enabled?).returns(false)
      run = Run.new(task_name: "Maintenance::ImportPostsTask")
      run.csv_file.attach(
        io: file_fixture("sample.csv").open,
        filename: "sample.csv",
      )
      run.save!

      csv_content = file_fixture("sample.csv").binread
      download_key = run.csv_file.blob.key
      ActiveStorage::Blob.service.expects(:download).with do |key|
        Run.find(run.id).cancelling!
        key == download_key
      end.returns(csv_content)
      Maintenance::ImportPostsTask.any_instance.expects(:collection).never
      Maintenance::ImportPostsTask.any_instance.expects(:process).never

      TaskJob.perform_now(run)

      assert_predicate(run.reload, :cancelled?)
      assert_nil(run.started_at)
    end

    test ".perform_now persists ended_at when the Run is cancelled" do
      freeze_time
      Maintenance::TestTask.any_instance.expects(:process).once.with do
        @run.cancelling!
      end

      TaskJob.perform_now(@run)

      assert_equal Time.now, @run.reload.ended_at
    end

    test ".perform_now skips iterations when Run is paused" do
      @run.pausing!

      Maintenance::TestTask.any_instance.expects(:process).never

      TaskJob.perform_now(@run)

      assert_predicate @run.reload, :paused?
      assert_no_enqueued_jobs
    end

    test ".perform_now avoids iterating when Run is cancelled" do
      @run.cancelling!

      Maintenance::TestTask.any_instance.expects(:collection).never
      Maintenance::TestTask.any_instance.expects(:process).never

      TaskJob.perform_now(@run)

      assert_predicate @run.reload, :cancelled?
      assert_nil @run.started_at
      assert_no_enqueued_jobs
    end

    test ".perform_now avoids iterating and cancels Run when a race occurs between starting and cancelling" do
      CustomTaskJob.race_condition_hook = -> do
        Run.find(@run.id).update(status: :cancelling)
      end

      Maintenance::TestTask.any_instance.expects(:collection).never
      Maintenance::TestTask.any_instance.expects(:process).never

      CustomTaskJob.perform_now(@run)

      assert_predicate(@run.reload, :cancelled?)
      assert_nil(@run.started_at)
      assert_no_enqueued_jobs
    ensure
      CustomTaskJob.race_condition_hook = nil
    end

    test ".perform_now avoids setup when a running Run is concurrently cancelled" do
      run = Run.create!(task_name: "Maintenance::TestTask", status: :running)
      CustomTaskJob.race_condition_hook = -> do
        Run.find(run.id).cancelling!
      end

      Maintenance::TestTask.any_instance.expects(:collection).never
      Maintenance::TestTask.any_instance.expects(:process).never

      CustomTaskJob.perform_now(run)

      assert_predicate(run.reload, :cancelled?)
      assert_nil(run.started_at)
    ensure
      CustomTaskJob.race_condition_hook = nil
    end

    test ".perform_now updates tick_count" do
      Maintenance::TestTask.any_instance.expects(:process).twice

      TaskJob.perform_now(@run)

      assert_equal 2, @run.reload.tick_count
    end

    test ".perform_now updates tick_count when job is interrupted" do
      JobIteration.stubs(interruption_adapter: -> { true })
      Maintenance::TestTask.any_instance.expects(:process).once

      TaskJob.perform_now(@run)

      assert_equal 1, @run.reload.tick_count
    end

    test ".perform_now respects status_reload_frequency for reloading status each iteration" do
      freeze_time

      # Total of 3 posts
      Post.create!(title: "Hello World!", content: "Something")

      run = Run.create!(task_name: "Maintenance::UpdatePostsTask")

      # We iterate 3 times, but only 1 reload is necessary because the next 2
      # iterations are within the status_reload_frequency
      run.expects(:reload_status).once

      Maintenance::UpdatePostsTask.any_instance.expects(:process).times(3)

      Maintenance::UpdatePostsTask.with(status_reload_frequency: 1.second) do
        TaskJob.perform_now(run)
      end
    end

    test ".perform_now persists started_at when the job starts" do
      freeze_time
      Maintenance::TestTask.any_instance.expects(:process).once.with do
        @run.cancelling!
      end

      TaskJob.perform_now(@run)

      assert_equal Time.now, @run.reload.started_at
    end

    test ".perform_now updates Run to running when job starts performing" do
      Maintenance::TestTask.any_instance.expects(:process).twice.with do
        assert_predicate @run.reload, :running?
      end

      TaskJob.new(@run).perform_now
    end

    test ".perform_now updates Run to succeeded and persists ended_at when job finishes successfully" do
      freeze_time
      Maintenance::TestTask.any_instance.expects(:process).twice
      TaskJob.perform_now(@run)

      assert_equal Time.now, @run.reload.ended_at
      assert_predicate @run, :succeeded?
    end

    test ".perform_now updates Run to interrupted when job is interrupted" do
      JobIteration.stubs(interruption_adapter: -> { true })
      Maintenance::TestTask.any_instance.expects(:process).once

      TaskJob.perform_now(@run)

      assert_predicate @run.reload, :interrupted?
    end

    test ".perform_now re-enqueues the job when interrupted" do
      JobIteration.stubs(interruption_adapter: -> { true })
      Maintenance::TestTask.any_instance.expects(:process).once

      assert_enqueued_with(job: TaskJob) { TaskJob.perform_now(@run) }
    end

    if ActiveJob.gem_version < Gem::Version.new("8.1")
      test ".perform_now instruments enqueue_retry when the job is interrupted" do
        JobIteration.stubs(interruption_adapter: -> { true })
        Maintenance::TestTask.any_instance.expects(:process).once

        events = []
        callback = ->(*args) { events << ActiveSupport::Notifications::Event.new(*args) }
        ActiveSupport::Notifications.subscribed(callback, "enqueue_retry.active_job") do
          TaskJob.perform_now(@run)
        end

        assert_equal 1, events.size
        assert_kind_of TaskJob, events.first.payload[:job]
      end
    end

    test ".perform_now errors the Run when re-enqueuing is unsuccessful" do
      JobIteration.stubs(interruption_adapter: -> { true })
      Maintenance::TestTask.any_instance.expects(:process).once
      job_class = Class.new(TaskJob) do
        before_enqueue { throw :abort }
      end

      assert_no_enqueued_jobs { job_class.perform_now(@run) }

      assert_predicate @run.reload, :errored?
      assert_equal "ActiveJob::EnqueueError", @run.error_class
      assert_equal(
        "The job to perform Maintenance::TestTask could not be re-enqueued. " \
          "Enqueuing has been prevented by a callback.",
        @run.error_message,
      )
    end

    test ".perform_now updates Run to errored and persists ended_at when exception is raised" do
      freeze_time
      run = Run.create!(task_name: "Maintenance::ErrorTask")

      TaskJob.perform_now(run)
      run.reload

      assert_equal "ArgumentError", run.error_class
      assert_equal "Something went wrong", run.error_message
      expected_backtrace = %r{app/tasks/maintenance/error_task\.rb:10:in ('Maintenance::ErrorTask#|`)process'}
      assert_match expected_backtrace, run.backtrace.first
      assert_equal Time.now, run.ended_at
      assert_equal "1", run.cursor
    end

    test ".perform_now handles when the Task cannot be found" do
      run = Run.new(task_name: "Maintenance::DeletedTask")
      run.save(validate: false)

      TaskJob.perform_now(run)

      assert_equal "MaintenanceTasks::Task::NotFoundError", run.error_class
      assert run.error_message
        .start_with?("Task Maintenance::DeletedTask not found.")
    end

    test ".perform_now handles when the Task cannot be found when resuming after interruption" do
      run = Run.new(task_name: "Maintenance::DeletedTask")
      run.save(validate: false)
      run.running! # the Task existed when the run started
      run.interrupted! # but not after interruption

      TaskJob.perform_now(run)

      assert_equal "MaintenanceTasks::Task::NotFoundError", run.error_class
      assert run.error_message
        .start_with?("Task Maintenance::DeletedTask not found.")
    end

    test ".perform_now delays reenqueuing the job after interruption until all callbacks are finished" do
      JobIteration.stubs(interruption_adapter: -> { true })

      AnotherTaskJob = Class.new(TaskJob) do
        after_perform { self.class.times_interrupted = times_interrupted }

        class << self
          attr_accessor :times_interrupted
        end
      end
      AnotherTaskJob.perform_now(@run)

      # The job should not yet have been reenqueued, so times_interrupted should
      # be 0
      assert_equal 0, AnotherTaskJob.times_interrupted
      assert_enqueued_jobs 1
    end

    test ".perform_now does not enqueue another job if Run errors" do
      run = Run.create!(task_name: "Maintenance::ErrorTask")

      assert_no_enqueued_jobs { TaskJob.perform_now(run) }
    end

    test ".perform_now updates tick_count when job is errored" do
      Maintenance::TestTask.any_instance.expects(:process).twice
        .returns(nil)
        .raises(ArgumentError)

      TaskJob.perform_now(@run)

      assert_equal 1, @run.reload.tick_count
    end

    test ".perform_now persists cursor when job shuts down" do
      Maintenance::TestTask.any_instance.expects(:process).once.with do
        @run.pausing!
      end

      TaskJob.perform_now(@run)

      assert_equal "0", @run.reload.cursor
    end

    # Smoke test for backward compatibility with old, non-JSON cursors.
    test ".perform_now persists string cursor when run does not encode the cursor as JSON" do
      run = Run.create!(task_name: "Maintenance::TestTask", cursor_is_json: false)

      MaintenanceTasks.stubs(:serialize_cursors_as_json).returns(true)
      Maintenance::TestTask.any_instance.expects(:process).once.with do
        run.pausing!
      end

      TaskJob.perform_now(run)

      assert_equal "0", run.reload.cursor
    end

    # Smoke test for backward compatibility with old, non-JSON cursors.
    test ".perform_now starts job from cursor position when run does not encode the cursor as JSON" do
      run = Run.create!(
        task_name: "Maintenance::TestTask",
        cursor_is_json: false,
        cursor: "0",
      )

      MaintenanceTasks.stubs(:serialize_cursors_as_json).returns(true)
      Maintenance::TestTask.any_instance.expects(:process).once.with(2)

      TaskJob.perform_now(run)
    end

    test ".perform_now persists cursor when there's an error" do
      run = Run.create!(task_name: "Maintenance::ErrorTask")

      TaskJob.perform_now(run)
      assert_equal "1", run.reload.cursor

      run.enqueued!
      TaskJob.perform_now(run)
      assert_equal "1", run.reload.cursor
    end

    test ".perform_now preserves the cursor when CSV download fails before iteration" do
      run = Run.new(task_name: "Maintenance::ImportPostsTask", cursor: "1")
      run.csv_file.attach(
        io: file_fixture("sample.csv").open,
        filename: "sample.csv",
      )
      run.save!

      ActiveStorage::Blob.service.expects(:download).raises(IOError, "download failed")

      TaskJob.perform_now(run)

      assert_predicate run.reload, :errored?
      assert_equal "1", run.reload.cursor
    end

    test ".perform_now starts job from cursor position when job resumes" do
      @run.update!(cursor: "0")

      Maintenance::TestTask.any_instance.expects(:process).once.with(2)

      TaskJob.perform_now(@run)
    end

    test ".perform_now serializes multi-column cursors to JSON" do
      cursor_columns = [:title, :id]
      Maintenance::UpdatePostsTask.any_instance.stubs(cursor_columns: cursor_columns)
      MaintenanceTasks.stubs(:serialize_cursors_as_json).returns(true)

      run = Run.create!(task_name: "Maintenance::UpdatePostsTask", cursor_is_json: true)

      TaskJob.perform_now(run)

      post = Post.order(title: :desc).first

      assert_equal [post.title, post.id], JSON.parse(run.reload.cursor)
    end

    test ".perform_now starts job from multi-column cursor position on resume" do
      cursor_columns = [:title, :id]
      first_post = Post.order(title: :asc).first
      last_post = Post.order(title: :desc).first

      Maintenance::UpdatePostsTask.any_instance.stubs(cursor_columns: cursor_columns)
      Maintenance::UpdatePostsTask.any_instance.expects(:process).once.with(last_post)
      MaintenanceTasks.stubs(:serialize_cursors_as_json).returns(true)

      run = Run.create!(
        task_name: "Maintenance::UpdatePostsTask",
        cursor: [first_post.title, first_post.id].to_json,
        cursor_is_json: true,
      )

      TaskJob.perform_now(run)

      assert_equal [last_post.title, last_post.id], JSON.parse(run.reload.cursor)
    end

    test ".perform_now serializes composite primary key cursors to JSON" do
      MaintenanceTasks.stubs(:serialize_cursors_as_json).returns(true)
      run = Run.create!(
        task_name: "Maintenance::CompositePrimaryKeyModelTask",
        cursor_is_json: true,
      )

      TaskJob.perform_now(run)

      order = Order.order(shop_id: :desc, number: :desc).first

      assert_equal [order.shop_id, order.number], JSON.parse(run.reload.cursor)
    end

    test ".perform_now starts job from composite primary key cursor position on resume" do
      first_order = Order.order(shop_id: :asc, number: :asc).first
      last_order = Order.order(shop_id: :desc, number: :desc).first

      Maintenance::CompositePrimaryKeyModelTask.any_instance.expects(:process).once.with(last_order)
      MaintenanceTasks.stubs(:serialize_cursors_as_json).returns(true)

      run = Run.create!(
        task_name: "Maintenance::CompositePrimaryKeyModelTask",
        cursor: [first_order.shop_id, first_order.number].to_json,
        cursor_is_json: true,
      )

      TaskJob.perform_now(run)

      assert_equal [last_order.shop_id, last_order.number], JSON.parse(run.reload.cursor)
    end

    test ".perform_now accepts Active Record Relations as collection" do
      Maintenance::TestTask.any_instance.stubs(collection: Post.all)
      Maintenance::TestTask.any_instance.expects(:process).times(Post.count)

      TaskJob.perform_now(@run)

      assert_predicate @run.reload, :succeeded?
    end

    test ".perform_now accepts CSVs as collection" do
      Maintenance::ImportPostsTask.any_instance.expects(:process).times(5)

      run = Run.new(task_name: "Maintenance::ImportPostsTask")
      run.csv_file.attach(
        { io: File.open(file_fixture("sample.csv")), filename: "sample.csv" },
      )
      run.save
      TaskJob.perform_now(run)

      assert_predicate run.reload, :succeeded?
    end

    test ".perform_now can run a Task that uses no collection" do
      Maintenance::NoCollectionTask.any_instance.expects(:process).once

      run = Run.new(task_name: "Maintenance::NoCollectionTask")

      TaskJob.perform_now(run)

      assert_predicate run.reload, :succeeded?
    end

    test ".perform_now doesn't process a Task that uses no collection again when the job is interrupted after processing" do
      JobIteration.stubs(interruption_adapter: -> { true })
      Maintenance::NoCollectionTask.any_instance.expects(:process).once

      run = Run.create!(task_name: "Maintenance::NoCollectionTask")
      TaskJob.perform_now(run)

      assert_predicate run.reload, :interrupted?
      assert_equal "0", run.cursor

      perform_enqueued_jobs

      assert_predicate run.reload, :succeeded?
    end

    test ".perform_now doesn't process a Task that uses no collection again when the Run is paused after processing, then resumed" do
      JobIteration.stubs(interruption_adapter: -> { true })
      Maintenance::NoCollectionTask.any_instance.expects(:process).once

      run = Run.create!(task_name: "Maintenance::NoCollectionTask")
      TaskJob.perform_now(run)
      run.pause
      perform_enqueued_jobs

      assert_predicate run.reload, :paused?
      assert_equal "0", run.cursor

      Runner.resume(run)
      perform_enqueued_jobs

      assert_predicate run.reload, :succeeded?
    end

    test ".perform_now accepts a CSV collection to be performed in batches" do
      Maintenance::BatchImportPostsTask.any_instance.expects(:process).times(3)

      run = Run.new(task_name: "Maintenance::BatchImportPostsTask")
      run.csv_file.attach(
        { io: File.open(file_fixture("sample.csv")), filename: "sample.csv" },
      )
      run.save
      TaskJob.perform_now(run)
    end

    test ".perform_now sets the Run as errored when the Task collection is invalid" do
      freeze_time
      Maintenance::TestTask.any_instance.stubs(collection: "not a collection")

      TaskJob.perform_now(@run)
      @run.reload

      assert_predicate @run, :errored?
      assert_equal "ArgumentError", @run.error_class
      assert_empty @run.backtrace
      expected_message = <<~MSG.squish
        Maintenance::TestTask#collection must be either an
        Active Record Relation, ActiveRecord::Batches::BatchEnumerator,
        Array, or CSV.
      MSG
      assert @run.error_message.start_with?(expected_message)
      assert_equal Time.now, @run.started_at
    end

    test ".perform_now sets the Run as errored when the Task collection is not defined" do
      collection_method = Maintenance::TestTask.instance_method(:collection)
      Maintenance::TestTask.remove_method(:collection)
      TaskJob.perform_now(@run)
      @run.reload
      assert_predicate(@run, :errored?)
    ensure
      Maintenance::TestTask.define_method(:collection, collection_method)
    end

    test ".perform_now sets the Run as errored when the Task process is not defined" do
      collection_method = Maintenance::TestTask.instance_method(:process)
      Maintenance::TestTask.remove_method(:process)
      TaskJob.perform_now(@run)
      @run.reload
      assert_predicate(@run, :errored?)
    ensure
      Maintenance::TestTask.define_method(:process, collection_method)
    end

    test ".retry_on raises NotImplementedError" do
      assert_raises NotImplementedError do
        Class.new(TaskJob) { retry_on StandardError }
      end
    end

    test ".perform_now calls the error handler if one is set" do
      @old_behavior = MaintenanceTasks.deprecator.behavior
      MaintenanceTasks.deprecator.behavior = :silence
      error_handler_before = MaintenanceTasks.error_handler
      handled_error = nil
      handled_task_context = nil
      handled_errored_element = nil

      MaintenanceTasks.error_handler = ->(error, task_context, errored_el) do
        handled_error = error
        handled_task_context = task_context
        handled_errored_element = errored_el
      end

      run = Run.create!(task_name: "Maintenance::ErrorTask")

      TaskJob.perform_now(run)

      assert_equal(ArgumentError, handled_error.class)
      assert_equal("Maintenance::ErrorTask", handled_task_context[:task_name])
      assert_equal(3, handled_errored_element)
    ensure
      MaintenanceTasks.error_handler = error_handler_before
      MaintenanceTasks.deprecator.behavior = @old_behavior
    end

    test ".perform_now still persists the error properly if the error handler raises" do
      @old_behavior = MaintenanceTasks.deprecator.behavior
      MaintenanceTasks.deprecator.behavior = :silence
      error_handler_before = MaintenanceTasks.error_handler
      MaintenanceTasks.error_handler = ->(error, _task_context, _errored_el) do
        raise error
      end
      run = Run.create!(task_name: "Maintenance::ErrorTask")

      assert_raises { TaskJob.perform_now(run) }
      run.reload

      assert_predicate(run, :errored?)
      assert_equal(2, run.tick_count)
    ensure
      MaintenanceTasks.error_handler = error_handler_before
      MaintenanceTasks.deprecator.behavior = @old_behavior
    end

    test ".perform_now reports errors raised by the task" do
      @old_handled = MaintenanceTasks.report_errors_as_handled
      MaintenanceTasks.report_errors_as_handled = false
      run = Run.create!(task_name: "Maintenance::ErrorTask")

      report = assert_error_reported(ArgumentError) do
        TaskJob.perform_now(run)
      end
      run.reload

      assert_predicate(run, :errored?)
      assert_equal(2, run.tick_count)
      assert_equal("Maintenance::ErrorTask", report.dig(:context, :task_name))
      assert_equal(run.id, report.dig(:context, :run_id))
      assert_equal(0, report.dig(:context, :tick_count))
      assert_equal(3, report.dig(:context, :errored_element))
      refute_predicate(report, :handled)
    ensure
      MaintenanceTasks.report_errors_as_handled = @old_handled
    end

    test ".perform_now reports Active Record errored elements as serializable context" do
      post = Post.create!(title: "Hello World!", content: "Something")
      run = Run.create!(task_name: "Maintenance::UpdatePostsTask")

      Maintenance::UpdatePostsTask.any_instance.expects(:collection).returns(Post.where(id: post.id))
      Maintenance::UpdatePostsTask.any_instance.expects(:process).with do |input|
        assert_equal(post.id, input.id)
        true
      end.raises(ArgumentError)

      report = assert_error_reported(ArgumentError) do
        TaskJob.perform_now(run)
      end

      assert_equal(
        { class_name: "Post", id: post.id },
        report.dig(:context, :errored_element),
      )
    end

    test ".perform_now handles case where run is not set and reports error" do
      TaskError = Class.new(StandardError)
      RaisingTaskJob = Class.new(TaskJob) do
        before_perform(prepend: true) { raise TaskError }
      end

      assert_error_reported(TaskError) do
        RaisingTaskJob.perform_now(@run)
      end
    end

    test ".perform_now throttles when running Task that uses throttle_on" do
      Maintenance::UpdatePostsThrottledTask.throttle = true
      Maintenance::UpdatePostsThrottledTask.throttle_proc = false
      run = Run.create!(task_name: "Maintenance::UpdatePostsThrottledTask")
      TaskJob.perform_now(run)

      assert_predicate run.reload, :interrupted?

      Maintenance::UpdatePostsThrottledTask.throttle = false
      Maintenance::UpdatePostsThrottledTask
        .any_instance
        .expects(:process)
        .times(Post.count)

      perform_enqueued_jobs

      assert_predicate run.reload, :succeeded?
    end

    test ".perform_now throttles when running Task that uses throttle_on with a proc" do
      Maintenance::UpdatePostsThrottledTask.throttle_proc = true
      Maintenance::UpdatePostsThrottledTask.throttle = false

      run = Run.create!(task_name: "Maintenance::UpdatePostsThrottledTask")
      TaskJob.perform_now(run)

      assert_predicate run.reload, :interrupted?

      Maintenance::UpdatePostsThrottledTask.throttle_proc = false
      Maintenance::UpdatePostsThrottledTask
        .any_instance
        .expects(:process)
        .times(Post.count)

      perform_enqueued_jobs

      assert_predicate run.reload, :succeeded?
    end

    test ".perform_now with a throttle doesn't enqueue a job if run is stopping" do
      run = Run.create!(task_name: "Maintenance::UpdatePostsThrottledTask")
      Maintenance::UpdatePostsThrottledTask.any_instance
        .expects(:process).once.with do
        run.cancelling!
        Maintenance::UpdatePostsThrottledTask.throttle = true
      end

      TaskJob.perform_now(run)

      assert_predicate(run.reload, :cancelled?)
      assert_empty(enqueued_jobs)
    ensure
      Maintenance::UpdatePostsThrottledTask.throttle = false
    end

    test ".perform_now makes arguments supplied for Task parameters available" do
      post = Post.last
      Maintenance::ParamsTask.any_instance.expects(:process).once.with(post)

      run = Run.create!(
        task_name: "Maintenance::ParamsTask",
        arguments: { post_ids: post.id.to_s },
      )
      TaskJob.perform_now(run)

      assert_predicate run.reload, :succeeded?
    end

    test ".perform_now handles batch relation tasks" do
      5.times do |i|
        Post.create!(title: "Another Post ##{i}", content: "Content ##{i}")
      end
      # We expect 2 batches (7 posts => 5 + 2)
      Maintenance::UpdatePostsInBatchesTask.any_instance.expects(:process).twice

      run = Run.create!(task_name: "Maintenance::UpdatePostsInBatchesTask")
      TaskJob.perform_now(run)

      run.reload
      assert_equal 2, run.tick_total
      assert_equal 2, run.tick_count
    end

    test ".perform_now raises if +start+ or +finish+ options are used on batch enumerator" do
      batch_enumerator = Post.in_batches(of: 5, start: 1, finish: 10)

      Maintenance::UpdatePostsInBatchesTask.any_instance
        .expects(:collection).returns(batch_enumerator)

      run = Run.create!(task_name: "Maintenance::UpdatePostsInBatchesTask")
      TaskJob.perform_now(run)

      assert_predicate run.reload, :errored?
      assert_equal "ArgumentError", run.error_class
      assert_empty run.backtrace
      expected_message = <<~MSG.squish
        Maintenance::UpdatePostsInBatchesTask#collection cannot support a batch
        enumerator with the "start" or "finish" options.
      MSG
      assert_equal expected_message, run.error_message
    end

    test ".perform_now cancels run when race occurs between interrupting and cancelling run" do
      JobIteration.stubs(interruption_adapter: -> { true })

      # Simulate cancel happening after we've already checked @run.cancelling?
      @run.expects(:cancelling?).at_least(2).with do
        next true if caller.any?(/\binstrument_status_change'\z/) # avoid endless loop

        Run.find(@run.id).cancel
      end.returns(false).then.returns(true)

      TaskJob.perform_now(@run)

      assert_predicate(@run.reload, :cancelled?)
    end

    test ".perform_now pauses run when race occurs between interrupting and pausing run" do
      JobIteration.stubs(interruption_adapter: -> { true })

      # Simulate pause happening after we've already checked @run.pausing?
      @run.expects(:pausing?).at_least(2).with do
        next true if caller.any?(/\binstrument_status_change'\z/) # avoid endless loop

        Run.find(@run.id).pausing!
      end.returns(false).then.returns(true)

      TaskJob.perform_now(@run)

      assert_predicate(@run.reload, :paused?)
    end

    test ".perform_now marks run as succeeded when run is cancelled before success persists" do
      CustomTaskJob.race_condition_after_hook = -> do
        Run.find(@run.id).cancel
      end

      Maintenance::TestTask.any_instance.expects(:process).twice

      CustomTaskJob.perform_now(@run)

      assert_predicate(@run.reload, :succeeded?)
    ensure
      CustomTaskJob.race_condition_after_hook = nil
    end

    test ".perform_now marks run as succeeded when run is paused before success persists" do
      CustomTaskJob.race_condition_after_hook = -> do
        Run.find(@run.id).pausing!
      end

      Maintenance::TestTask.any_instance.expects(:process).twice

      CustomTaskJob.perform_now(@run)

      assert_predicate(@run.reload, :succeeded?)
    ensure
      CustomTaskJob.race_condition_after_hook = nil
    end

    test ".perform_now raises validation error if run is cancelled right after being saved as succeeded" do
      CustomTaskJob.race_condition_prepended_after_hook = -> do
        assert_raises(ActiveRecord::RecordInvalid) do
          Run.find(@run.id).cancel
        end
      end

      Maintenance::TestTask.any_instance.expects(:process).twice

      CustomTaskJob.perform_now(@run)

      assert_predicate(@run.reload, :succeeded?)
    ensure
      CustomTaskJob.race_condition_prepended_after_hook = nil
    end

    test ".perform_now marks raises validation error if run is paused right after being saved as succeeded" do
      CustomTaskJob.race_condition_prepended_after_hook = -> do
        assert_raises(ActiveRecord::RecordInvalid) do
          Run.find(@run.id).pausing!
        end
      end

      Maintenance::TestTask.any_instance.expects(:process).twice

      CustomTaskJob.perform_now(@run)

      assert_predicate(@run.reload, :succeeded?)
    ensure
      CustomTaskJob.race_condition_prepended_after_hook = nil
    end

    test ".perform_now bubbles up callback errors" do
      Maintenance::CallbackTestTask
        .any_instance
        .expects(:after_start_callback)
        .raises("Callback error!")

      Maintenance::CallbackTestTask.any_instance.expects(:process).never

      run = Run.create!(task_name: "Maintenance::CallbackTestTask")
      run.expects(:persist_error).with do |exception|
        assert_equal "Callback error!", exception.message
      end

      TaskJob.perform_now(run)
    end

    test "Active Record Relation tasks have their count calculated implicitly" do
      run = Run.create!(task_name: "Maintenance::UpdatePostsTask")

      Maintenance::UpdatePostsTask.any_instance.expects(:process).once.with do
        run.cancelling!
      end

      TaskJob.perform_now(run)

      assert_equal 2, run.reload.tick_total
    end

    test "Active Record Relation tasks can specify a relation batch size" do
      run = Run.create!(task_name: "Maintenance::UpdatePostsTask")

      JobIteration::EnumeratorBuilder
        .any_instance
        .expects(:active_record_on_records)
        .with(anything, has_entry(batch_size: 1000))

      TaskJob.perform_now(run)
    end

    test "MaintenanceTasks::TaskJobConcern#build_enumerator provides cursor_columns as the column argument to active_record_on_records" do
      cursor_columns = [:created_at, :id]

      Maintenance::UpdatePostsTask.any_instance.stubs(cursor_columns: cursor_columns)

      run = Run.create!(task_name: "Maintenance::UpdatePostsTask")

      JobIteration::EnumeratorBuilder
        .any_instance
        .expects(:active_record_on_records)
        .with(anything, has_entry(columns: [:created_at, :id]))
        .returns(NullCollectionBuilder.new)

      TaskJob.perform_now(run)
    end

    test "MaintenanceTasks::TaskJobConcern#build_enumerator provides cursor_columns as the column argument to active_record_on_batch_relations" do
      cursor_columns = [:created_at, :id]

      Maintenance::UpdatePostsInBatchesTask.any_instance.stubs(cursor_columns: cursor_columns)

      run = Run.new(task_name: "Maintenance::UpdatePostsInBatchesTask")

      JobIteration::EnumeratorBuilder
        .any_instance
        .expects(:active_record_on_batch_relations)
        .with(anything, has_entry(columns: [:created_at, :id]))
        .returns(NullCollectionBuilder.new)

      TaskJob.perform_now(run)
    end

    test "MaintenanceTasks::TaskJobConcern#build_enumerator provides collection_connection to active_record_on_records" do
      Maintenance::UpdatePostsTask.any_instance.stubs(collection_connection_options: { role: :reading })

      run = Run.create!(task_name: "Maintenance::UpdatePostsTask")

      JobIteration::EnumeratorBuilder
        .any_instance
        .expects(:active_record_on_records)
        .with(anything, has_key(:around_query))
        .returns(NullCollectionBuilder.new)

      TaskJob.perform_now(run)
    end

    test "MaintenanceTasks::TaskJobConcern#build_enumerator provides collection_connection to active_record_on_batch_relations" do
      Maintenance::UpdatePostsInBatchesTask.any_instance.stubs(collection_connection_options: { role: :reading })

      run = Run.create!(task_name: "Maintenance::UpdatePostsInBatchesTask")

      JobIteration::EnumeratorBuilder
        .any_instance
        .expects(:active_record_on_batch_relations)
        .with(anything, has_key(:around_query))
        .returns(NullCollectionBuilder.new)

      TaskJob.perform_now(run)
    end

    test "MaintenanceTasks::TaskJobConcern#build_enumerator omits around_query when the Task does not set collection_connection" do
      run = Run.create!(task_name: "Maintenance::UpdatePostsTask")

      JobIteration::EnumeratorBuilder
        .any_instance
        .expects(:active_record_on_records)
        .with(anything, Not(has_key(:around_query)))
        .returns(NullCollectionBuilder.new)

      TaskJob.perform_now(run)
    end

    test "Active Record Relation tasks run the count and batch queries with collection_connection, and process outside of it" do
      selects = record_post_selects_with_collection_connection("Maintenance::UpdatePostsTask") do
        Maintenance::UpdatePostsTask.any_instance.expects(:process).twice
          .with { !ActiveRecord::Base.current_preventing_writes }
      end

      assert_operator selects.size, :>=, 2
      assert selects.any? { |sql, _| sql.start_with?("SELECT COUNT(*)") }, "Expected the count query to run"
      assert selects.all? { |_, blocked| blocked }, "Expected every posts SELECT to run with collection_connection"
    end

    test "Active Record batch tasks run the count and batch queries with collection_connection, and process outside of it" do
      selects = record_post_selects_with_collection_connection("Maintenance::UpdatePostsInBatchesTask") do
        Maintenance::UpdatePostsInBatchesTask.any_instance.expects(:process).once
          .with { !ActiveRecord::Base.current_preventing_writes }
      end

      assert_operator selects.size, :>=, 2
      assert selects.any? { |sql, _| sql.start_with?("SELECT COUNT(*)") }, "Expected the count query to run"
      assert selects.all? { |_, blocked| blocked }, "Expected every posts SELECT to run with collection_connection"
    end

    test "array-based tasks have their count calculated implicitly" do
      Maintenance::TestTask.any_instance.expects(:process).once.with do
        @run.cancelling!
      end

      TaskJob.perform_now(@run)

      assert_equal 2, @run.reload.tick_total
    end

    test ".perform_now accepts custom enumerated tasks" do
      run = Run.create!(task_name: "Maintenance::CustomEnumeratingTask")

      [:a, :b, :c].each do |item|
        Maintenance::CustomEnumeratingTask.any_instance
          .expects(:process).with(item).once
      end

      TaskJob.perform_now(run)
    end

    test ".perform_now handles cursors provided by custom enumerated tasks" do
      run = Run.create!(task_name: "Maintenance::CustomEnumeratingTask")

      TaskJob.perform_now(run)

      assert_equal "2", run.reload.cursor
    end

    test ".perform_now starts custom enumerated tasks from cursor position when job resumes" do
      run = Run.create!(task_name: "Maintenance::CustomEnumeratingTask")
      run.update!(cursor: "0")

      [:b, :c].each do |item|
        Maintenance::CustomEnumeratingTask.any_instance
          .expects(:process).with(item).once
      end

      TaskJob.perform_now(run)
    end

    test ".report_on reports the error" do
      run = Run.create!(task_name: "Maintenance::UpdatePostsTask")

      Maintenance::UpdatePostsTask.report_on(
        ActiveRecord::RecordInvalid,
        severity: :info,
        context: { more: true },
      )

      Maintenance::UpdatePostsTask.any_instance.expects(:process).raises(ActiveRecord::RecordInvalid).twice

      report = assert_error_reported(ActiveRecord::RecordInvalid) do
        assert_nothing_raised do
          TaskJob.perform_now(run)
        end
      end

      assert_predicate(run.reload, :succeeded?)
      assert_equal(run.tick_count, 2)

      assert_equal(report.context.slice(:more), { more: true })
      assert_equal(report.severity, :info)

      # defaults
      assert_predicate(report, :handled)
      assert_equal(report.source, "maintenance-tasks")
    end

    private

    def record_post_selects_with_collection_connection(task_name)
      task_name.constantize.any_instance
        .stubs(collection_connection_options: { role: :writing, prevent_writes: true })
      yield

      selects = []
      record_select = ->(*, payload) do
        selects << [payload[:sql], ActiveRecord::Base.current_preventing_writes] if payload[:sql].match?(/\ASELECT\b.*\bFROM "posts"/i)
      end
      ActiveSupport::Notifications.subscribed(record_select, "sql.active_record") do
        TaskJob.perform_now(Run.create!(task_name: task_name))
      end
      selects
    end
  end
end
