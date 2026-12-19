module SerialPort
  class Port
    module Data
      private def read_bytes(count : Int32, & : Bytes -> Int32) : Bytes
        raise ::ArgumentError.new("Negative byte count") if count < 0
        buffer = Bytes.new(count)
        buffer[0, yield buffer]
      end

      private def timeout(milliseconds : Int32) : UInt32
        raise ::ArgumentError.new("Negative timeout") if milliseconds < 0
        milliseconds.to_u32
      end

      private def validate_buffer(buffer : Bytes)
        raise ::ArgumentError.new("Read-only buffer") if buffer.read_only?
      end

      {% for method in %w(blocking_read blocking_read_next) %}
        def {{method.id}}(count : Int32, timeout_ms : Int32 = 0) : Bytes
          ms = timeout(timeout_ms)
          read_bytes(count) { |buffer| {{method.id}}(buffer, ms) }
        end

        def {{method.id}}(buffer : Bytes, timeout_ms : Int32 = 0) : Int32
          {{method.id}}(buffer, timeout(timeout_ms))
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

      def blocking_write(data : String | Bytes, timeout_ms : Int32 = 0) : Int32
        ms = timeout(timeout_ms)
        return 0 if data.empty?
        SerialPort.check_count! LibSerialPort.blocking_write(self, data.to_unsafe, LibC::SizeT.new(data.bytesize), ms)
      end

      def nonblocking_write(data : String | Bytes) : Int32
        return 0 if data.empty?
        SerialPort.check_count! LibSerialPort.nonblocking_write(self, data.to_unsafe, LibC::SizeT.new(data.bytesize))
      end

      def input_waiting : Int32
        SerialPort.check_count! LibSerialPort.input_waiting(self)
      end

      def output_waiting : Int32
        SerialPort.check_count! LibSerialPort.output_waiting(self)
      end

      def flush(buffers : Symbol | LibSerialPort::Buffer = :both) : Void
        buffers = LibSerialPort::Buffer.parse(buffers.to_s) if buffers.is_a?(Symbol)
        SerialPort.check! LibSerialPort.flush(self, buffers)
      end

      def drain : Void
        SerialPort.check! LibSerialPort.drain(self)
      end
    end
  end
end
