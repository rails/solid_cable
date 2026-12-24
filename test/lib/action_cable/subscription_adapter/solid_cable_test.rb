# frozen_string_literal: true

require "test_helper"
require "concurrent"

require "active_support/core_ext/hash/indifferent_access"
require "pathname"
require "config_stubs"

class ActionCable::SubscriptionAdapter::SolidCableTest < ActionCable::TestCase
  include ConfigStubs

  WAIT_WHEN_EXPECTING_EVENT = 1
  WAIT_WHEN_NOT_EXPECTING_EVENT = 0.2

  setup do
    server = ActionCable::Server::Base.new
    server.config.cable = cable_config.with_indifferent_access
    server.config.logger = Logger.new(StringIO.new).tap do |l|
      l.level = Logger::UNKNOWN
    end

    adapter_klass = server.config.pubsub_adapter

    @rx_adapter = adapter_klass.new(server)
    @tx_adapter = adapter_klass.new(server)

    @tx_adapter.shutdown
    @tx_adapter = @rx_adapter
  end

  teardown do
    [@rx_adapter, @tx_adapter].uniq.compact.each do |adapter|
      adapter.shutdown(wait: true)
    end
  end

  test "subscribe_and_unsubscribe" do
    subscribe_as_queue("channel") do |queue|
    end
  end

  test "basic_broadcast" do
    subscribe_as_queue("channel") do |queue|
      @tx_adapter.broadcast("channel", "hello world")

      assert_equal "hello world", next_message_in_queue(queue)
    end
  end

  test "inline broadcasts are persisted before returning inside the Rails executor" do
    with_cable_config inline_broadcasts: true, autotrim: false do
      Rails.application.executor.wrap do
        3.times do |index|
          payload = "inline chunk #{index}"
          @tx_adapter.broadcast("inline-channel", payload)

          message = SolidCable::Message.order(:id).last
          assert_equal "inline-channel", message.channel
          assert_equal payload, message.payload
          assert_not_includes message.payload_before_type_cast, payload if SolidCable.encrypt?
        end
      end
    end
  end

  test "inline broadcasts write and trim in the calling thread" do
    writes = []
    trims = []

    with_cable_config inline_broadcasts: true, trim_batch_size: 2 do
      SolidCable::Message.stub(:broadcast, ->(channel, payload) { writes << [ Thread.current, channel, payload ] }) do
        SolidCable::TrimJob.stub(:perform_now, -> { trims << Thread.current }) do
          @tx_adapter.broadcast("channel", "payload")
        end
      end
    end

    assert_equal [ [ Thread.current, "channel", "payload" ] ], writes
    assert_equal [ Thread.current ], trims
  end

  test "inline broadcasts respect disabled autotrimming" do
    trims = []

    with_cable_config inline_broadcasts: true, autotrim: false, trim_batch_size: 2 do
      SolidCable::TrimJob.stub(:perform_now, -> { trims << true }) do
        @tx_adapter.broadcast("channel", "payload")
      end
    end

    assert_empty trims
  end

  test "inline broadcasts propagate write errors to the caller" do
    write_error = ActiveRecord::ConnectionFailed.new("write failed")

    with_cable_config inline_broadcasts: true do
      SolidCable::Message.stub(:broadcast, ->(*) { raise write_error }) do
        assert_same write_error, assert_raises(ActiveRecord::ConnectionFailed) {
          @tx_adapter.broadcast("channel", "payload")
        }
      end
    end
  end

  test "shutdown during a code reload does not wait for the batched writer" do
    with_reloading_executor do
      # What the reloader holds when before_class_unload restarts Action Cable
      ActiveSupport::Dependencies.interlock.unloading do
        @tx_adapter.broadcast("channel", "accepted before the reload")
        Timeout.timeout(2) { @tx_adapter.shutdown }
      end
    end

    wait_for_messages("accepted before the reload")
  end

  test "reads existing unencrypted payloads" do
    skip "Encrypted binary columns are unsupported on PostgreSQL with Rails 7" unless SolidCable.encrypt?

    legacy_channel = "legacy channel"
    legacy_payload = "unencrypted payload"
    legacy_channel_hash = SolidCable::Message.channel_hash_for(legacy_channel)

    ActiveRecord::Encryption.without_encryption do
      SolidCable::Message.insert({
        channel: legacy_channel, payload: legacy_payload,
        channel_hash: legacy_channel_hash, created_at: Time.current
      })
    end

    assert_equal legacy_payload, SolidCable::Message.find_by!(channel_hash: legacy_channel_hash).payload
  end

  test "broadcast inserts encrypted payloads" do
    skip "Encrypted binary columns are unsupported on PostgreSQL with Rails 7" unless SolidCable.encrypt?

    @tx_adapter.broadcast("channel", "sensitive payload")
    wait_for_messages("sensitive payload")

    message = SolidCable::Message.order(:id).last

    assert_equal "sensitive payload", message.payload
    assert_not_includes message.payload_before_type_cast, "sensitive payload"
  end

  test "broadcast_after_unsubscribe" do
    keep_queue = nil
    subscribe_as_queue("channel") do |queue|
      keep_queue = queue

      @tx_adapter.broadcast("channel", "hello world")

      assert_equal "hello world", next_message_in_queue(queue)
    end

    @tx_adapter.broadcast("channel", "hello void")

    sleep WAIT_WHEN_NOT_EXPECTING_EVENT
    assert_empty keep_queue
  end

  test "does not poll while no channels are subscribed" do
    original = SolidCable::Message.method(:broadcastable)
    polls = Concurrent::AtomicFixnum.new(0)
    listener_executor_runs = Concurrent::AtomicFixnum.new(0)
    original_executor_run = Rails.application.executor.method(:run!)

    SolidCable::Message.stub(:broadcastable, lambda { |channels, last_id|
      polls.increment
      original.call(channels, last_id)
    }) do
      Rails.application.executor.stub(:run!, lambda { |*args, **kwargs|
        listener_executor_runs.increment if Thread.current.name == "solid_cable_listener"
        original_executor_run.call(*args, **kwargs)
      }) do
        subscribe_as_queue("idle-channel") do |queue|
          @tx_adapter.broadcast("idle-channel", "before idle")
          assert_equal "before idle", next_message_in_queue(queue)
        end

        # Allow any in-flight poll that started before unsubscribe to finish.
        sleep 0.05
        polls.value = 0
        listener_executor_runs.value = 0

        @tx_adapter.broadcast("idle-channel", "while unsubscribed")
        wait_for_messages("while unsubscribed")
        sleep WAIT_WHEN_NOT_EXPECTING_EVENT

        assert_equal 0, polls.value
        assert_equal 0, listener_executor_runs.value

        subscribe_as_queue("idle-channel") do |queue|
          @tx_adapter.broadcast("idle-channel", "after resubscribe")
          assert_equal "after resubscribe", next_message_in_queue(queue)
        end
      end
    end
  end

  test "broadcastable refreshes selected columns when column_names changes" do
    expected = SolidCable::Message.column_names.excluding("created_at", "updated_at")
    assert_equal expected, SolidCable::Message.broadcastable([ 1 ], 0).select_values

    SolidCable::Message.reset_column_information
    assert_equal expected, SolidCable::Message.broadcastable([ 1 ], 0).select_values

    SolidCable::Message.stub(:column_names, %w[ id channel payload created_at updated_at ]) do
      assert_equal %w[ id channel payload ], SolidCable::Message.broadcastable([ 1 ], 0).select_values
    end

    assert_equal expected, SolidCable::Message.broadcastable([ 1 ], 0).select_values
  end

  test "trims_after_unsubscribe" do
    with_cable_config message_retention: "2.seconds", trim_batch_size: 2 do
      subscribe_as_queue("channel") do |queue|
        4.times do
          @tx_adapter.broadcast("channel", "hello world")
          sleep 3
        end

        queue.clear
      end
      assert_equal 1, SolidCable::Message.where(channel: "channel").count
    end
  end

  test "multiple_broadcast" do
    subscribe_as_queue("channel") do |queue|
      @tx_adapter.broadcast("channel", "bananas")
      @tx_adapter.broadcast("channel", "apples")

      received = []
      2.times { received << next_message_in_queue(queue) }
      assert_equal %w(apples bananas), received.sort
    end
  end

  test "identical_subscriptions" do
    subscribe_as_queue("channel") do |queue|
      subscribe_as_queue("channel") do |queue_2|
        @tx_adapter.broadcast("channel", "hello")

        assert_equal "hello", next_message_in_queue(queue_2)
      end

      assert_equal "hello", next_message_in_queue(queue)
    end
  end

  test "simultaneous_subscriptions" do
    subscribe_as_queue("channel") do |queue|
      subscribe_as_queue("other channel") do |queue_2|
        @tx_adapter.broadcast("channel", "apples")
        @tx_adapter.broadcast("other channel", "oranges")

        assert_equal "apples", next_message_in_queue(queue)
        assert_equal "oranges", next_message_in_queue(queue_2)
      end
    end
  end

  test "channel_filtered_broadcast" do
    subscribe_as_queue("channel") do |queue|
      @tx_adapter.broadcast("other channel", "one")
      @tx_adapter.broadcast("channel", "two")

      assert_equal "two", next_message_in_queue(queue)
    end
  end

  test "long_identifiers" do
    channel_1 = "#{'a' * 100}1"
    channel_2 = "#{'a' * 100}2"
    subscribe_as_queue(channel_1) do |queue|
      subscribe_as_queue(channel_2) do |queue_2|
        @tx_adapter.broadcast(channel_1, "apples")
        @tx_adapter.broadcast(channel_2, "oranges")

        assert_equal "apples", next_message_in_queue(queue)
        assert_equal "oranges", next_message_in_queue(queue_2)
      end
    end
  end

  test "does not raise error when polling with no Active Record logger" do
    with_active_record_logger(nil) do
      assert_nothing_raised do
        subscribe_as_queue("channel") do |queue|
          @tx_adapter.broadcast("channel", "hello world")

          assert_equal "hello world", next_message_in_queue(queue)
        end
      end
    end
  end

  test "does not send old messages" do
    @tx_adapter.broadcast("channel", "channel1")
    @tx_adapter.broadcast("channel", "channel2")
    wait_for_messages("channel1", "channel2")

    subscribe_as_queue("channel") do |queue|
      assert_empty queue

      @tx_adapter.broadcast("channel", "channel3")
      @tx_adapter.broadcast("channel", "channel4")
      @tx_adapter.broadcast("other", "other1")
      @tx_adapter.broadcast("other", "other2")
      wait_for_messages("channel3", "channel4", "other1", "other2")

      subscribe_as_queue("other") do |other_queue|
        assert_empty other_queue
      end
      assert_equal "channel3", next_message_in_queue(queue)
      assert_equal "channel4", next_message_in_queue(queue)
    end

    @tx_adapter.broadcast("channel", "channel5")
    @tx_adapter.broadcast("channel", "channel6")
    wait_for_messages("channel5", "channel6")

    subscribe_as_queue("channel") do |queue|
      assert_empty queue
    end
  end

  test "retries after a connection failure and keeps listening" do
    with_cable_config reconnect_attempts: [0] do
      raised = false
      original = SolidCable::Message.method(:broadcastable)

      SolidCable::Message.stub(:broadcastable, lambda { |channels, last_id|
        if raised
          original.call(channels, last_id)
        else
          raised = true
          raise ActiveRecord::ConnectionFailed, "boom"
        end
      }) do
        subscribe_as_queue("reconnect-channel") do |queue|
          @tx_adapter.broadcast("reconnect-channel", "hello")

          assert_equal "hello", next_message_in_queue(queue)
        end
      end

      assert raised
    end
  end

  test "resets reconnect attempts after a successful empty poll" do
    with_cable_config reconnect_attempts: [ 0 ] do
      poll_outcomes = %i[ failure empty failure ]
      empty_poll = Concurrent::Event.new
      original = SolidCable::Message.method(:broadcastable)

      SolidCable::Message.stub(:broadcastable, lambda { |channels, last_id|
        outcome = poll_outcomes.shift

        raise ActiveRecord::ConnectionFailed if outcome == :failure

        original.call(channels, last_id).tap { empty_poll.set if outcome == :empty }
      }) do
        subscribe_as_queue("quiet-reconnect-channel") do |queue|
          empty_poll.wait(WAIT_WHEN_EXPECTING_EVENT)
          assert_predicate empty_poll, :set?

          @tx_adapter.broadcast("quiet-reconnect-channel", "hello")

          assert_equal "hello", next_message_in_queue(queue)
        end
      end
    end
  end

  test "shutdown after a reconnect waits for the poll in progress" do
    with_cable_config reconnect_attempts: [ 0 ] do
      polls = 0
      polling = Concurrent::Event.new
      finish_poll = Concurrent::Event.new
      poll_finished = false
      original = SolidCable::Message.method(:broadcastable)

      SolidCable::Message.stub(:broadcastable, lambda { |channels, last_id|
        polls += 1
        raise ActiveRecord::ConnectionFailed if polls == 1

        if polls == 2
          polling.set
          finish_poll.wait(WAIT_WHEN_EXPECTING_EVENT * 5)
          poll_finished = true
        end

        original.call(channels, last_id)
      }) do
        @rx_adapter.subscribe("reconnect-shutdown-channel", ->(*) { })
        polling.wait(WAIT_WHEN_EXPECTING_EVENT)
        assert_predicate polling, :set?

        shutdown = Thread.new { @rx_adapter.shutdown }
        assert_nil shutdown.join(WAIT_WHEN_NOT_EXPECTING_EVENT), "Shutdown interrupted the poll in progress"

        finish_poll.set
        assert shutdown.join(WAIT_WHEN_EXPECTING_EVENT), "Shutdown did not finish after the poll"
        assert poll_finished
      ensure
        finish_poll.set
      end
    end
  end

  test "shutdown interrupts the wait between reconnect attempts" do
    with_cable_config reconnect_attempts: [ 5 ] do
      failed = Concurrent::Event.new

      SolidCable::Message.stub(:broadcastable, ->(*) { failed.set; raise ActiveRecord::ConnectionFailed }) do
        @rx_adapter.subscribe("reconnect-shutdown-channel", ->(*) { })
        failed.wait(WAIT_WHEN_EXPECTING_EVENT)
        assert_predicate failed, :set?

        shutdown = Thread.new { @rx_adapter.shutdown }
        assert shutdown.join(WAIT_WHEN_EXPECTING_EVENT), "Shutdown waited for the reconnect delay"
      end
    end
  end

  test "shutdown after the listener gives up reconnecting" do
    with_cable_config reconnect_attempts: 0 do
      failed = Concurrent::Event.new

      SolidCable::Message.stub(:broadcastable, ->(*) { failed.set; raise ActiveRecord::ConnectionFailed }) do
        @rx_adapter.subscribe("reconnect-shutdown-channel", ->(*) { })
        failed.wait(WAIT_WHEN_EXPECTING_EVENT)
        assert_predicate failed, :set?

        shutdown = Thread.new { @rx_adapter.shutdown }
        assert shutdown.join(WAIT_WHEN_EXPECTING_EVENT), "Shutdown did not finish"
      end
    end
  end

  test "broadcasts from a forked process are written after the parent has broadcast" do
    @tx_adapter.broadcast("channel", "from parent")
    wait_for_messages("from parent")

    reader, writer = IO.pipe
    pid = fork do
      reader.close
      written = Queue.new

      SolidCable::Message.stub(:broadcast_batch, ->(batch) { written << batch.map(&:payload) }) do
        @tx_adapter.broadcast("channel", "from child")
        writer.write(written.pop(timeout: WAIT_WHEN_EXPECTING_EVENT).inspect)
      end
    ensure
      writer.close
      exit!(0)
    end
    writer.close

    assert_equal [ "from child" ].inspect, reader.read
  ensure
    reader&.close
    Process.wait(pid) if pid
  end

  private
    def cable_config
      { adapter: "solid_cable", message_retention: "1.second",
        polling_interval: "0.01.seconds" }
    end

    def subscribe_as_queue(channel, adapter = @rx_adapter)
      queue = Queue.new

      callback = ->(data) { queue << data }
      subscribed = Concurrent::Event.new
      adapter.subscribe(channel, callback, proc { subscribed.set })
      subscribed.wait(WAIT_WHEN_EXPECTING_EVENT)
      assert_predicate subscribed, :set?

      yield queue

      sleep WAIT_WHEN_NOT_EXPECTING_EVENT
      assert_empty queue
    ensure
      adapter.unsubscribe(channel, callback) if subscribed.set?
    end

    def with_active_record_logger(logger)
      old_logger = ActiveRecord::Base.logger
      ActiveRecord::Base.logger = logger
      yield
    ensure
      ActiveRecord::Base.logger = old_logger
    end

    def next_message_in_queue(queue)
      Timeout.timeout(5, nil, "Failed to get next item in queue") { queue.pop }
    end

    def wait_for_messages(*payloads)
      Timeout.timeout(5, nil, "Failed to persist broadcasts") do
        sleep 0.001 until SolidCable::Message.order(id: :desc).limit(payloads.size).pluck(:payload).sort == payloads.sort
      end
    end

    # Development registers this hook (config.enable_reloading); the test app does not.
    def with_reloading_executor(&block)
      executor = Class.new(ActiveSupport::Executor)
      executor.register_hook(Rails::Application::Finisher::InterlockHook, outer: true)
      Rails.application.stub(:executor, executor, &block)
    end
end
