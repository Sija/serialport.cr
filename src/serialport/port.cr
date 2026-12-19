require "./port/*"

module SerialPort
  class Port
    @ptr : LibSerialPort::Port*

    def to_unsafe
      check_usable!
      @ptr
    end

    {% if flag?(:win32) %}
      alias Handle = Void*
    {% else %}
      alias Handle = LibC::Int
    {% end %}

    include Handling
    include Configuration
    include Signals
    include Data

    def name
      String.new LibSerialPort.get_port_name(self)
    end

    private def optional_string(ptr : UInt8*) : String?
      String.new(ptr) unless ptr.null?
    end

    def description
      optional_string(LibSerialPort.get_port_description(self))
    end

    def transport
      LibSerialPort.get_port_transport(self)
    end

    def usb_bus_address
      SerialPort.check! LibSerialPort.get_port_usb_bus_address(self, out usb_bus, out usb_address)
      {usb_bus, usb_address}
    end

    def usb_vid_pid
      SerialPort.check! LibSerialPort.get_port_usb_vid_pid(self, out usb_vid, out usb_pid)
      {usb_vid, usb_pid}
    end

    def usb_manufacturer
      optional_string(LibSerialPort.get_port_usb_manufacturer(self))
    end

    def usb_product
      optional_string(LibSerialPort.get_port_usb_product(self))
    end

    def usb_serial
      optional_string(LibSerialPort.get_port_usb_serial(self))
    end

    def bluetooth_address
      optional_string(LibSerialPort.get_port_bluetooth_address(self))
    end

    def handle
      check_usable!
      raise ArgumentError.new if closed?
      fd = uninitialized Handle
      SerialPort.check! LibSerialPort.get_port_handle(self, pointerof(fd))
      fd
    end
  end
end
