module SerialPort
  class Port
    # Generate typed keywords so symbol literals auto-cast to the field enums.
    # A block parameter receives the field values as a named tuple.
    private module ConfigKeywords
      private macro def_config_keywords(name, result = nil, *, preserve_omitted = false, flow_control = false, accepts_block = false, &block)
        def {{ name.id }}(*,
          {% for field, definition in Port::Config::FIELDS %}
            {{ field.id }} : {{ definition[:type] }}? = {% if preserve_omitted %} self.{{ field.id }} {% else %} nil {% end %},
          {% end %}
          {% if flow_control %}
            flow_control : FlowControl? = nil,
          {% end %}
          {% if accepts_block %}
            &
          {% end %}
        ){% if result %} : {{ result }}{% end %}
          {{ block.args.first }} = {
            {% for field in Port::Config::FIELDS.keys %}
              {{ field.id }}: {{ field.id }},
            {% end %}
          }
          {{ block.body }}
        end
      end
    end
  end
end
