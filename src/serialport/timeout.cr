module SerialPort
  # :nodoc:
  module Timeout
    def self.wait_milliseconds(timeout : Time::Span) : UInt32
      ms = milliseconds(timeout)
      {% if flag?(:win32) %}
        # WaitForMultipleObjects reserves DWORD_MAX for INFINITE.
        raise ::ArgumentError.new("Event timeout rounds to INFINITE") if ms == UInt32::MAX
      {% end %}
      ms
    end

    def self.milliseconds(timeout : Time::Span) : UInt32
      raise ::ArgumentError.new("Negative timeout") if timeout.negative?
      # Native zero waits indefinitely, so round fractional milliseconds up.
      ms = timeout.total_milliseconds.ceil
      raise ::ArgumentError.new("Timeout exceeds UInt32 milliseconds") if ms > UInt32::MAX
      ms.to_u32
    end
  end
end
