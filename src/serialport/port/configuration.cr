require "./config"

module SerialPort
  class Port
    @editing_generation : UInt64?

    # A fresh snapshot. Changes take effect only when explicitly applied.
    # Raises `UnsupportedOperationError` if a known setting is outside the
    # wrapper's supported range.
    #
    # Subclasses implementing an alternative snapshot backend should override
    # `native_read_config` rather than this convenience method.
    def read_config : Config
      check_open!
      config = Config.new
      begin
        load_settings(config)
      rescue ex
        config.release_config
        raise ex
      end
      config
    end

    # Reads a validated named tuple, with nil for unspecified fields. Unlike
    # `read_config`, this releases the native snapshot before returning.
    # Both methods use `native_read_config`; this method does not call
    # `read_config`, whose result may be retained by a subclass.
    def read_settings : Config::Settings
      check_open!
      config = Config.new
      begin
        load_settings(config)
      ensure
        config.release_config
      end
    end

    private def load_settings(config : Config)
      SerialPort.check! native_read_config(config)
      settings = config.to_named_tuple
      validate_snapshot!(settings)
      settings
    end

    private def validate_snapshot!(settings : NamedTuple) : Nil
      Config.validate_settings!(settings)
    rescue error : ::ArgumentError
      raise UnsupportedOperationError.new("Unsupported device configuration: #{error.message}", cause: error)
    end

    # Populates the supplied empty snapshot for the current open connection.
    # Return the native status code; the caller checks it and validates the
    # snapshot. The snapshot is borrowed for this call only: do not retain
    # or finalize it, or close or replace the connection.
    protected def native_read_config(config : Config) : ReturnCode
      LibSerialPort.get_config(self, config)
    end

    # Applies the specified settings to the open port. An empty config skips the write.
    # Override `native_apply_config` to replace the snapshot write backend:
    # scoped and keyword updates may bypass this convenience method to keep
    # their short-lived configurations private.
    def apply_config(config : Config) : Nil
      apply_settings(config)
    end

    # Internal snapshots are borrowed only for this call. Do not pass them
    # through a public override which could retain them after release.
    private def apply_settings(config : Config) : Nil
      check_config_write!
      empty = on_same_connection("checking configuration settings") do
        config.empty?
      end
      write_config(config) unless empty
    end

    private def write_config(config : Config) : Nil
      SerialPort.check! native_apply_config(config)
    end

    # Applies the specified fields of the supplied snapshot to the current
    # open connection. Return the native status code; the caller checks it.
    # Borrow the snapshot without mutating, retaining or finalizing it,
    # and do not close or replace the connection.
    # Direct setting setters do not use this snapshot-based hook.
    protected def native_apply_config(config : Config) : ReturnCode
      LibSerialPort.set_config(self, config)
    end

    private def config_overrides(settings : Config)
      check_config_write!
      on_same_connection("reading configuration overrides") do
        settings.to_named_tuple
      end
    end

    # Apply keyword overrides to a fresh snapshot, then yield it for editing.
    # Applies the edited settings only if the block completes normally.
    def_config_keywords :configure, Nil, flow_control: true, accepts_block: true do |settings|
      check_config_write!
      configure_snapshot(settings, flow_control) do |snapshot|
        yield snapshot
      end
    end

    # Overlay the specified fields on a fresh snapshot before editing it.
    # The supplied configuration is not modified. A *flow_control* preset
    # requires the individual handshake settings to be unspecified.
    def configure(settings : Config, *, flow_control : FlowControl? = nil, & : Config ->) : Nil
      configure_snapshot(config_overrides(settings), flow_control) do |snapshot|
        yield snapshot
      end
    end

    private def configure_snapshot(overrides : NamedTuple, flow_control : FlowControl?, & : Config ->) : Nil
      Config.validate_update!(overrides, flow_control)

      generation = open_generation
      settings = read_config
      check_connection!(generation, "editing configuration")

      @editing_generation = generation
      begin
        settings.assign_settings(overrides, flow_control)
        check_connection!(generation, "editing configuration")
        yield settings
      ensure
        @editing_generation = nil if @editing_generation == generation
      end
      apply_edited_config(settings, generation)
    end

    # Yields a partial configuration initialized with the supplied keywords.
    # Applies only the remaining specified fields if the block completes normally.
    # Use `configure` for flow-control presets because switching modes depends
    # on the existing RTS and DTR settings.
    def_config_keywords :update_config, Nil, accepts_block: true do |settings|
      check_config_write!
      generation = open_generation
      changes = Config.new(**settings)
      yield changes
      apply_edited_config(changes, generation)
    end

    # Applies non-nil settings to a fresh snapshot. A flow-control preset cannot
    # be combined with individual handshake settings. Empty updates skip I/O.
    def_config_keywords :configure, Nil, flow_control: true do |settings|
      check_config_write!
      configure_snapshot(settings, flow_control)
    end

    # Overlay the specified fields on a fresh snapshot and apply it.
    # Unlike `apply_config`, this reads the device first. An empty configuration
    # without a *flow_control* preset skips both the read and the write.
    def configure(settings : Config, *, flow_control : FlowControl? = nil) : Nil
      configure_snapshot(config_overrides(settings), flow_control)
    end

    private def configure_snapshot(overrides : NamedTuple, flow_control : FlowControl?) : Nil
      return if Config.empty_update?(overrides, flow_control)
      configure_snapshot(overrides, flow_control) { }
    end

    # Temporarily applies settings, yields this port and returns the block result.
    # Restores known settings on the original connection only, even after errors.
    # If the device reports nil for a setting, a change to it can persist.
    # Without overrides, skips the initial write but still restores on exit.
    def_config_keywords :with_config, flow_control: true, accepts_block: true do |settings|
      check_config_write!
      with_temporary_config(settings, flow_control) do
        yield self
      end
    end

    # Temporarily overlays the specified fields of *settings* without changing it.
    # Returns the block result and restores known settings on the original connection.
    # As in `configure`, a *flow_control* preset cannot override individual
    # handshake fields specified in *settings*.
    def with_config(settings : Config, *, flow_control : FlowControl? = nil, &)
      with_temporary_config(config_overrides(settings), flow_control) do
        yield self
      end
    end

    private def with_temporary_config(settings : NamedTuple, flow_control : FlowControl?, &)
      Config.validate_update!(settings, flow_control)

      generation = open_generation
      original = read_config
      check_connection!(generation, "editing configuration")
      temporary = original.temporary_copy?(settings, flow_control)

      # Applying can fail after modifying the device, so include it in the scope.
      with_connection_cleanup(generation, "restore configuration on", -> { apply_settings(original) }) do
        if temporary
          begin
            check_connection!(generation, "editing configuration")
            apply_settings(temporary)
          ensure
            # The temporary copy never escapes to the application block.
            temporary.release_config
          end
        end
        check_connection!(generation, "editing configuration")
        yield
      end
    end

    # Applies only the specified settings without reading a snapshot.
    # An empty or all-nil update checks the port but performs no native write.
    def_config_keywords :update_config, Nil do |settings|
      check_config_write!
      return if Config.empty_update?(settings)
      changes = Config.new(**settings)
      begin
        write_config(changes)
      ensure
        changes.release_config
      end
    end

    private def apply_edited_config(settings : Config, generation : UInt64) : Nil
      check_connection!(generation, "editing configuration")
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
