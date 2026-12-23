require "./config_keywords"

module SerialPort
  class Port
    include ConfigKeywords

    # An independent configuration. Only specified settings are applied to a port.
    class Config
      include ConfigKeywords

      @ptr : LibSerialPort::PortConfig*

      # :nodoc:
      FIELDS = {
        baud_rate: {type: Int32, unset: -1},
        data_bits: {type: Int32, unset: -1},
        parity:    {type: SerialPort::Parity, unset: SerialPort::Parity::Invalid},
        stop_bits: {type: Int32, unset: -1},
        rts:       {type: SerialPort::RTS, unset: SerialPort::RTS::Invalid, handshake: true},
        cts:       {type: SerialPort::CTS, unset: SerialPort::CTS::Invalid, handshake: true},
        dtr:       {type: SerialPort::DTR, unset: SerialPort::DTR::Invalid, handshake: true},
        dsr:       {type: SerialPort::DSR, unset: SerialPort::DSR::Invalid, handshake: true},
        xon_xoff:  {type: SerialPort::XonXoff, unset: SerialPort::XonXoff::Invalid, handshake: true},
      }

      # An independent value snapshot of all settings, including nil for
      # unspecified fields. It owns no native resources.
      {% begin %}
        alias Settings = NamedTuple(
          {% for field, definition in FIELDS %}
            {{ field.id }}: {{ definition[:type] }}?,
          {% end %}
        )
      {% end %}

      private def allocate_config : LibSerialPort::PortConfig*
        SerialPort.check! LibSerialPort.new_config(out ptr)
        ptr
      end

      # Creates a configuration with only the supplied non-nil settings.
      # Omitted fields and explicit `nil` values are unspecified.
      def_config_keywords :initialize, Nil do |settings|
        Config.validate_settings!(settings)
        @ptr = allocate_config
        begin
          assign_settings(settings)
          # libserialport 0.1.1 leaves XON/XOFF uninitialized on allocation.
          self.xon_xoff = nil if settings[:xon_xoff].nil?
        rescue ex
          release_config
          raise ex
        end
      end

      protected def self.validate!(field : Symbol, value : Int32) : Nil
        raise ::ArgumentError.new("Negative #{field}: #{value}") if value.negative?

        case field
        when :data_bits
          raise ::ArgumentError.new("Invalid data_bits: #{value} (expected 5..8)") unless (5..8).includes?(value)
        when :stop_bits
          raise ::ArgumentError.new("Invalid stop_bits: #{value} (expected 1..2)") unless (1..2).includes?(value)
        end
      end

      protected def self.validate!(field : Symbol, value : Enum) : Nil
        if value.value.negative? || !value.class.valid?(value)
          raise ::ArgumentError.new("Invalid #{field}: #{value}")
        end
      end

      protected def self.validate_settings!(settings : NamedTuple) : Nil
        {% for field in FIELDS.keys %}
          if value = settings[:{{ field.id }}]
            validate!(:{{ field.id }}, value)
          end
        {% end %}
      end

      protected def self.empty_update?(settings : NamedTuple, flow_control : FlowControl? = nil) : Bool
        flow_control.nil? && settings.values.all?(Nil)
      end

      # Reject invalid input before a device error can mask it.
      protected def self.validate_update!(settings : NamedTuple, flow_control : FlowControl?) : Nil
        if flow_control && handshake_settings?(settings)
          raise ::ArgumentError.new("Cannot combine flow_control with individual handshake settings")
        end
        validate_settings!(settings)
        validate!(:flow_control, flow_control) if flow_control
      end

      private def self.handshake_settings?(settings : NamedTuple) : Bool
        {% for field, definition in FIELDS %}
          {% if definition[:handshake] %}
            return true if settings[:{{ field.id }}]
          {% end %}
        {% end %}
        false
      end

      protected def assign_settings(settings : NamedTuple, flow_control : FlowControl? = nil) : Nil
        {% for field in FIELDS.keys %}
          if value = settings[:{{ field.id }}]
            self.{{ field.id }} = value
          end
        {% end %}
        self.flow_control = flow_control if flow_control
      end

      # Whether all settings are unspecified.
      def empty? : Bool
        {% for field in FIELDS.keys %}
          return false unless {{ field.id }}.nil?
        {% end %}
        true
      end

      # Unsets every field in place and returns this configuration.
      # This does not reset or write to the device.
      def clear : self
        {% for field in FIELDS.keys %}
          self.{{ field.id }} = nil
        {% end %}
        self
      end

      # Compares all fields, including unspecified values. Unlike `matches?`,
      # neither configuration acts as a partial expectation.
      def same_settings?(other : Config) : Bool
        check_usable!
        same?(other) || settings_match?(other, exact: true)
      end

      # Whether every setting specified in *expected* equals this configuration's
      # corresponding value. An empty expectation matches any usable configuration.
      def matches?(expected : Config) : Bool
        check_usable!
        same?(expected) || settings_match?(expected, exact: false)
      end

      # Compares only non-nil expectations without allocating a second config.
      # Validates all expectations before reading any settings.
      def_config_keywords :matches?, Bool do |settings|
        check_usable!
        Config.validate_settings!(settings)
        settings_match?(settings, exact: false)
      end

      private def settings_match?(expected : Config | NamedTuple, *, exact : Bool) : Bool
        {% for field in FIELDS.keys %}
          value = expected.is_a?(Config) ? expected.{{ field.id }} : expected[:{{ field.id }}]
          if exact || !value.nil?
            return false unless self.{{ field.id }} == value
          end
        {% end %}
        true
      end

      # Returns an independent value snapshot, including nil for unspecified fields.
      def to_named_tuple : Settings
        snapshot_settings
      end

      # Returns an independent symbol-keyed snapshot, including nil for unspecified
      # fields. Use `to_h.compact` to keep only the specified settings.
      def to_h
        to_named_tuple.to_h
      end

      private def snapshot_settings(*, only : NamedTuple? = nil)
        {% begin %}
          {
            {% for field in FIELDS.keys %}
              {{ field.id }}: (self.{{ field.id }} if only.nil? || only[:{{ field.id }}]),
            {% end %}
          }
        {% end %}
      end

      # Copies all settings into an independent native allocation.
      # Returns a base Config even when called on a subclass.
      def dup : Config
        Config.new(**to_named_tuple)
      end

      # Returns an independent copy. Omitted fields keep their current values;
      # passing nil explicitly clears a setting in the copy. The result is a base Config.
      def_config_keywords :with, Config, preserve_omitted: true do |settings|
        check_usable!
        Config.new(**settings)
      end

      # Applies keyword overrides first, then yields and returns the independent base Config.
      def_config_keywords :with, Config, preserve_omitted: true, accepts_block: true do |settings|
        self.with(**settings).tap { |copy| yield copy }
      end

      # Returns an independent base Config with specified settings from *other* taking precedence.
      def merge(other : Config) : Config
        check_usable!
        return dup if same?(other)
        merge_settings(other.to_named_tuple)
      end

      # Returns an independent base Config. Unlike `with`, nil overrides are ignored.
      def_config_keywords :merge, Config do |settings|
        check_usable!
        merge_settings(settings)
      end

      private def merge_settings(settings : NamedTuple) : Config
        Config.validate_settings!(settings)
        merged_copy(settings)
      end

      # The port validated the overrides before reading this snapshot. It must
      # still be usable for restoration even when every field is overridden.
      protected def temporary_copy?(settings : NamedTuple, flow_control : FlowControl?) : Config?
        check_usable!
        return if Config.empty_update?(settings, flow_control)

        copy = merged_copy(settings)
        begin
          copy.flow_control = flow_control if flow_control
        rescue ex
          copy.release_config
          raise ex
        end
        copy
      end

      private def merged_copy(settings : NamedTuple) : Config
        {% begin %}
          Config.new(
            {% for field in FIELDS.keys %}
              {{ field.id }}: settings[:{{ field.id }}] || self.{{ field.id }},
            {% end %}
          )
        {% end %}
      end

      # Yields the field name and both values when both inputs specify a field.
      # Return a value of that field's type or nil to clear it in the new base Config.
      def merge(other : Config, &) : Config
        check_usable!

        incoming = other.to_named_tuple
        current = incoming if same?(other)

        resolved_copy(incoming, current: current) do |field, left, right|
          yield field, left, right
        end
      end

      # Resolves conflicts with non-nil keyword settings in an independent base Config.
      # Return nil to clear a conflicting field.
      def_config_keywords :merge, Config, accepts_block: true do |settings|
        check_usable!
        Config.validate_settings!(settings)

        resolved_copy(settings) do |field, left, right|
          yield field, left, right
        end
      end

      private def resolved_copy(incoming : NamedTuple, *, current : NamedTuple? = nil, &) : Config
        current ||= to_named_tuple
        return Config.new(**current) if Config.empty_update?(incoming)

        resolved = resolve_settings(current, incoming) do |field, left, right|
          yield field, left, right
        end
        Config.new(**resolved)
      end

      # Resolve from stable inputs and validate each result before any writes.
      private def resolve_settings(current : NamedTuple, incoming : NamedTuple, &)
        {% begin %}
          {
            {% for field in FIELDS.keys %}
              {{ field.id }}: resolve_value(:{{ field.id }}, current[:{{ field.id }}], incoming[:{{ field.id }}]) do |field, left, right|
                yield field, left, right
              end,
            {% end %}
          }
        {% end %}
      end

      private def resolve_value(field : Symbol, left : T?, right : T?, &) : T? forall T
        value = if left && right
                  yield field, left, right
                else
                  right || left
                end

        unless value.is_a?(T?)
          expected = public_type_name(T)
          actual = public_type_name(value.class)
          raise ::ArgumentError.new \
            "Invalid merge result for #{field}: expected #{expected} or nil, got #{actual}"
        end

        Config.validate!(field, value) if value
        value
      end

      private def public_type_name(type : Class) : String
        type.name.sub(/^LibSerialPort::/, "SerialPort::")
      end

      # Overwrites only settings specified by *other* and returns this configuration.
      def merge!(other : Config) : self
        check_usable!
        return self if same?(other)
        merge_settings!(other.to_named_tuple)
      end

      # Validates all keywords, then overwrites only non-nil settings in place.
      def_config_keywords :merge!, self do |settings|
        check_usable!
        merge_settings!(settings)
      end

      private def merge_settings!(settings : NamedTuple) : self
        Config.validate_settings!(settings)
        assign_settings(settings)
        self
      end

      # Resolves overlapping settings as in `merge`, then updates and returns
      # this configuration. Returning nil clears the corresponding field.
      # No fields are written by this method if the resolver fails.
      def merge!(other : Config, &) : self
        check_usable!

        incoming = other.to_named_tuple
        current = incoming if same?(other)

        merge_resolved!(incoming, current: current) do |field, left, right|
          yield field, left, right
        end
      end

      # Resolves conflicts with non-nil keyword settings before writing in place.
      # Return nil to clear a conflicting field.
      def_config_keywords :merge!, self, accepts_block: true do |settings|
        check_usable!
        Config.validate_settings!(settings)

        merge_resolved!(settings) do |field, left, right|
          yield field, left, right
        end
      end

      private def merge_resolved!(incoming : NamedTuple, *, current : NamedTuple? = nil, &) : self
        return self if Config.empty_update?(incoming)

        current ||= snapshot_settings(only: incoming)
        resolved = resolve_settings(current, incoming) do |field, left, right|
          yield field, left, right
        end

        {% for field in FIELDS.keys %}
          self.{{ field.id }} = resolved[:{{ field.id }}] if incoming[:{{ field.id }}]
        {% end %}

        self
      end

      # Shows whether the native allocation is still owned, without reading it.
      # Use `pp config.to_named_tuple` to inspect the settings explicitly.
      def inspect(io : IO) : Nil
        io << "#<" << self.class << " finalized=" << @ptr.null? << '>'
      end

      # Formats the same local state as `inspect` without native queries.
      def to_s(io : IO) : Nil
        inspect(io)
      end

      # Returns a borrowed pointer valid only while this configuration is alive.
      def to_unsafe : LibSerialPort::PortConfig*
        check_usable!
        @ptr
      end

      private def check_usable! : Nil
        raise ClosedError.new("Configuration has been finalized") if @ptr.null?
      end

      # :nodoc:
      def finalize
        release_config
      end

      protected def release_config : Nil
        return if @ptr.null?

        LibSerialPort.free_config(@ptr)
        @ptr = Pointer(LibSerialPort::PortConfig).null
      end

      {% for field, definition in FIELDS %}
        # Returns nil when this setting is unspecified.
        def {{ field.id }} : {{ definition[:type] }}?
          SerialPort.check! LibSerialPort.get_config_{{ field.id }}(self, out value)
          value unless value == {{ definition[:unset] }}
        end

        # Assigning `nil` removes this field from the configuration. Applying
        # the configuration then leaves this device setting unchanged.
        def {{ field.id }}=({{ field.id }} : {{ definition[:type] }}?) : Nil
          ptr = to_unsafe
          SerialPort::Port::Config.validate!(:{{ field.id }}, {{ field.id }}) if {{ field.id }}
          SerialPort.check! LibSerialPort.set_config_{{ field.id }}(ptr, {{ field.id }} || {{ definition[:unset] }})
        end
      {% end %}

      # Apply a preset using this configuration's current line settings.
      # Start with a port snapshot to disable a previous hardware handshake.
      def flow_control=(flow_control : FlowControl) : Nil
        ptr = to_unsafe
        Config.validate!(:flow_control, flow_control)
        SerialPort.check! LibSerialPort.set_config_flow_control(ptr, flow_control)
      end
    end
  end
end
