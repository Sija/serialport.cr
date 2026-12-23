module SerialPort
  class Port
    # The error that cut the last cooperative read or write short after
    # progress. One per direction, so a reader and a writer fiber on the same
    # port never report each other's error.
    @read_interruption : (NativeError | ClosedError)?
    @write_interruption : (NativeError | ClosedError)?

    private def perform_read(count : Int32, & : Bytes -> Int32) : Bytes
      return Bytes.empty if count.zero?

      raise ::ArgumentError.new("Negative byte count") if count.negative?

      check_readable!

      buffer = Bytes.new(count)
      received = checked_transfer_count(yield(buffer), buffer.size)
      return Bytes.empty if received.zero?
      buffer[0, received]
    end

    private def perform_read(buffer : Bytes, & : Bytes -> Int32) : Int32
      return 0 if buffer.empty?

      check_writable_buffer!(buffer)
      check_readable!
      checked_transfer_count(yield(buffer), buffer.size)
    end

    # Native errors take precedence over checking successful byte counts.
    private def checked_transfer_count(result : Int32, requested : Int32) : Int32
      count = SerialPort.check!(result)
      if count > requested
        raise Error.new("Transfer returned #{count} bytes for a #{requested}-byte request")
      end
      count
    end

    {% if flag?(:unix) %}
      # Consecutive wakeups that report readiness yet transfer nothing before
      # a transfer is treated as disconnected, as some devices signal EOF
      # without a hangup.
      private STALL_LIMIT = 8

      # Transfers through nonblocking native calls. While waiting for the
      # device, only the calling fiber is suspended, so other fibers keep
      # running. *ms* is zero for an indefinite transfer. With *partial*, any
      # progress completes the transfer. The block performs one nonblocking
      # attempt at the given offset and returns its checked byte count.
      #
      # A native error or a closed connection after some progress returns the
      # bytes already transferred, so they are not lost. The error is kept for
      # an exact transfer to report as its cause, and a persistent one
      # surfaces again on the next call.
      private def cooperative_transfer(size : Int32, ms : UInt32, *, write : Bool, partial : Bool, & : Int32 -> Int32) : Int32
        if write
          @write_interruption = nil
        else
          @read_interruption = nil
        end
        generation = open_generation
        deadline = Deadline.new(ms.milliseconds) unless ms.zero?
        operation = write ? "writing" : "reading"
        done = 0
        fd = nil
        owner = Readiness::Owner.new(self, generation)
        woke = false
        stalls = 0

        loop do
          count = yield done
          done += count
          return done if done == size || (partial && done.positive?)

          fd ||= open_handle
          back_off = false
          if woke && count.zero?
            # An event without progress: confirm a hangup instead of spinning.
            status = EventWait.poll_status(fd, write ? Event::TxReady : Event::RxReady)
            ready = write ? status.tx_ready? : status.rx_ready?
            stalls = ready ? stalls + 1 : 0
            if status.hangup? || status.error? || stalls >= STALL_LIMIT
              # After progress, the rescue below keeps it and the cause.
              raise OSError.new("Device disconnected", Errno::EIO.value)
            end
            # Ready without progress may be EOF: back off briefly and retry.
            # Otherwise another consumer took the data; wait again.
            back_off = ready
          else
            stalls = 0
          end

          remaining = deadline.try(&.remaining?)
          return done if deadline && remaining.nil?

          if back_off
            sleep(remaining ? Math.min(remaining, 1.millisecond) : 1.millisecond)
            woke = true
          else
            # A wait that times out (including the periodic re-poll) is not
            # an event, so the next empty attempt does not count as a stall.
            woke = Readiness.wait(Readiness::Target.new(fd, write ? Readiness::Interest::Write : Readiness::Interest::Read, owner), remaining)
          end
          check_connection!(generation, operation)
        rescue ex : NativeError | ClosedError
          raise ex unless done.positive?
          if write
            @write_interruption = ex
          else
            @read_interruption = ex
          end
          return done
        end
      end

      private def cooperative_read(dest : Bytes, ms : UInt32, *, partial : Bool) : Int32
        cooperative_transfer(dest.size, ms, write: false, partial: partial) do |offset|
          rest = dest + offset
          checked_transfer_count(native_nonblocking_read(rest.to_unsafe, LibC::SizeT.new(rest.size)), rest.size)
        end
      end
    {% end %}

    private def checked_byte_count(count : Int) : Int32
      checked_byte_count(count) { }
    end

    # Validate the timeout before a count error only when delegation is impossible.
    # Valid counts reach the Int32 overload, which checks the timeout itself.
    private def checked_byte_count(count : Int, &) : Int32
      return count.to_i32 if !count.negative? && count <= Int32::MAX

      yield

      raise ::ArgumentError.new("Negative byte count") if count.negative?
      raise ::ArgumentError.new("Byte count exceeds Int32")
    end

    private def check_writable_buffer!(buffer : Bytes) : Nil
      raise ::ArgumentError.new("Read-only buffer") if buffer.read_only?
    end

    private def perform_write(data : String | Bytes, & : UInt8*, LibC::SizeT -> Int32) : Int32
      return 0 if data.empty?

      check_writable!
      checked_transfer_count(yield(data.to_unsafe, LibC::SizeT.new(data.bytesize)), data.bytesize)
    end

    {% for arg, type in {count: Int32, buffer: Bytes} %}
      {% result = type == Int32 ? Bytes : Int32 %}

      # Waits for the full request, unlike `read_some`. On timeout returns
      # the partial result rather than raising like `read_fully`.
      # Returns the bytes read, or their count when given a writable buffer.
      def read_up_to({{ arg.id }} : {{ type }}, timeout : Time::Span? = nil) : {{ result }}
        ms = Timeout.transfer_ms(timeout)

        perform_read({{ arg.id }}) do |dest|
          {% if flag?(:unix) %}
            cooperative_read(dest, ms, partial: false)
          {% else %}
            native_blocking_read(dest.to_unsafe, LibC::SizeT.new(dest.size), ms)
          {% end %}
        end
      end

      # Returns as soon as at least one byte is available, without waiting
      # for the full request. On timeout returns an empty slice or zero.
      # Returns the bytes read, or their count when given a writable buffer.
      def read_some({{ arg.id }} : {{ type }}, timeout : Time::Span? = nil) : {{ result }}
        ms = Timeout.readiness_ms(timeout)

        perform_read({{ arg.id }}) do |dest|
          {% if flag?(:unix) %}
            cooperative_read(dest, ms, partial: true)
          {% else %}
            native_blocking_read_next(dest.to_unsafe, LibC::SizeT.new(dest.size), ms)
          {% end %}
        end
      end

      # Reads available bytes immediately, returning an empty slice or zero
      # when nothing is ready. A writable buffer receives the bytes in place.
      def read_nonblock({{ arg.id }} : {{ type }}) : {{ result }}
        perform_read({{ arg.id }}) do |dest|
          native_nonblocking_read(dest.to_unsafe, LibC::SizeT.new(dest.size))
        end
      end
    {% end %}

    private def native_blocking_read(ptr, size, ms)
      LibSerialPort.blocking_read(self, ptr, size, ms)
    end

    private def native_blocking_read_next(ptr, size, ms)
      LibSerialPort.blocking_read_next(self, ptr, size, ms)
    end

    private def native_nonblocking_read(ptr, size)
      LibSerialPort.nonblocking_read(self, ptr, size)
    end

    # Like the Int32 overload, accepting any integer count representable as a
    # nonnegative Int32. Invalid timeouts take precedence over invalid counts.
    def read_up_to(count : Int, timeout : Time::Span? = nil) : Bytes
      count = checked_byte_count(count) do
        Timeout.validate!(timeout)
      end
      read_up_to(count, timeout)
    end

    # Like the Int32 overload, accepting any integer count representable as a
    # nonnegative Int32.
    def read_some(count : Int, timeout : Time::Span? = nil) : Bytes
      count = checked_byte_count(count) do
        Timeout.validate!(timeout, readiness: true)
      end
      read_some(count, timeout)
    end

    # Like the Int32 overload, accepting any integer count representable as a
    # nonnegative Int32.
    def read_nonblock(count : Int) : Bytes
      read_nonblock(checked_byte_count(count))
    end

    {% for method in [:read_up_to, :read_some, :read_nonblock, :read_available] %}
      {% timed = method == :read_up_to || method == :read_some %}
      # Reads into *buffer* and yields the received prefix only when nonempty.
      # The slice aliases the caller's buffer; duplicate it before reusing the
      # buffer if the received bytes must be retained. Returns the byte count.
      def {{ method.id }}(buffer : Bytes, {% if timed %}timeout : Time::Span? = nil, {% end %}& : Bytes ->) : Int32
        count = {{ method.id }}(buffer{% if timed %}, timeout{% end %})
        yield buffer[0, count] if count.positive?
        count
      end
    {% end %}

    # Waits until all bytes are accepted or the timeout expires. Returns the accepted count.
    def write_up_to(data : String | Bytes, timeout : Time::Span? = nil) : Int32
      ms = Timeout.transfer_ms(timeout)

      perform_write(data) do |ptr, size|
        {% if flag?(:unix) %}
          cooperative_transfer(size.to_i32, ms, write: true, partial: false) do |offset|
            rest = size.to_i32 - offset
            checked_transfer_count(nonblocking_write_result(ptr + offset, LibC::SizeT.new(rest)), rest)
          end
        {% else %}
          native_blocking_write(ptr, size, ms)
        {% end %}
      end
    end

    # Returns the number of bytes accepted without waiting for space.
    def write_nonblock(data : String | Bytes) : Int32
      perform_write(data) do |ptr, size|
        nonblocking_write_result(ptr, size)
      end
    end

    private def nonblocking_write_result(ptr : UInt8*, size : LibC::SizeT) : Int32
      result = native_nonblocking_write(ptr, size)

      {% if flag?(:unix) %}
        # Before 0.1.2 a full output buffer was reported as SP_ERR_FAIL.
        return 0 if result == ReturnCode::ErrFail.value && Errno.value == Errno::EAGAIN
      {% end %}

      result
    end

    private def native_nonblocking_write(ptr, size)
      LibSerialPort.nonblocking_write(self, ptr, size)
    end

    private def native_blocking_write(ptr, size, ms)
      LibSerialPort.blocking_write(self, ptr, size, ms)
    end

    # Waits until an event or timeout. Check readiness with a nonblocking
    # operation afterwards because the native API does not distinguish them.
    # On POSIX only the calling fiber waits; elsewhere the thread blocks.
    def wait(events : Event, timeout : Time::Span? = nil) : Nil
      validate_wait!(events, timeout)

      {% if flag?(:unix) %}
        generation = open_generation
        EventWait.wait(open_handle, events, timeout, Readiness::Owner.new(self, generation)) do
          check_connection!(generation, "waiting for events")
        end
      {% else %}
        SerialPort.check! LibSerialPort.new_event_set(out set)
        begin
          SerialPort.check! LibSerialPort.add_port_events(set, self, events)
          EventWait.wait(set, timeout)
        ensure
          LibSerialPort.free_event_set(set)
        end
      {% end %}
    end

    # Returns observed POSIX events without transferring data, or
    # `WaitStatus::None` on timeout. A hangup can accompany readable data.
    # Other platforms raise `UnsupportedOperationError`; use `wait` for
    # portable notification without status.
    def wait_result(events : Event, timeout : Time::Span? = nil) : WaitStatus
      validate_wait!(events, timeout)

      {% if flag?(:unix) %}
        generation = open_generation
        EventWait.wait_result(open_handle, events, timeout, Readiness::Owner.new(self, generation)) do
          check_connection!(generation, "waiting for events")
        end
      {% else %}
        raise UnsupportedOperationError.new("Wait status is unavailable on this platform")
      {% end %}
    end

    private def validate_wait!(events : Event, timeout : Time::Span?) : Nil
      SerialPort.validate_flags!(events, "Invalid event selection")
      Timeout.validate!(timeout, readiness: true)
      check_event_access!(events)
    end

    # Reads currently queued input without waiting for more bytes. The queue
    # size is a snapshot; the result may contain fewer bytes. Pass *max* to
    # limit the allocation, or zero to return an empty slice without I/O.
    def read_available(max : Int32? = nil) : Bytes
      if max
        raise ::ArgumentError.new("Negative byte limit") if max.negative?
        return Bytes.empty if max.zero?
      end

      count = available_read_size(max)
      return Bytes.empty if count.zero?

      read_nonblock(count)
    end

    # Like the Int32 overload, accepting any integer limit representable as a
    # nonnegative Int32.
    def read_available(max : Int) : Bytes
      read_available(checked_byte_limit(max))
    end

    # Reads currently queued input into a writable *buffer* without waiting.
    # Reads at most the observed queue size or buffer capacity, whichever is
    # smaller, and returns the actual number of bytes read. An empty buffer skips I/O.
    def read_available(buffer : Bytes) : Int32
      return 0 if buffer.empty?
      check_writable_buffer!(buffer)

      count = available_read_size(buffer.size)
      return 0 if count.zero?

      read_nonblock(buffer[0, count])
    end

    private def available_read_size(max : Int32?) : Int32
      available = on_same_connection("checking queued input") do
        bytes_available
      end
      max ? Math.min(available, max) : available
    end

    private def checked_byte_limit(limit : Int) : Int32
      raise ::ArgumentError.new("Negative byte limit") if limit.negative?
      raise ::ArgumentError.new("Byte limit exceeds Int32") if limit > Int32::MAX

      limit.to_i32
    end

    # Number of bytes queued for reading.
    def bytes_available : Int32
      check_readable!
      SerialPort.check! LibSerialPort.input_waiting(self)
    end

    # Number of bytes queued for transmission.
    def bytes_to_write : Int32
      check_writable!
      SerialPort.check! LibSerialPort.output_waiting(self)
    end

    # Discards queued data in the selected buffers without transmitting it.
    def discard(buffers : Buffer) : Nil
      SerialPort.validate_flags!(buffers, "Invalid buffer selection")
      check_access!(read: buffers.input?, write: buffers.output?)
      SerialPort.check! LibSerialPort.flush(self, buffers)
    end

    # Blocks the calling thread until queued output has been transmitted,
    # without a timeout.
    def drain : Nil
      check_writable!
      SerialPort.check! LibSerialPort.drain(self)
    end
  end
end
