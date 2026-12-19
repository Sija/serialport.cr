module SerialPort
  class Port
    def self.open(name : String, mode : Symbol | LibSerialPort::Mode = :read_write, &)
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

      def open(mode : Symbol | LibSerialPort::Mode) : Bool
        return false if opened?
        mode = LibSerialPort::Mode.parse(mode.to_s) if mode.is_a?(Symbol)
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
