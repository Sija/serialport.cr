module SerialPort
  class Port
    # Blocks until *count* bytes are received or the timeout expires. A timeout
    # raises `TransferTimeoutError` with the received bytes in its `partial`
    # property.
    def read_fully(count : Int32, timeout : Time::Span? = nil) : Bytes
      data = read_up_to(count, timeout)
      raise_transfer_failure(:read, data.size, count, timeout, data) unless data.size == count
      data
    end

    # Blocks until *buffer* is full or the timeout expires. A timeout raises
    # `TransferTimeoutError`; bytes already received remain in *buffer*.
    def read_fully(buffer : Bytes, timeout : Time::Span? = nil) : Int32
      read_exactly_into(buffer, timeout) { nil }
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

    # On a short read, the block supplies the partial data (if not already owned
    # by the caller). Do not build a partial slice on the success path.
    private def read_exactly_into(buffer : Bytes, timeout : Time::Span?, & : Int32 -> Bytes?) : Int32
      count = read_up_to(buffer, timeout)
      return count if count == buffer.size
      partial = yield count
      raise_transfer_failure(:read, count, buffer.size, timeout, partial)
    end

    # Never retry a short exact transfer; only a finite wait can time out.
    private def raise_transfer_failure(operation : TransferFailure::Operation, transferred : Int32, expected : Int32, timeout : Time::Span?, partial : Bytes? = nil)
      progress = {operation: operation, transferred: transferred, expected: expected, partial: partial}
      raise timeout ? TransferTimeoutError.new(**progress) : IncompleteTransferError.new(**progress)
    end
  end
end
