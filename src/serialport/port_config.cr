module SerialPort
  class PortConfig
    @ptr : LibSerialPort::PortConfig*

    def initialize
      SerialPort.check! LibSerialPort.new_config(out ptr)
      # libserialport 0.1.1 leaves this field uninitialized on allocation.
      begin
        SerialPort.check! LibSerialPort.set_config_xon_xoff(ptr, LibSerialPort::XonXoff::INVALID)
      rescue ex
        LibSerialPort.free_config(ptr)
        raise ex
      end
      @ptr = ptr
    end

    # :nodoc:
    FIELDS = {
      baudrate: Int32,
      bits:     Int32,
      parity:   LibSerialPort::Parity,
      stopbits: Int32,
      rts:      LibSerialPort::RTS,
      cts:      LibSerialPort::CTS,
      dtr:      LibSerialPort::DTR,
      dsr:      LibSerialPort::DSR,
      xon_xoff: LibSerialPort::XonXoff,
    }

    def dup : self
      self.class.new.tap do |copy|
        {% for field in FIELDS.keys %}
          copy.{{ field.id }} = {{ field.id }}
        {% end %}
      end
    end

    def to_unsafe
      raise ClosedError.new("Configuration has been finalized") if @ptr.null?
      @ptr
    end

    # :nodoc:
    def finalize
      return if @ptr.null?
      LibSerialPort.free_config(@ptr)
      @ptr = Pointer(LibSerialPort::PortConfig).null
    end

    {% for field, type in FIELDS %}
      def {{ field.id }} : {{ type }}
        SerialPort.check! LibSerialPort.get_config_{{ field.id }}(self, out value)
        value
      end

      def {{ field.id }}=({{ field.id }} : {{ type }}) : Void
        SerialPort.check! LibSerialPort.set_config_{{ field.id }}(self, {{ field.id }})
      end
    {% end %}

    # Apply a preset using this configuration's current line settings.
    # Start with a port snapshot to disable a previous hardware handshake.
    def flowcontrol=(flowcontrol : LibSerialPort::FlowControl) : Void
      SerialPort.check! LibSerialPort.set_config_flowcontrol(self, flowcontrol)
    end
  end
end
