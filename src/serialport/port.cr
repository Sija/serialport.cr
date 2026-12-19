require "./port/*"

module SerialPort
  class Port
    @ptr : LibSerialPort::Port*

    # Shows local lifecycle state without querying the device.
    def inspect(io : IO) : Nil
      io << "#<" << self.class << " state=" << @state << '>'
    end

    def to_unsafe : LibSerialPort::Port*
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

    def name : String
      String.new LibSerialPort.get_port_name(self)
    end

    private def optional_string(ptr : UInt8*) : String?
      String.new(ptr) unless ptr.null?
    end

    def description : String?
      optional_string(LibSerialPort.get_port_description(self))
    end

    def transport : Transport
      LibSerialPort.get_port_transport(self)
    end

    def usb_location : NamedTuple(bus: Int32, address: Int32)?
      return unless transport.usb?
      rc = LibSerialPort.get_port_usb_bus_address(self, out usb_bus, out usb_address)
      return if rc.err_supp?
      SerialPort.check! rc
      {bus: usb_bus, address: usb_address}
    end

    def usb_ids : NamedTuple(vendor_id: Int32, product_id: Int32)?
      return unless transport.usb?
      rc = LibSerialPort.get_port_usb_vid_pid(self, out usb_vid, out usb_pid)
      return if rc.err_supp?
      SerialPort.check! rc
      {vendor_id: usb_vid, product_id: usb_pid}
    end

    def usb_manufacturer : String?
      optional_string(LibSerialPort.get_port_usb_manufacturer(self))
    end

    def usb_product : String?
      optional_string(LibSerialPort.get_port_usb_product(self))
    end

    def usb_serial_number : String?
      optional_string(LibSerialPort.get_port_usb_serial(self))
    end

    def bluetooth_address : String?
      optional_string(LibSerialPort.get_port_bluetooth_address(self))
    end

    def handle : Handle
      check_open!
      fd = uninitialized Handle
      SerialPort.check! LibSerialPort.get_port_handle(self, pointerof(fd))
      fd
    end
  end
end
