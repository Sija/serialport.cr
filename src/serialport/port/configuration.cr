require "../port_config"

module SerialPort
  class Port
    module Configuration
      # A fresh snapshot. Changes take effect only when explicitly saved.
      def config : PortConfig
        check_open!
        config = PortConfig.new
        SerialPort.check! LibSerialPort.get_config(self, config)
        config
      end

      def save(config : PortConfig) : Void
        SerialPort.check! LibSerialPort.set_config(self, config)
      end

      def configure(& : PortConfig ->) : Void
        edit_config(snapshot: true) { |settings| yield settings }
      end

      # Only explicitly assigned fields are applied. Unset fields have
      # libserialport's ignore values. Use `configure` for flow-control presets
      # because switching modes depends on the existing RTS and DTR settings.
      def update_config(& : PortConfig ->) : Void
        edit_config(snapshot: false) { |changes| yield changes }
      end

      private def edit_config(*, snapshot : Bool, & : PortConfig ->) : Void
        check_open!
        generation = open_generation
        settings = snapshot ? config : PortConfig.new
        yield settings
        unless same_connection?(generation)
          raise ClosedError.new("Port connection changed while editing configuration")
        end
        save(settings)
      end

      {% for field, type in PortConfig::FIELDS %}
        def {{field.id}}=({{field.id}} : {{type}}) : Void
          SerialPort.check! LibSerialPort.set_{{field.id}}(self, {{field.id}})
        end
      {% end %}

      def flowcontrol=(fc : LibSerialPort::FlowControl) : Void
        SerialPort.check! LibSerialPort.set_flowcontrol(self, fc)
      end
    end
  end
end
