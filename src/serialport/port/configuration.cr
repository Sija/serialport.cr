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
      edit_snapshot { |settings| yield settings }
    end

    private def edit_snapshot(& : Config ->) : Nil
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

    # Applies non-nil settings to a fresh snapshot. A flow-control preset cannot
    # be combined with individual handshake settings. Empty updates skip I/O.
    def_config_keywords :configure, Nil, flow_control: true do |settings|
      validate_snapshot_update!(settings, flow_control)
      return if flow_control.nil? && settings.values.all?(Nil)
      edit_snapshot { |snapshot| assign_settings(snapshot, settings, flow_control) }
    end

    # Temporarily applies settings, yields this port and returns the block result.
    # Restores known settings on the original connection only, even after errors.
    # If the device reports nil for a setting, a change to it can persist.
    # Without overrides, skips the initial write but still restores on exit.
    def_config_keywords :with_config, flow_control: true, scoped: true do |settings|
      validate_snapshot_update!(settings, flow_control)
      generation = open_generation
      original = read_config
      unless flow_control.nil? && settings.values.all?(Nil)
        temporary = original.dup
        assign_settings(temporary, settings, flow_control)
      end

      with_restored_config(generation, original, temporary) { yield self }
    end

    # Temporarily overlays the specified fields of *settings* without changing it.
    # Returns the block result and restores known settings on the original connection.
    def with_config(settings : Config, &)
      check_config_write!
      empty = settings.empty?
      generation = open_generation
      original = read_config
      temporary = original.merge(settings) unless empty
      with_restored_config(generation, original, temporary) { yield self }
    end

    private def with_restored_config(generation : UInt64, original : Config, temporary : Config?, &)
      # Applying can fail after modifying the device, so include it in the scope.
      with_connection_cleanup(generation, "restore configuration on", -> { apply_config(original) }) do
        apply_edited_config(temporary, generation) if temporary
        yield
      end
    end

    private def validate_snapshot_update!(settings, flow_control : FlowControl?) : Nil
      check_config_write!
      if flow_control && (settings[:rts] || settings[:cts] || settings[:dtr] || settings[:dsr] || settings[:xon_xoff])
        raise ::ArgumentError.new("Cannot combine flow_control with individual handshake settings")
      end

      # Reject invalid input before a device error can mask it.
      {% for field in Config::FIELDS.keys %}
        if value = settings[:{{ field.id }}]
          Config.validate!(:{{ field.id }}, value)
        end
      {% end %}
      Config.validate!(:flow_control, flow_control) if flow_control
    end

    private def assign_settings(snapshot : Config, settings, flow_control : FlowControl?) : Nil
      {% for field in Config::FIELDS.keys %}
        if value = settings[:{{ field.id }}]
          snapshot.{{ field.id }} = value
        end
      {% end %}
      snapshot.flow_control = flow_control if flow_control
    end

    # Applies only the specified settings without reading a snapshot.
    # An empty or all-nil update checks the port but performs no native write.
    def_config_keywords :update_config, Nil do |settings|
      check_config_write!
      return if settings.values.all?(Nil)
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
