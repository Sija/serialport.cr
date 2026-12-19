module SerialPort
  class Port
    # Generate typed keywords so symbol literals auto-cast to the field enums.
    # A block parameter receives the field values as a named tuple.
    private module ConfigKeywords
      private macro def_config_keywords(name, result = nil, *, preserve = false, flow_control = false, scoped = false, &block)
        def {{ name.id }}(*,
          {% for field, definition in Port::Config::FIELDS %}
            {{ field.id }} : {{ definition[:type] }}? = {% if preserve %} self.{{ field.id }} {% else %} nil {% end %},
          {% end %}
          {% if flow_control %}
            flow_control : FlowControl? = nil,
          {% end %}
          {% if scoped %}
            &
          {% end %}
        ){% if result %} : {{ result }}{% end %}
          {% unless block.args.empty? %}
            {{ block.args.first }} = {
              {% for field in Port::Config::FIELDS.keys %}
                {{ field.id }}: {{ field.id }},
              {% end %}
            }
          {% end %}
          {{ block.body }}
        end
      end
    end
  end
end
