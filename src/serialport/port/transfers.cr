module SerialPort
  class Port
    # Blocks until *count* bytes are received or the timeout expires. A timeout
    # raises `TransferTimeoutError` with the received bytes in its `partial`
    # property.
    def read_fully(count : Int32, timeout : Time::Span? = nil) : Bytes
      read_fully?(count, timeout) ||
        raise_transfer_failure(:read, 0, count, timeout, Bytes.empty)
    end

    # Reads exactly *count* bytes, returning nil only if a finite timeout
    # expires without receiving any data. Returns an empty slice for a
    # zero-length request. Partial reads raise `TransferTimeoutError`, and
    # short indefinite reads (or reads cut short by an error, its `cause`)
    # raise `IncompleteTransferError`. Both retain
    # the received prefix in `partial`.
    def read_fully?(count : Int32, timeout : Time::Span? = nil) : Bytes?
      data = read_up_to(count, timeout)

      return data if data.size == count
      return if timeout && data.empty?

      raise_transfer_failure(:read, data.size, count, timeout, data)
    end

    # Like the Int32 overload, accepting any integer count representable as a
    # nonnegative Int32.
    def read_fully(count : Int, timeout : Time::Span? = nil) : Bytes
      count = checked_byte_count(count) { Timeout.validate!(timeout) }
      read_fully(count, timeout)
    end

    # Like the Int32 overload, accepting any integer count representable as a
    # nonnegative Int32.
    def read_fully?(count : Int, timeout : Time::Span? = nil) : Bytes?
      count = checked_byte_count(count) { Timeout.validate!(timeout) }
      read_fully?(count, timeout)
    end

    # Blocks until *buffer* is full or the timeout expires. A timeout raises
    # `TransferTimeoutError`; bytes already received remain in *buffer*.
    def read_fully(buffer : Bytes, timeout : Time::Span? = nil) : Int32
      read_fully?(buffer, timeout) ||
        raise_transfer_failure(:read, 0, buffer.size, timeout)
    end

    # Fills *buffer* and returns its size (including zero for an empty buffer).
    # Returns nil only if a finite timeout expires without receiving any bytes.
    # Partial reads raise `TransferTimeoutError`, and short indefinite reads
    # raise `IncompleteTransferError`. Bytes already received remain in *buffer*.
    def read_fully?(buffer : Bytes, timeout : Time::Span? = nil) : Int32?
      read_exactly_into?(buffer, timeout) { nil }
    end

    # Blocks until all bytes are accepted or the timeout expires. A timeout
    # raises `TransferTimeoutError`. Use `drain` to wait for transmission.
    def write_fully(data : String | Bytes, timeout : Time::Span? = nil) : Int32
      unless write_fully?(data, timeout)
        raise_transfer_failure(:write, 0, data.bytesize, timeout)
      end
      data.bytesize
    end

    # Returns true if all bytes are accepted, including empty input. Returns
    # false only if a finite timeout expires without accepting any bytes.
    # Partial writes raise `TransferTimeoutError`, and short indefinite writes
    # raise `IncompleteTransferError`. Use `drain` to wait for transmission.
    def write_fully?(data : String | Bytes, timeout : Time::Span? = nil) : Bool
      count = write_up_to(data, timeout)

      return true if count == data.bytesize
      return false if timeout && count.zero?

      raise_transfer_failure(:write, count, data.bytesize, timeout)
    end

    # On an incomplete read, the block supplies the partial data (if not
    # already owned by the caller). Build the partial slice only on failure.
    private def read_exactly_into?(buffer : Bytes, timeout : Time::Span?, & : Int32 -> Bytes?) : Int32?
      count = read_up_to(buffer, timeout)

      return count if count == buffer.size
      return if timeout && count.zero?

      partial = yield count
      raise_transfer_failure(:read, count, buffer.size, timeout, partial)
    end

    # Never retry a short exact transfer; only a finite wait can time out.
    # A transfer cut short by an error did not time out: report that error.
    private def raise_transfer_failure(operation : TransferFailure::Operation, transferred : Int32, expected : Int32, timeout : Time::Span?, partial : Bytes? = nil)
      progress = {
        operation:   operation,
        transferred: transferred,
        expected:    expected,
        partial:     partial,
      }
      cause = take_interruption(operation) if transferred.positive?
      if cause
        raise IncompleteTransferError.new(**progress, cause: cause)
      elsif timeout
        raise TransferTimeoutError.new(**progress)
      else
        raise IncompleteTransferError.new(**progress)
      end
    end

    private def take_interruption(operation : TransferFailure::Operation) : (NativeError | ClosedError)?
      if operation.write?
        @write_interruption.tap { @write_interruption = nil }
      else
        @read_interruption.tap { @read_interruption = nil }
      end
    end
  end
end
