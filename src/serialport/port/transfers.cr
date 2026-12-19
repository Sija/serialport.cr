module SerialPort
  class Port
    # Fills *buffer*, returning its byte count. Raises `IO::TimeoutError` on
    # timeout; any bytes already received remain in the buffer. A nil timeout
    # waits indefinitely. This operation blocks the calling thread.
    def read_fully(buffer : Bytes, timeout : Time::Span? = nil) : Int32
      raise ::ArgumentError.new("Read-only buffer") if !buffer.empty? && buffer.read_only?
      transfer_fully(buffer, timeout, "read") do |remaining, budget|
        read_up_to(remaining, budget)
      end
    end

    # Writes all of *data*, returning its byte count. Raises `IO::TimeoutError`
    # on timeout; some bytes may already have been accepted for transmission.
    # A nil timeout waits indefinitely. This operation blocks the calling
    # thread and does not guarantee physical transmission (see `drain`).
    def write_fully(data : String | Bytes, timeout : Time::Span? = nil) : Int32
      transfer_fully(data.to_slice, timeout, "write") do |remaining, budget|
        write_up_to(remaining, budget)
      end
    end

    private def transfer_fully(buffer : Bytes, timeout : Time::Span?, operation : String, & : Bytes, Time::Span? -> Int32) : Int32
      timeout_ms = Timeout.milliseconds(timeout)
      return 0 if buffer.empty?
      check_open!
      deadline = Time.instant + timeout_ms.milliseconds if timeout
      transferred = 0

      while transferred < buffer.size
        budget = deadline - Time.instant if deadline
        break if budget && !budget.positive?

        count = yield buffer[transferred..], budget
        if count.zero?
          break if deadline
          raise IO::Error.new("No progress during #{operation}: transferred #{transferred} of #{buffer.size} bytes")
        end
        transferred += count
      end

      unless transferred == buffer.size
        raise IO::TimeoutError.new("Timed out during #{operation}: transferred #{transferred} of #{buffer.size} bytes")
      end
      transferred
    end
  end
end
