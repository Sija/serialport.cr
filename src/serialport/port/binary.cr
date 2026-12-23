module SerialPort
  class Port
    # :nodoc:
    BINARY_TYPES = {
      Int8, UInt8, Int16, UInt16, Int32, UInt32, Int64, UInt64, Int128, UInt128,
      Float32, Float64,
    }

    {% for type in BINARY_TYPES %}
      # Reads one fixed-width number in the specified byte order. A short read
      # raises a transfer failure with the received prefix in `partial`.
      def read_bytes(type : {{ type }}.class, format : IO::ByteFormat, timeout : Time::Span? = nil) : {{ type }}
        read_bytes?(type, format, timeout) ||
          raise_transfer_failure(:read, 0, sizeof({{ type }}), timeout, Bytes.empty)
      end

      # Reads one fixed-width number, returning nil if a finite timeout expires
      # without data. Partial input raises a transfer failure with the received
      # prefix in `partial`. A short indefinite read raises `IncompleteTransferError`.
      # Raises `ArgumentError` if a custom decoder returns a value of another
      # type after the transfer succeeds.
      def read_bytes?(type : {{ type }}.class, format : IO::ByteFormat, timeout : Time::Span? = nil) : {{ type }}?
        raw = uninitialized UInt8[sizeof({{ type }})]
        buffer = raw.to_slice
        return unless read_exactly_into?(buffer, timeout) { |count| buffer[0, count] }

        value = format.decode(type, buffer)
        unless value.is_a?({{ type }})
          raise ::ArgumentError.new("Decoder for #{type} returned #{value.class}; expected #{type}")
        end
        value
      end

      # Encodes one fixed-width number in the specified byte order and writes
      # all its bytes. Use `drain` to wait for transmission.
      def write_bytes(value : {{ type }}, format : IO::ByteFormat, timeout : Time::Span? = nil) : Nil
        unless write_bytes?(value, format, timeout)
          raise_transfer_failure(:write, 0, sizeof({{ type }}), timeout)
        end
      end

      # Encodes and writes one fixed-width number. Returns false only if a finite
      # timeout expires before any bytes are accepted. A partial write raises
      # `TransferTimeoutError`, and a short indefinite write raises
      # `IncompleteTransferError`. Use `drain` to wait for transmission.
      def write_bytes?(value : {{ type }}, format : IO::ByteFormat, timeout : Time::Span? = nil) : Bool
        # A custom encoder can raise or reenter the port. Validate before
        # invoking it and never send the result on a replacement connection.
        Timeout.validate!(timeout)
        check_writable!

        raw = StaticArray(UInt8, sizeof({{ type }})).new(0_u8)
        buffer = raw.to_slice

        on_same_connection("encoding bytes for writing") do
          format.encode(value, buffer)
        end
        write_fully?(buffer, timeout)
      end
    {% end %}

    # Reads one byte, raising `TransferTimeoutError` on timeout.
    def read_byte(timeout : Time::Span? = nil) : UInt8
      read_byte?(timeout) ||
        raise_transfer_failure(:read, 0, 1, timeout, Bytes.empty)
    end

    # Reads one byte, returning nil if a finite timeout expires without data.
    # An unexpected short indefinite read raises `IncompleteTransferError`.
    def read_byte?(timeout : Time::Span? = nil) : UInt8?
      raw = StaticArray[0_u8]
      buffer = raw.to_slice
      return unless read_exactly_into?(buffer, timeout) { |count| buffer[0, count] }
      raw[0]
    end

    # Reads one byte immediately, or returns nil when none is available.
    def read_byte_nonblock : UInt8?
      buffer = StaticArray[0_u8]
      buffer[0] if read_nonblock(buffer.to_slice).positive?
    end

    # Writes one byte, raising `TransferTimeoutError` on timeout.
    # Use `drain` to wait for transmission.
    def write_byte(byte : UInt8, timeout : Time::Span? = nil) : Nil
      unless write_byte?(byte, timeout)
        raise_transfer_failure(:write, 0, 1, timeout)
      end
    end

    # Writes one byte, returning false if a finite timeout expires without
    # accepting it. A short indefinite write raises `IncompleteTransferError`.
    # Use `drain` to wait for transmission.
    def write_byte?(byte : UInt8, timeout : Time::Span? = nil) : Bool
      # Preserve validation before dispatching to an overridable raw transfer.
      Timeout.validate!(timeout)
      check_writable!

      buffer = StaticArray[byte]
      write_fully?(buffer.to_slice, timeout)
    end

    # Attempts to write one byte immediately. Returns true if it was accepted,
    # false if no output space was available.
    def write_byte_nonblock(byte : UInt8) : Bool
      buffer = StaticArray[byte]
      write_nonblock(buffer.to_slice).positive?
    end
  end
end
