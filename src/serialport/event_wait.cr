module SerialPort
  # :nodoc:
  module EventWait
    def self.wait(set : LibSerialPort::EventSet*, timeout : Time::Span?) : Nil
      {% if flag?(:unix) %}
        # In 0.1.2 sp_wait truncates a sub-millisecond remainder after EINTR
        # to zero, then passes -1 (infinite) to poll. Use the same public
        # registrations but control the finite timeout ourselves.
        return wait_finite(set.value, timeout) if timeout
      {% end %}
      SerialPort.check! LibSerialPort.wait(set, Timeout.to_ms(timeout))
    end

    {% if flag?(:unix) %}
      private lib LibPoll
        {% if flag?(:linux) && !flag?(:android) %}
          alias Count = LibC::ULong
        {% else %}
          alias Count = LibC::UInt
        {% end %}

        struct Descriptor
          fd : LibC::Int
          events : LibC::Short
          revents : LibC::Short
        end

        POLLIN  = 0x01_i16
        POLLOUT = 0x04_i16
        POLLERR = 0x08_i16

        fun poll(fds : Descriptor*, count : Count, timeout : LibC::Int) : LibC::Int
      end

      private def self.wait_finite(set : LibSerialPort::EventSet, timeout : Time::Span) : Nil
        handles = set.handles.as(LibC::Int*)
        descriptors = Slice(LibPoll::Descriptor).new(set.count.to_i) do |i|
          mask = set.masks[i]
          events = 0_i16
          events |= LibPoll::POLLIN if mask.rx_ready?
          events |= LibPoll::POLLOUT if mask.tx_ready?
          events |= LibPoll::POLLERR if mask.error?
          LibPoll::Descriptor.new(fd: handles[i], events: events)
        end
        poll_until_ready(timeout) do |ms|
          LibPoll.poll(descriptors, LibPoll::Count.new(set.count), ms)
        end
      end

      def self.poll_ms(remaining : Time::Span) : Int32
        Timeout.transfer_ms(Math.min(remaining, Int32::MAX.milliseconds)).to_i
      end

      def self.poll_until_ready(timeout : Time::Span, & : Int32 -> Int32) : Nil
        deadline = Deadline.new(timeout)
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
