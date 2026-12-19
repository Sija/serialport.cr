module SerialPort
  class Port
    # :nodoc:
    BINARY_TYPES = {
      Int8, UInt8, Int16, UInt16, Int32, UInt32, Int64, UInt64,
      Int128, UInt128, Float32, Float64,
    }

    {% for type in BINARY_TYPES %}
      # Reads one fixed-width number in the specified byte order. A short read
      # raises a transfer failure with the received prefix in `partial`.
      def read_bytes(type : {{ type }}.class, format : IO::ByteFormat, timeout : Time::Span? = nil) : {{ type }}
        raw = uninitialized UInt8[sizeof({{ type }})]
        buffer = raw.to_slice
        read_exactly_into(buffer, timeout) { |count| buffer[0, count] }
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
      read_bytes(UInt8, IO::ByteFormat::SystemEndian, timeout)
    end

    # Reads one byte, returning nil if a finite timeout expires without data.
    # An unexpected short indefinite read raises `IncompleteTransferError`.
    def read_byte?(timeout : Time::Span? = nil) : UInt8?
      buffer = StaticArray[0_u8]
      count = read_up_to(buffer.to_slice, timeout)
      return buffer[0] if count == 1
      return if timeout
      raise_transfer_failure(:read, count, 1, timeout, buffer.to_slice[0, count])
    end

    # Reads one byte immediately, or returns nil when none is available.
    def read_byte_nonblock : UInt8?
      buffer = StaticArray[0_u8]
      buffer[0] if read_nonblock(buffer.to_slice).positive?
    end

    # Writes one byte, raising `TransferTimeoutError` on timeout.
    # Use `drain` to wait for transmission.
    def write_byte(byte : UInt8, timeout : Time::Span? = nil) : Nil
      write_bytes(byte, IO::ByteFormat::SystemEndian, timeout)
    end
  end
end
