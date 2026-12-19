module SerialPort
  class Port
    # Blocks until *count* bytes are received or the timeout expires. A timeout
    # raises `TransferTimeoutError` with the received bytes in its `partial`
    # property.
    def read_fully(count : Int32, timeout : Time::Span? = nil) : Bytes
      data = read_up_to(count, timeout)
      check_transfer(:read, data.size, count, timeout, data)
      data
    end

    # Blocks until *buffer* is full or the timeout expires. A timeout raises
    # `TransferTimeoutError`; bytes already received remain in *buffer*.
    def read_fully(buffer : Bytes, timeout : Time::Span? = nil) : Int32
      check_transfer(:read, read_up_to(buffer, timeout), buffer.size, timeout)
    end

    # Blocks until all bytes are accepted or the timeout expires. A timeout
    # raises `TransferTimeoutError`. Use `drain` to wait for transmission.
    def write_fully(data : String | Bytes, timeout : Time::Span? = nil) : Int32
      check_transfer(:write, write_up_to(data, timeout), data.bytesize, timeout)
    end

    # Reads one byte, raising `TransferTimeoutError` on timeout.
    def read_byte(timeout : Time::Span? = nil) : UInt8
      byte = 0_u8
      read_fully(Bytes.new(pointerof(byte), 1), timeout)
      byte
    end

    # Reads one byte immediately, or returns nil when none is available.
    def read_byte_nonblock : UInt8?
      byte = 0_u8
      byte if read_nonblock(Bytes.new(pointerof(byte), 1)).positive?
    end

    # Writes one byte, raising `TransferTimeoutError` on timeout.
    # Use `drain` to wait for transmission.
    def write_byte(byte : UInt8, timeout : Time::Span? = nil) : Nil
      write_fully(Bytes.new(pointerof(byte), 1), timeout)
    end

    # A short blocking transfer already exhausted the native timeout.
    private def check_transfer(operation : TransferTimeoutError::Operation, transferred : Int32, expected : Int32, timeout : Time::Span?, partial : Bytes? = nil) : Int32
      return transferred if transferred == expected
      # The received slice may refer to a much larger allocation. Retain only
      # the bytes actually received when an allocating read fails.
      raise TransferTimeoutError.new(operation, transferred, expected, partial.try(&.dup)) if timeout
      raise IO::Error.new("Incomplete #{operation.to_s.downcase}: transferred #{transferred} of #{expected} bytes")
    end
  end
end
