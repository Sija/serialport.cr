require "./config"

module SerialPort
  class Port
    @editing_generation : UInt64?

    # A fresh snapshot. Changes take effect only when explicitly applied.
    def read_config : Config
      check_open!
      config = Config.new
      SerialPort.check! LibSerialPort.get_config(self, config)
      config
    end

    # Applies the specified settings to the open port. An empty config skips the write.
    def apply_config(config : Config) : Nil
      check_config_write!
      write_config(config) unless config.empty?
    end

    private def write_config(config : Config) : Nil
      SerialPort.check! native_apply_config(config)
    end

    private def native_apply_config(config : Config)
      LibSerialPort.set_config(self, config)
    end

    # Apply a snapshot of the current settings only if the block completes.
    def configure(& : Config ->) : Nil
      check_config_write!
      generation = open_generation
      settings = read_config
      @editing_generation = generation
      begin
        yield settings
      ensure
        @editing_generation = nil if @editing_generation == generation
      end
      apply_edited_config(settings, generation)
    end

    # Only specified fields are applied. Use `configure` for flow-control presets
    # because switching modes depends on the existing RTS and DTR settings.
    def update_config(& : Config ->) : Nil
      check_config_write!
      generation = open_generation
      changes = Config.new
      yield changes
      apply_edited_config(changes, generation)
    end

    # Keep typed keyword arguments for symbol auto-casting, then forward the
    # settings as one named tuple without constructing a native config.
    private macro def_config_update(name, &block)
      def {{ name.id }}(*,
        {% for field, definition in Config::FIELDS %}
          {{ field.id }} : {{ definition[:type] }}? = nil,
        {% end %}
      ) : Nil
        check_config_write!
        {{ block.args.first }} = {
          {% for field in Config::FIELDS.keys %}
            {{ field.id }}: {{ field.id }},
          {% end %}
        }
        {{ block.body }}
      end
    end

    # Applies only the specified settings without reading a snapshot.
    # An empty or all-nil update checks the port but performs no native write.
    def_config_update :update_config do |settings|
      return if settings.values.all?(&.nil?)
      write_config(Config.new(**settings))
    end

    private def apply_edited_config(settings : Config, generation : UInt64) : Nil
      unless same_connection?(generation)
        raise ClosedError.new("Port connection changed while editing configuration")
      end
      apply_config(settings)
    end

    private def check_config_write!
      check_open!
      if @editing_generation == open_generation
        raise ConfigurationConflictError.new("Edit the snapshot yielded by configure instead of writing to the port")
      end
    end

    {% for field, definition in Config::FIELDS %}
      # Applies this setting immediately to the open port.
      def {{ field.id }}=({{ field.id }} : {{ definition[:type] }}) : Nil
        check_config_write!
        Config.validate!(:{{ field.id }}, {{ field.id }})
        SerialPort.check! LibSerialPort.set_{{ field.id }}(self, {{ field.id }})
      end
    {% end %}

    # Applies a flow-control preset immediately to the open port.
    def flow_control=(flow_control : FlowControl) : Nil
      check_config_write!
      Config.validate!(:flow_control, flow_control)
      SerialPort.check! LibSerialPort.set_flow_control(self, flow_control)
    end
  end
end
