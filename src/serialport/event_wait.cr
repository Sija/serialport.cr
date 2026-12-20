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
        # registrations but control the finite timeout ourselves.
        return wait_finite(set.value, timeout) if timeout
      {% end %}
      SerialPort.check! LibSerialPort.wait(set, Timeout.to_ms(timeout))
    end

    {% if flag?(:unix) %}
      @descriptors : Slice(LibPoll::Descriptor)?

      def wait(fd : LibC::Int, mask : Event, timeout : Time::Span) : Nil
        single = StaticArray[descriptor(fd, mask)]
        poll(single.to_slice, timeout)
      end

      private def wait_finite(set : LibSerialPort::EventSet, timeout : Time::Span) : Nil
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

      private def poll(descriptors : Slice(LibPoll::Descriptor), timeout : Time::Span) : Nil
        count = LibPoll::Count.new(descriptors.size)
        EventWait.poll_until_ready(timeout) do |ms|
          LibPoll.poll(descriptors, count, ms)
        end
      end

      def self.poll_ms(remaining : Time::Span) : Int32
        # Only the validated initial budget and positive remainders reach poll.
        Timeout.to_ms(Math.min(remaining, Int32::MAX.milliseconds)).to_i
      end

      def self.poll_until_ready(timeout : Time::Span, *, deadline = Deadline.new(timeout), & : Int32 -> Int32) : Nil
        remaining = timeout
        loop do
          result = yield poll_ms(remaining)
          return if result.positive?
          if result.negative?
            error = Errno.value
            raise OSError.new(error.message, error.value) unless error == Errno::EINTR
          end
          remaining = deadline.remaining? || return
        end
      end
    {% end %}
  end
end
