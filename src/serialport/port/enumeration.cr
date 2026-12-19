module SerialPort
  class Port
    def self.list : Array(Port)
      SerialPort.check! LibSerialPort.list_ports(out list)
      begin
        ports = [] of Port
        i = 0
        while port = list[i]
          ports << new(port)
          i += 1
        end
        ports
      ensure
        LibSerialPort.free_port_list(list)
      end
    end

    # Copy the port identity, never the open handle.
    def dup : self
      self.class.new(to_unsafe)
    end

    def initialize(port : LibSerialPort::Port*)
      SerialPort.check! LibSerialPort.copy_port(port, out ptr)
      @ptr = ptr
    end

    def initialize(name : String)
      raise ::ArgumentError.new("Empty port name") if name.empty?
      raise ::ArgumentError.new("Port name contains NUL") if name.includes?('\0')
      SerialPort.check! LibSerialPort.get_port_by_name(name, out ptr)
      @ptr = ptr
    end
  end
end
