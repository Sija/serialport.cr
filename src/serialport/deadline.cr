module SerialPort
  # A shared time budget measured using the monotonic clock.
  # Use `remaining` before each operation to avoid restarting the full timeout.
  # Individual transfers still enforce their native timeout range.
  struct Deadline
    # The original time budget.
    getter duration : Time::Span

    def initialize(@duration : Time::Span)
      raise ::ArgumentError.new("Deadline duration must be positive") unless @duration.positive?
      # Keep the start and duration separate so large spans cannot overflow
      # when added to a monotonic timestamp.
      @start = Time.instant
    end

    # Time elapsed since creation, even after the time budget has expired.
    def elapsed : Time::Span
      @start.elapsed
    end

    # Returns the positive time left, or raises `DeadlineExceededError` on expiration.
    def remaining : Time::Span
      elapsed = self.elapsed
      positive_remaining?(elapsed) || raise DeadlineExceededError.new(duration, elapsed)
    end

    # Returns the lesser of the remaining budget and a positive per-operation
    # limit. Like `remaining`, raises `DeadlineExceededError` on expiration.
    def remaining(max : Time::Span) : Time::Span
      check_limit!(max)
      Math.min(remaining, max)
    end

    # Returns the time left, or nil on expiration.
    # For inspection only: use `remaining` when passing a timeout to a serial
    # operation, since a nil timeout means waiting indefinitely.
    def remaining? : Time::Span?
      positive_remaining?(elapsed)
    end

    # Returns the limited time left, or nil on expiration.
    # For inspection only, like `remaining?` without a limit.
    def remaining?(max : Time::Span) : Time::Span?
      check_limit!(max)
      remaining?.try { |left| Math.min(left, max) }
    end

    # Whether the time budget has expired.
    def expired? : Bool
      remaining?.nil?
    end

    # Shows the budget and its remaining time, or expiration if exhausted.
    def inspect(io : IO) : Nil
      io << "#<" << self.class << " duration=" << duration
      if left = remaining?
        io << " remaining=" << left
      else
        io << " expired=true"
      end
      io << '>'
    end

    private def positive_remaining?(elapsed : Time::Span) : Time::Span?
      left = duration - elapsed
      left if left.positive?
    end

    private def check_limit!(max : Time::Span) : Nil
      raise ::ArgumentError.new("Deadline limit must be positive") unless max.positive?
    end
  end
end
