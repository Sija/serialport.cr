module SerialPort
  class Port
    module Data
      private def read_bytes(count : Int32, & : Bytes -> Int32) : Bytes
        raise ::ArgumentError.new("Negative byte count") if count < 0
        return Bytes.empty if count.zero?
        check_open!
        buffer = Bytes.new(count)
        buffer[0, SerialPort.check_count!(yield buffer)]
      end

      private def read_bytes(buffer : Bytes, & : Bytes -> Int32) : Int32
        return 0 if buffer.empty?
        raise ::ArgumentError.new("Read-only buffer") if buffer.read_only?
        check_open!
        SerialPort.check_count!(yield buffer)
      end

      {% for arg, type in {count: Int32, buffer: Bytes} %}
        {% result = type == Int32 ? Bytes : Int32 %}

        # Blocks until the requested size is read or the timeout expires.
        # Returns the bytes read, or their count when given a writable buffer.
        def read_up_to({{ arg.id }} : {{ type }}, timeout : Time::Span? = nil) : {{ result }}
          ms = Timeout.milliseconds(timeout)
          read_bytes({{ arg.id }}) do |dest|
            LibSerialPort.blocking_read(self, dest.to_unsafe, LibC::SizeT.new(dest.size), ms)
          end
        end

        # Blocks only until at least one byte is available or the timeout expires.
        # Returns the bytes read, or their count when given a writable buffer.
        def read_some({{ arg.id }} : {{ type }}, timeout : Time::Span? = nil) : {{ result }}
          ms = Timeout.readiness_milliseconds(timeout)
          read_bytes({{ arg.id }}) do |dest|
            LibSerialPort.blocking_read_next(self, dest.to_unsafe, LibC::SizeT.new(dest.size), ms)
          end
        end

        # Reads available bytes immediately, returning an empty slice or zero
        # when nothing is ready. A writable buffer receives the bytes in place.
        def read_nonblock({{ arg.id }} : {{ type }}) : {{ result }}
          read_bytes({{ arg.id }}) do |dest|
            LibSerialPort.nonblocking_read(self, dest.to_unsafe, LibC::SizeT.new(dest.size))
          end
        end
      {% end %}

      # Blocks until all bytes are accepted or the timeout expires. Returns the accepted count.
      def write_up_to(data : String | Bytes, timeout : Time::Span? = nil) : Int32
        ms = Timeout.milliseconds(timeout)
        return 0 if data.empty?
        check_open!
        SerialPort.check_count! LibSerialPort.blocking_write(self, data.to_unsafe, LibC::SizeT.new(data.bytesize), ms)
      end

      # Returns the number of bytes accepted without waiting for space.
      def write_nonblock(data : String | Bytes) : Int32
        return 0 if data.empty?
        check_open!
        SerialPort.check_count! LibSerialPort.nonblocking_write(self, data.to_unsafe, LibC::SizeT.new(data.bytesize))
      end

      # Blocks until an event or timeout. Check readiness with a nonblocking
      # operation afterwards because the native API does not distinguish them.
      def wait(events : Event, timeout : Time::Span? = nil) : Nil
        EventSet.validate_events!(events)
        ms = Timeout.readiness_milliseconds(timeout)
        check_open!
        SerialPort.check! LibSerialPort.new_event_set(out set)
        begin
          SerialPort.check! LibSerialPort.add_port_events(set, self, events)
          SerialPort.check! LibSerialPort.wait(set, ms)
        ensure
          LibSerialPort.free_event_set(set)
        end
      end

      # Number of bytes queued for reading.
      def bytes_available : Int32
        check_open!
        SerialPort.check_count! LibSerialPort.input_waiting(self)
      end

      # Number of bytes queued for transmission.
      def bytes_to_write : Int32
        check_open!
        SerialPort.check_count! LibSerialPort.output_waiting(self)
      end

      # Discards queued data in the selected buffers without transmitting it.
      def discard(buffers : Buffer = :both) : Nil
        if buffers.none? || !Buffer::All.includes?(buffers)
          raise ::ArgumentError.new("Invalid buffer selection")
        end
        check_open!
        SerialPort.check! LibSerialPort.flush(self, buffers)
      end

      # Blocks until queued output has been transmitted, without a timeout.
      def drain : Nil
        check_open!
        SerialPort.check! LibSerialPort.drain(self)
      end
    end
  end
end
