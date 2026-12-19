module SerialPort
  class Port
    class Config
      @ptr : LibSerialPort::PortConfig*

      def initialize
        SerialPort.check! LibSerialPort.new_config(out ptr)
        # libserialport 0.1.1 leaves this field uninitialized on allocation.
        begin
          SerialPort.check! LibSerialPort.set_config_xon_xoff(ptr, XonXoff::Invalid)
        rescue ex
          LibSerialPort.free_config(ptr)
          raise ex
        end
        @ptr = ptr
      end

      # :nodoc:
      FIELDS = {
        baud_rate: {Int32, :baudrate},
        data_bits: {Int32, :bits},
        parity:    {Parity, :parity},
        stop_bits: {Int32, :stopbits},
        rts:       {RTS, :rts},
        cts:       {CTS, :cts},
        dtr:       {DTR, :dtr},
        dsr:       {DSR, :dsr},
        xon_xoff:  {XonXoff, :xon_xoff},
      }

      def dup : self
        self.class.new.tap do |copy|
          {% for field in FIELDS.keys %}
            copy.{{ field.id }} = {{ field.id }}
          {% end %}
        end
      end

      def to_unsafe : LibSerialPort::PortConfig*
        raise ClosedError.new("Configuration has been finalized") if @ptr.null?
        @ptr
      end

      # :nodoc:
      def finalize
        return if @ptr.null?
        LibSerialPort.free_config(@ptr)
        @ptr = Pointer(LibSerialPort::PortConfig).null
      end

      {% for field, definition in FIELDS %}
        def {{ field.id }} : {{ definition[0] }}
          SerialPort.check! LibSerialPort.get_config_{{ definition[1].id }}(self, out value)
          value
        end

        def {{ field.id }}=({{ field.id }} : {{ definition[0] }}) : Nil
          SerialPort.check! LibSerialPort.set_config_{{ definition[1].id }}(self, {{ field.id }})
        end
      {% end %}

      # Apply a preset using this configuration's current line settings.
      # Start with a port snapshot to disable a previous hardware handshake.
      def flow_control=(flow_control : FlowControl) : Nil
        SerialPort.check! LibSerialPort.set_config_flowcontrol(self, flow_control)
      end
    end
  end
end
