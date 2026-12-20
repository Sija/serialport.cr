module SerialPort
  # Rescue port errors, exact-transfer failures and expired deadlines together, without catching
  # unrelated exceptions. A union alias would widen to their common base.
  module Failure; end

  class Error < ::Exception
    include Failure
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

  # An operation incompatible with the current port, configuration or event set state.
  class InvalidStateError < Error; end

  class ClosedError < InvalidStateError; end

  class ConfigurationConflictError < InvalidStateError; end

  # The wrapper cannot perform this operation. No transfer was attempted.
  class UnsupportedOperationError < Error; end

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
