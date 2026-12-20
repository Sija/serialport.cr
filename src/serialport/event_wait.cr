module SerialPort
  # :nodoc:
  struct EventWait
    # Discard cached descriptors when the owning event set changes or closes.
    def invalidate : Nil
      {% if flag?(:unix) %}
        @descriptors = nil
      {% end %}
    end

    def wait(set : LibSerialPort::EventSet*, timeout : Time::Span?) : Nil
      {% if flag?(:unix) %}
        # In 0.1.2 sp_wait truncates a sub-millisecond remainder after EINTR
        # to zero, then passes -1 (infinite) to poll. Use the same public
        # registrations but control the timeout ourselves.
        wait(set.value, timeout)
      {% else %}
        SerialPort.check! LibSerialPort.wait(set, Timeout.to_ms(timeout))
      {% end %}
    end

    {% if flag?(:unix) %}
      @descriptors : Slice(LibPoll::Descriptor)?

      def wait(fd : LibC::Int, mask : Event, timeout : Time::Span?) : Nil
        single = StaticArray[descriptor(fd, mask)]
        poll(single.to_slice, timeout)
      end

      private def wait(set : LibSerialPort::EventSet, timeout : Time::Span?) : Nil
        handles = set.handles.as(LibC::Int*)
        return wait(handles[0], set.masks[0], timeout) if set.count == 1

        # poll overwrites revents on every call; fd and events are inputs.
        descriptors = @descriptors ||= Slice(LibPoll::Descriptor).new(set.count.to_i) do |i|
          descriptor(handles[i], set.masks[i])
        end
        poll(descriptors, timeout)
      end

      private def descriptor(fd : LibC::Int, mask : Event) : LibPoll::Descriptor
        events = 0_i16
        events |= LibPoll::POLLIN if mask.rx_ready?
        events |= LibPoll::POLLOUT if mask.tx_ready?
        events |= LibPoll::POLLERR if mask.error?
        LibPoll::Descriptor.new(fd: fd, events: events)
      end

      private def poll(descriptors : Slice(LibPoll::Descriptor), timeout : Time::Span?) : Nil
        count = LibPoll::Count.new(descriptors.size)
        # A fresh sub-millisecond wait gets one poll tick, even if its
        # original duration is shorter than a clock query.
        deadline = Deadline.new(Math.max(timeout, 1.millisecond)) if timeout
        EventWait.poll_until_ready(deadline) do |ms|
          LibPoll.poll(descriptors, count, ms)
        end
      end

      def self.poll_ms(remaining : Time::Span) : Int32
        # Only positive remainders reach poll.
        Timeout.to_ms(Math.min(remaining, Int32::MAX.milliseconds)).to_i
      end

      def self.poll_until_ready(deadline, & : Int32 -> Int32) : Nil
        loop do
          if deadline
            return unless remaining = deadline.remaining?
            ms = poll_ms(remaining)
          else
            ms = -1
          end
          result = yield ms
          return if result.positive?
          if result.negative?
            error = Errno.value
            raise OSError.new(error.message, error.value) unless error == Errno::EINTR
          end
        end
      end
    {% end %}
  end
end
