module SerialPort
  # A shared time budget measured using the monotonic clock.
  # Use `remaining` before each operation to avoid restarting the full timeout.
  # Individual transfers still enforce their native timeout range.
  struct Deadline
    def initialize(@duration : Time::Span)
      raise ::ArgumentError.new("Deadline duration must be positive") unless @duration.positive?
      # Keep the start and duration separate so large spans cannot overflow
      # when added to a monotonic timestamp.
      @start = Time.instant
    end

    # Returns the positive time left, or raises `DeadlineExceededError` on expiration.
    def remaining : Time::Span
      remaining? || raise DeadlineExceededError.new("Deadline exceeded")
    end

    # Returns the time left, or nil on expiration.
    # For inspection only: use `remaining` when passing a timeout to a serial
    # operation, since a nil timeout means waiting indefinitely.
    def remaining? : Time::Span?
      duration = @duration - @start.elapsed
      duration if duration.positive?
    end

    # Whether the time budget has expired.
    def expired? : Bool
      remaining?.nil?
    end
  end
end
