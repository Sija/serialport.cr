module SerialPort
  class Port
    module Signals
      @break_generation : UInt64?
      @scoped_break_generation : UInt64?

      # Queries the input signal lines on the open port.
      def signals : Signal
        check_open!
        SerialPort.check! LibSerialPort.get_signals(self, out signal_mask)
        signal_mask
      end

      # Starts a break condition. Use `end_break` to release it.
      # Cannot be used while a scoped break owns the connection.
      def start_break : Nil
        check_open!
        check_break_scope!
        SerialPort.check! native_start_break
        @break_generation = open_generation
      end

      # Ends a break condition on the open port.
      # Cannot be used while a scoped break owns the connection.
      def end_break : Nil
        check_open!
        check_break_scope!
        SerialPort.check! native_end_break
        @break_generation = nil
      end

      # Asserts a break for the duration of the block and returns its result.
      # Releases only the original connection's break, even if the block raises.
      def with_break(&)
        check_open!
        if @break_generation == open_generation
          raise UnsupportedOperationError.new("A break is already active")
        end
        start_break
        generation = open_generation
        @scoped_break_generation = generation
        cleanup = -> do
          @scoped_break_generation = nil if @scoped_break_generation == generation
          end_break if same_connection?(generation)
          nil
        end
        with_cleanup("end break on", nil, cleanup) { yield }
      end

      # Asserts a break for a positive duration, then releases it.
      # The caller must serialize access to the port while sleeping.
      def send_break(duration : Time::Span) : Nil
        raise ::ArgumentError.new("Break duration must be positive") unless duration.positive?
        with_break { sleep duration }
      end

      private def check_break_scope! : Nil
        if @scoped_break_generation == open_generation
          raise UnsupportedOperationError.new("A scoped break is active")
        end
      end

      private def native_start_break
        LibSerialPort.start_break(self)
      end

      private def native_end_break
        LibSerialPort.end_break(self)
      end
    end
  end
end
