module SerialPort
  class Port
    def self.open(name : String, mode : LibSerialPort::Mode = :read_write, &)
      port = new(name)
      port.open(mode)
      begin
        yield port
      ensure
        port.close
      end
    end

    module Handling
      getter? opened : Bool = false

      def finalize
        # Finalizers must not raise. Explicit close reports errors.
        LibSerialPort.close(@ptr) if opened?
        LibSerialPort.free_port(@ptr)
      end

      def closed?
        !opened?
      end

      def open(mode : LibSerialPort::Mode) : Bool
        if mode.none? || !LibSerialPort::Mode::All.includes?(mode)
          raise ::ArgumentError.new("Invalid port mode")
        end
        return false if opened?
        SerialPort.check! LibSerialPort.open(self, mode)
        @opened = true
      end

      def close : Bool
        return false if closed?
        SerialPort.check! LibSerialPort.close(self)
        @opened = false
        true
      end
    end
  end
end
