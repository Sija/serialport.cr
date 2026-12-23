module SerialPort
  # Rescue port errors, exact-transfer failures and expired deadlines together, without catching
  # unrelated exceptions. A union alias would widen to their common base.
  module Failure
  end

  class Error < ::Exception
    include Failure
  end

  # Shared progress for short exact transfers. Counts are in bytes, even for strings.
  module TransferFailure
    include Failure

    enum Operation
      Read
      Write
    end

    # Whether the incomplete transfer was a read or a write.
    getter operation : Operation

    # Bytes received or accepted before failure. Acceptance does not imply transmission.
    getter transferred : Int32

    # Original number of bytes requested, even when writing a string.
    getter expected : Int32

    # An independent copy of the received prefix in wire order for allocating
    # and typed reads. An empty slice means no bytes arrived. For writes and
    # reads into caller-provided buffers this is `nil`.
    getter partial : Bytes?

    delegate read?, write?, to: @operation

    # Whether any bytes were transferred, even when no partial slice is available.
    def progress? : Bool
      transferred.positive?
    end

    # Number of bytes not transferred.
    def remaining : Int32
      expected - transferred
    end

    # *cause* is the error that cut the transfer short, if any.
    def initialize(@operation : Operation, @transferred : Int32, @expected : Int32, partial : Bytes? = nil, cause : ::Exception? = nil)
      validate_progress!(partial)
      # A received prefix can alias a much larger or reusable buffer.
      @partial = partial.try(&.dup)

      super "#{failure_prefix} #{operation.to_s.downcase}: " \
            "transferred #{transferred} of #{expected} bytes", cause
    end

    private def validate_progress!(partial : Bytes?) : Nil
      raise ::ArgumentError.new("Invalid transfer operation") unless Operation.valid?(operation)
      raise ::ArgumentError.new("Expected byte count must be positive") unless expected.positive?

      if transferred.negative? || transferred >= expected
        raise ::ArgumentError.new("Transferred byte count must be nonnegative and less than expected")
      end

      if partial
        raise ::ArgumentError.new("Write failures cannot include partial read data") if operation.write?
        raise ::ArgumentError.new("Partial byte count must match transferred count") unless partial.size == transferred
      end
    end
  end

  # A shared deadline expired before another operation could begin.
  class DeadlineExceededError < IO::TimeoutError
    include Failure

    # The original time budget.
    getter duration : Time::Span

    # Elapsed time at the moment expiration was detected.
    getter elapsed : Time::Span

    def initialize(@duration : Time::Span, @elapsed : Time::Span)
      raise ::ArgumentError.new("Deadline duration must be positive") unless duration.positive?
      raise ::ArgumentError.new("Elapsed time must meet or exceed deadline duration") if elapsed < duration

      super("Deadline exceeded")
    end
  end

  # An exact transfer timed out.
  class TransferTimeoutError < IO::TimeoutError
    include TransferFailure

    private def failure_prefix
      "Timed out during"
    end
  end

  # An exact transfer returned fewer bytes than requested: an indefinite
  # transfer ended early, or an error cut a transfer short (then `cause`).
  class IncompleteTransferError < IO::Error
    include TransferFailure

    private def failure_prefix
      "Incomplete"
    end
  end

  # An operation incompatible with the current port, configuration or event set state.
  class InvalidStateError < Error
  end

  class ClosedError < InvalidStateError
  end

  class ConfigurationConflictError < InvalidStateError
  end

  # The wrapper cannot perform this operation. No transfer was attempted.
  class UnsupportedOperationError < Error
  end

  class NativeError < Error
    # The libserialport result code, distinct from an operating system error code.
    getter return_code : ReturnCode

    protected def self.from_return_code(rc : ReturnCode) : NativeError
      case rc
      when .err_arg?
        InvalidArgumentError.new
      when .err_supp?
        NotSupportedError.new
      when .err_mem?
        MemoryAllocationError.new
      when .err_fail?
        OSError.from_last_error
      else
        NativeError.new(rc)
      end
    end

    def initialize(@return_code : ReturnCode, message : String = "libserialport error #{return_code.value}")
      super(message)
    end
  end

  class InvalidArgumentError < NativeError
    def initialize
      super(ReturnCode::ErrArg, "Invalid argument to libserialport")
    end
  end

  class NotSupportedError < NativeError
    def initialize
      super(ReturnCode::ErrSupp, "Serial port operation is unsupported")
    end
  end

  class MemoryAllocationError < NativeError
    def initialize
      super(ReturnCode::ErrMem, "libserialport memory allocation failed")
    end
  end

  class OSError < NativeError
    # The platform-specific error code captured immediately after the native failure.
    getter os_error_code : Int32

    # Capture the OS error immediately after a native failure.
    protected def self.from_last_error : self
      code = LibSerialPort.last_error_code
      ptr = LibSerialPort.last_error_message

      return new("Unknown OS error", code) if ptr.null?

      begin
        new(String.new(ptr), code)
      ensure
        LibSerialPort.free_error_message(ptr)
      end
    end

    def initialize(message : String, @os_error_code : Int32)
      super(ReturnCode::ErrFail, "#{message} (#{os_error_code})")
    end
  end
end
