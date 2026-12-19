module SerialPort
  # :nodoc:
  module Timeout
    def self.readiness_milliseconds(timeout : Time::Span?) : UInt32
      ms = milliseconds(timeout)
      {% if flag?(:win32) %}
        # MAXDWORD means INFINITE for event waits and is invalid for
        # the special COMMTIMEOUTS mode used by blocking_read_next.
        raise ::ArgumentError.new("Timeout rounds to Windows MAXDWORD") if ms == UInt32::MAX
      {% end %}
      ms
    end

    def self.milliseconds(timeout : Time::Span?) : UInt32
      return 0_u32 unless timeout
      raise ::ArgumentError.new("Zero timeout") if timeout.zero?
      raise ::ArgumentError.new("Negative timeout") if timeout.negative?
      # Native zero waits indefinitely, so round fractional milliseconds up.
      ms = timeout.total_milliseconds.ceil
      raise ::ArgumentError.new("Timeout exceeds UInt32 milliseconds") if ms > UInt32::MAX
      ms.to_u32
    end
  end
end
