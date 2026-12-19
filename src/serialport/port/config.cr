module SerialPort
  class Port
    # An independent configuration. Only specified settings are applied to a port.
    class Config
      @ptr : LibSerialPort::PortConfig*

      # Creates an empty configuration with every setting unspecified.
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
        baud_rate: {Int32, :baudrate, -1},
        data_bits: {Int32, :bits, -1},
        parity:    {Parity, :parity, Parity::Invalid},
        stop_bits: {Int32, :stopbits, -1},
        rts:       {RTS, :rts, RTS::Invalid},
        cts:       {CTS, :cts, CTS::Invalid},
        dtr:       {DTR, :dtr, DTR::Invalid},
        dsr:       {DSR, :dsr, DSR::Invalid},
        xon_xoff:  {XonXoff, :xon_xoff, XonXoff::Invalid},
      }

      # Copies all settings into an independent native allocation.
      def dup : self
        self.class.new.tap do |copy|
          {% for field in FIELDS.keys %}
            copy.{{ field.id }} = {{ field.id }}
          {% end %}
        end
      end

      # Shows whether the native allocation is still owned, without reading it.
      def inspect(io : IO) : Nil
        io << "#<" << self.class << " finalized=" << @ptr.null? << '>'
      end

      # Returns a borrowed pointer valid only while this configuration is alive.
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
        # Returns nil when this setting is unspecified.
        def {{ field.id }} : {{ definition[0] }}?
          SerialPort.check! LibSerialPort.get_config_{{ definition[1].id }}(self, out value)
          value unless value == {{ definition[2] }}
        end

        # Pass nil to leave the setting unchanged when applying this configuration.
        def {{ field.id }}=({{ field.id }} : {{ definition[0] }}?) : Nil
          SerialPort.check! LibSerialPort.set_config_{{ definition[1].id }}(self, {{ field.id }} || {{ definition[2] }})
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
