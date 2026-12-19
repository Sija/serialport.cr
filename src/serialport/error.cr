module SerialPort
  class Error < ::Exception; end

  # An exact transfer timed out. Counts are in bytes, including for strings.
  class TransferTimeoutError < IO::TimeoutError
    enum Operation
      Read
      Write
    end

    getter operation : Operation
    getter transferred : Int32
    getter expected : Int32
    # Bytes received by an allocating read. Nil for writes and reads into a
    # caller-provided buffer. An empty slice indicates no bytes were received.
    getter partial : Bytes?

    delegate read?, write?, to: @operation

    # Number of bytes not transferred before the timeout.
    def remaining : Int32
      expected - transferred
    end

    def initialize(@operation : Operation, @transferred : Int32, @expected : Int32, @partial : Bytes? = nil)
      super("Timed out during #{operation.to_s.downcase}: transferred #{transferred} of #{expected} bytes")
    end
  end

  class ClosedError < Error; end

  class ConfigurationConflictError < Error; end

  # The wrapper cannot perform this operation. No native call was made.
  class UnsupportedOperationError < Error; end

  class NativeError < Error
    getter return_code : ReturnCode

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
    getter os_error_code : Int32

    def initialize(message : String, @os_error_code : Int32)
      super(ReturnCode::ErrFail, "#{message} (#{os_error_code})")
    end
  end
end
