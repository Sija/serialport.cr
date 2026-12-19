module SerialPort
  class Port
    # Enumerates devices synchronously and returns independently owned, closed ports.
    def self.list : Array(Port)
      ports = [] of Port
      each { |port| ports << port }
      ports
    end

    # Yields independent, closed ports. The native list is released on early exit.
    def self.each(& : Port ->) : Nil
      list = native_list_ports
      begin
        i = 0
        while port = list[i]
          yield new(port)
          i += 1
        end
      ensure
        native_free_port_list(list)
      end
    end

    private def self.native_list_ports : LibSerialPort::Port**
      SerialPort.check! LibSerialPort.list_ports(out list)
      list
    end

    private def self.native_free_port_list(list : LibSerialPort::Port**) : Nil
      LibSerialPort.free_port_list(list)
    end

    # Copy the port identity, never the open handle.
    def dup : self
      self.class.new(to_unsafe)
    end

    # Copies a borrowed native port descriptor without opening the device.
    def initialize(port : LibSerialPort::Port*)
      SerialPort.check! LibSerialPort.copy_port(port, out ptr)
      @ptr = ptr
    end

    # Looks up the named port synchronously without opening it.
    def initialize(name : String)
      raise ::ArgumentError.new("Empty port name") if name.empty?
      raise ::ArgumentError.new("Port name contains NUL") if name.includes?('\0')
      SerialPort.check! LibSerialPort.get_port_by_name(name, out ptr)
      @ptr = ptr
    end
  end
end
