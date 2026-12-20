require "./port/*"

module SerialPort
  # Owns a port descriptor. Device operations run synchronously on the calling thread.
  class Port
    @ptr : LibSerialPort::Port*

    # Shows local lifecycle state without querying the device.
    def inspect(io : IO) : Nil
      io << "#<" << self.class << " state=" << @state
      io << " mode=" << @mode if open?
      io << " break=" << @break_state if break_active?
      io << '>'
    end

    # Formats the same local state as `inspect` without native queries.
    def to_s(io : IO) : Nil
      inspect(io)
    end

    # Returns a borrowed pointer. Keep this port alive and never free the pointer.
    def to_unsafe : LibSerialPort::Port*
      check_usable!
      @ptr
    end

    {% if flag?(:win32) %}
      alias Handle = Void*
    {% else %}
      alias Handle = LibC::Int
    {% end %}

    # The system device name, such as `/dev/ttyUSB0`.
    def name : String
      self.class.port_name(to_unsafe)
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

    # Borrows the open OS handle. Do not close it or use it after the port closes.
    def handle : Handle
      check_open!
      open_handle
    end

    # The caller has already checked the connection.
    private def open_handle : Handle
      fd = uninitialized Handle
      SerialPort.check! native_get_handle(pointerof(fd))
      fd
    end

    # Borrows the open OS handle, or returns nil when the port is closed or retired.
    # Native errors still raise. Do not close the handle or use it after the port closes.
    def handle? : Handle?
      open_handle if open?
    end

    private def native_get_handle(result : Handle*) : ReturnCode
      LibSerialPort.get_port_handle(self, result)
    end
  end
end
