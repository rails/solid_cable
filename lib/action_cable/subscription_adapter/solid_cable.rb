# frozen_string_literal: true

require "action_cable/subscription_adapter/base"
require "action_cable/subscription_adapter/channel_prefix"
require "action_cable/subscription_adapter/subscriber_map"
require "concurrent/atomic/semaphore"

module ActionCable
  module SubscriptionAdapter
    class SolidCable < ::ActionCable::SubscriptionAdapter::Base
      include ::SolidCable::Trimming
      prepend ::ActionCable::SubscriptionAdapter::ChannelPrefix

      def initialize(*)
        super
        @mutex =
          if defined?(@server)
            @server.mutex
          else
            Mutex.new
          end

        @listener = nil
        @broadcaster = nil
        @broadcaster_pid = nil
      end

      def broadcast(channel, payload)
        if ::SolidCable.inline_broadcasts?
          ::SolidCable::Message.broadcast(channel, payload)
          trim_batches(1).times { ::SolidCable::TrimJob.perform_now } if ::SolidCable.autotrim?
        else
          broadcaster.broadcast(channel, payload)
        end
      end

      def subscribe(channel, subscriber, success_callback = nil)
        listener.add_subscriber(channel, subscriber, success_callback)
      end

      def unsubscribe(channel, subscriber)
        listener.remove_subscriber(channel, subscriber)
      end

      def shutdown(wait: false)
        @broadcaster&.shutdown(wait:)
        @listener&.shutdown
      end

      private
        def listener
          @listener || @mutex.synchronize do
            @listener ||= Listener.new(self, pubsub_executor)
          end
        end

        # The writer thread does not survive a fork, so a forked process
        # (a Puma worker, a Solid Queue process) starts its own broadcaster.
        def broadcaster
          return @broadcaster if @broadcaster_pid == Process.pid

          @mutex.synchronize do
            if @broadcaster_pid != Process.pid
              @broadcaster = ::SolidCable::BatchedBroadcaster.new
              @broadcaster_pid = Process.pid
            end
          end

          @broadcaster
        end

        def pubsub_executor
          @pubsub_executor ||=
            if respond_to?(:executor, true)
              executor
            else
              @server.event_loop
            end
        end

        class Listener < ::ActionCable::SubscriptionAdapter::SubscriberMap
          CONNECTION_ERRORS = [
            ActiveRecord::ConnectionFailed,
            ActiveRecord::ConnectionTimeoutError,
            ActiveRecord::ConnectionNotEstablished
          ]
          Stop = Class.new(Exception)

          delegate :logger, to: :@adapter

          def initialize(adapter, executor)
            super()
            @adapter = adapter
            @executor = executor

            # Critical section begins with 0 permits. It can be understood as
            # being "normally held" by the listener thread. It is released
            # for specific sections of code, rather than acquired.
            @critical = Concurrent::Semaphore.new(0)

            @reconnect_attempt = 0
            @last_id = last_message_id

            @thread = Thread.new do
              Thread.current.name = "solid_cable_listener"
              Thread.current.report_on_exception = true

              begin
                listen
              rescue *CONNECTION_ERRORS
                retry if retry_connecting?
              end
            rescue Stop
            ensure
              # Released when the thread exits rather than when listen does,
              # so a reconnect keeps holding the critical section.
              @critical.release
            end
          end

          def listen
            loop do
              unless channels.empty?
                begin
                  instance = interruptible { Rails.application.executor.run! }
                  with_polling_volume { ::SolidCable::Message.uncached { broadcast_messages } }
                ensure
                  instance.complete! if instance
                end
              end

              interruptible { sleep ::SolidCable.polling_interval }
            end
          end

          def interruptible
            @critical.release
            yield
          ensure
            @critical.acquire
          end

          def shutdown
            @critical.acquire
            # We have the critical permit, and so the listen thread must be
            # safe to interrupt.
            thread.raise(Stop)
            @critical.release
            thread.join
          end

          def add_channel(channel, on_success)
            channels[::SolidCable::Message.channel_hash_for(channel)] = last_message_id
            on_success.call if on_success
          end

          def remove_channel(channel)
            channels.delete(::SolidCable::Message.channel_hash_for(channel))
          end

          def invoke_callback(*)
            executor.post { super }
          end

          private
            attr_reader :executor, :thread
            attr_accessor :last_id, :reconnect_attempt

            def last_message_id
              ::SolidCable::Message.maximum(:id) || 0
            end

            def channels
              @channels ||= Concurrent::Map.new
            end

            def broadcast_messages
              channel_hashes = channels.keys
              return if channel_hashes.empty?

              ::SolidCable::Message.
                broadcastable(channel_hashes, last_id).each do |message|
                  should_broadcast_message = false
                  channels.compute_if_present(message.channel_hash) do |channel_last_id|
                    break if channel_last_id >= message.id

                    should_broadcast_message = true
                    message.id
                  end

                  broadcast(message) if should_broadcast_message
                  self.last_id = message.id
                end

              self.reconnect_attempt = 0
            end

            def broadcast(message)
              super(message.channel, message.payload)
            end

            def with_polling_volume
              if ::SolidCable.silence_polling? && ActiveRecord::Base.logger
                ActiveRecord::Base.logger.silence { yield }
              else
                yield
              end
            end

            def reconnect_attempts
              @reconnect_attempts ||= ::SolidCable.reconnect_attempts
            end

            def retry_connecting?
              self.reconnect_attempt += 1

              return false if reconnect_attempt > reconnect_attempts.size

              sleep_t = reconnect_attempts[reconnect_attempt - 1]

              interruptible { sleep(sleep_t) } if sleep_t > 0

              true
            end
        end
    end
  end
end
