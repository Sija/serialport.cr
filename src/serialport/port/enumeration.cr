module SerialPort
  class Port
    extend Enumerable(Port)

    # Yields independent, closed ports. The native list is released on early exit.
    def self.each(& : Port ->) : Nil
      each_native_port { |port| yield copy_from(port) }
    end

    # Counts available ports without copying their native descriptors.
    def self.size : Int32
      count = 0
      each_native_port { count += 1 }
      count
    end

    # Whether there are no available ports, without copying a native descriptor.
    def self.empty? : Bool
      with_port_list(&.[0].null?)
    end

    # Whether at least one port is available, without copying native descriptors.
    def self.any? : Bool
      !empty?
    end

    # Whether no ports are available, without copying native descriptors.
    def self.none? : Bool
      empty?
    end

    # Whether exactly one port is available, without copying native descriptors.
    def self.one? : Bool
      with_port_list { |list| !list[0].null? && list[1].null? }
    end

    # Yields available device names in native list order without copying
    # descriptors. The strings remain valid after the native list is freed.
    def self.each_name(& : String ->) : Nil
      each_native_port { |port| yield port_name(port) }
    end

    # Returns available device names in native list order, without copying
    # their descriptors. The names remain valid after the native list is freed.
    def self.names : Array(String)
      names = [] of String
      each_name { |name| names << name }
      names
    end

    private def self.each_native_port(& : LibSerialPort::Port* ->) : Nil
      with_port_list do |list|
        i = 0
        while port = list[i]
          yield port
          i += 1
        end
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

    protected def self.port_name(port : LibSerialPort::Port*) : String
      String.new(native_port_name(port))
    end

    private def self.native_port_name(port : LibSerialPort::Port*) : UInt8*
      LibSerialPort.get_port_name(port)
    end

    # Copies the device identity into a closed Port, without the open handle
    # or subclass-specific state.
    def dup : Port
      Port.copy_from(to_unsafe)
    end

    # Copies a borrowed native descriptor into an independent, closed base Port.
    # The caller retains ownership of *port* and must keep it alive during the copy.
    def self.copy_from(port : LibSerialPort::Port*) : Port
      raise ::ArgumentError.new("Null port descriptor") if port.null?
      Port.new(port)
    end

    protected def initialize(port : LibSerialPort::Port*)
      SerialPort.check! LibSerialPort.copy_port(port, out ptr)
      @ptr = ptr
    end

    # Looks up the port by device name or path synchronously without opening it.
    def initialize(name : String | Path)
      name = name.to_s

      raise ::ArgumentError.new("Empty port name") if name.empty?
      raise ::ArgumentError.new("Port name contains NUL") if name.includes?('\0')

      @ptr = native_lookup_port(name)
    end

    private def native_lookup_port(name : String) : LibSerialPort::Port*
      SerialPort.check! LibSerialPort.get_port_by_name(name, out ptr)
      ptr
    end
  end
end
