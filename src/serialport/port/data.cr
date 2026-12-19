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
        {% for method, conversion in {blocking_read: :milliseconds, blocking_read_next: :wait_milliseconds} %}
          def {{ method.id }}({{ arg.id }} : {{ type }}, timeout : Time::Span = Time::Span::ZERO)
            ms = Timeout.{{ conversion.id }}(timeout)
            read_bytes({{ arg.id }}) do |dest|
              LibSerialPort.{{ method.id }}(self, dest.to_unsafe, LibC::SizeT.new(dest.size), ms)
            end
          end
        {% end %}

        def nonblocking_read({{ arg.id }} : {{ type }})
          read_bytes({{ arg.id }}) do |dest|
            LibSerialPort.nonblocking_read(self, dest.to_unsafe, LibC::SizeT.new(dest.size))
          end
        end
      {% end %}

      def blocking_write(data : String | Bytes, timeout : Time::Span = Time::Span::ZERO) : Int32
        ms = Timeout.milliseconds(timeout)
        return 0 if data.empty?
        check_open!
        SerialPort.check_count! LibSerialPort.blocking_write(self, data.to_unsafe, LibC::SizeT.new(data.bytesize), ms)
      end

      def nonblocking_write(data : String | Bytes) : Int32
        return 0 if data.empty?
        check_open!
        SerialPort.check_count! LibSerialPort.nonblocking_write(self, data.to_unsafe, LibC::SizeT.new(data.bytesize))
      end

      # Blocks until an event or timeout. Check readiness with a nonblocking
      # operation afterwards because the native API does not distinguish them.
      def wait(events : Event, timeout : Time::Span = Time::Span::ZERO) : Nil
        EventSet.validate_events!(events)
        ms = Timeout.wait_milliseconds(timeout)
        check_open!
        SerialPort.check! LibSerialPort.new_event_set(out set)
        begin
          SerialPort.check! LibSerialPort.add_port_events(set, self, events)
          SerialPort.check! LibSerialPort.wait(set, ms)
        ensure
          LibSerialPort.free_event_set(set)
        end
      end

      def input_waiting : Int32
        check_open!
        SerialPort.check_count! LibSerialPort.input_waiting(self)
      end

      def output_waiting : Int32
        check_open!
        SerialPort.check_count! LibSerialPort.output_waiting(self)
      end

      def flush(buffers : Buffer = :both) : Nil
        if buffers.none? || !Buffer::All.includes?(buffers)
          raise ::ArgumentError.new("Invalid buffer selection")
        end
        check_open!
        SerialPort.check! LibSerialPort.flush(self, buffers)
      end

      def drain : Nil
        check_open!
        SerialPort.check! LibSerialPort.drain(self)
      end
    end
  end
end
