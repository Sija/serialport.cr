module SerialPort
  # Largest finite timeout for reads and writes that wait for a byte count.
  MAX_TRANSFER_TIMEOUT = UInt32::MAX.milliseconds

  # Largest finite timeout for event waits and `Port#read_some`.
  # Windows reserves MAXDWORD for infinite waits and rejects it in the
  # COMMTIMEOUTS mode used by blocking_read_next.
  MAX_READINESS_TIMEOUT = {% if flag?(:win32) %}
                            MAX_TRANSFER_TIMEOUT - 1.millisecond
                          {% else %}
                            MAX_TRANSFER_TIMEOUT
                          {% end %}

  # :nodoc:
  module Timeout
    def self.validate!(timeout : Time::Span?, *, readiness : Bool = false) : Nil
      return unless timeout

      raise ::ArgumentError.new("Zero timeout") if timeout.zero?
      raise ::ArgumentError.new("Negative timeout") if timeout.negative?
      raise ::ArgumentError.new("Timeout exceeds UInt32 milliseconds") if timeout > MAX_TRANSFER_TIMEOUT

      {% if flag?(:win32) %}
        if readiness && timeout > MAX_READINESS_TIMEOUT
          raise ::ArgumentError.new("Timeout rounds to Windows MAXDWORD")
        end
      {% end %}
    end

    def self.readiness_ms(timeout : Time::Span?) : UInt32
      validate!(timeout, readiness: true)
      to_ms(timeout)
    end

    def self.transfer_ms(timeout : Time::Span?) : UInt32
      validate!(timeout)
      to_ms(timeout)
    end

    # Convert an already validated timeout at the native call boundary.
    def self.to_ms(timeout : Time::Span?) : UInt32
      return 0_u32 unless timeout

      # Native zero waits indefinitely, so round fractional milliseconds up.
      ms = timeout.to_i * 1000 + (timeout.nanoseconds + 999_999) // 1_000_000
      ms.to_u32
    end
  end
end
