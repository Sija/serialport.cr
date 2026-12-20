require "./config"

module SerialPort
  class Port
    # A fresh snapshot. Changes take effect only when explicitly applied.
    def read_config : Config
      check_open!
      config = Config.new
      begin
        SerialPort.check! native_read_config(config)
      rescue ex
        config.release_config
        raise ex
      end
      config
    end

    private def native_read_config(config : Config)
      LibSerialPort.get_config(self, config)
    end

    # Applies the specified settings to the open port. An empty config skips the write.
    def apply_config(config : Config) : Nil
      check_open!
      write_config(config) unless config.empty?
    end

    private def write_config(config : Config) : Nil
      SerialPort.check! native_apply_config(config)
    end

    private def native_apply_config(config : Config)
      LibSerialPort.set_config(self, config)
    end

    {% for field, definition in Config::FIELDS %}
      # Applies this setting immediately to the open port.
      def {{ field.id }}=({{ field.id }} : {{ definition[:type] }}) : Nil
        check_open!
        Config.validate!(:{{ field.id }}, {{ field.id }})
        SerialPort.check! LibSerialPort.set_{{ field.id }}(self, {{ field.id }})
      end
    {% end %}

    # Applies a flow-control preset immediately to the open port.
    def flow_control=(flow_control : FlowControl) : Nil
      check_open!
      Config.validate!(:flow_control, flow_control)
      SerialPort.check! LibSerialPort.set_flow_control(self, flow_control)
    end
  end
end
