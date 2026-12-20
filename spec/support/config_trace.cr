require "../spec_helper"

# Track getter and setter invocations on the base configuration as well as on
# subclasses, including copies constructed internally by scoped port operations.
class SerialPort::Port::Config
  class_getter allocations = 0_u64

  # Simulate values returned by native getters outside the public enum range.
  property parity_override : SerialPort::Parity?

  property read_trace : Array(Symbol)?
  property write_trace : Array(Symbol)?

  private def allocate_config : LibSerialPort::PortConfig*
    @@allocations += 1
    previous_def
  end

  {% for field, definition in SerialPort::Port::Config::FIELDS %}
    def {{ field.id }} : {{ definition[:type] }}?
      @read_trace.try(&.<<(:{{ field.id }}))

      {% if field == :parity %}
        if override = @parity_override
          return override
        end
      {% end %}

      previous_def
    end

    def {{ field.id }}=({{ field.id }} : {{ definition[:type] }}?) : Nil
      @write_trace.try(&.<<(:{{ field.id }}))
      previous_def
    end
  {% end %}
end
