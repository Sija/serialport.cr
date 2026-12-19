module SerialPort
  # :nodoc:
  module Timeout
    # For event waits and read_some, which waits for input rather than a full buffer.
    def self.readiness_ms(timeout : Time::Span?) : UInt32
      ms = transfer_ms(timeout)
      {% if flag?(:win32) %}
        # MAXDWORD means INFINITE for event waits and is invalid for
        # the special COMMTIMEOUTS mode used by blocking_read_next.
        raise ::ArgumentError.new("Timeout rounds to Windows MAXDWORD") if ms == UInt32::MAX
      {% end %}
      ms
    end

    # For read_up_to and write_up_to, which wait for the requested byte count.
    # A nil timeout becomes the native infinite-wait sentinel.
    def self.transfer_ms(timeout : Time::Span?) : UInt32
      return 0_u32 unless timeout
      raise ::ArgumentError.new("Zero timeout") if timeout.zero?
      raise ::ArgumentError.new("Negative timeout") if timeout.negative?
      # Check the span before multiplying seconds to avoid overflowing Int64.
      raise ::ArgumentError.new("Timeout exceeds UInt32 milliseconds") if timeout > UInt32::MAX.milliseconds

      # Native zero waits indefinitely, so round fractional milliseconds up.
      ms = timeout.to_i * 1000 + (timeout.nanoseconds + 999_999) // 1_000_000
      ms.to_u32
    end
  end
end
