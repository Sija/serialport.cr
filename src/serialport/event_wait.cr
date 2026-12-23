module SerialPort
  # :nodoc:
  module EventWait
    {% if flag?(:unix) %}
      # How long error-only watches stay out of a wait after a wakeup that
      # found nothing. On macOS and the BSDs, data arriving on a tty wakes an
      # error-only watch, which would otherwise wake the wait for each arrival.
      ERROR_QUIET_INTERVAL = 10.milliseconds

      # Waits for *mask* on the borrowed descriptor, reusing the poller of the
      # owner's port. The block runs after every wakeup, before polling again,
      # to reject a replaced connection.
      def self.wait(fd : LibC::Int, mask : Event, timeout : Time::Span?, owner : Readiness::Owner, & : ->) : Nil
        single = StaticArray[descriptor(fd, mask)]
        wait(single.to_slice, StaticArray[owner], timeout, owner.port.readiness_slot) { yield }
      end

      def self.wait_result(fd : LibC::Int, mask : Event, timeout : Time::Span?, owner : Readiness::Owner, & : ->) : WaitStatus
        single = StaticArray[descriptor(fd, mask)]
        descriptors = single.to_slice
        count = poll_count(descriptors, StaticArray[owner], timeout, owner.port.readiness_slot) { yield }
        each_ready(descriptors, count) do |entry|
          return status(entry)
        end
        WaitStatus::None
      end

      # Polls the descriptor once without waiting and returns its status.
      def self.poll_status(fd : LibC::Int, mask : Event) : WaitStatus
        single = StaticArray[descriptor(fd, mask)]
        descriptors = single.to_slice
        each_ready(descriptors, poll_now(descriptors)) do |entry|
          return status(entry)
        end
        WaitStatus::None
      end

      def self.descriptor(fd : LibC::Int, mask : Event) : LibPoll::Descriptor
        raise_invalid_descriptor! if fd.negative?

        events = 0_i16
        events |= LibPoll::POLLIN if mask.rx_ready?
        events |= LibPoll::POLLOUT if mask.tx_ready?
        events |= LibPoll::POLLERR if mask.error?

        LibPoll::Descriptor.new(fd: fd, events: events)
      end

      # *owners* holds the owner of each descriptor, by index, so closing
      # that owner can cancel the wait. *slot* keeps the poller between waits.
      def self.wait(descriptors : Array(LibPoll::Descriptor) | Slice(LibPoll::Descriptor), owners : Indexable(Readiness::Owner), timeout : Time::Span?, slot : Readiness::Slot? = nil, & : ->) : Nil
        each_ready(descriptors, poll_count(descriptors, owners, timeout, slot) { yield }) { }
      end

      # Returns the number of ready descriptors, or zero on timeout.
      #
      # Each poll is nonblocking. Between polls only the calling fiber is
      # suspended, until a descriptor may be ready, so other fibers keep
      # running. poll overwrites revents on every call; fd and events are inputs.
      #
      # On macOS, polling a descriptor that is not ready right before
      # suspending delays the next wakeup through the event loop by about
      # 12 µs. Readiness watches are level-triggered, so the first check
      # suspends instead and a ready descriptor ends that wait at once.
      # Polling fallbacks sleep, so their waits poll first.
      def self.poll_count(descriptors : Array(LibPoll::Descriptor) | Slice(LibPoll::Descriptor), owners : Indexable(Readiness::Owner), timeout : Time::Span?, slot : Readiness::Slot? = nil, & : ->) : Int32
        # Convert once. The budget starts after setup and rounds up to whole
        # milliseconds, so a sub-millisecond wait still gets one tick.
        deadline = Deadline.new(Timeout.to_ms(timeout).milliseconds) if timeout
        targets = targets_for(descriptors, owners)
        quiet_targets = nil
        error_only = targets.any?(&.interest.error?)
        polled = !Readiness.watchable?(targets)
        woke = false
        quiet_until = nil

        loop do
          if polled
            count = poll_now(descriptors)
            return count if count.positive?

            # A wakeup that found nothing may come from an error-only watch.
            quiet_until = Time.instant + ERROR_QUIET_INTERVAL if woke && error_only
          end

          remaining = deadline.try(&.remaining?)
          return polled ? 0 : poll_now(descriptors) if deadline && remaining.nil?

          quiet = quiet_until.try { |instant| instant - Time.instant }.try { |span| span if span.positive? }
          waited = quiet ? (quiet_targets ||= targets.reject(&.interest.error?)) : targets
          woke = suspend(waited, remaining, slot, quiet)
          polled = true
          yield
        end
      end

      def self.poll_now(descriptors : Array(LibPoll::Descriptor) | Slice(LibPoll::Descriptor)) : Int32
        count = LibPoll::Count.new(descriptors.size)
        loop do
          result = LibPoll.poll(descriptors, count, 0)
          return result unless result.negative?

          error = Errno.value
          raise OSError.new(error.message, error.value) unless error == Errno::EINTR
        end
      end

      # Targets for a wait on *descriptors*; descriptors with no readiness
      # direction are watched for errors and hangups.
      private def self.targets_for(descriptors, owners : Indexable(Readiness::Owner)) : Array(Readiness::Target)
        targets = Array(Readiness::Target).new(descriptors.size)
        descriptors.each_with_index do |entry, index|
          read = (entry.events & LibPoll::POLLIN) != 0
          write = (entry.events & LibPoll::POLLOUT) != 0
          targets << Readiness::Target.new(entry.fd, :read, owners[index]) if read
          targets << Readiness::Target.new(entry.fd, :write, owners[index]) if write
          targets << Readiness::Target.new(entry.fd, :error, owners[index]) unless read || write
        end
        targets
      end

      # Returns `false` if the wait ended without any event. For *quiet*,
      # *targets* leave out error-only watches and the wait ends after it
      # at most.
      private def self.suspend(targets : Array(Readiness::Target), timeout : Time::Span?, slot : Readiness::Slot?, quiet : Time::Span?) : Bool
        if quiet
          timeout = timeout ? Math.min(timeout, quiet) : quiet
          if targets.empty?
            sleep(timeout)
            return false
          end
        end
        Readiness.wait_any(targets, timeout, slot)
      end

      # Only consume the descriptors reported by this poll.
      def self.each_ready(descriptors, remaining : Int32, &) : Nil
        return if remaining.zero?

        descriptors.each_with_index do |entry, index|
          next if entry.revents.zero?
          raise_invalid_descriptor! if (entry.revents & LibPoll::POLLNVAL) != 0

          yield entry, index

          remaining -= 1
          return if remaining.zero?
        end
      end

      def self.status(entry : LibPoll::Descriptor) : WaitStatus
        status = WaitStatus::None
        status |= WaitStatus::RxReady if (entry.revents & LibPoll::POLLIN) != 0
        status |= WaitStatus::TxReady if (entry.revents & LibPoll::POLLOUT) != 0
        status |= WaitStatus::Error if (entry.revents & LibPoll::POLLERR) != 0
        status |= WaitStatus::Hangup if (entry.revents & LibPoll::POLLHUP) != 0
        status
      end

      private def self.raise_invalid_descriptor! : NoReturn
        error = Errno::EBADF
        raise OSError.new(error.message, error.value)
      end
    {% else %}
      def self.wait(set : LibSerialPort::EventSet*, timeout : Time::Span?) : Nil
        SerialPort.check! LibSerialPort.wait(set, Timeout.to_ms(timeout))
      end
    {% end %}
  end
end
