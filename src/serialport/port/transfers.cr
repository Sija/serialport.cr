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
      read_exactly_into(buffer, timeout, retain_partial: false)
    end

    # Blocks until all bytes are accepted or the timeout expires. A timeout
    # raises `TransferTimeoutError`. Use `drain` to wait for transmission.
    def write_fully(data : String | Bytes, timeout : Time::Span? = nil) : Int32
      check_transfer(:write, write_up_to(data, timeout), data.bytesize, timeout)
    end

    {% for type in [Int8, UInt8, Int16, UInt16, Int32, UInt32, Int64, UInt64, Int128, UInt128, Float32, Float64] %}
      # Reads one fixed-width number in the specified byte order. A short read
      # raises a transfer failure with the received prefix in `partial`.
      def read_bytes(type : {{ type }}.class, format : IO::ByteFormat, timeout : Time::Span? = nil) : {{ type }}
        raw = uninitialized UInt8[sizeof({{ type }})]
        buffer = raw.to_slice
        read_exactly_into(buffer, timeout, retain_partial: true)
        format.decode(type, buffer)
      end

      # Encodes one fixed-width number in the specified byte order and writes
      # all its bytes. Use `drain` to wait for transmission.
      def write_bytes(value : {{ type }}, format : IO::ByteFormat, timeout : Time::Span? = nil) : Nil
        raw = StaticArray(UInt8, sizeof({{ type }})).new(0_u8)
        format.encode(value, raw.to_slice)
        write_fully(raw.to_slice, timeout)
      end
    {% end %}

    # Reads one byte, raising `TransferTimeoutError` on timeout.
    def read_byte(timeout : Time::Span? = nil) : UInt8
      buffer = StaticArray[0_u8]
      read_exactly_into(buffer.to_slice, timeout, retain_partial: true)
      buffer[0]
    end

    # Reads one byte immediately, or returns nil when none is available.
    def read_byte_nonblock : UInt8?
      buffer = StaticArray[0_u8]
      buffer[0] if read_nonblock(buffer.to_slice).positive?
    end

    # Writes one byte, raising `TransferTimeoutError` on timeout.
    # Use `drain` to wait for transmission.
    def write_byte(byte : UInt8, timeout : Time::Span? = nil) : Nil
      buffer = StaticArray[byte]
      write_fully(buffer.to_slice, timeout)
    end

    # Reads currently queued input without waiting for more bytes. The queue
    # size is a snapshot; the result may contain fewer bytes. Pass *max* to
    # limit the allocation, or zero to return an empty slice without I/O.
    def read_available(max : Int32? = nil) : Bytes
      if max
        raise ::ArgumentError.new("Negative byte limit") if max.negative?
        return Bytes.empty if max.zero?
      end

      count = bytes_available
      count = Math.min(count, max) if max
      return Bytes.empty if count.zero?
      read_nonblock(count)
    end

    # Retain the received prefix only when the caller does not own the buffer.
    private def read_exactly_into(buffer : Bytes, timeout : Time::Span?, *, retain_partial : Bool) : Int32
      count = read_up_to(buffer, timeout)
      return count if count == buffer.size
      partial = buffer[0, count] if retain_partial
      check_transfer(:read, count, buffer.size, timeout, partial)
    end

    # Never retry a short exact transfer; only a finite wait can time out.
    private def check_transfer(operation : TransferFailure::Operation, transferred : Int32, expected : Int32, timeout : Time::Span?, partial : Bytes? = nil) : Int32
      return transferred if transferred == expected
      raise TransferTimeoutError.new(operation: operation, transferred: transferred, expected: expected, partial: partial) if timeout
      raise IncompleteTransferError.new(operation: operation, transferred: transferred, expected: expected, partial: partial)
    end
  end
end
