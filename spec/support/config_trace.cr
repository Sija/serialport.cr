require "../spec_helper"

# Track getter and setter invocations for an individual configuration. Reopen the
# class rather than subclassing it: both supported Crystal versions hit a
# virtual-type compiler error when a subclass and scoped port configuration
# are compiled into the same spec binary.
class SerialPort::Port::Config
  property read_trace : Array(Symbol)?
  property write_trace : Array(Symbol)?
  # Simulate values returned by native getters outside the public enum range.
  property parity_override : SerialPort::Parity?
  class_getter allocations = 0

  def_config_keywords :initialize, Nil do |settings|
    # Count construction attempts even when a setter rejects the new config.
    @@allocations += 1
    previous_def(**settings)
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
