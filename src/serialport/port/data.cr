module SerialPort
  class Port
    module Data
      private def read_bytes(count : Int32, & : Bytes -> Int32) : Bytes
        raise ::ArgumentError.new("Negative byte count") if count < 0
        buffer = Bytes.new(count)
        buffer[0, yield buffer]
      end

      private def validate_buffer(buffer : Bytes)
        raise ::ArgumentError.new("Read-only buffer") if buffer.read_only?
      end

      {% for method in %w(blocking_read blocking_read_next) %}
        def {{method.id}}(count : Int32, timeout : Time::Span = Time::Span::ZERO) : Bytes
          ms = Timeout.milliseconds(timeout)
          read_bytes(count) { |buffer| {{method.id}}(buffer, ms) }
        end

        def {{method.id}}(buffer : Bytes, timeout : Time::Span = Time::Span::ZERO) : Int32
          {{method.id}}(buffer, Timeout.milliseconds(timeout))
        end

        private def {{method.id}}(buffer : Bytes, ms : UInt32) : Int32
          return 0 if buffer.empty?
          validate_buffer(buffer)
          SerialPort.check_count! LibSerialPort.{{method.id}}(self, buffer.to_unsafe, LibC::SizeT.new(buffer.size), ms)
        end
      {% end %}

      def nonblocking_read(count : Int32) : Bytes
        read_bytes(count) { |buffer| nonblocking_read(buffer) }
      end

      def nonblocking_read(buffer : Bytes) : Int32
        return 0 if buffer.empty?
        validate_buffer(buffer)
        SerialPort.check_count! LibSerialPort.nonblocking_read(self, buffer.to_unsafe, LibC::SizeT.new(buffer.size))
      end

      def blocking_write(data : String | Bytes, timeout : Time::Span = Time::Span::ZERO) : Int32
        ms = Timeout.milliseconds(timeout)
        return 0 if data.empty?
        SerialPort.check_count! LibSerialPort.blocking_write(self, data.to_unsafe, LibC::SizeT.new(data.bytesize), ms)
      end

      def nonblocking_write(data : String | Bytes) : Int32
        return 0 if data.empty?
        SerialPort.check_count! LibSerialPort.nonblocking_write(self, data.to_unsafe, LibC::SizeT.new(data.bytesize))
      end

      # Blocks until an event or timeout. Check readiness with a nonblocking
      # operation afterwards because the native API does not distinguish them.
      def wait(events : LibSerialPort::Event, timeout : Time::Span = Time::Span::ZERO) : Void
        if events.none? || !LibSerialPort::Event::All.includes?(events)
          raise ::ArgumentError.new("Invalid event selection")
        end
        ms = Timeout.wait_milliseconds(timeout)
        check_usable!
        raise ArgumentError.new if closed?
        SerialPort.check! LibSerialPort.new_event_set(out set)
        begin
          SerialPort.check! LibSerialPort.add_port_events(set, self, events)
          SerialPort.check! LibSerialPort.wait(set, ms)
        ensure
          LibSerialPort.free_event_set(set)
        end
      end

      def input_waiting : Int32
        SerialPort.check_count! LibSerialPort.input_waiting(self)
      end

      def output_waiting : Int32
        SerialPort.check_count! LibSerialPort.output_waiting(self)
      end

      def flush(buffers : LibSerialPort::Buffer = :both) : Void
        if buffers.none? || !LibSerialPort::Buffer::All.includes?(buffers)
          raise ::ArgumentError.new("Invalid buffer selection")
        end
        SerialPort.check! LibSerialPort.flush(self, buffers)
      end

      def drain : Void
        SerialPort.check! LibSerialPort.drain(self)
      end
    end
  end
end
