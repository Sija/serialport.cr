module SerialPort
  # :nodoc:
  module EventWait
    {% if flag?(:unix) %}
      def self.wait(fd : LibC::Int, mask : Event, timeout : Time::Span?) : Nil
        single = StaticArray[descriptor(fd, mask)]
        wait(single.to_slice, timeout)
      end

      def self.wait_result(fd : LibC::Int, mask : Event, timeout : Time::Span?) : WaitStatus
        single = StaticArray[descriptor(fd, mask)]
        ready?(single.to_slice, timeout) ? status(single[0]) : WaitStatus::None
      end

      def self.descriptor(fd : LibC::Int, mask : Event) : LibPoll::Descriptor
        raise_invalid_descriptor! if fd.negative?

        events = 0_i16
        events |= LibPoll::POLLIN if mask.rx_ready?
        events |= LibPoll::POLLOUT if mask.tx_ready?
        events |= LibPoll::POLLERR if mask.error?

        LibPoll::Descriptor.new(fd: fd, events: events)
      end

      # In 0.1.2 sp_wait truncates a sub-millisecond remainder after EINTR
      # to zero, then passes -1 (infinite) to poll. Control that timeout here.
      # poll overwrites revents on every call; fd and events are inputs.
      def self.wait(descriptors : Array(LibPoll::Descriptor) | Slice(LibPoll::Descriptor), timeout : Time::Span?) : Nil
        ready?(descriptors, timeout)
      end

      # Only read descriptor status when this method reports readiness:
      # timeout can expire before poll is called, leaving old revents intact.
      def self.ready?(descriptors : Array(LibPoll::Descriptor) | Slice(LibPoll::Descriptor), timeout : Time::Span?) : Bool
        count = LibPoll::Count.new(descriptors.size)

        # A fresh sub-millisecond wait gets one poll tick, even if its
        # original duration is shorter than a clock query.
        deadline = Deadline.new(Math.max(timeout, 1.millisecond)) if timeout

        EventWait.poll_until_ready(deadline) do |ms|
          result = LibPoll.poll(descriptors, count, ms)
          if result.positive? && descriptors.any? { |entry| (entry.revents & LibPoll::POLLNVAL) != 0 }
            raise_invalid_descriptor!
          end
          result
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

      def self.poll_ms(remaining : Time::Span) : Int32
        # Only positive remainders reach poll.
        Timeout.to_ms(Math.min(remaining, Int32::MAX.milliseconds)).to_i
      end

      def self.poll_until_ready(deadline, & : Int32 -> Int32) : Bool
        loop do
          if deadline
            return false unless remaining = deadline.remaining?
            ms = poll_ms(remaining)
          else
            ms = -1
          end

          case result = yield ms
          when .positive?
            return true
          when .negative?
            error = Errno.value
            raise OSError.new(error.message, error.value) unless error == Errno::EINTR
          end
        end
      end
    {% else %}
      def self.wait(set : LibSerialPort::EventSet*, timeout : Time::Span?) : Nil
        SerialPort.check! LibSerialPort.wait(set, Timeout.to_ms(timeout))
      end
    {% end %}
  end
end
