module SerialPort
  module ConfigurationSymbols
    {% for setting, type in {parity: "Parity", rts: "RTS", cts: "CTS", dtr: "DTR", dsr: "DSR", xon_xoff: "XonXoff", flowcontrol: "FlowControl"} %}
      def {{setting.id}}=(value : Symbol) : Void
        self.{{setting.id}} = LibSerialPort::{{type.id}}.parse(value.to_s)
      end
    {% end %}
  end
end
