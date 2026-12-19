module SerialPort
  class Port
    extend Enumerable(Port)

    # Yields independent, closed ports. The native list is released on early exit.
    def self.each(& : Port ->) : Nil
      with_port_list do |list|
        i = 0
        while port = list[i]
          yield copy_from(port)
          i += 1
        end
      end
    end

    # Counts available ports without copying their native descriptors.
    def self.size : Int32
      with_port_list do |list|
        count = 0
        until list[count].null?
          count += 1
        end
        count
      end
    end

    # Whether there are no available ports, without copying a native descriptor.
    def self.empty? : Bool
      with_port_list(&.[0].null?)
    end

    # Returns available device names in native list order, without copying
    # their descriptors. The names remain valid after the native list is freed.
    def self.names : Array(String)
      with_port_list do |list|
        names = [] of String
        i = 0
        while port = list[i]
          names << String.new(native_port_name(port))
          i += 1
        end
        names
      end
    end

    private def self.with_port_list(&)
      list = native_list_ports
      begin
        yield list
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

    private def self.native_port_name(port : LibSerialPort::Port*) : UInt8*
      LibSerialPort.get_port_name(port)
    end

    # Copy the port identity, never the open handle.
    def dup : self
      self.class.copy_from(to_unsafe)
    end

    # Returns an independent, closed copy of a borrowed native descriptor.
    # The caller retains ownership of *port* and must keep it alive during the copy.
    def self.copy_from(port : LibSerialPort::Port*) : self
      raise ::ArgumentError.new("Null port descriptor") if port.null?
      new(port)
    end

    private def initialize(port : LibSerialPort::Port*)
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
