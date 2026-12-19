module SerialPort
  class Port
    module Signals
      # Queries the input signal lines on the open port.
      def signals : Signal
        check_open!
        SerialPort.check! LibSerialPort.get_signals(self, out signal_mask)
        signal_mask
      end

      # Starts a break condition. Use `end_break` to release it.
      def start_break : Nil
        check_open!
        SerialPort.check! LibSerialPort.start_break(self)
      end

      # Ends a break condition on the open port.
      def end_break : Nil
        check_open!
        SerialPort.check! LibSerialPort.end_break(self)
      end
    end
  end
end
