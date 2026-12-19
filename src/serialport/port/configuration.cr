require "../port_config"

module SerialPort
  class Port
    module Configuration
      @editing_snapshot = false

      # A fresh snapshot. Changes take effect only when explicitly saved.
      def config : PortConfig
        check_open!
        config = PortConfig.new
        SerialPort.check! LibSerialPort.get_config(self, config)
        config
      end

      def save(config : PortConfig) : Void
        check_config_write!
        SerialPort.check! native_save(config)
      end

      private def native_save(config : PortConfig)
        LibSerialPort.set_config(self, config)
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
        check_config_write!
        generation = open_generation
        settings = snapshot ? config : PortConfig.new
        @editing_snapshot = snapshot
        begin
          yield settings
        ensure
          @editing_snapshot = false
        end
        unless same_connection?(generation)
          raise ClosedError.new("Port connection changed while editing configuration")
        end
        save(settings)
      end

      private def check_config_write!
        check_open!
        if @editing_snapshot
          raise ConfigurationConflictError.new("Edit the snapshot yielded by configure instead of writing to the port")
        end
      end

      {% for field, type in PortConfig::FIELDS %}
        def {{ field.id }}=({{ field.id }} : {{ type }}) : Void
          check_config_write!
          SerialPort.check! LibSerialPort.set_{{ field.id }}(self, {{ field.id }})
        end
      {% end %}

      def flowcontrol=(fc : LibSerialPort::FlowControl) : Void
        check_config_write!
        SerialPort.check! LibSerialPort.set_flowcontrol(self, fc)
      end
    end
  end
end
