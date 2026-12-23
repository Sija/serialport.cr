require "./port/*"

module SerialPort
  # Owns a port descriptor. On POSIX, waiting transfers and event waits suspend
  # only the calling fiber; other device operations run synchronously.
  class Port
    @ptr : LibSerialPort::Port*

    {% if flag?(:unix) %}
      # The poller reused by this port's waits.
      protected getter readiness_slot = Readiness::Slot.new
    {% end %}

    # Shows local lifecycle state without querying the device.
    def inspect(io : IO) : Nil
      io << "#<" << self.class
      io << " state=" << @state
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

    private def string_from_pointer?(ptr : UInt8*) : String?
      String.new(ptr) unless ptr.null?
    end

    # The device description, if provided by the system.
    def description : String?
      string_from_pointer?(LibSerialPort.get_port_description(self))
    end

    # The transport used by the port, independent of its open state.
    def transport : Transport
      LibSerialPort.get_port_transport(self)
    end

    # USB bus and device address, or `nil` for non-USB ports or missing metadata.
    def usb_location : NamedTuple(bus: Int32, address: Int32)?
      usb_bus = uninitialized Int32
      usb_address = uninitialized Int32

      return unless usb_metadata_available? do
                      native_usb_location(pointerof(usb_bus), pointerof(usb_address))
                    end

      {bus: usb_bus, address: usb_address}
    end

    private def usb_metadata_available?(& : -> ReturnCode) : Bool
      return false unless transport.usb?
      status = yield
      return false if status.err_supp?
      SerialPort.check! status
      true
    end

    private def native_usb_location(bus : Int32*, address : Int32*) : ReturnCode
      LibSerialPort.get_port_usb_bus_address(self, bus, address)
    end

    # USB vendor and product IDs, or `nil` for non-USB ports or missing metadata.
    def usb_ids : NamedTuple(vendor_id: Int32, product_id: Int32)?
      usb_vid = uninitialized Int32
      usb_pid = uninitialized Int32

      return unless usb_metadata_available? do
                      native_usb_ids(pointerof(usb_vid), pointerof(usb_pid))
                    end

      {vendor_id: usb_vid, product_id: usb_pid}
    end

    private def native_usb_ids(vendor_id : Int32*, product_id : Int32*) : ReturnCode
      LibSerialPort.get_port_usb_vid_pid(self, vendor_id, product_id)
    end

    # USB manufacturer, if available.
    def usb_manufacturer : String?
      string_from_pointer?(LibSerialPort.get_port_usb_manufacturer(self))
    end

    # USB product name, if available.
    def usb_product : String?
      string_from_pointer?(LibSerialPort.get_port_usb_product(self))
    end

    # USB serial number, if available.
    def usb_serial_number : String?
      string_from_pointer?(LibSerialPort.get_port_usb_serial(self))
    end

    # Bluetooth device address, if available.
    def bluetooth_address : String?
      string_from_pointer?(LibSerialPort.get_port_bluetooth_address(self))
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
