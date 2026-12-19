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
        baud_rate: {type: Int32, native: :baudrate, unset: -1},
        data_bits: {type: Int32, native: :bits, unset: -1},
        parity:    {type: Parity, native: :parity, unset: Parity::Invalid},
        stop_bits: {type: Int32, native: :stopbits, unset: -1},
        rts:       {type: RTS, native: :rts, unset: RTS::Invalid},
        cts:       {type: CTS, native: :cts, unset: CTS::Invalid},
        dtr:       {type: DTR, native: :dtr, unset: DTR::Invalid},
        dsr:       {type: DSR, native: :dsr, unset: DSR::Invalid},
        xon_xoff:  {type: XonXoff, native: :xon_xoff, unset: XonXoff::Invalid},
      }

      # :nodoc:
      def self.validate!(field : Symbol, value : Int32) : Nil
        raise ::ArgumentError.new("Negative #{field}: #{value}") if value.negative?
      end

      # :nodoc:
      def self.validate!(field : Symbol, value : Enum) : Nil
        if value.value.negative? || !value.class.valid?(value)
          raise ::ArgumentError.new("Invalid #{field}: #{value}")
        end
      end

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
        def {{ field.id }} : {{ definition[:type] }}?
          SerialPort.check! LibSerialPort.get_config_{{ definition[:native].id }}(self, out value)
          value unless value == {{ definition[:unset] }}
        end

        # Pass nil to leave the setting unchanged when applying this configuration.
        def {{ field.id }}=({{ field.id }} : {{ definition[:type] }}?) : Nil
          Config.validate!(:{{ field.id }}, {{ field.id }}) if {{ field.id }}
          SerialPort.check! LibSerialPort.set_config_{{ definition[:native].id }}(self, {{ field.id }} || {{ definition[:unset] }})
        end
      {% end %}

      # Apply a preset using this configuration's current line settings.
      # Start with a port snapshot to disable a previous hardware handshake.
      def flow_control=(flow_control : FlowControl) : Nil
        Config.validate!(:flow_control, flow_control)
        SerialPort.check! LibSerialPort.set_config_flowcontrol(self, flow_control)
      end
    end
  end
end
