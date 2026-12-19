require "./config"

module SerialPort
  class Port
    module Configuration
      @editing_snapshot = false

      # A fresh snapshot. Changes take effect only when explicitly applied.
      def config : Config
        check_open!
        config = Config.new
        SerialPort.check! LibSerialPort.get_config(self, config)
        config
      end

      def apply_config(config : Config) : Nil
        check_config_write!
        SerialPort.check! native_apply_config(config)
      end

      private def native_apply_config(config : Config)
        LibSerialPort.set_config(self, config)
      end

      def configure(& : Config ->) : Nil
        edit_config(snapshot: true) { |settings| yield settings }
      end

      # Only explicitly assigned fields are applied. Unset fields have
      # libserialport's ignore values. Use `configure` for flow-control presets
      # because switching modes depends on the existing RTS and DTR settings.
      def update_config(& : Config ->) : Nil
        edit_config(snapshot: false) { |changes| yield changes }
      end

      private def edit_config(*, snapshot : Bool, & : Config ->) : Nil
        check_config_write!
        generation = open_generation
        settings = snapshot ? config : Config.new
        @editing_snapshot = snapshot
        begin
          yield settings
        ensure
          @editing_snapshot = false
        end
        unless same_connection?(generation)
          raise ClosedError.new("Port connection changed while editing configuration")
        end
        apply_config(settings)
      end

      private def check_config_write!
        check_open!
        if @editing_snapshot
          raise ConfigurationConflictError.new("Edit the snapshot yielded by configure instead of writing to the port")
        end
      end

      {% for field, definition in Config::FIELDS %}
        def {{ field.id }}=({{ field.id }} : {{ definition[0] }}) : Nil
          check_config_write!
          SerialPort.check! LibSerialPort.set_{{ definition[1].id }}(self, {{ field.id }})
        end
      {% end %}

      def flow_control=(flow_control : FlowControl) : Nil
        check_config_write!
        SerialPort.check! LibSerialPort.set_flowcontrol(self, flow_control)
      end
    end
  end
end
